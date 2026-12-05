// CDP focus-filtering proxy for Chrome-Agent.
//
// Listens on 127.0.0.1:9222 (default) and forwards to Chrome-Agent's raw CDP
// port on 127.0.0.1:9224 (default), preventing accidental focus stealing:
//   - Target.createTarget: forces background: true, strips newWindow
//   - Page.bringToFront / Target.activateTarget: no-op success
//   - Browser.setWindowBounds: strips windowState normal/maximized/fullscreen
//   - /json/new: rewritten to background Target.createTarget
//   - /json/activate*: no-op 200 "Target activated"
//   - /json, /json/list, /json/version: rewrites webSocketDebuggerUrl & devtoolsFrontendUrl
//   - POST /_proxy/raise: explicit escape hatch to bring a tab forward when the human must act

import type { Server, ServerWebSocket } from "bun";
import {
  filterCdpMessage,
  isAllowedLoopbackHost,
  parseJsonNewUrl,
  parseJsonRoute,
  resolveProxyHost,
  rewriteJsonPayload,
  sanitizeCloseCode,
} from "./filter.ts";

export interface ProxyOptions {
  listenHost?: string;
  listenPort?: number;
  upstreamHost?: string;
  upstreamPort?: number;
  log?: (line: string) => void;
}

export interface ProxyStats {
  swallowedCount: number;
  rewrittenCount: number;
  raiseCount: number;
}

export interface RunningProxy {
  server: Server<WsSessionData>;
  host: string;
  port: number;
  stats: ProxyStats;
  stop: () => void;
}

interface WsSessionData {
  path: string;
  upstream: WebSocket | null;
  pending: Array<string | Uint8Array>;
  closed: boolean;
}

interface CdpTargetInfo {
  id: string;
  type?: string;
  title?: string;
  url?: string;
  webSocketDebuggerUrl?: string;
  devtoolsFrontendUrl?: string;
  [key: string]: unknown;
}

function nowIso(): string {
  return new Date().toISOString();
}

function sendUpstreamCdp(
  wsUrl: string,
  calls: Array<{ method: string; params?: Record<string, unknown> }>,
  timeoutMs = 10000,
): Promise<Array<Record<string, unknown>>> {
  return new Promise((resolve, reject) => {
    const results: Array<Record<string, unknown>> = new Array(calls.length);
    let settled = false;
    let remaining = calls.length;

    if (remaining === 0) {
      resolve([]);
      return;
    }

    const ws = new WebSocket(wsUrl);
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      try {
        ws.close();
      } catch {
        // ignore
      }
      reject(new Error(`upstream CDP timeout after ${timeoutMs}ms`));
    }, timeoutMs);

    const finish = (err?: Error) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try {
        ws.close();
      } catch {
        // ignore
      }
      if (err) reject(err);
      else resolve(results);
    };

    ws.addEventListener("open", () => {
      for (let i = 0; i < calls.length; i++) {
        ws.send(
          JSON.stringify({
            id: i + 1,
            method: calls[i].method,
            params: calls[i].params ?? {},
          }),
        );
      }
    });

    ws.addEventListener("message", (ev) => {
      if (typeof ev.data !== "string") return;
      let parsed: Record<string, unknown>;
      try {
        parsed = JSON.parse(ev.data) as Record<string, unknown>;
      } catch {
        return;
      }
      if (typeof parsed.id !== "number") return;
      const idx = parsed.id - 1;
      if (idx < 0 || idx >= calls.length) return;
      if (parsed.error) {
        finish(
          new Error(
            `CDP ${calls[idx].method} failed: ${JSON.stringify(parsed.error)}`,
          ),
        );
        return;
      }
      results[idx] = (parsed.result as Record<string, unknown>) ?? {};
      remaining -= 1;
      if (remaining === 0) finish();
    });

    ws.addEventListener("error", () => {
      finish(new Error(`upstream WebSocket error connecting to ${wsUrl}`));
    });

    ws.addEventListener("close", () => {
      if (!settled) {
        finish(new Error(`upstream WebSocket closed before responses arrived`));
      }
    });
  });
}

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json; charset=utf-8" },
  });
}

export function startProxy(options: ProxyOptions = {}): RunningProxy {
  const listenHost = options.listenHost ?? "127.0.0.1";
  const listenPort = options.listenPort ?? 9222;
  const upstreamHost = options.upstreamHost ?? "127.0.0.1";
  const upstreamPort = options.upstreamPort ?? 9224;
  const upstreamBase = `http://${upstreamHost}:${upstreamPort}`;
  const log = options.log ?? ((line: string) => console.error(line));

  const stats: ProxyStats = {
    swallowedCount: 0,
    rewrittenCount: 0,
    raiseCount: 0,
  };

  async function fetchUpstreamJson<T>(path: string): Promise<T> {
    const res = await fetch(`${upstreamBase}${path}`, {
      headers: { host: `${upstreamHost}:${upstreamPort}` },
    });
    if (!res.ok) {
      throw new Error(`upstream ${path} returned HTTP ${res.status}`);
    }
    return (await res.json()) as T;
  }

  async function handleJsonNew(
    req: Request,
    url: URL,
    proxyHost: string,
  ): Promise<Response> {
    const targetUrl = parseJsonNewUrl(url.search);
    const version = await fetchUpstreamJson<{ webSocketDebuggerUrl?: string }>(
      "/json/version",
    );
    if (!version.webSocketDebuggerUrl) {
      return jsonResponse(
        { error: "upstream /json/version missing webSocketDebuggerUrl" },
        502,
      );
    }

    const [created] = await sendUpstreamCdp(version.webSocketDebuggerUrl, [
      {
        method: "Target.createTarget",
        params: { url: targetUrl, background: true },
      },
    ]);
    const targetId =
      typeof created.targetId === "string" ? created.targetId : "";

    stats.rewrittenCount += 1;
    log(
      `[cdp-focus-proxy] ${nowIso()} REWROTE HTTP ${req.method} /json/new -> background Target.createTarget (targetId=${targetId}, url=${targetUrl.slice(0, 80)})`,
    );

    // Find the full target metadata in /json/list so callers get the exact
    // Chrome /json/new response shape.
    let found: CdpTargetInfo | undefined;
    for (let attempt = 0; attempt < 2 && !found && targetId; attempt++) {
      if (attempt > 0) await Bun.sleep(50);
      try {
        const list = await fetchUpstreamJson<CdpTargetInfo[]>("/json/list");
        found = list.find((t) => t.id === targetId);
      } catch {
        // fall through to synthesized object
      }
    }

    if (found) {
      const rewritten = rewriteJsonPayload(
        found,
        upstreamHost,
        upstreamPort,
        proxyHost,
      );
      return jsonResponse(rewritten, 200);
    }

    return jsonResponse(
      {
        description: "",
        devtoolsFrontendUrl: `/devtools/inspector.html?ws=${proxyHost}/devtools/page/${targetId}`,
        id: targetId,
        title: "",
        type: "page",
        url: targetUrl,
        webSocketDebuggerUrl: `ws://${proxyHost}/devtools/page/${targetId}`,
      },
      200,
    );
  }

  async function handleRaise(req: Request): Promise<Response> {
    // Require application/json and ignore query params so cross-site HTML forms
    // cannot trigger the escape hatch (browsers require CORS preflight for
    // application/json POSTs).
    const contentType = req.headers.get("content-type") ?? "";
    if (!contentType.toLowerCase().includes("application/json")) {
      return jsonResponse(
        { ok: false, error: "Content-Type must be application/json" },
        415,
      );
    }

    let body: Record<string, unknown> = {};
    try {
      const parsed = await req.json();
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
        body = parsed as Record<string, unknown>;
      } else {
        return jsonResponse({ ok: false, error: "JSON body must be an object" }, 400);
      }
    } catch {
      return jsonResponse({ ok: false, error: "invalid JSON body" }, 400);
    }

    const reqTargetId = typeof body.targetId === "string" ? body.targetId : null;
    const reqUrl = typeof body.url === "string" ? body.url : null;
    const reqOpen = body.open === true;
    const reqReason =
      typeof body.reason === "string" ? body.reason : "unspecified";

    const version = await fetchUpstreamJson<{ webSocketDebuggerUrl?: string }>(
      "/json/version",
    );
    if (!version.webSocketDebuggerUrl) {
      return jsonResponse(
        {
          ok: false,
          error: "upstream /json/version missing webSocketDebuggerUrl",
        },
        502,
      );
    }

    const list = await fetchUpstreamJson<CdpTargetInfo[]>("/json/list");
    let target: CdpTargetInfo | undefined;

    if (reqTargetId) {
      target = list.find((t) => t.id === reqTargetId);
      if (!target) {
        return jsonResponse(
          { ok: false, error: `target not found: ${reqTargetId}` },
          404,
        );
      }
    } else if (reqUrl) {
      target = list.find(
        (t) =>
          t.type === "page" &&
          typeof t.url === "string" &&
          t.url.includes(reqUrl),
      );
      if (!target && reqOpen) {
        const [created] = await sendUpstreamCdp(version.webSocketDebuggerUrl, [
          {
            method: "Target.createTarget",
            params: { url: reqUrl, background: false },
          },
        ]);
        const newId =
          typeof created.targetId === "string" ? created.targetId : "";
        target = {
          id: newId,
          type: "page",
          url: reqUrl,
          title: "",
          webSocketDebuggerUrl: `ws://${upstreamHost}:${upstreamPort}/devtools/page/${newId}`,
        };
      }
      if (!target) {
        return jsonResponse(
          { ok: false, error: `no page target matching url: ${reqUrl}` },
          404,
        );
      }
    } else {
      target = list.find((t) => t.type === "page");
      if (!target) {
        return jsonResponse(
          { ok: false, error: "no open page targets to raise" },
          404,
        );
      }
    }

    await sendUpstreamCdp(version.webSocketDebuggerUrl, [
      { method: "Target.activateTarget", params: { targetId: target.id } },
    ]);

    if (target.webSocketDebuggerUrl) {
      try {
        await sendUpstreamCdp(target.webSocketDebuggerUrl, [
          { method: "Page.bringToFront" },
        ]);
      } catch (err) {
        log(
          `[cdp-focus-proxy] ${nowIso()} WARN raise Page.bringToFront failed for ${target.id}: ${err instanceof Error ? err.message : String(err)}`,
        );
      }
    }

    stats.raiseCount += 1;
    log(
      `[cdp-focus-proxy] ${nowIso()} RAISE (escape hatch): targetId=${target.id} url=${(target.url ?? "").slice(0, 80)} reason=${reqReason}`,
    );

    return jsonResponse({
      ok: true,
      targetId: target.id,
      url: target.url ?? "",
      title: target.title ?? "",
    });
  }

  async function forwardHttp(req: Request, url: URL): Promise<Response> {
    const upstreamUrl = `${upstreamBase}${url.pathname}${url.search}`;
    const headers = new Headers(req.headers);
    headers.set("host", `${upstreamHost}:${upstreamPort}`);
    headers.delete("connection");

    const init: RequestInit = {
      method: req.method,
      headers,
    };
    if (req.method !== "GET" && req.method !== "HEAD") {
      init.body = await req.arrayBuffer();
    }

    const up = await fetch(upstreamUrl, init);
    const respHeaders = new Headers(up.headers);
    respHeaders.delete("content-encoding");
    respHeaders.delete("content-length");
    respHeaders.delete("transfer-encoding");
    return new Response(up.body, {
      status: up.status,
      statusText: up.statusText,
      headers: respHeaders,
    });
  }

  function sendToClientOrClose(
    ws: ServerWebSocket<WsSessionData>,
    payload: string | Uint8Array,
  ): void {
    if (ws.data.closed) return;
    const status = ws.send(payload);
    if (status === 0) {
      log(
        `[cdp-focus-proxy] ${nowIso()} ERROR dropped WS frame (backpressure limit exceeded) on ${ws.data.path}; closing`,
      );
      ws.data.closed = true;
      ws.close(1011, "backpressure limit exceeded");
      const upstream = ws.data.upstream;
      if (
        upstream &&
        (upstream.readyState === WebSocket.OPEN ||
          upstream.readyState === WebSocket.CONNECTING)
      ) {
        upstream.close(1011, "client backpressure");
      }
    }
  }

  const server = Bun.serve<WsSessionData>({
    hostname: listenHost,
    port: listenPort,

    async fetch(req, srv) {
      const url = new URL(req.url);

      // Preserve Chrome DevTools' DNS-rebinding defence: only loopback Host
      // headers are accepted.
      const reqHost = req.headers.get("host");
      if (!isAllowedLoopbackHost(reqHost)) {
        log(
          `[cdp-focus-proxy] ${nowIso()} REJECTED non-loopback Host header: ${reqHost ?? "<missing>"}`,
        );
        return new Response("Forbidden: Host must be a loopback address", {
          status: 403,
        });
      }

      // WebSocket upgrade for /devtools/* (or any WS path)
      if (req.headers.get("upgrade")?.toLowerCase() === "websocket") {
        // Preserve Chrome 111+'s Origin defence: reject browser-initiated
        // WebSocket upgrades carrying an Origin header.
        const origin = req.headers.get("origin");
        if (origin !== null) {
          log(
            `[cdp-focus-proxy] ${nowIso()} REJECTED WebSocket upgrade with Origin: ${origin}`,
          );
          return new Response("Forbidden: WebSocket Origin not allowed", {
            status: 403,
          });
        }

        const ok = srv.upgrade(req, {
          data: {
            path: `${url.pathname}${url.search}`,
            upstream: null,
            pending: [],
            closed: false,
          },
        });
        if (ok) return undefined;
        return new Response("WebSocket upgrade failed", { status: 400 });
      }

      const actualPort = srv.port ?? listenPort;
      const proxyHost = resolveProxyHost(reqHost, listenHost, actualPort);

      // Proxy health endpoint
      if (url.pathname === "/_proxy/health" && req.method === "GET") {
        return jsonResponse({
          ok: true,
          listenHost,
          listenPort: actualPort,
          upstreamHost,
          upstreamPort,
          ...stats,
        });
      }

      // Explicit escape hatch to bring a tab forward when the human must act
      if (url.pathname === "/_proxy/raise") {
        if (req.method !== "POST") {
          return jsonResponse({ ok: false, error: "Method Not Allowed" }, 405);
        }
        try {
          return await handleRaise(req);
        } catch (err) {
          return jsonResponse(
            {
              ok: false,
              error: err instanceof Error ? err.message : String(err),
            },
            502,
          );
        }
      }

      // Parse /json* routes the same way Chrome does (first segment after /json/)
      // so trailing slashes (/json/version/, /json/list/, /json/new/) never slip
      // through to raw pass-through.
      const jsonRoute = parseJsonRoute(url.pathname);

      if (jsonRoute.kind === "activate") {
        stats.swallowedCount += 1;
        log(
          `[cdp-focus-proxy] ${nowIso()} SWALLOWED HTTP ${req.method} ${url.pathname}`,
        );
        return new Response("Target activated", {
          status: 200,
          headers: { "content-type": "text/plain; charset=utf-8" },
        });
      }

      if (jsonRoute.kind === "new") {
        // Preserve Chrome's CSRF defence: /json/new requires PUT.
        if (req.method !== "PUT") {
          return new Response("Using unsafe HTTP verb to invoke /json/new. This action supports only PUT verb.", {
            status: 405,
            headers: { allow: "PUT", "content-type": "text/plain; charset=utf-8" },
          });
        }
        try {
          return await handleJsonNew(req, url, proxyHost);
        } catch (err) {
          return jsonResponse(
            {
              error: `upstream unavailable: ${err instanceof Error ? err.message : String(err)}`,
            },
            502,
          );
        }
      }

      if (jsonRoute.kind === "list" || jsonRoute.kind === "version") {
        try {
          const up = await fetch(`${upstreamBase}${url.pathname}${url.search}`, {
            method: req.method,
            headers: { host: `${upstreamHost}:${upstreamPort}` },
          });
          if (!up.ok) {
            return new Response(await up.text(), {
              status: up.status,
              headers: {
                "content-type":
                  up.headers.get("content-type") ?? "text/plain; charset=utf-8",
              },
            });
          }
          const data = await up.json();
          const rewritten = rewriteJsonPayload(
            data,
            upstreamHost,
            upstreamPort,
            proxyHost,
          );
          return jsonResponse(rewritten, 200);
        } catch (err) {
          return jsonResponse(
            {
              error: `upstream unavailable: ${err instanceof Error ? err.message : String(err)}`,
            },
            502,
          );
        }
      }

      // Pass everything else through (/json/close/*, /json/protocol, etc.)
      try {
        return await forwardHttp(req, url);
      } catch (err) {
        return jsonResponse(
          {
            error: `upstream unavailable: ${err instanceof Error ? err.message : String(err)}`,
          },
          502,
        );
      }
    },

    websocket: {
      // CDP screenshots / DOM dumps can exceed Bun's 16 MB default.
      // Match backpressureLimit to maxPayloadLength and close loudly on overflow
      // instead of silently dropping frames when a remote client reads slowly.
      maxPayloadLength: 256 * 1024 * 1024,
      backpressureLimit: 256 * 1024 * 1024,
      closeOnBackpressureLimit: true,

      open(ws: ServerWebSocket<WsSessionData>) {
        const upstreamUrl = `ws://${upstreamHost}:${upstreamPort}${ws.data.path}`;
        const upstream = new WebSocket(upstreamUrl);
        ws.data.upstream = upstream;

        upstream.addEventListener("open", () => {
          if (ws.data.closed) {
            upstream.close();
            return;
          }
          for (const queued of ws.data.pending) {
            upstream.send(queued);
          }
          ws.data.pending.length = 0;
        });

        upstream.addEventListener("message", (ev) => {
          if (ws.data.closed) return;
          if (typeof ev.data === "string") {
            sendToClientOrClose(ws, ev.data);
          } else if (ev.data instanceof ArrayBuffer) {
            sendToClientOrClose(ws, new Uint8Array(ev.data));
          } else if (ArrayBuffer.isView(ev.data)) {
            sendToClientOrClose(
              ws,
              new Uint8Array(
                ev.data.buffer,
                ev.data.byteOffset,
                ev.data.byteLength,
              ),
            );
          }
        });

        upstream.addEventListener("close", (ev) => {
          if (ws.data.closed) return;
          ws.data.closed = true;
          const code = sanitizeCloseCode(ev.code);
          if (code !== undefined) ws.close(code, ev.reason);
          else ws.close();
        });

        upstream.addEventListener("error", () => {
          if (ws.data.closed) return;
          log(
            `[cdp-focus-proxy] ${nowIso()} WARN upstream WebSocket error on ${ws.data.path}`,
          );
          ws.data.closed = true;
          ws.close(1011, "upstream error");
        });
      },

      message(ws: ServerWebSocket<WsSessionData>, message: string | Buffer) {
        if (ws.data.closed) return;

        let toForward: string | Uint8Array;
        if (typeof message === "string") {
          const result = filterCdpMessage(message);
          if (result.action === "swallow") {
            stats.swallowedCount += 1;
            log(
              `[cdp-focus-proxy] ${nowIso()} SWALLOWED ${result.reason}`,
            );
            for (const resp of result.responses) {
              sendToClientOrClose(ws, resp);
            }
            return;
          }
          if (result.rewritten) {
            stats.rewrittenCount += 1;
            log(
              `[cdp-focus-proxy] ${nowIso()} REWROTE ${result.reason}`,
            );
          }
          toForward = result.payload;
        } else {
          toForward = new Uint8Array(message);
        }

        const upstream = ws.data.upstream;
        if (upstream && upstream.readyState === WebSocket.OPEN) {
          upstream.send(toForward);
        } else {
          ws.data.pending.push(toForward);
        }
      },

      close(ws: ServerWebSocket<WsSessionData>, code: number, reason: string) {
        ws.data.closed = true;
        ws.data.pending.length = 0;
        const upstream = ws.data.upstream;
        if (
          upstream &&
          (upstream.readyState === WebSocket.OPEN ||
            upstream.readyState === WebSocket.CONNECTING)
        ) {
          const safeCode = sanitizeCloseCode(code);
          if (safeCode !== undefined) upstream.close(safeCode, reason);
          else upstream.close();
        }
      },
    },
  });

  const actualPort = server.port ?? listenPort;
  log(
    `[cdp-focus-proxy] ${nowIso()} listening on http://${listenHost}:${actualPort} -> upstream http://${upstreamHost}:${upstreamPort}`,
  );

  return {
    server,
    host: listenHost,
    port: actualPort,
    stats,
    stop: () => {
      server.stop(true);
    },
  };
}

if (import.meta.main) {
  const listenHost = process.env.CDP_PROXY_LISTEN_HOST || "127.0.0.1";
  const listenPort = Number(process.env.CDP_PROXY_LISTEN_PORT || "9222");
  const upstreamHost = process.env.CDP_PROXY_UPSTREAM_HOST || "127.0.0.1";
  const upstreamPort = Number(process.env.CDP_PROXY_UPSTREAM_PORT || "9224");

  if (!Number.isInteger(listenPort) || listenPort <= 0 || listenPort > 65535) {
    console.error(`Invalid CDP_PROXY_LISTEN_PORT: ${listenPort}`);
    process.exit(2);
  }
  if (
    !Number.isInteger(upstreamPort) ||
    upstreamPort <= 0 ||
    upstreamPort > 65535
  ) {
    console.error(`Invalid CDP_PROXY_UPSTREAM_PORT: ${upstreamPort}`);
    process.exit(2);
  }

  const running = startProxy({
    listenHost,
    listenPort,
    upstreamHost,
    upstreamPort,
  });

  const shutdown = () => {
    running.stop();
    process.exit(0);
  };
  process.on("SIGTERM", shutdown);
  process.on("SIGINT", shutdown);
}
