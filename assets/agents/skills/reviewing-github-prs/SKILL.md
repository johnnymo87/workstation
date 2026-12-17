---
name: reviewing-github-prs
description: Posts reviews and comments on GitHub PRs with the gh CLI -- a fresh review with inline comments, a verdict (approve, request changes, comment), or a top-level PR comment -- and chooses which of those shapes a response should take. Use when reviewing someone's PR, leaving inline comments, posting a session summary or status note on a PR, or when a gh review call fails with 422. For replying to and resolving review threads on a PR you authored, use shepherding-pull-requests.
---

# Reviewing GitHub PRs

## Which shape?

First match wins:

| If you are... | Use |
|---|---|
| Answering an existing inline comment | A **threaded reply**, then resolve the thread. Mechanics: `~/.agents/skills/shepherding-pull-requests/reference/threads.md` |
| Saying several things, some tied to lines of the diff | A **fresh review** with `event=COMMENT` and a `comments[]` array |
| Answering an inline comment AND posting unrelated notes | The threaded reply first, **then** a separate top-level comment |
| Saying something PR-wide (session summary, status, "auto-merge armed") with no inline comment to answer | A **top-level comment** |
| Approving, requesting changes, or blocking | A **fresh review** with `event=APPROVE` / `REQUEST_CHANGES` / `COMMENT` |

**If the thing you are answering was posted inline, answer inline.** A
reviewer is notified on the thread they commented on, not by a top-level
comment, and the diff shows the thread unanswered next to the code.

Before posting, list the existing inline comments so you do not post over them:

```bash
gh api repos/{owner}/{repo}/pulls/{number}/comments \
  --jq '.[] | {id, user: .user.login, path, line, in_reply_to_id, body: .body[0:120]}'
```

Thread roots have `in_reply_to_id: null`.

## Fresh review with inline comments

```bash
cat <<'JSONEOF' | gh api repos/{owner}/{repo}/pulls/{number}/reviews --method POST --input -
{
  "event": "COMMENT",
  "body": "Overall review summary here.",
  "comments": [
    { "path": "src/foo.ts", "line": 42, "side": "RIGHT", "body": "Inline comment on this line." }
  ]
}
JSONEOF
```

| Field | Value |
|---|---|
| `event` | `COMMENT`, `APPROVE`, `REQUEST_CHANGES` |
| `body` | Top-level review summary |
| `comments[].path` | File path from the repo root |
| `comments[].line` | Line number in the new file (for `RIGHT`) |
| `comments[].side` | `RIGHT` (new version) or `LEFT` (old) |
| `comments[].body` | The inline comment |

`comments[]` creates **new** inline comments; it never replies to existing ones.
For a verdict with no inline comments, drop the `comments` key.

## Top-level PR comment

```bash
gh api repos/{owner}/{repo}/issues/{number}/comments --method POST -F body=@- <<'EOF'
Comment body here (markdown, backticks, $ amounts are all inert).
EOF
```

The endpoint is `/issues/{n}/comments`: `/pulls/{n}/comments` is only for
inline comments.

## Common mistakes

- **A top-level comment answering an inline one.** See "Which shape?".
- **`comments[][]` flag syntax with `gh api`.** It mangles the JSON into a 422.
  Always pipe a JSON body with `--input -`, as above.
- **`position`** (a diff-relative offset). Use `line` + `side`.
- **Commenting on a line outside the diff.** Inline comments must sit in a
  hunk (added, removed or context lines). For anything else use a top-level
  comment and name the file and line.
- **`in_reply_to` vs `in_reply_to_id`.** The first is a body parameter of the
  older reply form; the second is the field listings return. The `/replies`
  endpoint in `threads.md` avoids both.
