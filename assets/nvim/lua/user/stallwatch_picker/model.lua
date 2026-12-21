-- stallwatch_picker/model.lua
--
-- Pure row model for the stall-watch picker (workstation-p8ch).
--
-- Input is ONE snapshot fetched at open by source.lua:
--   { doc = <items.sh --json v1>, tagged = { [tag] = { sid, ... } },
--     rows = <oc-session-list --with-state --fold --ids rows>, warnings = {...} }
-- Everything here is a pure function of that snapshot, so moving between
-- screens never waits on I/O.
--
-- Note: JSON nulls are normalised to Lua nil at the boundary (source.lua luanil);
-- the model still tolerates vim.NIL defensively.
--
-- PURE: MUST NOT require telescope.* or plenary.*. No vim.system, no vim.fn,
-- no vim.api, no vim.notify. CI loads this under `nvim --clean -l`.

local M = {}

--- Urgency order of item kinds, mirrored from the read command's contract
--- ("decision > blocker > error > stalled > follow_up > declared_wait > info").
--- Used for the badge of a session named by several items, and for the order
--- of kinds in a program row's count breakdown.
M.KIND_ORDER = { "decision", "blocker", "error", "stalled", "follow_up", "declared_wait", "info" }

M.KIND_RANK = {}
for i, k in ipairs(M.KIND_ORDER) do
  M.KIND_RANK[k] = i
end

--- Every field of the v1 contract this picker reads, as a dotted path where
--- `[]` means "each element". The field-presence test walks the fixture with
--- this list, so a field the picker starts reading must be added here AND to
--- the fixture -- contract drift becomes a deliberate fixture edit.
M.READS = {
  "version",
  "latest_digest",
  "programs[].tag",
  "programs[].armed",
  "programs[].enabled",
  "programs[].last_tick_activity",
  "programs[].top_fingerprint",
  "programs[].top_reason",
  "programs[].needs_you_fps",
  "programs[].items[].fingerprint",
  "programs[].items[].top",
  "programs[].items[].kind",
  "programs[].items[].text",
  "programs[].items[].status",
  "programs[].items[].what_changed",
  "programs[].items[].stale",
  "programs[].items[].updated_at",
  "programs[].items[].answered_at",
  "programs[].items[].sessions[].id",
  "programs[].items[].sessions[].goose_id",
  "programs[].items[].sessions[].title",
  "programs[].items[].sessions[].directory",
  "programs[].items[].sessions[].directory_exists",
  "programs[].coordinator.goose_id",
  "programs[].brief.last_update.text",
  "programs[].brief.last_update.at",
  "programs[].brief.quiet_tick.text",
  "programs[].brief.quiet_tick.at",
  "programs[].brief.open_alerts.total",
  "programs[].brief.open_alerts.novel",
  "programs[].brief.open_alerts.known",
  "programs[].brief.open_alerts.other",
  "programs[].brief.open_alerts.top[].disposition",
  "programs[].brief.open_alerts.top[].label",
  "programs[].brief.open_alerts.top[].events",
  "programs[].brief.open_alerts.top[].last_at",
  "programs[].brief.completions[].reason",
  "programs[].brief.finished_session_ids",
  "programs[].brief.worker_end_kinds",
  "programs[].brief.spend_today_usd",
}

--- Rank of a kind; unknown kinds sort after every known one (additive contract
--- fields must not crash the picker, and an unknown kind is not more urgent
--- than a known one).
function M.kind_rank(kind)
  return M.KIND_RANK[kind] or (#M.KIND_ORDER + 1)
end

local function nonempty(s)
  if type(s) == "string" and s ~= "" then
    return s
  end
  return nil
end

local function list(t)
  if type(t) == "table" and vim.islist(t) then
    return t
  end
  return {}
end

--- Parse the contract's ISO-8601 timestamps ("2026-01-01T12:00:00.123456+00:00",
--- also "Z" or no offset) to epoch MILLISECONDS. Pure arithmetic: os.time()
--- would interpret the fields in the LOCAL zone. Returns nil on anything else.
function M.iso_ms(s)
  if type(s) ~= "string" then
    return nil
  end
  local y, mo, d, h, mi, sec, rest =
    s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)(.*)$")
  if not y then
    return nil
  end
  local frac, tz = "", rest
  if rest:sub(1, 1) == "." then
    frac, tz = rest:match("^(%.%d+)(.*)$")
    if not frac then
      return nil
    end
  end
  y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
  local ih, imi, isec = tonumber(h), tonumber(mi), tonumber(sec)
  if mo < 1 or mo > 12 or d < 1 or d > 31 or ih > 23 or imi > 59 or isec > 60 then
    return nil
  end
  -- days_from_civil (H. Hinnant), valid for the proleptic Gregorian calendar.
  local yy = (mo <= 2) and (y - 1) or y
  local era = math.floor(yy / 400)
  local yoe = yy - era * 400
  local mp = (mo + 9) % 12
  local doy = math.floor((153 * mp + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  local days = era * 146097 + doe - 719468
  local secs = days * 86400 + ih * 3600 + imi * 60 + isec
  if tz ~= "" and tz ~= "Z" then
    local sign, oh, om = tz:match("^([+-])(%d%d):?(%d%d)$")
    if not sign then
      return nil
    end
    local ioh, iom = tonumber(oh), tonumber(om)
    if ioh > 23 or iom > 59 then
      return nil
    end
    local off = ioh * 3600 + iom * 60
    secs = (sign == "+") and (secs - off) or (secs + off)
  end
  local ms = 0
  if frac ~= "" then
    ms = math.floor(tonumber("0" .. frac) * 1000)
  end
  return secs * 1000 + ms
end

--- Open-item counts for one program: total, and per kind in KIND_ORDER
--- (unknown kinds after, alphabetically). Zero-count kinds are omitted.
--- @return { total: integer, by_kind: { kind: string, n: integer }[] }
function M.counts(program)
  local items = list(type(program) == "table" and program.items)
  local n = {}
  local total = 0
  for _, it in ipairs(items) do
    if type(it) == "table" then
      total = total + 1
      local k = nonempty(it.kind) or "unknown"
      n[k] = (n[k] or 0) + 1
    end
  end
  local by_kind = {}
  for _, k in ipairs(M.KIND_ORDER) do
    if n[k] then
      table.insert(by_kind, { kind = k, n = n[k] })
      n[k] = nil
    end
  end
  local rest = vim.tbl_keys(n)
  table.sort(rest)
  for _, k in ipairs(rest) do
    table.insert(by_kind, { kind = k, n = n[k] })
  end
  return { total = total, by_kind = by_kind }
end

function M.coord_row_id(goose_id)
  return "goose:" .. goose_id
end

--- A row good enough for flow:accept. accept re-resolves only via discovery
--- (b:oc_session_id == "goose:<id>"); decide reads id + dir_missing; dispatch
--- reads anchor_msg_id. No dir claim: unknown is not "missing".
function M.minimal_coord_row(tag, goose_id)
  return { id = M.coord_row_id(goose_id), title = "📋 " .. (nonempty(tag) or "?") }
end

--- Coordinator state of one program, by what <C-o> will do (design §2).
--- @return { goose_id: string|nil, row: table|nil, state: string }
function M.coord_of(p, by_id)
  p = type(p) == "table" and p or {}
  local c = p.coordinator
  if c == nil or c == vim.NIL then
    return { state = "unsupported" }
  end
  local gid = type(c) == "table" and nonempty(c.goose_id) or nil
  if not gid then
    return { state = "none" }
  end
  local row = type(by_id) == "table" and by_id[M.coord_row_id(gid)] or nil
  if type(row) ~= "table" then
    return { goose_id = gid, state = "unresolved" }
  end
  return { goose_id = gid, row = row, state = row.dir_missing == true and "dir_missing" or "live" }
end

--- Screen 1 rows: one per program, in the READ COMMAND'S ORDER (stable
--- between opens, so cursor restore by position is meaningful). Urgency is
--- carried in the row text, never by re-sorting.
---
--- Each row also carries `top`, the ONE item stall-watch wants the human to
--- look at (see M.top_item), and `top_reason`, why it was picked (nil when
--- the pick came from the fallback order).
function M.program_rows(doc, by_id)
  local out = {}
  for _, p in ipairs(list(type(doc) == "table" and doc.programs)) do
    if type(p) == "table" then
      local armed, enabled = nil, nil
      if type(p.armed) == "boolean" then
        armed = p.armed
      end
      if type(p.enabled) == "boolean" then
        enabled = p.enabled
      end
      local last_run_at = nonempty(p.last_run_at)
      local brief = (type(p.brief) == "table" and p.brief ~= vim.NIL) and p.brief or nil
      table.insert(out, {
        tag = nonempty(p.tag) or "(unnamed)",
        armed = armed,
        enabled = enabled,
        last_tick_ms = M.iso_ms(p.last_tick_activity),
        last_run_at = last_run_at,
        last_run_ms = M.iso_ms(last_run_at),
        wake_pending = p.wake_pending == true,
        items = list(p.items),
        counts = M.counts(p),
        top = M.top_item(p.items, p.top_fingerprint),
        top_reason = nonempty(p.top_reason),
        coord = M.coord_of(p, by_id),
        brief = brief,
        needs_you_fps = (type(p.needs_you_fps) == "table" and vim.islist(p.needs_you_fps)) and p.needs_you_fps or nil,
      })
    end
  end
  return out
end

--- The program's top item: the item whose fingerprint is the program's
--- `top_fingerprint`, else the item marked `top = true`, else -- for
--- snapshots that predate those additive fields -- the first item in
--- contract order. nil when there are no items.
function M.top_item(items, top_fingerprint)
  local fp = nonempty(top_fingerprint)
  local first, marked
  for _, it in ipairs(list(items)) do
    if type(it) == "table" then
      if fp and it.fingerprint == fp then
        return it
      end
      first = first or it
      if not marked and it.top == true then
        marked = it
      end
    end
  end
  return marked or first
end

M.URGENT_KINDS = { decision = true, blocker = true, error = true, stalled = true }
-- Matches session_switcher.model.STATES active/attention vocabulary.
M.ACTIVE_WORKER_STATES = { working = true, blocked = true, retry = true, error = true }

local function is_answered(it)
  local ans_ms = M.iso_ms(it.answered_at)
  if not ans_ms then
    return false
  end
  local upd_ms = M.iso_ms(it.updated_at)
  return not upd_ms or upd_ms <= ans_ms
end

--- Actionable items for the Screen 1 "NEEDS YOU" section, respecting
--- items.py's ranking (`prow.top` + `prow.top_reason`):
---   - Answered items (`answered_at >= updated_at`) are never surfaced.
---   - When `top_reason` is present, show ONLY `top` (if unanswered) so the
---     coordinator's explicit pick is never contradicted by parked decisions.
---   - Otherwise, if `top` is an urgent kind (decision/blocker/error/stalled),
---     show `top` plus up to 2 additional non-stale unanswered urgent items.
---   - If `top` is a non-stale follow_up, show ONLY `top`.
---   - If `top` is passive (`declared_wait`/`info`) or stale follow_up with no
---     `top_reason`, return {} so the footer carries the counts cleanly.
--- @param prow table|nil
--- @return table[]
function M.needs_you_items(prow)
  if type(prow) ~= "table" then
    return {}
  end
  local items = list(prow.items)
  if #items == 0 then
    return {}
  end
  if type(prow.needs_you_fps) == "table" and vim.islist(prow.needs_you_fps) then
    local map = {}
    for _, it in ipairs(items) do
      if type(it) == "table" then
        local fp = nonempty(it.fingerprint)
        if fp and map[fp] == nil then
          map[fp] = it
        end
      end
    end
    local out = {}
    local emitted = {}
    for _, fp in ipairs(prow.needs_you_fps) do
      local s = nonempty(fp)
      if s and map[s] and not emitted[s] then
        emitted[s] = true
        table.insert(out, map[s])
      end
    end
    return out
  end

  local top = prow.top
  if not vim.tbl_contains(items, top) then
    top = items[1]
  end
  if type(top) ~= "table" or is_answered(top) then
    return {}
  end
  local top_kind = nonempty(top.kind) or ""
  local has_reason = nonempty(prow.top_reason) ~= nil
  if has_reason then
    return { top }
  end
  if M.URGENT_KINDS[top_kind] then
    local out = { top }
    for _, it in ipairs(items) do
      if #out >= 3 then
        break
      end
      if type(it) == "table" and it ~= top and it.stale ~= true and not is_answered(it)
        and M.URGENT_KINDS[nonempty(it.kind) or ""] then
        table.insert(out, it)
      end
    end
    return out
  end
  if top_kind == "follow_up" and top.stale ~= true then
    return { top }
  end
  return {}
end

--- Live / stalled workers for one program on Screen 1.
--- Includes:
---   1. Tagged non-coordinator sessions currently in an active state
---      (working / blocked / question / error) -- ALWAYS shown, never
---      carrying an `end_kind` tag while running.
---   2. Tagged non-coordinator idle sessions that are NOT in
---      `brief.finished_session_ids` AND have a non-text `end_kind` in
---      `brief.worker_end_kinds`.
--- Active workers sort ahead of idle abnormal-ending workers; CLI order is
--- preserved within each group.
--- @param prow table|nil
--- @param cli_rows table[]|nil
--- @param tagged_ids string[]|nil
--- @return table[]
function M.live_workers(prow, cli_rows, tagged_ids)
  if type(prow) ~= "table" then
    return {}
  end
  local tagged = {}
  for _, sid in ipairs(list(tagged_ids)) do
    local s = nonempty(sid)
    if s then
      tagged[s] = true
    end
  end
  local coord_id = type(prow.coord) == "table" and nonempty(prow.coord.goose_id)
    and M.coord_row_id(prow.coord.goose_id) or nil
  local brief = type(prow.brief) == "table" and prow.brief or {}
  local finished = {}
  for _, sid in ipairs(list(brief.finished_session_ids)) do
    local s = nonempty(sid)
    if s then
      finished[s] = true
    end
  end
  local end_kinds = type(brief.worker_end_kinds) == "table" and brief.worker_end_kinds or {}

  local active, stalled = {}, {}
  for _, r in ipairs(list(cli_rows)) do
    if type(r) == "table" then
      local sid = nonempty(r.id)
      local pid = nonempty(r.pigeon_session_id)
      if sid and sid ~= coord_id and (tagged[sid] or (pid and tagged[pid])) then
        local st = nonempty(r.effective_state) or ""
        if M.ACTIVE_WORKER_STATES[st] then
          table.insert(active, { row = r, active = true, end_kind = nil })
        elseif st == "idle" and not finished[sid] and not (pid and finished[pid]) then
          local ek = nonempty(end_kinds[sid]) or (pid and nonempty(end_kinds[pid]))
          if ek and ek ~= "text" then
            table.insert(stalled, { row = r, active = false, end_kind = ek })
          end
        end
      end
    end
  end
  vim.list_extend(active, stalled)
  return active
end

--- requested-id -> CLI root row, for the left-join.
--- Maps each id in row.matched_ids to row, falling back to row.id.
function M.index_rows(rows)
  local by_id = {}
  for _, r in ipairs(list(rows)) do
    if type(r) == "table" and nonempty(r.id) then
      local matched = list(r.matched_ids)
      if #matched > 0 then
        for _, mid in ipairs(matched) do
          if nonempty(mid) then
            by_id[mid] = r
          end
        end
      end
      if not by_id[r.id] then
        by_id[r.id] = r
      end
      local pid = nonempty(r.pigeon_session_id)
      if pid and not by_id[pid] then
        by_id[pid] = r
      end
    end
  end
  return by_id
end

--- True iff row is demoted: missing directory (joined or unjoined) or legacy ses_ ID.
function M.is_demoted_session(row)
  if type(row) ~= "table" then
    return false
  end
  if row.dir_missing == true then
    return true
  end
  if type(row.id) == "string" and row.id:sub(1, 4) == "ses_" then
    return true
  end
  return false
end

--- Screen 2 flagged / needs-you view: ITEM-DRIVEN rows for actionable items.
---
--- Built from M.needs_you_items(prow) and LEFT-JOINED to CLI rows by id
--- (via index_rows, which maps matched_ids, id, and pigeon_session_id).
--- If an item names a child session, index_rows maps it to its root row.
--- A session the CLI did not return (archived, deleted, filtered) still gets
--- a row from item data alone -- that is the whole reason the rows are item-driven.
---
--- Order: first appearance while walking needs_you_items in contract order.
--- Several item sessions resolving to the same root appear ONCE as the root row,
--- carrying the union of needs_you_items naming it or any of its matched children,
--- with the most urgent kind as its badge.
---
--- Joined rows are a shallow copy of the CLI row (so act.decide and the jump
--- dispatch see every field they normally do: id, dir_missing, directory,
--- anchor_msg_id, ...). Unjoined rows fall back to:
---   title       = item session title, else the id
---   directory   = item session directory
---   dir_missing = (directory_exists == false)
--- and carry no effective_state / lastActivity (rendered blank).
---
--- Resolve an item session object `{ id, goose_id? }` against `by_id`.
--- Checks `s.id` first (matching CLI id, `matched_ids`, or live `pigeon_session_id`),
--- then falls back to `"goose:" .. s.goose_id` so >7d reaped `gse_` rows (whose CLI
--- row has `pigeon_session_id == nil`) still join without duplicating in Screen 2.
local function lookup_cli(s, by_id)
  if type(s) ~= "table" or type(by_id) ~= "table" then
    return nil
  end
  local sid = nonempty(s.id)
  if sid and type(by_id[sid]) == "table" then
    return by_id[sid]
  end
  local gid = nonempty(s.goose_id)
  if gid then
    local gkey = M.coord_row_id(gid)
    if type(by_id[gkey]) == "table" then
      return by_id[gkey]
    end
  end
  return nil
end

--- Map resolved session key -> list of ALL open items in prow.items naming it
--- (in contract order, deduped). Separates preview items (every open item
--- citing a session) from pinning and `[kind]` badges (needs_you_fps only).
local function items_by_session(prow, by_id)
  local map = {}
  if type(prow) ~= "table" then
    return map
  end
  by_id = type(by_id) == "table" and by_id or {}
  for _, item in ipairs(list(prow.items)) do
    if type(item) == "table" then
      for _, s in ipairs(list(item.sessions)) do
        local sid = type(s) == "table" and nonempty(s.id)
        if sid then
          local cli = lookup_cli(s, by_id)
          local key = cli and nonempty(cli.id) or sid
          map[key] = map[key] or {}
          if not vim.tbl_contains(map[key], item) then
            table.insert(map[key], item)
          end
        end
      end
    end
  end
  return map
end

--- Screen 2 needs-you view: ITEM-DRIVEN rows from M.needs_you_items(prow).
---
--- Built from M.needs_you_items(prow) sessions and LEFT-JOINED to CLI rows by
--- id (via index_rows) or optional `s.goose_id` fallback (`"goose:" .. goose_id`).
--- Pinning and `[kind]` badge come strictly from
--- needs_you_items; row.items carries needs_you items first followed by any
--- additional open items in prow.items naming that session so the previewer
--- never hides parked or passive items citing it.
---
--- Partitions resulting rows into pinned (where not is_demoted_session) and
--- demoted (where is_demoted_session), preserving item order within each.
--- Runs top_first ONLY on pinned rows so demoted sessions are never hoisted
--- to row 1. Returns pinned followed by demoted.
---
--- @param prow table a row from M.program_rows
--- @param by_id table from M.index_rows
--- @return table[]
function M.needs_you_rows(prow, by_id)
  by_id = type(by_id) == "table" and by_id or {}
  local all_by_key = items_by_session(prow, by_id)
  local out, seen = {}, {}
  for _, item in ipairs(M.needs_you_items(prow)) do
    if type(item) == "table" then
      for _, s in ipairs(list(item.sessions)) do
        local sid = type(s) == "table" and nonempty(s.id)
        if sid then
          local cli = lookup_cli(s, by_id)
          local key = cli and nonempty(cli.id) or sid
          local row = seen[key]
          if not row then
            if cli then
              row = vim.tbl_extend("force", {}, cli)
              row.joined = true
            else
              row = {
                id = sid,
                title = nonempty(s.title) or sid,
                directory = nonempty(s.directory),
                dir_missing = s.directory_exists == false,
                joined = false,
              }
            end
            local ikind = nonempty(item.kind)
            row.badge_kind = ikind
            row.items = {}
            seen[key] = row
            table.insert(out, row)
          elseif M.kind_rank(nonempty(item.kind)) < M.kind_rank(row.badge_kind) then
            row.badge_kind = nonempty(item.kind)
          end
          if not vim.tbl_contains(row.items, item) then
            table.insert(row.items, item)
          end
          if type(prow) == "table" and item == prow.top then
            row.has_top = true
          end
        end
      end
    end
  end
  for _, row in ipairs(out) do
    for _, extra in ipairs(all_by_key[row.id] or {}) do
      if not vim.tbl_contains(row.items, extra) then
        table.insert(row.items, extra)
      end
    end
  end
  local pinned, demoted = {}, {}
  for _, row in ipairs(out) do
    if M.is_demoted_session(row) then
      table.insert(demoted, row)
    else
      table.insert(pinned, row)
    end
  end
  M.top_first(pinned)
  vim.list_extend(pinned, demoted)
  return pinned
end

M.flagged_rows = M.needs_you_rows

--- Move the row holding the program's top item to the front, so the
--- picker's default selection -- and <CR> -- lands on it. The order of the
--- other rows is untouched.
function M.top_first(rows)
  for i, r in ipairs(rows) do
    if type(r) == "table" and r.has_top == true then
      if i > 1 then
        table.remove(rows, i)
        table.insert(rows, 1, r)
      end
      break
    end
  end
  return rows
end

--- Screen 2 all view: a STABLE PARTITION of the one CLI result.
---
--- pinned needs_you rows first, then the program's other tagged roots, each
--- group in oc-session-list order. Demoted needs_you rows (dir_missing or
--- legacy ses_ id) are placed in demoted_tail after all healthy tagged CLI rows.
--- Unplaced (unjoined) needs_you rows are appended to head (pinned) or
--- demoted_tail (demoted) in item order.
---
--- When `prow` is passed, tail rows also carry any non-needs_you open items
--- naming them in `row.items` (for the previewer), while keeping `badge_kind`
--- nil so passive/parked items never pin or badge them.
---
--- @param needs_you table[] from M.needs_you_rows
--- @param cli_rows table[] snapshot rows, CLI order
--- @param tagged_ids string[]|nil root ids carrying this program's tag
--- @param prow table|nil optional program row to attach preview items on tail rows
--- @param by_id table|nil optional index from M.index_rows
function M.all_rows(needs_you, cli_rows, tagged_ids, prow, by_id)
  local pinned_by_id, demoted_by_id = {}, {}
  for _, f in ipairs(list(needs_you)) do
    local fid = type(f) == "table" and nonempty(f.id)
    if fid then
      if M.is_demoted_session(f) then
        demoted_by_id[fid] = f
      else
        pinned_by_id[fid] = f
      end
    end
  end
  local tagged = {}
  for _, sid in ipairs(list(tagged_ids)) do
    local tsid = nonempty(sid)
    if tsid then
      tagged[tsid] = true
    end
  end
  local all_by_key = type(prow) == "table"
    and items_by_session(prow, type(by_id) == "table" and by_id or M.index_rows(cli_rows))
    or {}
  local head, tail, demoted_tail, placed = {}, {}, {}, {}
  for _, r in ipairs(list(cli_rows)) do
    local sid = type(r) == "table" and nonempty(r.id)
    if sid then
      if pinned_by_id[sid] then
        table.insert(head, pinned_by_id[sid])
        placed[sid] = true
      elseif demoted_by_id[sid] then
        table.insert(demoted_tail, demoted_by_id[sid])
        placed[sid] = true
      elseif tagged[sid] then
        local copy = vim.tbl_extend("force", {}, r)
        copy.joined = true
        copy.items = all_by_key[sid] and vim.list_extend({}, all_by_key[sid]) or {}
        table.insert(tail, copy)
      end
    end
  end
  for _, f in ipairs(list(needs_you)) do
    local fid = type(f) == "table" and nonempty(f.id)
    if fid and not placed[fid] then
      if M.is_demoted_session(f) then
        table.insert(demoted_tail, f)
      else
        table.insert(head, f)
      end
    end
  end
  M.top_first(head)
  vim.list_extend(head, tail)
  vim.list_extend(head, demoted_tail)
  return head
end

--- Union of every session id the snapshot needs from oc-session-list: item
--- sessions of every program plus every program's tagged ids. Deduped,
--- first-seen order (deterministic argv).
function M.union_ids(doc, tagged)
  local out, seen = {}, {}
  local function add(sid)
    if nonempty(sid) and not seen[sid] then
      seen[sid] = true
      table.insert(out, sid)
    end
  end
  for _, p in ipairs(list(type(doc) == "table" and doc.programs)) do
    local c = type(p) == "table" and p.coordinator
    local gid = type(c) == "table" and nonempty(c.goose_id)
    if gid then
      add(M.coord_row_id(gid))
    end
    for _, it in ipairs(list(type(p) == "table" and p.items)) do
      for _, s in ipairs(list(type(it) == "table" and it.sessions)) do
        if type(s) == "table" then
          add(s.id)
          local sgid = nonempty(s.goose_id)
          if sgid then
            add(M.coord_row_id(sgid))
          end
        end
      end
    end
  end
  for _, p in ipairs(list(type(doc) == "table" and doc.programs)) do
    local tag = type(p) == "table" and nonempty(p.tag)
    for _, sid in ipairs(list(type(tagged) == "table" and tag and tagged[tag])) do
      add(sid)
    end
  end
  return out
end

return M
