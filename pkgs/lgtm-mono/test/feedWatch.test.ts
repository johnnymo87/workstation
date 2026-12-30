import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  applyLatch,
  daysUntil,
  decideTarget,
  defaultTargets,
  EXPIRY_CONFIG_REPAGE_MS,
  parseIsoDateUtc,
  parseNetrc,
  probeFeedTarget,
  readExpiryConfig,
  REPAGE_MS,
  runOnce,
  type ExpiryConfigResult,
  type FeedProbeResult,
  type FeedTarget,
  type TargetWatchState,
} from "../src/feedWatch.js";

const t0 = new Date("2026-12-04T12:00:00Z");
const at = (ms: number) => new Date(t0.getTime() + ms);

function makeTarget(overrides: Partial<FeedTarget> = {}): FeedTarget {
  return {
    id: "lgtm-mono",
    label: "lgtm-mono-feed-read",
    format: "netrc",
    credPath: "/tmp/nonexistent-netrc",
    expiryPath: "/tmp/nonexistent-expiry.json",
    probeUrl: "https://pkgs.dev.azure.com/example/Example/_packaging/maven-local/maven/v1/x/maven-metadata.xml",
    optional: false,
    skipWhenKillSwitch: true,
    renewalHint: "Renew in ADO and update netrc + expiry.json.",
    ...overrides,
  };
}

describe("parseNetrc", () => {
  it("parses multi-line and single-line netrc entries and ignores comments", () => {
    const content = `
      # comment line
      machine other.example.com login a password b
      machine PKGS.DEV.AZURE.COM
        login seat-bot
        password super-secret-val
      machine trailing.example.com login c password d
    `;
    expect(parseNetrc(content, "pkgs.dev.azure.com")).toEqual({
      login: "seat-bot",
      password: "super-secret-val",
    });
  });

  it("defaults login to x when omitted", () => {
    expect(parseNetrc("machine pkgs.dev.azure.com password tok", "pkgs.dev.azure.com")).toEqual({
      login: "x",
      password: "tok",
    });
  });

  it("falls back to default entry when no machine matches, and prefers machine over default", () => {
    expect(parseNetrc("default login defu password defp", "pkgs.dev.azure.com")).toEqual({
      login: "defu",
      password: "defp",
    });
    expect(
      parseNetrc("default login defu password defp\nmachine pkgs.dev.azure.com login u password p", "pkgs.dev.azure.com"),
    ).toEqual({
      login: "u",
      password: "p",
    });
  });

  it("returns null when host or password is missing", () => {
    expect(parseNetrc("machine other.host login u password p", "pkgs.dev.azure.com")).toBeNull();
    expect(parseNetrc("machine pkgs.dev.azure.com login u", "pkgs.dev.azure.com")).toBeNull();
  });
});

describe("parseIsoDateUtc and daysUntil", () => {
  it("validates real calendar dates and rejects bogus ones", () => {
    expect(parseIsoDateUtc("2027-01-01")).toBe(Date.UTC(2027, 0, 1));
    expect(parseIsoDateUtc("2027-02-30")).toBeNull();
    expect(parseIsoDateUtc("2027-1-1")).toBeNull();
    expect(parseIsoDateUtc("not-a-date")).toBeNull();
  });

  it("computes signed whole UTC days until expiry", () => {
    expect(daysUntil("2026-12-18", new Date("2026-12-04T23:59:59Z"))).toBe(14);
    expect(daysUntil("2026-12-04", new Date("2026-12-04T00:00:00Z"))).toBe(0);
    expect(daysUntil("2026-12-02", new Date("2026-12-04T12:00:00Z"))).toBe(-2);
  });
});

describe("readExpiryConfig", () => {
  it("reads valid expiry.json and rejects missing/malformed files", () => {
    const dir = mkdtempSync(join(tmpdir(), "feed-watch-exp-"));
    const p = join(dir, "expiry.json");
    expect(readExpiryConfig(p).ok).toBe(false);

    writeFileSync(p, "{ bad json");
    expect(readExpiryConfig(p).ok).toBe(false);

    writeFileSync(p, JSON.stringify({ expiresOn: "2027-02-31" }));
    expect(readExpiryConfig(p).ok).toBe(false);

    writeFileSync(p, JSON.stringify({ name: "lgtm-mono-feed-read", expiresOn: "2027-01-01" }));
    expect(readExpiryConfig(p)).toEqual({ ok: true, expiresOn: "2027-01-01", name: "lgtm-mono-feed-read" });
  });
});

describe("probeFeedTarget", () => {
  it("skips when kill switch is on for skipWhenKillSwitch targets, but probes others", async () => {
    const dir = mkdtempSync(join(tmpdir(), "feed-watch-ks-"));
    writeFileSync(join(dir, "kill-switch.json"), "{}");
    const cred = join(dir, "pat");
    writeFileSync(cred, "bogus-pat\n");

    const skipped = await probeFeedTarget(makeTarget({ credPath: cred, skipWhenKillSwitch: true }), {
      serviceDir: dir,
      fetchFn: async () => ({ status: 200 }),
    });
    expect(skipped.kind).toBe("skip");

    const probed = await probeFeedTarget(
      makeTarget({ id: "lgtm-substrate", format: "raw", credPath: cred, skipWhenKillSwitch: false }),
      { serviceDir: dir, fetchFn: async () => ({ status: 200 }) },
    );
    expect(probed).toEqual({ kind: "ok", httpStatus: 200, detail: "HTTP 200" });
  });

  it("skips optional target when cred file is absent; fails required target", async () => {
    const dir = mkdtempSync(join(tmpdir(), "feed-watch-opt-"));
    const opt = await probeFeedTarget(makeTarget({ optional: true, credPath: join(dir, "missing") }), {
      serviceDir: dir,
    });
    expect(opt.kind).toBe("skip");

    const req = await probeFeedTarget(makeTarget({ optional: false, credPath: join(dir, "missing") }), {
      serviceDir: dir,
    });
    expect(req.kind).toBe("auth_failed");
  });

  it("refuses to send PAT to non-https or non-ADO probe URLs", async () => {
    const dir = mkdtempSync(join(tmpdir(), "feed-watch-url-"));
    const pat = join(dir, "pat");
    writeFileSync(pat, "secret\n");
    let called = false;
    for (const badUrl of ["http://pkgs.dev.azure.com/x", "https://evil.example.com/x"]) {
      const r = await probeFeedTarget(
        makeTarget({ format: "raw", credPath: pat, probeUrl: badUrl }),
        {
          serviceDir: dir,
          fetchFn: async () => {
            called = true;
            return { status: 200 };
          },
        },
      );
      expect(r.kind).toBe("probe_failed");
      expect(r.detail).toContain("refusing");
    }
    expect(called).toBe(false);
  });

  it("sends Basic auth header from netrc and classifies 200 / 401 / 403 / 203 / 503 / network error", async () => {
    const dir = mkdtempSync(join(tmpdir(), "feed-watch-http-"));
    const netrc = join(dir, "netrc");
    writeFileSync(netrc, "machine pkgs.dev.azure.com login dev password bogus-secret-token\n");
    const target = makeTarget({ credPath: netrc });

    let capturedAuth = "";
    const okRes = await probeFeedTarget(target, {
      serviceDir: dir,
      fetchFn: async (_url, init) => {
        capturedAuth = (init.headers as Record<string, string>).Authorization;
        return { status: 200 };
      },
    });
    expect(okRes).toEqual({ kind: "ok", httpStatus: 200, detail: "HTTP 200" });
    expect(capturedAuth).toBe(`Basic ${Buffer.from("dev:bogus-secret-token").toString("base64")}`);

    for (const status of [401, 403, 203]) {
      const r = await probeFeedTarget(target, { serviceDir: dir, fetchFn: async () => ({ status }) });
      expect(r).toEqual({ kind: "auth_failed", httpStatus: status, detail: `HTTP ${status}` });
    }

    const s503 = await probeFeedTarget(target, { serviceDir: dir, fetchFn: async () => ({ status: 503 }) });
    expect(s503).toEqual({ kind: "probe_failed", httpStatus: 503, detail: "HTTP 503" });

    const netErr = await probeFeedTarget(target, {
      serviceDir: dir,
      fetchFn: async () => {
        throw new Error("ECONNRESET");
      },
    });
    expect(netErr.kind).toBe("probe_failed");
    expect(netErr.detail).toContain("ECONNRESET");
  });
});

describe("decideTarget", () => {
  const target = makeTarget();
  const okProbe: FeedProbeResult = { kind: "ok", httpStatus: 200, detail: "HTTP 200" };
  const auth401: FeedProbeResult = { kind: "auth_failed", httpStatus: 401, detail: "HTTP 401" };
  const netFail: FeedProbeResult = { kind: "probe_failed", detail: "network error: timeout" };
  const farExpiry: ExpiryConfigResult = { ok: true, expiresOn: "2027-01-01" };

  it("pages immediately on 401, repages after REPAGE_MS, and emits recovery on 200", () => {
    const d1 = decideTarget({}, auth401, farExpiry, target, t0);
    expect(d1.pages).toHaveLength(1);
    expect(d1.pages[0].severity).toBe("error");
    expect(d1.pages[0].text).toContain("HTTP 401");
    expect(d1.pages[0].text).toContain("undetermined");
    expect(d1.pages[0].text).toContain("lgtm-gradlew");

    const s1 = applyLatch(d1.next, d1.pages[0].latch, t0);

    // 6 hours later: still failing, no repage yet
    const d2 = decideTarget(s1, auth401, farExpiry, target, at(6 * 3600_000));
    expect(d2.pages).toHaveLength(0);

    // 23 hours later: repages
    const d3 = decideTarget(d2.next, auth401, farExpiry, target, at(REPAGE_MS));
    expect(d3.pages).toHaveLength(1);
    expect(d3.pages[0].severity).toBe("error");
    const s3 = applyLatch(d3.next, d3.pages[0].latch, at(REPAGE_MS));

    // Recovers -> info line and cleared failure fields
    const d4 = decideTarget(s3, okProbe, farExpiry, target, at(REPAGE_MS + 3600_000));
    expect(d4.pages).toHaveLength(1);
    expect(d4.pages[0].severity).toBe("info");
    expect(d4.pages[0].text).toContain("recovered");
    expect(d4.next.status).toBe("ok");
    expect(d4.next.pagedAt).toBeUndefined();
    expect(d4.next.failures).toBeUndefined();
  });

  it("waits for 2 consecutive probe_failed before paging warning", () => {
    const d1 = decideTarget({}, netFail, farExpiry, target, t0);
    expect(d1.pages).toHaveLength(0);
    expect(d1.next.failures).toBe(1);

    const d2 = decideTarget(d1.next, netFail, farExpiry, target, at(6 * 3600_000));
    expect(d2.pages).toHaveLength(1);
    expect(d2.pages[0].severity).toBe("warning");
    expect(d2.pages[0].text).toContain("2 consecutive times");
  });

  it("fires 14d and 7d reminders once each, resets on renewal, and errors at/past expiry", () => {
    const exp: ExpiryConfigResult = { ok: true, expiresOn: "2026-12-23" };
    let s: TargetWatchState = {};

    // 19 days left (Dec 4): no reminder
    let d = decideTarget(s, okProbe, exp, target, new Date("2026-12-04T12:00:00Z"));
    expect(d.pages).toHaveLength(0);
    s = d.next;

    // 14 days left (Dec 9): 14d warning
    const dec9 = new Date("2026-12-09T12:00:00Z");
    d = decideTarget(s, okProbe, exp, target, dec9);
    expect(d.pages).toHaveLength(1);
    expect(d.pages[0].severity).toBe("warning");
    expect(d.pages[0].text).toContain("14 days");
    expect(d.pages[0].text).toContain("update netrc + expiry.json");
    s = applyLatch(d.next, d.pages[0].latch, dec9);

    // 12 days left (Dec 11): already reminded 14d
    d = decideTarget(s, okProbe, exp, target, new Date("2026-12-11T12:00:00Z"));
    expect(d.pages).toHaveLength(0);
    s = d.next;

    // 7 days left (Dec 16): 7d warning
    const dec16 = new Date("2026-12-16T12:00:00Z");
    d = decideTarget(s, okProbe, exp, target, dec16);
    expect(d.pages).toHaveLength(1);
    expect(d.pages[0].severity).toBe("warning");
    expect(d.pages[0].text).toContain("7 day(s)");
    s = applyLatch(d.next, d.pages[0].latch, dec16);

    // 3 days left (Dec 20): already reminded 7d
    d = decideTarget(s, okProbe, exp, target, new Date("2026-12-20T12:00:00Z"));
    expect(d.pages).toHaveLength(0);
    s = d.next;

    // Expiry day (Dec 23) with 200 probe: error page
    const dec23 = new Date("2026-12-23T12:00:00Z");
    d = decideTarget(s, okProbe, exp, target, dec23);
    expect(d.pages).toHaveLength(1);
    expect(d.pages[0].severity).toBe("error");
    expect(d.pages[0].text).toContain("today (2026-12-23)");
    s = applyLatch(d.next, d.pages[0].latch, dec23);

    // Renewed to 2027-01-22 -> milestones reset; 14 days before Jan 22 (Jan 8) reminds again
    const renewed: ExpiryConfigResult = { ok: true, expiresOn: "2027-01-22" };
    const jan8 = new Date("2027-01-08T12:00:00Z");
    d = decideTarget(s, okProbe, renewed, target, jan8);
    expect(d.pages).toHaveLength(1);
    expect(d.pages[0].severity).toBe("warning");
    expect(d.pages[0].text).toContain("2027-01-22");
  });

  it("does not double-page expiry_past when auth_failed is active (same run or next run within REPAGE_MS)", () => {
    const exp: ExpiryConfigResult = { ok: true, expiresOn: "2026-12-04" };
    const run1 = new Date("2026-12-04T12:00:00Z");
    const d1 = decideTarget({}, auth401, exp, target, run1);
    expect(d1.pages).toHaveLength(1);
    expect(d1.pages[0].latch.kind).toBe("probe");
    const s1 = applyLatch(d1.next, d1.pages[0].latch, run1);

    // 6 hours later: auth_failed is within REPAGE_MS; expiry_past must stay suppressed
    const run2 = new Date("2026-12-04T18:00:00Z");
    const d2 = decideTarget(s1, auth401, exp, target, run2);
    expect(d2.pages).toHaveLength(0);
  });

  it("warns once per EXPIRY_CONFIG_REPAGE_MS when expiry.json is missing/invalid", () => {
    const bad: ExpiryConfigResult = { ok: false, reason: "missing" };
    const d1 = decideTarget({}, okProbe, bad, target, t0);
    expect(d1.pages).toHaveLength(1);
    expect(d1.pages[0].severity).toBe("warning");
    const s1 = applyLatch(d1.next, d1.pages[0].latch, t0);

    const d2 = decideTarget(s1, okProbe, bad, target, at(24 * 3600_000));
    expect(d2.pages).toHaveLength(0);

    const d3 = decideTarget(d2.next, okProbe, bad, target, at(EXPIRY_CONFIG_REPAGE_MS));
    expect(d3.pages).toHaveLength(1);
  });
});

describe("runOnce", () => {
  it("persists state, pages on 401 with bogus netrc, never leaks PAT, and returns 1 on pigeon refusal", async () => {
    const dir = mkdtempSync(join(tmpdir(), "feed-watch-run-"));
    const BOGUS_SECRET = "DO_NOT_LEAK_THIS_BOGUS_PAT_987654321";
    const netrc = join(dir, "netrc");
    const expiry = join(dir, "expiry.json");
    const stateFile = join(dir, "mono-feed-watch.json");
    writeFileSync(netrc, `machine pkgs.dev.azure.com login dev password ${BOGUS_SECRET}\n`);
    writeFileSync(expiry, JSON.stringify({ name: "lgtm-mono-feed-read", expiresOn: "2027-01-01" }));

    const target = makeTarget({ credPath: netrc, expiryPath: expiry });
    const sent: Array<{ text: string; severity: string }> = [];

    // First run: pigeon refuses -> exit 1, pagedAt NOT latched
    const rc1 = await runOnce({
      targets: [target],
      serviceDir: dir,
      stateFile,
      now: t0,
      fetchFn: async () => ({ status: 401 }),
      deliver: async (text, severity) => {
        sent.push({ text, severity });
        return false;
      },
    });
    expect(rc1).toBe(1);
    expect(sent).toHaveLength(1);
    const rawState1 = readFileSync(stateFile, "utf8");
    expect(rawState1).not.toContain(BOGUS_SECRET);
    expect(sent[0].text).not.toContain(BOGUS_SECRET);
    const parsed1 = JSON.parse(rawState1);
    expect(parsed1.targets["lgtm-mono"].status).toBe("auth_failed");
    expect(parsed1.targets["lgtm-mono"].pagedAt).toBeUndefined();

    // Second run: pigeon accepts -> exit 0, pagedAt latched
    const rc2 = await runOnce({
      targets: [target],
      serviceDir: dir,
      stateFile,
      now: at(60_000),
      fetchFn: async () => ({ status: 401 }),
      deliver: async (text, severity) => {
        sent.push({ text, severity });
        return true;
      },
    });
    expect(rc2).toBe(0);
    expect(sent).toHaveLength(2);
    const parsed2 = JSON.parse(readFileSync(stateFile, "utf8"));
    expect(parsed2.targets["lgtm-mono"].pagedAt).toBe(at(60_000).toISOString());
  });
});

describe("defaultTargets and the feed URL from the org config", () => {
  const feed = "https://pkgs.dev.azure.com/example/Example/_packaging/maven-local/maven/v1/x/maven-metadata.xml";
  const saved: Record<string, string | undefined> = {};
  let dir: string;
  let orgConfig: string;

  beforeEach(() => {
    dir = mkdtempSync(join(tmpdir(), "feed-watch-org-"));
    orgConfig = join(dir, "org_config");
    for (const k of ["WORKSTATION_ORG_CONFIG", "LGTM_FEED_PROBE_URL"]) saved[k] = process.env[k];
    delete process.env.LGTM_FEED_PROBE_URL;
    process.env.WORKSTATION_ORG_CONFIG = orgConfig;
  });
  afterEach(() => {
    for (const [k, v] of Object.entries(saved)) {
      if (v === undefined) delete process.env[k];
      else process.env[k] = v;
    }
  });

  it("reads lgtm_feed_url from the org config when LGTM_FEED_PROBE_URL is unset", () => {
    writeFileSync(orgConfig, JSON.stringify({ lgtm_feed_url: feed }));
    const targets = defaultTargets(dir);
    expect(targets.map((t) => t.probeUrl)).toEqual([feed, feed]);
    expect(targets.every((t) => t.probeUrlError === undefined)).toBe(true);
  });

  it("lets LGTM_FEED_PROBE_URL win, without reading the org config", () => {
    process.env.LGTM_FEED_PROBE_URL = "https://pkgs.dev.azure.com/other/Other/_packaging/f/maven/v1/y/maven-metadata.xml";
    const targets = defaultTargets(dir); // org config file does not exist
    expect(targets.map((t) => t.probeUrl)).toEqual([process.env.LGTM_FEED_PROBE_URL, process.env.LGTM_FEED_PROBE_URL]);
    expect(targets.every((t) => t.probeUrlError === undefined)).toBe(true);
  });

  it("does not throw when the org config is missing: the targets carry the error", () => {
    const targets = defaultTargets(dir);
    expect(targets).toHaveLength(2);
    for (const t of targets) {
      expect(t.probeUrl).toBe("");
      expect(t.probeUrlError).toContain("lgtm_feed_url");
      expect(t.probeUrlError).toContain(orgConfig);
    }
  });

  it("probeFeedTarget reports probe_failed naming lgtm_feed_url and the path, after the kill-switch and optional-credential skips", async () => {
    const cred = join(dir, "netrc");
    writeFileSync(cred, "machine pkgs.dev.azure.com login u password p\n");
    const [mono, substrate] = defaultTargets(dir);
    let fetched = false;
    const fetchFn = async () => {
      fetched = true;
      return { status: 200 };
    };

    const res = await probeFeedTarget({ ...mono, credPath: cred }, { serviceDir: dir, fetchFn });
    expect(res.kind).toBe("probe_failed");
    expect(res.detail).toContain("lgtm_feed_url");
    expect(res.detail).toContain(orgConfig);
    expect(fetched).toBe(false);

    // kill switch on: still skipped
    writeFileSync(join(dir, "kill-switch.json"), "{}");
    expect((await probeFeedTarget({ ...mono, credPath: cred }, { serviceDir: dir, fetchFn })).kind).toBe("skip");

    // optional target without a credential: still skipped
    const optional = await probeFeedTarget({ ...substrate, credPath: join(dir, "absent") }, { serviceDir: dir, fetchFn });
    expect(optional.kind).toBe("skip");
  });

  it("pages through runOnce on the second consecutive run when the secret is missing, and the text names the key", async () => {
    const cred = join(dir, "netrc");
    writeFileSync(cred, "machine pkgs.dev.azure.com login u password p\n");
    const expiry = join(dir, "expiry.json");
    writeFileSync(expiry, JSON.stringify({ expiresOn: "2027-06-01" }));
    const stateFile = join(dir, "mono-feed-watch.json");
    const [mono] = defaultTargets(dir);
    const target = { ...mono, credPath: cred, expiryPath: expiry };
    const sent: Array<{ text: string; severity: string }> = [];
    const deliver = async (text: string, severity: "error" | "warning" | "info") => {
      sent.push({ text, severity });
      return true;
    };
    const fetchFn = async () => ({ status: 200 });

    expect(await runOnce({ targets: [target], serviceDir: dir, stateFile, now: t0, fetchFn, deliver })).toBe(0);
    expect(sent).toHaveLength(0);

    expect(await runOnce({ targets: [target], serviceDir: dir, stateFile, now: at(60_000), fetchFn, deliver })).toBe(0);
    expect(sent).toHaveLength(1);
    expect(sent[0].severity).toBe("warning");
    expect(sent[0].text).toContain("probe failed 2 consecutive times");
    expect(sent[0].text).toContain("lgtm_feed_url");
    expect(sent[0].text).toContain(orgConfig);
  });
});
