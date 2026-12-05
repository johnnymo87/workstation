import { describe, expect, it } from "vitest";
import { mkdtempSync, writeFileSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  decide,
  MIN_FAILURES,
  PAGE_AFTER_MS,
  REPAGE_MS,
  probeContainer,
  PROBE_BROKEN,
  runOnce,
  type Probe,
  type WatchState,
} from "../src/egressWatch.js";

const fail: Probe = { kind: "fail", detail: "curl exit 28: timeout" };
const ok: Probe = { kind: "ok", detail: "HTTP 200" };
const t0 = new Date("2026-12-03T20:00:00Z");
const at = (ms: number) => new Date(t0.getTime() + ms);

function fold(probes: Array<[Probe, number]>, start: WatchState = {}) {
  let s = start;
  const pages: string[] = [];
  for (const [p, ms] of probes) {
    const d = decide(s, p, at(ms), () => "yes (HTTP 200)");
    s = d.next;
    if (d.page) {
      pages.push(d.page.severity);
      if (d.page.latch) s = { ...s, pagedAt: at(ms).toISOString() };
    }
  }
  return { s, pages };
}

describe("decide", () => {
  it("does not page before the window, nor with too few failures", () => {
    expect(fold([[fail, 0], [fail, 5 * 60_000], [fail, 10 * 60_000]]).pages).toEqual([]);
    expect(MIN_FAILURES).toBe(3);
    expect(fold([[fail, 0], [fail, PAGE_AFTER_MS + 5 * 60_000]]).pages).toEqual([]);
  });

  it("pages once at the window, then not again until REPAGE_MS", () => {
    const steps: Array<[Probe, number]> = [];
    for (let m = 0; m <= 60; m += 5) steps.push([fail, m * 60_000]);
    const { pages, s } = fold(steps);
    expect(pages).toEqual(["error"]);
    expect(s.failures).toBe(13);
    const later = fold([[fail, REPAGE_MS + 21 * 60_000]], s);
    expect(later.pages).toEqual(["error"]);
  });

  it("an ok resets; a recovery line only after a page", () => {
    expect(fold([[fail, 0], [fail, 5 * 60_000], [ok, 10 * 60_000]])).toEqual({ s: {}, pages: [] });
    const r = fold([[fail, 0], [fail, 10 * 60_000], [fail, 20 * 60_000], [ok, 25 * 60_000]]);
    expect(r.pages).toEqual(["error", "info"]);
    expect(r.s).toEqual({});
  });

  it("a skip resets without paging", () => {
    const r = fold([[fail, 0], [fail, 10 * 60_000], [{ kind: "skip", detail: "kill switch on" }, 15 * 60_000], [fail, 20 * 60_000]]);
    expect(r.pages).toEqual([]);
    expect(r.s.failures).toBe(1);
  });

  it("the page names the host result", () => {
    const d = decide({ firstFailAt: t0.toISOString(), failures: 2 }, fail, at(PAGE_AFTER_MS), () => "yes (HTTP 200)");
    expect(d.page?.text).toContain("Host reaches GitHub: yes (HTTP 200)");
    expect(d.page?.text).toContain("3 probes");
  });
});

type Call = { cmd: string; args: string[] };
function fakeExec(running: string, curl: { code: number; stdout: string; stderr?: string }) {
  const calls: Call[] = [];
  const exec = async (cmd: string, args: string[]) => {
    calls.push({ cmd, args });
    if (args[0] === "inspect") return { code: running ? 0 : 1, stdout: running, stderr: running ? "" : "Error: No such object: lgtm-mono" };
    return { code: curl.code, stdout: curl.stdout, stderr: curl.stderr ?? "" };
  };
  return { exec, calls };
}

describe("probeContainer", () => {
  const dir = () => mkdtempSync(join(tmpdir(), "egress-svc-"));
  it("any HTTP status is reachable", async () => {
    expect((await probeContainer(fakeExec("running\n", { code: 0, stdout: "403" }).exec, dir())).kind).toBe("ok");
  });
  it("curl failure is a fail", async () => {
    const p = await probeContainer(fakeExec("running\n", { code: 28, stdout: "000", stderr: "curl: (28) SSL connection timeout" }).exec, dir());
    expect(p).toEqual({ kind: "fail", detail: "curl exit 28: curl: (28) SSL connection timeout" });
  });
  it("skips a stopped container and the kill switch without exec'ing curl", async () => {
    const f = fakeExec("exited\n", { code: 0, stdout: "200" });
    expect((await probeContainer(f.exec, dir())).kind).toBe("skip");
    expect(f.calls).toHaveLength(1);
    const d = dir();
    writeFileSync(join(d, "kill-switch.json"), "{}");
    const g = fakeExec("running\n", { code: 0, stdout: "200" });
    expect((await probeContainer(g.exec, d)).kind).toBe("skip");
    expect(g.calls).toHaveLength(0);
  });
});

describe("probe breakage", () => {
  const dir = () => mkdtempSync(join(tmpdir(), "egress-svc-"));
  it("absent container skips; a paused one skips", async () => {
    expect((await probeContainer(fakeExec("", { code: 0, stdout: "200" }).exec, dir())).kind).toBe("skip");
    expect((await probeContainer(fakeExec("paused\n", { code: 0, stdout: "200" }).exec, dir())).kind).toBe("skip");
  });
  it("an inspect error that is not 'no such' is a broken-probe failure", async () => {
    const exec = async (_c: string, args: string[]) =>
      args[0] === "inspect" ? { code: 1, stdout: "", stderr: "permission denied while trying to connect to the Docker daemon socket" } : { code: 0, stdout: "200", stderr: "" };
    const p = await probeContainer(exec, dir());
    expect(p.kind).toBe("fail");
    expect(p.detail.startsWith(PROBE_BROKEN)).toBe(true);
  });
  it("docker exec 125-127 is a broken probe and pages as blind, not as lost egress", async () => {
    const p = await probeContainer(fakeExec("running\n", { code: 126, stdout: "", stderr: "OCI runtime exec failed" }).exec, dir());
    expect(p.detail.startsWith(PROBE_BROKEN)).toBe(true);
    const d = decide({ firstFailAt: t0.toISOString(), failures: 2 }, p, at(PAGE_AFTER_MS));
    expect(d.page?.text).toContain("watch is blind");
    expect(d.page?.text).not.toContain("cannot reach GitHub");
  });
});

describe("runOnce", () => {
  it("latches a page only when pigeon accepts it; exit 1 otherwise", async () => {
    const d = mkdtempSync(join(tmpdir(), "egress-st-"));
    const stateFile = join(d, "s.json");
    writeFileSync(stateFile, JSON.stringify({ firstFailAt: t0.toISOString(), failures: 5 }));
    const exec = fakeExec("running\n", { code: 28, stdout: "000", stderr: "timeout" }).exec;
    const common = { exec, serviceDir: d, stateFile, now: at(PAGE_AFTER_MS), hostReaches: async () => "yes" };
    expect(await runOnce({ ...common, deliver: async () => false })).toBe(1);
    expect(JSON.parse(readFileSync(stateFile, "utf8")).pagedAt).toBeUndefined();
    const sent: string[] = [];
    expect(await runOnce({ ...common, deliver: async (t) => (sent.push(t), true) })).toBe(0);
    expect(sent).toHaveLength(1);
    expect(JSON.parse(readFileSync(stateFile, "utf8")).pagedAt).toBe(at(PAGE_AFTER_MS).toISOString());
  });
});
