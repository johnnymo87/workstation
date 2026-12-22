import { createHash, createPrivateKey, createSign, randomBytes } from "node:crypto";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  readFileSync,
  renameSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

export interface GithubAppMintConfig {
  version: 1;
  login: string;             // must end in [bot]
  repo: string;              // "owner/repo"
  tokensDir?: string;        // defaults to ~/.config/lgtm/tokens
  appId?: string;
  appIdFile?: string;
  keyFile?: string;          // optional when --key-stdin is used
  installationId?: string;   // optional; auto-discovered via GET /repos/{owner}/{repo}/installation if omitted
  installationIdFile?: string;
  gcpProject?: string;       // used by shell wrapper, allowed in config JSON
  gcloudAccount?: string;    // optional gcloud --account pin for shell wrapper
  appIdSecret?: string;      // used by shell wrapper, allowed in config JSON
  keySecret?: string;        // used by shell wrapper, allowed in config JSON
  installationIdSecret?: string; // used by shell wrapper, allowed in config JSON
  apiBaseUrl?: string;
}

export const REVIEW_PERMISSIONS = Object.freeze({
  metadata: "read",
  contents: "read",
  pull_requests: "write",
  checks: "read",
  statuses: "read",
  actions: "read",
} as const);

export type ReviewPermissions = typeof REVIEW_PERMISSIONS;

export interface TokenMeta {
  v: 1;
  login: string;
  repo: string;
  installation_id: string;
  minted_at: string;
  expires_at: string;
  expires_at_epoch_s: number;
  permissions: Record<string, string>;
  fingerprint: string;
}

export interface MintResultFresh {
  status: "fresh";
  login: string;
  repo: string;
  expires_at: string;
  expires_at_epoch_s: number;
  remaining_sec: number;
}

export interface MintResultMinted {
  status: "minted";
  login: string;
  repo: string;
  installation_id: string;
  minted_at: string;
  expires_at: string;
  expires_at_epoch_s: number;
  fingerprint: string;
}

export type MintResult = MintResultFresh | MintResultMinted;

export interface ParsedCliArgs {
  configPath: string;
  appId?: string;
  installationId?: string;
  keyStdin: boolean;
  minRemainingSec?: number;
  force: boolean;
  apiBaseUrl?: string;
}

export interface RunMintCliDeps {
  fetchFn?: typeof fetch;
  now?: () => Date;
  readStdin?: () => string;
  stdout?: (line: string) => void;
  stderr?: (line: string) => void;
  env?: NodeJS.ProcessEnv;
}

const DEFAULT_API_BASE_URL = "https://api.github.com";
const USER_AGENT = "lgtm-mono-github-app-minter";
const GITHUB_API_VERSION = "2022-11-28";
const LOGIN_RE = /^[A-Za-z0-9][A-Za-z0-9._-]*\[bot\]$/;
const REPO_RE = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/;
const NUMERIC_ID_RE = /^\d+$/;
const GCLOUD_ACCOUNT_RE = /^[\x21-\x7e]+$/;
const LOOPBACK_HOSTS = new Set(["127.0.0.1", "localhost", "[::1]", "::1"]);

function base64UrlEncode(input: Buffer | string): string {
  return Buffer.from(input)
    .toString("base64")
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/g, "");
}

function redactSecrets(text: string, secrets: Array<string | undefined>): string {
  let out = text;
  for (const s of secrets) {
    if (s && s.length >= 6) {
      out = out.split(s).join("[REDACTED]");
    }
  }
  // Redact PEM blocks if any ever slipped into a message.
  out = out.replace(/-----BEGIN [A-Z0-9 ]+-----[\s\S]*?-----END [A-Z0-9 ]+-----/g, "[REDACTED_KEY]");
  return out;
}

export function defaultConfigPath(env: NodeJS.ProcessEnv = process.env): string {
  return env.LGTM_MONO_GITHUB_APP_CONFIG || join(homedir(), ".config", "lgtm", "github-app.json");
}

export function defaultTokensDir(): string {
  return join(homedir(), ".config", "lgtm", "tokens");
}

export function parseCliArgs(
  argv: string[],
  env: NodeJS.ProcessEnv = process.env,
): ParsedCliArgs {
  let configPath = defaultConfigPath(env);
  let appId: string | undefined;
  let installationId: string | undefined;
  let keyStdin = false;
  let minRemainingSec: number | undefined;
  let force = false;
  let apiBaseUrl: string | undefined;

  const requireValue = (flag: string, i: number): string => {
    const val = argv[i + 1];
    if (val === undefined || val === "") {
      throw new Error(`Missing value for ${flag}`);
    }
    return val;
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    switch (arg) {
      case "--config":
        configPath = requireValue(arg, i++);
        break;
      case "--app-id":
        appId = requireValue(arg, i++);
        break;
      case "--installation-id":
        installationId = requireValue(arg, i++);
        break;
      case "--key-stdin":
        keyStdin = true;
        break;
      case "--min-remaining-sec": {
        const raw = requireValue(arg, i++);
        const parsed = Number(raw);
        if (!Number.isFinite(parsed) || parsed < 0 || !Number.isInteger(parsed)) {
          throw new Error(`Invalid --min-remaining-sec value: must be a non-negative integer`);
        }
        minRemainingSec = parsed;
        break;
      }
      case "--force":
        force = true;
        break;
      case "--api-base-url":
        apiBaseUrl = requireValue(arg, i++);
        break;
      default:
        throw new Error(`Unknown flag: ${arg}`);
    }
  }

  return {
    configPath,
    appId,
    installationId,
    keyStdin,
    minRemainingSec,
    force,
    apiBaseUrl,
  };
}

export function validateConfig(raw: unknown): GithubAppMintConfig {
  if (typeof raw !== "object" || raw === null || Array.isArray(raw)) {
    throw new Error("Config must be a JSON object");
  }
  const obj = raw as Record<string, unknown>;
  if (obj.version !== 1) {
    throw new Error(`Unsupported config version: expected 1`);
  }
  if (typeof obj.login !== "string" || !LOGIN_RE.test(obj.login)) {
    throw new Error("Config login must be a valid GitHub App bot login ending in [bot]");
  }
  if (typeof obj.repo !== "string" || !REPO_RE.test(obj.repo)) {
    throw new Error('Config repo must be in "owner/repo" format');
  }
  for (const field of [
    "tokensDir",
    "appId",
    "appIdFile",
    "keyFile",
    "installationId",
    "installationIdFile",
    "gcpProject",
    "gcloudAccount",
    "appIdSecret",
    "keySecret",
    "installationIdSecret",
    "apiBaseUrl",
  ] as const) {
    const val = obj[field];
    if (val !== undefined && typeof val !== "string") {
      throw new Error(`Config field "${field}" must be a string when present`);
    }
  }
  if (obj.gcloudAccount !== undefined && !GCLOUD_ACCOUNT_RE.test(obj.gcloudAccount as string)) {
    throw new Error(
      'Config field "gcloudAccount" must be a non-empty printable ASCII string with no whitespace',
    );
  }
  if (obj.apiBaseUrl !== undefined) {
    normalizeApiBaseUrl(obj.apiBaseUrl as string);
  }
  return obj as unknown as GithubAppMintConfig;
}

export function loadConfig(configPath: string): GithubAppMintConfig {
  const rawText = readFileSync(configPath, "utf8");
  let parsed: unknown;
  try {
    parsed = JSON.parse(rawText);
  } catch {
    throw new Error(`Config file ${configPath} is not valid JSON`);
  }
  return validateConfig(parsed);
}

/**
 * Rebuild a PEM whose line breaks were lost (for example, a key pasted into a secret store
 * as one line with spaces between the base64 lines), so createPrivateKey can parse it.
 * Input that is not a single BEGIN/END block is returned unchanged.
 */
export function normalizePem(pem: string): string {
  const m = pem.match(/-----BEGIN ([A-Z0-9 ]+)-----([\s\S]*?)-----END \1-----/);
  if (!m) return pem;
  const body = m[2].replace(/\s+/g, "");
  if (!/^[A-Za-z0-9+/=]+$/.test(body)) return pem;
  const lines = body.match(/.{1,64}/g) ?? [];
  return `-----BEGIN ${m[1]}-----\n${lines.join("\n")}\n-----END ${m[1]}-----\n`;
}

export function createAppJwt(appId: string, privateKeyPem: string, nowSec: number): string {
  if (!NUMERIC_ID_RE.test(appId)) {
    throw new Error("App ID must be a numeric string");
  }
  let keyObj;
  try {
    keyObj = createPrivateKey(normalizePem(privateKeyPem));
  } catch {
    throw new Error("Failed to parse RSA private key");
  }
  if (keyObj.asymmetricKeyType !== "rsa") {
    throw new Error(`Private key must be RSA (got ${keyObj.asymmetricKeyType ?? "unknown"})`);
  }

  const header = base64UrlEncode(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const payload = base64UrlEncode(
    JSON.stringify({
      iat: nowSec - 60,
      exp: nowSec + 540,
      iss: appId,
    }),
  );
  const signingInput = `${header}.${payload}`;
  const signer = createSign("RSA-SHA256");
  signer.update(signingInput);
  signer.end();
  const signature = base64UrlEncode(signer.sign(keyObj));
  return `${signingInput}.${signature}`;
}

export function tokenFingerprint(token: string): string {
  return createHash("sha256").update(token).digest("hex");
}

export function normalizeApiBaseUrl(url: string): string {
  let parsed: URL;
  try {
    parsed = new URL(url);
  } catch {
    throw new Error(`Invalid apiBaseUrl: ${url}`);
  }
  const isHttps = parsed.protocol === "https:";
  const isLoopbackHttp =
    parsed.protocol === "http:" && LOOPBACK_HOSTS.has(parsed.hostname.toLowerCase());
  if (!isHttps && !isLoopbackHttp) {
    throw new Error("apiBaseUrl must use https: (http: is allowed only for loopback hosts)");
  }
  return url.replace(/\/+$/, "");
}

function readTrimmedFile(filePath: string, label: string): string {
  const text = readFileSync(filePath, "utf8").trim();
  if (!text) {
    throw new Error(`${label} file ${filePath} is empty`);
  }
  return text;
}

export function checkFreshToken(
  tokensDir: string,
  config: GithubAppMintConfig,
  minRemainingSec: number,
  nowSec: number,
): MintResultFresh | null {
  const patPath = join(tokensDir, `${config.login}.pat`);
  const metaPath = join(tokensDir, `${config.login}.meta.json`);
  if (!existsSync(patPath) || !existsSync(metaPath)) {
    return null;
  }
  let pat: string;
  let meta: Partial<TokenMeta>;
  try {
    pat = readFileSync(patPath, "utf8").trim();
    if (!pat) return null;
    meta = JSON.parse(readFileSync(metaPath, "utf8")) as Partial<TokenMeta>;
  } catch {
    return null;
  }
  if (typeof meta !== "object" || meta === null) return null;
  if (meta.login !== undefined && meta.login !== config.login) return null;
  if (typeof meta.repo !== "string" || meta.repo !== config.repo) return null;
  if (typeof meta.fingerprint !== "string" || meta.fingerprint !== tokenFingerprint(pat)) {
    return null;
  }
  if (typeof meta.expires_at_epoch_s !== "number" || !Number.isFinite(meta.expires_at_epoch_s)) {
    return null;
  }
  const remainingSec = Math.floor(meta.expires_at_epoch_s - nowSec);
  if (remainingSec < minRemainingSec) {
    return null;
  }
  return {
    status: "fresh",
    login: config.login,
    repo: config.repo,
    expires_at:
      typeof meta.expires_at === "string"
        ? meta.expires_at
        : new Date(meta.expires_at_epoch_s * 1000).toISOString(),
    expires_at_epoch_s: meta.expires_at_epoch_s,
    remaining_sec: remainingSec,
  };
}

/**
 * Atomically write a file inside `dir` with mode 0o600.
 * The temp filename intentionally does NOT end in `.pat` because sibling tools glob `*.pat`.
 */
export function atomicWriteFile(dir: string, finalName: string, content: string): void {
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  chmodSync(dir, 0o700);
  const rand = randomBytes(6).toString("hex");
  const safeTag = finalName.replace(/[^A-Za-z0-9._-]/g, "_");
  const tmpName = `.tmp-${safeTag}-${process.pid}-${rand}.writing`;
  const tmpPath = join(dir, tmpName);
  const finalPath = join(dir, finalName);
  try {
    writeFileSync(tmpPath, content, { encoding: "utf8", mode: 0o600, flag: "wx" });
    chmodSync(tmpPath, 0o600);
    renameSync(tmpPath, finalPath);
  } catch (err) {
    try {
      unlinkSync(tmpPath);
    } catch {
      // best effort cleanup
    }
    throw err;
  }
}

export async function discoverInstallationId(
  apiBaseUrl: string,
  repo: string,
  jwt: string,
  fetchFn: typeof fetch,
  secrets: string[],
): Promise<string> {
  const [owner, repoName] = repo.split("/");
  const url = `${apiBaseUrl}/repos/${encodeURIComponent(owner)}/${encodeURIComponent(repoName)}/installation`;
  const resp = await fetchFn(url, {
    method: "GET",
    headers: {
      Authorization: `Bearer ${jwt}`,
      Accept: "application/vnd.github+json",
      "X-GitHub-Api-Version": GITHUB_API_VERSION,
      "User-Agent": USER_AGENT,
    },
  });
  if (!resp.ok) {
    throw new Error(
      redactSecrets(
        `Failed to discover installation ID for ${repo}: HTTP ${resp.status} ${resp.statusText}`.trim(),
        secrets,
      ),
    );
  }
  const body = (await resp.json()) as { id?: unknown };
  const id = typeof body?.id === "number" ? String(body.id) : typeof body?.id === "string" ? body.id : "";
  if (!NUMERIC_ID_RE.test(id)) {
    throw new Error(`Installation discovery response for ${repo} did not contain a valid numeric id`);
  }
  return id;
}

export async function requestInstallationToken(
  apiBaseUrl: string,
  installationId: string,
  repoName: string,
  jwt: string,
  fetchFn: typeof fetch,
  secrets: string[],
): Promise<{ token: string; expiresAt: string; permissions: Record<string, string> }> {
  const url = `${apiBaseUrl}/app/installations/${encodeURIComponent(installationId)}/access_tokens`;
  const resp = await fetchFn(url, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${jwt}`,
      Accept: "application/vnd.github+json",
      "X-GitHub-Api-Version": GITHUB_API_VERSION,
      "Content-Type": "application/json",
      "User-Agent": USER_AGENT,
    },
    body: JSON.stringify({
      repositories: [repoName],
      permissions: { ...REVIEW_PERMISSIONS },
    }),
  });
  if (!resp.ok) {
    throw new Error(
      redactSecrets(
        `Failed to mint installation token: HTTP ${resp.status} ${resp.statusText}`.trim(),
        secrets,
      ),
    );
  }
  const body = (await resp.json()) as {
    token?: unknown;
    expires_at?: unknown;
    permissions?: unknown;
  };
  if (typeof body?.token !== "string" || !body.token) {
    throw new Error("Installation token response did not include a token");
  }
  if (typeof body?.expires_at !== "string" || Number.isNaN(Date.parse(body.expires_at))) {
    throw new Error("Installation token response did not include a valid expires_at timestamp");
  }
  const grantedPermissions: Record<string, string> = { ...REVIEW_PERMISSIONS };
  if (body.permissions !== undefined) {
    if (typeof body.permissions !== "object" || body.permissions === null || Array.isArray(body.permissions)) {
      throw new Error("Installation token response returned malformed permissions");
    }
    const rawPerms = body.permissions as Record<string, unknown>;
    if (rawPerms.contents === "write") {
      throw new Error("Refusing to persist token: server granted contents: write permission");
    }
    for (const key of Object.keys(grantedPermissions)) {
      delete grantedPermissions[key];
    }
    for (const [k, v] of Object.entries(rawPerms)) {
      if (typeof v === "string") {
        grantedPermissions[k] = v;
      }
    }
  }
  return {
    token: body.token,
    expiresAt: body.expires_at,
    permissions: grantedPermissions,
  };
}

export async function mintGithubAppToken(
  args: ParsedCliArgs,
  deps: RunMintCliDeps = {},
): Promise<MintResult> {
  const fetchFn = deps.fetchFn ?? fetch;
  const nowDate = (deps.now ?? (() => new Date()))();
  const nowSec = Math.floor(nowDate.getTime() / 1000);
  const readStdin = deps.readStdin ?? (() => readFileSync(0, "utf8"));

  const config = loadConfig(args.configPath);
  const tokensDir = config.tokensDir ?? defaultTokensDir();

  if (!args.force && args.minRemainingSec !== undefined) {
    const fresh = checkFreshToken(tokensDir, config, args.minRemainingSec, nowSec);
    if (fresh) {
      return fresh;
    }
  }

  const appId =
    args.appId ??
    config.appId ??
    (config.appIdFile ? readTrimmedFile(config.appIdFile, "appIdFile") : undefined);
  if (!appId || !NUMERIC_ID_RE.test(appId)) {
    throw new Error("A numeric GitHub App ID is required (--app-id, appId, or appIdFile)");
  }

  let privateKeyPem: string;
  if (args.keyStdin) {
    privateKeyPem = readStdin();
  } else if (config.keyFile) {
    privateKeyPem = readFileSync(config.keyFile, "utf8");
  } else {
    throw new Error("A private key is required (--key-stdin or keyFile in config)");
  }
  if (!privateKeyPem.trim()) {
    throw new Error("Private key input is empty");
  }

  const secrets: string[] = [privateKeyPem];
  try {
    const jwt = createAppJwt(appId, privateKeyPem, nowSec);
    secrets.push(jwt);

    const apiBaseUrl = normalizeApiBaseUrl(
      args.apiBaseUrl ?? config.apiBaseUrl ?? DEFAULT_API_BASE_URL,
    );

    const installationId =
      args.installationId ??
      config.installationId ??
      (config.installationIdFile
        ? readTrimmedFile(config.installationIdFile, "installationIdFile")
        : undefined) ??
      (await discoverInstallationId(apiBaseUrl, config.repo, jwt, fetchFn, secrets));

    if (!NUMERIC_ID_RE.test(installationId)) {
      throw new Error("Installation ID must be a numeric string");
    }

    const [, repoName] = config.repo.split("/");
    const minted = await requestInstallationToken(
      apiBaseUrl,
      installationId,
      repoName,
      jwt,
      fetchFn,
      secrets,
    );
    secrets.push(minted.token);

    const expiresAtEpochS = Math.floor(Date.parse(minted.expiresAt) / 1000);
    const mintedAt = nowDate.toISOString();
    const fingerprint = tokenFingerprint(minted.token);

    const meta: TokenMeta = {
      v: 1,
      login: config.login,
      repo: config.repo,
      installation_id: installationId,
      minted_at: mintedAt,
      expires_at: minted.expiresAt,
      expires_at_epoch_s: expiresAtEpochS,
      permissions: minted.permissions,
      fingerprint,
    };

    atomicWriteFile(tokensDir, `${config.login}.pat`, `${minted.token}\n`);
    atomicWriteFile(tokensDir, `${config.login}.meta.json`, `${JSON.stringify(meta, null, 2)}\n`);

    return {
      status: "minted",
      login: config.login,
      repo: config.repo,
      installation_id: installationId,
      minted_at: mintedAt,
      expires_at: minted.expiresAt,
      expires_at_epoch_s: expiresAtEpochS,
      fingerprint,
    };
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    throw new Error(redactSecrets(msg, secrets));
  }
}

export async function runMintCli(
  argv: string[],
  deps: RunMintCliDeps = {},
): Promise<number> {
  const stdout = deps.stdout ?? ((line: string) => process.stdout.write(`${line}\n`));
  const stderr = deps.stderr ?? ((line: string) => process.stderr.write(`${line}\n`));
  try {
    const args = parseCliArgs(argv, deps.env ?? process.env);
    const result = await mintGithubAppToken(args, deps);
    stdout(JSON.stringify(result));
    return 0;
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    stderr(`mint-github-app-token: ${msg}`);
    return 1;
  }
}

if (fileURLToPath(import.meta.url) === resolve(process.argv[1] ?? "")) {
  runMintCli(process.argv.slice(2)).then(
    (code) => process.exit(code),
    (err) => {
      process.stderr.write(
        `mint-github-app-token: ${err instanceof Error ? err.message : String(err)}\n`,
      );
      process.exit(1);
    },
  );
}
