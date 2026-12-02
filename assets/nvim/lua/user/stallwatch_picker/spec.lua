-- stallwatch_picker/spec.lua
--
-- Pure presentation for the stall-watch picker (workstation-p8ch): entry
-- text, ordinals, previewer lines, titles, and the pure subset of picker
-- options.
--
-- PURE: MUST NOT require telescope.* or plenary.*. No vim.system, no vim.fn,
-- no vim.api, no side effects. State glyphs, idle ages and the dir-gone mark
-- are the session switcher's, reused rather than copied so the two pickers
-- cannot drift.

local ss_model = require("user.session_switcher.model")
local ss_spec = require("user.session_switcher.spec")
local sw_model = require("user.stallwatch_picker.model")

local M = {}

M.SEP = "│"
M.NOT_ARMED_MARK = "[log-only]"
M.NOT_ENABLED_MARK = "[disabled]"
M.WAKE_PENDING_MARK = "⏳"
M.COORD_MARK = { live = "●", dir_missing = "✗", unresolved = "?", none = "○", unsupported = "○" }
M.PREVIEW_TITLE = "Program brief"
M.BRIEF_UPDATE_MAX_LINES = 8
M.BRIEF_WORKERS_MAX = 5

local function oneline(s)
  if type(s) == "string" then
    return (s:gsub("[\r\n]+", " "))
  end
  return nil
end

local function nonempty(s)
  if type(s) == "string" and s ~= "" then
    local cleaned = oneline(s)
    if cleaned:match("%S") then
      return cleaned
    end
  end
  return nil
end

local function basename(dir)
  local d = nonempty(dir)
  if not d then
    return "(no dir)"
  end
  local cleaned = d:gsub("/+$", "")
  if cleaned == "" then
    return "/"
  end
  return cleaned:match("([^/]+)$") or cleaned
end

--- "5 open (2 decision, 1 blocker, 2 info)" / "0 open".
function M.counts_text(counts)
  counts = type(counts) == "table" and counts or { total = 0, by_kind = {} }
  local total = type(counts.total) == "number" and counts.total or 0
  local s = string.format("%d open", total)
  local parts = {}
  for _, kn in ipairs(type(counts.by_kind) == "table" and counts.by_kind or {}) do
    if type(kn) == "table" then
      local n = type(kn.n) == "number" and kn.n or 0
      local kind = nonempty(kn.kind) or "unknown"
      table.insert(parts, string.format("%d %s", n, kind))
    end
  end
  if #parts > 0 then
    s = s .. " (" .. table.concat(parts, ", ") .. ")"
  end
  return s
end

--- Screen 1 row: `name · N open (k decision, m blocker) · ran 3h ago`,
--- plus a marker when the program is not armed (log-only), not enabled, or has a wake pending.
--- A missing last_run_at drops the "ran" part.
function M.program_display(prow, now_ms)
  prow = type(prow) == "table" and prow or {}
  local mark = type(prow.coord) == "table" and M.COORD_MARK[prow.coord.state]
  local tag = nonempty(prow.tag) or "(unnamed)"
  local parts = { tag, M.counts_text(prow.counts) }
  if type(prow.last_run_ms) == "number" then
    table.insert(parts, "ran " .. ss_spec.idle_age(prow.last_run_ms, now_ms) .. " ago")
  end
  local s = table.concat(parts, " · ")
  -- `== false`, not `~= true`: a MISSING field is "tolerated; that part of
  -- the row is blank" (design), and a marker would assert something unknown.
  if prow.armed == false then
    s = s .. " " .. M.NOT_ARMED_MARK
  end
  if prow.enabled == false then
    s = s .. " " .. M.NOT_ENABLED_MARK
  end
  if prow.wake_pending == true then
    s = s .. " " .. M.WAKE_PENDING_MARK
  end
  if mark then
    s = mark .. " " .. s
  end
  return s
end

function M.program_ordinal(prow)
  return (type(prow) == "table" and nonempty(prow.tag)) or ""
end

--- Ids a program row answers to in id mode (workstation-klqw): its
--- coordinator's -- `goose:<id>` (a bare goose id is normalised to that by
--- the switcher's id_query) and pigeon's `gse_...` id when oc-session-list
--- returned the coordinator row. Ids are NEVER put in the ordinal: they are
--- matched only by a prompt that is an id (ss_spec.id_query), so a short
--- digit string still cannot match a badge, a count or an id.
function M.program_ids(prow)
  local c = type(prow) == "table" and prow.coord
  if type(c) ~= "table" or type(c.goose_id) ~= "string" or c.goose_id == "" then
    return {}
  end
  if type(c.row) == "table" then
    local ids = ss_spec.session_ids_of(c.row)
    if #ids > 0 then
      return ids
    end
  end
  return { "goose:" .. c.goose_id }
end

--- Ids a Screen 2 row answers to: the switcher's own rule (row id, then
--- pigeon id), so both pickers find a session by the same names.
function M.session_ids(row)
  return ss_spec.session_ids_of(row)
end

--- `[kind]` for a flagged row, "" for an unflagged (all-view) row.
function M.badge(row)
  local k = type(row) == "table" and nonempty(row.badge_kind)
  return k and ("[" .. k .. "]") or ""
end

--- Screen 2 row: `kind badge · state glyph · title │ dir │ age [dir gone]`.
--- An unjoined row (the CLI did not return it) has no state or age: those
--- cells are blank, never a guessed glyph -- `~` would claim "stale data from
--- a dead source", which is a different statement.
function M.session_display(row, now_ms)
  row = type(row) == "table" and row or {}
  local joined = row.joined == true
  local glyph = joined and ss_spec.glyph_of(row) or " "
  local age = joined and ss_spec.idle_age(row.lastActivity, now_ms) or ""
  local title = nonempty(row.title) or nonempty(row.id) or "(untitled)"
  local lead = { glyph }
  local badge = M.badge(row)
  if badge ~= "" then
    table.insert(lead, 1, badge)
  end
  local s = table.concat(lead, " · ") .. " " .. title .. " " .. M.SEP .. " " .. basename(row.directory) .. " " .. M.SEP
  if age ~= "" then
    s = s .. " " .. age
  end
  if row.dir_missing == true then
    s = s .. " " .. ss_spec.DIR_MISSING_MARK
  end
  return s
end

--- Same exclusion rule as the switcher's ordinal: title and dir only, so
--- typing digits or a kind name does not match badges.
function M.session_ordinal(row)
  row = type(row) == "table" and row or {}
  return (nonempty(row.title) or nonempty(row.id) or "") .. " " .. basename(row.directory)
end

local function push_text(lines, prefix, text)
  local raw = type(text) == "string" and text or ""
  local first = true
  for line in raw:gmatch("[^\r\n]+") do
    table.insert(lines, (first and prefix or string.rep(" ", #prefix)) .. line)
    first = false
  end
  if first then
    table.insert(lines, prefix)
  end
end

--- `(new)`, `(changed: <what_changed>)`, `(stale)` markers for one item.
function M.item_marks(item)
  item = type(item) == "table" and item or {}
  local marks = {}
  if item.status == "new" then
    table.insert(marks, "(new)")
  elseif item.status == "changed" then
    local wc = nonempty(item.what_changed)
    table.insert(marks, wc and ("(changed: " .. wc .. ")") or "(changed)")
  end
  if item.stale == true then
    table.insert(marks, "(stale)")
  end
  return table.concat(marks, " ")
end

local function item_lines(lines, item, with_sessions)
  item = type(item) == "table" and item or {}
  local marks = M.item_marks(item)
  push_text(lines, "[" .. (nonempty(item.kind) or "?") .. "] ", item.text)
  if marks ~= "" then
    lines[#lines] = lines[#lines] .. " " .. marks
  end
  if with_sessions then
    for _, s in ipairs(type(item.sessions) == "table" and item.sessions or {}) do
      if type(s) == "table" then
        table.insert(lines, "    - " .. (nonempty(s.title) or nonempty(s.id) or "?"))
      end
    end
  end
end

--- Screen 1 previewer: ONLY the program's top item -- its `[kind] text`
--- with marks, the sessions it names, and `why: <top_reason>` when present --
--- then one `+N more open (M new)` line, M counting the other items whose
--- status is new/changed. Mirrors the chat digest: the human reads one
--- ask per program; the rest are a count, reachable per session on Screen 2.
function M.program_preview_lines(prow)
  local raw_items = type(prow) == "table" and prow.items
  local items = {}
  for _, it in ipairs(type(raw_items) == "table" and raw_items or {}) do
    if type(it) == "table" then
      table.insert(items, it)
    end
  end
  if #items == 0 then
    return { "(no open items)" }
  end
  local top = prow.top
  if not vim.tbl_contains(items, top) then
    top = items[1]
  end
  local lines = {}
  item_lines(lines, top, true)
  local why = nonempty(prow.top_reason)
  if why then
    table.insert(lines, "why: " .. why)
  end
  local more, fresh = 0, 0
  for _, it in ipairs(items) do
    if it ~= top then
      more = more + 1
      if it.status == "new" or it.status == "changed" then
        fresh = fresh + 1
      end
    end
  end
  if more > 0 then
    table.insert(lines, "")
    table.insert(lines, fresh > 0 and string.format("+%d more open (%d new)", more, fresh)
      or string.format("+%d more open", more))
  end
  return lines
end

--- Screen 2 previewer: the text of every item naming this session.
function M.session_preview_lines(row)
  local raw_items = type(row) == "table" and row.items
  local items = {}
  for _, it in ipairs(type(raw_items) == "table" and raw_items or {}) do
    if type(it) == "table" then
      table.insert(items, it)
    end
  end
  if #items == 0 then
    return { "(no open items name this session)" }
  end
  local lines = {}
  for i, item in ipairs(items) do
    if i > 1 then
      table.insert(lines, "")
    end
    item_lines(lines, item, false)
  end
  return lines
end

local function warn_suffix(warnings)
  if type(warnings) == "table" and #warnings > 0 then
    return string.format(" [⚠ %d]", #warnings)
  end
  return ""
end

function M.programs_title(warnings)
  return "Stall-watch programs  <C-o> coordinator" .. warn_suffix(warnings)
end

function M.coord_absent_message(tag, state)
  local t = nonempty(tag) or "(unnamed)"
  if state == "unsupported" then
    return "stall-watch: this stall-watch does not report coordinators (update it)"
  end
  return "stall-watch: no coordinator session bound for " .. t .. " (check its migration status)"
end

local function tbl_list(v)
  return (type(v) == "table" and vim.islist(v)) and v or {}
end

local function iso_age(iso_str, now_ms)
  local ms = sw_model.iso_ms(iso_str)
  if type(ms) ~= "number" or type(now_ms) ~= "number" then
    return nil
  end
  return ss_spec.idle_age(ms, now_ms)
end

local function coord_unread_text(row)
  if type(row) ~= "table" then
    return nil
  end
  local badge = ss_model.unread_badge(row)
  if badge == "" then
    return "0 unread"
  elseif badge == "·" then
    return nil
  elseif badge == "?" then
    return "? unread"
  end
  local n = badge:match("^%((%d+)%)$")
  return n and (n .. " unread") or nil
end

local function brief_status_line(prow, now_ms)
  local parts = {}
  local c = type(prow.coord) == "table" and prow.coord or {}
  if type(c.row) == "table" then
    table.insert(parts, nonempty(c.row.effective_state) or "?")
    local u = coord_unread_text(c.row)
    if u then
      table.insert(parts, u)
    end
  elseif c.state == "unresolved" then
    table.insert(parts, "coord ?")
  elseif c.state == "none" or c.state == "unsupported" then
    table.insert(parts, "no coord")
  end

  if type(prow.last_run_ms) == "number" and type(now_ms) == "number" then
    table.insert(parts, "ran " .. ss_spec.idle_age(prow.last_run_ms, now_ms) .. " ago")
  end

  local brief = type(prow.brief) == "table" and prow.brief or nil
  if brief and type(brief.spend_today_usd) == "number" and brief.spend_today_usd > 0 then
    table.insert(parts, string.format("~$%.2f today", brief.spend_today_usd))
  end

  local alerts = brief and type(brief.open_alerts) == "table" and brief.open_alerts or nil
  local total_alerts = alerts and type(alerts.total) == "number" and alerts.total or 0
  if total_alerts > 0 then
    local novel = type(alerts.novel) == "number" and alerts.novel or 0
    local word = total_alerts == 1 and "alert" or "alerts"
    if novel > 0 then
      table.insert(parts, string.format("⚠ %d %s (%d novel)", total_alerts, word, novel))
    else
      table.insert(parts, string.format("⚠ %d %s", total_alerts, word))
    end
  end

  if #parts == 0 then
    return nonempty(prow.tag) or "(unnamed)"
  end
  return table.concat(parts, " · ")
end

local function remaining_counts_text(all_items, shown_items)
  local shown = {}
  for _, it in ipairs(shown_items) do
    shown[it] = true
  end
  local n = {}
  local total = 0
  for _, it in ipairs(all_items) do
    if type(it) == "table" and not shown[it] then
      total = total + 1
      local k = nonempty(it.kind) or "unknown"
      n[k] = (n[k] or 0) + 1
    end
  end
  if total == 0 then
    return nil
  end
  local parts = {}
  for _, k in ipairs(sw_model.KIND_ORDER) do
    if n[k] then
      table.insert(parts, string.format("%d %s", n[k], k))
      n[k] = nil
    end
  end
  local rest = vim.tbl_keys(n)
  table.sort(rest)
  for _, k in ipairs(rest) do
    table.insert(parts, string.format("%d %s", n[k], k))
  end
  return "+" .. table.concat(parts, ", ")
end

local function push_section(lines, block)
  if #block == 0 then
    return
  end
  if #lines > 0 then
    table.insert(lines, "")
  end
  for _, l in ipairs(block) do
    table.insert(lines, l)
  end
end

--- Screen 1 previewer ("Program brief", Option A Triage Brief):
---   1. Status strip: coord state · unread · ran <age> · ~$X.XX today · ⚠ alerts
---   2. NEEDS YOU: actionable items respecting items.py's ranking + why:
---   3. ALERTS FIRING: open alert episodes (novel first, up to 3)
---   4. LIVE WORKERS: active workers + idle unfinished workers with abnormal end_kind
---   5. LAST UPDATE: coordinator's last substantive message + dim quiet-tick line
---   6. Footer: Shipped (24h) + remaining open item counts across all KIND_ORDER kinds
--- Degrades gracefully when `prow.brief` is absent or partially populated.
function M.program_brief_lines(prow, now_ms, live_workers)
  prow = type(prow) == "table" and prow or {}
  local brief = type(prow.brief) == "table" and prow.brief or nil
  local all_items = tbl_list(prow.items)
  local lines = { brief_status_line(prow, now_ms) }

  -- 2. NEEDS YOU
  local needs = sw_model.needs_you_items(prow)
  if #needs > 0 then
    local block = { #needs == 1 and "NEEDS YOU" or string.format("NEEDS YOU (%d)", #needs) }
    for _, it in ipairs(needs) do
      local age = iso_age(it.updated_at, now_ms)
      local kind = nonempty(it.kind) or "?"
      local prefix = age and string.format("• [%s %s] ", kind, age) or string.format("• [%s] ", kind)
      local marks = M.item_marks(it)
      push_text(block, prefix, it.text)
      if marks ~= "" then
        block[#block] = block[#block] .. " " .. marks
      end
      if it == prow.top then
        local why = nonempty(prow.top_reason)
        if why then
          table.insert(block, "  why: " .. why)
        end
      end
    end
    push_section(lines, block)
  end

  -- 3. ALERTS FIRING
  local alerts = brief and type(brief.open_alerts) == "table" and brief.open_alerts or nil
  local total_alerts = alerts and type(alerts.total) == "number" and alerts.total or 0
  if total_alerts > 0 then
    local breakdown = {}
    for _, key in ipairs({ "novel", "known", "other" }) do
      local v = type(alerts[key]) == "number" and alerts[key] or 0
      if v > 0 then
        table.insert(breakdown, string.format("%d %s", v, key))
      end
    end
    local hdr = #breakdown > 0
      and string.format("ALERTS FIRING (%d open: %s)", total_alerts, table.concat(breakdown, ", "))
      or string.format("ALERTS FIRING (%d open)", total_alerts)
    local block = { hdr }
    for _, a in ipairs(tbl_list(alerts.top)) do
      if type(a) == "table" then
        local age = iso_age(a.last_at, now_ms)
        local disp = nonempty(a.disposition) or "other"
        local label = nonempty(a.label) or "(alert)"
        local ev = type(a.events) == "number" and a.events or 1
        local lead = age and string.format("• [%s] %s: %s (%dx)", age, disp, label, ev)
          or string.format("• %s: %s (%dx)", disp, label, ev)
        table.insert(block, lead)
      end
    end
    push_section(lines, block)
  end

  -- 4. LIVE WORKERS
  local workers = tbl_list(live_workers)
  if #workers > 0 then
    local block = { string.format("LIVE WORKERS (%d)", #workers) }
    local limit = math.min(#workers, M.BRIEF_WORKERS_MAX)
    for i = 1, limit do
      local w = workers[i]
      local r = type(w) == "table" and type(w.row) == "table" and w.row or nil
      if r then
        local glyph = ss_spec.glyph_of(r)
        local st = nonempty(r.effective_state) or "?"
        local title = nonempty(r.title) or nonempty(r.id) or "(untitled)"
        local line
        if w.active then
          line = string.format("%s %s · %s", glyph, st, title)
        else
          local age = (type(r.lastActivity) == "number" and type(now_ms) == "number")
            and ss_spec.idle_age(r.lastActivity, now_ms) or nil
          local ek = nonempty(w.end_kind)
          local suffix = ek and (" [ended " .. ek .. "]") or ""
          line = age and string.format("%s %s %s · %s%s", glyph, st, age, title, suffix)
            or string.format("%s %s · %s%s", glyph, st, title, suffix)
        end
        table.insert(block, line)
      end
    end
    if #workers > limit then
      table.insert(block, string.format("  +%d more workers", #workers - limit))
    end
    push_section(lines, block)
  end

  -- 5. LAST UPDATE (+ quiet tick note)
  if brief then
    local lu = type(brief.last_update) == "table" and brief.last_update or nil
    local qt = type(brief.quiet_tick) == "table" and brief.quiet_tick or nil
    local lu_text = lu and type(lu.text) == "string" and lu.text:match("%S") and lu.text or nil
    local qt_text = qt and nonempty(qt.text) or nil
    if lu_text or qt_text then
      local block = {}
      if lu_text then
        local age = iso_age(lu.at, now_ms)
        table.insert(block, age and ("LAST UPDATE (" .. age .. " ago)") or "LAST UPDATE")
        local cleaned = (lu_text:gsub("\r", ""):gsub("%s+$", ""))
        local n = 0
        for line in (cleaned .. "\n"):gmatch("([^\n]*)\n") do
          n = n + 1
          if n > M.BRIEF_UPDATE_MAX_LINES then
            table.insert(block, "…")
            break
          end
          table.insert(block, line)
        end
      end
      if qt_text then
        local qage = iso_age(qt.at, now_ms)
        local qline = qage and string.format("quiet tick %s ago: %s", qage, qt_text)
          or ("quiet tick: " .. qt_text)
        table.insert(block, qline)
      end
      push_section(lines, block)
    end
  end

  -- 6. FOOTER: Shipped (24h) + remaining item counts
  local footer = {}
  local comps = brief and tbl_list(brief.completions) or {}
  if #comps > 0 then
    local reasons = {}
    for _, c in ipairs(comps) do
      local r = type(c) == "table" and nonempty(c.reason) or nil
      if r then
        table.insert(reasons, r)
      end
    end
    if #reasons > 0 then
      table.insert(footer, "Shipped (24h): " .. table.concat(reasons, " · "))
    end
  end

  local rem = remaining_counts_text(all_items, needs)
  if #needs == 0 then
    if rem then
      table.insert(footer, "Nothing waiting on you · " .. rem)
    else
      table.insert(footer, "Nothing waiting on you")
    end
  elseif rem then
    table.insert(footer, rem)
  end
  push_section(lines, footer)

  return lines
end

--- @param view "flagged"|"all"
function M.sessions_title(tag, view, warnings)
  local name = nonempty(tag) or "(unnamed)"
  local view_text = view == "all" and "all tagged" or "flagged"
  return string.format("%s · %s", name, view_text) .. warn_suffix(warnings)
end

function M.digest_title(mtime_ms, now_ms)
  if type(mtime_ms) ~= "number" then
    return "stall-watch digest"
  end
  return "stall-watch digest · " .. ss_spec.idle_age(mtime_ms, now_ms) .. " old"
end

--- 1-based position of `tag` in the Screen 1 results, or nil.
function M.selection_index(prows, tag)
  if not nonempty(tag) then
    return nil
  end
  for i, p in ipairs(type(prows) == "table" and prows or {}) do
    if type(p) == "table" and p.tag == tag then
      return i
    end
  end
  return nil
end

--- Pure picker options for Screen 1.
---
--- Ordering controls are the switcher's (sorting_strategy = "descending",
--- order-preserving tiebreak), so both pickers render the same way.
---
--- CURSOR RESTORE on <C-b>: telescope's `default_selection_index` is an index
--- into the RESULTS list, and Picker:get_row maps it through
--- sorting_strategy (descending: row = max_results - index). So passing the
--- program's position in the results is correct under "descending" and must
--- NOT be inverted by hand -- the test pins that.
---
--- selection_strategy = "closest" applies that index only while the prompt
--- is empty. Under the default "reset" telescope re-applies the index on
--- every keystroke, pinning the cursor to a row position a filter has
--- already emptied.
--- Both screens word-wrap result rows (telescope's `wrap_results`): program
--- and session rows carry counts, titles and directories that routinely run
--- past a half-width results pane. <leader>fs is not changed.
local function base_opts()
  local opts = ss_spec.picker_opts()
  opts.wrap_results = true
  return opts
end

function M.programs_picker_opts(prows, select_tag)
  local opts = base_opts()
  local idx = M.selection_index(prows, select_tag)
  if idx then
    opts.default_selection_index = idx
    opts.selection_strategy = "closest"
  end
  return opts
end

function M.sessions_picker_opts()
  return base_opts()
end

return M
