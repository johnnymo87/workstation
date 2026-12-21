-- Unit tests for stallwatch_picker/model.lua (pure).
-- Driven via `nvim --clean -l assets/nvim/test-stallwatch-picker-model.lua`.
--
-- SYNTHETIC DATA ONLY. This repo is public and the stall-watcher is private:
-- programs are `alpha`/`beta`, text is invented, ids are goose:*, gse_*, ses_*.

local N = 0
local function check(cond, msg) N = N + 1; assert(cond, msg) end

local model = loadfile("assets/nvim/lua/user/stallwatch_picker/model.lua")()

local function read_fixture()
  local f = assert(io.open("assets/nvim/stallwatch-picker-fixture.json", "r"))
  local s = f:read("*a")
  f:close()
  -- Same decode options source.lua uses: JSON null -> Lua nil.
  return vim.json.decode(s, { luanil = { object = true } })
end

local doc = read_fixture()

-- CLI rows, in oc-session-list order. gse_fixture_arch (archived) and
-- ses_fixture_gone (deleted) are ABSENT, exactly as the CLI drops them.
-- goose:20990101_a2 is automated (lgtm origin): it must still appear.
local CLI_ROWS = {
  { id = "goose:20990101_t1", title = "Tagged one", directory = "/fixture/alpha/t1", effective_state = "idle", lastActivity = 1000, dir_missing = false, automated = false },
  { id = "goose:20990101_a2", pigeon_session_id = "gse_fixture_a2", title = "A2 from CLI", directory = "/fixture/alpha/two", effective_state = "working", lastActivity = 2000, dir_missing = false, automated = true, anchor_msg_id = "msg_fixture1" },
  { id = "goose:20990101_a1", pigeon_session_id = "gse_fixture_a1", title = "A1 from CLI", directory = "/fixture/alpha/one", effective_state = "blocked", lastActivity = 3000, dir_missing = true, automated = false },
  { id = "goose:20990101_b1", pigeon_session_id = "gse_fixture_b1", title = "B1 from CLI", directory = "/fixture/beta/one", effective_state = "idle", lastActivity = 4000, dir_missing = false, automated = false },
  { id = "goose:20990101_t2", title = "Tagged two", directory = "/fixture/alpha/t2", effective_state = "idle", lastActivity = 5000, dir_missing = false, automated = false },
}
local TAGGED = {
  alpha = { "goose:20990101_t1", "goose:20990101_a1", "goose:20990101_t2" },
  beta = { "goose:20990101_b1" },
}

local function ids(rows)
  local out = {}
  for _, r in ipairs(rows) do table.insert(out, r.id) end
  return table.concat(out, ",")
end

-- 1. FIELD PRESENCE: every field the picker reads exists in the fixture.
--    Contract drift must be a deliberate fixture edit, not a silent blank.
do
  local function present(node, segs, i)
    if i > #segs then return node ~= nil and node ~= vim.NIL end
    local seg = segs[i]
    local each = seg:sub(-2) == "[]"
    local key = each and seg:sub(1, -3) or seg
    local child = type(node) == "table" and node[key] or nil
    if each then
      if type(child) ~= "table" then return false end
      for _, el in ipairs(child) do
        if present(el, segs, i + 1) then return true end
      end
      return false
    end
    return present(child, segs, i + 1)
  end
  check(#model.READS > 0, "model.READS is non-empty")
  for _, path in ipairs(model.READS) do
    local segs = vim.split(path, ".", { plain = true })
    check(present(doc, segs, 1), "fixture carries a non-null value for read field " .. path)
  end
  check(not present({ a = vim.NIL }, { "a" }, 1), "present rejects vim.NIL")
end

-- 2. KIND ORDER mirrors the contract, and unknown kinds rank last.
do
  check(table.concat(model.KIND_ORDER, ">") == "decision>blocker>error>stalled>follow_up>declared_wait>info",
    "KIND_ORDER is the contract order")
  check(model.kind_rank("decision") < model.kind_rank("info"), "decision outranks info")
  check(model.kind_rank("brand_new_kind") > model.kind_rank("info"), "unknown kind ranks after info")
  check(model.kind_rank(nil) > model.kind_rank("info"), "nil kind ranks after info")
end

-- 3. ISO timestamps -> epoch ms, independent of the local zone.
do
  check(model.iso_ms("2026-01-01T00:00:00+00:00") == 1767225600000, "UTC midnight")
  check(model.iso_ms("2026-01-01T00:00:00Z") == 1767225600000, "Z suffix")
  check(model.iso_ms("2026-01-01T02:00:00+02:00") == 1767225600000, "positive offset")
  check(model.iso_ms("2025-12-31T19:00:00-05:00") == 1767225600000, "negative offset")
  check(model.iso_ms("2026-01-01T00:00:00.250000+00:00") == 1767225600250, "fractional seconds")
  check(model.iso_ms("2024-03-01T00:00:00+00:00") == 1709251200000, "leap-year March 1st")
  check(model.iso_ms(nil) == nil, "nil -> nil")
  check(model.iso_ms("yesterday") == nil, "garbage -> nil")
  check(model.iso_ms("2026-01-01T00:00:00123+00:00") == nil, "fraction without dot -> nil")
  check(model.iso_ms("2026-01-01T00:00:00.+00:00") == nil, "dot without digits -> nil")
  check(model.iso_ms("2026-01-01T00:00:00.abc+00:00") == nil, "malformed fractional -> nil")
  check(model.iso_ms("2026-01-01T00:00:00+25:00") == nil, "malformed timezone offset hour -> nil")
  check(model.iso_ms("2026-01-01T00:00:00+00:60") == nil, "malformed timezone offset minute -> nil")
  check(model.iso_ms("2026-01-01T00:00:00trailing") == nil, "trailing garbage -> nil")
end

-- 4. PROGRAM ROWS keep source order and carry counts and needs_you_fps.
local prows = model.program_rows(doc)
do
  check(#prows == 2, "two programs")
  check(prows[1].tag == "alpha" and prows[2].tag == "beta", "source order kept (alpha, beta)")
  check(prows[1].counts.total == 4, "alpha has 4 open items")
  local kinds = {}
  for _, kn in ipairs(prows[1].counts.by_kind) do table.insert(kinds, kn.kind .. "=" .. kn.n) end
  check(table.concat(kinds, ",") == "decision=1,blocker=1,follow_up=1,info=1", "alpha counts in kind order, got " .. table.concat(kinds, ","))
  check(prows[1].last_tick_ms == model.iso_ms("2026-01-01T11:48:00.000000+00:00"), "last tick parsed")
  check(prows[2].last_tick_ms == nil, "null last tick -> nil, not a crash")
  check(prows[2].armed == false and prows[2].enabled == false, "armed/enabled carried")
  check(#model.program_rows({ version = 1, programs = {} }) == 0, "zero programs -> zero rows")
  check(#model.program_rows(nil) == 0, "nil doc -> zero rows")
  local odd = model.program_rows({ programs = { { tag = "alpha" } } })
  check(#odd == 1 and odd[1].counts.total == 0 and #odd[1].items == 0, "missing items tolerated")

  -- needs_you_fps parsed on prows
  check(type(prows[1].needs_you_fps) == "table" and prows[1].needs_you_fps[1] == "fp-alpha-decision",
    "alpha carries needs_you_fps")
  check(type(prows[2].needs_you_fps) == "table" and prows[2].needs_you_fps[1] == "fp-beta-stalled",
    "beta carries needs_you_fps")

  -- needs_you_fps normalization in program_rows
  local ny_test = model.program_rows({ programs = {
    { tag = "p1", needs_you_fps = { "fp1" } },
    { tag = "p2", needs_you_fps = {} },
    { tag = "p3", needs_you_fps = vim.NIL },
    { tag = "p4" },
    { tag = "p5", needs_you_fps = "not a table" },
    { tag = "p6", needs_you_fps = { key = "not a list" } },
  } })
  check(type(ny_test[1].needs_you_fps) == "table" and #ny_test[1].needs_you_fps == 1, "p1 needs_you_fps list preserved")
  check(type(ny_test[2].needs_you_fps) == "table" and #ny_test[2].needs_you_fps == 0, "p2 empty needs_you_fps preserved as {}")
  check(ny_test[3].needs_you_fps == nil, "p3 vim.NIL needs_you_fps -> nil")
  check(ny_test[4].needs_you_fps == nil, "p4 absent needs_you_fps -> nil")
  check(ny_test[5].needs_you_fps == nil, "p5 string needs_you_fps -> nil")
  check(ny_test[6].needs_you_fps == nil, "p6 dict needs_you_fps -> nil")

  -- Non-boolean armed/enabled normalized to nil.
  local bool_test = model.program_rows({ programs = {
    { tag = "gamma", armed = "yes", enabled = vim.NIL },
    { tag = "delta", armed = 1, enabled = 0 },
    { tag = "epsilon", armed = true, enabled = false },
  } })
  check(bool_test[1].armed == nil and bool_test[1].enabled == nil, "string/vim.NIL armed/enabled -> nil")
  check(bool_test[2].armed == nil and bool_test[2].enabled == nil, "number armed/enabled -> nil")
  check(bool_test[3].armed == true and bool_test[3].enabled == false, "boolean armed/enabled preserved")

  -- Defensively tolerate vim.NIL and non-table values in program_rows.
  check(#model.program_rows(vim.NIL) == 0, "vim.NIL doc -> zero rows")
  check(#model.program_rows({ programs = vim.NIL }) == 0, "vim.NIL programs -> zero rows")
  check(#model.program_rows({ programs = { vim.NIL, "string", 123 } }) == 0, "non-table programs -> zero rows")

  -- Counts only table items.
  local c = model.counts({ items = { "not a table", vim.NIL, 42, { kind = "decision" }, { kind = vim.NIL } } })
  check(c.total == 2, "counts only table items in total, got " .. c.total)
  check(#c.by_kind == 2 and c.by_kind[1].kind == "decision" and c.by_kind[1].n == 1
    and c.by_kind[2].kind == "unknown" and c.by_kind[2].n == 1,
    "by_kind counts only table items")

  -- Optional last_run_at and wake_pending carried into program rows.
  check(prows[1].last_run_at == nil and prows[1].last_run_ms == nil, "missing last_run_at -> nil")
  check(prows[1].wake_pending == false, "missing wake_pending -> false")

  local wake_test = model.program_rows({ programs = {
    { tag = "p1", last_run_at = "2026-01-01T09:00:00+00:00", wake_pending = true },
    { tag = "p2", last_run_at = vim.NIL, wake_pending = vim.NIL },
    { tag = "p3", last_run_at = "invalid", wake_pending = false },
    { tag = "p4", last_run_at = "", wake_pending = "true" },
  } })
  check(wake_test[1].last_run_at == "2026-01-01T09:00:00+00:00", "p1 last_run_at string carried")
  check(wake_test[1].last_run_ms == 1767258000000, "p1 last_run_ms parsed to epoch ms")
  check(wake_test[1].wake_pending == true, "p1 wake_pending true")
  check(wake_test[2].last_run_at == nil and wake_test[2].last_run_ms == nil, "vim.NIL last_run_at -> nil")
  check(wake_test[2].wake_pending == false, "vim.NIL wake_pending -> false")
  check(wake_test[3].last_run_at == "invalid" and wake_test[3].last_run_ms == nil, "invalid last_run_at -> ms nil")
  check(wake_test[3].wake_pending == false, "false wake_pending -> false")
  check(wake_test[4].last_run_at == nil and wake_test[4].last_run_ms == nil, "empty string last_run_at -> nil")
  check(wake_test[4].wake_pending == false, "non-boolean wake_pending -> false")
end

-- 5. FLAGGED / NEEDS_YOU ROWS: item-driven, deduped, most urgent badge, left-join, demotion partition.
local by_id = model.index_rows(CLI_ROWS)
local flagged = model.flagged_rows(prows[1], by_id)
do
  check(model.flagged_rows == model.needs_you_rows, "flagged_rows is alias of needs_you_rows")
  -- In alpha, needs_you_fps is ["fp-alpha-decision"].
  -- fp-alpha-decision names gse_fixture_a1 (dir_missing=true -> demoted) and gse_fixture_a2 (dir_missing=false -> pinned).
  -- Pinned a2 sorts first; demoted a1 is partitioned to the end.
  check(ids(flagged) == "goose:20990101_a2,goose:20990101_a1",
    "flagged order: pinned a2, then demoted a1 (dir_missing=true), got " .. ids(flagged))
  local a2 = flagged[1]
  check(a2.badge_kind == "decision", "a2 carries decision badge")
  check(#a2.items == 1, "a2 carries only the needs_you item")
  check(a2.joined == true and a2.title == "A2 from CLI", "a2 joined: CLI title wins")
  check(a2.effective_state == "working", "a2 joined: CLI state")
  check(a2.dir_missing == false, "a2 joined: dir_missing false")
  check(a2.automated == true, "automated (lgtm) session still appears in flagged view")
  check(a2.anchor_msg_id == "msg_fixture1", "joined row keeps every CLI field (anchor for the jump)")

  local a1 = flagged[2]
  check(a1.badge_kind == "decision", "a1 carries decision badge")
  check(#a1.items == 2 and a1.items[1].fingerprint == "fp-alpha-decision" and a1.items[2].fingerprint == "fp-alpha-blocker",
    "a1 carries needs_you item first plus additional open items naming it for preview, got " .. #a1.items)
  check(a1.joined == true and a1.title == "A1 from CLI", "a1 joined: CLI title wins")
  check(a1.effective_state == "blocked", "a1 joined: CLI state")
  check(a1.dir_missing == true, "a1 joined: CLI dir_missing wins over directory_exists")

  -- Passive items (fp-alpha-follow, fp-alpha-info) not in needs_you_fps produce no rows in flagged
  for _, r in ipairs(flagged) do
    check(r.id ~= "gse_fixture_arch", "archived follow_up not in needs_you_rows")
    check(r.id ~= "ses_fixture_gone", "deleted info item not in needs_you_rows")
  end

  -- Unjoined sessions in needs_you_items still render from item data alone
  local unjoined_prow = {
    needs_you_fps = { "fp-unjoined" },
    items = {
      {
        fingerprint = "fp-unjoined",
        kind = "follow_up",
        sessions = {
          { id = "gse_fixture_arch", title = "Fixture archived", directory = "/fixture/alpha/arch", directory_exists = true },
          { id = "ses_fixture_gone", title = "", directory = "/fixture/alpha/gone", directory_exists = false },
        },
      },
    },
  }
  local unjoined_rows = model.needs_you_rows(unjoined_prow, by_id)
  check(ids(unjoined_rows) == "gse_fixture_arch,ses_fixture_gone", "unjoined: healthy pinned arch, then demoted gone")
  local arch = unjoined_rows[1]
  check(arch.joined == false, "archived (CLI-dropped) session still rendered from item data")
  check(arch.title == "Fixture archived", "unjoined: item title")
  check(arch.dir_missing == false, "unjoined: directory_exists=true -> not missing")
  local gone = unjoined_rows[2]
  check(gone.title == "ses_fixture_gone", "unjoined + empty item title -> id")
  check(gone.dir_missing == true, "unjoined: directory_exists=false -> dir_missing")
  check(gone.effective_state == nil and gone.lastActivity == nil, "unjoined: no state/age invented")

  check(CLI_ROWS[3].items == nil and CLI_ROWS[3].badge_kind == nil, "join copies; CLI rows not mutated")

  -- Badge precedence regardless of item order.
  local rev = model.flagged_rows({
    needs_you_fps = { "fp-i", "fp-e", "fp-s" },
    items = {
      { fingerprint = "fp-i", kind = "info", sessions = { { id = "goose:fixture_x" } } },
      { fingerprint = "fp-e", kind = "error", sessions = { { id = "goose:fixture_x" } } },
      { fingerprint = "fp-s", kind = "stalled", sessions = { { id = "goose:fixture_x" } } },
    },
  }, {})
  check(#rev == 1 and rev[1].badge_kind == "error", "error beats stalled beats info")

  -- A session tagged to ANOTHER program still appears if this program's item names it.
  local beta_flagged = model.flagged_rows(prows[2], by_id)
  check(ids(beta_flagged) == "goose:20990101_b1,goose:20990101_a2", "beta flags b1 then a2 (tagged alpha)")
  check(#model.flagged_rows(prows[2], nil) == 2, "no CLI rows at all -> flagged view still built")

  -- Missing optional fields tolerated.
  local sparse = model.flagged_rows({
    needs_you_fps = { "fp-s" },
    items = { { fingerprint = "fp-s", sessions = { { id = "goose:s" }, {}, { id = "" } } } },
  }, {})
  check(#sparse == 1 and sparse[1].title == "goose:s", "missing kind/title/directory tolerated; empty ids skipped")
  check(sparse[1].dir_missing == false, "missing directory_exists is not treated as gone")

  -- Defensively tolerate vim.NIL and non-table values in flagged_rows.
  local fl = model.flagged_rows({
    needs_you_fps = { "fp-nil" },
    items = {
      vim.NIL,
      "string",
      { fingerprint = "fp-nil", kind = vim.NIL, sessions = {
        vim.NIL,
        "str",
        { id = "goose:nil", directory = vim.NIL, title = vim.NIL },
      } },
    },
  }, { ["goose:nil"] = "not_a_table", other = vim.NIL })
  check(#fl == 1, "flagged_rows skips non-tables")
  check(fl[1].id == "goose:nil", "id preserved")
  check(fl[1].directory == nil, "directory normalized to nil when vim.NIL")
  check(fl[1].badge_kind == nil, "badge_kind normalized to nil when vim.NIL")
  check(fl[1].joined == false, "invalid cli entry treated as unjoined")
  check(fl[1].title == "goose:nil", "title falls back to id")
end

-- 6. ALL VIEW: stable partition of the CLI result.
do
  local all = model.all_rows(flagged, CLI_ROWS, TAGGED.alpha)
  check(ids(all) == "goose:20990101_a2,goose:20990101_t1,goose:20990101_t2,goose:20990101_a1",
    "pinned flagged (CLI order) | rest (CLI order) | demoted flagged, got " .. ids(all))
  check(all[2].badge_kind == nil and #all[2].items == 0, "unflagged rows carry no badge")
  check(all[3].badge_kind == nil and #all[3].items == 0, "unflagged rows carry no badge")
  check(all[1] == flagged[1], "flagged rows are the same objects in both views")
  local none = model.all_rows(flagged, {}, TAGGED.alpha)
  check(ids(none) == ids(flagged), "CLI failed -> all view degrades to the flagged rows")

  -- Defensively tolerate non-table / non-nonempty-id elements in flagged, cli_rows, tagged_ids.
  local mixed_flagged = { vim.NIL, "str", { id = "" }, { id = "f1" } }
  local mixed_cli = { vim.NIL, "str", { id = "" }, { id = "f1", title = "F1" }, { id = "t1", title = "T1" } }
  local mixed_tagged = { vim.NIL, 42, "", "t1" }
  local mixed_all = model.all_rows(mixed_flagged, mixed_cli, mixed_tagged)
  check(ids(mixed_all) == "f1,t1", "all_rows guards non-table/non-nonempty-id elements, got " .. ids(mixed_all))
  check(#model.all_rows(vim.NIL, vim.NIL, vim.NIL) == 0, "all_rows handles vim.NIL inputs without crash")
end

-- 7. UNION of ids for the one oc-session-list call.
do
  local u = model.union_ids(doc, TAGGED)
  check(table.concat(u, ",") ==
    "goose:20990101_1,gse_fixture_a1,goose:20990101_a1,gse_fixture_a2,goose:20990101_a2,gse_fixture_arch,ses_fixture_gone,gse_fixture_b1,goose:20990101_b1,goose:20990101_t1,goose:20990101_t2",
    "union: item ids (plus goose:<goose_id>) then tagged ids, deduped, got " .. table.concat(u, ","))
  check(#model.union_ids(doc, nil) == 9, "no tagged map -> item ids plus goose_id rows only")
end

-- 8. SUBAGENT CHILD -> ROOT mapping via matched_ids.
do
  local cli_root = {
    id = "goose:root_1",
    title = "Root Session",
    directory = "/proj/root",
    effective_state = "working",
    matched_ids = { "gse_child_1", "gse_child_2" },
  }
  local idx = model.index_rows({ cli_root })
  check(idx["gse_child_1"] == cli_root, "child_1 maps to root row")
  check(idx["gse_child_2"] == cli_root, "child_2 maps to root row")
  check(idx["goose:root_1"] == cli_root, "fallback: root id maps to root row")

  -- Fallback when matched_ids is missing or empty
  local cli_plain = { id = "goose:plain_root", title = "Plain" }
  local idx_plain = model.index_rows({ cli_plain, { id = "goose:empty_matched", matched_ids = {} } })
  check(idx_plain["goose:plain_root"] == cli_plain, "missing matched_ids falls back to id")
  check(idx_plain["goose:empty_matched"].id == "goose:empty_matched", "empty matched_ids falls back to id")

  -- Flagged rows: items naming child sessions and/or root session map to root row,
  -- deduped to the single root row, id = root id, title/dir/state from CLI root row,
  -- badge = most urgent, items attached = union.
  local item_info = { fingerprint = "fp_info", kind = "info", text = "Info for child 1", sessions = { { id = "gse_child_1", title = "Child 1 Title" } } }
  local item_blocker = { fingerprint = "fp_blocker", kind = "blocker", text = "Blocker for child 2", sessions = { { id = "gse_child_2", title = "Child 2 Title" } } }
  local item_multi = { fingerprint = "fp_multi", kind = "decision", text = "Decision naming both", sessions = { { id = "gse_child_1" }, { id = "goose:root_1" } } }
  local item_unjoined = { fingerprint = "fp_unjoined", kind = "error", text = "Error for unjoined", sessions = { { id = "gse_unjoined_child", title = "Unjoined Child", directory_exists = false } } }

  local prog = {
    needs_you_fps = { "fp_info", "fp_blocker", "fp_multi", "fp_unjoined" },
    items = { item_info, item_blocker, item_multi, item_unjoined },
  }
  local fl_sub = model.flagged_rows(prog, idx)
  check(#fl_sub == 2, "2 rows: 1 deduped joined root + 1 unjoined, got " .. #fl_sub)

  local root_row = fl_sub[1]
  check(root_row.id == "goose:root_1", "row id is root id, got " .. tostring(root_row.id))
  check(root_row.title == "Root Session", "title comes from CLI root row")
  check(root_row.directory == "/proj/root", "directory comes from CLI root row")
  check(root_row.effective_state == "working", "state comes from CLI root row")
  check(root_row.joined == true, "joined is true")
  check(root_row.badge_kind == "decision", "most urgent badge wins (decision over blocker, info)")
  check(#root_row.items == 3, "items attached is union of items without duplication, got " .. #root_row.items)
  check(root_row.items[1] == item_info and root_row.items[2] == item_blocker and root_row.items[3] == item_multi, "items in appearance order")

  local unjoined_row = fl_sub[2]
  check(unjoined_row.id == "gse_unjoined_child", "unjoined row id preserved")
  check(unjoined_row.joined == false, "unjoined row joined is false")
  check(unjoined_row.title == "Unjoined Child", "unjoined row title from item")
  check(unjoined_row.dir_missing == true, "unjoined dir_missing preserved")
  check(#unjoined_row.items == 1 and unjoined_row.items[1] == item_unjoined, "unjoined items attached")

  -- All view partition and dedupe must use root ids:
  -- root_row is already in fl_sub, so cli_root in cli_rows must be deduped (placed in head, not duplicated in tail).
  local all_sub = model.all_rows(fl_sub, { cli_root }, { "goose:root_1" })
  check(#all_sub == 2, "all view has exactly 2 rows (flagged root + unjoined), got " .. #all_sub)
  check(all_sub[1] == root_row, "flagged root placed first")
  check(all_sub[2] == unjoined_row, "unjoined placed after")
end

-- TOP ITEM: stall-watch's pick, with fallbacks for older snapshots.
do
  local i1 = { fingerprint = "fp-t1", kind = "decision", sessions = { { id = "goose:t_a" } } }
  local i2 = { fingerprint = "fp-t2", kind = "info", top = true, sessions = { { id = "goose:t_b" } } }
  local i3 = { fingerprint = "fp-t3", kind = "info", sessions = { { id = "goose:t_c" } } }
  check(model.top_item({ i1, i2, i3 }, "fp-t3") == i3, "top_fingerprint wins")
  check(model.top_item({ i1, i2, i3 }, nil) == i2, "no fingerprint -> item.top")
  check(model.top_item({ i1, i2, i3 }, "fp-missing") == i2, "unmatched fingerprint -> item.top")
  check(model.top_item({ i1, i3 }, vim.NIL) == i1, "older snapshot -> first item")
  check(model.top_item({ vim.NIL, i3 }, nil) == i3, "non-table items skipped")
  check(model.top_item({}, "fp-t1") == nil and model.top_item(vim.NIL) == nil, "no items -> nil")

  local prow = model.program_rows({ programs = { {
    tag = "gamma", top_fingerprint = "fp-t3", top_reason = "because", needs_you_fps = { "fp-t1", "fp-t3", "fp-t2" }, items = { i1, i2, i3 } } } })[1]
  check(prow.top == i3 and prow.top_reason == "because", "program row carries top + reason")
  check(model.program_rows({ programs = { { tag = "g", top_reason = vim.NIL, items = { i1 } } } })[1].top_reason == nil,
    "null top_reason -> nil")

  local fl = model.flagged_rows(prow, {})
  check(ids(fl) == "goose:t_c,goose:t_a,goose:t_b", "top session sorted first, rest in item order, got " .. ids(fl))
  check(fl[1].has_top == true and fl[2].has_top == nil, "only the top row is marked")
  local cli = {
    { id = "goose:t_a" }, { id = "goose:t_x" }, { id = "goose:t_b" }, { id = "goose:t_c" },
  }
  local fl2 = model.flagged_rows(prow, model.index_rows(cli))
  local all = model.all_rows(fl2, cli, { "goose:t_x" })
  check(ids(all) == "goose:t_c,goose:t_a,goose:t_b,goose:t_x",
    "all view: top first, flagged in CLI order, then tagged, got " .. ids(all))
  local noprow = model.flagged_rows({ needs_you_fps = { "fp-t1", "fp-t3" }, items = { i1, i3 } }, {})
  check(ids(noprow) == "goose:t_a,goose:t_c", "no top on the row -> order untouched")
end

-- coord state: decided by what <C-o> will do (design §2).
do
  local live_row = { id = "goose:20990101_1", dir_missing = false }
  local gone_row = { id = "goose:20990101_2", dir_missing = true }
  local by_id = { ["goose:20990101_1"] = live_row, ["goose:20990101_2"] = gone_row }
  local function st(p) return model.coord_of(p, by_id).state end
  check(st({ tag = "a", coordinator = { goose_id = "20990101_1" } }) == "live", "joined + dir present -> live")
  check(st({ tag = "a", coordinator = { goose_id = "20990101_2" } }) == "dir_missing", "joined + dir_missing -> dir_missing")
  check(st({ tag = "a", coordinator = { goose_id = "20990101_9" } }) == "unresolved", "id not in rows -> unresolved")
  check(st({ tag = "a", coordinator = {} }) == "none", "null goose_id (luanil -> nil) -> none")
  check(st({ tag = "a", coordinator = { goose_id = "" } }) == "none", "empty goose_id -> none")
  check(st({ tag = "a" }) == "unsupported", "absent key -> unsupported")
  check(model.coord_of({ coordinator = vim.NIL }, {}).state == "unsupported", "vim.NIL coordinator -> unsupported")
  check(model.coord_of({ coordinator = { goose_id = vim.NIL } }, {}).state == "none", "vim.NIL goose_id -> none")
  check(model.coord_of({ tag = "a", coordinator = { goose_id = "20990101_1" } }, by_id).row == live_row, "live carries its joined row")
  check(model.coord_of({ tag = "a", coordinator = { goose_id = "20990101_1" } }, nil).state == "unresolved", "no rows at all -> unresolved, never live")
  check(model.coord_row_id("20990101_1") == "goose:20990101_1", "coord_row_id prefixes goose:")
  local m = model.minimal_coord_row("alpha", "20990101_1")
  check(m.id == "goose:20990101_1" and m.title == "📋 alpha" and m.dir_missing == nil, "minimal row: id + title, no dir claim")
end

-- program_rows carries coord; union_ids includes coordinator ids once.
do
  local d = { programs = {
    { tag = "alpha", coordinator = { goose_id = "20990101_1" }, items = {} },
    { tag = "beta", coordinator = { goose_id = "20990101_1" }, items = {} }, -- same id twice
  } }
  local pr = model.program_rows(d, {})
  check(pr[1].coord.state == "unresolved" and pr[1].coord.goose_id == "20990101_1", "program_rows sets coord")
  local coord_table = { id = "goose:20990101_1", dir_missing = false }
  local pr_live = model.program_rows(d, { ["goose:20990101_1"] = coord_table })
  check(pr_live[1].coord.state == "live", "program_rows with live coordinator in by_id -> live")
  check(pr_live[1].coord.row == coord_table, "program_rows coord.row is that table")
  local ids = model.union_ids(d, {})
  local n = 0
  for _, x in ipairs(ids) do if x == "goose:20990101_1" then n = n + 1 end end
  check(n == 1, "union_ids includes a coordinator id exactly once")
  check(model.program_rows(d)[1].coord.state == "unresolved", "program_rows(doc) without by_id still works") -- old call shape
end

-- brief pass-through, needs_you_items ranking, and live_workers filtering.
do
  local prows = model.program_rows(doc)
  check(type(prows[1].brief) == "table" and prows[1].brief.spend_today_usd == 1.25, "program_rows carries brief")
  check(prows[2].brief == nil, "missing brief -> nil")

  -- needs_you_items: urgent top with no top_reason -> top + non-stale unanswered urgent items (stale blocker excluded)
  local ny1 = model.needs_you_items(prows[1])
  check(#ny1 == 1 and ny1[1].kind == "decision", "alpha needs_you_items reads needs_you_fps [fp-alpha-decision]")

  -- needs_you_items: non-stale unanswered urgent item IS added when no top_reason (fallback path)
  local two_urgent = {
    items = {
      { fingerprint = "d1", kind = "decision", text = "Q1", stale = false },
      { fingerprint = "d2", kind = "blocker", text = "Q2", stale = false },
      { fingerprint = "d3", kind = "decision", text = "Answered", stale = false, updated_at = "2026-01-01T10:00:00+00:00", answered_at = "2026-01-01T10:05:00+00:00" },
    },
  }
  two_urgent.top = two_urgent.items[1]
  local ny2 = model.needs_you_items(two_urgent)
  check(#ny2 == 2 and ny2[1].fingerprint == "d1" and ny2[2].fingerprint == "d2", "includes non-stale unanswered urgent, skips answered")

  -- needs_you_items: top_reason on urgent top respects coordinator pick and shows ONLY top
  two_urgent.top_reason = "The only open decision."
  local ny_reason = model.needs_you_items(two_urgent)
  check(#ny_reason == 1 and ny_reason[1].fingerprint == "d1", "top_reason on urgent top shows only top")

  -- needs_you_items: answered top -> empty
  local ans_top = {
    items = {
      { fingerprint = "a1", kind = "decision", text = "Already answered", stale = false, updated_at = "2026-01-01T10:00:00+00:00", answered_at = "2026-01-01T10:05:00+00:00" },
    },
  }
  ans_top.top = ans_top.items[1]
  check(#model.needs_you_items(ans_top) == 0, "answered top -> empty needs_you")

  -- needs_you_items: top_reason on a follow_up respects coordinator ranking and does NOT resurrect parked decisions
  local parked_prow = {
    top_reason = "decisions parked",
    items = {
      { fingerprint = "f1", kind = "follow_up", text = "Active follow-up", stale = false },
      { fingerprint = "d1", kind = "decision", text = "Parked decision", stale = false },
    },
  }
  parked_prow.top = parked_prow.items[1]
  local ny_parked = model.needs_you_items(parked_prow)
  check(#ny_parked == 1 and ny_parked[1].fingerprint == "f1", "follow_up top with top_reason does not resurrect parked decisions")

  -- needs_you_items: passive declared_wait with no top_reason -> empty
  local wait_prow = {
    items = { { fingerprint = "w1", kind = "declared_wait", text = "Waiting", stale = false } },
  }
  wait_prow.top = wait_prow.items[1]
  check(#model.needs_you_items(wait_prow) == 0, "passive declared_wait with no top_reason -> empty needs_you")

  -- live_workers: working sessions always included (no end_kind); idle finished skipped; idle abnormal end_kind included
  local lw_prow = {
    tag = "alpha",
    coord = { goose_id = "20990101_1" },
    brief = {
      finished_session_ids = { "gse_done" },
      worker_end_kinds = {
        ["goose:w_run"] = "tool_only",
        ["goose:w_stuck"] = "tool_only",
        ["goose:w_done"] = "tool_only",
      },
    },
  }
  local rows = {
    { id = "goose:20990101_1", effective_state = "working", title = "coord" },
    { id = "goose:w_stuck", effective_state = "idle", title = "Stuck worker" },
    { id = "goose:w_run", effective_state = "working", title = "Running worker" },
    { id = "goose:w_done", pigeon_session_id = "gse_done", effective_state = "idle", title = "Done worker" },
    { id = "goose:w_ok", effective_state = "idle", title = "Normal idle worker" },
  }
  local tagged = { "goose:20990101_1", "goose:w_stuck", "goose:w_run", "goose:w_done", "goose:w_ok" }
  local lw = model.live_workers(lw_prow, rows, tagged)
  check(#lw == 2, "live_workers excludes coord, done, normal idle; got " .. #lw)
  check(lw[1].row.id == "goose:w_run" and lw[1].active == true and lw[1].end_kind == nil,
    "working worker sorts first with nil end_kind")
  check(lw[2].row.id == "goose:w_stuck" and lw[2].active == false and lw[2].end_kind == "tool_only",
    "idle unfinished abnormal worker included with end_kind")
end

-- 13. NEEDS_YOU_ITEMS: reads prow.needs_you_fps when present.
do
  local it1 = { fingerprint = "fp1", kind = "decision", text = "Decision 1" }
  local it2 = { fingerprint = "fp2", kind = "blocker", text = "Blocker 2" }
  local it3 = { fingerprint = "fp3", kind = "error", text = "Error 3" }
  local it2_dup = { fingerprint = "fp2", kind = "blocker", text = "Duplicate fp2" }

  -- Preserves server order
  local pr = {
    needs_you_fps = { "fp3", "fp1" },
    items = { it1, it2, it3 },
  }
  local ny = model.needs_you_items(pr)
  check(#ny == 2 and ny[1] == it3 and ny[2] == it1, "needs_you_items preserves server order [fp3, fp1]")

  -- Explicit empty {} returns {} even when urgent items exist
  local pr_empty = {
    needs_you_fps = {},
    items = { it1, it2 },
    top = it1,
  }
  local ny_empty = model.needs_you_items(pr_empty)
  check(#ny_empty == 0, "explicit empty needs_you_fps returns {} even when urgent items exist")

  -- Ignores unknown, duplicate, and empty fingerprints
  local pr_dups = {
    needs_you_fps = { "fp2", "unknown_fp", "fp2", "", "fp3", vim.NIL },
    items = { it1, it2, it3 },
  }
  local ny_dups = model.needs_you_items(pr_dups)
  check(#ny_dups == 2 and ny_dups[1] == it2 and ny_dups[2] == it3, "ignores unknown and duplicate fps")

  -- Duplicate item fingerprints in items: first occurrence wins
  local pr_fw = {
    needs_you_fps = { "fp2" },
    items = { it2, it2_dup },
  }
  local ny_fw = model.needs_you_items(pr_fw)
  check(#ny_fw == 1 and ny_fw[1] == it2 and ny_fw[1].text == "Blocker 2", "first occurrence wins on duplicate item fingerprints")
end

-- 14. NEEDS_YOU_ITEMS: falls back to Lua logic when needs_you_fps is absent or vim.NIL.
do
  local d1 = { fingerprint = "d1", kind = "decision", text = "Q1", stale = false }
  local d2 = { fingerprint = "d2", kind = "blocker", text = "Q2", stale = false }
  local d3_stale = { fingerprint = "d3", kind = "blocker", text = "Q3", stale = true }
  local w1 = { fingerprint = "w1", kind = "declared_wait", text = "Waiting", stale = false }

  -- Absent (nil): urgent top -> top + non-stale urgent
  local pr_absent = { items = { d1, d2, d3_stale } }
  pr_absent.top = d1
  local ny_absent = model.needs_you_items(pr_absent)
  check(#ny_absent == 2 and ny_absent[1] == d1 and ny_absent[2] == d2, "absent needs_you_fps falls back to Lua logic")

  -- vim.NIL: falls back to Lua logic
  local pr_vim_nil = { needs_you_fps = vim.NIL, items = { d1, d2, d3_stale } }
  pr_vim_nil.top = d1
  local ny_vim_nil = model.needs_you_items(pr_vim_nil)
  check(#ny_vim_nil == 2 and ny_vim_nil[1] == d1 and ny_vim_nil[2] == d2, "vim.NIL needs_you_fps falls back to Lua logic")

  -- Non-list: falls back to Lua logic
  local pr_str = { needs_you_fps = "not_a_list", items = { d1, d2 } }
  pr_str.top = d1
  local ny_str = model.needs_you_items(pr_str)
  check(#ny_str == 2, "string needs_you_fps falls back to Lua logic")

  -- Passive top with no top_reason returns {}
  local pr_passive = { items = { w1 } }
  pr_passive.top = w1
  check(#model.needs_you_items(pr_passive) == 0, "passive top without top_reason falls back to empty {}")
end

-- 15. INDEX_ROWS: joins pigeon_session_id (gse_...) to goose:... CLI root row, deduplicating in all_rows.
do
  local cli_pigeon = {
    id = "goose:20990101_p1",
    pigeon_session_id = "gse_fixture_p1",
    title = "Pigeon Worker",
    directory = "/fixture/pigeon",
    effective_state = "working",
    dir_missing = false,
  }
  local by_id = model.index_rows({ cli_pigeon })
  check(by_id["goose:20990101_p1"] == cli_pigeon, "index_rows indexes row.id")
  check(by_id["gse_fixture_p1"] == cli_pigeon, "index_rows indexes row.pigeon_session_id")

  local prog = {
    needs_you_fps = { "fp_p1" },
    items = {
      { fingerprint = "fp_p1", kind = "decision", sessions = { { id = "gse_fixture_p1", title = "Item title" } } },
    },
  }
  local ny_rows = model.needs_you_rows(prog, by_id)
  check(#ny_rows == 1, "needs_you_rows resolves session via pigeon_session_id")
  check(ny_rows[1].id == "goose:20990101_p1", "row id matches CLI root row id")
  check(ny_rows[1].joined == true, "joined flag is true")
  check(ny_rows[1].title == "Pigeon Worker", "title comes from CLI row")

  -- Deduplicating in all_rows
  local all = model.all_rows(ny_rows, { cli_pigeon }, { "goose:20990101_p1" })
  check(#all == 1, "all_rows deduplicates joined pigeon session, got " .. #all)
  check(all[1].id == "goose:20990101_p1", "deduplicated row is the pinned row")
  check(all[1].badge_kind == "decision", "row retains its badge")
end

-- 16. NEEDS_YOU_ROWS: includes ONLY sessions from needs_you_items (no ghost unjoined rows from passive/stale items).
do
  local it_act = { fingerprint = "fp_act", kind = "decision", sessions = { { id = "goose:s_act", title = "Actionable" } } }
  local it_info = { fingerprint = "fp_info", kind = "info", sessions = { { id = "goose:ghost_info", title = "Ghost Info", directory_exists = false } } }
  local it_wait = { fingerprint = "fp_wait", kind = "declared_wait", sessions = { { id = "goose:ghost_wait", title = "Ghost Wait", directory_exists = true } } }
  local it_stale = { fingerprint = "fp_stale", kind = "blocker", stale = true, sessions = { { id = "goose:ghost_stale", title = "Ghost Stale", directory_exists = false } } }

  local prog = {
    needs_you_fps = { "fp_act" },
    items = { it_act, it_info, it_wait, it_stale },
  }
  local by_id = model.index_rows({
    { id = "goose:s_act", title = "Actionable CLI", dir_missing = false },
  })
  local ny_rows = model.needs_you_rows(prog, by_id)
  check(#ny_rows == 1 and ny_rows[1].id == "goose:s_act", "needs_you_rows includes ONLY sessions from needs_you_items")

  -- Passive and stale sessions never produce unjoined ghost rows
  for _, r in ipairs(ny_rows) do
    check(r.id ~= "goose:ghost_info", "ghost info not in needs_you_rows")
    check(r.id ~= "goose:ghost_wait", "ghost wait not in needs_you_rows")
    check(r.id ~= "goose:ghost_stale", "ghost stale not in needs_you_rows")
  end

  local all = model.all_rows(ny_rows, { { id = "goose:s_act" } }, { "goose:s_act" })
  check(#all == 1 and all[1].id == "goose:s_act", "all_rows carries no ghost rows")
end

-- 17. DEMOTION: dir_missing = true and legacy ses_ IDs are demoted after healthy pinned rows and tagged rows.
do
  -- is_demoted_session tests
  check(model.is_demoted_session({ dir_missing = true }) == true, "dir_missing true -> demoted")
  check(model.is_demoted_session({ id = "ses_legacy_1", dir_missing = false }) == true, "ses_ id -> demoted even with dir_missing false")
  check(model.is_demoted_session({ id = "ses_legacy_2", dir_missing = true }) == true, "ses_ id + dir_missing true -> demoted")
  check(model.is_demoted_session({ id = "goose:healthy", dir_missing = false }) == false, "goose: id + dir_missing false -> not demoted")
  check(model.is_demoted_session({ id = "goose:missing", dir_missing = true }) == true, "goose: id + dir_missing true -> demoted")
  check(model.is_demoted_session(nil) == false, "nil row -> false")
  check(model.is_demoted_session("string") == false, "string row -> false")
  check(model.is_demoted_session({}) == false, "empty table without dir_missing/ses_ -> false")

  -- Demoted rows in needs_you_rows:
  -- Item 1: goose:healthy_1 (pinned)
  -- Item 2: goose:joined_gone (joined, dir_missing = true, TOP ITEM!)
  -- Item 3: ses_legacy_alive (joined, dir_missing = false, ses_ prefix)
  -- Item 4: goose:unjoined_gone (unjoined, directory_exists = false)
  -- Item 5: goose:healthy_2 (pinned)
  local i_h1 = { fingerprint = "fp_h1", kind = "decision", sessions = { { id = "goose:healthy_1" } } }
  local i_jg = { fingerprint = "fp_jg", kind = "decision", top = true, sessions = { { id = "goose:joined_gone" } } }
  local i_leg = { fingerprint = "fp_leg", kind = "blocker", sessions = { { id = "ses_legacy_alive" } } }
  local i_ug = { fingerprint = "fp_ug", kind = "error", sessions = { { id = "goose:unjoined_gone", directory_exists = false } } }
  local i_h2 = { fingerprint = "fp_h2", kind = "stalled", sessions = { { id = "goose:healthy_2" } } }

  local prog = {
    top = i_jg, -- top item is the demoted row!
    needs_you_fps = { "fp_h1", "fp_jg", "fp_leg", "fp_ug", "fp_h2" },
    items = { i_h1, i_jg, i_leg, i_ug, i_h2 },
  }
  local cli_rows = {
    { id = "goose:healthy_1", dir_missing = false },
    { id = "goose:tagged_cli_1", dir_missing = false },
    { id = "goose:joined_gone", dir_missing = true },
    { id = "ses_legacy_alive", dir_missing = false },
    { id = "goose:tagged_cli_2", dir_missing = false },
    { id = "goose:healthy_2", dir_missing = false },
  }
  local by_id = model.index_rows(cli_rows)
  local ny_rows = model.needs_you_rows(prog, by_id)

  -- In needs_you_rows:
  -- pinned: goose:healthy_1, goose:healthy_2
  -- demoted: goose:joined_gone, ses_legacy_alive, goose:unjoined_gone
  -- top_first ran ONLY on pinned, so goose:joined_gone is NEVER hoisted to row 1!
  check(ids(ny_rows) == "goose:healthy_1,goose:healthy_2,goose:joined_gone,ses_legacy_alive,goose:unjoined_gone",
    "needs_you_rows: pinned first, demoted after; demoted top NEVER hoisted to row 1, got " .. ids(ny_rows))
  check(ny_rows[3].has_top == true, "demoted row retains has_top flag")
  check(ny_rows[1].has_top == nil and ny_rows[2].has_top == nil, "pinned rows do not have has_top")

  -- In all_rows:
  -- head (pinned): goose:healthy_1, goose:healthy_2 (in CLI recency order)
  -- tail (tagged CLI): goose:tagged_cli_1, goose:tagged_cli_2
  -- demoted_tail: goose:joined_gone, ses_legacy_alive (CLI order), goose:unjoined_gone (unjoined)
  local tagged = { "goose:healthy_1", "goose:tagged_cli_1", "goose:joined_gone", "ses_legacy_alive", "goose:tagged_cli_2", "goose:healthy_2" }
  local all = model.all_rows(ny_rows, cli_rows, tagged)
  check(ids(all) == "goose:healthy_1,goose:healthy_2,goose:tagged_cli_1,goose:tagged_cli_2,goose:joined_gone,ses_legacy_alive,goose:unjoined_gone",
    "all_rows: healthy pinned -> healthy tagged CLI -> demoted rows, got " .. ids(all))
end

-- 18. PASSIVE ITEMS TAGGED IN CLI_ROWS: appear in all_rows tail with no [kind] badge.
do
  local it_passive = {
    fingerprint = "fp_pass",
    kind = "info",
    text = "Just an info note",
    sessions = { { id = "goose:passive_session", title = "Passive Worker", directory_exists = true } },
  }
  local prog = {
    needs_you_fps = {}, -- empty needs_you_fps: passive item is not in needs_you
    items = { it_passive },
  }
  local cli_rows = {
    { id = "goose:passive_session", title = "Passive Worker CLI", directory = "/proj/pass", effective_state = "idle", dir_missing = false },
  }
  local by_id = model.index_rows(cli_rows)
  local ny_rows = model.needs_you_rows(prog, by_id)
  check(#ny_rows == 0, "passive item not in needs_you_fps yields 0 needs_you_rows")

  local all = model.all_rows(ny_rows, cli_rows, { "goose:passive_session" }, prog, by_id)
  check(#all == 1, "tagged passive session appears in all_rows tail")
  local r = all[1]
  check(r.id == "goose:passive_session", "row id matches")
  check(r.badge_kind == nil, "no badge_kind on unflagged row")
  check(type(r.items) == "table" and #r.items == 1 and r.items[1] == it_passive,
    "tail row carries non-needs_you items for preview while remaining unbadged/unpinned")
  check(r.joined == true, "joined is true")
  check(r.title == "Passive Worker CLI", "title from CLI")

  -- 3-arg call without prow still returns empty items on tail rows (backwards compatible)
  local all_no_prow = model.all_rows(ny_rows, cli_rows, { "goose:passive_session" })
  check(#all_no_prow == 1 and #all_no_prow[1].items == 0, "3-arg all_rows without prow keeps empty items")
end

-- 19. REAPED gse_ SESSIONS JOIN VIA s.goose_id (pigeon_session_id == nil on CLI row).
do
  local it_reaped_ny = {
    fingerprint = "fp_reaped_ny",
    kind = "decision",
    text = "Needs you on a >7d reaped session",
    sessions = {
      { id = "gse_fixture_reaped_1", goose_id = "20990101_r1", title = "Item Title R1", directory = "/fixture/r1", directory_exists = true },
    },
  }
  local it_reaped_passive = {
    fingerprint = "fp_reaped_passive",
    kind = "info",
    text = "Passive item on a >7d reaped session",
    sessions = {
      { id = "gse_fixture_reaped_2", goose_id = "20990101_r2", title = "Item Title R2", directory = "/fixture/r2", directory_exists = true },
    },
  }
  local it_old_payload = {
    fingerprint = "fp_old_payload",
    kind = "blocker",
    text = "Older items.sh without goose_id field",
    sessions = {
      { id = "gse_fixture_old_unjoined", goose_id = vim.NIL, title = "Old Unjoined", directory = "/fixture/old", directory_exists = true },
    },
  }
  local prog = {
    needs_you_fps = { "fp_reaped_ny", "fp_old_payload" },
    items = { it_reaped_ny, it_reaped_passive, it_old_payload },
  }
  -- CLI rows have pigeon_session_id = nil (pigeon reaped them after >7d idle).
  local cli_rows = {
    { id = "goose:20990101_r2", title = "CLI Title R2", directory = "/fixture/r2", effective_state = "idle", dir_missing = false },
    { id = "goose:20990101_r1", title = "CLI Title R1", directory = "/fixture/r1", effective_state = "idle", dir_missing = false },
  }
  local by_id = model.index_rows(cli_rows)
  local ny_rows = model.needs_you_rows(prog, by_id)
  check(#ny_rows == 2, "reaped needs_you + old unjoined -> 2 needs_you rows")
  check(ny_rows[1].id == "goose:20990101_r1" and ny_rows[1].joined == true,
    "reaped gse_ joins via goose_id to CLI row goose:20990101_r1")
  check(ny_rows[1].title == "CLI Title R1", "joined reaped row takes CLI title")
  check(ny_rows[1].badge_kind == "decision", "joined reaped row preserves badge_kind")
  check(ny_rows[2].id == "gse_fixture_old_unjoined" and ny_rows[2].joined == false,
    "vim.NIL / missing goose_id gracefully falls back to unjoined row")

  -- In all_rows: goose:20990101_r1 appears ONCE (pinned at top), NOT duplicated in tail;
  -- goose:20990101_r2 appears ONCE in tail with passive preview item attached via goose_id.
  local tagged = { "goose:20990101_r2", "goose:20990101_r1" }
  local all = model.all_rows(ny_rows, cli_rows, tagged, prog, by_id)
  check(ids(all) == "goose:20990101_r1,gse_fixture_old_unjoined,goose:20990101_r2",
    "all_rows joins reaped gse_ with zero duplicates, got " .. ids(all))
  check(#all[3].items == 1 and all[3].items[1] == it_reaped_passive and all[3].badge_kind == nil,
    "tail row joins passive preview item via s.goose_id without pinning or badging")
end

print("LUA_TEST_OK " .. N)
