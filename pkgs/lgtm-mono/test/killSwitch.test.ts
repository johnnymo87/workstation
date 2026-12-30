// scripts/kill-switch.sh and the kill-switch checks in run.sh and
// mint-vertex-token.sh (lgtm-oqw2.35). sudo, systemctl, docker and curl are stubs on PATH that
// log their argv (and curl its stdin) to a file; nothing real is stopped or called.
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const scriptDir = join(dirname(fileURLToPath(import.meta.url)), "..", "scripts");

const bashBin = (() => {
  const pathDirs = (process.env.PATH ?? "").split(":");
  for (const dir of pathDirs) {
    const candidate = join(dir, "bash");
    if (existsSync(candidate)) return candidate;
  }
  return "bash";
})();

let root: string;
let env: NodeJS.ProcessEnv;
let log: string;
const feedUrl = "https://pkgs.dev.azure.com/example/Example/_packaging/maven-local/maven/v1/x/maven-metadata.xml";

const stub = (name: string, body: string) => {
  const p = join(root, "bin", name);
  writeFileSync(p, `#!${bashBin}\necho "${name} $*" >> "${log}"\n${body}\n`);
  chmodSync(p, 0o755);
};

beforeEach(() => {
  root = mkdtempSync(join(tmpdir(), "lgtm-killswitch-test-"));
  log = join(root, "calls.log");
  mkdirSync(join(root, "bin"));
  mkdirSync(join(root, "service", "vertex"), { recursive: true });
  mkdirSync(join(root, "service", "run", "slack"), { recursive: true });
  mkdirSync(join(root, "state", "mono"), { recursive: true });
  mkdirSync(join(root, "tokens"));
  writeFileSync(
    join(root, "service", "vertex", "token.json"),
    JSON.stringify({ access_token: "ya29.x", expires_at: 4102444800 }),
  );
  writeFileSync(join(root, "service", "run", "slack", "token"), "xoxb-copy\n");
  writeFileSync(join(root, "tokens", "a.pat"), "ghp_secretA\n");
  writeFileSync(join(root, "slack"), "xoxb-secret\n");
  writeFileSync(join(root, "org_config"), JSON.stringify({ lgtm_feed_url: feedUrl }));
  mkdirSync(join(root, ".config", "lgtm", "mono-feed"), { recursive: true });
  writeFileSync(
    join(root, ".config", "lgtm", "mono-feed", "netrc"),
    "machine pkgs.dev.azure.com\nlogin x\npassword adopat_secret\n",
  );

  stub(
    "systemctl",
    `if [[ "$1" == show ]]; then grep -qx "\${@: -1}" "${root}/active" 2>/dev/null && echo active || echo inactive; exit 0; fi
if [[ "$1" == --user ]]; then [[ -e "${root}/nobus" ]] && exit 1; exit 0; fi
exit 0`,
  );
  stub(
    "docker",
    `case "$1" in
  ps) cat "${root}/running" 2>/dev/null ;;
  kill) grep -vx "$2" "${root}/running" > "${root}/running.new" 2>/dev/null; mv "${root}/running.new" "${root}/running" ;;
esac; exit 0`,
  );
  stub(
    "curl",
    `in="$(cat)"; printf '%s\\n' "$in" >> "${root}/curl.stdin"
url="\${@: -1}"
case "$url" in
  */user) [[ "$in" == "Authorization: token "* ]] || { printf '{}\\n400'; exit 0; }; c=$(cat "${root}/gh-code" 2>/dev/null || echo 401); if [[ $c == 200 ]]; then printf '{"login":"someone"}\\n200'; else printf '{"message":"Bad credentials"}\\n%s' "$c"; fi ;;
  */credentials/revoke) printf 202 ;;
  */maven-metadata.xml) [[ "$in" == "Authorization: Basic "* ]] || { printf 401; exit 0; }; cat "${root}/feed-code" 2>/dev/null || printf 401 ;;
  */auth.test|*/auth.revoke*) cat "${root}/slack-body" 2>/dev/null || echo '{"ok":false,"error":"invalid_auth"}' ;;
esac`,
  );

  env = {
    PATH: `${join(root, "bin")}:${process.env.PATH}`,
    HOME: root,
    LGTM_MONO_SERVICE_DIR: join(root, "service"),
    LGTM_STATE_DIR: join(root, "state"),
    LGTM_TOKENS_DIR: join(root, "tokens"),
    LGTM_MONO_SLACK_SECRET: join(root, "slack"),
    LGTM_KILL_SUDO: "",
    WORKSTATION_ORG_CONFIG: join(root, "org_config"),
  };
});

afterEach(() => rmSync(root, { recursive: true, force: true }));

const ksWith = (extraEnv: NodeJS.ProcessEnv, ...args: string[]) => {
  const r = spawnSync(bashBin, [join(scriptDir, "kill-switch.sh"), ...args], {
    encoding: "utf8",
    env: { ...env, ...extraEnv },
    timeout: 30_000,
  });
  return { status: r.status, out: `${r.stdout ?? ""}${r.stderr ?? ""}` };
};
const ks = (...args: string[]) => ksWith({}, ...args);

const calls = () => (existsSync(log) ? readFileSync(log, "utf8") : "");
const json = (p: string) => JSON.parse(readFileSync(p, "utf8"));
const killFile = () => join(root, "service", "kill-switch.json");
const monoFlag = () => join(root, "state", "mono", "goose-review-disabled.json");
const tokenFile = () => join(root, "service", "vertex", "token.json");
const callIndex = (re: RegExp) => calls().split("\n").findIndex((l) => re.test(l));

describe("kill-switch.sh stop / resume", () => {
  it("stop writes the switch and mono's flag, kills the container, stops the units and deletes the token copies", () => {
    writeFileSync(join(root, "running"), "lgtm-mono\n");
    const r = ks("stop", "--reason", "exercise");
    expect(r.status).toBe(0);
    const k = json(killFile());
    expect(k).toMatchObject({ reason: "exercise", by: "lgtm-mono-kill-switch", createdMonoFlag: true });
    expect(k.vertexTokenValidUntil).toBe("2100-01-01T00:00:00Z");
    expect(k.vertexTokenValidUntilEpoch).toBe(4102444800);
    expect(json(monoFlag())).toMatchObject({ by: "lgtm-mono-kill-switch", reason: "kill switch: exercise" });
    expect(calls()).toMatch(/^systemctl stop --no-block lgtm-mono.service$/m);
    expect(calls()).toMatch(/^docker kill lgtm-mono$/m);
    expect(calls()).toMatch(/^systemctl stop lgtm-mono-token.timer lgtm-mono-token.service$/m);
    expect(callIndex(/stop --no-block lgtm-mono.service/)).toBeLessThan(callIndex(/docker kill/));
    expect(calls()).not.toMatch(/lgtm-run/);
    expect(existsSync(tokenFile())).toBe(false);
    expect(existsSync(join(root, "service", "run", "slack", "token"))).toBe(false);
    expect(r.out).toMatch(/stays valid at Google until 2100-01-01T00:00:00Z/);
  });

  it("an unreadable token file or a corrupt earlier record does not stop the stop", () => {
    writeFileSync(tokenFile(), "");
    writeFileSync(killFile(), "{not json");
    writeFileSync(join(root, "running"), "lgtm-mono\n");
    const r = ks("stop");
    expect(r.status).toBe(0);
    expect(calls()).toMatch(/^docker kill lgtm-mono$/m);
    expect(r.out).toMatch(/no readable expiry/);
    expect(json(killFile())).toMatchObject({ by: "lgtm-mono-kill-switch" });
    expect(json(killFile()).vertexTokenValidUntilEpoch).toBeGreaterThan(Date.now() / 1000);
  });

  it("never overwrites or removes a flag it did not write (the canary's)", () => {
    writeFileSync(monoFlag(), JSON.stringify({ by: "canary", reason: "testing" }));
    expect(ks("stop").status).toBe(0);
    expect(json(killFile()).createdMonoFlag).toBe(false);
    expect(json(monoFlag()).by).toBe("canary");
    expect(ks("resume").status).toBe(0);
    expect(existsSync(monoFlag())).toBe(true);
  });

  it("resume refuses when the switch is off", () => {
    const r = ks("resume");
    expect(r.status).toBe(1);
    expect(r.out).toMatch(/not on/);
  });

  it("resume dies with a clear message when kill-switch.json is unreadable", () => {
    writeFileSync(killFile(), "{not json");
    const r = ks("resume");
    expect(r.status).toBe(1);
    expect(r.out).toMatch(/kill-switch\.json is unreadable/);
  });

  it("old kill-switch.json with legacy: true and createdMonoFlag: true with legacy by:'kill-switch.sh' resumes and removes mono flag", () => {
    writeFileSync(monoFlag(), JSON.stringify({ reason: "kill switch: legacy stop", by: "kill-switch.sh" }));
    writeFileSync(
      killFile(),
      JSON.stringify({
        at: "2026-12-04T10:00:00Z",
        reason: "old stop",
        by: "kill-switch.sh",
        legacy: true,
        createdMonoFlag: true,
      }),
    );
    const r = ks("resume");
    expect(r.status).toBe(0);
    expect(r.out).toMatch(/kill-switch\.json had legacy: true, but lgtm-run no longer exists/);
    expect(r.out).toMatch(/removed .*goose-review-disabled\.json/);
    expect(existsSync(killFile())).toBe(false);
    expect(existsSync(monoFlag())).toBe(false);
  });

  it("old kill-switch.json with legacy: true still resumes with a note", () => {
    writeFileSync(
      killFile(),
      JSON.stringify({
        at: "2026-12-04T10:00:00Z",
        reason: "old stop",
        by: "kill-switch.sh",
        legacy: true,
        createdMonoFlag: false,
      }),
    );
    const r = ks("resume");
    expect(r.status).toBe(0);
    expect(r.out).toMatch(/kill-switch\.json had legacy: true, but lgtm-run no longer exists/);
    expect(existsSync(killFile())).toBe(false);
    expect(calls()).not.toMatch(/lgtm-run/);
  });

  it("refuses to run as root", () => {
    const r = spawnSync(
      bashBin,
      ["-c", `id() { echo 0; }; export -f id; ${bashBin} ${join(scriptDir, "kill-switch.sh")} status`],
      { encoding: "utf8", env },
    );
    expect(r.status).toBe(1);
    expect(r.stderr).toMatch(/run as the service user, not root/);
  });
});

describe("kill-switch.sh probe", () => {
  it("passes only when every check is dead", () => {
    writeFileSync(tokenFile(), JSON.stringify({ access_token: "ya29.x", expires_at: 1000 }));
    expect(ks("stop").status).toBe(0);
    const dead = ks("probe");
    expect(dead.out).toMatch(/every check dead/);
    expect(dead.status).toBe(0);
    writeFileSync(join(root, "gh-code"), "200");
    const live = ks("probe");
    expect(live.status).toBe(1);
    expect(live.out).toMatch(/^LIVE +GitHub .*a.pat: live, login someone$/m);
  });

  it("reads the package feed with the netrc's PAT: 200 is live, 401 dead, 203 or no entry ?", () => {
    const feedLine = () => ks("probe").out.split("\n").find((l) => /package feed/.test(l)) ?? "";
    expect(feedLine()).toMatch(/^dead +package feed .*mono-feed\/netrc: 401$/);
    expect(readFileSync(join(root, "curl.stdin"), "utf8")).toContain(
      `Authorization: Basic ${Buffer.from("x:adopat_secret").toString("base64")}`,
    );
    writeFileSync(join(root, "feed-code"), "203");
    expect(feedLine()).toMatch(/^\? +package feed .*: answered 203$/);
    writeFileSync(join(root, "feed-code"), "200");
    expect(feedLine()).toMatch(/^LIVE +package feed .*: live$/);
    writeFileSync(join(root, "feed-code"), "500");
    expect(feedLine()).toMatch(/^\? +package feed .*: answered 500$/);
    rmSync(join(root, ".config", "lgtm", "mono-feed", "netrc"));
    expect(feedLine()).toMatch(/^\? +package feed: .* is not readable$/);
  });

  it("stop says where to revoke the package-feed PAT", () => {
    expect(ks("stop").out).toMatch(/package-feed PAT in Azure DevOps/);
  });

  it("counts the Vertex token stop deleted as live until it expires", () => {
    expect(ks("stop").status).toBe(0);
    const r = ks("probe");
    expect(r.out).toMatch(/^LIVE +Vertex: the last minted token is valid at Google until 2100-01-01T00:00:00Z/m);
    expect(r.status).toBe(1);
  });

  it("counts no switch, a live unit, a live Slack token and an ambiguous answer as not dead", () => {
    writeFileSync(join(root, "running"), "lgtm-mono\n");
    writeFileSync(join(root, "active"), "lgtm-mono.service\n");
    writeFileSync(join(root, "slack-body"), '{"ok":true}');
    const r = ks("probe");
    expect(r.status).toBe(1);
    expect(r.out).toMatch(/^LIVE +kill switch off/m);
    expect(r.out).toMatch(/^LIVE +containers running: lgtm-mono/m);
    expect(r.out).toMatch(/^LIVE +lgtm-mono.service is active/m);
  });

  it("keeps tokens out of argv", () => {
    ks("probe");
    expect(calls()).not.toMatch(/ghp_secretA|xoxb-secret|adopat_secret/);
    expect(readFileSync(join(root, "curl.stdin"), "utf8")).toMatch(/Authorization: token ghp_secretA/);
  });
});

describe("kill-switch.sh without the org config secret", () => {
  const orgConfig = () => join(root, "org_config");

  it("probe says so in a ? row naming lgtm_feed_url and LGTM_KILL_FEED_URL, skips the feed request, prints every other row and exits 1", () => {
    rmSync(orgConfig());
    writeFileSync(join(root, "running"), "lgtm-mono\n");
    const r = ks("probe");
    expect(r.status).toBe(1);
    expect(r.out).toMatch(/^\? +package feed: no feed URL \(lgtm_feed_url in .*org_config .*LGTM_KILL_FEED_URL/m);
    expect(r.out).toContain(orgConfig());
    expect(r.out).toMatch(/^LIVE +kill switch off/m);
    expect(r.out).toMatch(/^LIVE +containers running: lgtm-mono/m);
    expect(r.out).toMatch(/^LIVE +Vertex: the last minted token is valid/m);
    expect(r.out).toMatch(/GitHub .*a\.pat/);
    expect(r.out).toMatch(/Slack /);
    expect(calls()).not.toMatch(/maven-metadata/);
    expect(r.out).toMatch(/not dead/);
  });

  it.each([
    ["is invalid JSON", () => writeFileSync(orgConfig(), "{nope")],
    ["is not an object", () => writeFileSync(orgConfig(), "[]")],
    ["lacks lgtm_feed_url", () => writeFileSync(orgConfig(), JSON.stringify({ mono_repo: "example-org/mono" }))],
    ["has an empty lgtm_feed_url", () => writeFileSync(orgConfig(), JSON.stringify({ lgtm_feed_url: "" }))],
    ["has a non-string lgtm_feed_url", () => writeFileSync(orgConfig(), JSON.stringify({ lgtm_feed_url: 7 }))],
    ["is a directory", () => { rmSync(orgConfig()); mkdirSync(orgConfig()); }],
    ["is unreadable (mode 000)", () => chmodSync(orgConfig(), 0o000)],
  ])("probe gives the same ? row when the org config %s", (_name, breakIt) => {
    breakIt();
    try {
      const r = ks("probe");
      expect(r.status).toBe(1);
      expect(r.out).toMatch(/^\? +package feed: no feed URL \(lgtm_feed_url in .*LGTM_KILL_FEED_URL/m);
      expect(r.out).toMatch(/^LIVE +kill switch off/m);
      expect(calls()).not.toMatch(/maven-metadata/);
    } finally {
      if (existsSync(orgConfig()) && !statSync(orgConfig()).isDirectory()) chmodSync(orgConfig(), 0o600);
    }
  });

  it("probe uses LGTM_KILL_FEED_URL when the secret is missing", () => {
    rmSync(orgConfig());
    const r = ksWith({ LGTM_KILL_FEED_URL: feedUrl }, "probe");
    expect(r.out).toMatch(/^dead +package feed .*mono-feed\/netrc: 401$/m);
    expect(r.out).not.toMatch(/no feed URL/);
    expect(calls()).toMatch(/maven-metadata\.xml/);
  });

  it("probe reads lgtm_feed_url from the org config, and LGTM_KILL_FEED_URL wins over it", () => {
    const fromConfig = ks("probe");
    expect(fromConfig.out).toMatch(/^dead +package feed .*mono-feed\/netrc: 401$/m);
    expect(calls()).toContain(feedUrl);
    writeFileSync(log, "");
    const other = "https://pkgs.dev.azure.com/other/Other/_packaging/f/maven/v1/y/maven-metadata.xml";
    ksWith({ LGTM_KILL_FEED_URL: other }, "probe");
    expect(calls()).toContain(other);
    expect(calls()).not.toContain(feedUrl);
  });

  it.each([
    ["missing", () => rmSync(orgConfig())],
    ["a directory", () => { rmSync(orgConfig()); mkdirSync(orgConfig()); }],
    ["unreadable (mode 000)", () => chmodSync(orgConfig(), 0o000)],
    ["invalid JSON", () => writeFileSync(orgConfig(), "{nope")],
  ])("stop still stops, kills the container and writes the flag when the org config is %s", (_name, breakIt) => {
    breakIt();
    writeFileSync(join(root, "running"), "lgtm-mono\n");
    try {
      const r = ks("stop", "--reason", "exercise");
      expect(r.status).toBe(0);
      expect(calls()).toMatch(/^docker kill lgtm-mono$/m);
      expect(json(killFile())).toMatchObject({ reason: "exercise", by: "lgtm-mono-kill-switch" });
      expect(json(monoFlag())).toMatchObject({ by: "lgtm-mono-kill-switch" });
      expect(r.out).not.toMatch(/org_config|org config/);
    } finally {
      if (existsSync(orgConfig()) && !statSync(orgConfig()).isDirectory()) chmodSync(orgConfig(), 0o600);
    }
  });

  it("resume and status do not need it either", () => {
    expect(ks("stop").status).toBe(0);
    rmSync(orgConfig());
    expect(ks("status").status).toBe(0);
    expect(ks("resume").status).toBe(0);
    expect(existsSync(killFile())).toBe(false);
  });
});

describe("kill-switch.sh revoke-github / revoke-slack", () => {
  it("revoke-github is a dry run unless --execute, then posts the tokens as JSON on stdin", () => {
    writeFileSync(join(root, "gh-code"), "200");
    const dry = ks("revoke-github", join(root, "tokens", "a.pat"));
    expect(dry.status).toBe(0);
    expect(dry.out).toMatch(/live, login someone/);
    expect(dry.out).toMatch(/dry run: nothing revoked/);
    expect(calls()).not.toMatch(/credentials\/revoke/);

    const r = ks("revoke-github", "--execute", join(root, "tokens", "a.pat"));
    expect(r.status).toBe(0);
    expect(calls()).toMatch(/Content-Type: application\/json.*credentials\/revoke/);
    expect(readFileSync(join(root, "curl.stdin"), "utf8")).toMatch(/\{"credentials":\["ghp_secretA"\]\}/);
    expect(calls()).not.toMatch(/ghp_secretA/);
  });

  it("revoke-slack sends test=1 unless --execute", () => {
    writeFileSync(join(root, "slack-body"), '{"ok":true,"revoked":false}');
    expect(ks("revoke-slack", join(root, "slack")).status).toBe(0);
    expect(calls()).toMatch(/--data test=1 .*auth\.revoke/);

    writeFileSync(log, "");
    writeFileSync(join(root, "slack-body"), '{"ok":true,"revoked":true}');
    expect(ks("revoke-slack", "--execute", join(root, "slack")).status).toBe(0);
    expect(calls()).not.toMatch(/test=1/);
  });

  it("revoke-slack fails loudly if test mode says it revoked", () => {
    writeFileSync(join(root, "slack-body"), '{"ok":true,"revoked":true}');
    const r = ks("revoke-slack", join(root, "slack"));
    expect(r.status).toBe(1);
    expect(r.out).toMatch(/test mode answered revoked=true/);
  });
});
