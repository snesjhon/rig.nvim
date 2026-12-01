-- Runs: long commands a worktree runs, such as a build or a dev server, from
-- the repo's runs in the rig config. Each opens in a mux run tab of the
-- worktree's session, named after the run, so mux knows whether it is running
-- and how it last ended. The board's runs page shows them (lua/rig/board.lua).
local cli = require("mux.cli")
local dash_ui = require("rig.dash")
local M = {}

local function warn(msg) vim.notify(msg, vim.log.levels.WARN) end

-- Each run's status command output, by folder and run, with when it was asked
-- and whether it is still being asked. Asked again at most every few seconds,
-- and never twice at once, since a status command can be slow.
local statuses = {}

local function status_of(dir, run)
  if not run.status then return nil end
  local key = dir .. " " .. run.name
  local s = statuses[key] or { at = 0 }
  statuses[key] = s
  if not s.pending and os.time() - s.at >= 3 then
    s.pending = true
    vim.system({ "sh", "-c", run.status }, { cwd = dir, text = true }, function(r)
      s.text = r.code == 0 and vim.trim(r.stdout or "") or nil
      s.at, s.pending = os.time(), false
    end)
  end
  return s.text ~= "" and s.text or nil
end

-- The runs mux has for session `name`, or none when it isn't running (or
-- runs a mux without run tabs).
local function mux_runs(name, running)
  if not running then return {} end
  local res = cli.call(cli.sock(name), "return require('mux.session').runs()")
  return type(res) == "table" and res or {}
end

-- How each of a worktree's runs stands, for the runs page: a list of
-- { name, text, hl, state }.
function M.states(name, dir, runs, running)
  if #runs == 0 then return nil end
  local by_mux = mux_runs(name, running)
  local out = {}
  for _, run in ipairs(runs) do
    local m = by_mux[run.name] or {}
    local status = status_of(dir, run)
    local g = dash_ui.glyphs
    local text, hl, state
    if m.state == "running" then
      text, hl, state = g.agent[1] .. " " .. (status or "running"), "RigDashAge", "running"
    elseif m.state == "failed" then
      text, hl, state = g.fail[1] .. " failed (exit " .. m.code .. ")", "RigDashBad", "failed"
    elseif status then
      -- Running outside a tab, such as a server started without a session.
      text, hl, state = g.agent[1] .. " " .. status, "RigDashAge", "running"
    elseif m.state == "done" then
      text, hl, state = g.done[1] .. " done " .. dash_ui.ago(m.at), "RigDashOk", "done"
    elseif m.state == "stopped" then
      text, hl, state = g.old[1] .. " stopped " .. dash_ui.ago(m.at), "RigDashDim", "stopped"
    else
      text, hl, state = g.todo[1], "RigDashDim", "idle"
    end
    table.insert(out, { name = run.name, text = text, hl = hl, state = state })
  end
  return out
end

local function find(item, name)
  for _, run in ipairs(item.runs_def or {}) do
    if run.name == name then return run end
  end
end

-- Runs shell command `cmd` in `item`'s folder, and warns with its last line
-- when it fails.
local function shell(item, cmd, what, dash)
  vim.system({ "sh", "-c", cmd }, { cwd = item.dir, text = true }, function(r)
    vim.schedule(function()
      if r.code ~= 0 then
        local out = vim.trim((r.stderr or "") ~= "" and r.stderr or r.stdout or "")
        warn(("rig: %s in %s failed: %s"):format(what, item.name, out:match("[^\n]*$") or ""))
      end
      dash.refresh()
    end)
  end)
end

-- Starts run `name` of `item`, first starting the worktree's session so the
-- run gets its tab there.
function M.start(item, name, dash)
  local run = find(item, name)
  if not run then return warn(item.name .. " has no run " .. name .. " in the rig config") end
  for _, r in ipairs(item.runs or {}) do
    if r.name == name and r.state == "running" then
      return warn(("rig: %s is running in %s; x stops it"):format(name, item.name))
    end
  end
  local ok, err = cli.ensure(item.name)
  if not ok then return warn(err) end
  shell(item, run.cmd, name, dash)
  -- The tab opens a moment after the command starts.
  vim.defer_fn(dash.refresh, 1000)
end

-- Stops run `name` of `item` with its stop command, else by ending its tab.
-- The tab of a failed run closes.
function M.stop(item, name, dash)
  local run = find(item, name)
  if not run then return end
  local state
  for _, r in ipairs(item.runs or {}) do
    if r.name == name then state = r.state end
  end
  if run.stop and state ~= "failed" then return shell(item, run.stop, "stopping " .. name, dash) end
  if item.running then cli.call(cli.sock(item.name), "return require('mux.session').stop_tab(...)", name) end
  dash.refresh()
end

-- Shows run `name`'s tab in `item`'s session, or the session when the run has
-- no tab. `float` is whether the board runs in a session's float.
function M.open(item, name, float)
  local current = cli.current()
  if not current then return warn("rig dash: not in a mux session") end
  if item.running then cli.call(cli.sock(item.name), "return require('mux.session').goto_tab(...)", name) end
  if float then cli.call(current, "return require('mux.session').hide_overlay()") end
  local ok, err = cli.switch(current, item.name)
  if not ok then warn(err) end
end

return M
