import {
  appendFileSync,
  chmodSync,
  existsSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { randomBytes } from "node:crypto";
import { spawn } from "node:child_process";
import { resolveMonoServiceDir } from "./paths.js";
import { log as defaultLog } from "./log.js";
import { readDeployLock, type LockInfo } from "./lock.js";
import { getLgtmTree, getMonoRepo } from "./orgConfig.js";

export interface DeployedRecord {
  sha: string;
  sha12: string;
  image: string;
  tooling?: string;
  lgtmCommit?: string;
  deployedAt: string;
  previous: string | null;
  capabilities: string[];
  rollback?: boolean;
}

export interface OwnedReposFile {
  version: 1;
  repos: string[];
  requestOrgs?: string[];
}

export interface OwnedResult {
  repos: string[];
  requestOrgs?: string[];
  wrote: boolean;
  changed: boolean;
}

export interface StatusResult {
  deployed: DeployedRecord | null;
  owned: OwnedReposFile | null;
  service: string | null;
  container: string | null;
  ceilingReposCount: number | null;
  lockHolder: LockInfo | null;
}

export interface ExecResult {
  stdout: string;
  stderr: string;
  exitCode: number;
}

export type ExecFn = (
  cmd: string,
  args: string[],
  options?: { cwd?: string; env?: Record<string, string | undefined>; timeout?: number },
) => Promise<ExecResult>;

export interface MonoServiceEnv {
  serviceDir?: string;
  stateDir?: string;
  now?: number;
  log?: (msg: string) => void;
  exec?: ExecFn;
  storeDir?: string;
  portTestScript?: string;
  tooling?: string;
  healthCheckTimeoutSec?: number;
  healthCheckPollIntervalMs?: number;
  healthCheckStableWindowSec?: number;
  /** Org config file to read mono_repo and lgtm_tree from (deploy only); default WORKSTATION_ORG_CONFIG, then /run/secrets/org_config. */
  orgConfigPath?: string;
}

export async function runCmd(
  env: MonoServiceEnv | undefined,
  cmd: string,
  args: string[],
  options?: { cwd?: string; env?: Record<string, string | undefined>; timeout?: number },
): Promise<ExecResult> {
  if (env?.exec) {
    return env.exec(cmd, args, options);
  }

  return new Promise((res, rej) => {
    const proc = spawn(cmd, args, {
      cwd: options?.cwd,
      env: options?.env ? { ...process.env, ...options.env } : process.env,
    });

    let stdout = "";
    let stderr = "";

    proc.stdout?.on("data", (d) => {
      stdout += d.toString();
    });
    proc.stderr?.on("data", (d) => {
      stderr += d.toString();
    });

    proc.on("error", (err) => {
      rej(err);
    });

    proc.on("close", (code) => {
      res({
        exitCode: code ?? 1,
        stdout,
        stderr,
      });
    });
  });
}

function ensureDir0700(dir: string): void {
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  try {
    chmodSync(dir, 0o700);
  } catch {
    // ignore
  }
}

export function writeAtomic0600(filePath: string, content: string): void {
  const dir = join(filePath, "..");
  ensureDir0700(dir);
  const tmp = `${filePath}.tmp.${process.pid}.${Date.now()}`;
  writeFileSync(tmp, content, { mode: 0o600 });
  try {
    chmodSync(tmp, 0o600);
  } catch {
    // ignore
  }
  renameSync(tmp, filePath);
}

async function runGit(
  env: MonoServiceEnv | undefined,
  bareRepo: string,
  args: string[],
): Promise<ExecResult> {
  const gitArgs = [
    `--git-dir=${bareRepo}`,
    "-c",
    "core.hooksPath=/dev/null",
    "-c",
    "protocol.file.allow=never",
    ...args,
  ];
  return runCmd(env, "git", gitArgs, {
    env: { GIT_NO_REPLACE_OBJECTS: "1" },
  });
}

export async function waitForContainerHealthy(
  image: string,
  timeoutSec = 120,
  env?: MonoServiceEnv,
): Promise<void> {
  const start = Date.now();
  const pollMs = env?.healthCheckPollIntervalMs ?? 1000;
  const stableWindowSec = env?.healthCheckStableWindowSec ?? 30;
  const deadline = start + timeoutSec * 1000;

  let stableSince: number | null = null;
  let lastStartedAt: string | null = null;

  while (Date.now() <= deadline) {
    const res = await runCmd(env, "docker", [
      "inspect",
      "-f",
      "{{.State.Status}} {{.Config.Image}} {{.State.StartedAt}}",
      "lgtm-mono",
    ]);
    if (res.exitCode === 0) {
      const parts = res.stdout.trim().split(/\s+/);
      const status = parts[0];
      const runningImage = parts[1];
      const startedAt = parts[2];

      if (status === "running" && runningImage === image && startedAt) {
        const now = Date.now();
        if (lastStartedAt === startedAt && stableSince !== null) {
          if (now - stableSince >= stableWindowSec * 1000) {
            return;
          }
        } else {
          stableSince = now;
          lastStartedAt = startedAt;
          if (stableWindowSec <= 0) {
            return;
          }
        }
      } else {
        stableSince = null;
        lastStartedAt = null;
      }
    } else {
      stableSince = null;
      lastStartedAt = null;
    }
    await new Promise((r) => setTimeout(r, pollMs));
  }
  throw new Error(
    `Post-restart health check failed: container lgtm-mono did not remain stably running with image ${image} for ${stableWindowSec}s within ${timeoutSec}s`,
  );
}

export interface RestartSubcommandOptions {
  serviceDir?: string;
  env?: MonoServiceEnv;
}

export async function restartSubcommand(options: RestartSubcommandOptions): Promise<number> {
  const serviceDir = options.serviceDir ?? options.env?.serviceDir ?? resolveMonoServiceDir();
  const log = options.env?.log ?? defaultLog;

  const catRes = await runCmd(options.env, "systemctl", ["cat", "lgtm-mono.service"]);
  if (catRes.exitCode !== 0) {
    log("lgtm-mono.service is not installed; deployed but not started");
    return 0;
  }

  const ownedPath = join(serviceDir, "config", "owned-repos.json");
  if (!existsSync(ownedPath)) {
    log("owned-repos.json is missing: unit is not armed; deployed but not started");
    return 0;
  }

  log("Restarting lgtm-mono.service (blocks while old container drains up to ~40 min)...");
  const restartRes = await runCmd(options.env, "sudo", ["-n", "systemctl", "restart", "lgtm-mono.service"]);
  if (restartRes.exitCode !== 0) {
    throw new Error(
      `Failed to restart lgtm-mono.service (exit ${restartRes.exitCode}): ${restartRes.stderr.trim() || restartRes.stdout.trim()}`,
    );
  }

  return 0;
}

export interface DeploySubcommandOptions {
  sha?: string;
  store?: string;
  noRestart?: boolean;
  portTestScript?: string;
  stageOnly?: boolean;
  serviceDir?: string;
  env?: MonoServiceEnv;
}

async function pruneOldImages(
  env: MonoServiceEnv | undefined,
  serviceDir: string,
  currentSha12: string,
  previousSha: string | null,
  log: (msg: string) => void,
): Promise<void> {
  const keepSha12s = new Set<string>([currentSha12]);
  if (previousSha) {
    const prevSha12 = previousSha.slice(0, 12).toLowerCase();
    keepSha12s.add(prevSha12);
  }

  // Prune ceilings
  const ceilingsDir = join(serviceDir, "ceilings");
  if (existsSync(ceilingsDir)) {
    try {
      const files = readdirSync(ceilingsDir);
      for (const f of files) {
        if (f.endsWith(".json")) {
          const fSha12 = f.slice(0, -5).toLowerCase();
          if (!keepSha12s.has(fSha12)) {
            try {
              rmSync(join(ceilingsDir, f), { force: true });
            } catch {
              // ignore
            }
          }
        }
      }
    } catch {
      // ignore
    }
  }

  try {
    const imagesRes = await runCmd(env, "docker", [
      "image",
      "ls",
      "--filter",
      "label=lgtm-mono=1",
      "--format",
      "{{.ID}}\t{{.Repository}}:{{.Tag}}",
    ]);

    if (imagesRes.exitCode === 0 && imagesRes.stdout.trim()) {
      const keepTags = new Set<string>([`lgtm-mono:${currentSha12}`]);
      if (previousSha) {
        const prevSha12 = previousSha.slice(0, 12).toLowerCase();
        keepTags.add(`lgtm-mono:${prevSha12}`);
      }

      const lines = imagesRes.stdout.trim().split("\n");
      for (const line of lines) {
        const parts = line.split("\t");
        const id = parts[0]?.trim();
        const tag = parts[1]?.trim() ?? "";
        if (!tag) continue;

        if (!keepTags.has(tag)) {
          const tagSha12 = tag.split(":")[1];
          if (tagSha12 && !keepSha12s.has(tagSha12)) {
            try {
              await runCmd(env, "docker", ["rm", "-f", `lgtm-pin-mono-${tagSha12}`]);
            } catch {
              // ignore
            }
          }
          try {
            await runCmd(env, "docker", ["image", "rm", tag.includes("<none>") && id ? id : tag]);
          } catch {
            // ignore
          }
        }
      }
    }
  } catch (err) {
    log(`Prune failed: ${err instanceof Error ? err.message : String(err)}`);
  }
}

export async function deploySubcommand(options: DeploySubcommandOptions): Promise<DeployedRecord> {
  const serviceDir = options.serviceDir ?? options.env?.serviceDir ?? resolveMonoServiceDir();
  const log = options.env?.log ?? defaultLog;
  const env = options.env;

  // 0. The repo and tree come from the org config, before anything touches disk or the network.
  const orgOpts = { path: env?.orgConfigPath };
  const monoRepo = getMonoRepo(orgOpts);
  const lgtmTree = getLgtmTree(orgOpts);

  // 1. Bare repo trust anchor
  const bareRepo = join(serviceDir, "mono.git");
  if (!existsSync(bareRepo)) {
    ensureDir0700(bareRepo);
    const initRes = await runCmd(env, "git", ["init", "--bare", bareRepo], {
      env: { GIT_NO_REPLACE_OBJECTS: "1" },
    });
    if (initRes.exitCode !== 0) {
      throw new Error(`git init --bare failed: ${initRes.stderr.trim()}`);
    }
  }
  ensureDir0700(bareRepo);

  const configs: [string, string][] = [
    ["remote.origin.url", `https://github.com/${monoRepo}.git`],
    ["remote.origin.promisor", "true"],
    ["remote.origin.partialclonefilter", "blob:none"],
  ];
  for (const [key, val] of configs) {
    const res = await runGit(env, bareRepo, ["config", key, val]);
    if (res.exitCode !== 0) {
      throw new Error(`Failed to configure git ${key} in ${bareRepo}: ${res.stderr.trim()}`);
    }
  }

  // 2. Resolve target sha
  let sha: string;
  if (options.sha) {
    sha = options.sha.trim();
  } else {
    const ghRes = await runCmd(env, "gh", ["api", `repos/${monoRepo}/commits/main`, "--jq", ".sha"]);
    if (ghRes.exitCode !== 0) {
      throw new Error(`Failed to resolve mono main commit via gh: ${ghRes.stderr.trim()}`);
    }
    sha = ghRes.stdout.trim();
  }

  if (!/^[0-9a-f]{40}$/i.test(sha)) {
    throw new Error(`Invalid sha '${sha}': expected 40-character hex string`);
  }

  // Merged check
  const cmpRes = await runCmd(env, "gh", ["api", `repos/${monoRepo}/compare/${sha}...main`, "--jq", ".status"]);
  if (cmpRes.exitCode !== 0) {
    throw new Error(`Failed to check compare status for sha ${sha}: ${cmpRes.stderr.trim()}`);
  }
  const cmpStatus = cmpRes.stdout.trim();
  if (cmpStatus !== "identical" && cmpStatus !== "ahead") {
    throw new Error(
      `Refusing deploy: sha ${sha} compare status against main is '${cmpStatus}'; only merged mono commits run (port plan §14)`,
    );
  }

  // 3. Fetch
  const fetchRes = await runGit(env, bareRepo, ["fetch", "--no-tags", "--depth=1", "--filter=blob:none", "origin", sha]);
  if (fetchRes.exitCode !== 0) {
    throw new Error(`Failed to fetch sha ${sha} in ${bareRepo}: ${fetchRes.stderr.trim()}`);
  }
  const parseRes = await runGit(env, bareRepo, ["rev-parse", `${sha}^{commit}`]);
  if (parseRes.exitCode !== 0 || parseRes.stdout.trim().toLowerCase() !== sha.toLowerCase()) {
    throw new Error(`git rev-parse verification failed for sha ${sha}`);
  }

  // 4. Export the lgtm tree (lgtm_tree from the org config)
  const sha12 = sha.slice(0, 12).toLowerCase();
  const rand = randomBytes(4).toString("hex");
  const buildDir = join(serviceDir, "build", `${sha12}.${rand}`);
  ensureDir0700(buildDir);

  try {
    const exportRes = await runCmd(env, "bash", [
      "-c",
      'set -o pipefail; GIT_NO_REPLACE_OBJECTS=1 git --git-dir="$1" -c core.hooksPath=/dev/null -c protocol.file.allow=never archive "$2" "$3" | tar -x -C "$4"',
      "_",
      bareRepo,
      sha,
      lgtmTree,
      buildDir,
    ]);
    if (exportRes.exitCode !== 0) {
      throw new Error(`Failed to export the lgtm_tree path at sha ${sha}: ${exportRes.stderr.trim()}`);
    }

    const treeDir = join(buildDir, ...lgtmTree.split("/"));

    // 5. Inspect port-test image & run container build + test
    const inspectPt = await runCmd(env, "docker", ["image", "inspect", "lgtm-port-test:26.12.1-git"]);
    if (inspectPt.exitCode !== 0) {
      throw new Error("Port-test image lgtm-port-test:26.12.1-git missing; run 'lgtm-mono port-test-image' to build it");
    }

    const portTestScript =
      options.portTestScript ??
      options.env?.portTestScript ??
      "/home/dev/projects/eng-agent-platform/lanes/port-test-container.sh";
    const store = options.store ?? options.env?.storeDir ?? join(homedir(), ".local", "state", "s9-pnpm-store");

    const containerScript =
      'cp -R /store/pnpm /tmp/st && P="node /store/tool/node_modules/pnpm/bin/pnpm.mjs" && ' +
      "git init -q && git -c user.email=build@localhost -c user.name=build add -A >/dev/null && " +
      "git -c user.email=build@localhost -c user.name=build commit -qm build && " +
      "{ $P install --offline --frozen-lockfile --store-dir /tmp/st >/tmp/i.log 2>&1 && " +
      "$P build >/tmp/b.log 2>&1 && " +
      '$P exec vitest run --exclude "tests/substrate/**" >/tmp/t.log 2>&1; } || ' +
      '{ for f in /tmp/i.log /tmp/b.log /tmp/t.log; do echo "== $f" >&2; tail -n 60 $f >&2; done; exit 9; }; ' +
      "tar -C /work -czf - dist | base64 -w0";

    const ptRes = await runCmd(env, "bash", [
      portTestScript,
      "--image",
      "lgtm-port-test:26.12.1-git",
      "--tree",
      treeDir,
      "--store",
      store,
      "--memory",
      "6g",
      "--",
      "sh",
      "-c",
      containerScript,
    ]);

    if (ptRes.exitCode !== 0) {
      throw new Error(`Build and test in port-test container failed (exit ${ptRes.exitCode}):\n${ptRes.stderr.trim()}`);
    }

    const distTgz = join(buildDir, "dist.tgz");
    writeFileSync(distTgz, Buffer.from(ptRes.stdout.trim(), "base64"));
    const tarRes = await runCmd(env, "tar", ["-xzf", distTgz, "--no-same-owner", "-C", treeDir]);
    try {
      rmSync(distTgz, { force: true });
    } catch {
      // ignore
    }
    if (tarRes.exitCode !== 0) {
      throw new Error(`Failed to unpack dist: ${tarRes.stderr.trim()}`);
    }

    // 6. Dist checks & capability detection
    if (!existsSync(join(treeDir, "dist", "service.js"))) {
      throw new Error(`dist/service.js missing after container build at ${join(treeDir, "dist", "service.js")}`);
    }
    if (!readFileSync(join(treeDir, "dist", "service.js"), "utf-8").includes("LGTM_GOOSE_CREDENTIALS_FILE")) {
      throw new Error(`mono ${sha} predates LGTM_GOOSE_CREDENTIALS_FILE; its review turns could not reach Vertex from the container`);
    }
    if (!existsSync(join(treeDir, "dist", "queryCli.js"))) {
      throw new Error(`dist/queryCli.js missing after container build at ${join(treeDir, "dist", "queryCli.js")}`);
    }

    const capabilities: string[] = [];
    const ownedReposJsPath = join(treeDir, "dist", "ownedRepos.js");
    if (existsSync(ownedReposJsPath) && readFileSync(ownedReposJsPath, "utf-8").includes("requestOrgs")) {
      capabilities.push("requestOrgs");
    }

    // 7. Require container/Dockerfile & docker build
    const containerDockerfile = join(treeDir, "container", "Dockerfile");
    if (!existsSync(containerDockerfile)) {
      throw new Error(
        `mono ${sha} predates container/; to go back to the retained previous image use 'lgtm-mono rollback'`,
      );
    }

    if (existsSync(join(treeDir, "node_modules"))) {
      rmSync(join(treeDir, "node_modules"), { recursive: true, force: true });
    }

    const tooling = options.env?.tooling ?? process.env.LGTM_MONO_TOOLING ?? "1.0.0";
    const buildRes = await runCmd(
      env,
      "docker",
      [
        "build",
        "-f",
        "container/Dockerfile",
        "-t",
        `lgtm-mono:${sha12}`,
        "--label",
        "lgtm-mono=1",
        "--label",
        `lgtm-mono.sha=${sha}`,
        "--label",
        `lgtm-mono.tooling=${tooling}`,
        ".",
      ],
      { cwd: treeDir },
    );
    if (buildRes.exitCode !== 0) {
      throw new Error(`Docker build failed (exit ${buildRes.exitCode}): ${buildRes.stderr.trim()}`);
    }

    // 8. Smoke
    const smokeRes = await runCmd(env, "docker", [
      "run",
      "--rm",
      "--network",
      "none",
      "--entrypoint",
      "node",
      `lgtm-mono:${sha12}`,
      "-e",
      "JSON.parse(require('fs').readFileSync('/opt/lgtm-gh/pins.json','utf8'))",
    ]);
    if (smokeRes.exitCode !== 0) {
      throw new Error(`Smoke test failed for lgtm-mono:${sha12} (exit ${smokeRes.exitCode}): ${smokeRes.stderr.trim()}`);
    }

    // Pin container
    const pinName = `lgtm-pin-mono-${sha12}`;
    try {
      await runCmd(env, "docker", ["rm", "-f", pinName]);
    } catch {
      // ignore
    }
    const pinRes = await runCmd(env, "docker", [
      "create",
      "--name",
      pinName,
      "--network",
      "none",
      "--label",
      "lgtm-pin=1",
      `lgtm-mono:${sha12}`,
      "true",
    ]);
    if (pinRes.exitCode !== 0 && !pinRes.stderr.includes("Conflict")) {
      throw new Error(`Failed to pin image: ${pinRes.stderr.trim()}`);
    }

    // Save ceiling per sha
    const ceilingsDir = join(serviceDir, "ceilings");
    ensureDir0700(ceilingsDir);
    const ceilingSrc = join(treeDir, "ceiling", "lgtm.json");
    const shaCeilingPath = join(ceilingsDir, `${sha12}.json`);
    if (existsSync(ceilingSrc)) {
      writeAtomic0600(shaCeilingPath, readFileSync(ceilingSrc, "utf-8"));
    }

    // Read previous from deployed.json (same-sha guard)
    let previous: string | null = null;
    const deployedPath = join(serviceDir, "deployed.json");
    if (existsSync(deployedPath)) {
      try {
        const p = JSON.parse(readFileSync(deployedPath, "utf-8"));
        if (p && typeof p.sha === "string") {
          previous =
            p.sha.toLowerCase() === sha.toLowerCase()
              ? typeof p.previous === "string"
                ? p.previous
                : null
              : p.sha;
        }
      } catch {
        // ignore
      }
    }

    const record: DeployedRecord = {
      sha,
      sha12,
      image: `lgtm-mono:${sha12}`,
      tooling,
      deployedAt: options.env?.now ? new Date(options.env.now).toISOString() : new Date().toISOString(),
      previous,
      capabilities,
    };

    if (options.stageOnly) {
      log(JSON.stringify(record, null, 2));
      return record;
    }

    // Write deployed-ceiling.json on real deploy
    if (existsSync(shaCeilingPath)) {
      writeAtomic0600(join(serviceDir, "deployed-ceiling.json"), readFileSync(shaCeilingPath, "utf-8"));
    }

    writeAtomic0600(deployedPath, JSON.stringify(record, null, 2) + "\n");

    ensureDir0700(serviceDir);
    const historyPath = join(serviceDir, "history.jsonl");
    appendFileSync(historyPath, JSON.stringify(record) + "\n", { mode: 0o600 });
    try {
      chmodSync(historyPath, 0o600);
    } catch {
      // ignore
    }

    // 9. Prune
    await pruneOldImages(env, serviceDir, sha12, previous, log);

    // 10. Restart & post-restart health check
    if (!options.noRestart) {
      const restarted = await restartSubcommand({ serviceDir, env });
      if (restarted === 0) {
        const catRes = await runCmd(env, "systemctl", ["cat", "lgtm-mono.service"]);
        const ownedPath = join(serviceDir, "config", "owned-repos.json");
        if (catRes.exitCode === 0 && existsSync(ownedPath)) {
          await waitForContainerHealthy(`lgtm-mono:${sha12}`, options.env?.healthCheckTimeoutSec ?? 120, env);
        }
      }
    }

    log(JSON.stringify(record, null, 2));
    return record;
  } finally {
    try {
      rmSync(buildDir, { recursive: true, force: true });
    } catch {
      // ignore
    }
  }
}

const GITHUB_OWNER = /^[a-zA-Z0-9_.-]+$/;

export interface OwnedSubcommandOptions {
  write?: boolean;
  restart?: boolean;
  requestOrgs: string;
  only?: string;
  serviceDir?: string;
  env?: MonoServiceEnv;
}

export async function ownedSubcommand(options: OwnedSubcommandOptions): Promise<OwnedResult> {
  const serviceDir = options.serviceDir ?? options.env?.serviceDir ?? resolveMonoServiceDir();
  const log = options.env?.log ?? defaultLog;

  // 1. Read ceiling repos
  const ceilingPath = join(serviceDir, "deployed-ceiling.json");
  if (!existsSync(ceilingPath)) {
    throw new Error(`deployed-ceiling.json is missing: run 'lgtm-mono deploy' first (${ceilingPath})`);
  }

  let ceiling: { repos?: Record<string, unknown> };
  try {
    ceiling = JSON.parse(readFileSync(ceilingPath, "utf-8"));
  } catch (err) {
    throw new Error(`deployed-ceiling.json is malformed: ${err instanceof Error ? err.message : String(err)}`);
  }

  if (!ceiling || typeof ceiling !== "object" || !ceiling.repos || typeof ceiling.repos !== "object") {
    throw new Error(`deployed-ceiling.json has no valid 'repos' map: run 'lgtm-mono deploy' first`);
  }

  const ceilingRepos = Object.keys(ceiling.repos);
  let repos: string[];
  if (options.only) {
    const onlyList = options.only
      .split(",")
      .map((r) => r.trim())
      .filter(Boolean);
    for (const r of onlyList) {
      if (!ceilingRepos.includes(r)) {
        throw new Error(`Repo '${r}' in --only is not in deployed-ceiling.json`);
      }
    }
    repos = onlyList;
  } else {
    repos = [...ceilingRepos];
  }
  repos.sort();

  // 2. Validate requestOrgs
  if (options.requestOrgs === undefined) {
    throw new Error("--request-orgs is required: pass comma-separated org names or 'none'");
  }

  const validatedOrgs: string[] = [];
  if (options.requestOrgs !== "none") {
    const seenOrgs = new Set<string>();
    for (const raw of options.requestOrgs.split(",")) {
      const org = raw.trim();
      if (!org) continue;
      if (org.includes("/")) {
        throw new Error(`Invalid requestOrg '${org}': org names cannot contain slashes`);
      }
      if (org.includes("*")) {
        throw new Error(`Invalid requestOrg '${org}': wildcard org names not allowed`);
      }
      if (!GITHUB_OWNER.test(org)) {
        throw new Error(`Invalid requestOrg '${org}': does not match GitHub owner format`);
      }
      const lower = org.toLowerCase();
      if (seenOrgs.has(lower)) continue;
      seenOrgs.add(lower);
      validatedOrgs.push(org);
    }
    validatedOrgs.sort();
  }

  // 3. Capability check
  if (validatedOrgs.length > 0) {
    const deployedPath = join(serviceDir, "deployed.json");
    let hasCapability = false;
    if (existsSync(deployedPath)) {
      try {
        const dep = JSON.parse(readFileSync(deployedPath, "utf-8"));
        if (Array.isArray(dep?.capabilities) && dep.capabilities.includes("requestOrgs")) {
          hasCapability = true;
        }
      } catch {
        // ignore
      }
    }
    if (!hasCapability) {
      throw new Error(
        "Refusing to arm requestOrgs: deployed.json is missing, unreadable, or lacks the 'requestOrgs' capability. " +
          "Deploy a mono sha that supports requestOrgs first.",
      );
    }
  }

  // 4. Print old vs new
  const targetPath = join(serviceDir, "config", "owned-repos.json");
  let prevContent: string | null = null;
  if (existsSync(targetPath)) {
    try {
      prevContent = readFileSync(targetPath, "utf-8");
    } catch {
      // ignore
    }
  }

  const payload: OwnedReposFile = {
    version: 1,
    repos,
    ...(validatedOrgs.length > 0 ? { requestOrgs: validatedOrgs } : {}),
  };
  const newContent = JSON.stringify(payload, null, 2) + "\n";
  const changed = prevContent !== newContent;

  log("--- Old owned-repos.json ---");
  log(prevContent ?? "<absent>");
  log("--- New owned-repos.json ---");
  log(newContent);

  let wrote = false;
  if (options.write) {
    writeAtomic0600(targetPath, newContent);
    wrote = true;

    if (options.restart && changed) {
      await restartSubcommand({ serviceDir, env: options.env });
    }
  }

  return {
    repos,
    ...(validatedOrgs.length > 0 ? { requestOrgs: validatedOrgs } : {}),
    wrote,
    changed,
  };
}

export interface RollbackSubcommandOptions {
  allowDropRequestOrgs?: boolean;
  serviceDir?: string;
  env?: MonoServiceEnv;
}

export async function rollbackSubcommand(options: RollbackSubcommandOptions): Promise<DeployedRecord> {
  const serviceDir = options.serviceDir ?? options.env?.serviceDir ?? resolveMonoServiceDir();
  const log = options.env?.log ?? defaultLog;
  const env = options.env;

  const deployedPath = join(serviceDir, "deployed.json");
  if (!existsSync(deployedPath)) {
    throw new Error(`deployed.json is missing at ${deployedPath}`);
  }

  let currentDeployed: DeployedRecord;
  try {
    currentDeployed = JSON.parse(readFileSync(deployedPath, "utf-8"));
  } catch (err) {
    throw new Error(`deployed.json is unreadable: ${err instanceof Error ? err.message : String(err)}`);
  }

  if (!currentDeployed.previous) {
    throw new Error("No previous deployment found in deployed.json to roll back to");
  }

  const targetSha = currentDeployed.previous;
  const prev12 = targetSha.slice(0, 12).toLowerCase();
  const targetImage = `lgtm-mono:${prev12}`;

  const inspectRes = await runCmd(env, "docker", ["image", "inspect", targetImage]);
  if (inspectRes.exitCode !== 0) {
    throw new Error(`Rollback image ${targetImage} not found locally (exit ${inspectRes.exitCode})`);
  }

  // Reconstruct record from history.jsonl
  const historyPath = join(serviceDir, "history.jsonl");
  let targetRecord: DeployedRecord | null = null;
  if (existsSync(historyPath)) {
    const lines = readFileSync(historyPath, "utf-8").trim().split("\n");
    for (let i = lines.length - 1; i >= 0; i--) {
      try {
        const item = JSON.parse(lines[i]);
        if (
          (typeof item.sha === "string" && item.sha.toLowerCase() === targetSha.toLowerCase()) ||
          (typeof item.sha12 === "string" && item.sha12.toLowerCase() === prev12)
        ) {
          targetRecord = item;
          break;
        }
      } catch {
        // ignore malformed line
      }
    }
  }

  const capabilities = targetRecord?.capabilities ?? [];
  const tooling =
    targetRecord?.tooling ?? (targetRecord as unknown as { lgtmCommit?: string })?.lgtmCommit ?? "unknown";

  // Restore ceiling for rollback target sha
  const targetCeilingPath = join(serviceDir, "ceilings", `${prev12}.json`);
  if (existsSync(targetCeilingPath)) {
    writeAtomic0600(join(serviceDir, "deployed-ceiling.json"), readFileSync(targetCeilingPath, "utf-8"));
  } else {
    log(`WARNING: ceiling file for rollback target ${prev12} not found at ${targetCeilingPath}; deployed-ceiling.json not updated`);
  }

  // Check requestOrgs
  const ownedPath = join(serviceDir, "config", "owned-repos.json");
  let ownedFile: OwnedReposFile | null = null;
  if (existsSync(ownedPath)) {
    try {
      ownedFile = JSON.parse(readFileSync(ownedPath, "utf-8"));
    } catch {
      // ignore
    }
  }

  if (ownedFile && Array.isArray(ownedFile.requestOrgs) && ownedFile.requestOrgs.length > 0) {
    if (!capabilities.includes("requestOrgs")) {
      if (!options.allowDropRequestOrgs) {
        throw new Error(
          `Refusing rollback: owned-repos.json has requestOrgs, but target image ${targetImage} lacks the 'requestOrgs' capability. Pass --allow-drop-request-orgs to drop requestOrgs and proceed.`,
        );
      }
      const droppedOrgs = [...ownedFile.requestOrgs].join(",");
      delete ownedFile.requestOrgs;
      writeAtomic0600(ownedPath, JSON.stringify(ownedFile, null, 2) + "\n");
      log(`Dropped requestOrgs from ${ownedPath} because rollback target lacks the capability`);
      log(`To re-arm requestOrgs after rolling forward, run:\n  lgtm-mono owned --write --request-orgs ${droppedOrgs}`);
    }
  }

  const rollbackRecord: DeployedRecord = {
    sha: targetSha,
    sha12: prev12,
    image: targetImage,
    tooling,
    deployedAt: options.env?.now ? new Date(options.env.now).toISOString() : new Date().toISOString(),
    previous: currentDeployed.sha,
    capabilities,
  };

  writeAtomic0600(deployedPath, JSON.stringify(rollbackRecord, null, 2) + "\n");
  ensureDir0700(serviceDir);
  appendFileSync(historyPath, JSON.stringify({ ...rollbackRecord, rollback: true }) + "\n", { mode: 0o600 });
  try {
    chmodSync(historyPath, 0o600);
  } catch {
    // ignore
  }

  // Restart & post-restart health check
  const restarted = await restartSubcommand({ serviceDir, env });
  if (restarted === 0) {
    const catRes = await runCmd(env, "systemctl", ["cat", "lgtm-mono.service"]);
    if (catRes.exitCode === 0 && existsSync(ownedPath)) {
      await waitForContainerHealthy(targetImage, options.env?.healthCheckTimeoutSec ?? 120, env);
    }
  }

  log(JSON.stringify(rollbackRecord, null, 2));
  return rollbackRecord;
}

export interface StatusSubcommandOptions {
  serviceDir?: string;
  env?: MonoServiceEnv;
}

export async function statusSubcommand(options: StatusSubcommandOptions): Promise<StatusResult> {
  const serviceDir = options.serviceDir ?? options.env?.serviceDir ?? resolveMonoServiceDir();
  const env = options.env;

  let deployed: DeployedRecord | null = null;
  const deployedPath = join(serviceDir, "deployed.json");
  if (existsSync(deployedPath)) {
    try {
      deployed = JSON.parse(readFileSync(deployedPath, "utf-8"));
    } catch {
      deployed = null;
    }
  }

  let owned: OwnedReposFile | null = null;
  const ownedPath = join(serviceDir, "config", "owned-repos.json");
  if (existsSync(ownedPath)) {
    try {
      owned = JSON.parse(readFileSync(ownedPath, "utf-8"));
    } catch {
      owned = null;
    }
  }

  let ceilingReposCount: number | null = null;
  const ceilingPath = join(serviceDir, "deployed-ceiling.json");
  if (existsSync(ceilingPath)) {
    try {
      const ceiling = JSON.parse(readFileSync(ceilingPath, "utf-8"));
      if (ceiling && typeof ceiling.repos === "object" && ceiling.repos !== null) {
        ceilingReposCount = Object.keys(ceiling.repos).length;
      }
    } catch {
      // ignore
    }
  }

  const lockRes = readDeployLock(serviceDir);
  const lockHolder = lockRes && lockRes.held ? lockRes.lockInfo : null;

  const activeRes = await runCmd(env, "systemctl", ["is-active", "lgtm-mono.service"]);
  const service = activeRes.stdout.trim() || activeRes.stderr.trim() || null;

  const inspectRes = await runCmd(env, "docker", [
    "inspect",
    "-f",
    "{{.State.Status}} {{.Config.Image}}",
    "lgtm-mono",
  ]);
  const container = inspectRes.exitCode === 0 && inspectRes.stdout.trim() ? inspectRes.stdout.trim() : null;

  return {
    deployed,
    owned,
    service,
    container,
    ceilingReposCount,
    lockHolder,
  };
}

export interface PortTestImageSubcommandOptions {
  dockerfilePath?: string;
  env?: MonoServiceEnv;
}

export async function portTestImageSubcommand(options: PortTestImageSubcommandOptions = {}): Promise<void> {
  const env = options.env;
  const log = env?.log ?? defaultLog;

  let dockerfilePath = options.dockerfilePath;
  if (!dockerfilePath) {
    if (process.env.LGTM_MONO_PORT_TEST_DOCKERFILE) {
      dockerfilePath = process.env.LGTM_MONO_PORT_TEST_DOCKERFILE;
    } else if (process.env.LGTM_MONO_TOOLING) {
      dockerfilePath = join(process.env.LGTM_MONO_TOOLING, "share", "lgtm-mono", "port-test.Dockerfile");
    } else {
      const thisFile = fileURLToPath(import.meta.url);
      const sharePath = resolve(thisFile, "../../share/lgtm-mono/port-test.Dockerfile");
      const scriptsPath = resolve(thisFile, "../../scripts/port-test.Dockerfile");
      if (existsSync(sharePath)) {
        dockerfilePath = sharePath;
      } else if (existsSync(scriptsPath)) {
        dockerfilePath = scriptsPath;
      } else {
        dockerfilePath = sharePath;
      }
    }
  }

  log("Building lgtm-port-test:26.12.1-git from " + dockerfilePath);
  const buildRes = await runCmd(env, "docker", [
    "build",
    "-t",
    "lgtm-port-test:26.12.1-git",
    "-f",
    dockerfilePath,
    join(dockerfilePath, ".."),
  ]);
  if (buildRes.exitCode !== 0) {
    throw new Error(`docker build failed for lgtm-port-test:26.12.1-git: ${buildRes.stderr.trim()}`);
  }

  try {
    await runCmd(env, "docker", ["rm", "-f", "lgtm-pin-port-test-26.12.1-git"]);
  } catch {
    // ignore
  }

  const pinRes = await runCmd(env, "docker", [
    "create",
    "--name",
    "lgtm-pin-port-test-26.12.1-git",
    "--network",
    "none",
    "--label",
    "lgtm-pin=1",
    "lgtm-port-test:26.12.1-git",
    "true",
  ]);
  if (pinRes.exitCode !== 0 && !pinRes.stderr.includes("Conflict")) {
    throw new Error(`Failed to pin lgtm-port-test:26.12.1-git: ${pinRes.stderr.trim()}`);
  }
  log("Built and pinned lgtm-port-test:26.12.1-git");
}
