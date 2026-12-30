import { describe, it, expect, vi, beforeEach, afterEach } from "vitest";
import { mkdtempSync, rmSync, existsSync, readFileSync, writeFileSync, mkdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { ownedSubcommand, type MonoServiceEnv, type ExecFn } from "../src/deploy.js";

describe("ownedSubcommand", () => {
  let tempDir: string;
  let serviceDir: string;

  beforeEach(() => {
    tempDir = mkdtempSync(join(tmpdir(), "lgtm-mono-owned-test-"));
    serviceDir = join(tempDir, "service");
    mkdirSync(serviceDir, { recursive: true });
  });

  afterEach(() => {
    rmSync(tempDir, { recursive: true, force: true });
  });

  function setupCeiling(repos: Record<string, unknown> = { "example-org/mono": {}, "example-org/tempo": {} }) {
    writeFileSync(
      join(serviceDir, "deployed-ceiling.json"),
      JSON.stringify({ repos }),
    );
  }

  function setupDeployed(capabilities: string[] = ["requestOrgs"]) {
    writeFileSync(
      join(serviceDir, "deployed.json"),
      JSON.stringify({
        sha: "0123456789abcdef0123456789abcdef01234567",
        sha12: "0123456789ab",
        image: "lgtm-mono:0123456789ab",
        deployedAt: new Date().toISOString(),
        previous: null,
        capabilities,
      }),
    );
  }

  it("refuses if deployed-ceiling.json is missing ('deploy first')", async () => {
    await expect(
      ownedSubcommand({
        requestOrgs: "none",
        serviceDir,
      }),
    ).rejects.toThrow(/deployed-ceiling\.json is missing: run 'lgtm-mono deploy' first/);
  });

  it("requires --request-orgs", async () => {
    setupCeiling();
    await expect(
      ownedSubcommand({
        requestOrgs: undefined as any,
        serviceDir,
      }),
    ).rejects.toThrow(/--request-orgs is required/);
  });

  it("works with the org config secret missing", async () => {
    const saved = process.env.WORKSTATION_ORG_CONFIG;
    process.env.WORKSTATION_ORG_CONFIG = join(tempDir, "no-such-org-config");
    try {
      setupCeiling();
      const res = await ownedSubcommand({ requestOrgs: "none", write: true, serviceDir });
      expect(res.repos).toEqual(["example-org/mono", "example-org/tempo"]);
      expect(res.wrote).toBe(true);
    } finally {
      if (saved === undefined) delete process.env.WORKSTATION_ORG_CONFIG;
      else process.env.WORKSTATION_ORG_CONFIG = saved;
    }
  });

  it("--request-orgs none produces no requestOrgs key", async () => {
    setupCeiling();
    const res = await ownedSubcommand({
      requestOrgs: "none",
      write: true,
      serviceDir,
    });
    expect(res.repos).toEqual(["example-org/mono", "example-org/tempo"]);
    expect(res.requestOrgs).toBeUndefined();

    const written = JSON.parse(readFileSync(join(serviceDir, "config", "owned-repos.json"), "utf-8"));
    expect(written.requestOrgs).toBeUndefined();
    expect(written.repos).toEqual(["example-org/mono", "example-org/tempo"]);
  });

  it("validates requestOrgs: rejects slashes, wildcards, invalid characters, and dedupes case-insensitively", async () => {
    setupCeiling();
    setupDeployed(["requestOrgs"]);

    await expect(
      ownedSubcommand({
        requestOrgs: "example/org",
        serviceDir,
      }),
    ).rejects.toThrow(/slashes/);

    await expect(
      ownedSubcommand({
        requestOrgs: "example*",
        serviceDir,
      }),
    ).rejects.toThrow(/wildcard/);

    await expect(
      ownedSubcommand({
        requestOrgs: "example org",
        serviceDir,
      }),
    ).rejects.toThrow(/GitHub owner format/);

    const res = await ownedSubcommand({
      requestOrgs: "example-org, Example-Org, other-org",
      write: true,
      serviceDir,
    });
    expect(res.requestOrgs).toEqual(["example-org", "other-org"]);
  });

  it("refuses non-empty requestOrgs if deployed.json lacks requestOrgs capability", async () => {
    setupCeiling();
    setupDeployed([]); // lacks requestOrgs

    await expect(
      ownedSubcommand({
        requestOrgs: "example-org",
        serviceDir,
      }),
    ).rejects.toThrow(/Refusing to arm requestOrgs.*lacks the 'requestOrgs' capability/);
  });

  it("--only narrows repos, and throws if repo outside ceiling is named", async () => {
    setupCeiling({
      "example-org/mono": {},
      "example-org/tempo": {},
      "example-org/extra": {},
    });

    const res = await ownedSubcommand({
      requestOrgs: "none",
      only: "example-org/tempo, example-org/mono",
      serviceDir,
    });
    expect(res.repos).toEqual(["example-org/mono", "example-org/tempo"]);

    await expect(
      ownedSubcommand({
        requestOrgs: "none",
        only: "example-org/mono, unknown/repo",
        serviceDir,
      }),
    ).rejects.toThrow(/Repo 'unknown\/repo' in --only is not in deployed-ceiling\.json/);
  });

  it("writes atomically and detects changes", async () => {
    setupCeiling();
    const res1 = await ownedSubcommand({
      requestOrgs: "none",
      write: true,
      serviceDir,
    });
    expect(res1.wrote).toBe(true);
    expect(res1.changed).toBe(true);

    const res2 = await ownedSubcommand({
      requestOrgs: "none",
      write: true,
      serviceDir,
    });
    expect(res2.wrote).toBe(true);
    expect(res2.changed).toBe(false);
  });

  it("restarts service when --restart and content changed", async () => {
    setupCeiling();
    mkdirSync(join(serviceDir, "config"), { recursive: true });
    writeFileSync(
      join(serviceDir, "config", "owned-repos.json"),
      JSON.stringify({ version: 1, repos: ["old/repo"] }),
    );

    const exec: ExecFn = vi.fn(async (cmd: string, args: string[]) => {
      if (cmd === "systemctl" && args[0] === "cat") return { exitCode: 0, stdout: "# installed\n", stderr: "" };
      if (cmd === "sudo" && args.includes("restart")) return { exitCode: 0, stdout: "", stderr: "" };
      return { exitCode: 0, stdout: "", stderr: "" };
    });

    const res = await ownedSubcommand({
      requestOrgs: "none",
      write: true,
      restart: true,
      serviceDir,
      env: { serviceDir, exec },
    });

    expect(res.changed).toBe(true);
    expect(exec).toHaveBeenCalledWith(
      "sudo",
      ["-n", "systemctl", "restart", "lgtm-mono.service"],
      undefined,
    );
  });
});
