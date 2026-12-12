import { Database } from "bun:sqlite";
import { spawn } from "node:child_process";
import { accessSync, constants, existsSync } from "node:fs";
import { delimiter, join } from "node:path";

/**
 * Goose session listing for the nvim session pickers (workstation-i0hi.12).
 *
 * The source is `honk list --json`, i.e. honkd's `session/list`: goose's own
 * session list plus honkd's `held`/`running`/`pendingRequests`/`lastError`.
 * honkd is the only place live goose state exists, and a goose session can only
 * be opened through honkd anyway, so there is no fallback to reading goose's
 * sessions.db: while honkd is down the rows would only offer attaches that
 * cannot work.
 */

export interface UnreadEntry {
  unread: number;
  last_event_id: number | null;
  last_event_at: number | null;
}

export type UnreadMap = Map<string, UnreadEntry>;

export interface SessionWithStateRow {
  id: string;
  root_id: string;
  parent_id: string | null;
  title: string;
  directory: string;
  time_updated: number;
  activity: "idle" | "working" | "retry" | "nodata";
  error: boolean;
  pendingPermissions: string[];
  pendingQuestions: string[];
  lastActivity: number;
  updatedAt: number;
  unknown?: boolean;
  unread: number | null;
  unread_state: "counted" | "absent" | "unavailable";
  last_event_id: number | null;
  origin: string | null;
  automated: boolean;
  matched_ids?: string[];
}

/**
 * Picker ids for goose sessions are `goose:<goose-id>`: the namespace oc-tags
 * already uses in tags.db, so the stall-watch picker's tag join works as is.
 * The prefix is stripped only at the honk boundary (oc-auto-attach and
 * oc_auto_attach.lua).
 */
export const GOOSE_ID_PREFIX = "goose:";
// Same shape in all three dialects that check it (this TS RegExp, the bash ERE in
// oc-auto-attach, the Lua pattern in oc_auto_attach.lua). Lua patterns have no
// {n} quantifier, so `[0-9]+` is used everywhere rather than goose's 8-digit date.
const GOOSE_ID_RE = /^goose:[0-9]+_[0-9]+$/;

export function isGooseId(id: unknown): id is string {
  return typeof id === "string" && GOOSE_ID_RE.test(id);
}

/** One entry of `honk list --json` (honk's SessionEntry::to_json). */
export interface HonkSession {
  sessionId: string;
  title: string;
  cwd: string;
  held: boolean;
  running: boolean;
  updatedAt: string | null;
  lastMessageAt: string | null;
  archivedAt: string | null;
  sessionType: string | null;
  hasRecipe: boolean;
  /** goose->client requests (permission prompts) waiting; null from an older honk. */
  pendingRequests: number | null;
  /**
   * Why the last turn failed, if it did in honkd's 48 h window (bead
   * honk-9qf.15.11.3); null otherwise and from an older honk. `at` is Unix
   * seconds.
   */
  lastError: HonkTurnError | null;
}

export interface HonkTurnError {
  /** goose's turnError kind (network, provider, ...), or honkd's rpc / interrupted. */
  kind: string;
  message: string;
  at: number | null;
}

export interface GooseRow extends SessionWithStateRow {
  /** pigeon's own id for this session (`gse_...`), the key mark-read must use. */
  pigeon_session_id: string | null;
  harness: "goose";
}

/** Env var naming the honk executable. Unset means `honk` on PATH. */
export const HONK_ENV = "OC_SESSION_LIST_HONK";
// Bounded `honk list --json` (browse: --limit <=300, ~0.43-0.70s on cloudbox;
// --ids with --since 14d: ~0.20-1.23s) fits comfortably inside 2500ms.
export const HONK_TIMEOUT_MS = 2500;
// Unbounded scans (--limit >= 1000, e.g. <leader>fs ID-search mode, or --since all)
// fetch all ~1,400+ sessions (2.5-4.8s on cloudbox) and get a wider budget.
export const HONK_WIDE_TIMEOUT_MS = 8000;
/** Browse `--limit` at or above this threshold requests an unbounded scan (ID search). */
export const WIDE_LIMIT_THRESHOLD = 1000;
/** Upper cap on rows fetched from `honk list` in bounded browse mode (6 pages = 300). */
export const BROWSE_HONK_LIMIT_CAP = 300;
/** Default recency bound for `--ids` so missing/deleted IDs don't trigger a full scan. */
export const IDS_DEFAULT_SINCE = "14d";
export const RECIPE_ORIGIN = "goose-recipe";

const str = (v: unknown): string | null => (typeof v === "string" ? v : null);
const num = (v: unknown): number | null => (typeof v === "number" && Number.isFinite(v) ? v : null);

function parseTurnError(v: unknown): HonkTurnError | null {
  if (!v || typeof v !== "object") return null;
  const o = v as Record<string, unknown>;
  const kind = str(o.kind);
  if (kind === null) return null;
  return { kind, message: str(o.message) ?? "", at: num(o.at) };
}

/** Parse `honk list --json` stdout. Throws unless it is a JSON array. */
export function parseHonkList(stdout: string): HonkSession[] {
  const doc: unknown = JSON.parse(stdout);
  if (!Array.isArray(doc)) throw new Error("honk list --json did not print a JSON array");
  const out: HonkSession[] = [];
  for (const e of doc) {
    if (!e || typeof e !== "object") continue;
    const o = e as Record<string, unknown>;
    const sessionId = str(o.sessionId);
    if (!sessionId) continue;
    out.push({
      sessionId,
      title: str(o.title) ?? "",
      cwd: str(o.cwd) ?? "",
      held: o.held === true,
      running: o.running === true,
      updatedAt: str(o.updatedAt),
      lastMessageAt: str(o.lastMessageAt),
      archivedAt: str(o.archivedAt),
      sessionType: str(o.sessionType),
      hasRecipe: o.hasRecipe === true,
      pendingRequests: num(o.pendingRequests),
      lastError: parseTurnError(o.lastError),
    });
  }
  return out;
}

function isExecutable(path: string): boolean {
  try {
    accessSync(path, constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

/** `command -v <name>` over $PATH, without a shell. */
export function findOnPath(name: string, pathVar: string | undefined = process.env.PATH): string | null {
  for (const dir of (pathVar ?? "").split(delimiter)) {
    if (!dir) continue;
    const candidate = join(dir, name);
    if (isExecutable(candidate)) return candidate;
  }
  return null;
}

export type HonkBin = { kind: "ok"; bin: string } | { kind: "absent" } | { kind: "error"; message: string };

/** Where honk keeps its secret (honk's resolve_secret): proof honk is set up here. */
export function honkStatePath(env: Record<string, string | undefined>): string | null {
  if (env.XDG_STATE_HOME) return join(env.XDG_STATE_HOME, "honk", "secret");
  if (env.HOME) return join(env.HOME, ".local", "state", "honk", "secret");
  return null;
}

/**
 * Find honk. Not installed and not set up is ABSENCE, and silent: a host where
 * honk is not configured does not spam warnings on picker open. But a host
 * where honk IS set up (its secret exists, or HONK_URL/HONK_SECRET is set) and
 * the binary is not on PATH is breakage, so that warns. So does a configured
 * path that does not work.
 */
export function resolveHonkBin(
  env: Record<string, string | undefined>,
  which: (bin: string) => string | null = (b) => findOnPath(b, env.PATH),
): HonkBin {
  const configured = env[HONK_ENV];
  if (configured) {
    return isExecutable(configured)
      ? { kind: "ok", bin: configured }
      : { kind: "error", message: `${HONK_ENV}=${configured} is not executable` };
  }
  const found = which("honk");
  if (found) return { kind: "ok", bin: found };
  const state = honkStatePath(env);
  const setUp = !!env.HONK_URL || !!env.HONK_SECRET || (state !== null && existsSync(state));
  return setUp
    ? { kind: "error", message: "honk is set up on this host but not on PATH" }
    : { kind: "absent" };
}

export type HonkListResult = { kind: "ok"; sessions: HonkSession[] } | { kind: "error"; message: string };

/**
 * Compute extra CLI flags for `honk list --json` so we stop paginating early
 * instead of fetching every session in goose's DB.
 */
export function buildHonkListExtraArgs(opts: {
  ids: string[] | null;
  limit?: number;
  since?: string | null;
}): { extraArgs: string[]; wide: boolean } {
  const extraArgs: string[] = ["--no-archived"];
  if (opts.ids !== null) {
    const bareIds = Array.from(
      new Set(opts.ids.filter(isGooseId).map((id) => id.slice(GOOSE_ID_PREFIX.length))),
    );
    extraArgs.push("--ids", bareIds.join(","));
    if (opts.since === "all") {
      return { extraArgs, wide: true };
    }
    extraArgs.push("--since", opts.since ?? IDS_DEFAULT_SINCE);
    return { extraArgs, wide: false };
  }

  if (opts.since === "all") {
    return { extraArgs, wide: true };
  }
  if (opts.since) {
    extraArgs.push("--since", opts.since);
  }
  if (opts.limit !== undefined && opts.limit < WIDE_LIMIT_THRESHOLD) {
    const honkLimit = Math.min(Math.max(opts.limit * 3, 50), BROWSE_HONK_LIMIT_CAP);
    extraArgs.push("--limit", String(honkLimit));
    return { extraArgs, wide: false };
  }
  return { extraArgs, wide: true };
}

/** Run `<bin> list --json [...extraArgs]` with a hard timeout. Never rejects. */
export function runHonkList(
  bin: string,
  timeoutMs: number = HONK_TIMEOUT_MS,
  extraArgs: string[] = [],
): Promise<HonkListResult> {
  return new Promise((resolve) => {
    let settled = false;
    const settle = (r: HonkListResult) => {
      if (settled) return;
      settled = true;
      resolve(r);
    };
    let child: ReturnType<typeof spawn>;
    try {
      child = spawn(bin, ["list", "--json", ...extraArgs], { stdio: ["ignore", "pipe", "pipe"] });
    } catch (err) {
      settle({ kind: "error", message: `could not run ${bin}: ${String(err)}` });
      return;
    }
    let out = "";
    let err = "";
    child.stdout?.setEncoding("utf8");
    child.stderr?.setEncoding("utf8");
    child.stdout?.on("data", (d: string) => (out += d));
    child.stderr?.on("data", (d: string) => (err += d));
    const timer = setTimeout(() => {
      try {
        child.kill("SIGKILL");
      } catch {}
      child.stdout?.destroy();
      child.stderr?.destroy();
      child.unref();
      settle({ kind: "error", message: `honk list timed out after ${timeoutMs}ms` });
    }, timeoutMs);
    child.on("error", (e: Error) => {
      clearTimeout(timer);
      settle({ kind: "error", message: `could not run ${bin}: ${e.message}` });
    });
    child.on("close", (code: number | null, signal: string | null) => {
      clearTimeout(timer);
      if (code !== 0) {
        const first = err.split("\n").map((l) => l.trim()).find((l) => l !== "") ?? "";
        const how = signal ? `killed by ${signal}` : `exited ${code}`;
        settle({ kind: "error", message: `honk list ${how}${first ? `: ${first}` : ""}` });
        return;
      }
      try {
        settle({ kind: "ok", sessions: parseHonkList(out) });
      } catch (e) {
        settle({ kind: "error", message: `honk list printed unparseable output (${String(e)})` });
      }
    });
  });
}

/**
 * Read per-session unread counts from pigeon-daemon.db (`session_events` /
 * `session_reads`). Returns null if the DB is missing or unreadable (caller
 * marks every row `unread_state: "unavailable"`).
 */
export function buildUnreadMap(
  routingDbPath: string,
  onWarn?: (msg: string) => void,
): UnreadMap | null {
  if (!routingDbPath || !existsSync(routingDbPath)) {
    onWarn?.(
      `routing DB not found at ${routingDbPath || "(unset)"} -- ` +
        `unread counts unavailable, badges will show unknown`,
    );
    return null;
  }

  let db: Database | undefined;
  try {
    db = new Database(routingDbPath, { readonly: true });
    const query = `
      SELECT e.session_id,
             COUNT(*) FILTER (WHERE e.id > COALESCE(r.last_read_id, 0)
                                AND e.kind <> 'mirror') AS unread,
             MAX(e.id)      AS last_event_id,
             MAX(e.sent_at) AS last_event_at
      FROM session_events e
      LEFT JOIN session_reads r USING (session_id)
      GROUP BY e.session_id;
    `;
    const rows = db
      .query<{
        session_id: string;
        unread: number;
        last_event_id: number | null;
        last_event_at: number | null;
      }, []>(query)
      .all();
    db.close();

    const unreadMap: UnreadMap = new Map();
    for (const r of rows) {
      if (r.session_id) {
        unreadMap.set(r.session_id, {
          unread: Number(r.unread),
          last_event_id: r.last_event_id !== null ? Number(r.last_event_id) : null,
          last_event_at: r.last_event_at !== null ? Number(r.last_event_at) : null,
        });
      }
    }
    return unreadMap;
  } catch (err) {
    try {
      db?.close();
    } catch {}
    onWarn?.(
      `failed to read unread counts from ${routingDbPath} (${String(err)}) -- ` +
        `unread counts unavailable, badges will show unknown`,
    );
    return null;
  }
}

/**
 * goose id -> pigeon session id (`gse_...`). pigeon stores the goose id in
 * `sessions.backend_session_id`; if a session was registered more than once,
 * the newest registration wins. Null when the DB, table or column is missing.
 */
export function buildGoosePigeonMap(routingDbPath: string): Map<string, string> | null {
  if (!routingDbPath || !existsSync(routingDbPath)) return null;
  let db: Database | undefined;
  try {
    db = new Database(routingDbPath, { readonly: true });
    const rows = db
      .query<{ session_id: string; backend_session_id: string }, []>(
        `SELECT session_id, backend_session_id FROM sessions
          WHERE backend_session_id IS NOT NULL AND backend_session_id <> ''
          ORDER BY updated_at ASC, session_id ASC`,
      )
      .all();
    const map = new Map<string, string>();
    for (const r of rows) map.set(r.backend_session_id, r.session_id); // later = newer wins
    return map;
  } catch {
    return null;
  } finally {
    try {
      db?.close();
    } catch {}
  }
}

function errored(s: HonkSession): boolean {
  return s.lastError !== null && !s.running;
}

function ms(v: string | null): number {
  if (!v) return 0;
  const t = Date.parse(v);
  return Number.isFinite(t) ? t : 0;
}

/** goose's own sort key (session_manager: last_message_at, else updated_at). */
function recency(s: HonkSession): number {
  return s.lastMessageAt ? ms(s.lastMessageAt) : ms(s.updatedAt);
}

export interface GooseRowsOptions {
  /** Browse mode: the size of each window -- human sessions, and recipe runs separately. */
  limit: number;
  /** `--ids` mode: the requested ids (only `goose:` ones are used). null = browse. */
  ids: string[] | null;
  /** pigeon unread map keyed by pigeon session id; null = routing DB unreadable. */
  unread: Map<string, Pick<UnreadEntry, "unread" | "last_event_id">> | null;
  pigeonIds: Map<string, string> | null;
  /** Optional browse-mode recency floor (ms). null = no floor. */
  floorMs?: number | null;
}

/**
 * Turn honk's list into picker rows.
 *
 * Browse mode keeps the `limit` most recent NON-recipe sessions, then, in a
 * separate window of the same size, the most recent recipe runs.
 * Recipe runs (lanes, stall-watch coordinators, some test runs) arrive every
 * few minutes, so counting them against the human window would push human chats
 * out of it. Recipe rows are marked `automated` in both modes: the ordinary
 * picker hides them, ,fs id search finds them, and `--ids` (the stall-watch
 * picker) returns exactly the ids asked for.
 */
export function gooseRows(sessions: HonkSession[], opts: GooseRowsOptions): GooseRow[] {
  let picked: HonkSession[];
  const live = sessions.filter((s) => !s.archivedAt);
  if (opts.ids !== null) {
    const wanted = new Set(opts.ids.filter(isGooseId).map((id) => id.slice(GOOSE_ID_PREFIX.length)));
    picked = live.filter((s) => wanted.has(s.sessionId));
  } else {
    const floor = opts.floorMs ?? null;
    const window = (list: HonkSession[]) =>
      list
        .map((s) => ({ s, t: recency(s) }))
        .filter((x) => floor === null || x.t >= floor)
        .sort((a, b) => b.t - a.t || (a.s.sessionId < b.s.sessionId ? -1 : 1))
        .slice(0, Math.max(0, opts.limit))
        .map((x) => x.s);
    const human = live.filter((s) => !s.hasRecipe);
    const failedRecently = (s: HonkSession) =>
      errored(s) && (floor === null || (s.lastError?.at ?? recency(s) / 1000) * 1000 >= floor);
    const needsYou = (s: HonkSession) => s.running || (s.pendingRequests ?? 0) > 0 || failedRecently(s);
    picked = [
      ...human.filter(needsYou),
      ...window(human.filter((s) => !needsYou(s))),
      ...window(live.filter((s) => s.hasRecipe)),
    ];
  }

  return picked.map((s): GooseRow => {
    const id = GOOSE_ID_PREFIX + s.sessionId;
    const t = recency(s);
    const pending = s.pendingRequests ?? 0;
    const pigeonId = opts.pigeonIds?.get(s.sessionId) ?? null;

    let unread: number | null = null;
    let unread_state: "counted" | "absent" | "unavailable" = "unavailable";
    let last_event_id: number | null = null;
    if (opts.unread !== null) {
      const entry = pigeonId ? opts.unread.get(pigeonId) : undefined;
      if (entry) {
        unread = entry.unread;
        unread_state = "counted";
        last_event_id = entry.last_event_id;
      } else {
        unread_state = "absent";
      }
    }

    const row: GooseRow = {
      id,
      root_id: id,
      parent_id: null,
      title: s.title,
      directory: s.cwd,
      time_updated: t,
      activity: s.running ? "working" : "idle",
      error: errored(s),
      pendingPermissions: Array.from({ length: pending }, () => "honk"),
      pendingQuestions: [],
      lastActivity: t,
      updatedAt: t,
      unread,
      unread_state,
      last_event_id,
      origin: s.hasRecipe ? RECIPE_ORIGIN : null,
      automated: s.hasRecipe,
      pigeon_session_id: pigeonId,
      harness: "goose",
    };
    if (opts.ids !== null) row.matched_ids = [id];
    return row;
  });
}

export type GooseFetch = { kind: "skip" } | HonkListResult;

export interface StartGooseFetchOptions {
  env: Record<string, string | undefined>;
  which?: (bin: string) => string | null;
  ids: string[] | null;
  limit?: number;
  since?: string | null;
  timeoutMs?: number;
}

export async function startGooseFetch(opts: StartGooseFetchOptions): Promise<GooseFetch> {
  if (opts.ids !== null && !opts.ids.some(isGooseId)) return { kind: "skip" };
  const bin = resolveHonkBin(opts.env, opts.which);
  if (bin.kind === "absent") return { kind: "skip" };
  if (bin.kind === "error") return { kind: "error", message: bin.message };
  const { extraArgs, wide } = buildHonkListExtraArgs({
    ids: opts.ids,
    limit: opts.limit,
    since: opts.since,
  });
  const timeoutMs = opts.timeoutMs ?? (wide ? HONK_WIDE_TIMEOUT_MS : HONK_TIMEOUT_MS);
  return runHonkList(bin.bin, timeoutMs, extraArgs);
}

export interface FinishGooseRowsOptions {
  limit: number;
  ids: string[] | null;
  routingDbPath: string;
  floorMs?: number | null;
  onWarn: (msg: string) => void;
}

export function finishGooseRows(fetched: GooseFetch, opts: FinishGooseRowsOptions): GooseRow[] {
  if (fetched.kind === "skip") return [];
  if (fetched.kind === "error") {
    opts.onWarn(`goose sessions unavailable: ${fetched.message} -- they are missing from this list`);
    return [];
  }
  const unread = buildUnreadMap(opts.routingDbPath, opts.onWarn);
  const pigeonIds = unread === null ? null : buildGoosePigeonMap(opts.routingDbPath);
  return gooseRows(fetched.sessions, {
    limit: opts.limit,
    ids: opts.ids,
    unread,
    pigeonIds,
    floorMs: opts.floorMs ?? null,
  });
}

export async function loadGooseRows(
  opts: StartGooseFetchOptions & FinishGooseRowsOptions,
): Promise<GooseRow[]> {
  return finishGooseRows(await startGooseFetch(opts), opts);
}
