// Hermetic unit + loopback integration test suite for cdp-focus-proxy.
// Executed by `bun pkgs/cdp-focus-proxy/proxy.test.ts` (wired in flake.nix).

import assert from "node:assert/strict";
import {
  filterCdpMessage,
  isAllowedLoopbackHost,
  parseJsonNewUrl,
  parseJsonRoute,
  resolveProxyHost,
  rewriteJsonPayload,
  sanitizeCloseCode,
} from "./filter.ts";
import { startProxy } from "./proxy.ts";

let passed = 0;
let failed = 0;

async function test(name: string, fn: () => void | Promise<void>) {
  try {
    await fn();
    passed += 1;
    console.log(`PASS: ${name}`);
  } catch (err) {
    failed += 1;
    console.error(`FAIL: ${name}`);
    console.error(err);
  }
}

// =========================================================================
// Unit tests: filterCdpMessage
// =========================================================================

await test("swallows Page.bringToFront with synthetic ok (direct)", () => {
  const r = filterCdpMessage(JSON.stringify({ id: 7, method: "Page.bringToFront" }));
  assert.equal(r.action, "swallow");
  assert.equal(r.responses.length, 1);
  assert.deepEqual(JSON.parse(r.responses[0]), { id: 7, result: {} });
});

await test("swallows Page.bringToFront preserving sessionId (flat session)", () => {
  const r = filterCdpMessage(
    JSON.stringify({ id: 9, method: "Page.bringToFront", sessionId: "S-1" }),
  );
  assert.equal(r.action, "swallow");
  assert.deepEqual(JSON.parse(r.responses[0]), {
    id: 9,
    result: {},
    sessionId: "S-1",
  });
});

await test("swallows Target.activateTarget with synthetic ok", () => {
  const r = filterCdpMessage(
    JSON.stringify({
      id: 11,
      method: "Target.activateTarget",
      params: { targetId: "T-1" },
    }),
  );
  assert.equal(r.action, "swallow");
  assert.deepEqual(JSON.parse(r.responses[0]), { id: 11, result: {} });
  assert.match(r.reason, /Target\.activateTarget/);
});

await test("rewrites Target.createTarget: forces background=true when omitted", () => {
  const r = filterCdpMessage(
    JSON.stringify({
      id: 2,
      method: "Target.createTarget",
      params: { url: "https://example.com" },
    }),
  );
  assert.equal(r.action, "forward");
  assert.equal(r.rewritten, true);
  const out = JSON.parse(r.payload);
  assert.equal(out.params.background, true);
  assert.equal(out.params.url, "https://example.com");
});

await test("rewrites Target.createTarget: forces background=true and strips newWindow=true", () => {
  const r = filterCdpMessage(
    JSON.stringify({
      id: 3,
      method: "Target.createTarget",
      params: {
        url: "https://example.com",
        background: false,
        newWindow: true,
        width: 1024,
        browserContextId: "CTX-1",
      },
    }),
  );
  assert.equal(r.action, "forward");
  assert.equal(r.rewritten, true);
  const out = JSON.parse(r.payload);
  assert.equal(out.params.background, true);
  assert.equal("newWindow" in out.params, false);
  assert.equal(out.params.width, 1024);
  assert.equal(out.params.browserContextId, "CTX-1");
});

await test("passes Target.createTarget untouched when already background=true and no newWindow", () => {
  const raw = JSON.stringify({
    id: 4,
    method: "Target.createTarget",
    params: { url: "about:blank", background: true },
  });
  const r = filterCdpMessage(raw);
  assert.equal(r.action, "forward");
  assert.equal(r.rewritten, false);
  assert.equal(r.payload, raw);
});

await test("swallows Browser.setWindowBounds when only windowState=normal is set", () => {
  const r = filterCdpMessage(
    JSON.stringify({
      id: 5,
      method: "Browser.setWindowBounds",
      params: { windowId: 1, bounds: { windowState: "normal" } },
    }),
  );
  assert.equal(r.action, "swallow");
  assert.deepEqual(JSON.parse(r.responses[0]), { id: 5, result: {} });
});

await test("rewrites Browser.setWindowBounds stripping windowState=maximized while preserving size", () => {
  const r = filterCdpMessage(
    JSON.stringify({
      id: 6,
      method: "Browser.setWindowBounds",
      params: {
        windowId: 1,
        bounds: { windowState: "maximized", width: 1280, height: 800 },
      },
    }),
  );
  assert.equal(r.action, "forward");
  assert.equal(r.rewritten, true);
  const out = JSON.parse(r.payload);
  assert.deepEqual(out.params.bounds, { width: 1280, height: 800 });
});

await test("passes Browser.setWindowBounds with windowState=minimized untouched", () => {
  const raw = JSON.stringify({
    id: 8,
    method: "Browser.setWindowBounds",
    params: { windowId: 1, bounds: { windowState: "minimized" } },
  });
  const r = filterCdpMessage(raw);
  assert.equal(r.action, "forward");
  assert.equal(r.rewritten, false);
});

await test("swallows nested Page.bringToFront inside Target.sendMessageToTarget", () => {
  const r = filterCdpMessage(
    JSON.stringify({
      id: 20,
      method: "Target.sendMessageToTarget",
      params: {
        sessionId: "LEGACY-1",
        message: JSON.stringify({ id: 99, method: "Page.bringToFront" }),
      },
    }),
  );
  assert.equal(r.action, "swallow");
  assert.equal(r.responses.length, 2);
  assert.deepEqual(JSON.parse(r.responses[0]), { id: 20, result: {} });
  const evt = JSON.parse(r.responses[1]);
  assert.equal(evt.method, "Target.receivedMessageFromTarget");
  assert.equal(evt.params.sessionId, "LEGACY-1");
  assert.deepEqual(JSON.parse(evt.params.message), { id: 99, result: {} });
});

await test("rewrites nested Target.createTarget inside Target.sendMessageToTarget", () => {
  const r = filterCdpMessage(
    JSON.stringify({
      id: 21,
      method: "Target.sendMessageToTarget",
      params: {
        sessionId: "LEGACY-2",
        message: JSON.stringify({
          id: 100,
          method: "Target.createTarget",
          params: { url: "https://example.org", newWindow: true },
        }),
      },
    }),
  );
  assert.equal(r.action, "forward");
  assert.equal(r.rewritten, true);
  const outer = JSON.parse(r.payload);
  const inner = JSON.parse(outer.params.message);
  assert.equal(inner.params.background, true);
  assert.equal("newWindow" in inner.params, false);
});

await test("passes ordinary CDP commands and non-JSON untouched", () => {
  const nav = JSON.stringify({
    id: 30,
    method: "Page.navigate",
    params: { url: "https://example.com" },
  });
  const r1 = filterCdpMessage(nav);
  assert.equal(r1.action, "forward");
  assert.equal(r1.rewritten, false);
  assert.equal(r1.payload, nav);

  const r2 = filterCdpMessage("not-json");
  assert.equal(r2.action, "forward");
  assert.equal(r2.rewritten, false);
  assert.equal(r2.payload, "not-json");
});

// =========================================================================
// Unit tests: rewriteJsonPayload & helpers
// =========================================================================

await test("rewrites /json/version webSocketDebuggerUrl", () => {
  const payload = {
    Browser: "Chrome/158.0.0.0",
    webSocketDebuggerUrl: "ws://127.0.0.1:9224/devtools/browser/abc-123",
  };
  const out = rewriteJsonPayload(payload, "127.0.0.1", 9224, "127.0.0.1:9222") as Record<
    string,
    string
  >;
  assert.equal(
    out.webSocketDebuggerUrl,
    "ws://127.0.0.1:9222/devtools/browser/abc-123",
  );
});

await test("rewrites /json/list entries including service_worker without touching page url", () => {
  const payload = [
    {
      id: "P1",
      type: "page",
      url: "http://127.0.0.1:9224/unrelated",
      webSocketDebuggerUrl: "ws://127.0.0.1:9224/devtools/page/P1",
      devtoolsFrontendUrl:
        "/devtools/inspector.html?ws=127.0.0.1:9224/devtools/page/P1",
    },
    {
      id: "SW1",
      type: "service_worker",
      url: "chrome-extension://aeblfdkhhhdcdjpifhhbdiojplfjncoa/background/background.js",
      webSocketDebuggerUrl: "ws://localhost:9224/devtools/page/SW1",
    },
  ];
  const out = rewriteJsonPayload(payload, "127.0.0.1", 9224, "localhost:9222") as Array<
    Record<string, string>
  >;
  assert.equal(out[0].webSocketDebuggerUrl, "ws://localhost:9222/devtools/page/P1");
  assert.equal(
    out[0].devtoolsFrontendUrl,
    "/devtools/inspector.html?ws=localhost:9222/devtools/page/P1",
  );
  // Page url itself must not be mutated
  assert.equal(out[0].url, "http://127.0.0.1:9224/unrelated");
  assert.equal(out[1].webSocketDebuggerUrl, "ws://localhost:9222/devtools/page/SW1");
});

await test("parseJsonNewUrl, resolveProxyHost, isAllowedLoopbackHost, parseJsonRoute, sanitizeCloseCode helpers", () => {
  assert.equal(parseJsonNewUrl(""), "about:blank");
  assert.equal(parseJsonNewUrl("?"), "about:blank");
  assert.equal(
    parseJsonNewUrl("?https://example.com/a?x=1"),
    "https://example.com/a?x=1",
  );

  assert.equal(isAllowedLoopbackHost("127.0.0.1:9222"), true);
  assert.equal(isAllowedLoopbackHost("localhost:9222"), true);
  assert.equal(isAllowedLoopbackHost("[::1]:9222"), true);
  assert.equal(isAllowedLoopbackHost("localhost"), true);
  assert.equal(isAllowedLoopbackHost("evil.example:9222"), false);
  assert.equal(isAllowedLoopbackHost("127.0.0.1.evil.com:9222"), false);
  assert.equal(isAllowedLoopbackHost(null), false);

  assert.equal(resolveProxyHost("localhost:9222", "127.0.0.1", 9222), "localhost:9222");
  assert.equal(resolveProxyHost("127.0.0.1:9222", "127.0.0.1", 9222), "127.0.0.1:9222");
  assert.equal(resolveProxyHost("evil.example:9222", "127.0.0.1", 9222), "127.0.0.1:9222");
  assert.equal(resolveProxyHost(null, "127.0.0.1", 9222), "127.0.0.1:9222");

  assert.deepEqual(parseJsonRoute("/json"), { kind: "list" });
  assert.deepEqual(parseJsonRoute("/json/"), { kind: "list" });
  assert.deepEqual(parseJsonRoute("/json/list"), { kind: "list" });
  assert.deepEqual(parseJsonRoute("/json/list/"), { kind: "list" });
  assert.deepEqual(parseJsonRoute("/json/version"), { kind: "version" });
  assert.deepEqual(parseJsonRoute("/json/version/"), { kind: "version" });
  assert.deepEqual(parseJsonRoute("/json/new"), { kind: "new" });
  assert.deepEqual(parseJsonRoute("/json/new/"), { kind: "new" });
  assert.deepEqual(parseJsonRoute("/json/activate/T1"), { kind: "activate", targetId: "T1" });
  assert.deepEqual(parseJsonRoute("/json/protocol"), { kind: "passthrough" });

  assert.equal(sanitizeCloseCode(1000), 1000);
  assert.equal(sanitizeCloseCode(1001), 1001);
  assert.equal(sanitizeCloseCode(1008), 1008);
  assert.equal(sanitizeCloseCode(1011), 1011);
  assert.equal(sanitizeCloseCode(1004), undefined);
  assert.equal(sanitizeCloseCode(1005), undefined);
  assert.equal(sanitizeCloseCode(1006), undefined);
  assert.equal(sanitizeCloseCode(1015), undefined);
  assert.equal(sanitizeCloseCode(4001), 4001);
});

// =========================================================================
// Integration tests: real HTTP + WebSocket loopback proxy vs mock upstream
// =========================================================================

interface UpstreamRecord {
  httpPaths: string[];
  wsMessages: Array<{ path: string; msg: Record<string, unknown> }>;
}

function startMockUpstream() {
  const record: UpstreamRecord = { httpPaths: [], wsMessages: [] };
  let nextTargetNum = 1;
  const targets: Array<Record<string, unknown>> = [
    {
      id: "PAGE-EXISTING",
      type: "page",
      title: "Existing Tab",
      url: "https://example.com/existing",
      webSocketDebuggerUrl: "",
      devtoolsFrontendUrl: "",
    },
    {
      id: "SW-1PASS",
      type: "service_worker",
      title: "Service Worker chrome-extension://aeblfdkhhhdcdjpifhhbdiojplfjncoa",
      url: "chrome-extension://aeblfdkhhhdcdjpifhhbdiojplfjncoa/background.js",
      webSocketDebuggerUrl: "",
    },
  ];

  const srv = Bun.serve<{ path: string }>({
    hostname: "127.0.0.1",
    port: 0,
    fetch(req, s) {
      const url = new URL(req.url);
      if (req.headers.get("upgrade")?.toLowerCase() === "websocket") {
        if (s.upgrade(req, { data: { path: url.pathname } })) return undefined;
        return new Response("upgrade failed", { status: 400 });
      }
      record.httpPaths.push(`${req.method} ${url.pathname}${url.search}`);
      const port = s.port!;

      if (url.pathname === "/json/version" || url.pathname === "/json/version/") {
        return Response.json({
          Browser: "Chrome/158.0.0.0",
          "Protocol-Version": "1.3",
          webSocketDebuggerUrl: `ws://127.0.0.1:${port}/devtools/browser/mock-browser`,
        });
      }
      if (
        url.pathname === "/json" ||
        url.pathname === "/json/" ||
        url.pathname === "/json/list" ||
        url.pathname === "/json/list/"
      ) {
        return Response.json(
          targets.map((t) => ({
            ...t,
            webSocketDebuggerUrl: `ws://127.0.0.1:${port}/devtools/page/${t.id}`,
            devtoolsFrontendUrl: `/devtools/inspector.html?ws=127.0.0.1:${port}/devtools/page/${t.id}`,
          })),
        );
      }
      if (url.pathname.startsWith("/json/close/")) {
        return new Response("Target is closing", { status: 200 });
      }
      if (url.pathname === "/json/protocol") {
        return Response.json({ domains: [{ domain: "Page" }] });
      }
      return new Response("unexpected upstream route", { status: 404 });
    },
    websocket: {
      message(ws, raw) {
        if (typeof raw !== "string") return;
        const msg = JSON.parse(raw) as Record<string, unknown>;
        record.wsMessages.push({ path: ws.data.path, msg });
        const id = msg.id;
        const method = msg.method;
        const params = (msg.params ?? {}) as Record<string, unknown>;

        if (method === "Target.createTarget") {
          const targetId = `CREATED-${nextTargetNum++}`;
          targets.push({
            id: targetId,
            type: "page",
            title: "Created Tab",
            url: String(params.url ?? "about:blank"),
            webSocketDebuggerUrl: "",
            devtoolsFrontendUrl: "",
          });
          ws.send(JSON.stringify({ id, result: { targetId } }));
          return;
        }
        if (method === "Runtime.evaluate") {
          ws.send(
            JSON.stringify({
              id,
              result: { result: { type: "string", value: "ok-from-upstream" } },
            }),
          );
          return;
        }
        ws.send(
          JSON.stringify({
            id,
            result: { echoedMethod: method },
            ...(msg.sessionId ? { sessionId: msg.sessionId } : {}),
          }),
        );
      },
    },
  });

  return { server: srv, port: srv.port!, record, stop: () => srv.stop(true) };
}

function wsExchange(
  url: string,
  messagesToSend: Array<Record<string, unknown>>,
  expectedCount: number,
): Promise<Array<Record<string, unknown>>> {
  return new Promise((resolve, reject) => {
    const received: Array<Record<string, unknown>> = [];
    const ws = new WebSocket(url);
    const timer = setTimeout(
      () => reject(new Error(`wsExchange timeout (got ${received.length}/${expectedCount})`)),
      5000,
    );
    ws.addEventListener("open", () => {
      for (const m of messagesToSend) {
        ws.send(JSON.stringify(m));
      }
    });
    ws.addEventListener("message", (ev) => {
      received.push(JSON.parse(String(ev.data)) as Record<string, unknown>);
      if (received.length >= expectedCount) {
        clearTimeout(timer);
        ws.close();
        resolve(received);
      }
    });
    ws.addEventListener("error", (e) => {
      clearTimeout(timer);
      reject(new Error(`ws error: ${String(e)}`));
    });
  });
}

const upstream = startMockUpstream();
const logs: string[] = [];
const proxy = startProxy({
  listenHost: "127.0.0.1",
  listenPort: 0,
  upstreamHost: "127.0.0.1",
  upstreamPort: upstream.port,
  log: (line) => logs.push(line),
});

try {
  const base = `http://127.0.0.1:${proxy.port}`;

  await test("HTTP /json/version and /json/list rewrite webSocketDebuggerUrl to proxy", async () => {
    const ver = (await (await fetch(`${base}/json/version`)).json()) as Record<
      string,
      string
    >;
    assert.equal(
      ver.webSocketDebuggerUrl,
      `ws://127.0.0.1:${proxy.port}/devtools/browser/mock-browser`,
    );

    const list = (await (await fetch(`${base}/json/list`)).json()) as Array<
      Record<string, string>
    >;
    assert.equal(list.length, 2);
    assert.equal(
      list[0].webSocketDebuggerUrl,
      `ws://127.0.0.1:${proxy.port}/devtools/page/PAGE-EXISTING`,
    );
    assert.equal(
      list[1].webSocketDebuggerUrl,
      `ws://127.0.0.1:${proxy.port}/devtools/page/SW-1PASS`,
    );
  });

  await test("HTTP /json/activate is swallowed with 200 and logged, never hits upstream", async () => {
    const beforeUpstream = upstream.record.httpPaths.length;
    const beforeLogs = logs.length;
    const res = await fetch(`${base}/json/activate/PAGE-EXISTING`);
    assert.equal(res.status, 200);
    assert.equal(await res.text(), "Target activated");
    assert.equal(upstream.record.httpPaths.length, beforeUpstream);
    assert.ok(
      logs.slice(beforeLogs).some((l) => l.includes("SWALLOWED HTTP GET /json/activate/PAGE-EXISTING")),
    );
  });

  await test("HTTP PUT /json/new?<url> rewrites to background Target.createTarget", async () => {
    const beforeLogs = logs.length;
    const res = await fetch(`${base}/json/new?https://example.org/bg`, {
      method: "PUT",
    });
    assert.equal(res.status, 200);
    const created = (await res.json()) as Record<string, string>;
    assert.equal(created.id, "CREATED-1");
    assert.equal(created.url, "https://example.org/bg");
    assert.equal(
      created.webSocketDebuggerUrl,
      `ws://127.0.0.1:${proxy.port}/devtools/page/CREATED-1`,
    );
    // Upstream /json/new must NOT have been called
    assert.equal(
      upstream.record.httpPaths.some((p) => p.includes("/json/new")),
      false,
    );
    // Upstream WS MUST have received background: true
    const createCall = upstream.record.wsMessages.find(
      (m) => m.msg.method === "Target.createTarget",
    );
    assert.ok(createCall);
    assert.deepEqual(createCall.msg.params, {
      url: "https://example.org/bg",
      background: true,
    });
    assert.ok(logs.slice(beforeLogs).some((l) => l.includes("REWROTE HTTP PUT /json/new")));
  });

  await test("HTTP /json/close/* and /json/protocol pass through unchanged", async () => {
    const closeRes = await fetch(`${base}/json/close/CREATED-1`);
    assert.equal(closeRes.status, 200);
    assert.equal(await closeRes.text(), "Target is closing");

    const protoRes = await fetch(`${base}/json/protocol`);
    assert.equal(protoRes.status, 200);
    assert.deepEqual(await protoRes.json(), { domains: [{ domain: "Page" }] });
  });

  await test("WS browser session filters bringToFront/activateTarget/createTarget/setWindowBounds and forwards normal calls", async () => {
    const beforeWs = upstream.record.wsMessages.length;
    const beforeLogs = logs.length;
    const responses = await wsExchange(
      `ws://127.0.0.1:${proxy.port}/devtools/browser/mock-browser`,
      [
        { id: 1, method: "Page.bringToFront", sessionId: "S-1" },
        { id: 2, method: "Target.activateTarget", params: { targetId: "PAGE-EXISTING" } },
        {
          id: 3,
          method: "Target.createTarget",
          params: { url: "https://example.net", newWindow: true },
        },
        {
          id: 4,
          method: "Browser.setWindowBounds",
          params: { windowId: 1, bounds: { windowState: "normal" } },
        },
        {
          id: 5,
          method: "Runtime.evaluate",
          params: { expression: "1+1" },
        },
      ],
      5,
    );

    const byId = new Map(responses.map((r) => [r.id, r]));
    assert.deepEqual(byId.get(1), { id: 1, result: {}, sessionId: "S-1" });
    assert.deepEqual(byId.get(2), { id: 2, result: {} });
    assert.deepEqual(byId.get(3), { id: 3, result: { targetId: "CREATED-2" } });
    assert.deepEqual(byId.get(4), { id: 4, result: {} });
    assert.deepEqual(byId.get(5), {
      id: 5,
      result: { result: { type: "string", value: "ok-from-upstream" } },
    });

    const forwarded = upstream.record.wsMessages.slice(beforeWs);
    // Only Target.createTarget (rewritten) and Runtime.evaluate should have reached upstream
    assert.equal(forwarded.length, 2);
    assert.equal(forwarded[0].msg.method, "Target.createTarget");
    assert.deepEqual(forwarded[0].msg.params, {
      url: "https://example.net",
      background: true,
    });
    assert.equal(forwarded[1].msg.method, "Runtime.evaluate");

    const newLogs = logs.slice(beforeLogs);
    assert.ok(newLogs.some((l) => l.includes("SWALLOWED Page.bringToFront")));
    assert.ok(newLogs.some((l) => l.includes("SWALLOWED Target.activateTarget")));
    assert.ok(newLogs.some((l) => l.includes("REWROTE Target.createTarget")));
    assert.ok(newLogs.some((l) => l.includes("SWALLOWED Browser.setWindowBounds")));
  });

  await test("WS service_worker target (1Password) passes Runtime.evaluate through proxy", async () => {
    const responses = await wsExchange(
      `ws://127.0.0.1:${proxy.port}/devtools/page/SW-1PASS`,
      [{ id: 1, method: "Runtime.evaluate", params: { expression: "self.location.href" } }],
      1,
    );
    assert.deepEqual(responses[0], {
      id: 1,
      result: { result: { type: "string", value: "ok-from-upstream" } },
    });
  });

  await test("POST /_proxy/raise escape hatch calls upstream activateTarget + bringToFront and logs", async () => {
    const beforeWs = upstream.record.wsMessages.length;
    const beforeLogs = logs.length;
    const res = await fetch(`${base}/_proxy/raise`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        targetId: "PAGE-EXISTING",
        reason: "2FA prompt",
      }),
    });
    assert.equal(res.status, 200);
    const body = (await res.json()) as Record<string, unknown>;
    assert.equal(body.ok, true);
    assert.equal(body.targetId, "PAGE-EXISTING");

    const sent = upstream.record.wsMessages.slice(beforeWs);
    assert.ok(
      sent.some(
        (m) =>
          m.msg.method === "Target.activateTarget" &&
          (m.msg.params as Record<string, unknown>)?.targetId === "PAGE-EXISTING",
      ),
    );
    assert.ok(
      sent.some(
        (m) =>
          m.path === "/devtools/page/PAGE-EXISTING" &&
          m.msg.method === "Page.bringToFront",
      ),
    );
    assert.ok(
      logs.slice(beforeLogs).some((l) => l.includes("RAISE (escape hatch)") && l.includes("2FA prompt")),
    );
  });

  await test("GET /_proxy/health reports accurate counters", async () => {
    const health = (await (await fetch(`${base}/_proxy/health`)).json()) as Record<
      string,
      unknown
    >;
    assert.equal(health.ok, true);
    assert.equal(health.upstreamPort, upstream.port);
    assert.equal(health.swallowedCount, 4); // 1 /json/activate + 3 WS swallows
    assert.equal(health.rewrittenCount, 2); // 1 /json/new + 1 WS createTarget
    assert.equal(health.raiseCount, 1);
  });

  await test("HTTP trailing-slash /json/version/, /json/list/, /json/new/ (Playwright connectOverCDP)", async () => {
    const ver = (await (await fetch(`${base}/json/version/`)).json()) as Record<
      string,
      string
    >;
    assert.equal(
      ver.webSocketDebuggerUrl,
      `ws://127.0.0.1:${proxy.port}/devtools/browser/mock-browser`,
    );

    const list = (await (await fetch(`${base}/json/list/`)).json()) as Array<
      Record<string, string>
    >;
    assert.ok(list.length >= 2);
    assert.equal(
      list[0].webSocketDebuggerUrl,
      `ws://127.0.0.1:${proxy.port}/devtools/page/PAGE-EXISTING`,
    );

    const res = await fetch(`${base}/json/new/?https://example.org/slash`, {
      method: "PUT",
    });
    assert.equal(res.status, 200);
    const created = (await res.json()) as Record<string, string>;
    assert.equal(created.url, "https://example.org/slash");
    assert.equal(
      created.webSocketDebuggerUrl,
      `ws://127.0.0.1:${proxy.port}/devtools/page/${created.id}`,
    );
  });

  await test("HTTP GET /json/new is rejected with 405 (CSRF defence)", async () => {
    const res = await fetch(`${base}/json/new?https://example.org/csrf`);
    assert.equal(res.status, 405);
  });

  await test("HTTP rejects non-loopback Host header with 403 (DNS rebinding defence)", async () => {
    const res = await fetch(`${base}/json/version`, {
      headers: { host: "evil.example:9222" },
    });
    assert.equal(res.status, 403);
  });

  await test("WebSocket upgrade carrying Origin header is rejected with 403", async () => {
    const res = await fetch(`${base}/devtools/browser/mock-browser`, {
      headers: {
        connection: "Upgrade",
        upgrade: "websocket",
        "sec-websocket-key": "dGhlIHNhbXBsZSBub25jZQ==",
        "sec-websocket-version": "13",
        origin: "https://evil.example",
      },
    });
    assert.equal(res.status, 403);
  });

  await test("POST /_proxy/raise rejects non-JSON form POST with 415 (CSRF defence)", async () => {
    const res = await fetch(
      `${base}/_proxy/raise?url=https://evil.example&open=true`,
      {
        method: "POST",
        headers: { "content-type": "application/x-www-form-urlencoded" },
        body: "url=https://evil.example",
      },
    );
    assert.equal(res.status, 415);
  });

  await test("HTTP returns 502 cleanly when upstream is unreachable", async () => {
    const deadProxy = startProxy({
      listenHost: "127.0.0.1",
      listenPort: 0,
      upstreamHost: "127.0.0.1",
      upstreamPort: 1, // unreachable
      log: () => {},
    });
    try {
      const res = await fetch(`http://127.0.0.1:${deadProxy.port}/json/version`);
      assert.equal(res.status, 502);
    } finally {
      deadProxy.stop();
    }
  });
} finally {
  proxy.stop();
  upstream.stop();
}

console.log(`\n${passed}/${passed + failed} PASS`);
if (failed > 0) {
  process.exit(1);
}
