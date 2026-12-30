import { describe, it, expect, vi, beforeEach, afterEach } from "vitest";
import { mkdtempSync, rmSync, existsSync, readFileSync, writeFileSync, mkdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { deploySubcommand, type MonoServiceEnv, type ExecFn } from "../src/deploy.js";

describe("deploySubcommand", () => {
  let tempDir: string;
  let serviceDir: string;

  const fullSha = "0123456789abcdef0123456789abcdef01234567";
  const sha12 = "0123456789ab";
  let orgConfigFile: string;
  let savedOrgConfigEnv: string | undefined;

  beforeEach(() => {
    tempDir = mkdtempSync(join(tmpdir(), "lgtm-mono-deploy-test-"));
    serviceDir = join(tempDir, "service");
    mkdirSync(serviceDir, { recursive: true });
    orgConfigFile = join(tempDir, "org_config");
    writeFileSync(orgConfigFile, JSON.stringify({ mono_repo: "example-org/mono", lgtm_tree: "services/review" }));
    savedOrgConfigEnv = process.env.WORKSTATION_ORG_CONFIG;
    process.env.WORKSTATION_ORG_CONFIG = orgConfigFile;
  });

  afterEach(() => {
    if (savedOrgConfigEnv === undefined) delete process.env.WORKSTATION_ORG_CONFIG;
    else process.env.WORKSTATION_ORG_CONFIG = savedOrgConfigEnv;
    rmSync(tempDir, { recursive: true, force: true });
  });

  function makeMockExec(
    overrides: Record<string, { exitCode: number; stdout?: string; stderr?: string }> = {},
    hooks: { onTar?: (treeDir: string) => void } = {},
  ): { exec: ExecFn; calls: { cmd: string; args: string[]; options?: any }[] } {
    const calls: { cmd: string; args: string[]; options?: any }[] = [];
    let stagedTreeDir: string | null = null;

    const exec: ExecFn = vi.fn(async (cmd: string, args: string[], options?: any) => {
      calls.push({ cmd, args, options });
      const fullCmd = `${cmd} ${args.join(" ")}`;

      for (const [pattern, res] of Object.entries(overrides)) {
        if (fullCmd.includes(pattern)) {
          return { exitCode: res.exitCode, stdout: res.stdout ?? "", stderr: res.stderr ?? "" };
        }
      }

      if (cmd === "gh" && args[1] === "repos/example-org/mono/commits/main") {
        return { exitCode: 0, stdout: `${fullSha}\n`, stderr: "" };
      }
      if (cmd === "gh" && args[1]?.includes("compare")) {
        return { exitCode: 0, stdout: "identical\n", stderr: "" };
      }

      if (cmd === "git") {
        if (args.includes("init")) return { exitCode: 0, stdout: "", stderr: "" };
        if (args.includes("config")) return { exitCode: 0, stdout: "", stderr: "" };
        if (args.includes("fetch")) return { exitCode: 0, stdout: "", stderr: "" };
        if (args.includes("rev-parse") && args.some((a) => a.includes("^{commit}"))) {
          return { exitCode: 0, stdout: `${fullSha}\n`, stderr: "" };
        }
      }

      if (cmd === "bash") {
        if (args.some((a) => a.includes("archive"))) {
          const buildDir = args[args.length - 1];
          stagedTreeDir = join(buildDir, ...args[args.length - 2].split("/"));
          mkdirSync(stagedTreeDir, { recursive: true });
          return { exitCode: 0, stdout: "", stderr: "" };
        }
        if (args.some((a) => a.includes("port-test-container.sh"))) {
          return { exitCode: 0, stdout: "H4sIC...", stderr: "" };
        }
      }

      if (cmd === "tar") {
        if (stagedTreeDir) {
          mkdirSync(join(stagedTreeDir, "dist"), { recursive: true });
          writeFileSync(join(stagedTreeDir, "dist", "service.js"), "const s = process.env.LGTM_GOOSE_CREDENTIALS_FILE;");
          writeFileSync(join(stagedTreeDir, "dist", "queryCli.js"), "console.log('query');");
          writeFileSync(join(stagedTreeDir, "dist", "ownedRepos.js"), "export function requestOrgs() {}");
          mkdirSync(join(stagedTreeDir, "container"), { recursive: true });
          writeFileSync(join(stagedTreeDir, "container", "Dockerfile"), "FROM node:26.12.1-slim\n");
          mkdirSync(join(stagedTreeDir, "ceiling"), { recursive: true });
          writeFileSync(
            join(stagedTreeDir, "ceiling", "lgtm.json"),
            JSON.stringify({ repos: { "example-org/mono": {} } }),
          );
          hooks.onTar?.(stagedTreeDir);
        }
        return { exitCode: 0, stdout: "", stderr: "" };
      }

      if (cmd === "docker") {
        if (args[0] === "image" && args[1] === "inspect") {
          return { exitCode: 0, stdout: "{}", stderr: "" };
        }
        if (args[0] === "build") {
          return { exitCode: 0, stdout: `Built lgtm-mono:${sha12}\n`, stderr: "" };
        }
        if (args[0] === "run") {
          return { exitCode: 0, stdout: "OK\n", stderr: "" };
        }
        if (args[0] === "create") {
          return { exitCode: 0, stdout: `lgtm-pin-mono-${sha12}\n`, stderr: "" };
        }
        if (args[0] === "rm") {
          return { exitCode: 0, stdout: "", stderr: "" };
        }
        if (args[0] === "image" && args[1] === "ls") {
          return { exitCode: 0, stdout: `img1\tlgtm-mono:${sha12}\n`, stderr: "" };
        }
        if (args[0] === "inspect") {
          return { exitCode: 0, stdout: `running lgtm-mono:${sha12} 2026-12-05T10:00:00Z\n`, stderr: "" };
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

  it("deploy never invokes git against ~/projects/mono, uses dedicated bare repo with GIT_NO_REPLACE_OBJECTS=1", async () => {
    const { exec, calls } = makeMockExec();
    mkdirSync(join(serviceDir, "config"), { recursive: true });
    writeFileSync(join(serviceDir, "config", "owned-repos.json"), JSON.stringify({ version: 1, repos: [] }));

    await deploySubcommand({
      sha: fullSha,
      serviceDir,
      env: { serviceDir, exec, healthCheckPollIntervalMs: 10, healthCheckStableWindowSec: 0 },
    });

    const monoGit = join(serviceDir, "mono.git");
    const gitCalls = calls.filter((c) => c.cmd === "git");
    expect(gitCalls.length).toBeGreaterThan(0);
    for (const c of gitCalls) {
      expect(c.args.join(" ")).not.toContain("projects/mono");
      if (c.args[0].startsWith("--git-dir=")) {
        expect(c.args[0]).toBe(`--git-dir=${monoGit}`);
        expect(c.args[1]).toBe("-c");
        expect(c.args[2]).toBe("core.hooksPath=/dev/null");
        expect(c.args[3]).toBe("-c");
        expect(c.args[4]).toBe("protocol.file.allow=never");
        expect(c.options?.env?.GIT_NO_REPLACE_OBJECTS).toBe("1");
      }
    }
  });

  it("takes the remote, both gh api calls and the archive path from the org config", async () => {
    writeFileSync(orgConfigFile, JSON.stringify({ mono_repo: "other-org/monorepo", lgtm_tree: "apps/lgtm-review" }));
    const { exec, calls } = makeMockExec({
      "repos/other-org/monorepo/commits/main": { exitCode: 0, stdout: `${fullSha}\n` },
    });
    mkdirSync(join(serviceDir, "config"), { recursive: true });
    writeFileSync(join(serviceDir, "config", "owned-repos.json"), JSON.stringify({ version: 1, repos: [] }));

    await deploySubcommand({
      serviceDir,
      env: { serviceDir, exec, healthCheckPollIntervalMs: 10, healthCheckStableWindowSec: 0 },
    });

    const originUrl = calls.find((c) => c.cmd === "git" && c.args.includes("remote.origin.url"));
    expect(originUrl?.args).toContain("https://github.com/other-org/monorepo.git");
    const ghCalls = calls.filter((c) => c.cmd === "gh").map((c) => c.args[1]);
    expect(ghCalls).toEqual([
      "repos/other-org/monorepo/commits/main",
      `repos/other-org/monorepo/compare/${fullSha}...main`,
    ]);
    const archive = calls.find((c) => c.cmd === "bash" && c.args.some((a) => a.includes("archive")));
    expect(archive).toBeDefined();
    // The tree is a positional argument of bash -c, never spliced into the script; buildDir stays last.
    expect(archive!.args[1]).not.toContain("apps/lgtm-review");
    expect(archive!.args[1]).toContain('archive "$2" "$3" | tar -x -C "$4"');
    expect(archive!.args.slice(2, 6)).toEqual(["_", join(serviceDir, "mono.git"), fullSha, "apps/lgtm-review"]);
    expect(archive!.args[archive!.args.length - 1]).toMatch(new RegExp(`/build/${sha12}\\.[0-9a-f]{8}$`));
    // The port-test container is pointed at the tree inside the export.
    const pt = calls.find((c) => c.cmd === "bash" && c.args.some((a) => a.includes("port-test-container.sh")));
    expect(pt!.args[pt!.args.indexOf("--tree") + 1]).toMatch(/\/build\/[^/]+\/apps\/lgtm-review$/);
  });

  it("reads the org config before any side effect, via env.orgConfigPath too", async () => {
    const { exec, calls } = makeMockExec();
    const missing = join(tempDir, "no-such-org-config");
    await expect(
      deploySubcommand({ sha: fullSha, serviceDir, env: { serviceDir, exec, orgConfigPath: missing } }),
    ).rejects.toThrow(`org config: key 'mono_repo' cannot be read: the org config file is missing or unreadable (ENOENT) (file ${missing})`);
    expect(calls).toEqual([]);
    expect(existsSync(join(serviceDir, "mono.git"))).toBe(false);
  });

  it.each([
    ["is not valid JSON", "{not json", /key 'mono_repo' cannot be read: the org config file is not valid JSON/],
    ["lacks lgtm_tree", JSON.stringify({ mono_repo: "example-org/mono" }), /key 'lgtm_tree' is missing/],
    ["has a traversing lgtm_tree", JSON.stringify({ mono_repo: "example-org/mono", lgtm_tree: "../x" }), /key 'lgtm_tree' must be a relative path/],
    ["has a bad mono_repo", JSON.stringify({ mono_repo: "no-slash", lgtm_tree: "a/b" }), /key 'mono_repo' must look like/],
  ])("deploy fails loudly, before git init, when the org config %s", async (_name, body, re) => {
    writeFileSync(orgConfigFile, body);
    const { exec, calls } = makeMockExec();
    await expect(deploySubcommand({ sha: fullSha, serviceDir, env: { serviceDir, exec } })).rejects.toThrow(re);
    await expect(deploySubcommand({ sha: fullSha, serviceDir, env: { serviceDir, exec } })).rejects.toThrow(orgConfigFile);
    expect(calls).toEqual([]);
    expect(existsSync(join(serviceDir, "mono.git"))).toBe(false);
  });

  it("fails if git config fails", async () => {
    const { exec } = makeMockExec({
      "config remote.origin.url": { exitCode: 1, stderr: "config failed" },
    });
    await expect(
      deploySubcommand({
        sha: fullSha,
        serviceDir,
        env: { serviceDir, exec },
      }),
    ).rejects.toThrow(/Failed to configure git remote\.origin\.url/);
  });

  it("refuses a sha whose compare status is behind/diverged/error", async () => {
    const { exec } = makeMockExec({
      "compare": { exitCode: 0, stdout: "behind\n" },
    });
    await expect(
      deploySubcommand({
        sha: fullSha,
        serviceDir,
        env: { serviceDir, exec },
      }),
    ).rejects.toThrow(/only merged mono commits run/);

    const { exec: execDiverged } = makeMockExec({
      "compare": { exitCode: 0, stdout: "diverged\n" },
    });
    await expect(
      deploySubcommand({
        sha: fullSha,
        serviceDir,
        env: { serviceDir, exec: execDiverged },
      }),
    ).rejects.toThrow(/only merged mono commits run/);

    const { exec: execErr } = makeMockExec({
      "compare": { exitCode: 1, stderr: "API rate limit exceeded" },
    });
    await expect(
      deploySubcommand({
        sha: fullSha,
        serviceDir,
        env: { serviceDir, exec: execErr },
      }),
    ).rejects.toThrow(/Failed to check compare status/);
  });

  it("refuses bad sha string", async () => {
    const { exec } = makeMockExec();
    await expect(
      deploySubcommand({
        sha: "bad-sha",
        serviceDir,
        env: { serviceDir, exec },
      }),
    ).rejects.toThrow(/40-character hex/);
  });

  it("refuses when port-test image is missing", async () => {
    const { exec } = makeMockExec({
      "docker image inspect lgtm-port-test:26.12.1-git": {
        exitCode: 1,
        stderr: "No such image",
      },
    });
    await expect(
      deploySubcommand({
        sha: fullSha,
        serviceDir,
        env: { serviceDir, exec },
      }),
    ).rejects.toThrow(/Port-test image lgtm-port-test:26.12.1-git missing; run 'lgtm-mono port-test-image'/);
  });

  it("refuses when port-test container fails", async () => {
    const { exec } = makeMockExec({
      "port-test-container.sh": {
        exitCode: 9,
        stderr: "== /tmp/t.log\n1 test failed",
      },
    });
    await expect(
      deploySubcommand({
        sha: fullSha,
        serviceDir,
        env: { serviceDir, exec },
      }),
    ).rejects.toThrow(/Build and test in port-test container failed/);
  });

  it("refuses when dist/service.js lacks LGTM_GOOSE_CREDENTIALS_FILE", async () => {
    const { exec } = makeMockExec({}, {
      onTar: (treeDir) => {
        writeFileSync(join(treeDir, "dist", "service.js"), "const noCreds = true;");
      },
    });

    await expect(
      deploySubcommand({
        sha: fullSha,
        serviceDir,
        env: { serviceDir, exec },
      }),
    ).rejects.toThrow(/predates LGTM_GOOSE_CREDENTIALS_FILE/);
  });

  it("refuses when container/Dockerfile is missing", async () => {
    const { exec } = makeMockExec({}, {
      onTar: (treeDir) => {
        rmSync(join(treeDir, "container", "Dockerfile"), { force: true });
      },
    });

    await expect(
      deploySubcommand({
        sha: fullSha,
        serviceDir,
        env: { serviceDir, exec },
      }),
    ).rejects.toThrow(/^mono 0123456789abcdef0123456789abcdef01234567 predates container\/; to go back to the retained previous image use 'lgtm-mono rollback'$/);
  });

  it("builds with -f container/Dockerfile and context = tree, writes deployed-ceiling.json", async () => {
    const { exec, calls } = makeMockExec();
    mkdirSync(join(serviceDir, "config"), { recursive: true });
    writeFileSync(join(serviceDir, "config", "owned-repos.json"), JSON.stringify({ version: 1, repos: [] }));

    const record = await deploySubcommand({
      sha: fullSha,
      serviceDir,
      env: { serviceDir, exec, tooling: "test-tooling", healthCheckPollIntervalMs: 10, healthCheckStableWindowSec: 0 },
    });

    expect(record.sha).toBe(fullSha);
    expect(record.sha12).toBe(sha12);
    expect(record.tooling).toBe("test-tooling");
    expect(record.capabilities).toEqual(["requestOrgs"]);

    const buildCall = calls.find((c) => c.cmd === "docker" && c.args[0] === "build");
    expect(buildCall).toBeDefined();
    expect(buildCall!.args).toContain("-f");
    expect(buildCall!.args).toContain("container/Dockerfile");
    expect(buildCall!.args).toContain(`lgtm-mono:${sha12}`);
    expect(buildCall!.args).toContain("--label");
    expect(buildCall!.args).toContain(`lgtm-mono.tooling=test-tooling`);
    expect(buildCall!.args).toContain(".");

    const shaCeilingFile = join(serviceDir, "ceilings", `${sha12}.json`);
    expect(existsSync(shaCeilingFile)).toBe(true);
    expect(JSON.parse(readFileSync(shaCeilingFile, "utf-8"))).toEqual({
      repos: { "example-org/mono": {} },
    });

    const ceilingFile = join(serviceDir, "deployed-ceiling.json");
    expect(existsSync(ceilingFile)).toBe(true);
    expect(JSON.parse(readFileSync(ceilingFile, "utf-8"))).toEqual({
      repos: { "example-org/mono": {} },
    });

    const deployedFile = join(serviceDir, "deployed.json");
    expect(existsSync(deployedFile)).toBe(true);
    expect(JSON.parse(readFileSync(deployedFile, "utf-8")).sha).toBe(fullSha);

    const historyFile = join(serviceDir, "history.jsonl");
    expect(existsSync(historyFile)).toBe(true);
    expect(JSON.parse(readFileSync(historyFile, "utf-8").trim()).sha).toBe(fullSha);
  });

  it("--stage-only writes ceilings/<sha12>.json but no deployed.json or deployed-ceiling.json, does not restart, and prints record", async () => {
    const { exec, calls } = makeMockExec();
    const logs: string[] = [];

    const record = await deploySubcommand({
      sha: fullSha,
      stageOnly: true,
      serviceDir,
      env: { serviceDir, exec, log: (m) => logs.push(m) },
    });

    expect(record.sha).toBe(fullSha);
    expect(existsSync(join(serviceDir, "ceilings", `${sha12}.json`))).toBe(true);
    expect(existsSync(join(serviceDir, "deployed-ceiling.json"))).toBe(false);
    expect(existsSync(join(serviceDir, "deployed.json"))).toBe(false);
    expect(existsSync(join(serviceDir, "history.jsonl"))).toBe(false);
    expect(calls.some((c) => c.cmd === "sudo" && c.args.includes("restart"))).toBe(false);
    expect(logs.some((l) => l.includes(`lgtm-mono:${sha12}`))).toBe(true);
  });

  it("same-sha guard: redeploy of deployed sha keeps existing previous", async () => {
    const prevSha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    writeFileSync(
      join(serviceDir, "deployed.json"),
      JSON.stringify({
        sha: fullSha,
        sha12,
        image: `lgtm-mono:${sha12}`,
        deployedAt: new Date().toISOString(),
        previous: prevSha,
        capabilities: ["requestOrgs"],
      }),
    );

    const { exec } = makeMockExec();
    const record = await deploySubcommand({
      sha: fullSha,
      serviceDir,
      noRestart: true,
      env: { serviceDir, exec },
    });

    expect(record.previous).toBe(prevSha);
    const updated = JSON.parse(readFileSync(join(serviceDir, "deployed.json"), "utf-8"));
    expect(updated.previous).toBe(prevSha);
  });

  it("prune keeps current and previous images", async () => {
    const prevSha = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const prev12 = "bbbbbbbbbbbb";
    writeFileSync(
      join(serviceDir, "deployed.json"),
      JSON.stringify({
        sha: prevSha,
        sha12: prev12,
        image: `lgtm-mono:${prev12}`,
        deployedAt: new Date().toISOString(),
        previous: null,
        capabilities: ["requestOrgs"],
      }),
    );

    mkdirSync(join(serviceDir, "ceilings"), { recursive: true });
    writeFileSync(join(serviceDir, "ceilings", `${sha12}.json`), "{}");
    writeFileSync(join(serviceDir, "ceilings", `${prev12}.json`), "{}");
    writeFileSync(join(serviceDir, "ceilings", "cccccccccccc.json"), "{}");

    const { exec, calls } = makeMockExec({
      "docker image ls": {
        exitCode: 0,
        stdout: [
          `id1\tlgtm-mono:${sha12}`,
          `id2\tlgtm-mono:${prev12}`,
          `id3\tlgtm-mono:cccccccccccc`,
        ].join("\n"),
      },
    });

    await deploySubcommand({
      sha: fullSha,
      serviceDir,
      noRestart: true,
      env: { serviceDir, exec },
    });

    const rmCalls = calls.filter((c) => c.cmd === "docker" && c.args[0] === "image" && c.args[1] === "rm");
    expect(rmCalls.some((c) => c.args.includes("lgtm-mono:cccccccccccc"))).toBe(true);
    expect(rmCalls.some((c) => c.args.includes(`lgtm-mono:${sha12}`))).toBe(false);
    expect(rmCalls.some((c) => c.args.includes(`lgtm-mono:${prev12}`))).toBe(false);

    // Ceilings pruned
    expect(existsSync(join(serviceDir, "ceilings", "cccccccccccc.json"))).toBe(false);
    expect(existsSync(join(serviceDir, "ceilings", `${sha12}.json`))).toBe(true);
    expect(existsSync(join(serviceDir, "ceilings", `${prev12}.json`))).toBe(true);
  });

  it("health-check failure exits non-zero if container fails to reach running status", async () => {
    mkdirSync(join(serviceDir, "config"), { recursive: true });
    writeFileSync(join(serviceDir, "config", "owned-repos.json"), JSON.stringify({ version: 1, repos: [] }));

    const { exec } = makeMockExec({
      "docker inspect": {
        exitCode: 0,
        stdout: "created lgtm-mono:old 2026-12-05T10:00:00Z\n",
      },
    });

    await expect(
      deploySubcommand({
        sha: fullSha,
        serviceDir,
        env: {
          serviceDir,
          exec,
          healthCheckTimeoutSec: 0,
          healthCheckPollIntervalMs: 10,
        },
      }),
    ).rejects.toThrow(/Post-restart health check failed/);
  });

  it("health-check fails if container crash-loops (StartedAt changes during window)", async () => {
    mkdirSync(join(serviceDir, "config"), { recursive: true });
    writeFileSync(join(serviceDir, "config", "owned-repos.json"), JSON.stringify({ version: 1, repos: [] }));

    let count = 0;
    const { exec } = makeMockExec();
    const customExec: ExecFn = async (cmd, args, options) => {
      if (cmd === "docker" && args[0] === "inspect" && args[1] === "-f") {
        count++;
        // StartedAt changes on each call
        return { exitCode: 0, stdout: `running lgtm-mono:${sha12} 2026-12-05T10:00:0${count}Z\n`, stderr: "" };
      }
      return exec(cmd, args, options);
    };

    await expect(
      deploySubcommand({
        sha: fullSha,
        serviceDir,
        env: {
          serviceDir,
          exec: customExec,
          healthCheckTimeoutSec: 0.05,
          healthCheckStableWindowSec: 0.1,
          healthCheckPollIntervalMs: 10,
        },
      }),
    ).rejects.toThrow(/did not remain stably running/);
  });

  it("health-check succeeds when container is running with unchanged StartedAt across window", async () => {
    mkdirSync(join(serviceDir, "config"), { recursive: true });
    writeFileSync(join(serviceDir, "config", "owned-repos.json"), JSON.stringify({ version: 1, repos: [] }));

    const { exec } = makeMockExec({
      "docker inspect": {
        exitCode: 0,
        stdout: `running lgtm-mono:${sha12} 2026-12-05T10:00:00Z\n`,
      },
    });

    const record = await deploySubcommand({
      sha: fullSha,
      serviceDir,
      env: {
        serviceDir,
        exec,
        healthCheckTimeoutSec: 1,
        healthCheckStableWindowSec: 0.02,
        healthCheckPollIntervalMs: 10,
      },
    });

    expect(record.sha).toBe(fullSha);
  });
});
