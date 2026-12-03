-- A dashboard for overseeing agents. Three full-window pages show the same
-- items, each with a top bar and a key bar:
--   board    one table of every item, a row each with its pipeline steps as
--            glyphs, what waits on you, and its age
--   runs     a row per item that has runs (a build, a server), with how each
--            run stands, and keys to start, stop, and show them
--   detail   the selected item on its own page, which the caller draws
-- The caller says what the items are and what each key does (see M.open), so
-- the dashboard works with any setup.
local M = {}

local ns = vim.api.nvim_create_namespace("rig.dash")

local function scratch()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "rig-dash"
  vim.bo[buf].modifiable = false
  return buf
end

local function set_lines(buf, lines)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  -- Refreshes mostly bring the same text, which needs no redraw.
  if vim.deep_equal(vim.api.nvim_buf_get_lines(buf, 0, -1, false), lines) then return end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
end

local function width(s) return vim.fn.strdisplaywidth(s) end
M.width = width

local function pad(s, w) return s .. string.rep(" ", math.max(w - width(s), 0)) end
M.pad = pad

-- `s` cut to `w` columns, ending in … when it had to be cut.
local function fit(s, w)
  if w <= 0 then return "" end
  if width(s) <= w then return pad(s, w) end
  local out = ""
  for _, ch in ipairs(vim.fn.split(s, "\\zs")) do
    if width(out .. ch) > w - 1 then break end
    out = out .. ch
  end
  return pad(out .. "…", w)
end
M.fit = fit

-- `s` centered in `w` columns.
local function center(s, w)
  s = vim.trim(fit(s, w))
  local left = math.floor((w - width(s)) / 2)
  return string.rep(" ", left) .. pad(s, w - left)
end
M.center = center

-- `text` broken into lines of at most `w` columns, at spaces.
local function wrap(text, w)
  local out, line = {}, ""
  for word in text:gmatch("%S+") do
    if line ~= "" and width(line .. " " .. word) > w then
      table.insert(out, line)
      line = word
    else
      line = line == "" and word or line .. " " .. word
    end
  end
  if line ~= "" then table.insert(out, line) end
  return out
end
M.wrap = wrap

function M.ago(time)
  if not time then return "" end
  local s = os.time() - time
  if s < 60 then return "now" end
  if s < 3600 then return math.floor(s / 60) .. "m" end
  if s < 86400 then return math.floor(s / 3600) .. "h" end
  return math.floor(s / 86400) .. "d"
end

local frames = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

local function spinner() return frames[math.floor(vim.uv.now() / 100) % #frames + 1] end

-- The age column, or a spinner while an action runs on the item.
local function age(item)
  if item.busy then return spinner(), "RigDashBusy" end
  return M.ago(item.since), "RigDashDim"
end

-- A line of chunks is a list of { text, highlight group }.

-- The display width of a line of chunks.
local function chunks_width(line)
  local w = 0
  for _, c in ipairs(line) do
    w = w + width(c[1])
  end
  return w
end

-- A line of chunks cut or padded to exactly `w` columns.
local function clip(line, w)
  local out, used = {}, 0
  for _, c in ipairs(line) do
    local cw = width(c[1])
    if used + cw <= w then
      table.insert(out, c)
      used = used + cw
    else
      if w - used > 0 then table.insert(out, { vim.trim(fit(c[1], w - used)), c[2] }) end
      used = used + width(out[#out] and out[#out][1] or "")
      break
    end
  end
  used = chunks_width(out)
  if used < w then table.insert(out, { string.rep(" ", w - used) }) end
  return out
end
M.clip = clip

-- `left` and `right` chunks on one line of `w` columns, `right` flush right.
-- The left side gives way when both don't fit.
local function spread(left, right, w)
  local rw = chunks_width(right)
  local line = clip(left, math.max(w - rw, 0))
  vim.list_extend(line, right)
  return line
end
M.spread = spread

-- Two columns of lines side by side: `left` cut or padded to `lw`, then
-- `sep`, then `right`.
local function beside(left, right, lw, sep)
  local out = {}
  for i = 1, math.max(#left, #right) do
    local l = left[i] or {}
    if type(l) == "string" then l = { { l } } end
    local r = right[i] or {}
    if type(r) == "string" then r = { { r } } end
    local line = clip(l, lw)
    table.insert(line, sep)
    vim.list_extend(line, r)
    out[i] = line
  end
  return out
end
M.beside = beside

-- One glyph per step state, shared with the caller's pages so all read the same.
M.glyphs = {
  done = { "●", "RigDashOk" },
  agent = { "◐", "RigDashAge" },
  you = { "◆", "RigDashYou" },
  fail = { "✕", "RigDashBad" },
  old = { "○", "RigDashDim" },
  base = { "◇", "RigDashOk" },
  todo = { "·", "RigDashDim" },
}

M.legend = {
  { "● done", "RigDashOk" }, { "   " }, { "◐ agent", "RigDashAge" }, { "   " }, { "◆ you", "RigDashYou" }, { "   " },
  { "✕ failed", "RigDashBad" }, { "   " }, { "◇ baseline", "RigDashOk" },
  { "   ○ older commit   · not yet", "RigDashDim" },
}

local turns = { you = { "◆ you", "RigDashYouBold" }, agent = { "◐ agent", "RigDashAgeBold" } }

-- Groups take their colors from common ones, so any colorscheme can restyle them.
local function set_highlights()
  local function hl(group) return vim.api.nvim_get_hl(0, { name = group, link = false }) end
  local function fg(group) return hl(group).fg end
  -- Comment's color without its italic, which many themes add and which reads
  -- poorly in lists.
  for _, name in ipairs({ "RigDashBorder", "RigDashDim", "RigDashLabel" }) do
    vim.api.nvim_set_hl(0, name, { fg = fg("Comment"), default = true })
  end
  for name, spec in pairs({
    RigDashSection = { fg = fg("Comment"), bold = true },
    RigDashBold = { fg = fg("Normal"), bold = true },
    RigDashBrand = { fg = fg("Title"), bold = true },
    RigDashYouBold = { fg = fg("DiagnosticWarn"), bold = true },
    RigDashAgeBold = { fg = fg("Special"), bold = true },
    RigDashKey = { fg = fg("DiagnosticWarn"), reverse = true, bold = true },
    RigDashButton = { fg = fg("Normal"), bg = hl("CursorLine").bg },
  }) do
    spec.default = true
    vim.api.nvim_set_hl(0, name, spec)
  end
  for name, link in pairs({
    RigDashAge = "Special",
    RigDashBusy = "DiagnosticInfo",
    RigDashName = "Normal",
    RigDashHeading = "Title",
    RigDashOk = "DiagnosticOk",
    RigDashBad = "DiagnosticError",
    RigDashYou = "DiagnosticWarn",
    RigDashNumber = "Identifier",
    RigDashChanged = "Changed",
    RigDashSel = "CursorLine",
  }) do
    vim.api.nvim_set_hl(0, name, { link = link, default = true })
  end
end

-- Lines given as strings or lines of chunks become plain text plus
-- highlights as { row, start col, end col, group }.
local function flatten(given)
  local lines, marks = {}, {}
  for i, line in ipairs(given) do
    if type(line) == "string" then
      lines[i] = line
    else
      local text = ""
      for _, chunk in ipairs(line) do
        if chunk[2] and chunk[1] ~= "" then table.insert(marks, { i - 1, #text, #text + #chunk[1], chunk[2] }) end
        text = text .. chunk[1]
      end
      lines[i] = text
    end
  end
  return lines, marks
end

-- A bordered float over the dashboard, centered and sized to `given` (lines as
-- in flatten). `keys` maps lhs to a function; esc and q close it. opts.footer
-- is dim text on the bottom border. Returns a function that closes it.
local function popup(title, given, keys, opts)
  opts = opts or {}
  local api = vim.api
  local buf = scratch()
  local lines, marks = flatten(given)
  set_lines(buf, lines)
  for _, m in ipairs(marks) do
    pcall(api.nvim_buf_set_extmark, buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
  end
  local w = 0
  for _, line in ipairs(lines) do
    w = math.max(w, width(line) + 2)
  end
  local win = api.nvim_open_win(buf, true, {
    relative = "editor",
    row = math.floor((vim.o.lines - #lines) / 2),
    col = math.floor((vim.o.columns - w) / 2),
    width = w,
    height = #lines,
    border = "rounded",
    title = { { " " .. title .. " ", "RigDashBrand" } },
    footer = opts.footer and { { " " .. opts.footer .. " ", "RigDashDim" } } or nil,
    footer_pos = opts.footer and "right" or nil,
    zindex = 20,
  })
  vim.wo[win].winhighlight = "NormalFloat:Normal"
  -- The popup is read, not edited, so the cursor hides while it is open.
  local cursor = vim.o.guicursor
  vim.o.guicursor = "a:RigDashHiddenCursor"
  api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function() vim.o.guicursor = cursor end,
  })
  local function close() pcall(api.nvim_win_close, win, true) end
  for _, l in ipairs({ "q", "<Esc>" }) do
    vim.keymap.set("n", l, close, { buffer = buf, nowait = true })
  end
  for lhs, fn in pairs(keys or {}) do
    vim.keymap.set("n", lhs, function()
      close()
      fn()
    end, { buffer = buf, nowait = true })
  end
  return close
end
M.popup = popup

-- A menu of `choices`, each { key, label, note, run }: pressing a choice's key
-- closes the menu and runs it. `where` names the repo it starts in.
function M.menu(title, choices, where)
  local lines, keys = { "" }, {}
  for _, c in ipairs(choices) do
    table.insert(lines, { { "  " }, { " " .. c.key .. " ", "RigDashKey" }, { "  " }, { c.label, "RigDashBold" }, { "    " } })
    table.insert(lines, { { "       " }, { c.note or "", "RigDashDim" }, { "    " } })
    table.insert(lines, "")
  end
  for _, c in ipairs(choices) do
    keys[c.key] = c.run
  end
  popup(title, lines, keys, { footer = (where and "in " .. where .. " · " or "") .. "esc cancels" })
end

-- Most recently active first. Items without a time go last, by name.
local function newest(a, b)
  local x, y = a.since or -math.huge, b.since or -math.huge
  if x ~= y then return x > y end
  return a.name < b.name
end

local turn_order = { you = 1, agent = 2 }

-- Your turn first, then the agents', then the rest, each newest first.
local function by_turn(a, b)
  local x, y = turn_order[a.turn] or 3, turn_order[b.turn] or 3
  if x ~= y then return x < y end
  return newest(a, b)
end

-- The steps that cover an older commit, as "you, tests and verify", and the
-- commit and distance of the newest of them.
local function stale(item)
  local names, at, behind = {}, nil, nil
  for _, s in ipairs(item.steps or {}) do
    if s.state == "old" then
      table.insert(names, s.name)
      if s.behind and (not behind or s.behind < behind) then at, behind = s.at, s.behind end
      at = at or s.at
    end
  end
  if #names == 0 then return nil end
  local list = #names == 1 and names[1] or table.concat(names, ", ", 1, #names - 1) .. " and " .. names[#names]
  return list, at, behind
end

-- What the selected board row adds below itself: why it waits on you, what
-- the agent is on, and which steps cover an older commit.
local function explain(item)
  local out = {}
  local n = item.next or {}
  if n.why then table.insert(out, { n.why, "Normal" }) end
  local running = {}
  for _, s in ipairs(item.steps or {}) do
    if s.state == "agent" then table.insert(running, s.name .. (s.note and s.note ~= "" and ": " .. s.note or "")) end
  end
  if #running > 0 then table.insert(out, { "◐ " .. table.concat(running, ", "), "RigDashAge" }) end
  local list, at, behind = stale(item)
  if list then
    local where = at and " " .. at:sub(1, 7) or " an older commit"
    local dist = behind and (", %d commit%s behind HEAD"):format(behind, behind == 1 and "" or "s") or ""
    table.insert(out, { ("○ %s %s%s%s. Rerun %s."):format(list, list:find(" and ") and "cover" or "covers", where, dist,
      list:find(" and ") and "them" or "it"), "RigDashDim" })
  end
  return out
end

-- The board page: a section per group, a row per item. Returns its lines,
-- the row of each item, the ids in row order, and the rows the selection covers.
local function board(items, groups, sel, W)
  local by, last = {}, groups[#groups].id
  for _, g in ipairs(groups) do
    by[g.id] = {}
  end
  for _, item in ipairs(items) do
    table.insert(by[by[item.group] and item.group or last], item)
  end

  local namew, nextw, stepw, widths = 0, 8, 0, {}
  for _, item in ipairs(items) do
    namew = math.max(namew, width(item.name))
    if item.steps then
      local n = item.next or {}
      nextw = math.max(nextw, width(n.text or item.reason or "") + (n.key and item.turn == "you" and width(n.key) + 3 or 0))
    end
  end
  for _, g in ipairs(groups) do
    local list, w = {}, 0
    for _, s in ipairs(g.steps or {}) do
      local cell = math.max(width(s) + 2, 5)
      table.insert(list, cell)
      w = w + cell
    end
    widths[g.id] = list
    stepw = math.max(stepw, w)
  end
  namew, nextw = math.min(namew, 30), math.min(nextw, 34)
  local turnw, agew = 9, 4
  local lead = 1 + turnw + 1
  local titlew = W - (lead + namew + 2 + 2 + stepw + 2 + nextw + 1 + agew + 1)
  if titlew < 12 then titlew = 0 end
  local title_area = titlew > 0 and titlew + 2 or 0

  local lines, pos, order, selrows = { "" }, {}, {}, nil
  for _, g in ipairs(groups) do
    local list = by[g.id]
    if #list > 0 then
      if #lines > 1 then table.insert(lines, "") end
      local head = { { " " }, { pad(g.title, turnw + 1 + namew + 2 + title_area), "RigDashSection" } }
      if g.steps then
        for i, s in ipairs(g.steps) do
          table.insert(head, { center(s, widths[g.id][i]), "RigDashLabel" })
        end
        local labels = 0
        for i = 3, #head do
          labels = labels + width(head[i][1])
        end
        table.insert(head, { string.rep(" ", stepw - labels) })
        table.insert(head, { "  " .. pad("next", nextw) .. " ", "RigDashSection" })
        table.insert(head, { string.rep(" ", agew - 3) .. "age", "RigDashSection" })
      end
      table.insert(lines, head)
      table.sort(list, by_turn)
      for _, item in ipairs(list) do
        local row
        if not item.steps then
          -- Worktrees without a pipeline only say what they are.
          row = {
            { " " }, { pad("idle", turnw), "RigDashDim" }, { " " }, { fit(item.name, namew), "RigDashDim" }, { "  " },
            { (item.next or {}).text or item.reason or "", "RigDashDim" },
          }
        else
          local t = turns[item.turn] or { "", "RigDashDim" }
          row = { { " " }, { pad(t[1], turnw), t[2] }, { " " }, { fit(item.name, namew), "RigDashBold" }, { "  " } }
          if titlew > 0 then
            table.insert(row, { fit(item.title or "", titlew), "Normal" })
            table.insert(row, { "  " })
          end
          local used = 0
          for i, s in ipairs(item.steps) do
            local cell = widths[g.id][i] or 5
            local gl = M.glyphs[s.state] or M.glyphs.todo
            local off = math.floor((cell - 1) / 2)
            vim.list_extend(row, { { string.rep(" ", off) }, { gl[1], gl[2] }, { string.rep(" ", cell - off - 1) } })
            used = used + cell
          end
          table.insert(row, { string.rep(" ", stepw - used) .. "  " })
          if item.busy then
            table.insert(row, { fit(item.busy, nextw), "RigDashBusy" })
          else
            local n = item.next or {}
            local key = item.turn == "you" and n.key and " [" .. n.key .. "]" or ""
            local text = n.text or item.reason or ""
            local hl = item.turn == "you" and "RigDashYou" or item.turn == "agent" and "RigDashAge" or "RigDashDim"
            table.insert(row, { text, hl })
            table.insert(row, { pad(key, nextw - width(text)), "RigDashDim" })
          end
          local a, a_hl = age(item)
          table.insert(row, { " " .. string.rep(" ", math.max(agew - width(a), 0)) })
          table.insert(row, { a, a_hl })
        end
        table.insert(lines, row)
        pos[item.id] = #lines
        table.insert(order, item.id)
        if item.id == sel then
          local first = #lines
          local bar = item.turn == "you" and "RigDashYou" or item.turn == "agent" and "RigDashAge" or "RigDashBorder"
          for _, e in ipairs(explain(item)) do
            local room = W - lead - 3
            for _, l in ipairs(wrap(e[1], room)) do
              table.insert(lines, { { string.rep(" ", lead) }, { "│ ", bar }, { l, e[2] } })
            end
          end
          selrows = { first, #lines }
        end
      end
    end
  end
  return lines, pos, order, selrows
end

-- The top bar's page names, the current one bold; Tab moves between them.
local function tabs(current)
  local function tab(name) return { name, name == current and "RigDashBold" or "RigDashDim" } end
  return { { " " }, { "rig", "RigDashBrand" }, { "   " }, tab("Board"), { "  " }, tab("Runs"), { " ⇥", "RigDashDim" }, { "    " } }
end

-- The board's top bar: what waits on whom, the repos, and when GitHub last answered.
local function board_top(items, W)
  local n = { you = 0, agent = 0, none = 0 }
  local repos, seen, fetched = {}, {}, nil
  for _, item in ipairs(items) do
    n[item.turn or "none"] = (n[item.turn or "none"] or 0) + 1
    if item.repo and not seen[item.repo] then
      seen[item.repo] = true
      table.insert(repos, item.repo)
    end
    if item.fetched and (not fetched or item.fetched > fetched) then fetched = item.fetched end
  end
  table.sort(repos)
  local right = table.concat(repos, " ")
  if fetched then right = right .. (right ~= "" and " · " or "") .. "fetched " .. M.ago(fetched) .. (M.ago(fetched) == "now" and "" or " ago") end
  local left = vim.list_extend(tabs("Board"), {
    { M.glyphs.you[1] .. " " .. n.you .. " your turn", "RigDashYouBold" }, { "   " },
    { M.glyphs.agent[1] .. " " .. n.agent .. " agent working", "RigDashAgeBold" }, { "   " },
    { M.glyphs.todo[1] .. " " .. n.none .. " idle", "RigDashDim" },
  })
  -- In a narrow window the counts matter more than the repos.
  if chunks_width(left) + width(right) + 2 > W then right = "" end
  return { spread(left, { { right .. " ", "RigDashDim" } }, W) }
end

-- The run named `name` among `item`'s runs.
local function run_of(item, name)
  for _, r in ipairs(item and item.runs or {}) do
    if r.name == name then return r end
  end
end

-- The runs page: a row per item that has runs, in the board's order, and a
-- column per run, with the selected item's run `col` marked. Returns its
-- lines, the ids in row order, the item on each row, the columns, and the
-- selected row.
local function runs_page(items, groups, sel, col, W)
  local by_id = {}
  for _, item in ipairs(items) do
    by_id[item.id] = item
  end
  local list, columns, seen = {}, {}, {}
  for _, id in ipairs(select(3, board(items, groups, sel, W))) do
    local item = by_id[id]
    if item and item.runs and #item.runs > 0 then
      table.insert(list, item)
      for _, r in ipairs(item.runs) do
        if not seen[r.name] then
          seen[r.name] = true
          table.insert(columns, r.name)
        end
      end
    end
  end
  if #list == 0 then return { "", { { "  No worktree has runs. Add runs to its repo in the rig config.", "RigDashDim" } } }, {}, {}, {}, nil end

  local namew, colw = width("worktree"), {}
  for _, item in ipairs(list) do
    namew = math.max(namew, width(item.name))
  end
  namew = math.min(namew, 30)
  for _, c in ipairs(columns) do
    colw[c] = width(c)
    for _, item in ipairs(list) do
      colw[c] = math.max(colw[c], width((run_of(item, c) or {}).text or "") + 2)
    end
    colw[c] = math.min(colw[c], 28)
  end
  local head = { { "  " .. pad("worktree", namew), "RigDashSection" } }
  for _, c in ipairs(columns) do
    table.insert(head, { "  " .. pad(c, colw[c]), "RigDashSection" })
  end
  local lines, order, rows, selrow = { "", head }, {}, {}, nil
  for _, item in ipairs(list) do
    local line = { { "  " }, { fit(item.name, namew), "RigDashBold" } }
    for _, c in ipairs(columns) do
      local r = run_of(item, c)
      table.insert(line, { "  " })
      if not r then
        table.insert(line, { pad("", colw[c]) })
      elseif item.id == sel and c == col then
        table.insert(line, { " " .. vim.trim(fit(r.text, colw[c] - 2)) .. " ", "RigDashKey" })
        table.insert(line, { string.rep(" ", colw[c] - width(vim.trim(fit(r.text, colw[c] - 2))) - 2) })
      else
        table.insert(line, { fit(r.text, colw[c]), r.hl or "Normal" })
      end
    end
    table.insert(lines, line)
    table.insert(order, item.id)
    rows[#lines] = item.id
    if item.id == sel then selrow = #lines end
  end
  return lines, order, rows, columns, selrow
end

-- The runs page's top bar: how many runs are going and how many failed.
local function runs_top(items, W)
  local going, failed = 0, 0
  for _, item in ipairs(items) do
    for _, r in ipairs(item.runs or {}) do
      if r.state == "running" then going = going + 1 end
      if r.state == "failed" then failed = failed + 1 end
    end
  end
  local left = vim.list_extend(tabs("Runs"), {
    { M.glyphs.agent[1] .. " " .. going .. " running", "RigDashAgeBold" }, { "   " },
    { M.glyphs.fail[1] .. " " .. failed .. " failed", failed > 0 and "RigDashBad" or "RigDashDim" },
  })
  return { spread(left, { { "h l pick a run ", "RigDashDim" } }, W) }
end

-- Opens the dashboard in its own tab. opts:
--   groups   the board's sections, a list of { id, title, steps }, where steps
--            names each step column. Items whose group isn't listed go in the
--            last one; a group without steps lists its items as idle
--   items    function(dash) returning the items, each with
--              id, name     unique id and the name shown
--              group        the id of its section
--              turn         "you" when it waits on you, "agent" when an agent
--                           is on it, nil when neither
--              reason       a few words on where it is ("plan ready")
--              steps        list of { name, state, at, behind }, one per step
--                           column, with state one of the keys of M.glyphs, at
--                           the commit it covers, and behind how many commits
--                           that is behind HEAD
--              next         { text, key, why }: what waits on you, the key
--                           that does it, and a sentence on why
--              runs         list of { name, text, hl, state } for the runs page:
--                           each run's name, how it stands, and state "running",
--                           "failed", or anything else
--              title        the PR's title, shown beside the name
--              since        when it got there, in seconds since the epoch
--              repo         the repo it belongs to, named in the top bar
--              fetched      when its details last came from the server
--              current      whether it is the worktree you are in, which is
--                           selected when the dashboard opens
--            dash.refresh() asks for fresh data, and dash.show()
--            redraws with the items as they stand, for data that arrives later
--   details  function(item, done, width) that calls done(page) with the
--            detail page of `item`: { head, body, note }, where head and body
--            are lines (strings or lists of { text, highlight group } chunks)
--            and note a line for the right of the key bar. It may call done
--            again as it has more to show
--   keys     list of { lhs, function(item, dash), desc = "...", label = "..." },
--            where item can be nil and dash has refresh(), close(), and
--            busy(id, label), which shows a spinner and `label` on item `id`
--            (or only in the key bar when id is nil) until the function it
--            returns is called. label names it in the key bar
--   runs     the runs page's keys: { keys, open, stop }, where keys is a list
--            of { lhs, function(item, dash), desc = "...", run = name } that
--            start the run `name`,
--            and open and stop are function(item, run name, dash), for Enter
--            and x on the selected run. On the runs page only these keys work,
--            so a board key such as one that removes a worktree can't fire there
--   view     "board" (default) or "runs"
--   update   function(dash) that asks for fresh data in the background and
--            calls dash.show() as it arrives, so items only reads what it left
--   interval ms between refreshes (default 3000)
function M.open(opts)
  local api = vim.api
  local interval = opts.interval or 3000
  local keys = opts.keys or {}
  local groups = opts.groups or { { id = "all", title = "ALL" } }
  local view = opts.view or "board"
  local runs = opts.runs or {}
  local run_keys = runs.keys or {}

  set_highlights()

  -- Use the window nvim started with when it shows nothing, else a new tab.
  local start = api.nvim_get_current_buf()
  if api.nvim_buf_get_name(start) ~= "" or vim.bo[start].modified or vim.fn.winnr("$") > 1 then
    vim.cmd.tabnew()
    start = api.nvim_get_current_buf()
  end
  local tab = api.nvim_get_current_tabpage()
  -- The window under the pages only gives the space they take.
  local base = api.nvim_get_current_win()
  local base_buf = scratch()
  api.nvim_win_set_buf(base, base_buf)
  if start ~= base_buf then pcall(api.nvim_buf_delete, start, {}) end
  do
    local wo = vim.wo[base]
    wo.number, wo.relativenumber, wo.signcolumn, wo.foldcolumn = false, false, "no", "0"
    wo.statuscolumn, wo.cursorline, wo.list = "", false, false
    wo.fillchars = "eob: "
    wo.winbar, wo.statusline = "", " "
  end

  -- Shows lines in panel `p`, with `rows` (first, last) highlighted as the selection.
  local function show(p, given, rows)
    local lines, marks = flatten(given)
    set_lines(p.buf, lines)
    api.nvim_buf_clear_namespace(p.buf, ns, 0, -1)
    for _, m in ipairs(marks) do
      pcall(api.nvim_buf_set_extmark, p.buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
    end
    if rows then
      for r = rows[1], rows[2] do
        pcall(api.nvim_buf_set_extmark, p.buf, ns, r - 1, 0, { line_hl_group = "RigDashSel", priority = 10 })
      end
    end
  end

  -- Each page is three borderless floats: the top bar, the body, which
  -- scrolls and holds the cursor, and the key bar.
  local panels = {}
  local function panel(name, focusable)
    local buf = scratch()
    local win = api.nvim_open_win(buf, false, {
      relative = "editor", row = 0, col = 0, width = 1, height = 1,
      style = "minimal", border = "none", zindex = 10, focusable = focusable,
    })
    vim.wo[win].wrap = false
    vim.wo[win].winhighlight = "NormalFloat:Normal"
    panels[name] = { buf = buf, win = win, name = name }
    return panels[name]
  end
  panel("top", false)
  panel("body", true)
  panel("foot", false)

  local items, sel, closed = {}, nil, false
  -- The run picked on the runs page, by name, and the page's columns.
  local col, columns = nil, {}
  -- The list Detail was opened from, which Esc goes back to.
  local back = "board"
  -- The detail page of each item, as its details function last gave it.
  local pages, asked = {}, nil
  -- Running actions, label by key, with the item they are for.
  local jobs, job_count = {}, 0
  local spin = assert(vim.uv.new_timer())
  -- The ids j and k move through, and the item on each body row.
  local layout = { order = {}, rows = {} }
  local timer = assert(vim.uv.new_timer())
  local dash

  local function selected()
    for _, item in ipairs(items) do
      if item.id == sel then return item end
    end
  end

  local function key_of(lhs)
    for _, k in ipairs(keys) do
      if k[1] == lhs then return k end
    end
  end

  local function run_key(lhs)
    for _, k in ipairs(run_keys) do
      if k[1] == lhs then return k end
    end
  end

  local function key_name(lhs)
    return (lhs:gsub("<CR>", "⏎"):gsub("<Tab>", "⇥"):gsub("<S%-Tab>", "⇧⇥"):gsub("<Esc>", "esc"):gsub("<Space>", "␣"))
  end

  -- A key hint's chunks: the key, then its label. style "now" draws the key as
  -- a badge (the selected item's next step), "start" in the brand color, and
  -- "dim" the whole hint dim.
  local function hint(k)
    local name = key_name(k[1])
    if k.style == "now" then return { { " " .. name .. " ", "RigDashKey" }, { " " .. k[2], "RigDashYouBold" } } end
    if k.style == "start" then return { { name, "RigDashBrand" }, { " " .. k[2] } } end
    if k.style == "dim" then return { { name .. " " .. k[2], "RigDashDim" } } end
    return { { name, "RigDashBold" }, { " " .. k[2] } }
  end

  -- The key bar: `left` and `right` hints, each { lhs, label, style }, for keys
  -- that exist (or are the page's own, with `own`). `note` goes before the
  -- right hints; a running action's spinner takes its place.
  local function key_bar(left_keys, right_keys, note, W)
    local function chunks(list, out)
      for _, k in ipairs(list) do
        if k.own or key_of(k[1]) then
          vim.list_extend(out, hint(k))
          table.insert(out, { "    " })
        end
      end
      return out
    end
    local left = chunks(left_keys, { { " " } })
    local right = chunks(right_keys, {})
    if job_count > 0 then
      local labels = {}
      for _, job in pairs(jobs) do
        table.insert(labels, job.id and job.id .. ": " .. job.label or job.label)
      end
      table.sort(labels)
      note = { spinner() .. " " .. table.concat(labels, " · "), "RigDashBusy" }
    end
    if note and chunks_width(left) + chunks_width(right) + width(note[1]) + 4 <= W then
      table.insert(right, 1, { "    " })
      table.insert(right, 1, note)
    end
    if chunks_width(left) + chunks_width(right) > W then right = {} end
    return { { { string.rep("─", W), "RigDashBorder" } }, spread(left, right, W) }
  end

  -- The keys for what `item` waits on now: its next step's key first, then
  -- jumping into its session. Navigation keys stay out; ? lists them.
  local function now_keys(item)
    local list = {}
    local n = item and item.turn == "you" and item.next or {}
    if n.key and n.label then
      table.insert(list, { n.key == "⏎" and "<CR>" or n.key, n.label, style = "now", own = true })
    end
    if n.also then table.insert(list, { n.also.key, n.also.label }) end
    if item and n.key ~= "⏎" then table.insert(list, { "<CR>", "open session" }) end
    return list
  end

  -- What the bar shows on the board: the selected item's keys and details on
  -- the left, starting something and the full list on the right. Tab between
  -- the board and runs shows in the top bar.
  local function list_keys(item)
    return vim.list_extend(now_keys(item), { { "<Space>", "details", own = true } }),
      { { "n", "start new…", style = "start" }, { "?", "all keys", style = "dim", own = true } }
  end

  local function detail_keys(item)
    return vim.list_extend(now_keys(item), { { "<Esc>", back, own = true } }),
      { { "?", "all keys", style = "dim", own = true } }
  end

  -- The runs page's bar: the selected item's run keys, then stopping and
  -- showing the picked run.
  local function runs_keys(item)
    local list = {}
    for _, k in ipairs(run_keys) do
      if run_of(item, k.run) then table.insert(list, { k[1], k.run, own = true }) end
    end
    local r = run_of(item, col)
    if r and (r.state == "running" or r.state == "failed") then table.insert(list, { "x", "stop " .. col, own = true }) end
    if r then table.insert(list, { "<CR>", "show " .. col, own = true }) end
    return list, { { "?", "all keys", style = "dim", own = true } }
  end

  local function hide(p) api.nvim_win_set_config(p.win, { hide = true }) end

  -- Asks for the selected item's detail page, which comes back through done.
  local function ask_details()
    local item = selected()
    if not item or not opts.details then return end
    local id = item.id
    asked = id
    local W = vim.fn.getwininfo(base)[1].width
    local ok, err = pcall(opts.details, item, function(page)
      vim.schedule(function()
        pages[id] = page
        if not closed and view == "detail" and sel == id then dash.draw() end
      end)
    end, W)
    if not ok then pages[id] = { body = vim.split(tostring(err), "\n") } end
  end

  -- A selection that went away moves to the worktree you are in, else the
  -- first item.
  local function keep_selection(order)
    for _, item in ipairs(items) do
      if item.id == sel then return end
    end
    sel = nil
    for _, item in ipairs(items) do
      if item.current then sel = item.id end
    end
    sel = sel or order[1] or (items[1] and items[1].id)
  end

  local function draw()
    if closed or not api.nvim_win_is_valid(base) then return end
    local busy = {}
    for _, job in pairs(jobs) do
      if job.id then busy[job.id] = job.label end
    end
    for _, item in ipairs(items) do
      item.busy = busy[item.id]
    end

    local info = vim.fn.getwininfo(base)[1]
    local top, left = info.winrow - 1, info.wincol - 1
    local W, H = info.width, info.height
    local head, body, foot, selrows, cursor

    if view == "board" then
      local lines, pos, order = board(items, groups, sel, W)
      keep_selection(order)
      lines, pos, order, selrows = board(items, groups, sel, W)
      layout.order, layout.rows = order, {}
      for id, r in pairs(pos) do
        layout.rows[r] = id
      end
      head = board_top(items, W)
      body = #lines > 1 and lines or { "", "  Nothing here yet." }
      local l, r = list_keys(selected())
      foot = key_bar(l, r, nil, W)
      cursor = pos[sel]
    elseif view == "runs" then
      local lines, order, rows
      lines, order, rows, columns = runs_page(items, groups, sel, col, W)
      keep_selection(order)
      if not vim.tbl_contains(columns, col) then col = columns[1] end
      local selrow
      lines, order, rows, columns, selrow = runs_page(items, groups, sel, col, W)
      layout.order, layout.rows = order, rows
      head = runs_top(items, W)
      body = lines
      selrows = selrow and { selrow, selrow }
      foot = key_bar(runs_keys(selected()), select(2, runs_keys(selected())), nil, W)
      cursor = selrow
    else
      local item = selected()
      local page = item and pages[item.id]
      if item and asked ~= item.id then ask_details() end
      page = page or { head = { { { " " .. (item and item.name or ""), "RigDashBrand" } } }, body = { "", "  …" } }
      -- j and k go through the list Detail was opened from.
      local order
      if back == "runs" then
        order = select(2, runs_page(items, groups, sel, col, W))
      else
        order = select(3, board(items, groups, sel, W))
      end
      layout.order, layout.rows = order, {}
      head = page.head or {}
      body = page.body or {}
      local l, r = detail_keys(item)
      foot = key_bar(l, r, page.note, W)
    end

    head = vim.list_extend(vim.deepcopy(head), { { { string.rep("─", W), "RigDashBorder" } } })
    local th, fh = #head, #foot
    api.nvim_win_set_config(panels.top.win, { relative = "editor", row = top, col = left, width = W, height = th, hide = false })
    api.nvim_win_set_config(panels.body.win, { relative = "editor", row = top + th, col = left, width = W, height = math.max(H - th - fh, 1), hide = false })
    api.nvim_win_set_config(panels.foot.win, { relative = "editor", row = top + H - fh, col = left, width = W, height = fh, hide = false })
    show(panels.top, head)
    show(panels.body, body, selrows)
    show(panels.foot, foot)
    if cursor then pcall(api.nvim_win_set_cursor, panels.body.win, { cursor, 0 }) end

    -- Follow the selection to the body, but leave other windows, like an
    -- input prompt, alone.
    local cur = api.nvim_get_current_win()
    if cur == base then api.nvim_set_current_win(panels.body.win) end
  end

  -- Reads the items as they stand and draws them.
  local function show()
    if closed then return end
    local ok, res = pcall(opts.items, dash)
    if not ok then return vim.notify("rig dash: " .. tostring(res), vim.log.levels.ERROR) end
    items = res
    -- The detail page reads git, so it is asked for again only while shown.
    if view == "detail" then asked = nil end
    draw()
  end

  -- If opts.update or opts.items waits, as on a process, vim.wait runs
  -- scheduled callbacks, so the next timer tick would start a refresh inside
  -- this one. On a slow refresh those nest without end until Lua runs out of
  -- stack, so a refresh asked for while one runs waits and runs once after it.
  local refreshing, again = false, false
  local function refresh()
    if closed then return end
    if refreshing then
      again = true
      return
    end
    refreshing = true
    local ok, err = true, nil
    if opts.update then ok, err = pcall(opts.update, dash) end
    if not ok then vim.notify("rig dash: " .. tostring(err), vim.log.levels.ERROR) end
    show()
    refreshing = false
    if again then
      again = false
      vim.schedule(refresh)
    end
  end

  local function go(v)
    if v == "detail" then
      back = view
      asked = nil
      pcall(api.nvim_win_set_cursor, panels.body.win, { 1, 0 })
    end
    view = v
    draw()
  end

  local function pick(id)
    if not id then return end
    sel = id
    if view == "detail" then
      asked = nil
      pcall(api.nvim_win_set_cursor, panels.body.win, { 1, 0 })
    end
    draw()
  end

  local function move(dr)
    local order = layout.order
    if #order == 0 then return end
    local i = vim.fn.index(order, sel) + 1
    if i == 0 then return pick(order[1]) end
    pick(order[math.min(math.max(i + dr, 1), #order)])
  end

  local saved_cursor
  local function close()
    if closed then return end
    closed = true
    pcall(api.nvim_del_augroup_by_name, "dash_" .. base_buf)
    if saved_cursor then vim.o.guicursor = saved_cursor end
    timer:stop()
    timer:close()
    spin:stop()
    spin:close()
    if not api.nvim_tabpage_is_valid(tab) then return end
    if #api.nvim_list_tabpages() == 1 then
      pcall(vim.cmd, "qa")
    else
      vim.cmd.tabclose(api.nvim_tabpage_get_number(tab))
    end
  end

  local next_job = 0
  local function busy(id, label)
    next_job = next_job + 1
    local key = next_job
    jobs[key], job_count = { id = id, label = label }, job_count + 1
    -- The spinner moves only while something runs.
    if job_count == 1 then spin:start(0, 100, vim.schedule_wrap(function()
      if not closed then draw() end
    end)) end
    draw()
    return function()
      if not jobs[key] then return end
      jobs[key], job_count = nil, job_count - 1
      if job_count == 0 then spin:stop() end
      if not closed then draw() end
    end
  end

  dash = { refresh = refresh, show = show, close = close, busy = busy, draw = draw }

  local function scroll(cmd)
    api.nvim_win_call(panels.body.win, function() vim.cmd("normal! " .. api.nvim_replace_termcodes(cmd, true, false, true)) end)
  end

  -- The sections of the key list, in order, by the group each key names.
  local sections = {
    { "start", "Start" }, { "check", "Check the work" }, { "plan", "The plan" },
    { "pr", "The PR" }, { "tidy", "Tidy up" }, { "runs", "Runs page" }, { "move", "Get around" },
  }

  -- The key list: every key by what it's for, two sections to a row, then the glyphs.
  -- Movement keys (j k, 1-9, ^d ^u) are left out.
  local function help_lines()
    local lines = { "" }

    local by = {}
    for _, k in ipairs(keys) do
      local g = k.group or "check"
      by[g] = by[g] or {}
      table.insert(by[g], k)
    end
    by.move = vim.list_extend(by.move or {}, {
      { "<Space>", desc = "details (esc goes back)" }, { "<Tab>", desc = "board / runs" },
    })
    if #run_keys > 0 then
      by.runs = vim.list_extend(vim.deepcopy(run_keys), {
        { "h", desc = "pick the run on the left (l: right)" }, { "x", desc = "stop the picked run" },
        { "<CR>", desc = "show the picked run's tab" },
      })
    end
    local blocks = {}
    for _, sec in ipairs(sections) do
      if by[sec[1]] then
        local block = { { { "  " .. sec[2], "RigDashBrand" } } }
        for _, k in ipairs(by[sec[1]]) do
          table.insert(block, { { "  " }, { pad(key_name(k[1]), 4), "RigDashBold" }, { k.desc } })
        end
        table.insert(blocks, block)
      end
    end
    local lw = 0
    for i = 1, #blocks, 2 do
      for _, l in ipairs(blocks[i]) do
        lw = math.max(lw, chunks_width(l))
      end
    end
    for i = 1, #blocks, 2 do
      local left, right = blocks[i], blocks[i + 1] or {}
      vim.list_extend(lines, beside(left, right, lw, { "      " }))
      table.insert(lines, "")
    end

    local legend = vim.list_extend({ { "  " } }, vim.deepcopy(M.legend))
    local w = 0
    for _, l in ipairs(lines) do
      w = math.max(w, type(l) == "string" and width(l) or chunks_width(l))
    end
    table.insert(lines, { { "  " .. string.rep("─", math.max(w, chunks_width(legend)) - 2), "RigDashBorder" } })
    table.insert(lines, legend)
    return lines
  end

  local buf = panels.body.buf
  local function map(lhs, fn) vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true }) end
  local function pick_col(d)
    local i = vim.fn.index(columns, col) + 1
    if i == 0 then return end
    col = columns[math.min(math.max(i + d, 1), #columns)]
    draw()
  end
  -- The runs page's own keys, which it checks before the caller's run keys.
  local on_runs = {
    ["<CR>"] = function() if runs.open and run_of(selected(), col) then runs.open(selected(), col, dash) end end,
    x = function() if runs.stop and run_of(selected(), col) then runs.stop(selected(), col, dash) end end,
    h = function() pick_col(-1) end,
    l = function() pick_col(1) end,
  }
  local lhss = {}
  for _, list in ipairs({ keys, run_keys }) do
    for _, k in ipairs(list) do
      lhss[k[1]] = true
    end
  end
  if #run_keys > 0 then
    for lhs in pairs(on_runs) do
      lhss[lhs] = true
    end
  end
  for lhs in pairs(lhss) do
    map(lhs, function()
      if view == "runs" then
        if on_runs[lhs] then return on_runs[lhs]() end
        local k = run_key(lhs)
        if k then k[2](selected(), dash) end
        return
      end
      local k = key_of(lhs)
      if k then k[2](selected(), dash) end
    end)
  end
  for lhs, d in pairs({ j = 1, k = -1, ["<Down>"] = 1, ["<Up>"] = -1, gg = -math.huge, G = math.huge }) do
    map(lhs, function() move(d) end)
  end
  map("<Tab>", function()
    if view == "board" then return go("runs") end
    if view == "runs" then return go("board") end
  end)
  map("<Space>", function() go(view == "detail" and back or "detail") end)
  map("<Esc>", function()
    if view == "detail" then go(back) end
  end)
  map("<C-d>", function() scroll("<C-d>") end)
  map("<C-u>", function() scroll("<C-u>") end)
  map("q", function()
    if view == "detail" then return go(back) end
    close()
  end)
  map("?", function()
    popup("Keys", help_lines(), { ["?"] = function() end }, { footer = "esc closes" })
  end)

  local group = api.nvim_create_augroup("dash_" .. base_buf, { clear = true })
  api.nvim_create_autocmd("VimResized", { group = group, callback = draw })
  -- A mouse click on a row selects its item.
  api.nvim_create_autocmd("CursorMoved", {
    group = group,
    buffer = buf,
    callback = function()
      if view == "detail" or api.nvim_get_current_win() ~= panels.body.win then return end
      local id = layout.rows[api.nvim_win_get_cursor(panels.body.win)[1]]
      if id and id ~= sel then pick(id) end
    end,
  })
  -- The pages show the selection as a highlighted line, so the cursor hides
  -- while you are in one. A cursor group with full blend makes nvim hide it.
  api.nvim_set_hl(0, "RigDashHiddenCursor", { blend = 100, nocombine = true })
  local function show_cursor()
    if saved_cursor then vim.o.guicursor, saved_cursor = saved_cursor, nil end
  end
  api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, {
    group = group,
    buffer = buf,
    callback = function()
      saved_cursor = saved_cursor or vim.o.guicursor
      vim.o.guicursor = "a:RigDashHiddenCursor"
    end,
  })
  api.nvim_create_autocmd({ "BufLeave", "WinLeave" }, { group = group, buffer = buf, callback = show_cursor })
  api.nvim_create_autocmd("TabLeave", { group = group, callback = show_cursor })

  -- The base window only frames the pages, so focus goes back to them.
  api.nvim_create_autocmd("WinEnter", {
    group = group,
    buffer = base_buf,
    callback = function()
      vim.schedule(function()
        if not closed then pcall(api.nvim_set_current_win, panels.body.win) end
      end)
    end,
  })
  -- Closing any of its windows closes the whole dashboard.
  local wins = { base }
  for _, p in pairs(panels) do
    table.insert(wins, p.win)
  end
  for _, win in ipairs(wins) do
    api.nvim_create_autocmd("WinClosed", {
      group = group,
      pattern = tostring(win),
      once = true,
      callback = function() vim.schedule(close) end,
    })
  end

  -- Opened from nvim's command line (rig dash), startup moves to another
  -- window once the command has run, so focus comes back once it is done.
  if vim.v.vim_did_enter == 0 then
    api.nvim_create_autocmd("VimEnter", {
      group = group,
      once = true,
      callback = function()
        if not closed then pcall(api.nvim_set_current_win, panels.body.win) end
      end,
    })
  end

  draw()
  api.nvim_set_current_win(panels.body.win)
  timer:start(0, interval, vim.schedule_wrap(function()
    -- A background tab isn't seen, so it waits until you come back.
    if not closed and api.nvim_get_current_tabpage() == tab then refresh() end
  end))
  return dash
end

return M
