---
name: formatting-slack-messages
description: Formats Slack mrkdwn, posts messages, uploads files via file_path, and registers reply watches through the Slack MCP (or Slack API). Use when composing or posting to a Slack channel, thread, or DM, reporting an update to people outside the session, attaching a file, image, chart, or CSV to Slack, or watching a posted thread for replies.
---

# Formatting Slack Messages

Slack uses **mrkdwn**, not CommonMark. Reaching for GitHub-flavored Markdown habits renders literal asterisks, broken links, or raw `#` headers.

## Posting workflow

```
Slack post checklist:
- [ ] 1. Draft: authorship signature, approval if first post/commitment, reader context, native mrkdwn
- [ ] 2. Verify: run the pre-send mrkdwn check; set content_type: "text/plain"
- [ ] 3. Post: slack_conversations_add_message (or slack_file_upload with staged file_path)
- [ ] 4. Watch: register a reply watch by default (cloudbox) unless an exception applies
```

## Composing: before the mrkdwn

The Slack MCP authenticates with the human's `xoxp` User OAuth token, so **every message posts under their name and avatar** (read-back reports their `UserName`, distinguished only by a `BotName` field almost nobody looks at).

**Disclose authorship.** Words you composed end with a signature naming your model family (`--Claude`, `--Gemini`, or `--GPT`) on its own line after a blank line (the blank line keeps a trailing list or blockquote from absorbing the signature) — exactly that and nothing more (not `--Claude (drafted for <name>)`). The Slack MCP server (goose) and `slack-signature` plugin (OpenCode) automatically rewrite a trailing signature line to match the session's live model family (including after mid-session model switches); scripts outside the MCP can run `agent-model-signature family`. Because the post already appears under the human's name, naming them again is redundant. Words the human dictated go out verbatim and unsigned (the automatic rewrite never adds a signature to an unsigned message). Skip "I am an AI assistant acting on behalf of" preambles; the signature is the disclosure.

**Show the human the draft first.** The first post into a channel or thread, and anything that commits the human to something, gets approved before sending — notifications carry the full text and cannot be recalled. Once the human approves a thread's shape or says "go ahead", later replies in it do not need re-approval. Reply in-thread (`thread_ts`) unless told otherwise: a top-level post notifies the entire channel. Never `<!here>` or `<!channel>` unasked.

**Write for readers outside the session.** Slack does not autolink `#123` or `KEY-456`, so link every PR, ticket, commit, and dashboard you name; a specific review comment (`<https://example.com/pull/1#discussion_r123|raised in review>`) usually beats linking the whole PR. For someone else's claim, name them and link where they said it — a plain name pings nobody, `<@U0123ABCD>` pings them, so choose deliberately. Omit anything the reader cannot open (issue-tracker ids, session ids, worktree paths). Use absolute dates, not "Monday". Keep proposals labelled as proposals. Re-read the thread immediately before posting in case someone already answered.

**Order paragraphs by whose day they change.** Put items with deadlines or action items above items that are merely interesting. Resist chronological discovery order.

## mrkdwn cheat sheet

| What you want | Slack mrkdwn | NOT this (CommonMark) |
|---|---|---|
| **Bold** | `*bold*` | `**bold**` (renders literally) |
| *Italic* | `_italic_` | `*italic*` |
| ~~Strike~~ | `~strike~` | `~~strike~~` |
| `inline code` | `` `code` `` | same |
| Code block | ` ```code``` ` (no language hint) | ` ```python ` renders `python` as line 1 |
| Block quote | `> quoted` (per line) | same |
| Header | `*Bold label:*` on its own line | `# Header`, `## Header` render literally |
| Link with label | `<https://example.com\|label>` | `[label](https://example.com)` |
| Bare link | `https://example.com` (auto-linkified) | same |
| User / channel / group | `<@U0123ABCD>`, `<#C0123ABCD>`, `<!subteam^S0123ABCD>` | — |
| Special mention | `<!here>`, `<!channel>`, `<!everyone>` | — |
| Bullet / numbered list | `- item` or `• item`; `1. item` | nested lists >1 level are unreliable — flatten |
| Table | column-aligned plaintext in a ``` code block ``` | `\| col \| col \|` renders literally |
| Line break | `\n` in API string, real newline in editors | — |

The most common mistake is `**double asterisks**` for bold, which renders literally in Slack. Always use single `*bold*`.

For detailed syntax (headers, URL encoding, escaping `&`/`<`/`>`, code-block quirks, and aligned tables), see [REFERENCE.md](REFERENCE.md).

## Posting via the Slack MCP

`slack_conversations_add_message` takes a `content_type` parameter:

| `content_type` | What happens |
|---|---|
| `text/plain` | Sent as-is. **Use this when writing native mrkdwn.** |
| `text/markdown` (default) | MCP converts CommonMark to Slack Block Kit (`**bold**`, `*italic*`, `[label](url)` work; native mrkdwn `*bold*` is misparsed as italic). |

**Pre-send verification:**

1. Scan for `**` — convert to `*`.
2. Scan for `[text](url)` — convert to `<url|text>`.
3. Scan for lines starting with `#` — drop hashes, use `*Bold label:*`.
4. Flatten bullet lists nested more than one level.
5. Convert any `|` pipe-and-dash table into a column-aligned plaintext table inside a triple-backtick code block.
6. Pass `content_type: "text/plain"`.

If you forgot and sent with the default `text/markdown`, rewrite to native mrkdwn (`*bold*`, `<url|label>`, `*Bold label:*`) and resend with `content_type: "text/plain"`.

## Watching posted messages for replies

**By default, register a reply watch immediately after posting** — especially for a question, a request, or a new thread that someone outside the session will answer. That way no reply goes unseen, the same way `lgtm-shepherd` watches PRs you open.

Run `agent-wait add` from the posting session right after the post succeeds. The registry runs on cloudbox; on devbox and macOS the same command relays there:

```bash
agent-wait add --slack https://<workspace>.slack.com/archives/C0123ABCD/p1731500000123456 \
  --keep --deadline +3d --deadline-wakes \
  --note "Apply the reviewer's choice of fix in ~/projects/repo (PR #42, bd:proj-123)."
```

- **Pass the permalink of your own posted message** (including `?thread_ts=...` when replying in an existing thread) so a reply that lands before registration still fires. For a new top-level post, `<channel>/<ts>` (e.g. `C0123ABCD/1731500000.123456`) also works.
- **Write `--note` for a reader with amnesia.** Include durable pointers (repo path, PR/ticket/beads id, and what to do when a reply arrives).
- **Use `--keep` with a deadline (`--deadline +3d --deadline-wakes`)** so multi-turn back-and-forth stays watched without leaking an open wait forever. Cancel with `agent-wait cancel <id>` once the thread is resolved; if the deadline wakes you and the thread is still active, extend or re-evaluate it.
- **Quote the printed wait id (`w…`)** in your report to the human or coordinator.
- **Session vs. coordinator ownership:**
  - Regular or worker session: omit `--program` — wakes route to the current session (falling back to its program coordinator if the session is gone). Do not pass `--program` from a worker to hand off a wait; tell the coordinator if they should own it.
  - Program coordinator posting for a program: add `--program <tag>`.
- **Narrowing and DMs:** pass `--from U0123ABCD` when only one person's reply counts. In a DM or MPIM, replies often arrive as new top-level messages rather than in-thread, so watch the whole conversation instead of the thread: a bare conversation id (`D…`, `C…`, `G…`) fires on new top-level messages and on replies in threads of recent messages, so it covers a reply to your own post too (`agent-wait add --slack D0123ABCD --from U0123ABCD --keep --since <when you asked> --deadline +12h --deadline-wakes --note "..."`). See `scheduling-wakes` for full `agent-wait` options and batching behavior.

**Exceptions — do NOT register a watch when:**

- The post is a pure FYI or status broadcast that does not expect a reply.
- The post closes a thread (final confirmation or "done").
- You are waiting only on the human (the Slack MCP posts as the human, so their own replies never fire a wait — end the turn stating what you need from them).
- An active `--keep` watch already covers the same thread (yours or your program coordinator's — check `agent-wait list --all` if unsure).

**When `agent-wait` cannot register a watch:**

- **Exit `6` (devbox or macOS):** the request was sent to cloudbox but its outcome is unknown. **Do not re-run it** (a relative `--deadline` makes a re-run a duplicate). Run `agent-wait list --mine` once (`--program <tag>` for a program wait) and quote the id if it is there; if not, do not sleep or poll: report the watch as **unconfirmed**. A `wait.registered` or `wait.refused` swarm message arrives when cloudbox processes it.
- **`agent-wait` missing or exits `2` (devbox or macOS):** that host's eng-agent-platform checkout is missing, or predates the relay (stderr says "runs on cloudbox only"; report that it needs `git pull --ff-only`), so nothing can register. **Do not invent a polling loop** (`sleep` + `slack_conversations_replies`) or recurring `swarm_schedule` checks. Tell the human explicitly in your report that the Slack thread is **unwatched** so they know to check for replies (or, if there is a known future checkpoint, schedule a single `swarm_schedule` wake per `scheduling-wakes`).
- **Any other non-zero exit:** fix the invocation (e.g. permalink format or channel access); if it still fails, report the thread as **unwatched** rather than moving on silently.

## Attaching a file

Use `slack_file_upload` with `file_path` from the staging directory — never base64 a large file into `content_base64` (it crosses the context window and blows up token usage):

```bash
mkdir -p /tmp/opencode/slack-uploads
cp outputs/chart.png /tmp/opencode/slack-uploads/
```

Then call `slack_file_upload(channel_id="C0123ABCD", file_path="/tmp/opencode/slack-uploads/chart.png")`. Write generated artifacts directly into `/tmp/opencode/slack-uploads/` when possible. Symlinks pointing outside the staging directory are rejected. For error messages and the security rationale, see [REFERENCE.md](REFERENCE.md).

## After-send verification

Do not trust `slack_conversations_history`, `slack_conversations_replies`, or `slack_conversations_search_messages` to verify formatting. They return a **lossy plain-text extraction** that strips `*`/`_`, apostrophes, arrows, and code fences, and HTML-escapes `<`/`>`. Missing `*` means bold worked, not that it failed. Do not repost a plain-text "fix" based on read-API output — only the Slack UI (or the human) can confirm formatting fidelity. See [REFERENCE.md](REFERENCE.md) for the full breakdown.
