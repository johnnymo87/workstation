import { homedir } from "node:os";
import { join } from "node:path";

export function resolveMonoServiceDir(): string {
  return process.env.LGTM_MONO_SERVICE_DIR || join(homedir(), ".local", "state", "lgtm-mono-service");
}

export function resolveStateDir(): string {
  return process.env.LGTM_STATE_DIR || join(homedir(), ".local", "state", "lgtm");
}
