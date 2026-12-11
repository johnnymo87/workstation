-- oc_auto_attach.lua
--
-- External RPC entrypoint for oc-auto-attach (see pkgs/oc-auto-attach).
-- Called from outside via:
--
--   nvim --server <sock> --remote-expr \
--     'luaeval("require(\"user.oc_auto_attach\").open(_A)",
--              {sid="goose:20261211_1", dir="/abs/path", harness="goose"})'
--
-- Opens a new tab running `honk chat <goose-id>` in a terminal buffer.
-- The buffer variable `b:oc_session_id` and `statuses` key stay the PICKER id
-- (`goose:<goose-id>`), so session_switcher discovery matches the tab to its
-- row and the next pick jumps here instead of opening a second honk.

local M = {}

local statuses = {}

-- Full text of the last failure per sid. The visible notify below may be
-- truncated (or suppressed) to fit the command line; this keeps the whole
-- diagnostic somewhere non-blocking: `:lua =require("user.oc_auto_attach").errors`.
M.errors = {}

--- Notify without ever raising a hit-enter prompt (workstation-u8xx).
---
--- A message wider than the command line wraps and stops nvim at "Press
--- ENTER". While it waits there nvim does not serve RPC, and oc-auto-attach
--- polls status() over RPC -- so a failure message in a narrow pane (a
--- freshly created detached tmux server is 80 columns) hung the caller
--- forever. Truncate to v:echospace (screen cells free on the command line),
--- measured in DISPLAY width, and show nothing at all when there is no room.
local function safe_notify(msg, level)
  local room = tonumber(vim.v.echospace) or 0
  if room < 12 then return end
  if vim.fn.strdisplaywidth(msg) > room then
    local cut = room - 3
    while cut > 0 and vim.fn.strdisplaywidth(vim.fn.strcharpart(msg, 0, cut)) > room - 3 do
      cut = cut - 1
    end
    msg = vim.fn.strcharpart(msg, 0, cut) .. "..."
  end
  vim.notify(msg, level)
end
M._safe_notify = safe_notify

--- Query attach status for a session ID.
--- @param sid string
--- @return string "running" | "failed" | "exited" | "unknown"
function M.status(sid)
  if type(sid) ~= "string" or sid == "" then return "unknown" end
  return statuses[sid] or "unknown"
end

--- Open a new tab with `honk chat <goose-id>` running in a terminal buffer.
--- @param opts table  { sid: string, dir: string, settle_ms?: number, harness?: "goose" }
--- @return integer 1  (so --remote-expr has something to print)
function M.open(opts)
  -- Validate synchronously so --remote-expr returns a meaningful status.
  if type(opts) ~= "table" then return 0 end
  -- Digits and one underscore only: the remainder becomes an argv element.
  local sid_ok = type(opts.sid) == "string" and opts.sid:match("^goose:[0-9]+_[0-9]+$") ~= nil
  if not sid_ok then
    safe_notify("oc_auto_attach: invalid sid", vim.log.levels.ERROR)
    return 0
  end
  if type(opts.dir) ~= "string" or vim.fn.isdirectory(opts.dir) == 0 then
    safe_notify("oc_auto_attach: invalid or missing dir", vim.log.levels.ERROR)
    return 0
  end
  local label = "honk chat"

  local settle_threshold_ms = tonumber(opts.settle_ms) or 8000

  statuses[opts.sid] = "running"

  -- Schedule UI work for the next event-loop tick (so RPC can return promptly).
  vim.schedule(function()
    vim.cmd.tabnew()
    local buf = vim.api.nvim_get_current_buf()
    vim.b[buf].oc_session_id = opts.sid
    vim.b[buf].oc_session_dir = opts.dir

    local uv = vim.uv or vim.loop
    local start_hr = uv.hrtime()

    -- honk exits at once when honkd is unreachable; the settle window below
    -- then reports a failed attach.
    local argv = { "honk", "chat", opts.sid:sub(#"goose:" + 1) }
    local job_id = vim.fn.jobstart(argv, {
      term = true,
      cwd = opts.dir,
      on_exit = function(_, exit_code, _)
        local elapsed_ms = (uv.hrtime() - start_hr) / 1e6
        if elapsed_ms < settle_threshold_ms then
          statuses[opts.sid] = "failed"
          if vim.api.nvim_buf_is_valid(buf) then
            pcall(vim.api.nvim_buf_set_name, buf, "[FAILED] " .. opts.sid)
          end
          M.errors[opts.sid] = "attach job exited prematurely for " .. opts.sid
            .. " (code " .. tostring(exit_code) .. "); see the [FAILED] tab"
          safe_notify(label .. " failed (code " .. tostring(exit_code) .. "): " .. opts.sid, vim.log.levels.ERROR)
        else
          statuses[opts.sid] = "exited"
          safe_notify(label .. " ended: " .. opts.sid, vim.log.levels.INFO)
        end
      end,
    })

    if job_id <= 0 then
      statuses[opts.sid] = "failed"
      if vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.api.nvim_buf_set_name, buf, "[FAILED] " .. opts.sid)
      end
      M.errors[opts.sid] = "failed to start attach job for " .. opts.sid .. " (jobstart=" .. tostring(job_id) .. ")"
      safe_notify(label .. " did not start: " .. opts.sid, vim.log.levels.ERROR)
    end
  end)

  return 1
end

return M
