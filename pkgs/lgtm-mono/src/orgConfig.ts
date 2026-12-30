/**
 * The organisation config secret: one JSON object, read at run time, never at import time.
 *
 *   { "mono_repo": "<org>/<repo>", "lgtm_tree": "<path/inside/repo>", "lgtm_feed_url": "https://...",
 *     "lgtm_slack_channel": "C...", "enterprise_seat_domains": ["@<domain>"] }
 *
 * It lives at /run/secrets/org_config (override: WORKSTATION_ORG_CONFIG). Each getter reads the file
 * afresh and validates only the key it returns, so a command that needs one key does not fail on
 * another. A missing, unreadable or malformed file, or a missing or ill-typed key, throws an error
 * that names the key and the file path. The error never contains a value from the file.
 */
import { readFileSync } from "node:fs";

export const ORG_CONFIG_DEFAULT_PATH = "/run/secrets/org_config";

export function orgConfigPath(env: NodeJS.ProcessEnv = process.env): string {
  return env.WORKSTATION_ORG_CONFIG || ORG_CONFIG_DEFAULT_PATH;
}

export interface OrgConfigOptions {
  /** Path of the org config file; defaults to WORKSTATION_ORG_CONFIG, then /run/secrets/org_config. */
  path?: string;
}

const REPO_RE = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/;
const SEGMENT_RE = /^[A-Za-z0-9_.-]+$/;

function fail(key: string, path: string, why: string): never {
  throw new Error(`org config: key '${key}' ${why} (file ${path})`);
}

function readObject(key: string, path: string): Record<string, unknown> {
  let raw: string;
  try {
    raw = readFileSync(path, "utf8");
  } catch (err) {
    const code = (err as NodeJS.ErrnoException)?.code ?? "error";
    return fail(key, path, `cannot be read: the org config file is missing or unreadable (${code})`);
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch {
    // The parser's message can quote the text, so it is not passed on.
    return fail(key, path, "cannot be read: the org config file is not valid JSON");
  }
  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
    return fail(key, path, "cannot be read: the org config file is not a JSON object");
  }
  return parsed as Record<string, unknown>;
}

function readString(key: string, opts: OrgConfigOptions): { value: string; path: string } {
  const path = opts.path ?? orgConfigPath();
  const obj = readObject(key, path);
  if (!Object.prototype.hasOwnProperty.call(obj, key)) return fail(key, path, "is missing");
  const value = obj[key];
  if (typeof value !== "string") return fail(key, path, "must be a string");
  return { value, path };
}

/** `mono_repo`: "<owner>/<repo>". */
export function getMonoRepo(opts: OrgConfigOptions = {}): string {
  const { value, path } = readString("mono_repo", opts);
  if (!REPO_RE.test(value)) fail("mono_repo", path, "must look like <owner>/<repo>");
  return value;
}

/** `lgtm_tree`: a relative path inside the mono repo, segments of [A-Za-z0-9_.-], no `.`, `..`, empty or `-`-leading segment. */
export function getLgtmTree(opts: OrgConfigOptions = {}): string {
  const { value, path } = readString("lgtm_tree", opts);
  const segments = value.split("/");
  for (const seg of segments) {
    if (!SEGMENT_RE.test(seg) || seg === "." || seg === ".." || seg.startsWith("-")) {
      fail("lgtm_tree", path, "must be a relative path of plain segments (letters, digits, '_', '.', '-'; no '.', '..', empty or '-'-leading segment)");
    }
  }
  return value;
}

/** `lgtm_feed_url`: the package-feed URL the feed probes read. */
export function getLgtmFeedUrl(opts: OrgConfigOptions = {}): string {
  const { value, path } = readString("lgtm_feed_url", opts);
  if (value.trim() === "") fail("lgtm_feed_url", path, "must be a non-empty string");
  return value;
}
