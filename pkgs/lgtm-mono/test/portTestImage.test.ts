import { describe, it, expect, vi, beforeEach, afterEach } from "vitest";
import { mkdtempSync, rmSync, writeFileSync, mkdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { portTestImageSubcommand, type ExecFn } from "../src/deploy.js";

describe("portTestImageSubcommand", () => {
  let tempDir: string;
  let dockerfilePath: string;

  beforeEach(() => {
    tempDir = mkdtempSync(join(tmpdir(), "lgtm-mono-port-test-image-"));
    dockerfilePath = join(tempDir, "port-test.Dockerfile");
    writeFileSync(dockerfilePath, "FROM node:26.12.1-slim\n");
  });

  afterEach(() => {
    rmSync(tempDir, { recursive: true, force: true });
  });

  it("builds lgtm-port-test:26.12.1-git and pins it via docker create", async () => {
    const calls: { cmd: string; args: string[] }[] = [];
    const exec: ExecFn = vi.fn(async (cmd: string, args: string[]) => {
      calls.push({ cmd, args });
      return { exitCode: 0, stdout: "", stderr: "" };
    });

    await portTestImageSubcommand({
      dockerfilePath,
      env: { exec },
    });

    // 1. docker build
    const buildCall = calls.find((c) => c.cmd === "docker" && c.args[0] === "build");
    expect(buildCall).toBeDefined();
    expect(buildCall!.args).toContain("-t");
    expect(buildCall!.args).toContain("lgtm-port-test:26.12.1-git");
    expect(buildCall!.args).toContain("-f");
    expect(buildCall!.args).toContain(dockerfilePath);

    // 2. docker rm existing pin
    expect(calls.some((c) => c.cmd === "docker" && c.args[0] === "rm" && c.args.includes("lgtm-pin-port-test-26.12.1-git"))).toBe(true);

    // 3. docker create pin
    const createCall = calls.find((c) => c.cmd === "docker" && c.args[0] === "create");
    expect(createCall).toBeDefined();
    expect(createCall!.args).toContain("--name");
    expect(createCall!.args).toContain("lgtm-pin-port-test-26.12.1-git");
    expect(createCall!.args).toContain("lgtm-port-test:26.12.1-git");
    expect(createCall!.args).toContain("true");
  });

  it("defaults dockerfilePath from LGTM_MONO_TOOLING when dockerfilePath is omitted", async () => {
    const fakeTooling = join(tempDir, "fake-tooling");
    const shareDir = join(fakeTooling, "share", "lgtm-mono");
    mkdirSync(shareDir, { recursive: true });
    const packagedDockerfile = join(shareDir, "port-test.Dockerfile");
    writeFileSync(packagedDockerfile, "FROM node:26.12.1-slim\n");

    const calls: { cmd: string; args: string[] }[] = [];
    const exec: ExecFn = vi.fn(async (cmd: string, args: string[]) => {
      calls.push({ cmd, args });
      return { exitCode: 0, stdout: "", stderr: "" };
    });

    const origTooling = process.env.LGTM_MONO_TOOLING;
    try {
      process.env.LGTM_MONO_TOOLING = fakeTooling;
      await portTestImageSubcommand({
        env: { exec },
      });

      const buildCall = calls.find((c) => c.cmd === "docker" && c.args[0] === "build");
      expect(buildCall).toBeDefined();
      expect(buildCall!.args).toContain("-f");
      expect(buildCall!.args).toContain(packagedDockerfile);
    } finally {
      if (origTooling === undefined) delete process.env.LGTM_MONO_TOOLING;
      else process.env.LGTM_MONO_TOOLING = origTooling;
    }
  });

  it("throws when docker build fails", async () => {
    const exec: ExecFn = vi.fn(async (cmd: string, args: string[]) => {
      if (cmd === "docker" && args[0] === "build") {
        return { exitCode: 1, stdout: "", stderr: "build failed" };
      }
      return { exitCode: 0, stdout: "", stderr: "" };
    });

    await expect(
      portTestImageSubcommand({
        dockerfilePath,
        env: { exec },
      }),
    ).rejects.toThrow(/docker build failed for lgtm-port-test:26.12.1-git/);
  });
});
