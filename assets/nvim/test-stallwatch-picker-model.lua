-- Unit tests for stallwatch_picker/model.lua (pure).
-- Driven via `nvim --clean -l assets/nvim/test-stallwatch-picker-model.lua`.
--
-- SYNTHETIC DATA ONLY. This repo is public and the stall-watcher is private:
-- programs are `alpha`/`beta`, text is invented, ids are ses_fixture_*.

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

-- CLI rows, in oc-session-list order. ses_fixture_arch (archived) and
-- ses_fixture_gone (deleted) are ABSENT, exactly as the CLI drops them.
-- ses_fixture_a2 is automated (lgtm origin): it must still appear.
local CLI_ROWS = {
  { id = "ses_fixture_t1", title = "Tagged one", directory = "/fixture/alpha/t1", effective_state = "idle", lastActivity = 1000, dir_missing = false, automated = false },
  { id = "ses_fixture_a2", title = "A2 from CLI", directory = "/fixture/alpha/two", effective_state = "working", lastActivity = 2000, dir_missing = false, automated = true, anchor_msg_id = "msg_fixture1" },
  { id = "ses_fixture_a1", title = "A1 from CLI", directory = "/fixture/alpha/one", effective_state = "blocked", lastActivity = 3000, dir_missing = true, automated = false },
  { id = "ses_fixture_b1", title = "B1 from CLI", directory = "/fixture/beta/one", effective_state = "idle", lastActivity = 4000, dir_missing = false, automated = false },
  { id = "ses_fixture_t2", title = "Tagged two", directory = "/fixture/alpha/t2", effective_state = "idle", lastActivity = 5000, dir_missing = false, automated = false },
}
local TAGGED = {
  alpha = { "ses_fixture_t1", "ses_fixture_a1", "ses_fixture_t2" },
  beta = { "ses_fixture_b1" },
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

-- 4. PROGRAM ROWS keep source order and carry counts.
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

-- 5. FLAGGED ROWS: item-driven, deduped, most urgent badge, left-join.
local by_id = model.index_rows(CLI_ROWS)
local flagged = model.flagged_rows(prows[1], by_id)
do
  check(ids(flagged) == "ses_fixture_a1,ses_fixture_a2,ses_fixture_arch,ses_fixture_gone",
    "flagged order = first appearance in contract-ordered items, got " .. ids(flagged))
  local a1 = flagged[1]
  check(a1.badge_kind == "decision", "a1 named by decision+blocker -> decision badge")
  check(#a1.items == 2, "a1 carries both items")
  check(a1.joined == true and a1.title == "A1 from CLI", "a1 joined: CLI title wins")
  check(a1.effective_state == "blocked", "a1 joined: CLI state")
  check(a1.dir_missing == true, "a1 joined: CLI dir_missing wins over directory_exists")
  local a2 = flagged[2]
  check(a2.automated == true, "automated (lgtm) session still appears in flagged view")
  check(a2.anchor_msg_id == "msg_fixture1", "joined row keeps every CLI field (anchor for the jump)")
  local arch = flagged[3]
  check(arch.joined == false, "archived (CLI-dropped) session still rendered from item data")
  check(arch.title == "Fixture archived", "unjoined: item title")
  check(arch.dir_missing == false, "unjoined: directory_exists=true -> not missing")
  local gone = flagged[4]
  check(gone.title == "ses_fixture_gone", "unjoined + empty item title -> id")
  check(gone.dir_missing == true, "unjoined: directory_exists=false -> dir_missing")
  check(gone.effective_state == nil and gone.lastActivity == nil, "unjoined: no state/age invented")
  check(CLI_ROWS[3].items == nil and CLI_ROWS[3].badge_kind == nil, "join copies; CLI rows not mutated")

  -- Badge precedence regardless of item order.
  local rev = model.flagged_rows({ items = {
    { kind = "info", sessions = { { id = "ses_fixture_x" } } },
    { kind = "error", sessions = { { id = "ses_fixture_x" } } },
    { kind = "stalled", sessions = { { id = "ses_fixture_x" } } },
  } }, {})
  check(#rev == 1 and rev[1].badge_kind == "error", "error beats stalled beats info")

  -- A session tagged to ANOTHER program still appears if this program's item names it.
  local beta_flagged = model.flagged_rows(prows[2], by_id)
  check(ids(beta_flagged) == "ses_fixture_b1,ses_fixture_a2", "beta flags a2 (tagged alpha)")
  check(#model.flagged_rows(prows[2], nil) == 2, "no CLI rows at all -> flagged view still built")

  -- Missing optional fields tolerated.
  local sparse = model.flagged_rows({ items = { { sessions = { { id = "ses_fixture_s" }, {}, { id = "" } } } } }, {})
  check(#sparse == 1 and sparse[1].title == "ses_fixture_s", "missing kind/title/directory tolerated; empty ids skipped")
  check(sparse[1].dir_missing == false, "missing directory_exists is not treated as gone")

  -- Defensively tolerate vim.NIL and non-table values in flagged_rows.
  local fl = model.flagged_rows({ items = {
    vim.NIL,
    "string",
    { kind = vim.NIL, sessions = {
      vim.NIL,
      "str",
      { id = "ses_nil", directory = vim.NIL, title = vim.NIL },
    } },
  } }, { ses_nil = "not_a_table", other = vim.NIL })
  check(#fl == 1, "flagged_rows skips non-tables")
  check(fl[1].id == "ses_nil", "id preserved")
  check(fl[1].directory == nil, "directory normalized to nil when vim.NIL")
  check(fl[1].badge_kind == nil, "badge_kind normalized to nil when vim.NIL")
  check(fl[1].joined == false, "invalid cli entry treated as unjoined")
  check(fl[1].title == "ses_nil", "title falls back to id")
end

-- 6. ALL VIEW: stable partition of the CLI result.
do
  local all = model.all_rows(flagged, CLI_ROWS, TAGGED.alpha)
  check(ids(all) == "ses_fixture_a2,ses_fixture_a1,ses_fixture_arch,ses_fixture_gone,ses_fixture_t1,ses_fixture_t2",
    "flagged (CLI order, then unjoined) | rest (CLI order), got " .. ids(all))
  check(all[5].badge_kind == nil and #all[5].items == 0, "unflagged rows carry no badge")
  check(all[1] == flagged[2], "flagged rows are the same objects in both views")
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
    "goose:20990101_1,ses_fixture_a1,ses_fixture_a2,ses_fixture_arch,ses_fixture_gone,ses_fixture_b1,ses_fixture_t1,ses_fixture_t2",
    "union: item ids then tagged ids, deduped, got " .. table.concat(u, ","))
  check(#model.union_ids(doc, nil) == 6, "no tagged map -> item ids only")
end

-- 8. SUBAGENT CHILD -> ROOT mapping via matched_ids.
do
  local cli_root = {
    id = "ses_root_1",
    title = "Root Session",
    directory = "/proj/root",
    effective_state = "working",
    matched_ids = { "ses_child_1", "ses_child_2" },
  }
  local idx = model.index_rows({ cli_root })
  check(idx["ses_child_1"] == cli_root, "child_1 maps to root row")
  check(idx["ses_child_2"] == cli_root, "child_2 maps to root row")
  check(idx["ses_root_1"] == cli_root, "fallback: root id maps to root row")

  -- Fallback when matched_ids is missing or empty
  local cli_plain = { id = "ses_plain_root", title = "Plain" }
  local idx_plain = model.index_rows({ cli_plain, { id = "ses_empty_matched", matched_ids = {} } })
  check(idx_plain["ses_plain_root"] == cli_plain, "missing matched_ids falls back to id")
  check(idx_plain["ses_empty_matched"].id == "ses_empty_matched", "empty matched_ids falls back to id")

  -- Flagged rows: items naming child sessions and/or root session map to root row,
  -- deduped to the single root row, id = root id, title/dir/state from CLI root row,
  -- badge = most urgent, items attached = union.
  local item_info = { kind = "info", text = "Info for child 1", sessions = { { id = "ses_child_1", title = "Child 1 Title" } } }
  local item_blocker = { kind = "blocker", text = "Blocker for child 2", sessions = { { id = "ses_child_2", title = "Child 2 Title" } } }
  local item_multi = { kind = "decision", text = "Decision naming both", sessions = { { id = "ses_child_1" }, { id = "ses_root_1" } } }
  local item_unjoined = { kind = "error", text = "Error for unjoined", sessions = { { id = "ses_unjoined_child", title = "Unjoined Child", directory_exists = false } } }

  local prog = {
    items = { item_info, item_blocker, item_multi, item_unjoined },
  }
  local fl_sub = model.flagged_rows(prog, idx)
  check(#fl_sub == 2, "2 rows: 1 deduped joined root + 1 unjoined, got " .. #fl_sub)

  local root_row = fl_sub[1]
  check(root_row.id == "ses_root_1", "row id is root id, got " .. tostring(root_row.id))
  check(root_row.title == "Root Session", "title comes from CLI root row")
  check(root_row.directory == "/proj/root", "directory comes from CLI root row")
  check(root_row.effective_state == "working", "state comes from CLI root row")
  check(root_row.joined == true, "joined is true")
  check(root_row.badge_kind == "decision", "most urgent badge wins (decision over blocker, info)")
  check(#root_row.items == 3, "items attached is union of items without duplication, got " .. #root_row.items)
  check(root_row.items[1] == item_info and root_row.items[2] == item_blocker and root_row.items[3] == item_multi, "items in appearance order")

  local unjoined_row = fl_sub[2]
  check(unjoined_row.id == "ses_unjoined_child", "unjoined row id preserved")
  check(unjoined_row.joined == false, "unjoined row joined is false")
  check(unjoined_row.title == "Unjoined Child", "unjoined row title from item")
  check(unjoined_row.dir_missing == true, "unjoined dir_missing preserved")
  check(#unjoined_row.items == 1 and unjoined_row.items[1] == item_unjoined, "unjoined items attached")

  -- All view partition and dedupe must use root ids:
  -- root_row is already in fl_sub, so cli_root in cli_rows must be deduped (placed in head, not duplicated in tail).
  local all_sub = model.all_rows(fl_sub, { cli_root }, { "ses_root_1" })
  check(#all_sub == 2, "all view has exactly 2 rows (flagged root + unjoined), got " .. #all_sub)
  check(all_sub[1] == root_row, "flagged root placed first")
  check(all_sub[2] == unjoined_row, "unjoined placed after")
end

-- TOP ITEM: stall-watch's pick, with fallbacks for older snapshots.
do
  local i1 = { fingerprint = "fp-t1", kind = "decision", sessions = { { id = "ses_fixture_t_a" } } }
  local i2 = { fingerprint = "fp-t2", kind = "info", top = true, sessions = { { id = "ses_fixture_t_b" } } }
  local i3 = { fingerprint = "fp-t3", kind = "info", sessions = { { id = "ses_fixture_t_c" } } }
  check(model.top_item({ i1, i2, i3 }, "fp-t3") == i3, "top_fingerprint wins")
  check(model.top_item({ i1, i2, i3 }, nil) == i2, "no fingerprint -> item.top")
  check(model.top_item({ i1, i2, i3 }, "fp-missing") == i2, "unmatched fingerprint -> item.top")
  check(model.top_item({ i1, i3 }, vim.NIL) == i1, "older snapshot -> first item")
  check(model.top_item({ vim.NIL, i3 }, nil) == i3, "non-table items skipped")
  check(model.top_item({}, "fp-t1") == nil and model.top_item(vim.NIL) == nil, "no items -> nil")

  local prow = model.program_rows({ programs = { {
    tag = "gamma", top_fingerprint = "fp-t3", top_reason = "because", items = { i1, i2, i3 } } } })[1]
  check(prow.top == i3 and prow.top_reason == "because", "program row carries top + reason")
  check(model.program_rows({ programs = { { tag = "g", top_reason = vim.NIL, items = { i1 } } } })[1].top_reason == nil,
    "null top_reason -> nil")

  local fl = model.flagged_rows(prow, {})
  check(ids(fl) == "ses_fixture_t_c,ses_fixture_t_a,ses_fixture_t_b", "top session sorted first, rest in item order, got " .. ids(fl))
  check(fl[1].has_top == true and fl[2].has_top == nil, "only the top row is marked")
  local cli = {
    { id = "ses_fixture_t_a" }, { id = "ses_fixture_t_x" }, { id = "ses_fixture_t_b" }, { id = "ses_fixture_t_c" },
  }
  local fl2 = model.flagged_rows(prow, model.index_rows(cli))
  local all = model.all_rows(fl2, cli, { "ses_fixture_t_x" })
  check(ids(all) == "ses_fixture_t_c,ses_fixture_t_a,ses_fixture_t_b,ses_fixture_t_x",
    "all view: top first, flagged in CLI order, then tagged, got " .. ids(all))
  local noprow = model.flagged_rows({ items = { i1, i3 } }, {})
  check(ids(noprow) == "ses_fixture_t_a,ses_fixture_t_c", "no top on the row -> order untouched")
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
  check(#ny1 == 1 and ny1[1].kind == "decision", "stale blocker not added as extra under urgent top")

  -- needs_you_items: non-stale unanswered urgent item IS added when no top_reason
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

print("LUA_TEST_OK " .. N)
