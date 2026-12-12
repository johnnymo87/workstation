# Formatting Slack Messages — Reference

## Contents

- [Detailed mrkdwn syntax](#detailed-mrkdwn-syntax)
  - [Headers](#headers)
  - [Links](#links)
  - [Escaping](#escaping)
  - [Code blocks](#code-blocks)
  - [Tables](#tables)
- [Attaching files via file_path](#attaching-files-via-file_path)
  - [Staging and uploading](#staging-and-uploading)
  - [Errors and what they mean](#errors-and-what-they-mean)
  - [Why the staging restriction exists](#why-the-staging-restriction-exists)
- [After-send verification: lossy read APIs](#after-send-verification-lossy-read-apis)
  - [What the read APIs strip or alter](#what-the-read-apis-strip-or-alter)
  - [Rules of thumb](#rules-of-thumb)
- [External references](#external-references)

## Detailed mrkdwn syntax

### Headers

There is no `#` / `##` / `###` syntax in mrkdwn — hashes render literally at the start of the line. Use a bold label on its own line instead:

```
*Section title:*
Body text follows here.
```

Or, for stronger separation, an emoji + bold label:

```
:bulb: *Key insight:* ...
```

### Links

Slack uses angle brackets with a pipe, not Markdown's `[text](url)`:

```
<https://example.com|click here>
```

A bare URL without angle brackets gets auto-linkified when no custom label is needed. URLs containing spaces break — percent-encode them.

### Escaping

Three characters are control characters in mrkdwn and must be HTML-escaped to render literally:

| Character | Escape as |
|---|---|
| `&` | `&amp;` |
| `<` | `&lt;` |
| `>` | `&gt;` |

Only these three characters need escaping.

### Code blocks

Inside backticks (single or triple), Slack disables all other formatting, so `` `*not bold*` `` shows the asterisks literally.

Triple-backtick code blocks **do not** support a language hint — `` ```python `` is accepted, but `python` renders as the first line of code. Use plain triple backticks.

### Tables

Slack's mrkdwn has no table syntax. CommonMark `| col | col |` / `|---|---|` renders as literal pipes and dashes without alignment.

Format tabular data as space-aligned monospaced plaintext inside a triple-backtick code block:

```
Service              Latency p99   Error rate
api-gateway               142 ms        0.04%
billing-worker            318 ms        0.12%
auth-service               29 ms        0.00%

Total requests: 1,482,900
```

Notes:
- Pad columns with spaces to match the widest cell; right-align numeric columns by left-padding with spaces.
- Formatting is disabled inside code blocks, so `*`, `$`, and `()` render literally.
- For very wide tables, transpose (one row per record with `*Field:*` labels) — Slack's mobile clients wrap wide code blocks awkwardly.

## Attaching files via file_path

### Staging and uploading

Do not base64 a file into `content_base64` unless it is genuinely tiny. Tool arguments cross the model's context window — a 294 KB PNG becomes ~392 KB of base64, over 100k tokens.

`slack_file_upload` accepts a `file_path` that streams directly from disk, restricted to `/tmp/opencode/slack-uploads/`:

```bash
mkdir -p /tmp/opencode/slack-uploads
cp outputs/chart.png /tmp/opencode/slack-uploads/
```

Then call `slack_file_upload(channel_id="C0123ABCD", file_path="/tmp/opencode/slack-uploads/chart.png")`.

Skip the copy when you control the generator by writing the artifact directly into `/tmp/opencode/slack-uploads/`. A symlink inside the staging directory pointing outside it will **not** work — both the file and the allowlist root are resolved through symlinks before comparison. Copy, do not link.

### Errors and what they mean

| Error | Cause |
|---|---|
| `file_path is not allowed, it resolves outside SLACK_MCP_FILE_UPLOAD_PATHS` | Path is outside the staging dir — **or the staging dir does not exist.** An unresolvable allowlist root is skipped silently and reports this same error. Run `mkdir -p /tmp/opencode/slack-uploads`. |
| `file_path must be an absolute path` | Relative paths are rejected before the allowlist is checked. |
| `uploading by file_path is disabled` | The allowlist is empty because this host has not had the config applied. Fall back to `content_base64` for tiny files, and see `slack-mcp-setup`. |

### Why the staging restriction exists

The upload cap is 100 MB per call, and `file_path` sends bytes that never appear in the transcript. A wide allowlist would let one tool call exfiltrate 100 MB from anywhere on disk with no record of what was sent. Staging makes the `cp` an explicit, logged step naming its source. Full reasoning is in `slack-mcp-setup`.

## After-send verification: lossy read APIs

### What the read APIs strip or alter

When calling `slack_conversations_history`, `slack_conversations_replies`, or `slack_conversations_search_messages` on a message you just posted, the returned `Text` field is a **lossy plain-text extraction of the rendered message, not the raw mrkdwn source**. It strips or alters:

- `*` and `_` formatting markers (consumed as bold/italic).
- Apostrophes — `don't` returns as `dont` (tokenizer artifact in the extraction layer, not Slack altering your source).
- Em dashes, en dashes, arrows, and other Unicode punctuation (`A→B` may return as `AB`).
- Triple-backtick code-block fences (content survives, fences disappear).
- Leading `>` on blockquoted lines.
- Emoji shortcodes (rendered to Unicode emoji or stripped).
- Literal `<` and `>` characters (HTML-escaped to `&lt;` / `&gt;` in the extracted text).

A well-formatted message can therefore read back as word-soup — no bold, smushed words where arrows were, missing apostrophes, no code fences. Do not panic-repost a plain-ASCII "fix" based on read-API output.

### Rules of thumb

1. **Substantive words, numbers, and line breaks are faithful.** If those are intact in the read-API output, the message is almost certainly fine.
2. **Missing `*` and `_` mean bold and italic worked**, not that they failed.
3. **`&gt;` in the extraction is normal** for a literal `>` you wrote.
4. **Missing apostrophes are a read-API tokenizer artifact**, not a broken post.
5. **Only the Slack UI is ground truth** (open the channel in a browser or ask the human to eyeball it). Read APIs only confirm that the message landed.
6. If the human says the message looks fine while read-API output looks garbled, **believe the human**.

When formatting fidelity genuinely needs confirmation, ask the human to spot-check or post a small test message to a low-traffic channel. Do not iterate on formatting fixes based solely on read-API roundtrips.

## External references

- Slack official docs: https://docs.slack.dev/messaging/formatting-message-text
- Block Kit Builder (visual previewer for mrkdwn + blocks): https://app.slack.com/block-kit-builder/
