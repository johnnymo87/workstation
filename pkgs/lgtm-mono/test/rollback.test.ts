import { describe, it, expect, vi, beforeEach, afterEach } from "vitest";
import { mkdtempSync, rmSync, existsSync, readFileSync, writeFileSync, mkdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { rollbackSubcommand, type MonoServiceEnv, type ExecFn } from "../src/deploy.js";

describe("rollbackSubcommand", () => {
  let tempDir: string;
  let serviceDir: string;

  const currentSha = "1111111111111111111111111111111111111111";
  const currentSha12 = "111111111111";
  const targetSha = "2222222222222222222222222222222222222222";
  const targetSha12 = "222222222222";

  beforeEach(() => {
    tempDir = mkdtempSync(join(tmpdir(), "lgtm-mono-rollback-test-"));
    serviceDir = join(tempDir, "service");
    mkdirSync(serviceDir, { recursive: true });
    mkdirSync(join(serviceDir, "config"), { recursive: true });
  });

  afterEach(() => {
    rmSync(tempDir, { recursive: true, force: true });
  });

  function setupDeployed(previous: string | null = targetSha) {
    writeFileSync(
      join(serviceDir, "deployed.json"),
      JSON.stringify({
        sha: currentSha,
        sha12: currentSha12,
        image: `lgtm-mono:${currentSha12}`,
        deployedAt: "2026-12-05T10:00:00.000Z",
        previous,
        capabilities: ["requestOrgs"],
      }),
    );
  }

  function setupHistory(targetCapabilities: string[] = ["requestOrgs"]) {
    const lines = [
      JSON.stringify({
        sha: targetSha,
        sha12: targetSha12,
        image: `lgtm-mono:${targetSha12}`,
        tooling: "pkg-target",
        deployedAt: "2026-12-04T10:00:00.000Z",
        previous: null,
        capabilities: targetCapabilities,
      }),
      JSON.stringify({
        sha: currentSha,
        sha12: currentSha12,
        image: `lgtm-mono:${currentSha12}`,
        tooling: "pkg-current",
        deployedAt: "2026-12-05T10:00:00.000Z",
        previous: targetSha,
        capabilities: ["requestOrgs"],
      }),
    ];
    writeFileSync(join(serviceDir, "history.jsonl"), lines.join("\n") + "\n");
  }

  function makeMockExec(
    overrides: Record<string, { exitCode: number; stdout?: string; stderr?: string }> = {},
  ): { exec: ExecFn; calls: { cmd: string; args: string[]; options?: any }[] } {
    const calls: { cmd: string; args: string[]; options?: any }[] = [];
    const exec: ExecFn = vi.fn(async (cmd: string, args: string[], options?: any) => {
      calls.push({ cmd, args, options });
      const fullCmd = `${cmd} ${args.join(" ")}`;

      for (const [pattern, res] of Object.entries(overrides)) {
        if (fullCmd.includes(pattern)) {
          return { exitCode: res.exitCode, stdout: res.stdout ?? "", stderr: res.stderr ?? "" };
        }
      }

      if (cmd === "docker") {
        if (args[0] === "image" && args[1] === "inspect") {
          return { exitCode: 0, stdout: "{}", stderr: "" };
        }
        if (args[0] === "inspect") {
          return { exitCode: 0, stdout: `running lgtm-mono:${targetSha12} 2026-12-05T10:00:00Z\n`, stderr: "" };
        }
      }
      if (cmd === "systemctl") {
        if (args[0] === "cat") return { exitCode: 0, stdout: "# installed\n", stderr: "" };
        if (args[0] === "is-active") return { exitCode: 0, stdout: "active\n", stderr: "" };
      }
      if (cmd === "sudo") {
        return { exitCode: 0, stdout: "", stderr: "" };
      }

      return { exitCode: 0, stdout: "", stderr: "" };
    });

    return { exec, calls };
  }

  it("refuses if deployed.json has no previous", async () => {
    setupDeployed(null);
    setupHistory();
    const { exec } = makeMockExec();

    await expect(
      rollbackSubcommand({
        serviceDir,
        env: { serviceDir, exec },
      }),
    ).rejects.toThrow(/No previous deployment found in deployed\.json to roll back to/);
  });

  it("refuses if target docker image is missing locally", async () => {
    setupDeployed(targetSha);
    setupHistory();
    const { exec } = makeMockExec({
      "docker image inspect": { exitCode: 1, stderr: "No such image" },
    });

    await expect(
      rollbackSubcommand({
        serviceDir,
        env: { serviceDir, exec },
      }),
    ).rejects.toThrow(/Rollback image lgtm-mono:222222222222 not found locally/);
  });

  it("happy path: reconstructs history, swaps previous, appends history with rollback=true, does not prune, restores ceiling", async () => {
    setupDeployed(targetSha);
    setupHistory(["requestOrgs"]);
    writeFileSync(
      join(serviceDir, "config", "owned-repos.json"),
      JSON.stringify({ version: 1, repos: ["example-org/mono"], requestOrgs: ["example-org"] }),
    );

    // Write ceiling for target
    mkdirSync(join(serviceDir, "ceilings"), { recursive: true });
    writeFileSync(
      join(serviceDir, "ceilings", `${targetSha12}.json`),
      JSON.stringify({ repos: { "target/repo": {} } }),
    );

    const { exec, calls } = makeMockExec();

    const record = await rollbackSubcommand({
      serviceDir,
      env: { serviceDir, exec, healthCheckPollIntervalMs: 10, healthCheckStableWindowSec: 0 },
    });

    expect(record.sha).toBe(targetSha);
    expect(record.sha12).toBe(targetSha12);
    expect(record.previous).toBe(currentSha);
    expect(record.capabilities).toEqual(["requestOrgs"]);
    expect(record.tooling).toBe("pkg-target");

    // deployed-ceiling.json restored
    const ceiling = JSON.parse(readFileSync(join(serviceDir, "deployed-ceiling.json"), "utf-8"));
    expect(ceiling).toEqual({ repos: { "target/repo": {} } });

    // deployed.json updated
    const deployed = JSON.parse(readFileSync(join(serviceDir, "deployed.json"), "utf-8"));
    expect(deployed.sha).toBe(targetSha);
    expect(deployed.previous).toBe(currentSha);

    // history.jsonl appended with rollback: true
    const historyLines = readFileSync(join(serviceDir, "history.jsonl"), "utf-8").trim().split("\n");
    const lastLine = JSON.parse(historyLines[historyLines.length - 1]);
    expect(lastLine.sha).toBe(targetSha);
    expect(lastLine.rollback).toBe(true);

    // Verify restart was called
    expect(calls.some((c) => c.cmd === "sudo" && c.args.includes("restart"))).toBe(true);

    // Verify image pruning was NOT called
    expect(calls.some((c) => c.cmd === "docker" && c.args[0] === "image" && c.args[1] === "rm")).toBe(false);
  });

  it("works with the org config secret missing", async () => {
    const saved = process.env.WORKSTATION_ORG_CONFIG;
    process.env.WORKSTATION_ORG_CONFIG = join(tempDir, "no-such-org-config");
    try {
      setupDeployed(targetSha);
      setupHistory(["requestOrgs"]);
      const { exec } = makeMockExec();
      const record = await rollbackSubcommand({
        serviceDir,
        env: { serviceDir, exec, healthCheckPollIntervalMs: 10, healthCheckStableWindowSec: 0 },
      });
      expect(record.sha).toBe(targetSha);
    } finally {
      if (saved === undefined) delete process.env.WORKSTATION_ORG_CONFIG;
      else process.env.WORKSTATION_ORG_CONFIG = saved;
    }
  });

  it("warns if ceiling file is absent on rollback", async () => {
    setupDeployed(targetSha);
    setupHistory(["requestOrgs"]);
    const { exec } = makeMockExec();
    const logs: string[] = [];

    await rollbackSubcommand({
      serviceDir,
      env: { serviceDir, exec, log: (m) => logs.push(m), healthCheckPollIntervalMs: 10, healthCheckStableWindowSec: 0 },
    });

    expect(logs.some((l) => l.includes("WARNING: ceiling file for rollback target") && l.includes("not found"))).toBe(true);
  });

  it("refuses if owned-repos.json has requestOrgs and target lacks capability, unless --allow-drop-request-orgs; logs re-arm command", async () => {
    setupDeployed(targetSha);
    setupHistory([]); // target lacks requestOrgs capability
    const ownedFile = join(serviceDir, "config", "owned-repos.json");
    writeFileSync(
      ownedFile,
      JSON.stringify({ version: 1, repos: ["example-org/mono"], requestOrgs: ["example-org", "other-org"] }),
    );

    const { exec } = makeMockExec();

    // Refusal without flag
    await expect(
      rollbackSubcommand({
        serviceDir,
        env: { serviceDir, exec },
      }),
    ).rejects.toThrow(/Pass --allow-drop-request-orgs to drop requestOrgs and proceed/);

    // Success with flag, dropping requestOrgs and printing re-arm command
    const logs: string[] = [];
    const record = await rollbackSubcommand({
      allowDropRequestOrgs: true,
      serviceDir,
      env: { serviceDir, exec, log: (m) => logs.push(m), healthCheckPollIntervalMs: 10, healthCheckStableWindowSec: 0 },
    });

    expect(record.sha).toBe(targetSha);
    const updatedOwned = JSON.parse(readFileSync(ownedFile, "utf-8"));
    expect(updatedOwned.requestOrgs).toBeUndefined();
    expect(updatedOwned.repos).toEqual(["example-org/mono"]);
    expect(logs.some((l) => l.includes("lgtm-mono owned --write --request-orgs example-org,other-org"))).toBe(true);
  });
});
