import { log as defaultLog } from "./log.js";
import { resolveMonoServiceDir } from "./paths.js";
import { withDeployLock } from "./lock.js";
import {
  deploySubcommand,
  ownedSubcommand,
  rollbackSubcommand,
  restartSubcommand,
  statusSubcommand,
  portTestImageSubcommand,
  type MonoServiceEnv,
} from "./deploy.js";

function printUsage(log: (msg: string) => void): void {
  log(`
Usage: lgtm-mono <subcommand> [flags]

Subcommands:
  deploy [--sha <40-hex>] [--no-restart] [--store <dir>] [--port-test-script <path>] [--stage-only]
      Build and deploy mono commit to lgtm-mono:<sha12> image.
      --sha <sha>               40-hex git sha (default: main tip from GitHub API)
      --no-restart              Skip restart after deploy
      --store <dir>             Path to pnpm store (default: ~/.local/state/s9-pnpm-store)
      --port-test-script <path> Custom port-test script
      --stage-only              Build and pin image only; do not write deployed.json or restart

  owned [--write] [--restart] --request-orgs <csv|none> [--only <owner/repo,...>]
      Derive owned repos from deployed-ceiling.json.
      --request-orgs <csv|none> Comma-separated org names or 'none' (REQUIRED)
      --only <repos>            Comma-separated repos to narrow (must be in ceiling)
      --write                   Write <serviceDir>/config/owned-repos.json
      --restart                 Restart lgtm-mono.service if write changed content

  rollback [--allow-drop-request-orgs]
      Roll back to previous deployed image from deployed.json.
      --allow-drop-request-orgs Allow dropping requestOrgs if target lacks capability

  restart
      Restart lgtm-mono.service via sudo when installed and armed.

  status
      Print JSON status of deployed image, owned repos, service, container, ceiling, and lock.

  port-test-image
      Build and pin lgtm-port-test:26.12.1-git container image.
`);
}

export async function main(argv: string[], env?: MonoServiceEnv): Promise<number> {
  const log = env?.log ?? defaultLog;
  const subcommand = argv[0];

  if (!subcommand || subcommand === "--help" || subcommand === "-h") {
    printUsage(log);
    return subcommand ? 0 : 1;
  }

  const serviceDir = env?.serviceDir ?? resolveMonoServiceDir();

  if (subcommand === "deploy") {
    let sha: string | undefined;
    let store: string | undefined;
    let portTestScript: string | undefined;
    let noRestart = false;
    let stageOnly = false;

    for (let i = 1; i < argv.length; i++) {
      const arg = argv[i];
      if (arg === "--sha" && i + 1 < argv.length) {
        sha = argv[++i];
      } else if (arg.startsWith("--sha=")) {
        sha = arg.slice("--sha=".length);
      } else if (arg === "--store" && i + 1 < argv.length) {
        store = argv[++i];
      } else if (arg.startsWith("--store=")) {
        store = arg.slice("--store=".length);
      } else if (arg === "--port-test-script" && i + 1 < argv.length) {
        portTestScript = argv[++i];
      } else if (arg.startsWith("--port-test-script=")) {
        portTestScript = arg.slice("--port-test-script=".length);
      } else if (arg === "--no-restart") {
        noRestart = true;
      } else if (arg === "--stage-only") {
        stageOnly = true;
      } else {
        log(`Unknown flag for deploy: ${arg}`);
        printUsage(log);
        return 1;
      }
    }

    try {
      await withDeployLock(serviceDir, argv.join(" "), async () => {
        await deploySubcommand({
          sha,
          store,
          portTestScript,
          noRestart,
          stageOnly,
          serviceDir,
          env,
        });
      });
      return 0;
    } catch (err) {
      log(`deploy failed: ${err instanceof Error ? err.message : String(err)}`);
      return 1;
    }
  }

  if (subcommand === "owned") {
    let write = false;
    let restart = false;
    let requestOrgs: string | undefined;
    let only: string | undefined;

    for (let i = 1; i < argv.length; i++) {
      const arg = argv[i];
      if (arg === "--write") {
        write = true;
      } else if (arg === "--restart") {
        restart = true;
      } else if (arg === "--request-orgs" && i + 1 < argv.length) {
        requestOrgs = argv[++i];
      } else if (arg.startsWith("--request-orgs=")) {
        requestOrgs = arg.slice("--request-orgs=".length);
      } else if (arg === "--only" && i + 1 < argv.length) {
        only = argv[++i];
      } else if (arg.startsWith("--only=")) {
        only = arg.slice("--only=".length);
      } else {
        log(`Unknown flag for owned: ${arg}`);
        printUsage(log);
        return 1;
      }
    }

    if (requestOrgs === undefined) {
      log("--request-orgs is required: pass comma-separated org names or 'none'");
      return 1;
    }

    const runOwned = async () => {
      const res = await ownedSubcommand({
        write,
        restart,
        requestOrgs: requestOrgs!,
        only,
        serviceDir,
        env,
      });
      log(JSON.stringify(res, null, 2));
      return 0;
    };

    try {
      if (write) {
        return await withDeployLock(serviceDir, argv.join(" "), runOwned);
      } else {
        return await runOwned();
      }
    } catch (err) {
      log(`owned failed: ${err instanceof Error ? err.message : String(err)}`);
      return 1;
    }
  }

  if (subcommand === "rollback") {
    let allowDropRequestOrgs = false;

    for (let i = 1; i < argv.length; i++) {
      const arg = argv[i];
      if (arg === "--allow-drop-request-orgs") {
        allowDropRequestOrgs = true;
      } else {
        log(`Unknown flag for rollback: ${arg}`);
        printUsage(log);
        return 1;
      }
    }

    try {
      await withDeployLock(serviceDir, argv.join(" "), async () => {
        await rollbackSubcommand({
          allowDropRequestOrgs,
          serviceDir,
          env,
        });
      });
      return 0;
    } catch (err) {
      log(`rollback failed: ${err instanceof Error ? err.message : String(err)}`);
      return 1;
    }
  }

  if (subcommand === "restart") {
    try {
      return await restartSubcommand({ serviceDir, env });
    } catch (err) {
      log(`restart failed: ${err instanceof Error ? err.message : String(err)}`);
      return 1;
    }
  }

  if (subcommand === "status") {
    try {
      const res = await statusSubcommand({ serviceDir, env });
      log(JSON.stringify(res, null, 2));
      return 0;
    } catch (err) {
      log(`status failed: ${err instanceof Error ? err.message : String(err)}`);
      return 1;
    }
  }

  if (subcommand === "port-test-image") {
    try {
      await withDeployLock(serviceDir, argv.join(" "), async () => {
        await portTestImageSubcommand({ env });
      });
      return 0;
    } catch (err) {
      log(`port-test-image failed: ${err instanceof Error ? err.message : String(err)}`);
      return 1;
    }
  }

  log(`Unknown subcommand: ${subcommand}`);
  printUsage(log);
  return 1;
}

if (process.argv[1]?.includes("dist/main.js") || process.argv[1]?.includes("src/main.ts")) {
  main(process.argv.slice(2))
    .then((code) => process.exit(code))
    .catch((err) => {
      defaultLog(`lgtm-mono failed: ${err instanceof Error ? err.stack ?? err.message : err}`);
      process.exit(1);
    });
}
