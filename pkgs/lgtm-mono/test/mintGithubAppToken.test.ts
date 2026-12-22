import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { spawn } from "node:child_process";
import { createVerify, generateKeyPairSync } from "node:crypto";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import {
  REVIEW_PERMISSIONS,
  atomicWriteFile,
  createAppJwt,
  normalizePem,
  mintGithubAppToken,
  normalizeApiBaseUrl,
  parseCliArgs,
  runMintCli,
  tokenFingerprint,
  validateConfig,
} from "../src/mintGithubAppToken.js";

const testDir = dirname(fileURLToPath(import.meta.url));
const wrapperScript = join(testDir, "..", "scripts", "mint-github-app-token.sh");
const distMinter = join(testDir, "..", "dist", "mintGithubAppToken.js");

const { privateKey: rsaPrivatePem, publicKey: rsaPublicPem } = generateKeyPairSync("rsa", {
  modulusLength: 2048,
  privateKeyEncoding: { type: "pkcs8", format: "pem" },
  publicKeyEncoding: { type: "spki", format: "pem" },
});

const { privateKey: ecPrivatePem } = generateKeyPairSync("ec", {
  namedCurve: "prime256v1",
  privateKeyEncoding: { type: "pkcs8", format: "pem" },
  publicKeyEncoding: { type: "spki", format: "pem" },
});

const bashBin = (() => {
  const pathDirs = (process.env.PATH ?? "").split(":");
  for (const dir of pathDirs) {
    const candidate = join(dir, "bash");
    if (existsSync(candidate)) return candidate;
  }
  return "bash";
})();

function base64UrlDecode(segment: string): Buffer {
  const padded = segment.replace(/-/g, "+").replace(/_/g, "/");
  const padLen = (4 - (padded.length % 4)) % 4;
  return Buffer.from(padded + "=".repeat(padLen), "base64");
}

function makeFakeResponse(status: number, body: unknown, statusText = ""): Response {
  return new Response(JSON.stringify(body), {
    status,
    statusText,
    headers: { "content-type": "application/json" },
  });
}

describe("mintGithubAppToken", () => {
  let root: string;
  let tokensDir: string;
  let configPath: string;
  let keyPath: string;

  beforeEach(() => {
    root = mkdtempSync(join(tmpdir(), "lgtm-gh-app-mint-test-"));
    tokensDir = join(root, "tokens");
    configPath = join(root, "github-app.json");
    keyPath = join(root, "app.pem");
    writeFileSync(keyPath, rsaPrivatePem, { mode: 0o600 });
  });

  afterEach(() => {
    rmSync(root, { recursive: true, force: true });
  });

  it("generates a valid RS256 JWT verifiable with the corresponding public key", () => {
    const nowSec = 1_760_000_000;
    const jwt = createAppJwt("424242", rsaPrivatePem, nowSec);
    const parts = jwt.split(".");
    expect(parts).toHaveLength(3);

    const header = JSON.parse(base64UrlDecode(parts[0]).toString("utf8"));
    const payload = JSON.parse(base64UrlDecode(parts[1]).toString("utf8"));
    expect(header).toEqual({ alg: "RS256", typ: "JWT" });
    expect(payload).toEqual({
      iat: nowSec - 60,
      exp: nowSec + 540,
      iss: "424242",
    });

    const verifier = createVerify("RSA-SHA256");
    verifier.update(`${parts[0]}.${parts[1]}`);
    verifier.end();
    expect(verifier.verify(rsaPublicPem, base64UrlDecode(parts[2]))).toBe(true);
  });

  it("rejects non-RSA keys and invalid config fields", () => {
    expect(() => createAppJwt("12345", ecPrivatePem, 1_760_000_000)).toThrow(/must be RSA/i);
    expect(() => createAppJwt("not-a-number", rsaPrivatePem, 1_760_000_000)).toThrow(/numeric/i);
    expect(() =>
      validateConfig({ version: 2, login: "octo-app[bot]", repo: "acme/repo" }),
    ).toThrow(/version/i);
    expect(() =>
      validateConfig({ version: 1, login: "octo-user", repo: "acme/repo" }),
    ).toThrow(/\[bot\]/);
    expect(() =>
      validateConfig({ version: 1, login: "../bad[bot]", repo: "acme/repo" }),
    ).toThrow(/\[bot\]/);
    expect(() =>
      validateConfig({ version: 1, login: "octo-app[bot]", repo: "acme" }),
    ).toThrow(/owner\/repo/);
    expect(() =>
      validateConfig({ version: 1, login: "octo-app[bot]", repo: "acme/repo", gcloudAccount: "" }),
    ).toThrow(/gcloudAccount/);
    expect(() =>
      validateConfig({
        version: 1,
        login: "octo-app[bot]",
        repo: "acme/repo",
        gcloudAccount: "bad account@example.com",
      }),
    ).toThrow(/gcloudAccount/);
    expect(() =>
      validateConfig({
        version: 1,
        login: "octo-app[bot]",
        repo: "acme/repo",
        apiBaseUrl: "http://api.example.test",
      }),
    ).toThrow(/https:/i);
    expect(() => normalizeApiBaseUrl("http://api.example.com")).toThrow(/https:/i);
    expect(() => normalizeApiBaseUrl("ftp://api.example.com")).toThrow(/https:/i);
    expect(normalizeApiBaseUrl("https://api.example.com/")).toBe("https://api.example.com");
    expect(normalizeApiBaseUrl("http://127.0.0.1:8080/")).toBe("http://127.0.0.1:8080");
    expect(normalizeApiBaseUrl("http://localhost:8080")).toBe("http://localhost:8080");
    expect(normalizeApiBaseUrl("http://[::1]:8080/")).toBe("http://[::1]:8080");
  });

  it("auto-discovers installation ID when omitted, enforces cut-down permissions, and writes atomically with 0600 perms", async () => {
    writeFileSync(
      configPath,
      JSON.stringify({
        version: 1,
        login: "octo-app[bot]",
        repo: "acme/repo",
        tokensDir,
        appId: "123456",
        keyFile: keyPath,
        gcpProject: "example-gcp-project",
        appIdSecret: "example-app-id",
        keySecret: "example-app-key",
        installationIdSecret: "example-install-id",
        apiBaseUrl: "https://api.example.test/",
      }),
    );

    const calls: Array<{ url: string; method: string; auth: string | null; body: unknown }> = [];
    const fakeToken = "ghs_test_secret_token_value_1234567890";
    const nowDate = new Date("2026-12-21T20:00:00.000Z");
    const expiresAt = "2026-12-21T21:00:00.000Z";

    const fetchFn: typeof fetch = async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const headers = new Headers(init?.headers);
      const body = init?.body ? JSON.parse(String(init.body)) : undefined;
      calls.push({ url, method: init?.method ?? "GET", auth: headers.get("authorization"), body });

      if (url === "https://api.example.test/repos/acme/repo/installation") {
        return makeFakeResponse(200, { id: 987654 });
      }
      if (url === "https://api.example.test/app/installations/987654/access_tokens") {
        return makeFakeResponse(201, {
          token: fakeToken,
          expires_at: expiresAt,
          permissions: { ...REVIEW_PERMISSIONS },
        });
      }
      throw new Error(`Unexpected fetch: ${url}`);
    };

    const stdout: string[] = [];
    const stderr: string[] = [];
    const code = await runMintCli(["--config", configPath], {
      fetchFn,
      now: () => nowDate,
      stdout: (l) => stdout.push(l),
      stderr: (l) => stderr.push(l),
    });

    expect(code).toBe(0);
    expect(stderr).toEqual([]);
    expect(stdout).toHaveLength(1);
    expect(stdout[0]).not.toContain(fakeToken);
    expect(stdout[0]).not.toContain("PRIVATE KEY");

    const parsedOut = JSON.parse(stdout[0]);
    expect(parsedOut.status).toBe("minted");
    expect(parsedOut.installation_id).toBe("987654");
    expect(parsedOut.fingerprint).toBe(tokenFingerprint(fakeToken));

    expect(calls).toHaveLength(2);
    expect(calls[0].method).toBe("GET");
    expect(calls[0].url).toBe("https://api.example.test/repos/acme/repo/installation");
    expect(calls[0].auth).toMatch(/^Bearer [A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/);

    expect(calls[1].method).toBe("POST");
    expect(calls[1].body).toEqual({
      repositories: ["repo"],
      permissions: {
        metadata: "read",
        contents: "read",
        pull_requests: "write",
        checks: "read",
        statuses: "read",
        actions: "read",
      },
    });
    expect((calls[1].body as { permissions: Record<string, string> }).permissions.contents).toBe("read");

    expect(statSync(tokensDir).mode & 0o777).toBe(0o700);
    const entries = readdirSync(tokensDir).sort();
    expect(entries).toEqual(["octo-app[bot].meta.json", "octo-app[bot].pat"]);

    const patPath = join(tokensDir, "octo-app[bot].pat");
    const metaPath = join(tokensDir, "octo-app[bot].meta.json");
    expect(statSync(patPath).mode & 0o777).toBe(0o600);
    expect(statSync(metaPath).mode & 0o777).toBe(0o600);
    expect(readFileSync(patPath, "utf8").trim()).toBe(fakeToken);

    const metaText = readFileSync(metaPath, "utf8");
    expect(metaText).not.toContain(fakeToken);
    const meta = JSON.parse(metaText);
    expect(meta).toEqual({
      v: 1,
      login: "octo-app[bot]",
      repo: "acme/repo",
      installation_id: "987654",
      minted_at: nowDate.toISOString(),
      expires_at: expiresAt,
      expires_at_epoch_s: Math.floor(Date.parse(expiresAt) / 1000),
      permissions: {
        metadata: "read",
        contents: "read",
        pull_requests: "write",
        checks: "read",
        statuses: "read",
        actions: "read",
      },
      fingerprint: tokenFingerprint(fakeToken),
    });
  });

  it("uses explicit installation ID (skips discovery) and accepts --key-stdin", async () => {
    writeFileSync(
      configPath,
      JSON.stringify({
        version: 1,
        login: "octo-app[bot]",
        repo: "acme/repo",
        tokensDir,
        installationId: "55555",
      }),
    );

    const calls: string[] = [];
    const fetchFn: typeof fetch = async (input) => {
      const url = String(input);
      calls.push(url);
      return makeFakeResponse(201, {
        token: "ghs_explicit_install_token_99999",
        expires_at: "2026-12-21T21:00:00.000Z",
      });
    };

    const result = await mintGithubAppToken(
      parseCliArgs(["--config", configPath, "--app-id", "777", "--key-stdin"]),
      {
        fetchFn,
        now: () => new Date("2026-12-21T20:00:00.000Z"),
        readStdin: () => rsaPrivatePem,
      },
    );

    expect(result.status).toBe("minted");
    expect(calls).toEqual(["https://api.github.com/app/installations/55555/access_tokens"]);
  });

  it("refuses to persist token if server grants contents: write", async () => {
    writeFileSync(
      configPath,
      JSON.stringify({
        version: 1,
        login: "octo-app[bot]",
        repo: "acme/repo",
        tokensDir,
        appId: "123",
        installationId: "456",
        keyFile: keyPath,
      }),
    );

    const fetchFn: typeof fetch = async () =>
      makeFakeResponse(201, {
        token: "ghs_should_never_be_written_12345",
        expires_at: "2026-12-21T21:00:00.000Z",
        permissions: { ...REVIEW_PERMISSIONS, contents: "write" },
      });

    await expect(
      mintGithubAppToken(parseCliArgs(["--config", configPath]), {
        fetchFn,
        now: () => new Date("2026-12-21T20:00:00.000Z"),
      }),
    ).rejects.toThrow(/contents: write/);

    expect(existsSync(join(tokensDir, "octo-app[bot].pat"))).toBe(false);
  });

  it("skips minting with status fresh when --min-remaining-sec is satisfied, and mints when stale or --force", async () => {
    writeFileSync(
      configPath,
      JSON.stringify({
        version: 1,
        login: "octo-app[bot]",
        repo: "acme/repo",
        tokensDir,
        appId: "123",
        installationId: "456",
        keyFile: keyPath,
      }),
    );

    const nowSec = Math.floor(new Date("2026-12-21T20:00:00.000Z").getTime() / 1000);
    const existingToken = "ghs_existing_fresh_token_12345";
    const metaBase = {
      v: 1,
      login: "octo-app[bot]",
      repo: "acme/repo",
      installation_id: "456",
      minted_at: "2026-12-21T19:50:00.000Z",
      expires_at: new Date((nowSec + 3000) * 1000).toISOString(),
      expires_at_epoch_s: nowSec + 3000,
      permissions: { ...REVIEW_PERMISSIONS },
      fingerprint: tokenFingerprint(existingToken),
    };
    atomicWriteFile(tokensDir, "octo-app[bot].pat", `${existingToken}\n`);
    atomicWriteFile(tokensDir, "octo-app[bot].meta.json", JSON.stringify(metaBase));

    let fetchCalls = 0;
    const fetchFn: typeof fetch = async () => {
      fetchCalls++;
      return makeFakeResponse(201, {
        token: "ghs_reminted_token_67890",
        expires_at: new Date((nowSec + 3600) * 1000).toISOString(),
      });
    };

    // Fresh enough (3000 >= 2400) with matching repo + fingerprint: skip minting
    const freshOut: string[] = [];
    const codeFresh = await runMintCli(["--config", configPath, "--min-remaining-sec", "2400"], {
      fetchFn,
      now: () => new Date(nowSec * 1000),
      stdout: (l) => freshOut.push(l),
      stderr: () => {},
    });
    expect(codeFresh).toBe(0);
    expect(fetchCalls).toBe(0);
    expect(JSON.parse(freshOut[0]).status).toBe("fresh");

    // Repo mismatch forces re-mint even when not expired
    atomicWriteFile(
      tokensDir,
      "octo-app[bot].meta.json",
      JSON.stringify({ ...metaBase, repo: "acme/other-repo" }),
    );
    const repoMismatchRes = await mintGithubAppToken(
      parseCliArgs(["--config", configPath, "--min-remaining-sec", "2400"]),
      { fetchFn, now: () => new Date(nowSec * 1000) },
    );
    expect(repoMismatchRes.status).toBe("minted");
    expect(fetchCalls).toBe(1);

    // Fingerprint mismatch forces re-mint even when not expired
    atomicWriteFile(tokensDir, "octo-app[bot].pat", `${existingToken}\n`);
    atomicWriteFile(
      tokensDir,
      "octo-app[bot].meta.json",
      JSON.stringify({ ...metaBase, fingerprint: "wrong-fingerprint" }),
    );
    const fpMismatchRes = await mintGithubAppToken(
      parseCliArgs(["--config", configPath, "--min-remaining-sec", "2400"]),
      { fetchFn, now: () => new Date(nowSec * 1000) },
    );
    expect(fpMismatchRes.status).toBe("minted");
    expect(fetchCalls).toBe(2);

    // Missing repo forces re-mint
    atomicWriteFile(tokensDir, "octo-app[bot].pat", `${existingToken}\n`);
    const { repo: _ignoredRepo, ...metaWithoutRepo } = metaBase;
    atomicWriteFile(tokensDir, "octo-app[bot].meta.json", JSON.stringify(metaWithoutRepo));
    const missingRepoRes = await mintGithubAppToken(
      parseCliArgs(["--config", configPath, "--min-remaining-sec", "2400"]),
      { fetchFn, now: () => new Date(nowSec * 1000) },
    );
    expect(missingRepoRes.status).toBe("minted");
    expect(fetchCalls).toBe(3);

    // Not fresh enough (3000 < 3500): mint
    atomicWriteFile(tokensDir, "octo-app[bot].pat", `${existingToken}\n`);
    atomicWriteFile(tokensDir, "octo-app[bot].meta.json", JSON.stringify(metaBase));
    const staleRes = await mintGithubAppToken(
      parseCliArgs(["--config", configPath, "--min-remaining-sec", "3500"]),
      { fetchFn, now: () => new Date(nowSec * 1000) },
    );
    expect(staleRes.status).toBe("minted");
    expect(fetchCalls).toBe(4);

    // Force always mints
    const forceRes = await mintGithubAppToken(
      parseCliArgs(["--config", configPath, "--min-remaining-sec", "10", "--force"]),
      { fetchFn, now: () => new Date(nowSec * 1000) },
    );
    expect(forceRes.status).toBe("minted");
    expect(fetchCalls).toBe(5);
  });

  it("never leaks private key, JWT, or token in error messages", async () => {
    writeFileSync(
      configPath,
      JSON.stringify({
        version: 1,
        login: "octo-app[bot]",
        repo: "acme/repo",
        tokensDir,
        appId: "123",
        installationId: "456",
        keyFile: keyPath,
      }),
    );

    const fetchFn: typeof fetch = async () =>
      new Response(`bad secret payload ${rsaPrivatePem}`, {
        status: 500,
        statusText: "Internal Server Error",
      });

    const stderr: string[] = [];
    const code = await runMintCli(["--config", configPath], {
      fetchFn,
      now: () => new Date("2026-12-21T20:00:00.000Z"),
      stdout: () => {},
      stderr: (l) => stderr.push(l),
    });

    expect(code).toBe(1);
    const joined = stderr.join("\n");
    expect(joined).toContain("HTTP 500");
    expect(joined).not.toContain("PRIVATE KEY");
    expect(joined).not.toContain(rsaPrivatePem);
  });
});

describe("mint-github-app-token.sh", () => {
  let root: string;
  let serviceDir: string;
  let configPath: string;
  let binDir: string;
  let mockPigeon: Server | null = null;
  let alerts: Array<{ text: string; severity: string }> = [];
  let pigeonUrl = "";

  beforeEach(async () => {
    root = mkdtempSync(join(tmpdir(), "lgtm-gh-app-wrapper-test-"));
    serviceDir = join(root, "service");
    configPath = join(root, "github-app.json");
    binDir = join(root, "bin");
    mkdirSync(serviceDir, { recursive: true });
    mkdirSync(binDir, { recursive: true });
    alerts = [];

    mockPigeon = createServer((req, res) => {
      if (req.url === "/alert" && req.method === "POST") {
        let body = "";
        req.on("data", (chunk) => {
          body += chunk;
        });
        req.on("end", () => {
          alerts.push(JSON.parse(body));
          res.writeHead(204);
          res.end();
        });
        return;
      }
      res.writeHead(404);
      res.end();
    });
    await new Promise<void>((resolve) => mockPigeon!.listen(0, "127.0.0.1", resolve));
    const addr = mockPigeon.address() as AddressInfo;
    pigeonUrl = `http://127.0.0.1:${addr.port}`;
  });

  afterEach(async () => {
    if (mockPigeon) {
      await new Promise<void>((resolve) => mockPigeon!.close(() => resolve()));
      mockPigeon = null;
    }
    rmSync(root, { recursive: true, force: true });
  });

  const runWrapper = (extraEnv: NodeJS.ProcessEnv = {}, args: string[] = []) =>
    new Promise<{ status: number | null; stdout: string; stderr: string }>((resolve, reject) => {
      const child = spawn(bashBin, [wrapperScript, ...args], {
        env: {
          PATH: `${binDir}:${process.env.PATH}`,
          HOME: root,
          LGTM_MONO_SERVICE_DIR: serviceDir,
          LGTM_MONO_GITHUB_APP_CONFIG: configPath,
          PIGEON_DAEMON_URL: pigeonUrl,
          ...extraEnv,
        },
        stdio: ["ignore", "pipe", "pipe"],
      });
      let stdout = "";
      let stderr = "";
      const timer = setTimeout(() => {
        child.kill("SIGKILL");
        reject(new Error("wrapper timed out"));
      }, 15_000);
      child.stdout.on("data", (d) => {
        stdout += String(d);
      });
      child.stderr.on("data", (d) => {
        stderr += String(d);
      });
      child.on("error", (err) => {
        clearTimeout(timer);
        reject(err);
      });
      child.on("close", (status) => {
        clearTimeout(timer);
        resolve({ status, stdout, stderr });
      });
    });

  it("exits 0 without minting when kill-switch.json exists", async () => {
    writeFileSync(join(serviceDir, "kill-switch.json"), "{}");
    const r = await runWrapper();
    expect(r.status).toBe(0);
    expect(r.stderr).toMatch(/kill switch is on/);
    expect(alerts).toHaveLength(0);
  });

  it("exits 0 cleanly when config file does not exist (opt-in)", async () => {
    const r = await runWrapper();
    expect(r.status).toBe(0);
    expect(r.stderr).toMatch(/no config/);
    expect(alerts).toHaveLength(0);
  });

  it("pipes private key from stubbed gcloud via stdin without writing key to disk", async () => {
    const keyOut = join(root, "key-from-gcloud.pem");
    writeFileSync(keyOut, rsaPrivatePem, { mode: 0o600 });

    const captureFile = join(root, "captured.json");
    const mockMinter = join(root, "mock-minter.mjs");
    writeFileSync(
      mockMinter,
      `import { readFileSync, writeFileSync } from "node:fs";
const stdin = readFileSync(0, "utf8");
writeFileSync(${JSON.stringify(captureFile)}, JSON.stringify({ argv: process.argv.slice(2), hasKey: stdin.includes("BEGIN PRIVATE KEY") }));
console.log(JSON.stringify({ status: "minted" }));
`,
    );

    const gcloudLog = join(root, "gcloud-args.log");
    const stubGcloud = join(binDir, "gcloud");
    writeFileSync(
      stubGcloud,
      `#!${bashBin}
set -euo pipefail
echo "$*" >> ${JSON.stringify(gcloudLog)}
for arg in "$@"; do
  case "$arg" in
    --secret=example-app-id) echo "123456"; exit 0 ;;
    --secret=example-install-id) echo "654321"; exit 0 ;;
    --secret=example-app-key) cat ${JSON.stringify(keyOut)}; exit 0 ;;
  esac
done
exit 1
`,
    );
    chmodSync(stubGcloud, 0o755);

    writeFileSync(
      configPath,
      JSON.stringify({
        version: 1,
        login: "octo-app[bot]",
        repo: "acme/repo",
        gcpProject: "example-gcp-project",
        gcloudAccount: "minter@example-gcp-project.iam.gserviceaccount.com",
        appIdSecret: "example-app-id",
        keySecret: "example-app-key",
        installationIdSecret: "example-install-id",
      }),
    );

    const r = await runWrapper(
      {
        LGTM_MONO_GITHUB_APP_MINTER_JS: mockMinter,
        LGTM_MONO_GCLOUD_BIN: stubGcloud,
      },
      ["--min-remaining-sec", "2400"],
    );

    expect(r.status).toBe(0);
    expect(alerts).toHaveLength(0);
    expect(r.stdout).not.toContain("PRIVATE KEY");
    expect(r.stderr).not.toContain("PRIVATE KEY");

    const gcloudCalls = readFileSync(gcloudLog, "utf8").trim().split("\n");
    expect(gcloudCalls).toHaveLength(3);
    for (const call of gcloudCalls) {
      expect(call).toContain("--project=example-gcp-project");
      expect(call).toContain("--account=minter@example-gcp-project.iam.gserviceaccount.com");
    }

    const captured = JSON.parse(readFileSync(captureFile, "utf8"));
    expect(captured.hasKey).toBe(true);
    expect(captured.argv).toEqual([
      "--config",
      configPath,
      "--key-stdin",
      "--app-id",
      "123456",
      "--installation-id",
      "654321",
      "--min-remaining-sec",
      "2400",
    ]);
  });

  it("alerts via pigeon and exits 1 when gcloud fails", async () => {
    const mockMinter = join(root, "mock-minter.mjs");
    writeFileSync(
      mockMinter,
      `import { readFileSync } from "node:fs"; readFileSync(0, "utf8"); console.log("should-not-succeed");\n`,
    );

    const stubGcloud = join(binDir, "gcloud");
    writeFileSync(
      stubGcloud,
      `#!${bashBin}
echo "PERMISSION_DENIED" >&2
exit 1
`,
    );
    chmodSync(stubGcloud, 0o755);

    writeFileSync(
      configPath,
      JSON.stringify({
        version: 1,
        login: "octo-app[bot]",
        repo: "acme/repo",
        gcpProject: "example-gcp-project",
        keySecret: "example-app-key",
      }),
    );

    const r = await runWrapper({
      LGTM_MONO_GITHUB_APP_MINTER_JS: mockMinter,
      LGTM_MONO_GCLOUD_BIN: stubGcloud,
    });

    expect(r.status).toBe(1);
    expect(alerts).toHaveLength(1);
    expect(alerts[0].severity).toBe("error");
    expect(alerts[0].text).toMatch(/could not mint the GitHub App installation token/);
  });

  it("invokes minter directly without gcloud when keyFile is configured", async () => {
    const captureFile = join(root, "captured-direct.json");
    const mockMinter = join(root, "mock-minter-direct.mjs");
    writeFileSync(
      mockMinter,
      `import { writeFileSync } from "node:fs";
writeFileSync(${JSON.stringify(captureFile)}, JSON.stringify({ argv: process.argv.slice(2) }));
console.log(JSON.stringify({ status: "minted" }));
`,
    );

    const keyFile = join(root, "local.pem");
    writeFileSync(keyFile, rsaPrivatePem, { mode: 0o600 });
    writeFileSync(
      configPath,
      JSON.stringify({
        version: 1,
        login: "octo-app[bot]",
        repo: "acme/repo",
        appId: "999",
        keyFile,
      }),
    );

    const r = await runWrapper({ LGTM_MONO_GITHUB_APP_MINTER_JS: mockMinter }, ["--force"]);
    expect(r.status).toBe(0);
    expect(alerts).toHaveLength(0);
    const captured = JSON.parse(readFileSync(captureFile, "utf8"));
    expect(captured.argv).toEqual(["--config", configPath, "--force"]);
  });

  it("works end-to-end with dist/mintGithubAppToken.js", async () => {
    expect(
      existsSync(distMinter),
      `Missing ${distMinter}; run 'npm run build' before 'npm test'`,
    ).toBe(true);

    const fakeToken = "ghs_e2e_wrapper_token_54321";
    const ghServer = createServer((req, res) => {
      if (req.url === "/repos/acme/repo/installation" && req.method === "GET") {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ id: 24680 }));
        return;
      }
      if (req.url === "/app/installations/24680/access_tokens" && req.method === "POST") {
        res.writeHead(201, { "content-type": "application/json" });
        res.end(
          JSON.stringify({
            token: fakeToken,
            expires_at: new Date(Date.now() + 3600 * 1000).toISOString(),
            permissions: { ...REVIEW_PERMISSIONS },
          }),
        );
        return;
      }
      res.writeHead(404);
      res.end();
    });
    await new Promise<void>((resolve) => ghServer.listen(0, "127.0.0.1", resolve));
    const ghAddr = ghServer.address() as AddressInfo;

    try {
      const tokensDir = join(root, "tokens");
      const keyOut = join(root, "e2e-key.pem");
      writeFileSync(keyOut, rsaPrivatePem, { mode: 0o600 });

      const stubGcloud = join(binDir, "gcloud");
      writeFileSync(
        stubGcloud,
        `#!${bashBin}
set -euo pipefail
for arg in "$@"; do
  case "$arg" in
    --secret=example-app-id) echo "112233"; exit 0 ;;
    --secret=example-app-key) cat ${JSON.stringify(keyOut)}; exit 0 ;;
  esac
done
exit 1
`,
      );
      chmodSync(stubGcloud, 0o755);

      writeFileSync(
        configPath,
        JSON.stringify({
          version: 1,
          login: "octo-app[bot]",
          repo: "acme/repo",
          tokensDir,
          gcpProject: "example-gcp-project",
          appIdSecret: "example-app-id",
          keySecret: "example-app-key",
          apiBaseUrl: `http://127.0.0.1:${ghAddr.port}`,
        }),
      );

      const r = await runWrapper({
        LGTM_MONO_GITHUB_APP_MINTER_JS: distMinter,
        LGTM_MONO_GCLOUD_BIN: stubGcloud,
      });

      expect(r.status).toBe(0);
      expect(r.stdout).not.toContain(fakeToken);
      expect(readFileSync(join(tokensDir, "octo-app[bot].pat"), "utf8").trim()).toBe(fakeToken);
      expect(statSync(join(tokensDir, "octo-app[bot].pat")).mode & 0o777).toBe(0o600);
      expect(readFileSync(join(tokensDir, "octo-app[bot].meta.json"), "utf8")).not.toContain(
        fakeToken,
      );
      expect(alerts).toHaveLength(0);
    } finally {
      await new Promise<void>((resolve) => ghServer.close(() => resolve()));
    }
  });
});

describe("normalizePem", () => {
  it("rebuilds a PEM whose line breaks were replaced by spaces so the JWT signs", () => {
    const oneLine = rsaPrivatePem.trim().replace(/\n/g, " ");
    expect(oneLine).not.toContain("\n");
    const normalized = normalizePem(oneLine);
    expect(normalized.trim().split("\n").length).toBeGreaterThan(3);
    const jwt = createAppJwt("424242", oneLine, 1_760_000_000);
    expect(jwt.split(".")).toHaveLength(3);
  });

  it("leaves a well-formed PEM equivalent and non-PEM input unchanged", () => {
    expect(normalizePem("not a key")).toBe("not a key");
    expect(createAppJwt("424242", normalizePem(rsaPrivatePem), 1_760_000_000).split(".")).toHaveLength(3);
  });
});
