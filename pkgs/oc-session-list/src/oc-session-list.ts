import { foldRows } from "./fold.js";
import { finishGooseRows, startGooseFetch } from "./goose.js";

export interface CliOptions {
  limit: number;
  since: string | null;
  routingDbPath: string;
  withState: boolean;
  fold: boolean;
  help: boolean;
  /**
   * `--ids a,b,c`: resolve exactly these goose sessions instead of the recency
   * window. null = flag absent (normal listing). An empty array means the flag
   * was given with nothing in it, and yields an empty list -- never a fall back
   * to the recency window.
   */
  ids: string[] | null;
}

export function parseCliArgs(args: string[]): CliOptions {
  let limit = 50;
  let since: string | null = null;
  let routingDbPath =
    process.env.OPENCODE_ROUTING_DB ||
    (process.env.HOME ? `${process.env.HOME}/projects/pigeon/packages/daemon/data/pigeon-daemon.db` : "");
  let withState = false;
  let fold = false;
  let help = false;
  let ids: string[] | null = null;
  const splitIds = (v: string): string[] =>
    v.split(",").map((s) => s.trim()).filter((s) => s !== "");

  for (let i = 0; i < args.length; i++) {
    const arg = args[i];
    if (arg === "--help" || arg === "-h") {
      help = true;
    } else if (arg === "--limit") {
      const val = args[++i];
      if (val) limit = parseInt(val, 10);
    } else if (arg.startsWith("--limit=")) {
      limit = parseInt(arg.slice(8), 10);
    } else if (arg === "--since") {
      const next = args[i + 1];
      if (next && !next.startsWith("-")) {
        since = args[++i];
      }
    } else if (arg.startsWith("--since=")) {
      const val = arg.slice(8);
      if (val) since = val;
    } else if (arg === "--with-state") {
      withState = true;
    } else if (arg === "--fold") {
      fold = true;
      withState = true;
    } else if (arg === "--routing-db") {
      const val = args[++i];
      if (val) routingDbPath = val;
    } else if (arg.startsWith("--routing-db=")) {
      routingDbPath = arg.slice(13);
    } else if (arg === "--goose") {
      // Accepted no-op for running-nvim compatibility: goose is now the only harness.
    } else if (arg === "--ids") {
      const next = args[i + 1];
      const val = next && !next.startsWith("-") ? args[++i] : "";
      const parsed = splitIds(val);
      ids = ids === null ? parsed : [...ids, ...parsed];
    } else if (arg.startsWith("--ids=")) {
      const parsed = splitIds(arg.slice(6));
      ids = ids === null ? parsed : [...ids, ...parsed];
    }
  }

  if (!Number.isFinite(limit) || limit <= 0) limit = 50;

  return { limit, since, routingDbPath, withState, fold, help, ids };
}

export function printHelp(): void {
  console.log(`Usage: oc-session-list [options]

List Goose sessions from \`honk list --json\` (\$OC_SESSION_LIST_HONK overrides the honk path),
annotated with pigeon unread counts and folded/sorted for the nvim session pickers.

Options:
  --limit <N>           Maximum number of recent human sessions (and separately recipe runs) to return (default: 50)
  --since <dur|all>     Recency bound forwarded to honk list (e.g. 48h, 14d, or "all" to scan full history; default 14d for --ids)
  --with-state          Emit state fields (always included; retained for caller compatibility)
  --fold                Annotate effective_state, dir_missing, sort_rank, attention and sort by attention + recency
  --routing-db <path>   Path to pigeon-daemon.db (default: \$OPENCODE_ROUTING_DB, else \$HOME/projects/pigeon/packages/daemon/data/pigeon-daemon.db)
  --ids <id,...>        Resolve exactly these goose:<id> sessions (archived and non-goose ids are dropped).
                        Replaces the recency window (--limit is ignored).
  --goose               Accepted no-op (goose is the only harness)
  --help, -h            Show this help message
`);
}

export async function main(args: string[] = process.argv.slice(2)): Promise<void> {
  const options = parseCliArgs(args);

  if (options.help) {
    printHelp();
    return;
  }

  const warn = (msg: string) => console.error(`oc-session-list: ${msg}`);
  const fetched = await startGooseFetch({
    env: process.env,
    ids: options.ids,
    limit: options.limit,
    since: options.since,
  });
  const rows = finishGooseRows(fetched, {
    limit: options.limit,
    ids: options.ids,
    routingDbPath: options.routingDbPath,
    floorMs: null,
    onWarn: warn,
  });
  const out = options.fold ? foldRows(rows) : rows;
  console.log(JSON.stringify(out, null, 2));
}

if (import.meta.main) {
  await main();
}
