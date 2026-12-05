import { readFileSync } from "node:fs";
import { log } from "./log.js";

export const DEFAULT_PIGEON_TOKEN_PATH = "/run/secrets/pigeon_daemon_auth_token";

export function resolvePigeonToken(filePath?: string): string | undefined {
  const envToken = process.env.PIGEON_DAEMON_AUTH_TOKEN?.trim();
  if (envToken) return envToken;
  const secretPath =
    filePath ??
    process.env.PIGEON_DAEMON_AUTH_TOKEN_FILE ??
    DEFAULT_PIGEON_TOKEN_PATH;
  try {
    const fileContent = readFileSync(secretPath, "utf-8").trim();
    if (fileContent) return fileContent;
  } catch {
    // missing or unreadable
  }
  return undefined;
}

export async function deliverAlert(
  text: string,
  severity: "info" | "warning" | "error" = "info",
  timeoutMs = 5000,
): Promise<boolean> {
  if (process.env.VITEST && process.env.LGTM_ALERT_TEST_ALLOW_FETCH !== "1") {
    log(`LGTM-ALERT: ${text} (suppressed under test runner)`);
    return false;
  }
  const pigeonDaemonUrl = process.env.PIGEON_DAEMON_URL || "http://127.0.0.1:4731";
  const url = `${pigeonDaemonUrl}/alert`;
  try {
    const headers: Record<string, string> = { "content-type": "application/json" };
    const token = resolvePigeonToken();
    if (token) headers["Authorization"] = `Bearer ${token}`;
    const response = await fetch(url, {
      method: "POST",
      headers,
      body: JSON.stringify({ text, severity }),
      signal: AbortSignal.timeout(timeoutMs),
    });
    if (response.status === 204) return true;
    if (response.status === 401) {
      log(`LGTM-ALERT AUTH FAILURE: ${text} (pigeon /alert returned 401 Unauthorized)`);
      return false;
    }
    log(`LGTM-ALERT: ${text} (pigeon /alert returned ${response.status})`);
  } catch (err) {
    log(`LGTM-ALERT: ${text} (pigeon unreachable: ${err})`);
  }
  return false;
}

export async function sendAlert(
  text: string,
  severity: "info" | "warning" | "error" = "info",
): Promise<void> {
  await deliverAlert(text, severity);
}
