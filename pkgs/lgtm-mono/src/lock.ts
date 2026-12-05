import { openSync, readFileSync, writeFileSync, unlinkSync, closeSync, existsSync, mkdirSync } from "node:fs";
import { join } from "node:path";
import { resolveMonoServiceDir } from "./paths.js";

export interface LockInfo {
  pid: number;
  startTime: number;
  command: string;
  lockedAt: string;
}

export function isProcessAlive(pid: number): boolean {
  if (pid <= 0 || !Number.isInteger(pid)) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err: unknown) {
    const code = (err as { code?: string }).code;
    return code === "EPERM";
  }
}

export function readDeployLock(
  serviceDir = resolveMonoServiceDir(),
  isAlive: (pid: number) => boolean = isProcessAlive,
): { held: boolean; lockInfo: LockInfo } | null {
  const lockPath = join(serviceDir, "deploy.lock");
  if (!existsSync(lockPath)) return null;
  try {
    const content = readFileSync(lockPath, "utf-8");
    const lockInfo = JSON.parse(content) as LockInfo;
    if (lockInfo && typeof lockInfo.pid === "number") {
      const alive = isAlive(lockInfo.pid);
      return { held: alive, lockInfo };
    }
  } catch {
    // unreadable
  }
  return null;
}

export function acquireDeployLock(
  serviceDir = resolveMonoServiceDir(),
  command = process.argv.slice(2).join(" "),
  opts?: { pid?: number; isAlive?: (pid: number) => boolean },
): () => void {
  mkdirSync(serviceDir, { recursive: true, mode: 0o700 });
  const lockPath = join(serviceDir, "deploy.lock");
  const myPid = opts?.pid ?? process.pid;
  const isAlive = opts?.isAlive ?? isProcessAlive;

  for (let attempt = 0; attempt < 2; attempt++) {
    try {
      const fd = openSync(lockPath, "wx", 0o600);
      const info: LockInfo = {
        pid: myPid,
        startTime: Date.now(),
        command,
        lockedAt: new Date().toISOString(),
      };
      writeFileSync(fd, JSON.stringify(info, null, 2) + "\n");
      closeSync(fd);

      let released = false;
      return () => {
        if (released) return;
        released = true;
        try {
          const curr = readDeployLock(serviceDir, isAlive);
          if (curr && curr.lockInfo.pid === myPid) {
            unlinkSync(lockPath);
          }
        } catch {
          // ignore
        }
      };
    } catch (err: unknown) {
      const code = (err as { code?: string }).code;
      if (code === "EEXIST") {
        const lock = readDeployLock(serviceDir, isAlive);
        if (lock && !lock.held) {
          try {
            unlinkSync(lockPath);
            continue;
          } catch {
            // failed to unlink
          }
        }
        if (lock) {
          throw new Error(
            `Refusing operation: deploy lock held by pid ${lock.lockInfo.pid} running '${lock.lockInfo.command}' since ${lock.lockInfo.lockedAt} (${lockPath})`,
          );
        }
        throw new Error(`Refusing operation: deploy lock ${lockPath} exists but is unreadable`);
      }
      throw err;
    }
  }
  throw new Error(`Failed to acquire deploy lock at ${lockPath}`);
}

export async function withDeployLock<T>(
  serviceDir: string,
  command: string,
  fn: () => Promise<T>,
  opts?: { pid?: number; isAlive?: (pid: number) => boolean },
): Promise<T> {
  const release = acquireDeployLock(serviceDir, command, opts);
  try {
    return await fn();
  } finally {
    release();
  }
}
