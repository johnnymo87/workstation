/**
 * Page when the lgtm-mono container cannot reach GitHub (lgtm-oqw2.87).
 *
 *   lgtm-mono-egress-watch        # one probe; run by a 5-minute user timer
 *
 * On 2026-12-03, from 19:58Z to 21:33Z, every GitHub call from inside the
 * container timed out in the TLS handshake (a host NIC offload broke forwarded
 * TCP: lgtm-oqw2.88). Each cycle logged per-repo warnings, "discovered 0
 * PRs", and reviewed nothing in any repo. Nothing paged: the unit stayed active,
 * so lgtm-mono-failure never fired, and the host itself reached GitHub fine. A
 * colleague noticed first.
 *
 * So the probe runs INSIDE the container's network namespace (`docker exec
 * lgtm-mono curl https://api.github.com/zen`), where the failure lives. Any
 * HTTP status counts as reachable: a 403 or 429 still finished TLS.
 *
 * - Skipped (state reset, no page) when the kill switch is on or the
 *   container is not running: a stopped service is lgtm-mono-failure's
 *   business, and probing it would page for a deliberate stop.
 * - A failure of the probe itself (docker inspect erroring other than "no
 *   such container", docker exec exit 125-127) counts as a failure but pages
 *   as "watch is blind", not as lost egress: a probe that skips its own
 *   breakage goes silent.
 * - Only an unbroken run of failures pages: one success resets the clock, so
 *   partial loss (some calls through) is out of scope.
 * - Pages (error) once the container has failed every probe for
 *   PAGE_AFTER_MS and at least MIN_FAILURES times, then every REPAGE_MS while
 *   still down. A page is latched only once pigeon accepts it.
 * - One recovery line (info) when it comes back after a page.
 * - Each page says whether the HOST reaches GitHub, which separates a
 *   container/forwarding fault from a GitHub or host-wide one.
 *
 * Exit 0 when reported or nothing to say; 1 when a page was owed and pigeon
 * refused it, so the unit fails and shows in `systemctl --user --failed`.
 */
import { execFile } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { deliverAlert } from "./alert.js";
import { resolveStateDir, resolveMonoServiceDir } from "./paths.js";
import { log } from "./log.js";

export const CONTAINER = "lgtm-mono";
export const PROBE_URL = "https://api.github.com/zen";
export const PAGE_AFTER_MS = 20 * 60_000;
export const MIN_FAILURES = 3;
export const REPAGE_MS = 6 * 60 * 60_000;

export type Probe =
  | { kind: "ok"; detail: string }
  | { kind: "fail"; detail: string }
  | { kind: "skip"; detail: string };

export interface WatchState {
  firstFailAt?: string;
  lastFailAt?: string;
  failures?: number;
  lastDetail?: string;
  pagedAt?: string;
}

export interface Decision {
  next: WatchState;
  page?: { severity: "error" | "info"; text: string; latch: boolean };
}

function minutes(ms: number): number {
  return Math.round(ms / 60_000);
}

/** Pure: fold one probe into the state; say what, if anything, to page. */
export function decide(
  state: WatchState,
  probe: Probe,
  now: Date,
  hostReaches: () => string = () => "unknown",
): Decision {
  if (probe.kind === "skip") return { next: {} };
  if (probe.kind === "ok") {
    if (!state.pagedAt || !state.firstFailAt) return { next: {} };
    const down = minutes(now.getTime() - Date.parse(state.firstFailAt));
    return {
      next: {},
      page: {
        severity: "info",
        latch: false,
        text: `lgtm-mono reaches GitHub again (${probe.detail}); it could not for about ${down} min, from ${state.firstFailAt}.`,
      },
    };
  }
  const firstFailAt = state.firstFailAt ?? now.toISOString();
  const failures = (state.failures ?? 0) + 1;
  const next: WatchState = {
    ...state,
    firstFailAt,
    lastFailAt: now.toISOString(),
    failures,
    lastDetail: probe.detail,
  };
  const downMs = now.getTime() - Date.parse(firstFailAt);
  if (downMs < PAGE_AFTER_MS || failures < MIN_FAILURES) return { next };
  if (state.pagedAt && now.getTime() - Date.parse(state.pagedAt) < REPAGE_MS) return { next };
  if (probe.detail.startsWith(PROBE_BROKEN)) {
    return {
      next,
      page: {
        severity: "error",
        latch: true,
        text:
          `lgtm-mono egress watch is blind: its probe has failed ${failures} times over ${minutes(downMs)} min without reaching curl ` +
          `(since ${firstFailAt}; last: ${probe.detail}). Whether lgtm-mono reaches GitHub is unknown. ` +
          `Check: docker inspect ${CONTAINER}; docker exec ${CONTAINER} curl -sv ${PROBE_URL}.`,
      },
    };
  }
  return {
    next,
    page: {
      severity: "error",
      latch: true,
      text:
        `lgtm-mono cannot reach GitHub: ${failures} probes from inside the container have failed over ${minutes(downMs)} min ` +
        `(since ${firstFailAt}; last: ${probe.detail}). Every review cycle discovers nothing while this lasts, in every owned repo. ` +
        `Host reaches GitHub: ${hostReaches()}. ` +
        `Check: docker exec ${CONTAINER} curl -sv ${PROBE_URL}; docker logs --since 30m ${CONTAINER} | grep -c 'TLS handshake timeout'. ` +
        `(2026-12-03's cause was the eth0 rx-gro-hw offload, lgtm-oqw2.88.)`,
    },
  };
}

type Exec = (
  cmd: string,
  args: string[],
  timeoutMs: number,
) => Promise<{ code: number; stdout: string; stderr: string }>;

export const realExec: Exec = (cmd, args, timeoutMs) =>
  new Promise((resolve) => {
    execFile(cmd, args, { timeout: timeoutMs, encoding: "utf8" }, (err, stdout, stderr) => {
      const code = err
        ? typeof (err as { code?: unknown }).code === "number"
          ? (err as { code: number }).code
          : 1
        : 0;
      resolve({ code, stdout: String(stdout ?? ""), stderr: String(stderr ?? "") });
    });
  });

export const PROBE_BROKEN = "probe broken";

export async function probeContainer(exec: Exec, serviceDir: string): Promise<Probe> {
  if (existsSync(join(serviceDir, "kill-switch.json"))) return { kind: "skip", detail: "kill switch on" };
  const st = await exec("docker", ["inspect", "-f", "{{.State.Status}}", CONTAINER], 20_000);
  if (st.code !== 0) {
    if (/no such (object|container)/i.test(st.stderr)) return { kind: "skip", detail: "container absent" };
    return {
      kind: "fail",
      detail: `${PROBE_BROKEN}: docker inspect exit ${st.code}: ${st.stderr.trim().split("\n").pop()?.slice(0, 160) ?? ""}`,
    };
  }
  if (st.stdout.trim() !== "running") return { kind: "skip", detail: `container ${st.stdout.trim()}` };
  const r = await exec(
    "docker",
    ["exec", CONTAINER, "curl", "-sS", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "20", PROBE_URL],
    40_000,
  );
  const status = r.stdout.trim();
  if (r.code === 0 && /^[1-5]\d\d$/.test(status)) return { kind: "ok", detail: `HTTP ${status}` };
  const why = r.stderr.trim().split("\n").pop()?.slice(0, 200) || `exit ${r.code}`;
  if (r.code >= 125 && r.code <= 127) {
    return { kind: "fail", detail: `${PROBE_BROKEN}: docker exec exit ${r.code}: ${why}` };
  }
  return { kind: "fail", detail: `curl exit ${r.code}: ${why}` };
}

async function hostProbe(): Promise<string> {
  try {
    const res = await fetch(PROBE_URL, { signal: AbortSignal.timeout(15_000) });
    return `yes (HTTP ${res.status})`;
  } catch (e) {
    return `no (${e instanceof Error ? e.message : String(e)})`;
  }
}

export function statePath(stateDir = resolveStateDir()): string {
  return join(stateDir, "mono-egress-watch.json");
}

export function readState(path: string): WatchState {
  try {
    const parsed = JSON.parse(readFileSync(path, "utf8"));
    return parsed && typeof parsed === "object" ? (parsed as WatchState) : {};
  } catch {
    return {};
  }
}

function writeState(path: string, s: WatchState): void {
  mkdirSync(dirname(path), { recursive: true });
  const tmp = `${path}.${process.pid}.tmp`;
  writeFileSync(tmp, JSON.stringify(s, null, 2) + "\n", { mode: 0o600 });
  renameSync(tmp, path);
}

export async function runOnce(
  opts: {
    exec?: Exec;
    serviceDir?: string;
    stateFile?: string;
    now?: Date;
    deliver?: (text: string, severity: "error" | "info") => Promise<boolean>;
    hostReaches?: () => Promise<string>;
  } = {},
): Promise<number> {
  const stateFile = opts.stateFile ?? statePath();
  const probe = await probeContainer(opts.exec ?? realExec, opts.serviceDir ?? resolveMonoServiceDir());
  const state = readState(stateFile);
  const host = probe.kind === "fail" ? await (opts.hostReaches ?? hostProbe)() : "unknown";
  const now = opts.now ?? new Date();
  const d = decide(state, probe, now, () => host);
  log(
    `mono-egress-watch: ${probe.kind}: ${probe.detail}${d.next.failures ? ` (failures ${d.next.failures} since ${d.next.firstFailAt})` : ""}`,
  );
  let code = 0;
  if (d.page) {
    const ok = await (opts.deliver ?? ((t, s) => deliverAlert(t, s, 15_000)))(d.page.text, d.page.severity);
    if (d.page.latch) {
      if (ok) d.next.pagedAt = now.toISOString();
      else {
        log("LGTM-ALERT: mono-egress-watch: pigeon did not accept the page; will retry next run");
        code = 1;
      }
    } else if (!ok) {
      log("mono-egress-watch: recovery line not accepted by pigeon (not retried)");
    }
  }
  writeState(stateFile, d.next);
  return code;
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  runOnce().then(
    (code) => process.exit(code),
    (e) => {
      log(`LGTM-ALERT: mono-egress-watch crashed: ${e instanceof Error ? e.stack : String(e)}`);
      process.exit(1);
    },
  );
}
