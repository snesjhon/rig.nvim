-- Tabs: a shell tab per worktree for a long command you run by hand, such as a
-- gateway, from the repo's tabs in the rig config. Its board key moves to the
-- worktree's session, opens the tab (once, then reuses it) and types the
-- command at the prompt without Enter. The shell stays when the command exits,
-- so its output is there to read and the command can run again.
local cli = require("mux.cli")
local M = {}

local function warn(msg) vim.notify(msg, vim.log.levels.WARN) end

-- Runs in the session: types `text` into tab `name`'s shell once it shows a
-- prompt, and only while the shell itself is in the foreground, so a running
-- command never gets it as input. Ctrl-U first clears what the prompt holds.
local type_in = [[
local name, text = ...
for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
  local ok, n = pcall(vim.api.nvim_tabpage_get_var, tab, "name")
  if ok and n == name then
    local buf = vim.api.nvim_win_get_buf(vim.api.nvim_tabpage_list_wins(tab)[1])
    local chan = vim.bo[buf].channel
    if chan == 0 then return "" end
    vim.wait(5000, function()
      return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false)):match("%S") ~= nil
    end, 50)
    local pty = vim.api.nvim_get_chan_info(chan).pty
    local shell = tostring(vim.fn.jobpid(chan))
    local out = vim.system({ "ps", "-o", "stat=,pid=", "-t", vim.fs.basename(pty or "") }):wait().stdout or ""
    for line in out:gmatch("[^\n]+") do
      local stat, pid = line:match("^%s*(%S+)%s+(%d+)")
      if stat and stat:find("+", 1, true) and pid ~= shell then return "" end
    end
    vim.api.nvim_chan_send(chan, "\21" .. text)
    return ""
  end
end
return ""
]]

-- Shows tab `tab` (a { name, cmd } from the config) in `item`'s session and
-- types its command there, starting the session first when it isn't running.
function M.open(item, tab)
  local ok, err = cli.ensure(item.name)
  if not ok then return warn(err) end
  local inside
  inside, err = cli.open_tab(item.name, tab.name, { vim.o.shell }, nil)
  if not inside then return warn("rig dash: not in a mux session") end
  if err then return warn(err) end
  _, err = cli.call(cli.sock(item.name), type_in, tab.name, tab.cmd)
  if err then warn(err) end
end

return M
