import { describe, it, expect, vi, beforeEach, afterEach } from "vitest";
import { mkdtempSync, rmSync, writeFileSync, mkdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { main } from "../src/main.js";
import type { ExecFn } from "../src/deploy.js";

describe("main CLI entrypoint", () => {
  let tempDir: string;
  let serviceDir: string;

  beforeEach(() => {
    tempDir = mkdtempSync(join(tmpdir(), "lgtm-mono-main-test-"));
    serviceDir = join(tempDir, "service");
    mkdirSync(serviceDir, { recursive: true });
    mkdirSync(join(serviceDir, "config"), { recursive: true });
  });

  afterEach(() => {
    rmSync(tempDir, { recursive: true, force: true });
  });

  it("prints usage on --help and exits 0", async () => {
    const logs: string[] = [];
    const code = await main(["--help"], { log: (m) => logs.push(m) });
    expect(code).toBe(0);
    expect(logs.some((l) => l.includes("Usage: lgtm-mono <subcommand>"))).toBe(true);
  });

  it("exits 1 on unknown subcommand", async () => {
    const logs: string[] = [];
    const code = await main(["unknown-cmd"], { log: (m) => logs.push(m) });
    expect(code).toBe(1);
    expect(logs.some((l) => l.includes("Unknown subcommand"))).toBe(true);
  });

  it("owned requires --request-orgs", async () => {
    const logs: string[] = [];
    const code = await main(["owned"], { serviceDir, log: (m) => logs.push(m) });
    expect(code).toBe(1);
    expect(logs.some((l) => l.includes("--request-orgs is required"))).toBe(true);
  });

  it("status prints json status and exits 0", async () => {
    const logs: string[] = [];
    const exec: ExecFn = vi.fn(async () => ({ exitCode: 0, stdout: "active\n", stderr: "" }));
    const code = await main(["status"], { serviceDir, exec, log: (m) => logs.push(m) });
    expect(code).toBe(0);
    const parsed = JSON.parse(logs[0]);
    expect(parsed).toHaveProperty("deployed");
    expect(parsed).toHaveProperty("owned");
    expect(parsed).toHaveProperty("service");
  });
});
