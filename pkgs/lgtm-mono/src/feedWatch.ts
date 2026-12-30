/**
 * Watch the lgtm-mono (and lgtm-substrate) Azure DevOps package-feed PATs for
 * auth failure or upcoming expiry (lgtm-oqw2.75).
 *
 *   lgtm-mono-feed-watch   # one check; run by a 6-hour user timer
 *
 * Without the lgtm-mono feed PAT (~/.config/lgtm/mono-feed/netrc), every mono
 * bazel ownership rdeps query exits 3, each head gets 3 plumbing holds then an
 * undetermined-ownership page, and Gradle dependency resolution (lgtm-gradlew)
 * cannot fetch private Maven artifacts.
 *
 * What this checks for each configured target:
 * - Authenticated GET against the private Maven feed (the lgtm_feed_url of the org
 *   config secret, as in kill-switch.sh's probe), sending Basic auth directly in Node fetch (never
 *   argv, never logged).
 * - HTTP 401/403/203 (or missing/unparseable required credential): pages
 *   immediately (severity error), repaging every 23 h while still failing.
 * - Other HTTP errors or network failures: pages (warning) after 2 consecutive
 *   failures, repaging every 23 h.
 * - Recovery to HTTP 200 after a failure page: emits one info recovery line.
 * - Expiry reminders from a sibling expiry.json ({ expiresOn: "YYYY-MM-DD" }):
 *   warns once at <= 14 days, warns once at <= 7 days, and pages error every
 *   23 h at/past expiry (unless an auth-failure page already fired). When
 *   expiresOn is updated after renewal, milestones reset automatically.
 * - Persists state to <stateDir>/mono-feed-watch.json (mode 0600), which
 *   undeterminedAlert.ts reads so plumbing-undetermined pages can point to a
 *   failing feed probe as the likely cause.
 *
 * Exit 0 when reported or nothing to say; 1 when a latchable page was owed and
 * pigeon refused it (so the systemd unit shows failed).
 */
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { deliverAlert } from "./alert.js";
import { resolveStateDir, resolveMonoServiceDir } from "./paths.js";
import { log } from "./log.js";
import { getLgtmFeedUrl } from "./orgConfig.js";

export const REPAGE_MS = 23 * 60 * 60_000;
export const PROBE_FAIL_MIN_CONSECUTIVE = 2;
export const EXPIRY_CONFIG_REPAGE_MS = 7 * 24 * 60 * 60_000;
export const FEED_PROBE_TIMEOUT_MS = 20_000;

export interface FeedTarget {
  id: string;
  label: string;
  format: "netrc" | "raw";
  credPath: string;
  expiryPath: string;
  probeUrl: string;
  /** Why probeUrl could not be resolved (org config unreadable); probeUrl is "" then. Never holds a config value. */
  probeUrlError?: string;
  optional: boolean;
  skipWhenKillSwitch: boolean;
  renewalHint: string;
}

/**
 * The feed probe URL: LGTM_FEED_PROBE_URL wins, otherwise lgtm_feed_url from the org config. A config
 * failure is returned, not thrown, so the targets still exist and the failure is paged through the
 * normal probe_failed path.
 */
function resolveProbeUrl(): { probeUrl: string; probeUrlError?: string } {
  const fromEnv = process.env.LGTM_FEED_PROBE_URL;
  if (fromEnv) return { probeUrl: fromEnv };
  try {
    return { probeUrl: getLgtmFeedUrl() };
  } catch (err) {
    return {
      probeUrl: "",
      probeUrlError: `cannot resolve the feed probe URL (set LGTM_FEED_PROBE_URL or fix the org config): ${err instanceof Error ? err.message : String(err)}`,
    };
  }
}

export function defaultTargets(home = homedir()): FeedTarget[] {
  const { probeUrl, probeUrlError } = resolveProbeUrl();
  const monoFeedDir = process.env.LGTM_MONO_FEED_DIR || join(home, ".config", "lgtm", "mono-feed");
  const substrateDir = process.env.LGTM_SUBSTRATE_FEED_DIR || join(home, ".config", "lgtm-substrate");
  return [
    {
      id: "lgtm-mono",
      label: "lgtm-mono-feed-read",
      format: "netrc",
      credPath: join(monoFeedDir, "netrc"),
      expiryPath: join(monoFeedDir, "expiry.json"),
      probeUrl,
      ...(probeUrlError ? { probeUrlError } : {}),
      optional: false,
      skipWhenKillSwitch: true,
      renewalHint:
        `Renew lgtm-mono-feed-read in ADO (User settings > Personal access tokens, Jonathan's account), ` +
        `update ${join(monoFeedDir, "netrc")}, and update expiresOn in ${join(monoFeedDir, "expiry.json")}.`,
    },
    {
      id: "lgtm-substrate",
      label: "lgtm-substrate-feed-read",
      format: "raw",
      credPath: join(substrateDir, "feed-read.pat"),
      expiryPath: join(substrateDir, "expiry.json"),
      probeUrl,
      ...(probeUrlError ? { probeUrlError } : {}),
      optional: true,
      skipWhenKillSwitch: false,
      renewalHint:
        `Renew the Substrate feed PAT in ADO (User settings > Personal access tokens, Jonathan's account), ` +
        `update ${join(substrateDir, "feed-read.pat")} (and run substrate/scripts/update.sh if the cluster is active), ` +
        `and update expiresOn in ${join(substrateDir, "expiry.json")}.`,
    },
  ];
}

export type FeedProbeResult =
  | { kind: "ok"; httpStatus: number; detail: string }
  | { kind: "auth_failed"; httpStatus?: number; detail: string }
  | { kind: "probe_failed"; httpStatus?: number; detail: string }
  | { kind: "skip"; detail: string };

export type ExpiryConfigResult =
  | { ok: true; expiresOn: string; name?: string }
  | { ok: false; reason: string };

export interface TargetWatchState {
  lastCheckedAt?: string;
  status?: "ok" | "auth_failed" | "probe_failed" | "skipped";
  httpStatus?: number;
  detail?: string;
  firstFailAt?: string;
  lastFailAt?: string;
  failures?: number;
  pagedAt?: string;
  pagedKind?: "auth_failed" | "probe_failed";
  expiryConfigPagedAt?: string;
  reminded?: {
    expiresOn: string;
    milestones: string[];
    expiredPagedAt?: string;
  };
}

export interface FeedWatchState {
  version: 1;
  targets: Record<string, TargetWatchState>;
}

export type PageLatch =
  | { kind: "probe"; pagedKind: "auth_failed" | "probe_failed" }
  | { kind: "recovery" }
  | { kind: "expiry_config" }
  | { kind: "expiry_milestone"; expiresOn: string; milestone: "14d" | "7d" }
  | { kind: "expiry_past"; expiresOn: string };

export interface PlannedPage {
  severity: "error" | "warning" | "info";
  text: string;
  latch: PageLatch;
}

export interface TargetDecision {
  next: TargetWatchState;
  pages: PlannedPage[];
}

/**
 * Parse a .netrc file for the given host. Matches kill-switch.sh's awk logic
 * (whitespace-delimited tokens, ignoring # comment lines) with a `default`
 * fallback (as curl and bazel accept). Returns { login, password } for the
 * first matching `machine <host>` (or `default` if no machine matches), or null.
 */
export function parseNetrc(content: string, host: string): { login: string; password: string } | null {
  const targetHost = host.toLowerCase();
  const tokens: string[] = [];
  for (const rawLine of content.split(/\r?\n/)) {
    const trimmed = rawLine.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    tokens.push(...trimmed.split(/\s+/));
  }

  let section: "none" | "match" | "default" = "none";
  let matchLogin = "";
  let matchPassword = "";
  let defaultLogin = "";
  let defaultPassword = "";

  for (let i = 0; i < tokens.length; i++) {
    const tok = tokens[i];
    if (tok === "machine") {
      if (section === "match" && matchPassword) break;
      const machineHost = (tokens[i + 1] ?? "").toLowerCase();
      section = machineHost === targetHost ? "match" : "none";
      if (section === "match") {
        matchLogin = "";
        matchPassword = "";
      }
      i++;
    } else if (tok === "default") {
      if (section === "match" && matchPassword) break;
      section = "default";
      defaultLogin = "";
      defaultPassword = "";
    } else if (tok === "login") {
      const val = tokens[i + 1] ?? "";
      if (section === "match") matchLogin = val;
      else if (section === "default") defaultLogin = val;
      i++;
    } else if (tok === "password") {
      const val = tokens[i + 1] ?? "";
      if (section === "match") matchPassword = val;
      else if (section === "default") defaultPassword = val;
      i++;
    }
  }

  if (matchPassword) return { login: matchLogin || "x", password: matchPassword };
  if (defaultPassword) return { login: defaultLogin || "x", password: defaultPassword };
  return null;
}

/**
 * Validate YYYY-MM-DD as a real UTC calendar date and return UTC midnight ms, or null.
 */
export function parseIsoDateUtc(value: string): number | null {
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value);
  if (!match) return null;
  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  const ms = Date.UTC(year, month - 1, day);
  const d = new Date(ms);
  if (d.getUTCFullYear() !== year || d.getUTCMonth() !== month - 1 || d.getUTCDate() !== day) {
    return null;
  }
  return ms;
}

/**
 * Signed whole days from `now`'s UTC date to `expiresOn` (0 = expires today, negative = past).
 */
export function daysUntil(expiresOn: string, now: Date): number | null {
  const expMs = parseIsoDateUtc(expiresOn);
  if (expMs === null) return null;
  const todayMs = Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate());
  return Math.round((expMs - todayMs) / 86_400_000);
}

export function readExpiryConfig(path: string): ExpiryConfigResult {
  if (!existsSync(path)) {
    return { ok: false, reason: `missing (${path})` };
  }
  try {
    const parsed = JSON.parse(readFileSync(path, "utf8"));
    if (!parsed || typeof parsed !== "object" || typeof parsed.expiresOn !== "string") {
      return { ok: false, reason: `missing string expiresOn in ${path}` };
    }
    if (parseIsoDateUtc(parsed.expiresOn) === null) {
      return { ok: false, reason: `invalid expiresOn "${parsed.expiresOn}" in ${path} (want YYYY-MM-DD)` };
    }
    return {
      ok: true,
      expiresOn: parsed.expiresOn,
      name: typeof parsed.name === "string" ? parsed.name : undefined,
    };
  } catch (err) {
    return { ok: false, reason: `unreadable ${path}: ${err instanceof Error ? err.message : String(err)}` };
  }
}

export type FetchLike = (url: string, init: RequestInit) => Promise<{ status: number }>;

export async function probeFeedTarget(
  target: FeedTarget,
  opts: { serviceDir: string; fetchFn?: FetchLike },
): Promise<FeedProbeResult> {
  if (target.skipWhenKillSwitch && existsSync(join(opts.serviceDir, "kill-switch.json"))) {
    return { kind: "skip", detail: "kill switch on" };
  }
  const credPresent = existsSync(target.credPath);
  if (!credPresent && target.optional) return { kind: "skip", detail: "credential file absent (optional)" };
  // Reported through the normal probe_failed path (paged after 2 consecutive failures), not thrown.
  if (target.probeUrlError) {
    return { kind: "probe_failed", detail: target.probeUrlError };
  }
  if (!credPresent) {
    return { kind: "auth_failed", detail: `credential file missing (${target.credPath})` };
  }

  let probeParsedUrl: URL;
  try {
    probeParsedUrl = new URL(target.probeUrl);
  } catch {
    return { kind: "probe_failed", detail: `invalid probeUrl` };
  }
  if (probeParsedUrl.protocol !== "https:" || probeParsedUrl.hostname.toLowerCase() !== "pkgs.dev.azure.com") {
    return {
      kind: "probe_failed",
      detail: `refusing to send feed PAT to non-ADO URL (${probeParsedUrl.protocol}//${probeParsedUrl.hostname})`,
    };
  }

  let login: string;
  let password: string;
  try {
    const raw = readFileSync(target.credPath, "utf8");
    if (target.format === "netrc") {
      const host = probeParsedUrl.hostname;
      const parsed = parseNetrc(raw, host);
      if (!parsed) {
        return { kind: "auth_failed", detail: `no password for ${host} in ${target.credPath}` };
      }
      login = parsed.login;
      password = parsed.password;
    } else {
      const trimmed = raw.trim();
      if (!trimmed) {
        return { kind: "auth_failed", detail: `empty credential file (${target.credPath})` };
      }
      login = "x";
      password = trimmed;
    }
  } catch (err) {
    return {
      kind: "auth_failed",
      detail: `cannot read ${target.credPath}: ${err instanceof Error ? err.message : String(err)}`,
    };
  }

  const authHeader = `Basic ${Buffer.from(`${login}:${password}`).toString("base64")}`;
  const fetchFn: FetchLike = opts.fetchFn ?? ((url, init) => fetch(url, init));
  try {
    const res = await fetchFn(target.probeUrl, {
      method: "GET",
      headers: {
        Authorization: authHeader,
        "X-TFS-FedAuthRedirect": "Suppress",
      },
      redirect: "manual",
      signal: AbortSignal.timeout(FEED_PROBE_TIMEOUT_MS),
    });
    if (res.status === 200) {
      return { kind: "ok", httpStatus: 200, detail: "HTTP 200" };
    }
    if (res.status === 401 || res.status === 403 || res.status === 203) {
      return { kind: "auth_failed", httpStatus: res.status, detail: `HTTP ${res.status}` };
    }
    return { kind: "probe_failed", httpStatus: res.status, detail: `HTTP ${res.status}` };
  } catch (err) {
    return {
      kind: "probe_failed",
      detail: `network error: ${err instanceof Error ? err.message : String(err)}`,
    };
  }
}

function elapsedSince(iso: string | undefined, now: Date): number {
  if (!iso) return Number.POSITIVE_INFINITY;
  const t = Date.parse(iso);
  if (Number.isNaN(t)) return Number.POSITIVE_INFINITY;
  return now.getTime() - t;
}

/**
 * Pure decision function for one feed target.
 */
export function decideTarget(
  state: TargetWatchState,
  probe: FeedProbeResult,
  expiry: ExpiryConfigResult,
  target: FeedTarget,
  now: Date,
): TargetDecision {
  const nowIso = now.toISOString();
  const pages: PlannedPage[] = [];

  if (probe.kind === "skip") {
    return {
      next: {
        lastCheckedAt: nowIso,
        status: "skipped",
        detail: probe.detail,
        ...(state.reminded ? { reminded: state.reminded } : {}),
        ...(state.expiryConfigPagedAt ? { expiryConfigPagedAt: state.expiryConfigPagedAt } : {}),
      },
      pages: [],
    };
  }

  let next: TargetWatchState = {
    ...state,
    lastCheckedAt: nowIso,
    status: probe.kind,
    httpStatus: probe.httpStatus,
    detail: probe.detail,
  };

  if (probe.kind === "ok") {
    if (state.pagedAt) {
      pages.push({
        severity: "info",
        latch: { kind: "recovery" },
        text: `${target.label} package-feed check recovered (${probe.detail}; failing since ${state.firstFailAt ?? "unknown"}).`,
      });
    }
    delete next.firstFailAt;
    delete next.lastFailAt;
    delete next.failures;
    delete next.pagedAt;
    delete next.pagedKind;
  } else if (probe.kind === "auth_failed") {
    const failures = (state.failures ?? 0) + 1;
    const firstFailAt = state.firstFailAt ?? nowIso;
    next = {
      ...next,
      firstFailAt,
      lastFailAt: nowIso,
      failures,
    };
    const shouldPage =
      !state.pagedAt ||
      state.pagedKind !== "auth_failed" ||
      elapsedSince(state.pagedAt, now) >= REPAGE_MS;
    if (shouldPage) {
      const impact =
        target.id === "lgtm-mono"
          ? "Every mono bazel ownership verdict will come out undetermined and Gradle dependency resolution (lgtm-gradlew) will fail while this lasts."
          : "Agent Substrate impact/Gradle runs against the private Maven feed will fail while this lasts.";
      pages.push({
        severity: "error",
        latch: { kind: "probe", pagedKind: "auth_failed" },
        text:
          `${target.label} package-feed auth FAILED (${probe.detail}, since ${firstFailAt}). ` +
          `${impact} ${target.renewalHint}`,
      });
    }
  } else {
    // probe_failed (network / 5xx)
    const failures = (state.failures ?? 0) + 1;
    const firstFailAt = state.firstFailAt ?? nowIso;
    next = {
      ...next,
      firstFailAt,
      lastFailAt: nowIso,
      failures,
    };
    const shouldPage =
      failures >= PROBE_FAIL_MIN_CONSECUTIVE &&
      (!state.pagedAt || elapsedSince(state.pagedAt, now) >= REPAGE_MS);
    if (shouldPage) {
      pages.push({
        severity: "warning",
        latch: { kind: "probe", pagedKind: "probe_failed" },
        text:
          `${target.label} package-feed probe failed ${failures} consecutive times ` +
          `(since ${firstFailAt}; last: ${probe.detail}). Whether the PAT is still valid is unknown.`,
      });
    }
  }

  // Expiry reminder check
  if (!expiry.ok) {
    if (elapsedSince(state.expiryConfigPagedAt, now) >= EXPIRY_CONFIG_REPAGE_MS) {
      pages.push({
        severity: "warning",
        latch: { kind: "expiry_config" },
        text:
          `${target.label} expiry reminder config is unreadable (${expiry.reason}). ` +
          `Create/fix ${target.expiryPath} with {"expiresOn":"YYYY-MM-DD"} so pre-expiry reminders can fire.`,
      });
    }
  } else {
    delete next.expiryConfigPagedAt;
    const prevReminded = state.reminded?.expiresOn === expiry.expiresOn ? state.reminded : undefined;
    const milestones = prevReminded ? [...prevReminded.milestones] : [];
    next.reminded = {
      expiresOn: expiry.expiresOn,
      milestones,
      ...(prevReminded?.expiredPagedAt ? { expiredPagedAt: prevReminded.expiredPagedAt } : {}),
    };

    const days = daysUntil(expiry.expiresOn, now);
    if (days !== null) {
      if (days <= 0) {
        if (probe.kind !== "auth_failed" && elapsedSince(prevReminded?.expiredPagedAt, now) >= REPAGE_MS) {
          const when = days === 0 ? `today (${expiry.expiresOn})` : `${-days} day(s) ago (${expiry.expiresOn})`;
          pages.push({
            severity: "error",
            latch: { kind: "expiry_past", expiresOn: expiry.expiresOn },
            text:
              `${target.label} package-feed PAT reached its recorded expiry ${when} ` +
              `(live probe currently: ${probe.detail}). ${target.renewalHint}`,
          });
        }
      } else if (days <= 7) {
        if (!milestones.includes("7d")) {
          pages.push({
            severity: "warning",
            latch: { kind: "expiry_milestone", expiresOn: expiry.expiresOn, milestone: "7d" },
            text:
              `${target.label} package-feed PAT expires in ${days} day(s) (on ${expiry.expiresOn}). ` +
              `${target.renewalHint}`,
          });
        }
      } else if (days <= 14) {
        if (!milestones.includes("14d")) {
          pages.push({
            severity: "warning",
            latch: { kind: "expiry_milestone", expiresOn: expiry.expiresOn, milestone: "14d" },
            text:
              `${target.label} package-feed PAT expires in ${days} days (on ${expiry.expiresOn}). ` +
              `${target.renewalHint}`,
          });
        }
      }
    }
  }

  return { next, pages };
}

export function applyLatch(state: TargetWatchState, latch: PageLatch, now: Date): TargetWatchState {
  const nowIso = now.toISOString();
  const next: TargetWatchState = {
    ...state,
    ...(state.reminded ? { reminded: { ...state.reminded, milestones: [...state.reminded.milestones] } } : {}),
  };
  if (latch.kind === "probe") {
    next.pagedAt = nowIso;
    next.pagedKind = latch.pagedKind;
  } else if (latch.kind === "expiry_config") {
    next.expiryConfigPagedAt = nowIso;
  } else if (latch.kind === "expiry_milestone") {
    const base =
      next.reminded && next.reminded.expiresOn === latch.expiresOn
        ? next.reminded
        : { expiresOn: latch.expiresOn, milestones: [] };
    if (!base.milestones.includes(latch.milestone)) {
      base.milestones.push(latch.milestone);
    }
    next.reminded = base;
  } else if (latch.kind === "expiry_past") {
    const base =
      next.reminded && next.reminded.expiresOn === latch.expiresOn
        ? next.reminded
        : { expiresOn: latch.expiresOn, milestones: [] };
    base.expiredPagedAt = nowIso;
    next.reminded = base;
  }
  return next;
}

export function statePath(stateDir = resolveStateDir()): string {
  return join(stateDir, "mono-feed-watch.json");
}

export function readState(path: string): FeedWatchState {
  try {
    const parsed = JSON.parse(readFileSync(path, "utf8"));
    if (parsed && typeof parsed === "object" && parsed.targets && typeof parsed.targets === "object") {
      return { version: 1, targets: parsed.targets as Record<string, TargetWatchState> };
    }
  } catch {
    // fresh state
  }
  return { version: 1, targets: {} };
}

function writeState(path: string, s: FeedWatchState): void {
  mkdirSync(dirname(path), { recursive: true });
  const tmp = `${path}.${process.pid}.tmp`;
  writeFileSync(tmp, JSON.stringify(s, null, 2) + "\n", { mode: 0o600 });
  renameSync(tmp, path);
}

export async function runOnce(
  opts: {
    targets?: FeedTarget[];
    serviceDir?: string;
    stateFile?: string;
    now?: Date;
    fetchFn?: FetchLike;
    deliver?: (text: string, severity: "error" | "warning" | "info") => Promise<boolean>;
  } = {},
): Promise<number> {
  const targets = opts.targets ?? defaultTargets();
  const serviceDir = opts.serviceDir ?? resolveMonoServiceDir();
  const stateFile = opts.stateFile ?? statePath();
  const now = opts.now ?? new Date();
  const deliver = opts.deliver ?? ((t, s) => deliverAlert(t, s, 15_000));

  const state = readState(stateFile);
  const nextTargets: Record<string, TargetWatchState> = { ...state.targets };
  let exitCode = 0;

  for (const target of targets) {
    const prev = state.targets[target.id] ?? {};
    const probe = await probeFeedTarget(target, { serviceDir, fetchFn: opts.fetchFn });
    const expiry =
      probe.kind === "skip" ? ({ ok: false, reason: "skipped" } as const) : readExpiryConfig(target.expiryPath);
    const decision = decideTarget(prev, probe, expiry, target, now);
    const expirySummary =
      probe.kind === "skip"
        ? "skipped"
        : expiry.ok
          ? `expires ${expiry.expiresOn} (${daysUntil(expiry.expiresOn, now)}d)`
          : `expiry config ${expiry.reason}`;
    log(`mono-feed-watch [${target.id}]: ${probe.kind}: ${probe.detail}; ${expirySummary}`);

    let finalState = decision.next;
    for (const page of decision.pages) {
      const ok = await deliver(page.text, page.severity);
      if (ok) {
        finalState = applyLatch(finalState, page.latch, now);
      } else if (page.latch.kind !== "recovery") {
        log(
          `LGTM-ALERT: mono-feed-watch [${target.id}]: pigeon did not accept page (${page.latch.kind}); will retry next run`,
        );
        exitCode = 1;
      } else {
        log(`mono-feed-watch [${target.id}]: recovery line not accepted by pigeon (not retried)`);
      }
    }
    nextTargets[target.id] = finalState;
  }

  writeState(stateFile, { version: 1, targets: nextTargets });
  return exitCode;
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  runOnce().then(
    (code) => process.exit(code),
    (e) => {
      log(`LGTM-ALERT: mono-feed-watch crashed: ${e instanceof Error ? e.stack : String(e)}`);
      process.exit(1);
    },
  );
}
