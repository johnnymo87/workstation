// Escape-hatch CLI for cdp-focus-proxy: deliberately bring a Chrome-Agent tab
// forward when the human must act (sign-in, 2FA, CAPTCHA, visual approval).
//
// Works on macOS, cloudbox, and devbox (reaches the Mac proxy over the
// existing 127.0.0.1:9222 forward).
//
// Usage:
//   raise-agent-tab                          # raise the first open page tab
//   raise-agent-tab <targetId>               # raise a specific target id
//   raise-agent-tab --url <substring>        # raise a tab whose URL matches
//   raise-agent-tab --url <full-url> --open  # open and raise if not already open
//   raise-agent-tab --reason "2FA prompt"    # logged by cdp-focus-proxy
//   raise-agent-tab --list                   # list open page targets

const USAGE = `Usage: raise-agent-tab [targetId] [options]

Deliberately bring a Chrome-Agent tab to the front via cdp-focus-proxy's
escape hatch (POST /_proxy/raise on 127.0.0.1:9222).

Options:
  --target <id>      Specific CDP targetId to raise
  --url <substring>  Match an open page target whose URL contains <substring>
  --open             With --url, open a foreground tab if no match exists
  --reason <text>    Reason recorded in cdp-focus-proxy logs
  --port <port>      Proxy port (default: $CDP_PROXY_PORT or 9222)
  --list             List open page targets and exit
  -h, --help         Show this help
`;

function parseArgs(argv: string[]) {
  let targetId: string | undefined;
  let url: string | undefined;
  let open = false;
  let reason: string | undefined;
  let port = Number(process.env.CDP_PROXY_PORT || "9222");
  let list = false;

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "-h" || arg === "--help") {
      console.log(USAGE);
      process.exit(0);
    } else if (arg === "--list") {
      list = true;
    } else if (arg === "--open") {
      open = true;
    } else if (arg === "--target") {
      targetId = argv[++i];
    } else if (arg === "--url") {
      url = argv[++i];
    } else if (arg === "--reason") {
      reason = argv[++i];
    } else if (arg === "--port") {
      port = Number(argv[++i]);
    } else if (!arg.startsWith("-") && !targetId) {
      targetId = arg;
    } else {
      console.error(`Unknown argument: ${arg}\n\n${USAGE}`);
      process.exit(2);
    }
  }

  if (!Number.isInteger(port) || port <= 0 || port > 65535) {
    console.error(`Invalid port: ${port}`);
    process.exit(2);
  }

  return { targetId, url, open, reason, port, list };
}

const args = parseArgs(process.argv.slice(2));
const base = `http://127.0.0.1:${args.port}`;

if (args.list) {
  const res = await fetch(`${base}/json/list`);
  if (!res.ok) {
    console.error(`Failed to list targets: HTTP ${res.status}`);
    process.exit(1);
  }
  const targets = (await res.json()) as Array<{
    id: string;
    type?: string;
    title?: string;
    url?: string;
  }>;
  for (const t of targets) {
    if (t.type !== "page") continue;
    console.log(`${t.id}\t${t.title ?? ""}\t${t.url ?? ""}`);
  }
  process.exit(0);
}

const payload: Record<string, unknown> = {};
if (args.targetId) payload.targetId = args.targetId;
if (args.url) payload.url = args.url;
if (args.open) payload.open = true;
if (args.reason) payload.reason = args.reason;

const res = await fetch(`${base}/_proxy/raise`, {
  method: "POST",
  headers: { "content-type": "application/json" },
  body: JSON.stringify(payload),
});

const body = (await res.json().catch(() => ({}))) as {
  ok?: boolean;
  targetId?: string;
  title?: string;
  url?: string;
  error?: string;
};

if (!res.ok || !body.ok) {
  console.error(
    `raise-agent-tab failed (HTTP ${res.status}): ${body.error ?? "unknown error"}`,
  );
  process.exit(1);
}

console.log(`raised ${body.targetId} (${body.title || body.url || "untitled"})`);
