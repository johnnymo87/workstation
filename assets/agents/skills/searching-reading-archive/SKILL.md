---
name: searching-reading-archive
description: Use when looking for something Jonathan read in Zvi Mowshowitz (Don't Worry About the Vase), Astral Codex Ten (Scott Alexander), Matt Levine (Money Stuff) or Matt Yglesias (Slow Boring), especially from a vague memory ("that post where an AI with a budget emailed people", "a few weeks ago"), or before concluding a remembered piece doesn't exist.
---

# Searching the Reading Archive

`ra` is a BM25 (SQLite FTS5) search over every section of every archived post. Plain words are
OR'ed, so a wrong word only costs rank. One hit per post by default.

**The archive lives on devbox only** (`~/projects/reading-archive`, data in
`/persist/reading-archive`; check with `hostname`). From any other host, have a devbox session
run the search (`swarm_launch` with machine `devbox`). It is synced twice a day by a timer that
sends a pigeon alert when something breaks; operating it is the repo-local
`operating-reading-archive` skill.

```bash
RA="uv run --project ~/projects/reading-archive ra"
$RA status                                  # ALWAYS FIRST
$RA search "AI agent emailed people token budget" -n 10
$RA search "..." --source zvi --after 2026-08-01 --before 2026-10-15
$RA show <key-or-url>                        # full text of a hit
```

Sources: `zvi`, `acx`, `levine`, `yglesias`. Each hit shows date, source, `title › section`,
URL, a snippet with `[matched]` terms, and `key=` for `ra show`.

## The procedure

1. **Run `ra status` before trusting a miss.** Check the source covers the window, the newest
   document is recent, the summary line's `failing` and `not yet fetched` counts are 0, and
   there are no `MISSING`, `GAP` or `sitemap never fetched` lines. A source with no documents
   at all is not listed; use `ra status --source <name>`. An archive
   can look fresh at the top and still have a hole in the middle, and that hole is where the
   story you can't find will be.
2. **Double the remembered time window**, or drop it. People underestimate how long ago they
   read something: a story remembered as "0–8 weeks ago" was 12 weeks old.
3. **Run 2–3 queries in different words for the same idea.** Search matches words, not ideas.
   Describe what the text would *say*, not how you remember it:
   - remembered: "AI was cold-emailing people or it would be shut off"
   - the text said: "token budget", "die when their compute budget runs out", "email from an AI agent"
   - `"AI budget cold emailed people"` ranked it 2nd; `"AI agent emailed people token budget"` ranked it 1st.
4. **Use phrases and operators only after a hit tells you the exact wording:**
   `NEAR("compute budget" agent, 20)`, `iLand*`, `heading:survive`. Once a query contains any
   FTS5 syntax (`"`, `:`, `*`, `(`, upper-case `AND/OR/NOT/NEAR`), it is passed through as written
   and bare words are **AND'ed**, not OR'ed.
5. **Grep is the last resort:** `rg -il "ilands" /persist/reading-archive/docs/zvi`.
6. **Report** title, section, date and URL, plus a quote from `ra show`.

## Things that look like misses but aren't

- **Paywalled posts:** `status` counts them, and their text is only present if the paid email
  arrived. A paid ACX or Slow Boring post with no hits may be one of these.
- **Zvi roundups** (`AI #N`) are split by section; the hit names the section, so read that one.
- **Levine** coverage starts 2026-02 (when my-podcasts began keeping his emails).

## Substack gotchas (if you go to the web instead)

- The per-publication `/api/v1/post/search` returns `[]`, and global `substack.com` search is
  SEO noise.
- `https://<pub>/sitemap.xml` lists every post; `/api/v1/posts/<slug>` returns the full body of
  a free post.
- `/api/v1/archive` is cursor-paged (`nextCursor`); `offset` and `limit=50` are rejected.
