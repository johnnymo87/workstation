# teamclaude — a multi-account Claude Max proxy with automatic quota-based
# rotation. Used on devbox/cloudbox as a local Anthropic-API proxy
# (127.0.0.1:3456) that rotates across personal Claude Max accounts and injects
# the active account's OAuth token.
#
# This builds upstream KarpelesLab/teamclaude plus a SHORT local patch series
# (see the fork note at `src` below). History of the fork: the "opus-aware"
# fork was retired 2026-07-06 once upstream #64/#69 covered it; the
# "balanced" weekly-routing fork (bead claude-failover-proxy-cto.3) was retired
# 2026-09-06 once upstream #191 fixed the family gate (#175) and #282 shipped
# opt-in `expiryRouting` for the concentration problem (#176). Both times the
# pattern held: file the issue, carry the patch only until upstream moves.
#
# `balanced` came BACK on 2026-09-10, and the retirement note above is why this
# one is shaped differently. #282's `expiryRouting` did not solve the
# concentration problem, it relocated it: routing by soonest-expiry
# concentrates the fleet's spend on the soonest-expiring account BY DESIGN.
# Measured that day with healthy=0 and all four accounts at 5h ~ 1.0, the rank
# correlation between time-to-reset and drain was 4-of-4, monotone in both
# buckets (jonathan u7dF 0.97 vs 872 at 0.11). So `balanced` is re-added as a
# PORT ONTO v1.1.16 rather than a revert to the old fork -- keeping #191/#175
# and #282 -- expressed in v1.1.16's own band/pressure terms as a different
# pressure FUNCTION, not the old parallel `_select`. Bead
# claude-failover-proxy-yri.
#
# SCOPE, stated because it is easy to over-claim: this fixes WEEKLY
# DISTRIBUTION. It does NOT fix the 5-hour wall -- total 5h capacity is
# policy-independent -- and it plausibly makes intraday slightly WORSE, since it
# rotates more and each rotation costs a prompt-cache re-write. That trade is
# UNMEASURED: the replay harness built to measure it failed its own
# pre-registered gate and was closed without a verdict (bead
# claude-failover-proxy-tw9).
#
# Zero runtime dependencies (verified again at v1.1.16: package.json has no
# `dependencies` key at all, and every src/ import is either relative or a
# `node:` builtin). So packaging is just: fetch the source, vendor it into the
# store, and wrap `src/index.js` with a pinned node. No node_modules, no bundler.
#
# NODE FLOOR: upstream raised `engines.node` to >=20 in v1.1.9 (#128 fixed a
# Node-18 stream crash); still >=20.0.0 at v1.1.21. The generic `nodejs` attr
# resolves to 22.x in our pinned nixpkgs, so this is satisfied — but if that
# attr is ever pinned downward, teamclaude breaks at runtime, not at build time.
#
# RATE-LIMIT SEMANTICS (changed in v1.1.15 by #271): a *quota rejection* —
# upstream sends `anthropic-ratelimit-unified-{5h,7d}-status: rejected` —
# throttles the account and ROTATES, as before. A *transient* rate-limit 429
# (no such header) and an upstream 5xx now take ONE bounded failover hop to an
# untried sibling that is not itself inside a 429 pause, then fall back to the
# old same-account wait. Before #271 they never rotated (upstream #84,
# thundering herd), which stalled a fleet whose sibling was idle — upstream
# #137/#156/#165, and our own bead claude-failover-proxy-be0. The hop is bounded
# to one on purpose: if the second account is throttled too the limit is almost
# certainly per egress IP, and rotating further only pays cold caches.
# v1.1.21 (#431) adds one more step for a HEADERLESS 429 after the hop: if the
# hopped-to account refuses too, it waits 2s and retries once there before the
# 429 reaches the client (TEAMCLAUDE_HEADERLESS_429_RETRY_DELAY_MS; 0 = off).
# `switchThreshold` (and the per-bucket `switchThresholds` from #233) only feed
# proactive utilization-based selection and have no effect on 429 handling.
#
# DOES UPSTREAM SUBSUME `balanced` YET? Checked at v1.1.20 and again at
# v1.1.21 (2026-09-26), answer is no. The
# obvious candidate is #290 ("adaptive distribution using plan tier and live
# congestion", v1.1.18), but its adaptive mode is consulted at exactly one call
# site -- `_pickLeastLoaded` -- reachable only from `_selectForSession`, which
# is gated on `distributeSessions`. WE RUN `distributeSessions: false`, so
# upstream's adaptive is inert in our configuration. Upstream still has no
# weekly-balance, margin, or `routingStrategy` logic anywhere on the
# rotation-cursor path; the only mention is a comment noting that #176 proposes
# a `routingStrategy` enum -- i.e. upstream treats our feature as an open
# proposal. Re-run this check on every bump; the day it flips, retire the fork.
#
# One composition is accepted by config validation and NOT covered by tests:
# `distributeSessions: "adaptive"` together with `routingStrategy: "balanced"`.
# Coherent in principle (balanced's band floor bounds the set, adaptive scores
# within it) but unheld by anything. Irrelevant while distributeSessions is
# false; matters the day anyone turns adaptive on. Bead
# claude-failover-proxy-ldc.
#
# The fork's source repo is private, so `src` is NOT fetched with credentials:
# the unpacked tree is pre-seeded into the store out of band, exactly as the cfp
# release assets are (pkgs/cfp-prefetch, pkgs/cfp-prefetch-darwin, ci.yml,
# pkgs/weekly-reboot). `passthru.privateTree` is the entry those seeders read,
# derived from `src` so it cannot drift from the pin. An unseeded build fails
# with a 404 from api.github.com.
#
# To bump: pick a newer tag from https://github.com/KarpelesLab/teamclaude/tags,
# rebase branch feat/balanced-on-v1121 (or its successor) on it in the fork,
# push, set `rev` to the new head, and refresh `src.hash` from the tree the
# seeders add (the public archive URL 404s; needs a token with contents:read on
# the repo):
#   d=$(mktemp -d)
#   gh api repos/johnnymo87/teamclaude-private/tarball/<rev> | tar xz -C "$d" --strip-components=1
#   nix hash path --type sha256 --sri "$d"     # = the new src.hash
{
  lib,
  stdenvNoCC,
  fetchFromGitHub,
  nodejs,
  makeWrapper,
}:

stdenvNoCC.mkDerivation rec {
  pname = "teamclaude";
  version = "1.1.21-balanced-fw-ub-cap-seat-ttl-acct-names-adaptive-status-egressfb-m404-sticky"; # upstream v1.1.21 + local patches + balanced port + finalWindowHours + usage-based seat exemption + maxDailySpend + usageSeatFirst + per-session cache TTL / usage ledger (#6) + served-account header / pins that hold (#7) + name rule (#8) + adaptive cache-ttl (#9) + cache-ttl status (#10) + automatic sticky egress fallback proxy `fallbackProxy` (#11, bead workstation-dkts.4) + model-404 failover/cooldown & sticky session affinity (#12, bead claude-failover-proxy-8fe.17)

  src = fetchFromGitHub {
    # SMALL FORK. Branch feat/balanced-on-v1121 = upstream v1.1.21 (3d5bb6f) +
    # the four self-contained commits below, PLUS the `balanced` routing port,
    # rebased 2026-09-26 (previously on v1.1.20, 2026-09-13). 26 commits on top
    # of v1.1.21.
    #
    # THIS BUILD DEFAULTS TO `routingStrategy: "expiry"` — but READ THE NEXT
    # PARAGRAPH BEFORE CONCLUDING A BUMP IS THEREFORE SAFE.
    #
    # The default is not what we run. cloudbox's ~/.config/teamclaude.json has
    # `routingStrategy: "balanced"` (confirmed 2026-09-13 and again 2026-09-26:
    # 4 accounts, quotaProbeSeconds 90, distributeSessions unset, proxy.mcp
    # unset). The opt-in happened after
    # the v1.1.16 pin landed, so the "deploying changes nothing" reassurance
    # that was true for THAT bump is false for every bump after it: this one
    # carries a `balanced` implementation rebased across upstream's commits,
    # and it goes live the moment the service restarts.
    # Rollback item 1 below (drop the config key, no rebuild) is the fast exit.
    #
    # Balanced also makes `quotaProbeSeconds > 0` a FATAL startup requirement --
    # ranking by utilization removes drain's "unknown weekly ranks first"
    # discovery pressure, so the periodic prober becomes the only way an
    # account's quota is ever learned. Our config has 90.
    #
    # The four pre-existing patches, in order:
    #   f61b023 fix(routing): advisor-model family check in _selectNext's
    #           resurrect fallback (upstream checks _routeAllows only; a
    #           resurrect could land on an account whose advisor family bucket
    #           is spent). One line. Not filed upstream yet.
    #   99e7e92 feat(oauth): log the FIELD NAMES of a token-refresh response,
    #           once per shape.
    #   cf44305 feat(oauth): log refresh_token_expires_in on EVERY refresh --
    #           the ~30d grant lifetime that kills accounts without warning is
    #           reported by the endpoint and upstream discards it (bead xyq).
    #   184e0cc fix(routing): plan-less gating -- an account whose subscription
    #           lapsed keeps its OAuth grant, reports status=active and NO
    #           quota, and was never gated. Sustained over 3 silent probes,
    #           self-disabling when the whole fleet is silent, soft (the
    #           exhausted-probe path can still reach it). Returns the reason
    #           'plan-less' since #262 made _isAvailable a wrapper over
    #           unavailableReason() (bead claude-failover-proxy-arj). Not
    #           filed upstream: we never captured what a lapsed account's
    #           request returns, and upstream #193 (v1.1.14) already benches an
    #           account for 5 min on a 403 oauth_not_allowed_for_organization,
    #           which #468 reports for a past_due subscription. Our gate is the
    #           proactive complement; unconfirmed whether it is still needed.
    # 2268/2268 tests green on this rev (1870 on the previous pin).
    #
    # v1.1.21 added `tsc` over src/ to upstream CI (#371). Our balanced code
    # carried 7 diagnostics under it; bf29fca adds JSDoc casts only (no
    # behaviour change). tsc and eslint are clean on this rev.
    #
    # The v1.1.20 -> v1.1.21 rebase had one textual conflict (constructor
    # JSDoc) and was reviewed for "our shape survived, upstream's changed
    # underneath" drift; nothing reachable in our config. The one non-obvious
    # item: a plan-less account makes #429's synthetic-429 retry-after fall
    # back to 60s when the rest of the fleet is exhausted (pre-existing, only
    # while a lapsed account is configured).
    #
    # AT THE v1.1.20 BUMP, ONE REGRESSION WAS INTRODUCED BY THE REBASE AND
    # FIXED IN IT (51d3aa6; 09fa838 on this branch).
    # Upstream #361 made `previewRouteIndex` provider-scoped; our balanced
    # margin mirror kept passing `null` for `exclude`, so on a MIXED
    # Anthropic+Codex fleet the preview ranked across providers and could name a
    # Codex account while selection correctly stayed put. Display-only
    # (TUI/dashboard), and unreachable on a single-provider fleet like ours --
    # but it is the exact "our shape survived, upstream's changed underneath"
    # failure a rebase of this size exists to catch. Covered by a test that
    # fails without the fix.
    #
    # FINAL WINDOW (johnnymo87/teamclaude#2, merged 2026-10-25, 466bdbd): new
    # `finalWindowHours` knob, default 0 = off and byte-identical routing. Under
    # balanced, an account whose shared weekly window resets within that many
    # hours is spent first (margin bypassed; entry needs 5h < 0.90 and 3 points
    # of weekly headroom; the current account holds until unavailable). cloudbox
    # sets 5 in ~/.config/teamclaude.json; it hot-reloads, so its rollback is
    # setting 0 there -- no rebuild, no restart. Bead claude-failover-proxy-jlc.
    #
    # USAGE-BASED SEATS (johnnymo87/teamclaude#3, merged 2026-10-28, d636766):
    # a Claude Enterprise seat (seat_tier enterprise_usage_based) reports every
    # /api/oauth/usage bucket null by design and is metered only in money, so
    # the fork's plan-less gate mistook it for a lapsed subscription and made it
    # last-resort-only. It is now exempt while its billing is enabled. cloudbox
    # carries one such seat (jmohrbacher@wonder.com) since 2026-10-28. Bead
    # claude-failover-proxy-2hw.
    #
    # DAILY SPEND CAP (johnnymo87/teamclaude#4, merged 2026-10-29, 8a35f57):
    # per-account `maxDailySpend` (major currency units) caps the money an
    # account bills per local calendar day, measured from the usage probe's
    # month-to-date spend. Hard cap (reason spend-capped), fails closed after
    # 20 min without a spend reading (spend-unknown). cloudbox sets 100 on the
    # Wonder Enterprise seat in ~/.config/teamclaude.json; it hot-reloads, so
    # its rollback is removing that key and POST /teamclaude/reload.
    #
    # SEAT FIRST (johnnymo87/teamclaude#5, merged 2026-11-01, 9a698c7): opt-in
    # `usageSeatFirst: true` makes balanced routing spend a CAPPED usage-based
    # seat first each day, up to its maxDailySpend. An account inside its
    # finalWindowHours still comes first. cloudbox turns it on in
    # ~/.config/teamclaude.json (bead claude-failover-proxy-fs1). It
    # hot-reloads, so its rollback is setting it to false and POST
    # /teamclaude/reload.
    #
    # SERVED ACCOUNT (johnnymo87/teamclaude#7, merged 2026-11-23, 4e07f80):
    # every response carries `x-teamclaude-account-id` (the config entry's
    # opaque `id`, never the email), that id is accepted as a /tc-acct/ pin,
    # and GET /teamclaude/route-target?model= names the account a no-session
    # request would land on. A pinned request no longer hops on a 429/5xx and
    # survives account renumbering. cfp >= 0.14.0 needs this to pin keep-warm
    # pokes; an older TeamClaude makes cfp skip every poke (safe, just off).
    # Bead claude-failover-proxy-28x.
    #
    # Rollback, cheapest first:
    #   0. usageSeatFirst -> false, or finalWindowHours -> 0, in
    #      ~/.config/teamclaude.json (both hot-reload).
    #   1. CONFIG ONLY -- drop routingStrategy from ~/.config/teamclaude.json
    #      (or set it to "expiry"). No rebuild. This is the real rollback for
    #      anything balanced does wrong, and it is why the port ships behind a
    #      default rather than as a replacement.
    #   2. PREVIOUS PIN = rev 9c2ee1b42c9d3f0abc782bcb33df24cbdf53a627, hash
    #      sha256-DQ2FbY1hBuAB90YFwF/bOFEBeyaNWqdvX4cTo8u+RAA=, version
    #      "1.1.21-balanced-fw-ub-cap-seat-ttl" (no served-account header: cfp
    #      0.14 then sends no keep-warm pokes). Before that: rev
    #      8a35f5792a69cc33ba9f43a85d607d2e7369bae2, hash
    #      sha256-hokkt50/y3vC+CpXkSWFAhbWvuATlIOf1oaxLNFPYYc=, version
    #      "1.1.21-balanced-fw-ub-cap" (no usageSeatFirst; the key is ignored).
    #      Before that: rev d636766a8fec94e3991c278143d6881870b48f6e, hash
    #      sha256-PJRKHDBBjXM7FZDJseoeLC4hlL5orHtXpKeGrmPE9LI=, version
    #      "1.1.21-balanced-fw-ub" (no maxDailySpend: remove that key first, or
    #      the seat runs uncapped). Before that: rev
    #      466bdbd651b949712aa427d007de296677c52b29, hash
    #      sha256-Bz+ZwRYm0Jd62HZnJfq6We+NMxtXwYgcVi4IE9loT2I=, version
    #      "1.1.21-balanced-fw" (the seat then serves only as a last resort).
    #      Before that: rev bf29fca5d1445d0372c54740cacde99668d83938, hash
    #      sha256-ArYh97z6KvkjupY3x7maY3u5HNtQH0f8F1vnwGu2Pac=, version
    #      "1.1.21-balanced". Before that: rev 51d3aa6f42d0c9bb252fdead7c7d2a292f5c6ddb, hash
    #      sha256-l2IU8NmMtQ6+7+O5IJ9cMsBN4xuJNHyOIqr4g/RLZe4=, version
    #      "1.1.20-balanced" (branch feat/balanced-on-v1120). Before that:
    #      rev 2fc0258715590215b77d4f2ee7f169b4789924c1, hash
    #      sha256-FGgGmZ3RQ7leKZe7XKlNqZSjVX3ocjiizt3rS0hCKPs=, version
    #      "1.1.16-balanced".
    #   3. STOCK upstream = owner "KarpelesLab", rev
    #      3d5bb6f (v1.1.21), its own hash, version "1.1.21". Costs the four
    #      patches AND balanced; no config change (we default to "expiry").
    # Previous pin (v1.1.13 + balanced routing, 34 days in production) =
    # rev 890108cb25c40ef779fe9ca8c305326e5a75f575, hash
    # sha256-wgPCwep9+M2LQkzfKyHt7vy5quYDi4S9ut6DdOEMy2w=, version
    # "1.1.13-balanced" -- and put routingStrategy/weeklyBalanceMargin back in
    # ~/.config/teamclaude.json, which this bump removes.
    owner = "johnnymo87";
    repo = "teamclaude-private";
    rev = "fb7bd9c4a44f81224a95d9435b75808692e88417"; # feat/balanced-on-v1121 (+ #7 served-account header, #8 cache-ttl name rule, #9 adaptive cache-ttl, #10 cache-ttl status, #11 egress fallback proxy, #12 model-404 failover & sticky session affinity)
    hash = "sha256-1N7r7++JCAV+rByBNhkZZf6id4yKM73DvOqj05e1bvk=";
  };

  nativeBuildInputs = [ makeWrapper ];

  # One entry per private source tree, in the shape the seeders consume (see
  # pkgs/claude-failover-proxy `privateTrees`). Derived from `src`.
  passthru.privateTree = {
    name = "teamclaude-src-${src.rev}";
    inherit (src) owner repo rev outputHash;
    storePath = "${src}";
  };

  # fetchFromGitHub unpacks to the repo root (not ./package as the npm tarball
  # did), so src/ and package.json ("type":"module", needed for ESM resolution)
  # are already at the top level — vendor the whole tree.
  installPhase = ''
    runHook preInstall

    dest="$out/lib/teamclaude"
    mkdir -p "$dest"
    cp -r . "$dest/"

    makeWrapper ${nodejs}/bin/node "$out/bin/teamclaude" \
      --add-flags "$dest/src/index.js"

    # teamclaude-seeded: exit 0 iff the config names at least one account.
    #
    # THE ONE PLACE THAT ANSWERS "is teamclaude usable here". Three separate
    # sites need that answer and they used to encode it three different ways:
    # the devbox systemd unit and the darwin launchd wrapper both tested mere
    # FILE EXISTENCE, while opencode-config.nix's injectTeamclaudeBaseUrl tested
    # the accounts array (added in #511). File existence is the wrong test --
    # teamclaude's own `loadOrCreateConfig()` writes a default config with
    # `accounts: []` on almost any CLI invocation, including at the top of
    # `teamclaude login` BEFORE the OAuth flow, so an aborted login leaves a file
    # that passes it while the server exits 1 and respawns forever. Shipping the
    # predicate as a binary means the next person cannot bring back a fourth
    # spelling.
    #
    # Node, not jq: node is already a pinned dependency here and is the same
    # parser teamclaude itself uses, so the check cannot disagree with the server
    # about what the config says.
    #
    # A FAILURE OF THE CHECK ITSELF ALSO READS AS "not seeded". If this binary
    # were missing or broken, systemd reports exit 203 and still SKIPS the unit
    # (Result=success), and the darwin wrapper's `|| exit 0` does the same. That
    # is the safe direction -- it cannot crash-loop -- but it does mean a broken
    # predicate looks exactly like an unseeded host. The store path is pinned
    # into the unit, so the GC cannot cause it.
    #
    # EXIT CODES ARE LOAD-BEARING. systemd's ExecCondition treats 1-254 as
    # "skip the unit cleanly" but 255 (and signals) as "the unit FAILED", so
    # every path here must land in 1-254. The catch-all is what guarantees that:
    # an unreadable file, malformed JSON or a surprise exception all become 1,
    # never an uncaught throw.
    cat > "$out/bin/teamclaude-seeded" <<'SEEDED'
#!/bin/sh
exec ${nodejs}/bin/node -e '
  try {
    const p = process.env.TEAMCLAUDE_CONFIG
      || ((process.env.XDG_CONFIG_HOME || (process.env.HOME + "/.config")) + "/teamclaude.json");
    const c = JSON.parse(require("fs").readFileSync(p, "utf8"));
    process.exit(Array.isArray(c.accounts) && c.accounts.length > 0 ? 0 : 1);
  } catch (e) {
    process.exit(1);
  }
'
SEEDED
    chmod +x "$out/bin/teamclaude-seeded"

    runHook postInstall
  '';

  meta = {
    description = "Multi-account Claude Max proxy with automatic quota-based rotation";
    homepage = "https://github.com/KarpelesLab/teamclaude";
    license = lib.licenses.mit;
    mainProgram = "teamclaude";
    platforms = lib.platforms.unix;
  };
}
