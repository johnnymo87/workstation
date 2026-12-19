-- Unit tests for stallwatch_picker/spec.lua (pure presentation).
-- Driven via `nvim --clean -l assets/nvim/test-stallwatch-picker-spec.lua`.
--
-- SYNTHETIC DATA ONLY (public repo): programs alpha/beta, invented text.

local N = 0
local function check(cond, msg) N = N + 1; assert(cond, msg) end

-- Preload the REAL switcher modules spec.lua reuses, so a change to the
-- switcher's glyphs/ages breaks these tests instead of drifting past them.
local ss_model = loadfile("assets/nvim/lua/user/session_switcher/model.lua")()
package.preload["user.session_switcher.model"] = function() return ss_model end
local ss_spec = loadfile("assets/nvim/lua/user/session_switcher/spec.lua")()
package.preload["user.session_switcher.spec"] = function() return ss_spec end

local model = loadfile("assets/nvim/lua/user/stallwatch_picker/model.lua")()
package.preload["user.stallwatch_picker.model"] = function() return model end
local spec = loadfile("assets/nvim/lua/user/stallwatch_picker/spec.lua")()

local f = assert(io.open("assets/nvim/stallwatch-picker-fixture.json", "r"))
local doc = vim.json.decode(f:read("*a"), { luanil = { object = true } })
f:close()

local NOW = model.iso_ms("2026-01-01T12:00:00+00:00")
local prows = model.program_rows(doc)

-- 1. PROGRAM ROW TEXT.
do
  local a = spec.program_display(prows[1], NOW)
  check(a == "? alpha · 4 open (1 decision, 1 blocker, 1 follow_up, 1 info)",
    "alpha row text (no stale checked clause), got: " .. a)
  check(not a:find("checked", 1, true), "stale checked clause dropped from Screen 1 row")
  check(not a:find(spec.NOT_ARMED_MARK, 1, true) and not a:find(spec.NOT_ENABLED_MARK, 1, true),
    "armed+enabled program carries no marker")
  local b = spec.program_display(prows[2], NOW)
  check(b:find("^○ beta · 1 open %(1 stalled%)") ~= nil, "beta counts, got: " .. b)
  check(not b:find("checked", 1, true), "null last tick -> no 'checked' clause")
  check(b:find(spec.NOT_ARMED_MARK, 1, true) ~= nil, "not armed -> log-only marker")
  check(b:find(spec.NOT_ENABLED_MARK, 1, true) ~= nil, "not enabled -> disabled marker")
  check(spec.program_display({ tag = "alpha", armed = true, enabled = true, counts = { total = 0, by_kind = {} } }, NOW)
    == "alpha · 0 open", "zero items -> '0 open', no parentheses")
  check(spec.program_display({ tag = "alpha", counts = { total = 0, by_kind = {} } }, NOW) == "alpha · 0 open",
    "missing armed/enabled -> blank, not a marker")
  check(spec.program_ordinal(prows[1]) == "alpha", "program ordinal is the tag")

  -- Hardening: vim.NIL and malformed inputs tolerated.
  check(spec.program_display(nil, NOW) == "(unnamed) · 0 open", "nil prow -> defaults safely")
  check(spec.program_display(vim.NIL, NOW) == "(unnamed) · 0 open", "vim.NIL prow -> defaults safely")
  check(spec.program_display({ tag = vim.NIL, counts = vim.NIL, armed = vim.NIL, enabled = vim.NIL, last_tick_ms = vim.NIL }, NOW)
    == "(unnamed) · 0 open", "vim.NIL fields render blank, never crash")
  check(spec.program_display({ tag = "gamma", armed = "false", enabled = 0 }, NOW) == "gamma · 0 open",
    "non-boolean falsey armed/enabled -> no markers")
  check(spec.program_display({ tag = "delta", armed = false, enabled = false }, NOW) == "delta · 0 open [log-only] [disabled]",
    "explicit false -> markers")
  check(spec.WAKE_PENDING_MARK == "⏳", "WAKE_PENDING_MARK is ⏳")
  check(spec.program_display({ tag = "p_wake", counts = { total = 0, by_kind = {} }, wake_pending = true }, NOW)
    == "p_wake · 0 open ⏳", "wake_pending -> ⏳ marker")
  check(spec.program_display({ tag = "p_run", counts = { total = 0, by_kind = {} }, last_run_ms = NOW - 3 * 3600000 }, NOW)
    == "p_run · 0 open · ran 3h ago", "last_run_ms -> 'ran 3h ago'")
  check(spec.program_display({
    tag = "p_all",
    counts = { total = 0, by_kind = {} },
    last_tick_ms = NOW - 12 * 60000,
    last_run_ms = NOW - 3 * 3600000,
    wake_pending = true,
  }, NOW) == "p_all · 0 open · ran 3h ago ⏳", "combined ran and wake_pending (no checked)")
  check(spec.program_display({ tag = "p_dis", counts = { total = 0, by_kind = {} }, armed = false, enabled = false, wake_pending = true }, NOW)
    == "p_dis · 0 open [log-only] [disabled] ⏳", "wake_pending with disabled markers")
  check(spec.program_display({ tag = "p_none", counts = { total = 0, by_kind = {} }, wake_pending = false, last_run_ms = nil }, NOW)
    == "p_none · 0 open", "false wake_pending and nil last_run_ms unchanged")
  check(spec.program_display({ tag = "p_nil", counts = { total = 0, by_kind = {} }, wake_pending = vim.NIL, last_run_ms = vim.NIL }, NOW)
    == "p_nil · 0 open", "vim.NIL wake_pending and last_run_ms unchanged")
  check(spec.program_ordinal(nil) == "", "nil prow ordinal -> empty string")
  check(spec.program_ordinal(vim.NIL) == "", "vim.NIL prow ordinal -> empty string")
  check(spec.program_ordinal({ tag = vim.NIL }) == "", "vim.NIL tag ordinal -> empty string")
  check(spec.program_ordinal({ tag = 123 }) == "", "non-string tag ordinal -> empty string")

  -- Multi-line tag has newlines collapsed to a single space.
  local ml_prog = spec.program_display({ tag = "alpha\ncore\r\nservice", counts = { total = 0, by_kind = {} } }, NOW)
  check(ml_prog == "alpha core service · 0 open", "multi-line tag has newlines collapsed, got: " .. ml_prog)
  check(not ml_prog:find("[\r\n]"), "program_display contains no newlines")

  check(spec.counts_text(nil) == "0 open", "nil counts -> 0 open")
  check(spec.counts_text(vim.NIL) == "0 open", "vim.NIL counts -> 0 open")
  check(spec.counts_text({ total = vim.NIL, by_kind = vim.NIL }) == "0 open", "vim.NIL fields in counts -> 0 open")
  check(spec.counts_text({ total = 2, by_kind = { vim.NIL, { n = vim.NIL, kind = vim.NIL }, { n = 1, kind = "blocker" } } })
    == "2 open (0 unknown, 1 blocker)", "malformed by_kind elements tolerated")
end

-- 2. SESSION ROW TEXT: badge, reused glyph, title, dir, age, dir-gone mark.
local by_id = model.index_rows({
  { id = "goose:20990101_11", pigeon_session_id = "gse_fixture_a1", title = "A1 from CLI", directory = "/fixture/alpha/one", effective_state = "blocked", lastActivity = NOW - 180000, dir_missing = false },
})
local flagged = model.flagged_rows(prows[1], by_id)
local gone_row = {
  id = "ses_fixture_gone",
  title = "ses_fixture_gone",
  directory = "/fixture/gone",
  badge_kind = "info",
  joined = false,
  dir_missing = true,
  items = { prows[1].items[4] },
}
do
  local a1 = spec.session_display(flagged[1], NOW)
  check(a1 == "[decision] · " .. ss_spec.GLYPHS.blocked .. " A1 from CLI │ one │ 3m", "joined flagged row, got: " .. a1)
  local gone = spec.session_display(gone_row, NOW)
  check(gone == "[info] ·   ses_fixture_gone │ gone │ " .. ss_spec.DIR_MISSING_MARK,
    "unjoined row: blank glyph and age, dir-gone mark, got: " .. gone)
  check(not gone:find(ss_spec.GLYPHS.unknown, 1, true), "unjoined row does NOT claim the unknown glyph")
  local rest = spec.session_display({ id = "ses_fixture_t1", title = "Tagged one", directory = "/x/t1", effective_state = "idle", lastActivity = NOW, joined = true, items = {} }, NOW)
  check(rest == ss_spec.GLYPHS.idle .. " Tagged one │ t1 │ now", "unflagged all-view row has no badge, got: " .. rest)
  check(spec.session_ordinal(flagged[1]) == "A1 from CLI one", "ordinal = title + dir basename only")
  check(not spec.session_ordinal(flagged[1]):find("decision", 1, true), "badge kept out of the ordinal")
  check(spec.session_display(nil, NOW):find("(untitled)", 1, true) ~= nil, "nil row does not crash")

  -- Hardening: vim.NIL and malformed row fields.
  check(spec.session_display(vim.NIL, NOW):find("(untitled)", 1, true) ~= nil, "vim.NIL row does not crash")
  check(spec.session_display({ id = "ses_nil", title = vim.NIL, directory = vim.NIL, dir_missing = vim.NIL }, NOW)
    == "  ses_nil │ (no dir) │", "vim.NIL fields in row render blank / fallback")
  check(spec.session_display({ id = "ses_dir", dir_missing = false }, NOW) == "  ses_dir │ (no dir) │",
    "dir_missing false -> no dir gone mark")
  check(spec.session_ordinal(nil) == " (no dir)", "nil session ordinal")
  check(spec.session_ordinal(vim.NIL) == " (no dir)", "vim.NIL session ordinal")
  check(spec.session_ordinal({ id = vim.NIL, title = vim.NIL, directory = vim.NIL }) == " (no dir)",
    "vim.NIL fields session ordinal")
  check(spec.badge(nil) == "", "nil badge -> empty")
  check(spec.badge(vim.NIL) == "", "vim.NIL badge -> empty")
  check(spec.badge({ badge_kind = vim.NIL }) == "", "vim.NIL badge_kind -> empty")

  -- Multi-line title in session_display has newlines collapsed to a single space.
  local ml_sess = spec.session_display({ id = "s1", title = "First line\nSecond line\r\nThird line", directory = "/x/y" }, NOW)
  check(ml_sess:find("First line Second line Third line", 1, true) ~= nil,
    "multi-line session title has newlines collapsed, got: " .. ml_sess)
  check(not ml_sess:find("[\r\n]"), "session_display contains no newlines")

  -- row.joined == true check (vim.NIL is truthy, must be treated as unjoined).
  local nil_joined = spec.session_display({
    id = "s_nil_joined",
    joined = vim.NIL,
    lastActivity = NOW,
    effective_state = "blocked",
  }, NOW)
  check(not nil_joined:find(ss_spec.GLYPHS.blocked, 1, true), "joined = vim.NIL does not render state glyph")
  check(not nil_joined:find(ss_spec.GLYPHS.unknown, 1, true), "joined = vim.NIL does not render unknown glyph")
  check(not nil_joined:find("?", 1, true), "joined = vim.NIL does not render ? age")
  check(nil_joined == "  s_nil_joined │ (no dir) │", "joined = vim.NIL treated as unjoined, got: " .. nil_joined)
end

-- 3. PREVIEWERS.
do
  -- Fixture predates top_fingerprint/top: falls back to the first item.
  local lines = spec.program_preview_lines(prows[1])
  local text = table.concat(lines, "\n")
  check(lines[1] == "[decision] Pick option one or option two for the widget. (new)", "fallback top = first item, got: " .. lines[1])
  check(text:find("    - Fixture A1 (item title)", 1, true) ~= nil, "top item names its sessions")
  check(not text:find("[blocker]", 1, true) and not text:find("[info]", 1, true), "only the top item is shown")
  check(not text:find("why:", 1, true), "no top_reason -> no why line")
  check(lines[#lines] == "+3 more open (3 new)", "more line counts new+changed others, got: " .. lines[#lines])
  check(lines[#lines - 1] == "", "blank line before the more line")
  for _, l in ipairs(lines) do
    check(not l:find("\n", 1, true), "no preview line contains a newline")
  end

  -- stall-watch's pick wins over contract order; why line shown.
  local picked = model.program_rows({ programs = { {
    tag = "gamma", top_fingerprint = "fp-g2", top_reason = "Unblocks\ntwo others",
    items = {
      { fingerprint = "fp-g1", kind = "decision", text = "First.", status = "still_open", sessions = {} },
      { fingerprint = "fp-g2", kind = "info", text = "Picked.", status = "still_open", top = true,
        sessions = { { id = "ses_fixture_g", title = "G" } } },
      { fingerprint = "fp-g3", kind = "info", text = "Third.", status = "still_open", sessions = {} },
    } } } })[1]
  local pl = spec.program_preview_lines(picked)
  check(pl[1] == "[info] Picked.", "top_fingerprint item shown first, got: " .. pl[1])
  check(pl[2] == "    - G", "top item's session listed")
  check(pl[3] == "why: Unblocks two others", "why line, newlines collapsed, got: " .. tostring(pl[3]))
  check(pl[#pl] == "+2 more open", "no fresh others -> no (M new), got: " .. pl[#pl])
  local bl = spec.program_preview_lines(prows[2])
  check(bl[#bl] == "why: Synthetic reason: oldest ask in the program.", "fixture beta: why line from top_reason, got: " .. bl[#bl])
  local solo = spec.program_preview_lines({ items = { { kind = "info", text = "Only." } } })
  check(#solo == 1 and solo[1] == "[info] Only.", "single item -> no more line")

  -- Real model-produced row for a1 carries BOTH its needs_you decision AND
  -- its stale blocker for the previewer, even though pinning/badge used needs_you_fps.
  local s0 = spec.session_preview_lines(flagged[1])
  local stext = table.concat(s0, "\n")
  check(stext:find("[blocker] Waiting on a credential for the gadget. (changed: text reworded) (stale)", 1, true) ~= nil,
    "changed + what_changed + stale marks")
  check(table.concat(spec.session_preview_lines(gone_row), "\n"):find("[info] A deleted session was mentioned.\n       Second line of the note. (new)", 1, true) ~= nil,
    "multi-line text split and indented; marks on the last line")
  check(spec.program_preview_lines({ items = {} })[1] == "(no open items)", "empty program preview")

  local s = spec.session_preview_lines(flagged[1])
  check(#s == 3 and s[1]:find("^%[decision%]") and s[3]:find("^%[blocker%]"), "session preview: every item naming it")
  check(not table.concat(s, "\n"):find("    - ", 1, true), "session preview does not list sessions")
  check(spec.session_preview_lines({ items = {} })[1]:find("no open items", 1, true) ~= nil, "unflagged session preview")

  -- Hardening: vim.NIL and nil handling in previews.
  check(spec.program_preview_lines(nil)[1] == "(no open items)", "nil prow preview")
  check(spec.program_preview_lines(vim.NIL)[1] == "(no open items)", "vim.NIL prow preview")
  check(spec.program_preview_lines({ items = vim.NIL })[1] == "(no open items)", "vim.NIL items preview")
  check(spec.session_preview_lines(nil)[1] == "(no open items name this session)", "nil row preview")
  check(spec.session_preview_lines(vim.NIL)[1] == "(no open items name this session)", "vim.NIL row preview")
  check(spec.session_preview_lines({ items = vim.NIL })[1] == "(no open items name this session)", "vim.NIL row items preview")

  local nil_item_lines = spec.program_preview_lines({ items = {
    { kind = vim.NIL, text = vim.NIL, status = vim.NIL, what_changed = vim.NIL, stale = vim.NIL,
      sessions = { { id = vim.NIL, title = vim.NIL } } }
  } })
  check(nil_item_lines[1] == "[?] ", "nil item fields format safely")
  check(nil_item_lines[2] == "    - ?", "nil session fields format safely")

  check(spec.item_marks(nil) == "", "nil item_marks")
  check(spec.item_marks(vim.NIL) == "", "vim.NIL item_marks")
  check(spec.item_marks({ status = "changed", what_changed = vim.NIL }) == "(changed)", "changed without what_changed")
  check(spec.item_marks({ status = "changed", what_changed = "" }) == "(changed)", "changed with empty what_changed")
  check(spec.item_marks({ status = "changed", what_changed = "text\nreworded\r\nagain" })
    == "(changed: text reworded again)", "multi-line what_changed has newlines collapsed")
  check(spec.item_marks({ stale = vim.NIL }) == "", "stale vim.NIL -> no mark")

  local ml_prev = spec.program_preview_lines({
    items = {
      {
        kind = "decision",
        text = "Item with multi-line what_changed",
        status = "changed",
        what_changed = "split\nover\r\nlines",
        sessions = {
          { id = "ses_ml", title = "Multi\nLine\r\nSession Title" },
        },
      },
    },
  })
  check(ml_prev[1]:find("%(changed: split over lines%)") ~= nil,
    "multi-line what_changed in preview line, got: " .. ml_prev[1])
  check(ml_prev[2] == "    - Multi Line Session Title",
    "multi-line session title in preview line, got: " .. ml_prev[2])
  for _, l in ipairs(ml_prev) do
    check(not l:find("[\r\n]"), "no preview line contains carriage return or newline")
  end
end

-- 4. TITLES.
do
  check(spec.programs_title({}) == "Stall-watch programs  <C-o> coordinator", "programs title")
  check(spec.programs_title({ "x", "y" }) == "Stall-watch programs  <C-o> coordinator [⚠ 2]", "programs title warns")
  check(spec.sessions_title("alpha", "needs-you", {}) == "alpha · needs-you", "needs-you title")
  check(spec.sessions_title("alpha", "all", { "x" }) == "alpha · all tagged [⚠ 1]", "all title warns")
  check(spec.digest_title(NOW - 3600000, NOW) == "stall-watch digest · 1h old", "digest title age")
  check(spec.digest_title(nil, NOW) == "stall-watch digest", "digest title without mtime")

  -- Hardening: vim.NIL and nil title handling.
  check(spec.programs_title(nil) == "Stall-watch programs  <C-o> coordinator", "nil warnings")
  check(spec.programs_title(vim.NIL) == "Stall-watch programs  <C-o> coordinator", "vim.NIL warnings")
  check(spec.sessions_title(nil, nil, nil) == "(unnamed) · needs-you", "nil sessions_title")
  check(spec.sessions_title(vim.NIL, vim.NIL, vim.NIL) == "(unnamed) · needs-you", "vim.NIL sessions_title")
  check(spec.digest_title(vim.NIL, NOW) == "stall-watch digest", "vim.NIL mtime")
  check(spec.digest_title(NOW, vim.NIL) == "stall-watch digest · ? old", "vim.NIL now_ms")
end

-- 5. CURSOR RESTORE vs sorting_strategy = "descending" (the pin the design asks for).
do
  local o = spec.programs_picker_opts(prows, "beta")
  check(o.sorting_strategy == "descending", "inherits the switcher's descending strategy")
  check(o.sorting_strategy == ss_spec.picker_opts().sorting_strategy, "same strategy object as the switcher")
  check(o.default_selection_index == 2,
    "index is the RESULTS position (2 for beta), NOT inverted for descending; telescope's get_row does that")
  check(o.selection_strategy == "closest", "index applies only on an empty prompt")
  check(type(o.tiebreak) == "function" and o.tiebreak() == false, "order-preserving tiebreak kept")
  local fresh = spec.programs_picker_opts(prows, nil)
  check(fresh.default_selection_index == nil and fresh.selection_strategy == nil, "first open: no forced selection")
  check(spec.programs_picker_opts(prows, "no-such").default_selection_index == nil, "unknown tag -> no index")
  check(spec.sessions_picker_opts().sorting_strategy == "descending", "Screen 2 uses the same ordering controls")
  check(spec.programs_picker_opts(prows, nil).wrap_results == true, "Screen 1 wraps result rows")
  check(spec.sessions_picker_opts().wrap_results == true, "Screen 2 wraps result rows")
  check(require("user.session_switcher.spec").picker_opts().wrap_results == nil, "switcher opts untouched")

  -- Hardening: nil/vim.NIL options handling.
  check(spec.programs_picker_opts(nil, nil).sorting_strategy == "descending", "nil prows picker opts")
  check(spec.programs_picker_opts(vim.NIL, vim.NIL).sorting_strategy == "descending", "vim.NIL prows picker opts")
  check(spec.selection_index(prows, vim.NIL) == nil, "vim.NIL tag selection index")
  check(spec.selection_index(vim.NIL, "beta") == nil, "vim.NIL prows selection index")
end

-- 6. COORDINATOR PRESENTATION (Task 3).
do
  local now = 1000 * 3600 * 10
  local function disp(state) return spec.program_display({ tag = "alpha", counts = { total = 0, by_kind = {} }, coord = { state = state } }, now) end
  check(disp("live"):sub(1, #"● ") == "● ", "live marker leads the row")
  check(disp("dir_missing"):sub(1, #"✗ ") == "✗ ", "dir_missing marker")
  check(disp("unresolved"):sub(1, #"? ") == "? ", "unresolved marker")
  check(disp("none"):sub(1, #"○ ") == "○ ", "none marker")
  check(disp("unsupported"):sub(1, #"○ ") == "○ ", "unsupported marker")
  check(spec.program_display({ tag = "alpha" }, now):sub(1, 5) == "alpha", "no coord -> no marker, row unchanged")
  check(spec.programs_title({}):find("<C%-o> coordinator", 1, false) ~= nil, "title advertises <C-o>")
  check(spec.coord_absent_message("alpha", "none"):find("no coordinator session bound for alpha", 1, true) ~= nil, "none message")
  check(spec.coord_absent_message("alpha", "unsupported"):find("does not report coordinators", 1, true) ~= nil, "unsupported message")
end

-- Triage Brief previewer (Option A): status strip, NEEDS YOU, ALERTS FIRING, LIVE WORKERS, LAST UPDATE + quiet tick, footer.
do
  check(spec.PREVIEW_TITLE == "Program brief", "preview title is 'Program brief'")

  local live_prow = {
    tag = "alpha",
    last_run_ms = NOW - 10 * 60000,
    coord = {
      state = "live",
      goose_id = "20990101_1",
      row = { effective_state = "idle", unread_state = "counted", unread = 4, lastActivity = NOW - 5 * 60000 },
    },
    items = prows[1].items,
    top = prows[1].top,
    top_reason = "Top urgent decision.",
    brief = {
      last_update = { text = "Synthetic update line 1.\nLine 2.", at = "2026-01-01T11:50:00+00:00" },
      quiet_tick = { text = "Nothing new in this wake.", at = "2026-01-01T11:58:00+00:00" },
      open_alerts = {
        total = 2,
        novel = 1,
        known = 1,
        other = 0,
        top = {
          { kind = "datadog", disposition = "novel", label = "dd:mon1", events = 3, last_at = "2026-01-01T11:55:00+00:00" },
        },
      },
      completions = {
        { reason = "PR #10 shipped", at = "2026-01-01T10:00:00+00:00" },
      },
      spend_today_usd = 2.5,
    },
  }
  local workers = {
    { row = { id = "goose:w1", effective_state = "working", title = "Active worker" }, active = true, end_kind = nil },
    { row = { id = "goose:w2", effective_state = "idle", title = "Stalled worker", lastActivity = NOW - 3600000 }, active = false, end_kind = "tool_only" },
  }
  local lines = spec.program_brief_lines(live_prow, NOW, workers)
  local body = table.concat(lines, "\n")

  check(lines[1] == "alpha · idle · 4 unread · ran 10m ago · ~$2.50 today · ⚠ 2 alerts (1 novel)",
    "status strip, got: " .. lines[1])
  check(body:find("NEEDS YOU\n", 1, true) ~= nil, "NEEDS YOU header (top_reason pins to top item)")
  check(body:find("why: Top urgent decision.", 1, true) ~= nil, "top_reason shown under top item")
  check(body:find("ALERTS FIRING %(2 open: 1 novel, 1 known%)") ~= nil, "ALERTS FIRING header")
  check(body:find("novel: dd:mon1 %(3x%)") ~= nil, "top alert row")
  check(body:find("LIVE WORKERS %(2%)") ~= nil, "LIVE WORKERS header")
  check(body:find("working · Active worker", 1, true) ~= nil, "active worker line without end_kind")
  check(body:find("idle 1h · Stalled worker %[ended tool_only%]") ~= nil, "stalled worker line with end_kind")
  check(body:find("LAST UPDATE %(10m ago%)") ~= nil, "LAST UPDATE header with age")
  check(body:find("Synthetic update line 1.", 1, true) ~= nil, "last update body")
  check(body:find("quiet tick 2m ago: Nothing new in this wake.", 1, true) ~= nil, "dim quiet tick line")
  check(body:find("Shipped %(24h%): PR #10 shipped") ~= nil, "Shipped (24h) line")
  check(body:find("%+1 blocker, 1 follow_up, 1 info") ~= nil, "footer counts remaining items across all kinds")

  -- No line/character truncation: long multi-line LAST UPDATE and long quiet_tick render in full.
  local long_lines = {}
  for i = 1, 20 do
    table.insert(long_lines, string.format("Update line %02d with full text preserved", i))
  end
  local long_quiet = "Nothing new in this wake. " .. string.rep("detail ", 30) .. "end-marker."
  local full_prow = {
    tag = "longprog",
    coord = {
      state = "live",
      goose_id = "20990101_2",
      row = { effective_state = "working", unread_state = "counted", unread = 0 },
    },
    items = {},
    brief = {
      last_update = { text = table.concat(long_lines, "\n"), at = "2026-01-01T11:50:00+00:00" },
      quiet_tick = { text = long_quiet, at = "2026-01-01T11:58:00+00:00" },
    },
  }
  local full_out = spec.program_brief_lines(full_prow, NOW, {})
  local full_body = table.concat(full_out, "\n")
  check(full_out[1] == "longprog · working · 0 unread", "live working coord status strip, got: " .. full_out[1])
  check(full_body:find("Update line 01 with full text preserved", 1, true) ~= nil, "first line of long update present")
  check(full_body:find("Update line 20 with full text preserved", 1, true) ~= nil, "20th line of long update present (not clipped at 8 lines)")
  check(not full_body:find("\n…\n", 1, true), "no ellipsis truncation line in LAST UPDATE")
  check(full_body:find("end-marker.", 1, true) ~= nil, "long quiet_tick rendered in full without clipping")

  -- Degrades gracefully when brief is nil/missing (older items.sh) and when no items need user.
  local quiet_lines = spec.program_brief_lines({ tag = "empty", coord = { state = "none" }, items = {} }, NOW, {})
  local quiet_body = table.concat(quiet_lines, "\n")
  check(quiet_lines[1] == "empty · no coord", "missing brief still renders status strip, got: " .. quiet_lines[1])
  check(quiet_body:find("Nothing waiting on you", 1, true) ~= nil, "empty items -> Nothing waiting on you")
  local unres_lines = spec.program_brief_lines({ tag = "ghost", coord = { state = "unresolved", goose_id = "20990101_9" }, items = {} }, NOW, {})
  check(unres_lines[1] == "ghost · coord ?", "unresolved coord shows coord ?, got: " .. unres_lines[1])
  check(spec.program_brief_lines(nil, NOW, nil)[1] == "(unnamed)", "nil prow degrades safely")
end

-- ID SEARCH (workstation-klqw): what the id-mode sorter matches per row.
do
  local GSE = "gse_42ee2165-0000-4000-8000-00000000abcd"
  local coord_row = { id = "goose:20990101_1", pigeon_session_id = GSE }
  local live = { tag = "alpha", coord = { state = "live", goose_id = "20990101_1", row = coord_row } }
  local ids = spec.program_ids(live)
  check(#ids == 2 and ids[1] == "goose:20990101_1" and ids[2] == GSE,
    "a program's ids are its coordinator's row id, then its pigeon id")
  local unres = spec.program_ids({ tag = "a", coord = { state = "unresolved", goose_id = "20990101_1" } })
  check(#unres == 1 and unres[1] == "goose:20990101_1", "an unresolved coordinator still has its goose id")
  local gone = spec.program_ids({ tag = "a", coord = { state = "dir_missing", goose_id = "20990101_1", row = coord_row } })
  check(#gone == 2, "a dir-missing coordinator is still findable by id")
  check(#spec.program_ids({ tag = "a", coord = { state = "none" } }) == 0, "no coordinator, no ids")
  check(#spec.program_ids({ tag = "a" }) == 0, "no coord field, no ids")
  check(#spec.program_ids(nil) == 0, "nil prow, no ids")
  check(#spec.program_ids({ coord = { state = "live", goose_id = vim.NIL } }) == 0, "vim.NIL goose id, no ids")

  local srow = { id = "goose:20990101_9", pigeon_session_id = GSE, title = "W" }
  local sids = spec.session_ids(srow)
  check(#sids == 2 and sids[1] == "goose:20990101_9" and sids[2] == GSE, "a worker's ids: row id, pigeon id")
  check(spec.session_ids({ id = "ses_x" })[1] == "ses_x", "an opencode worker's id is its ses_ id")

  -- The ordinals are UNCHANGED: ids are matched in id mode, never fuzzily.
  check(spec.program_ordinal(live) == "alpha", "program ordinal still the tag only (no id)")
  check(not spec.session_ordinal(srow):find("gse_", 1, true) and not spec.session_ordinal(srow):find("goose:", 1, true),
    "session ordinal carries no id")
end

print("LUA_TEST_OK " .. N)
