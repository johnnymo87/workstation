import { describe, it, expect, vi, beforeEach, afterEach } from "vitest";
import { mkdtempSync, rmSync, writeFileSync, mkdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { statusSubcommand, type ExecFn } from "../src/deploy.js";
import { acquireDeployLock } from "../src/lock.js";

describe("statusSubcommand", () => {
  let tempDir: string;
  let serviceDir: string;

  beforeEach(() => {
    tempDir = mkdtempSync(join(tmpdir(), "lgtm-mono-status-test-"));
    serviceDir = join(tempDir, "service");
    mkdirSync(serviceDir, { recursive: true });
  });

  afterEach(() => {
    rmSync(tempDir, { recursive: true, force: true });
  });

  it("handles missing files gracefully", async () => {
    const exec: ExecFn = vi.fn(async (cmd: string) => {
      if (cmd === "systemctl") return { exitCode: 3, stdout: "inactive\n", stderr: "" };
      if (cmd === "docker") return { exitCode: 1, stdout: "", stderr: "no such container" };
      return { exitCode: 0, stdout: "", stderr: "" };
    });

    const res = await statusSubcommand({
      serviceDir,
      env: { serviceDir, exec },
    });

    expect(res.deployed).toBeNull();
    expect(res.owned).toBeNull();
    expect(res.service).toBe("inactive");
    expect(res.container).toBeNull();
    expect(res.ceilingReposCount).toBeNull();
    expect(res.lockHolder).toBeNull();
  });

  it("reports deployed, owned, ceiling count, service, container, and lock holder", async () => {
    const sha = "0123456789abcdef0123456789abcdef01234567";
    writeFileSync(
      join(serviceDir, "deployed.json"),
      JSON.stringify({
        sha,
        sha12: sha.slice(0, 12),
        image: `lgtm-mono:${sha.slice(0, 12)}`,
        deployedAt: "2026-12-05T12:00:00.000Z",
        previous: null,
        capabilities: ["requestOrgs"],
      }),
    );

    mkdirSync(join(serviceDir, "config"), { recursive: true });
    writeFileSync(
      join(serviceDir, "config", "owned-repos.json"),
      JSON.stringify({ version: 1, repos: ["food-truck/mono", "food-truck/tempo"] }),
    );

    writeFileSync(
      join(serviceDir, "deployed-ceiling.json"),
      JSON.stringify({ repos: { "a/b": {}, "c/d": {}, "e/f": {} } }),
    );

    const release = acquireDeployLock(serviceDir, "deploy --sha foo");

    try {
      const exec: ExecFn = vi.fn(async (cmd: string) => {
        if (cmd === "systemctl") return { exitCode: 0, stdout: "active\n", stderr: "" };
        if (cmd === "docker") return { exitCode: 0, stdout: "running lgtm-mono:0123456789ab\n", stderr: "" };
        return { exitCode: 0, stdout: "", stderr: "" };
      });

      const res = await statusSubcommand({
        serviceDir,
        env: { serviceDir, exec },
      });

      expect(res.deployed?.sha).toBe(sha);
      expect(res.owned?.repos).toEqual(["food-truck/mono", "food-truck/tempo"]);
      expect(res.service).toBe("active");
      expect(res.container).toBe("running lgtm-mono:0123456789ab");
      expect(res.ceilingReposCount).toBe(3);
      expect(res.lockHolder).not.toBeNull();
      expect(res.lockHolder?.pid).toBe(process.pid);
      expect(res.lockHolder?.command).toBe("deploy --sha foo");
    } finally {
      release();
    }
  });
});
