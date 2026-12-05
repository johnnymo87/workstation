import { describe, it, expect, beforeEach, afterEach } from "vitest";
import { mkdtempSync, rmSync, existsSync, readFileSync, writeFileSync, mkdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { acquireDeployLock, readDeployLock, withDeployLock } from "../src/lock.js";

describe("deploy.lock", () => {
  let tempDir: string;
  let serviceDir: string;

  beforeEach(() => {
    tempDir = mkdtempSync(join(tmpdir(), "lgtm-mono-lock-test-"));
    serviceDir = join(tempDir, "service");
    mkdirSync(serviceDir, { recursive: true });
  });

  afterEach(() => {
    rmSync(tempDir, { recursive: true, force: true });
  });

  it("acquires lock, writes deploy.lock, and release unlinks it", () => {
    const lockPath = join(serviceDir, "deploy.lock");
    expect(existsSync(lockPath)).toBe(false);

    const release = acquireDeployLock(serviceDir, "deploy --sha foo");
    expect(existsSync(lockPath)).toBe(true);

    const lock = readDeployLock(serviceDir);
    expect(lock).not.toBeNull();
    expect(lock!.held).toBe(true);
    expect(lock!.lockInfo.pid).toBe(process.pid);
    expect(lock!.lockInfo.command).toBe("deploy --sha foo");

    release();
    expect(existsSync(lockPath)).toBe(false);
  });

  it("second mutating command refuses while held by a living process", () => {
    const release = acquireDeployLock(serviceDir, "first command");
    try {
      expect(() => {
        acquireDeployLock(serviceDir, "second command");
      }).toThrow(/deploy lock held by pid \d+ running 'first command'/);
    } finally {
      release();
    }
  });

  it("takes over stale lock when holding pid is dead", () => {
    const lockPath = join(serviceDir, "deploy.lock");
    // Write a lock for a dead PID (e.g. 99999999)
    const deadPid = 99999999;
    writeFileSync(
      lockPath,
      JSON.stringify({
        pid: deadPid,
        startTime: Date.now() - 10000,
        command: "stale command",
        lockedAt: new Date(Date.now() - 10000).toISOString(),
      }),
    );

    // Simulated isAlive returns false for deadPid
    const isAlive = (pid: number) => pid !== deadPid;

    const lockBefore = readDeployLock(serviceDir, isAlive);
    expect(lockBefore).not.toBeNull();
    expect(lockBefore!.held).toBe(false);

    // acquireDeployLock should detect stale lock, unlink it, and acquire it
    const release = acquireDeployLock(serviceDir, "new command", { isAlive });
    try {
      const lockAfter = readDeployLock(serviceDir, isAlive);
      expect(lockAfter).not.toBeNull();
      expect(lockAfter!.held).toBe(true);
      expect(lockAfter!.lockInfo.pid).toBe(process.pid);
      expect(lockAfter!.lockInfo.command).toBe("new command");
    } finally {
      release();
    }
  });

  it("withDeployLock runs the action and releases on completion or error", async () => {
    const lockPath = join(serviceDir, "deploy.lock");

    let ran = false;
    await withDeployLock(serviceDir, "action", async () => {
      expect(existsSync(lockPath)).toBe(true);
      ran = true;
    });
    expect(ran).toBe(true);
    expect(existsSync(lockPath)).toBe(false);

    // On error
    await expect(
      withDeployLock(serviceDir, "error action", async () => {
        throw new Error("action error");
      }),
    ).rejects.toThrow(/action error/);
    expect(existsSync(lockPath)).toBe(false);
  });
});
