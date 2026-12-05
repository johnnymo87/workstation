// Pure CDP message filtering and HTTP JSON URL rewriting for cdp-focus-proxy.
// Zero external dependencies; runs under Bun.

export interface CdpMessage {
  id?: number;
  method?: string;
  params?: Record<string, unknown>;
  sessionId?: string;
  [key: string]: unknown;
}

export type FilterResult =
  | {
      action: "forward";
      payload: string;
      rewritten: boolean;
      reason?: string;
    }
  | {
      action: "swallow";
      responses: string[];
      reason: string;
    };

const FOCUS_STEALING_WINDOW_STATES = new Set([
  "normal",
  "maximized",
  "fullscreen",
]);

export function syntheticOk(
  msg: Pick<CdpMessage, "id" | "sessionId">,
  result: Record<string, unknown> = {},
): string | null {
  if (msg.id === undefined) return null;
  const resp: Record<string, unknown> = { id: msg.id, result };
  if (msg.sessionId !== undefined) {
    resp.sessionId = msg.sessionId;
  }
  return JSON.stringify(resp);
}

/**
 * Inspect a single client -> Chrome CDP JSON message.
 * - Swallows Page.bringToFront and Target.activateTarget (returning synthetic ok).
 * - Rewrites Target.createTarget to force background: true and strip newWindow.
 * - Neutralises Browser.setWindowBounds windowState in {normal, maximized, fullscreen}.
 * - Unwraps deprecated Target.sendMessageToTarget and applies the same rules inside.
 */
export function filterCdpMessage(raw: string): FilterResult {
  let msg: unknown;
  try {
    msg = JSON.parse(raw);
  } catch {
    return { action: "forward", payload: raw, rewritten: false };
  }

  if (typeof msg !== "object" || msg === null || Array.isArray(msg)) {
    return { action: "forward", payload: raw, rewritten: false };
  }

  const cdp = msg as CdpMessage;
  if (typeof cdp.method !== "string") {
    return { action: "forward", payload: raw, rewritten: false };
  }

  if (cdp.method === "Page.bringToFront") {
    const resp = syntheticOk(cdp);
    return {
      action: "swallow",
      responses: resp ? [resp] : [],
      reason: `Page.bringToFront${cdp.sessionId ? ` (sessionId=${cdp.sessionId})` : ""}`,
    };
  }

  if (cdp.method === "Target.activateTarget") {
    const resp = syntheticOk(cdp);
    const targetId =
      typeof cdp.params?.targetId === "string" ? cdp.params.targetId : "";
    return {
      action: "swallow",
      responses: resp ? [resp] : [],
      reason: `Target.activateTarget${targetId ? ` (targetId=${targetId})` : ""}`,
    };
  }

  if (cdp.method === "Target.createTarget") {
    const origParams =
      cdp.params && typeof cdp.params === "object" && !Array.isArray(cdp.params)
        ? cdp.params
        : {};
    const changes: string[] = [];
    const nextParams: Record<string, unknown> = { ...origParams };

    if (nextParams.background !== true) {
      nextParams.background = true;
      changes.push("forced background=true");
    }
    if ("newWindow" in nextParams && nextParams.newWindow !== false) {
      delete nextParams.newWindow;
      changes.push("stripped newWindow");
    }

    if (changes.length === 0) {
      return { action: "forward", payload: raw, rewritten: false };
    }

    const url = typeof nextParams.url === "string" ? nextParams.url : "";
    const rewrittenMsg = { ...cdp, params: nextParams };
    return {
      action: "forward",
      payload: JSON.stringify(rewrittenMsg),
      rewritten: true,
      reason: `Target.createTarget (${changes.join(", ")}${url ? `, url=${url.slice(0, 80)}` : ""})`,
    };
  }

  if (cdp.method === "Browser.setWindowBounds") {
    const origParams =
      cdp.params && typeof cdp.params === "object" && !Array.isArray(cdp.params)
        ? cdp.params
        : null;
    const origBounds =
      origParams?.bounds &&
      typeof origParams.bounds === "object" &&
      !Array.isArray(origParams.bounds)
        ? (origParams.bounds as Record<string, unknown>)
        : null;

    if (
      origBounds &&
      typeof origBounds.windowState === "string" &&
      FOCUS_STEALING_WINDOW_STATES.has(origBounds.windowState)
    ) {
      const state = origBounds.windowState;
      const nextBounds: Record<string, unknown> = { ...origBounds };
      delete nextBounds.windowState;

      if (Object.keys(nextBounds).length === 0) {
        const resp = syntheticOk(cdp);
        return {
          action: "swallow",
          responses: resp ? [resp] : [],
          reason: `Browser.setWindowBounds (windowState=${state})`,
        };
      }

      const nextMsg = {
        ...cdp,
        params: { ...origParams, bounds: nextBounds },
      };
      return {
        action: "forward",
        payload: JSON.stringify(nextMsg),
        rewritten: true,
        reason: `Browser.setWindowBounds (stripped windowState=${state})`,
      };
    }

    return { action: "forward", payload: raw, rewritten: false };
  }

  // Deprecated flat-less nesting: Target.sendMessageToTarget wraps a JSON string.
  if (
    cdp.method === "Target.sendMessageToTarget" &&
    typeof cdp.params?.message === "string"
  ) {
    const inner = filterCdpMessage(cdp.params.message);
    if (inner.action === "swallow") {
      const responses: string[] = [];
      const outerOk = syntheticOk(cdp);
      if (outerOk) responses.push(outerOk);

      for (const innerResp of inner.responses) {
        const eventParams: Record<string, unknown> = { message: innerResp };
        if (typeof cdp.params.sessionId === "string") {
          eventParams.sessionId = cdp.params.sessionId;
        }
        if (typeof cdp.params.targetId === "string") {
          eventParams.targetId = cdp.params.targetId;
        }
        responses.push(
          JSON.stringify({
            method: "Target.receivedMessageFromTarget",
            params: eventParams,
          }),
        );
      }

      return {
        action: "swallow",
        responses,
        reason: `Target.sendMessageToTarget -> ${inner.reason}`,
      };
    }

    if (inner.rewritten) {
      const nextMsg = {
        ...cdp,
        params: { ...cdp.params, message: inner.payload },
      };
      return {
        action: "forward",
        payload: JSON.stringify(nextMsg),
        rewritten: true,
        reason: `Target.sendMessageToTarget -> ${inner.reason}`,
      };
    }
  }

  return { action: "forward", payload: raw, rewritten: false };
}

function escapeRegex(s: string): string {
  return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function rewriteTargetObject(
  obj: Record<string, unknown>,
  upstreamPattern: RegExp,
  proxyHost: string,
): Record<string, unknown> {
  let changed = false;
  const out: Record<string, unknown> = { ...obj };

  if (typeof out.webSocketDebuggerUrl === "string") {
    const next = out.webSocketDebuggerUrl.replace(
      upstreamPattern,
      `$1${proxyHost}`,
    );
    if (next !== out.webSocketDebuggerUrl) {
      out.webSocketDebuggerUrl = next;
      changed = true;
    }
  }

  if (typeof out.devtoolsFrontendUrl === "string") {
    const next = out.devtoolsFrontendUrl.replace(
      upstreamPattern,
      `$1${proxyHost}`,
    );
    if (next !== out.devtoolsFrontendUrl) {
      out.devtoolsFrontendUrl = next;
      changed = true;
    }
  }

  return changed ? out : obj;
}

/**
 * Rewrite webSocketDebuggerUrl and devtoolsFrontendUrl in Chrome /json* payloads
 * so clients stay on the proxy host:port instead of jumping to upstream.
 */
export function rewriteJsonPayload(
  data: unknown,
  upstreamHost: string,
  upstreamPort: number,
  proxyHost: string,
): unknown {
  const hosts = Array.from(new Set([upstreamHost, "127.0.0.1", "localhost"]));
  const hostAlt = hosts.map(escapeRegex).join("|");
  // Matches ws://127.0.0.1:9224, wss://127.0.0.1:9224, ws=127.0.0.1:9224, wss=127.0.0.1:9224
  const pattern = new RegExp(
    `(wss?:\\/\\/|wss?=)(?:${hostAlt}):${upstreamPort}(?=[\\/"'&?]|$)`,
    "g",
  );

  if (Array.isArray(data)) {
    return data.map((item) =>
      item && typeof item === "object" && !Array.isArray(item)
        ? rewriteTargetObject(
            item as Record<string, unknown>,
            pattern,
            proxyHost,
          )
        : item,
    );
  }

  if (data && typeof data === "object") {
    return rewriteTargetObject(
      data as Record<string, unknown>,
      pattern,
      proxyHost,
    );
  }

  return data;
}

/**
 * Chrome's /json/new?<url> treats everything after '?' as the target URL.
 */
export function parseJsonNewUrl(search: string): string {
  const stripped = search.startsWith("?") ? search.slice(1) : search;
  return stripped.length > 0 ? stripped : "about:blank";
}

/**
 * Validate Host header against loopback-only addresses (DNS rebinding defence,
 * matching Chrome DevTools' own Host check).
 */
export function isAllowedLoopbackHost(hostHeader: string | null): boolean {
  if (!hostHeader) return false;
  return /^(?:127\.0\.0\.1|localhost|\[::1\])(?::\d+)?$/i.test(hostHeader);
}

/**
 * Resolve the host:port to advertise in rewritten webSocketDebuggerUrl values.
 * Only trusts loopback Host headers with an explicit port; falls back to the
 * proxy's listen address.
 */
export function resolveProxyHost(
  reqHostHeader: string | null,
  listenHost: string,
  listenPort: number,
): string {
  if (
    reqHostHeader &&
    /^(?:127\.0\.0\.1|localhost|\[::1\]):\d+$/i.test(reqHostHeader)
  ) {
    return reqHostHeader;
  }
  return `${listenHost}:${listenPort}`;
}

export type JsonRoute =
  | { kind: "list" }
  | { kind: "version" }
  | { kind: "new" }
  | { kind: "activate"; targetId: string }
  | { kind: "passthrough" };

/**
 * Parse /json* paths the same way Chrome's DevTools HTTP handler does:
 * strip leading "/json", take the first non-empty path segment as the command,
 * so trailing slashes (/json/version/, /json/list/, /json/new/) route
 * identically to Chrome instead of falling through to unfiltered pass-through.
 */
export function parseJsonRoute(pathname: string): JsonRoute {
  if (pathname === "/json" || pathname === "/json/") {
    return { kind: "list" };
  }
  if (!pathname.startsWith("/json/")) {
    return { kind: "passthrough" };
  }
  const rest = pathname.slice("/json/".length);
  const slashIdx = rest.indexOf("/");
  const cmd = slashIdx === -1 ? rest : rest.slice(0, slashIdx);
  const tail = slashIdx === -1 ? "" : rest.slice(slashIdx + 1);

  switch (cmd) {
    case "":
    case "list":
      return { kind: "list" };
    case "version":
      return { kind: "version" };
    case "new":
      return { kind: "new" };
    case "activate":
      return { kind: "activate", targetId: tail };
    default:
      return { kind: "passthrough" };
  }
}

/**
 * WebSocket close() rejects reserved status codes (1004, 1005, 1006, 1015, etc.).
 * Preserve valid RFC 6455 close codes and drop reserved/unsendable ones.
 */
export function sanitizeCloseCode(code: number | undefined): number | undefined {
  if (code === undefined) return undefined;
  if (
    code === 1000 ||
    code === 1001 ||
    code === 1002 ||
    code === 1003 ||
    (code >= 1007 && code <= 1011) ||
    (code >= 3000 && code <= 4999)
  ) {
    return code;
  }
  return undefined;
}
