import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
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
      JSON.stringify({ version: 1, repos: ["food-truck/mono"], requestOrgs: ["food-truck"] }),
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
      JSON.stringify({ version: 1, repos: ["food-truck/mono"], requestOrgs: ["food-truck"] }),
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
