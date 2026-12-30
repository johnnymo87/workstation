import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { chmodSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { getLgtmFeedUrl, getLgtmTree, getMonoRepo, orgConfigPath, ORG_CONFIG_DEFAULT_PATH } from "../src/orgConfig.js";

const feed = "https://pkgs.dev.azure.com/example/Example/_packaging/maven-local/maven/v1/x/maven-metadata.xml";

describe("orgConfig", () => {
  let dir: string;
  let file: string;

  const write = (v: unknown) => writeFileSync(file, typeof v === "string" ? v : JSON.stringify(v));

  beforeEach(() => {
    dir = mkdtempSync(join(tmpdir(), "lgtm-org-config-test-"));
    file = join(dir, "org_config");
  });
  afterEach(() => rmSync(dir, { recursive: true, force: true }));

  it("reads each key from the file named by the options", () => {
    write({ mono_repo: "example-org/mono", lgtm_tree: "services/review", lgtm_feed_url: feed });
    expect(getMonoRepo({ path: file })).toBe("example-org/mono");
    expect(getLgtmTree({ path: file })).toBe("services/review");
    expect(getLgtmFeedUrl({ path: file })).toBe(feed);
  });

  it("defaults to WORKSTATION_ORG_CONFIG, then /run/secrets/org_config", () => {
    expect(orgConfigPath({ WORKSTATION_ORG_CONFIG: "/tmp/elsewhere" })).toBe("/tmp/elsewhere");
    expect(orgConfigPath({})).toBe(ORG_CONFIG_DEFAULT_PATH);
    expect(ORG_CONFIG_DEFAULT_PATH).toBe("/run/secrets/org_config");
  });

  it("reads lazily: the file is read on each call, and a getter checks only its own key", () => {
    write({ mono_repo: "example-org/mono" });
    expect(getMonoRepo({ path: file })).toBe("example-org/mono");
    expect(() => getLgtmTree({ path: file })).toThrow(/key 'lgtm_tree' is missing/);
    write({ mono_repo: "example-org/other" });
    expect(getMonoRepo({ path: file })).toBe("example-org/other");
  });

  it("names the key and the path when the file is missing", () => {
    expect(() => getMonoRepo({ path: file })).toThrow(`org config: key 'mono_repo' cannot be read: the org config file is missing or unreadable (ENOENT) (file ${file})`);
  });

  it("names the key and the path when the file is a directory", () => {
    mkdirSync(file);
    expect(() => getLgtmTree({ path: file })).toThrow(/key 'lgtm_tree' cannot be read.*\(file .*org_config\)/);
  });

  it("names the key and the path when the file is unreadable (mode 000)", () => {
    write({ mono_repo: "example-org/mono" });
    chmodSync(file, 0o000);
    try {
      expect(() => getMonoRepo({ path: file })).toThrow(/key 'mono_repo' cannot be read.*EACCES/);
    } finally {
      chmodSync(file, 0o600);
    }
  });

  it("rejects invalid JSON without quoting any of it", () => {
    write('{"mono_repo": "example-org/mono", oops-secret-text');
    let msg = "";
    try {
      getMonoRepo({ path: file });
    } catch (e) {
      msg = (e as Error).message;
    }
    expect(msg).toMatch(/key 'mono_repo' cannot be read: the org config file is not valid JSON/);
    expect(msg).toContain(file);
    expect(msg).not.toContain("oops-secret-text");
    expect(msg).not.toContain("example-org");
  });

  it("rejects a non-object (array, string, null)", () => {
    for (const body of ["[]", '"example-org/mono"', "null", "7"]) {
      write(body);
      expect(() => getMonoRepo({ path: file })).toThrow(/not a JSON object/);
    }
  });

  it("rejects a missing or ill-typed key and never echoes the value", () => {
    write({ mono_repo: 42 });
    expect(() => getMonoRepo({ path: file })).toThrow(/key 'mono_repo' must be a string/);
    write({ mono_repo: "bad value with spaces" });
    let msg = "";
    try {
      getMonoRepo({ path: file });
    } catch (e) {
      msg = (e as Error).message;
    }
    expect(msg).toMatch(/key 'mono_repo' must look like <owner>\/<repo>/);
    expect(msg).not.toContain("bad value");
  });

  it.each(["example-org", "example-org/", "/mono", "a/b/c", "a b/c", "a/b;c", "a/$b", ""])("rejects mono_repo %j", (v) => {
    write({ mono_repo: v });
    expect(() => getMonoRepo({ path: file })).toThrow(/mono_repo/);
  });

  it.each(["example-org/mono", "Example_org.1/m-o.no"])("accepts mono_repo %j", (v) => {
    write({ mono_repo: v });
    expect(getMonoRepo({ path: file })).toBe(v);
  });

  it.each(["", "/services/review", "services//review", "services/review/", ".", "services/./review", "..", "../review", "services/../review", "-services/review", "services/-review", "services/re view", "services/re*view", "services/$x", "a\nb"])(
    "rejects lgtm_tree %j",
    (v) => {
      write({ lgtm_tree: v });
      expect(() => getLgtmTree({ path: file })).toThrow(/key 'lgtm_tree'/);
    },
  );

  it.each(["services", "services/review", "a.b/c_d/e-f", "..hidden/x", "x/.hidden"])("accepts lgtm_tree %j", (v) => {
    write({ lgtm_tree: v });
    expect(getLgtmTree({ path: file })).toBe(v);
  });

  it("rejects an empty or non-string lgtm_feed_url", () => {
    write({ lgtm_feed_url: "" });
    expect(() => getLgtmFeedUrl({ path: file })).toThrow(/key 'lgtm_feed_url' must be a non-empty string/);
    write({ lgtm_feed_url: ["x"] });
    expect(() => getLgtmFeedUrl({ path: file })).toThrow(/key 'lgtm_feed_url' must be a string/);
    write({});
    expect(() => getLgtmFeedUrl({ path: file })).toThrow(/key 'lgtm_feed_url' is missing/);
  });
});
