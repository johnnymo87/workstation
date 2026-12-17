# Replying to and resolving review threads

Every review thread on your PR gets a reply **in the thread** and is then
**marked resolved**: bot and human alike, accepted, pushed back or deferred.
What to say (accept, push back, escalate) is `receiving-code-review`; this file
is the mechanics.

## Contents

- Reply in the thread, never top-level
- List the threads
- Post a threaded reply
- Resolve the thread
- Check nothing is left
- Common mistakes

## Reply in the thread, never top-level

A reviewer who left an inline comment is notified on that thread. A top-level
PR comment about the same point does not notify them there, and the diff still
shows the thread unanswered next to the code. That is wrong even when the
content is good.

If you also have PR-wide notes (a session summary, "auto-merge armed"), post
them as a separate top-level comment **after** the threaded replies:

```bash
gh api repos/{owner}/{repo}/issues/{number}/comments --method POST -F body=@- <<'EOF'
PR-wide note here.
EOF
```

## List the threads

GraphQL is the source of truth: it carries the thread id (`PRRT_…`) you resolve
with and `isResolved`, which the REST comments endpoint does not.

```bash
gh api graphql -f query='
  query($owner: String!, $repo: String!, $number: Int!) {
    repository(owner: $owner, name: $repo) {
      pullRequest(number: $number) {
        reviewThreads(first: 100) {
          nodes {
            id
            isResolved
            comments(first: 1) { nodes { databaseId author { login } body path line } }
          }
        }
      }
    }
  }' \
  -F owner={owner} -F repo={repo} -F number={number} \
  --jq '.data.repository.pullRequest.reviewThreads.nodes[] | select(.isResolved == false)
        | {thread_id: .id, root_id: .comments.nodes[0].databaseId,
           author: .comments.nodes[0].author.login, path: .comments.nodes[0].path,
           preview: (.comments.nodes[0].body[0:120])}'
```

`root_id` is the REST id of the thread's first comment; you reply to it.
This query fetches the first 100 threads; add `pageInfo { hasNextPage endCursor }`
and paginate if a PR has more than 100 threads.

## Post a threaded reply

```bash
gh api -X POST repos/{owner}/{repo}/pulls/{number}/comments/{root_id}/replies \
  -F body=@- <<'EOF'
Fixed in abc1234: the guard now runs before the retry.
EOF
```

- Reply to the thread's **root** comment. GitHub has no reply-to-a-reply; your
  reply lands at the bottom of the thread either way.
- No `path`/`line`/`side`: a reply inherits them. Wanting a different line
  means a new comment, not a reply.
- Cite a commit only after the push is verified (`SKILL.md`, "Verify the push").

## Resolve the thread

Replying does not resolve. Resolution is a separate flag, and an unresolved
thread with five replies still reads as unanswered.

```bash
gh api graphql -f query='
  mutation($threadId: ID!) {
    resolveReviewThread(input: { threadId: $threadId }) { thread { isResolved } }
  }' \
  -f threadId={thread_id} --jq '.data.resolveReviewThread.thread.isResolved'
```

Prints `true`. Resolve as soon as you have replied, whatever the reply was: it
means "nothing further from me", and the reviewer reopens with one click if
they disagree. **One exception:** a thread that needs a human decision you
cannot make. Say so in the thread, leave it open, and name it in your report.

## Check nothing is left

Re-run the listing query. Empty output is the only evidence that every thread
is answered; a count you remember is not.

## Common mistakes

- **A top-level comment answering an inline one.** See the first section.
- **Reply without resolve**, or resolve without reply. Both, every thread.
- **Answering the easy threads and dropping the hard one.** Every thread gets
  accept, push back or escalate.
- **Counting resolved threads from the REST comments endpoint.** It has no
  resolution state; use `reviewThreads.isResolved`.
- **A 5xx or GraphQL error on a reply or resolve.** Retry with backoff for a few
  minutes; if it still fails, report what failed and stop. The shepherd
  re-sends its wake while the thread stays unanswered.
