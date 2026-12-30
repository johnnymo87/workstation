import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { spawnSync } from "node:child_process";
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const scriptPath = join(dirname(fileURLToPath(import.meta.url)), "..", "scripts", "run.sh");

const bashBin = (() => {
  const pathDirs = (process.env.PATH ?? "").split(":");
  for (const dir of pathDirs) {
    const candidate = join(dir, "bash");
    if (existsSync(candidate)) return candidate;
  }
  return "bash";
})();

describe("run.sh", () => {
  let root: string;
  let serviceDir: string;
  let env: NodeJS.ProcessEnv;

  const stub = (name: string, body: string) => {
    const p = join(root, "bin", name);
    writeFileSync(p, `#!${bashBin}\n${body}\n`);
    chmodSync(p, 0o755);
  };

  beforeEach(() => {
    root = mkdtempSync(join(tmpdir(), "lgtm-run-sh-test-"));
    serviceDir = join(root, "service");
    mkdirSync(join(root, "bin"));
    mkdirSync(join(serviceDir, "config"), { recursive: true });

    stub(
      "docker",
      `case "$1" in
  network) echo "br-lgtm-mono false false"; exit 0 ;;
  image) exit 0 ;;
  run) exit 0 ;;
esac; exit 0`,
    );
    stub("systemctl", "exit 0");
    stub("nix-store", "exit 0");

    env = {
      PATH: `${join(root, "bin")}:${process.env.PATH}`,
      HOME: root,
      LGTM_MONO_SERVICE_DIR: serviceDir,
      LGTM_MONO_SKIP_NETWORK_UNIT_CHECK: "1",
    };
  });

  afterEach(() => {
    rmSync(root, { recursive: true, force: true });
  });

  const run = (...args: string[]) => {
    return spawnSync(bashBin, [scriptPath, ...args], {
      encoding: "utf8",
      env,
      timeout: 10_000,
    });
  };

  it("exits 0 immediately if kill-switch.json is present", () => {
    writeFileSync(join(serviceDir, "kill-switch.json"), "{}");
    const r = run();
    expect(r.status).toBe(0);
    expect(r.stderr).toMatch(/the kill switch is on/);
  });

  it("exits 0 on a present kill switch even with the org config secret and the GCP project file missing", () => {
    writeFileSync(join(serviceDir, "kill-switch.json"), "{}");
    env.WORKSTATION_ORG_CONFIG = join(root, "no-such-org-config");
    env.LGTM_MONO_GCP_PROJECT_SECRET = join(root, "no-such-gcp-project");
    const r = run();
    expect(r.status).toBe(0);
    expect(r.stderr).toMatch(/the kill switch is on/);
    expect(r.stderr).not.toMatch(/org config/);
  });

  it("dies with message naming 'lgtm-mono deploy' if deployed.json is missing", () => {
    const r = run();
    expect(r.status).toBe(1);
    expect(r.stderr).toMatch(/deployed\.json missing: run 'lgtm-mono deploy' first/);
  });

  it("dies with message naming 'lgtm-mono owned --write' if owned-repos.json is missing", () => {
    writeFileSync(
      join(serviceDir, "deployed.json"),
      JSON.stringify({ image: "lgtm-mono:test", capabilities: [] }),
    );
    const r = run();
    expect(r.status).toBe(1);
    expect(r.stderr).toMatch(/owned-repos\.json missing: run 'lgtm-mono owned --write \.\.\.' first/);
  });

  it("refuses when owned-repos.json has requestOrgs but deployed.json lacks requestOrgs capability", () => {
    writeFileSync(
      join(serviceDir, "deployed.json"),
      JSON.stringify({ image: "lgtm-mono:test", capabilities: [] }),
    );
    writeFileSync(
      join(serviceDir, "config", "owned-repos.json"),
      JSON.stringify({ version: 1, repos: ["example-org/mono"], requestOrgs: ["example-org"] }),
    );
    const r = run();
    expect(r.status).toBe(1);
    expect(r.stderr).toMatch(/has requestOrgs but deployed image capabilities in .* lacks 'requestOrgs'/);
  });

  it("passes requestOrgs capability check when deployed.json includes requestOrgs capability", () => {
    writeFileSync(
      join(serviceDir, "deployed.json"),
      JSON.stringify({ image: "lgtm-mono:test", capabilities: ["requestOrgs"] }),
    );
    writeFileSync(
      join(serviceDir, "config", "owned-repos.json"),
      JSON.stringify({ version: 1, repos: ["example-org/mono"], requestOrgs: ["example-org"] }),
    );
    // Point GOOSE_LINK to invalid so it fails immediately after capability check
    const r = spawnSync("bash", [scriptPath], {
      encoding: "utf8",
      env: { ...env, LGTM_MONO_GOOSE_LINK: join(root, "nonexistent-goose") },
      timeout: 10_000,
    });
    expect(r.status).toBe(1);
    expect(r.stderr).not.toMatch(/lacks 'requestOrgs'/);
    expect(r.stderr).toMatch(/does not resolve to a goose build in the nix store/);
  });
});

describe("run.sh GitHub App token pre-check", () => {
  const gooseLink =
    process.env.LGTM_MONO_TEST_GOOSE_LINK ||
    (existsSync("/var/lib/goose/current") ? "/var/lib/goose/current" : undefined);
  let root: string;
  let serviceDir: string;
  let scriptsDir: string;
  let tokensDir: string;
  let slackSecret: string;
  let githubAppConfig: string;
  let mintMarker: string;
  let env: NodeJS.ProcessEnv;

  const stub = (name: string, body: string) => {
    const p = join(root, "bin", name);
    writeFileSync(p, `#!${bashBin}\n${body}\n`);
    chmodSync(p, 0o755);
  };

  beforeEach(() => {
    root = mkdtempSync(join(tmpdir(), "lgtm-run-sh-gh-app-test-"));
    serviceDir = join(root, "service");
    scriptsDir = join(root, "scripts");
    tokensDir = join(root, ".config", "lgtm", "tokens");
    slackSecret = join(root, "slack-token");
    githubAppConfig = join(root, ".config", "lgtm", "github-app.json");
    mintMarker = join(root, "mint-called");

    mkdirSync(join(root, "bin"));
    mkdirSync(join(serviceDir, "config"), { recursive: true });
    mkdirSync(join(serviceDir, "vertex"), { recursive: true });
    mkdirSync(scriptsDir, { recursive: true });
    writeFileSync(join(root, "org_config"), JSON.stringify({ mono_repo: "example-org/mono", lgtm_slack_channel: "C0TESTCHAN" }));
    writeFileSync(join(root, "gcp-project"), "example-project\n");
    mkdirSync(tokensDir, { recursive: true });

    writeFileSync(slackSecret, "xoxb-test-token\n", { mode: 0o600 });
    writeFileSync(
      join(serviceDir, "deployed.json"),
      JSON.stringify({ image: "lgtm-mono:test", capabilities: [] }),
    );
    writeFileSync(
      join(serviceDir, "config", "owned-repos.json"),
      JSON.stringify({ version: 1, repos: ["acme/repo"] }),
    );
    const nowSec = Math.floor(Date.now() / 1000);
    writeFileSync(
      join(serviceDir, "vertex", "token.json"),
      JSON.stringify({ access_token: "ya29.fresh", expires_at: nowSec + 3600 }),
    );

    copyFileSync(scriptPath, join(scriptsDir, "run.sh"));
    chmodSync(join(scriptsDir, "run.sh"), 0o755);

    const stubVertex = join(scriptsDir, "mint-vertex-token.sh");
    writeFileSync(stubVertex, `#!${bashBin}\nexit 0\n`);
    chmodSync(stubVertex, 0o755);

    const stubGhMint = join(scriptsDir, "mint-github-app-token.sh");
    writeFileSync(
      stubGhMint,
      `#!${bashBin}\necho called >> ${JSON.stringify(mintMarker)}\nexit "\${STUB_GH_MINT_EXIT:-0}"\n`,
    );
    chmodSync(stubGhMint, 0o755);

    stub(
      "docker",
      `case "$1" in
  network) echo "br-lgtm-mono false false"; exit 0 ;;
  image) exit 0 ;;
  run) exit 0 ;;
esac; exit 0`,
    );
    stub("systemctl", "exit 0");
    stub("nix-store", "exit 0");

    env = {
      PATH: `${join(root, "bin")}:${process.env.PATH}`,
      HOME: root,
      LGTM_MONO_SERVICE_DIR: serviceDir,
      LGTM_MONO_SLACK_SECRET: slackSecret,
      LGTM_MONO_SKIP_NETWORK_UNIT_CHECK: "1",
      LGTM_MONO_GOOSE_LINK: gooseLink,
      LGTM_MONO_GITHUB_APP_CONFIG: githubAppConfig,
      WORKSTATION_ORG_CONFIG: join(root, "org_config"),
      LGTM_MONO_GCP_PROJECT_SECRET: join(root, "gcp-project"),
    };
  });

  afterEach(() => {
    rmSync(root, { recursive: true, force: true });
  });

  const runCopied = (extraEnv: NodeJS.ProcessEnv = {}) =>
    spawnSync(bashBin, [join(scriptsDir, "run.sh")], {
      encoding: "utf8",
      env: { ...env, ...extraEnv },
      timeout: 10_000,
    });

  it.skipIf(!gooseLink)("skips GitHub App minting when github-app.json is absent", () => {
    const r = runCopied();
    expect(r.status).toBe(1);
    expect(r.stderr).toMatch(/\.local\/state\/lgtm does not exist/);
    expect(existsSync(mintMarker)).toBe(false);
  });

  it.skipIf(!gooseLink)("invokes mint-github-app-token.sh when github-app.json exists and .pat is missing", () => {
    writeFileSync(
      githubAppConfig,
      JSON.stringify({ version: 1, login: "octo-app[bot]", repo: "acme/repo" }),
    );
    const r = runCopied();
    expect(r.status).toBe(1);
    expect(r.stderr).toMatch(/\.local\/state\/lgtm does not exist/);
    expect(existsSync(mintMarker)).toBe(true);
    expect(readFileSync(mintMarker, "utf8").trim()).toBe("called");
  });

  it.skipIf(!gooseLink)("invokes mint-github-app-token.sh when token metadata is stale", () => {
    const nowSec = Math.floor(Date.now() / 1000);
    writeFileSync(
      githubAppConfig,
      JSON.stringify({ version: 1, login: "octo-app[bot]", repo: "acme/repo" }),
    );
    writeFileSync(join(tokensDir, "octo-app[bot].pat"), "ghs_stale_token\n");
    writeFileSync(
      join(tokensDir, "octo-app[bot].meta.json"),
      JSON.stringify({ expires_at_epoch_s: nowSec + 1000 }),
    );
    const r = runCopied();
    expect(r.status).toBe(1);
    expect(r.stderr).toMatch(/\.local\/state\/lgtm does not exist/);
    expect(existsSync(mintMarker)).toBe(true);
  });

  it.skipIf(!gooseLink)("skips mint-github-app-token.sh when .pat and .meta.json are fresh (>2400s)", () => {
    const nowSec = Math.floor(Date.now() / 1000);
    writeFileSync(
      githubAppConfig,
      JSON.stringify({ version: 1, login: "octo-app[bot]", repo: "acme/repo" }),
    );
    writeFileSync(join(tokensDir, "octo-app[bot].pat"), "ghs_fresh_token\n");
    writeFileSync(
      join(tokensDir, "octo-app[bot].meta.json"),
      JSON.stringify({ expires_at_epoch_s: nowSec + 3000 }),
    );
    const r = runCopied();
    expect(r.status).toBe(1);
    expect(r.stderr).toMatch(/\.local\/state\/lgtm does not exist/);
    expect(existsSync(mintMarker)).toBe(false);
  });

  it.skipIf(!gooseLink)("warns and continues by default when mint-github-app-token.sh fails", () => {
    writeFileSync(
      githubAppConfig,
      JSON.stringify({ version: 1, login: "octo-app[bot]", repo: "acme/repo" }),
    );
    const r = runCopied({ STUB_GH_MINT_EXIT: "1" });
    expect(r.status).toBe(1);
    expect(r.stderr).toMatch(
      /warning: GitHub App token pre-mint failed; continuing \(set LGTM_MONO_REQUIRE_GITHUB_APP_TOKEN=1 to fail closed\)/,
    );
    expect(r.stderr).toMatch(/\.local\/state\/lgtm does not exist/);
    expect(existsSync(mintMarker)).toBe(true);
  });

  it.skipIf(!gooseLink)(
    "dies cleanly when mint-github-app-token.sh fails and LGTM_MONO_REQUIRE_GITHUB_APP_TOKEN=1",
    () => {
      writeFileSync(
        githubAppConfig,
        JSON.stringify({ version: 1, login: "octo-app[bot]", repo: "acme/repo" }),
      );
      const r = runCopied({
        STUB_GH_MINT_EXIT: "1",
        LGTM_MONO_REQUIRE_GITHUB_APP_TOKEN: "1",
      });
      expect(r.status).toBe(1);
      expect(r.stderr).toMatch(/no usable GitHub App token and minting failed/);
      expect(r.stderr).not.toMatch(/\.local\/state\/lgtm does not exist/);
      expect(existsSync(mintMarker)).toBe(true);
    },
  );

  it.skipIf(!gooseLink)("warns or dies consistently when github-app.json exists but is unreadable", () => {
    writeFileSync(
      githubAppConfig,
      JSON.stringify({ version: 1, login: "octo-app[bot]", repo: "acme/repo" }),
      { mode: 0o000 },
    );
    try {
      const warnRun = runCopied();
      expect(warnRun.status).toBe(1);
      expect(warnRun.stderr).toMatch(/exists but is not readable; continuing/);
      expect(warnRun.stderr).toMatch(/\.local\/state\/lgtm does not exist/);

      const failRun = runCopied({ LGTM_MONO_REQUIRE_GITHUB_APP_TOKEN: "1" });
      expect(failRun.status).toBe(1);
      expect(failRun.stderr).toMatch(/exists but is not readable/);
      expect(failRun.stderr).not.toMatch(/\.local\/state\/lgtm does not exist/);
    } finally {
      chmodSync(githubAppConfig, 0o600);
    }
  });

  it.skipIf(!gooseLink)("dies cleanly when github-app.json has an invalid login", () => {
    writeFileSync(
      githubAppConfig,
      JSON.stringify({ version: 1, login: "../bad-user", repo: "acme/repo" }),
    );
    const r = runCopied();
    expect(r.status).toBe(1);
    expect(r.stderr).toMatch(/login must be a valid GitHub App bot login ending in \[bot\]/);
    expect(existsSync(mintMarker)).toBe(false);
  });
});

describe("run.sh org config and GCP project", () => {
  const gooseLink =
    process.env.LGTM_MONO_TEST_GOOSE_LINK ||
    (existsSync("/var/lib/goose/current") ? "/var/lib/goose/current" : undefined);
  let root: string;
  let serviceDir: string;
  let orgConfig: string;
  let gcpProject: string;
  let dockerArgs: string;
  let env: NodeJS.ProcessEnv;

  const stub = (name: string, body: string) => {
    const p = join(root, "bin", name);
    writeFileSync(p, `#!${bashBin}\n${body}\n`);
    chmodSync(p, 0o755);
  };

  beforeEach(() => {
    root = mkdtempSync(join(tmpdir(), "lgtm-run-sh-org-test-"));
    serviceDir = join(root, "service");
    orgConfig = join(root, "org_config");
    gcpProject = join(root, "gcp-project");
    dockerArgs = join(root, "docker-run.args");

    mkdirSync(join(root, "bin"));
    mkdirSync(join(serviceDir, "config"), { recursive: true });
    mkdirSync(join(serviceDir, "vertex"), { recursive: true });
    // Everything run.sh checks before `docker run`.
    for (const d of [
      ".local/state/lgtm",
      ".config/lgtm/tokens",
      "projects/eng-agent-platform/lanes",
      ".local/state/lane-maven-renovate",
      "projects/mono/.git",
      "feed",
    ]) {
      mkdirSync(join(root, d), { recursive: true });
    }
    writeFileSync(join(root, "feed", "netrc"), "machine pkgs.dev.azure.com login x password y\n");
    writeFileSync(join(root, "slack-token"), "xoxb-test-token\n", { mode: 0o600 });
    writeFileSync(orgConfig, JSON.stringify({ mono_repo: "example-org/mono", lgtm_slack_channel: "C0FROMCONF" }));
    writeFileSync(gcpProject, "  example-project-from-file \n\n");
    writeFileSync(join(serviceDir, "deployed.json"), JSON.stringify({ image: "lgtm-mono:test", capabilities: [] }));
    writeFileSync(join(serviceDir, "config", "owned-repos.json"), JSON.stringify({ version: 1, repos: ["example-org/mono"] }));
    writeFileSync(
      join(serviceDir, "vertex", "token.json"),
      JSON.stringify({ access_token: "ya29.fresh", expires_at: Math.floor(Date.now() / 1000) + 3600 }),
    );

    stub(
      "docker",
      `case "$1" in
  network) echo "br-lgtm-mono false false"; exit 0 ;;
  image) exit 0 ;;
  run) printf '%s\\n' "$@" > ${JSON.stringify(dockerArgs)}; exit 0 ;;
esac; exit 0`,
    );
    stub("systemctl", "exit 0");
    stub("nix-store", "exit 0");

    env = {
      PATH: `${join(root, "bin")}:${process.env.PATH}`,
      HOME: root,
      LGTM_MONO_SERVICE_DIR: serviceDir,
      LGTM_MONO_SLACK_SECRET: join(root, "slack-token"),
      LGTM_MONO_SKIP_NETWORK_UNIT_CHECK: "1",
      LGTM_MONO_GOOSE_LINK: gooseLink,
      LGTM_MONO_FEED_DIR: join(root, "feed"),
      WORKSTATION_ORG_CONFIG: orgConfig,
      LGTM_MONO_GCP_PROJECT_SECRET: gcpProject,
    };
  });

  afterEach(() => {
    rmSync(root, { recursive: true, force: true });
  });

  const run = (extraEnv: NodeJS.ProcessEnv = {}) =>
    spawnSync(bashBin, [scriptPath], { encoding: "utf8", env: { ...env, ...extraEnv }, timeout: 10_000 });

  const dockerRunArgs = () => readFileSync(dockerArgs, "utf8").split("\n");

  it.skipIf(!gooseLink)("passes the Slack channel from the org config and the trimmed project from its file to docker run", () => {
    const r = run();
    expect(r.status).toBe(0);
    const args = dockerRunArgs();
    expect(args).toContain("LGTM_SLACK_CHANNEL=C0FROMCONF");
    expect(args).toContain("GOOGLE_CLOUD_PROJECT=example-project-from-file");
  });

  it.skipIf(!gooseLink)("lets LGTM_MONO_SLACK_CHANNEL and LGTM_MONO_GCP_PROJECT win over the files", () => {
    rmSync(gcpProject);
    writeFileSync(orgConfig, JSON.stringify({ mono_repo: "example-org/mono" }));
    const r = run({ LGTM_MONO_SLACK_CHANNEL: "C0FROMENV", LGTM_MONO_GCP_PROJECT: "project-from-env" });
    expect(r.status).toBe(0);
    const args = dockerRunArgs();
    expect(args).toContain("LGTM_SLACK_CHANNEL=C0FROMENV");
    expect(args).toContain("GOOGLE_CLOUD_PROJECT=project-from-env");
  });

  it.skipIf(!gooseLink)("dies naming lgtm_slack_channel when the org config lacks it", () => {
    writeFileSync(orgConfig, JSON.stringify({ mono_repo: "example-org/mono" }));
    const r = run();
    expect(r.status).toBe(1);
    expect(r.stderr).toMatch(/lgtm_slack_channel/);
    expect(r.stderr).toContain(orgConfig);
    expect(existsSync(dockerArgs)).toBe(false);
  });

  it.skipIf(!gooseLink)("dies naming mono_repo when the org config lacks it, even with the channel from the environment", () => {
    writeFileSync(orgConfig, JSON.stringify({ lgtm_slack_channel: "C0FROMCONF" }));
    const r = run({ LGTM_MONO_SLACK_CHANNEL: "C0FROMENV" });
    expect(r.status).toBe(1);
    expect(r.stderr).toMatch(/mono_repo/);
    expect(existsSync(dockerArgs)).toBe(false);
  });

  it.skipIf(!gooseLink)("dies naming the file when the org config is missing, a directory, invalid JSON or not an object", () => {
    const check = () => {
      const r = run();
      expect(r.status).toBe(1);
      expect(r.stderr).toMatch(/lgtm_slack_channel/);
      expect(r.stderr).toContain(orgConfig);
      expect(existsSync(dockerArgs)).toBe(false);
    };
    rmSync(orgConfig);
    check();
    mkdirSync(orgConfig);
    check();
    rmSync(orgConfig, { recursive: true });
    writeFileSync(orgConfig, "{not json");
    check();
    writeFileSync(orgConfig, "[]");
    check();
  });

  it.skipIf(!gooseLink)("rejects a mono_repo that is not owner/repo, without echoing it", () => {
    writeFileSync(orgConfig, JSON.stringify({ mono_repo: "just-a-name", lgtm_slack_channel: "C0FROMCONF" }));
    const r = run();
    expect(r.status).toBe(1);
    expect(r.stderr).toMatch(/mono_repo .* must look like <owner>\/<repo>/);
    expect(r.stderr).not.toContain("just-a-name");
  });

  it.skipIf(!gooseLink)("dies naming the GCP project file when it is missing, empty or a directory and no override is set", () => {
    rmSync(gcpProject);
    let r = run();
    expect(r.status).toBe(1);
    expect(r.stderr).toContain(`GCP project file ${gcpProject} is not readable`);
    writeFileSync(gcpProject, " \n\t\n");
    r = run();
    expect(r.status).toBe(1);
    expect(r.stderr).toContain(`GCP project file ${gcpProject} is empty`);
    rmSync(gcpProject);
    mkdirSync(gcpProject);
    r = run();
    expect(r.status).toBe(1);
    expect(r.stderr).toContain(`GCP project file ${gcpProject} is not readable`);
    expect(existsSync(dockerArgs)).toBe(false);
  });

  it.skipIf(!gooseLink)("compares the owned repos with mono_repo for the package-feed check", () => {
    rmSync(join(root, "feed", "netrc"));
    // example-org/mono is owned and is the mono repo: the feed credential is required.
    let r = run();
    expect(r.status).toBe(1);
    expect(r.stderr).toMatch(/is owned but .*feed\/netrc is not readable/);
    // A different mono repo in the config: the owned repo is not mono, so the missing netrc is fine.
    writeFileSync(orgConfig, JSON.stringify({ mono_repo: "other-org/monorepo", lgtm_slack_channel: "C0FROMCONF" }));
    r = run();
    expect(r.status).toBe(0);
    expect(r.stderr).toMatch(/fine while the mono repo is not owned/);
  });
});
