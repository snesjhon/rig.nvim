-- A dashboard for overseeing agents, laid out in bordered panels. Two views of
-- the same items: the board lists every item in one table, a row each with its
-- pipeline steps as glyphs and what waits on you, with a Details panel for the
-- selected item below; Next up shows what waits on you, ranked, with the
-- selected item as a card. The caller says what the items are and what each
-- key does (see M.open), so the dashboard works with any setup.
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

local function pad(s, w) return s .. string.rep(" ", math.max(w - width(s), 0)) end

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
  return M.ago(item.since), "RigDashAge"
end

-- One glyph per step state, shared with the caller's Details text so both
-- read the same.
M.glyphs = {
  done = { "●", "RigDashOk" },
  agent = { "◐", "RigDashAge" },
  you = { "◆", "RigDashYou" },
  fail = { "✕", "RigDashBad" },
  old = { "○", "RigDashDim" },
  todo = { "·", "RigDashDim" },
}

local turns = { you = { "◆ you", "RigDashYou" }, agent = { "◐ agent", "RigDashAge" } }

-- Groups link to common ones by default, so any colorscheme can restyle them.
local function set_highlights()
  local function fg(group) return vim.api.nvim_get_hl(0, { name = group, link = false }).fg end
  vim.api.nvim_set_hl(0, "RigDashActive", { fg = fg("Special"), bold = true, default = true })
  -- Comment's color without its italic, which many themes add and which reads
  -- poorly in lists.
  for _, name in ipairs({ "RigDashBorder", "RigDashDim", "RigDashLabel" }) do
    vim.api.nvim_set_hl(0, name, { fg = fg("Comment"), default = true })
  end
  vim.api.nvim_set_hl(0, "RigDashNext", { fg = fg("DiagnosticWarn"), bold = true, default = true })
  vim.api.nvim_set_hl(0, "RigDashKey", { fg = fg("DiagnosticWarn"), reverse = true, bold = true, default = true })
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

-- Lines given as strings or lists of { text, highlight group } chunks become
-- plain text plus highlights as { row, start col, end col, group }.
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

-- The words of what an item waits on and its key, as chunks fit to `w`.
local function next_chunks(item, w)
  if item.busy then return { { fit(item.busy, w), "RigDashBusy" } } end
  local n = item.next or {}
  local text = n.text or item.reason or ""
  local key = item.turn == "you" and n.key and " [" .. n.key .. "]" or ""
  local hl = item.turn == "you" and "RigDashYou" or item.turn == "agent" and "RigDashAge" or "RigDashDim"
  if width(key) >= w then key = "" end
  return { { fit(text, w - width(key)), hl }, { key, "RigDashDim" } }
end

-- What the selected row adds below itself: why it waits on you, what the
-- agent is on, and which steps cover an older commit.
local function explain(item)
  local out = {}
  local n = item.next or {}
  if n.why then table.insert(out, { n.why, "Normal" }) end
  local old, running = {}, {}
  for _, s in ipairs(item.steps or {}) do
    if s.state == "old" then table.insert(old, s.name .. (s.failed and " (failed)" or "")) end
    if s.state == "agent" then table.insert(running, s.name .. (s.note and s.note ~= "" and ": " .. s.note or "")) end
  end
  if #running > 0 then table.insert(out, { "◐ " .. table.concat(running, ", "), "RigDashAge" }) end
  if #old > 0 then
    table.insert(out, { "○ " .. table.concat(old, ", ") .. (#old == 1 and " covers" or " cover") .. " an older commit", "RigDashDim" })
  end
  return out
end

-- The board: a section per group, a row per item. Returns its lines as
-- chunks, the row of each item, the item ids in row order, and the rows the
-- selection covers.
local function matrix(items, groups, sel, W)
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
    local n = item.next or {}
    nextw = math.max(nextw, width(n.text or item.reason or "") + (n.key and item.turn == "you" and width(n.key) + 3 or 0))
  end
  for _, g in ipairs(groups) do
    local list, w = {}, 0
    for _, s in ipairs(g.steps or {}) do
      local cell = math.max(width(s) + 2, 4)
      table.insert(list, cell)
      w = w + cell
    end
    widths[g.id] = list
    stepw = math.max(stepw, w)
  end
  namew, nextw = math.min(namew, 30), math.min(nextw, 34)
  local lead = 2 + 8 + 1
  local titlew = W - (lead + namew + 2 + 2 + stepw + 2 + nextw + 1 + 4)
  if titlew < 12 then titlew = 0 end

  local lines, pos, order, selrows = {}, {}, {}, nil
  for _, g in ipairs(groups) do
    local list = by[g.id]
    if #list > 0 then
      if #lines > 0 then table.insert(lines, "") end
      local head = { { "  " }, { pad(g.title, 9 + namew + 2 + (titlew > 0 and titlew + 2 or 0)), "RigDashHeading" } }
      for i, s in ipairs(g.steps or {}) do
        local cell = widths[g.id][i]
        local off = math.floor((cell - width(s)) / 2)
        table.insert(head, { string.rep(" ", off) .. pad(s, cell - off), "RigDashLabel" })
      end
      table.insert(lines, head)
      table.sort(list, by_turn)
      for _, item in ipairs(list) do
        local t = turns[item.turn] or { "", "RigDashDim" }
        local row = {
          { item.current and "▸ " or "  ", "RigDashActive" },
          { pad(t[1], 8), t[2] },
          { " " },
          { fit(item.name, namew), "RigDashName" },
          { "  " },
        }
        if titlew > 0 then
          table.insert(row, { fit(item.title or "", titlew), "RigDashDim" })
          table.insert(row, { "  " })
        end
        local used = 0
        for i, s in ipairs(item.steps or {}) do
          local cell = widths[g.id][i] or 4
          local gl = M.glyphs[s.state] or M.glyphs.todo
          local off = math.floor((cell - 1) / 2)
          table.insert(row, { string.rep(" ", off) })
          table.insert(row, { gl[1], gl[2] })
          table.insert(row, { string.rep(" ", cell - off - 1) })
          used = used + cell
        end
        table.insert(row, { string.rep(" ", stepw - used) .. "  " })
        vim.list_extend(row, next_chunks(item, nextw))
        local a, a_hl = age(item)
        table.insert(row, { " " .. string.rep(" ", math.max(4 - width(a), 0)) })
        table.insert(row, { a, a_hl })
        table.insert(lines, row)
        pos[item.id] = #lines
        table.insert(order, item.id)
        if item.id == sel then
          local first = #lines
          for _, e in ipairs(explain(item)) do
            local room = W - lead - 2
            table.insert(lines, { { string.rep(" ", lead) }, { "│ ", "RigDashBorder" }, { vim.trim(fit(e[1], room)), e[2] } })
          end
          selrows = { first, #lines }
        end
      end
    end
  end
  return lines, pos, order, selrows
end

local function capital(s) return (s:gsub("^%l", string.upper)) end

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

-- The selected item in Next up: what to do, why, its steps, and its key.
local function card(item, w)
  local n = item.next or {}
  local a, a_hl = age(item)
  local lines = {}
  local titlew = w - 1 - width(item.name) - 2 - width(a) - 2
  table.insert(lines, {
    { " " }, { item.name, "RigDashName" }, { "  " },
    { fit(titlew > 4 and item.title or "", math.max(titlew, 0)), "RigDashDim" }, { "  " }, { a, a_hl },
  })
  table.insert(lines, "")
  local g = item.turn == "you" and { M.glyphs.you[1], "RigDashNext" } or item.turn == "agent" and M.glyphs.agent or M.glyphs.todo
  table.insert(lines, { { " " .. g[1] .. " " .. capital(item.busy or n.text or item.reason or ""), g[2] } })
  table.insert(lines, "")
  local why = n.why or (item.turn == "agent" and "The agent is on it." or "Nothing waits on you here.")
  for _, l in ipairs(wrap(why, w - 2)) do
    table.insert(lines, { { " " .. l, "Normal" } })
  end
  if n.unblocks then table.insert(lines, { { " Unblocks " .. n.unblocks .. ".", "RigDashDim" } }) end
  if item.steps then
    table.insert(lines, "")
    local strip = { { " " } }
    for _, s in ipairs(item.steps) do
      local gl = M.glyphs[s.state] or M.glyphs.todo
      table.insert(strip, { s.name .. " ", "RigDashDim" })
      table.insert(strip, { gl[1], gl[2] })
      table.insert(strip, { "   " })
    end
    table.insert(lines, strip)
  end
  table.insert(lines, "")
  local keys = { { " " } }
  if item.turn == "you" and n.key and n.key ~= "⏎" then
    vim.list_extend(keys, { { " " .. n.key .. " ", "RigDashKey" }, { " " .. (n.text or "") .. "     ", "Normal" } })
  end
  table.insert(keys, { "⏎ jump to session   o open PR", "RigDashDim" })
  table.insert(lines, keys)
  return lines
end

-- Next up: the selected item as a card, then everything that waits on you,
-- ranked by who it unblocks, with the rest beside it. Returns the left and
-- right lines, where each item is (pos[id] = { panel, row }), the ids in move
-- order, and the selected rows per panel.
local function nextup(items, sel, lw, rw)
  local queue, agents, waiting, idle = {}, {}, {}, {}
  for _, item in ipairs(items) do
    if item.turn == "you" then
      table.insert(queue, item)
    elseif item.turn == "agent" then
      table.insert(agents, item)
    elseif item.steps then
      table.insert(waiting, item)
    else
      table.insert(idle, item)
    end
  end
  -- Within a rank, what has waited longest first.
  table.sort(queue, function(a, b)
    local x, y = a.rank or 3, b.rank or 3
    if x ~= y then return x < y end
    local s, t = a.since or math.huge, b.since or math.huge
    if s ~= t then return s < t end
    return a.name < b.name
  end)
  for _, list in ipairs({ agents, waiting, idle }) do
    table.sort(list, newest)
  end
  local order, pos, selrows = {}, {}, {}
  for _, list in ipairs({ queue, agents, waiting, idle }) do
    for _, item in ipairs(list) do
      table.insert(order, item.id)
    end
  end
  local current
  for _, item in ipairs(items) do
    if item.id == (sel or order[1]) then current = item end
  end

  local left = current and card(current, lw - 2) or { "", { { " Nothing here yet.", "RigDashDim" } } }
  table.insert(left, "")
  table.insert(left, { { " " .. string.rep("─", lw - 4), "RigDashBorder" } })
  table.insert(left, "")
  table.insert(left, { { " YOUR TURN", "RigDashHeading" }, { "  " .. #queue, "RigDashDim" } })
  if #queue == 0 then table.insert(left, { { "   Nothing waits on you.", "RigDashDim" } }) end
  local namew, actw = 0, 0
  for _, item in ipairs(queue) do
    namew = math.max(namew, width(item.name))
    actw = math.max(actw, width((item.next or {}).text or item.reason or ""))
  end
  namew = math.min(namew, 30)
  for i, item in ipairs(queue) do
    local n = item.next or {}
    local a, a_hl = age(item)
    local key = n.key and "[" .. n.key .. "]" or ""
    local room = lw - 2 - 6 - namew - 2 - 2 - 12 - 5
    table.insert(left, {
      { item.id == sel and " ▸ " or "   ", "RigDashActive" },
      { ("%-3s"):format(i .. "."), "RigDashDim" },
      { fit(item.name, namew), "RigDashName" },
      { "  " },
      { M.glyphs.you[1] .. " " .. fit(item.busy or n.text or item.reason or "", math.max(math.min(actw, room), 8)), item.busy and "RigDashBusy" or "RigDashYou" },
      { "  " .. fit(key, 10), "RigDashDim" },
      { string.rep(" ", math.max(4 - width(a), 0)) .. a, a_hl },
    })
    pos[item.id] = { panel = "next", row = #left }
    if item.id == sel then selrows.next = { #left, #left } end
  end

  local right = {}
  for _, sec in ipairs({ { "AGENTS WORKING", agents }, { "WAITING ON OTHERS", waiting }, { "IDLE", idle } }) do
    if #right > 0 then table.insert(right, "") end
    table.insert(right, { { " " .. sec[1], "RigDashHeading" } })
    if #sec[2] == 0 then table.insert(right, { { "   nothing", "RigDashDim" } }) end
    for _, item in ipairs(sec[2]) do
      local a, a_hl = age(item)
      table.insert(right, {
        { item.id == sel and " ▸ " or "   ", "RigDashActive" },
        { fit(item.name, rw - 2 - 3 - 6), "RigDashName" },
        { "  " .. string.rep(" ", math.max(4 - width(a), 0)) .. a, a_hl },
      })
      pos[item.id] = { panel = "side", row = #right }
      local g = item.turn == "agent" and M.glyphs.agent or M.glyphs.todo
      table.insert(right, { { "   " .. g[1] .. " " .. vim.trim(fit(item.busy or item.reason or "", rw - 2 - 5)), item.busy and "RigDashBusy" or g[2] } })
      if item.id == sel then selrows.side = { #right - 1, #right } end
    end
  end
  return left, right, pos, order, selrows
end

-- Opens the dashboard in its own tab. opts:
--   groups   the board's sections, a list of { id, title, steps }, where steps
--            names each step column. Items whose group isn't listed go in the
--            last one
--   items    function(dash) returning the items, each with
--              id, name     unique id and the name shown
--              group        the id of its section
--              turn         "you" when it waits on you, "agent" when an agent
--                           is on it, nil when neither
--              reason       a few words on where it is ("plan ready")
--              steps        list of { name, state }, one per step column, with
--                           state one of the keys of M.glyphs
--              next         { text, key, why, unblocks }: what waits on you, the
--                           key that does it, a sentence on why, and who waits
--                           on it
--              rank         Next up's order among your turns, lowest first
--              title        the PR's title, shown beside the name
--              since        when it got there, in seconds since the epoch
--              current      whether it is the worktree you are in, which is
--                           marked and selected when the dashboard opens
--            dash.refresh() redraws, for data that arrives later
--   details  function(item, done) that calls done(lines) with the text of the
--            Details panel, as many times as it has more to show. A line is
--            a string, or a list of { text, highlight group } chunks
--   keys     list of { lhs, function(item, dash), desc = "..." }, where item
--            can be nil and dash has refresh(), close(), and busy(id, label),
--            which shows a spinner and `label` on item `id` (or only in the
--            title when id is nil) until the function it returns is called
--   view     "board" (default) or "next"
--   interval ms between refreshes (default 3000)
function M.open(opts)
  local api = vim.api
  local interval = opts.interval or 3000
  local keys = opts.keys or {}
  local groups = opts.groups or { { id = "all", title = "All" } }
  local view = opts.view or "board"

  set_highlights()

  -- Use the window nvim started with when it shows nothing, else a new tab.
  local start = api.nvim_get_current_buf()
  if api.nvim_buf_get_name(start) ~= "" or vim.bo[start].modified or vim.fn.winnr("$") > 1 then
    vim.cmd.tabnew()
    start = api.nvim_get_current_buf()
  end
  local tab = api.nvim_get_current_tabpage()
  -- The window under the panels only gives the space they share.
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

  -- Shows lines (strings or chunks) in panel `p`, with `rows` (first, last)
  -- highlighted as the selection.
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

  -- Panels are bordered floats: the board and details, and Next up's two
  -- columns. Those the view doesn't use stay hidden.
  local panels = {}
  local function panel(name)
    local buf = scratch()
    local win = api.nvim_open_win(buf, false, {
      relative = "editor", row = 0, col = 0, width = 1, height = 1,
      style = "minimal", border = "rounded", zindex = 10, hide = true,
    })
    vim.wo[win].wrap = name == "details"
    -- Keeps the details text off the border.
    if name == "details" then vim.wo[win].statuscolumn = " " end
    vim.wo[win].winhighlight = "NormalFloat:Normal"
    panels[name] = { buf = buf, win = win, name = name }
    return panels[name]
  end
  panel("list")
  panel("details")
  panel("next")
  panel("side")
  local list_panels = { panels.list, panels.next, panels.side }

  -- The full key list is too long for a status line, so it waits behind ?.
  -- They get their own row, since 'laststatus' may hide every status line.
  local first = keys[1] and (keys[1][1]:gsub("<CR>", "⏎")) .. " " .. keys[1].desc .. "  " or ""
  local hint_bar = panel("hints")
  api.nvim_win_set_config(hint_bar.win, { border = "none", focusable = false })

  local glyph_help = "  " .. table.concat(vim.tbl_map(function(s)
    return M.glyphs[s[1]][1] .. " " .. s[2]
  end, { { "done", "done" }, { "agent", "agent" }, { "you", "you" }, { "fail", "failed" }, { "old", "older commit" }, { "todo", "not yet" } }), "  ")
  local help = {}
  for _, k in ipairs(keys) do
    table.insert(help, "  " .. pad((k[1]:gsub("<CR>", "⏎")), 6) .. " " .. k.desc)
  end
  vim.list_extend(help, {
    "  j k    move",
    "  h l    Next up: your turn, or the rest",
    "  ⇥      switch between the board and Next up",
    "  ^d ^u  scroll the details",
    "  q      quit",
    "",
    glyph_help,
  })

  local items, sel, shown, closed = {}, nil, nil, false
  -- Running actions, label by key, with the item they are for.
  local jobs, job_count = {}, 0
  local spin = assert(vim.uv.new_timer())
  -- Where each item is: pos[id] = { panel, row }, ids in move order, and each
  -- panel's item per row.
  local layout = { pos = {}, order = {}, rows = {} }
  local timer = assert(vim.uv.new_timer())
  local dash

  local function selected()
    for _, item in ipairs(items) do
      if item.id == sel then return item end
    end
  end

  -- Places a panel at an outer size that includes its border.
  local function put(p, row, col, w, h, title, active)
    api.nvim_win_set_config(p.win, {
      relative = "editor", row = row, col = col,
      width = math.max(w - 2, 1), height = math.max(h - 2, 1),
      title = title, title_pos = "left", hide = false,
    })
    local border = active and "RigDashActive" or "RigDashBorder"
    vim.wo[p.win].winhighlight = ("NormalFloat:Normal,FloatBorder:%s,FloatTitle:%s"):format(border, border)
  end

  local function hide(p) api.nvim_win_set_config(p.win, { hide = true }) end

  -- The window keys and the cursor live in.
  local function focus_win()
    if view == "board" then return panels.list.win end
    local at = layout.pos[sel]
    return panels[at and at.panel or "next"].win
  end

  -- The board's title: how many items wait on you, on an agent, or on nobody.
  local function summary()
    local n = { you = 0, agent = 0, none = 0 }
    for _, item in ipairs(items) do
      n[item.turn or "none"] = (n[item.turn or "none"] or 0) + 1
    end
    return {
      { "─rig  ", "RigDashActive" },
      { M.glyphs.you[1] .. " " .. n.you .. " your turn", "RigDashYou" },
      { "  " .. M.glyphs.agent[1] .. " " .. n.agent .. " agent", "RigDashAge" },
      { "  " .. M.glyphs.todo[1] .. " " .. n.none .. " waiting ", "RigDashDim" },
    }
  end

  -- A selection that went away moves to the worktree you are in, else the
  -- first item.
  local function keep_selection()
    if layout.pos[sel] then return false end
    sel = nil
    for _, item in ipairs(items) do
      if item.current and layout.pos[item.id] then sel = item.id end
    end
    sel = sel or layout.order[1]
    return true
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
    local W, H = info.width, info.height - 1
    api.nvim_win_set_config(panels.hints.win, {
      relative = "editor", row = top + H, col = left, width = W, height = 1, hide = false,
    })

    -- Each panel's item per row, from where each item is.
    local function index(pos)
      local rowmap = { list = {}, next = {}, side = {} }
      for id, at in pairs(pos) do
        rowmap[at.panel][at.row] = id
      end
      return rowmap
    end

    if view == "board" then
      local function render()
        local lines, rows, order, selrows = matrix(items, groups, sel, W - 2)
        layout.pos, layout.order = {}, order
        for id, r in pairs(rows) do
          layout.pos[id] = { panel = "list", row = r }
        end
        layout.rows = index(layout.pos)
        return lines, rows, selrows
      end
      local lines, rows, selrows = render()
      if keep_selection() then lines, rows, selrows = render() end
      if #lines == 0 then lines = { "", "  Nothing here yet." } end
      show(panels.list, lines, selrows)
      -- The board takes the rows it needs and the details the rest, keeping
      -- at least 10 rows for the details.
      local list_h = math.max(math.min(#lines + 2, H - 10), math.min(6, H))
      put(panels.list, top, left, W, list_h, summary(), true)
      if rows[sel] then pcall(api.nvim_win_set_cursor, panels.list.win, { rows[sel], 0 }) end
      put(panels.details, top + list_h, left, W, H - list_h, "Details", false)
      hide(panels.next)
      hide(panels.side)
    else
      local rw = math.min(math.max(math.floor(W * 0.34), 30), 56)
      local lw = W - rw
      local function render()
        local l, r, pos, order, selrows = nextup(items, sel, lw - 2, rw - 2)
        layout.pos, layout.order, layout.rows = pos, order, index(pos)
        return l, r, selrows
      end
      local l, r, selrows = render()
      if keep_selection() then l, r, selrows = render() end
      show(panels.next, l, selrows.next)
      show(panels.side, r, selrows.side)
      local at = layout.pos[sel]
      local on = at and at.panel or "next"
      put(panels.next, top, left, lw, H, summary(), on == "next")
      put(panels.side, top, left + lw, rw, H, "Elsewhere", on == "side")
      if at then pcall(api.nvim_win_set_cursor, panels[at.panel].win, { at.row, 0 }) end
      -- Keep the card in view above the selected row.
      if on == "next" then pcall(api.nvim_win_call, panels.next.win, function() vim.fn.winrestview({ topline = 1 }) end) end
      hide(panels.list)
      hide(panels.details)
    end

    -- Follow the selection to its panel, but leave other windows, like an
    -- input prompt or the details, alone.
    local cur = api.nvim_get_current_win()
    local want = focus_win()
    local ours = cur == base
    for _, p in ipairs(list_panels) do
      ours = ours or cur == p.win
    end
    if cur ~= want and ours then api.nvim_set_current_win(want) end

    -- Key hints on the left, running actions on the right.
    local hints = " " .. first .. (view == "board" and "⇥ next up" or "⇥ board") .. "  ? keys  q quit"
    local running = ""
    if job_count > 0 then
      local labels = {}
      for _, job in pairs(jobs) do
        table.insert(labels, job.id and job.id .. ": " .. job.label or job.label)
      end
      table.sort(labels)
      running = spinner() .. " " .. table.concat(labels, " · ") .. " "
    end
    local gap = math.max(W - width(hints) - width(running), 1)
    show(hint_bar, { { { hints, "Comment" }, { string.rep(" ", gap) }, { running, "DiagnosticInfo" } } })
  end

  local function show_details()
    local item = selected()
    shown = sel
    if not item then return show(panels.details, {}) end
    local id = item.id
    local ok, err = pcall(opts.details, item, function(lines)
      vim.schedule(function()
        if sel == id then show(panels.details, lines) end
      end)
    end)
    if not ok then show(panels.details, vim.split(tostring(err), "\n")) end
  end

  local function refresh()
    if closed then return end
    local ok, res = pcall(opts.items, dash)
    if not ok then return vim.notify("rig dash: " .. tostring(res), vim.log.levels.ERROR) end
    items = res
    draw()
    show_details()
  end

  local function select(id)
    if not id then return end
    sel = id
    draw()
    if sel ~= shown then
      pcall(api.nvim_win_set_cursor, panels.details.win, { 1, 0 })
      show_details()
    end
  end

  local function move(dr)
    local order = layout.order
    if #order == 0 then return end
    local i = vim.fn.index(order, sel) + 1
    select(order[math.min(math.max(i + dr, 1), #order)])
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

  dash = { refresh = refresh, close = close, busy = busy }

  local function scroll(cmd)
    api.nvim_win_call(panels.details.win, function() vim.cmd("normal! " .. api.nvim_replace_termcodes(cmd, true, false, true)) end)
  end

  local function map(buf, lhs, fn) vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true }) end
  for _, p in ipairs(list_panels) do
    local buf = p.buf
    for _, k in ipairs(keys) do
      map(buf, k[1], function() k[2](selected(), dash) end)
    end
    for lhs, d in pairs({
      j = 1, k = -1, ["<Down>"] = 1, ["<Up>"] = -1, gg = -math.huge, G = math.huge,
    }) do
      map(buf, lhs, function() move(d) end)
    end
    -- In Next up, h and l go to the first item of the left or right column.
    for lhs, side in pairs({ h = "next", l = "side", ["<Left>"] = "next", ["<Right>"] = "side" }) do
      map(buf, lhs, function()
        if view ~= "next" then return end
        for _, id in ipairs(layout.order) do
          if layout.pos[id].panel == side then return select(id) end
        end
      end)
    end
    map(buf, "<Tab>", function()
      view = view == "board" and "next" or "board"
      draw()
    end)
    map(buf, "<C-d>", function() scroll("<C-d>") end)
    map(buf, "<C-u>", function() scroll("<C-u>") end)
    map(buf, "q", close)
    map(buf, "?", function()
      local hbuf = scratch()
      set_lines(hbuf, help)
      local w = 0
      for _, line in ipairs(help) do
        w = math.max(w, width(line) + 2)
      end
      local win = api.nvim_open_win(hbuf, true, {
        relative = "editor",
        row = math.floor((vim.o.lines - #help) / 2),
        col = math.floor((vim.o.columns - w) / 2),
        width = w,
        height = #help,
        border = "rounded",
        title = " Keys ",
      })
      for _, l in ipairs({ "q", "?", "<Esc>" }) do
        map(hbuf, l, function() api.nvim_win_close(win, true) end)
      end
    end)
  end
  for _, l in ipairs({ "q", "<Esc>" }) do
    map(panels.details.buf, l, function() api.nvim_set_current_win(focus_win()) end)
  end

  local group = api.nvim_create_augroup("dash_" .. base_buf, { clear = true })
  api.nvim_create_autocmd("VimResized", { group = group, callback = draw })
  -- A mouse click on a row selects its item.
  for _, p in ipairs(list_panels) do
    api.nvim_create_autocmd("CursorMoved", {
      group = group,
      buffer = p.buf,
      callback = function()
        if api.nvim_get_current_win() ~= p.win then return end
        local id = (layout.rows[p.name] or {})[api.nvim_win_get_cursor(p.win)[1]]
        if id and id ~= sel then select(id) end
      end,
    })
  end
  -- The lists show the selection as a highlighted line, so the cursor hides
  -- while you are in one. A cursor group with full blend makes nvim hide it.
  api.nvim_set_hl(0, "RigDashHiddenCursor", { blend = 100, nocombine = true })
  local function show_cursor()
    if saved_cursor then vim.o.guicursor, saved_cursor = saved_cursor, nil end
  end
  for _, p in ipairs(list_panels) do
    api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, {
      group = group,
      buffer = p.buf,
      callback = function()
        saved_cursor = saved_cursor or vim.o.guicursor
        vim.o.guicursor = "a:RigDashHiddenCursor"
      end,
    })
    api.nvim_create_autocmd({ "BufLeave", "WinLeave" }, { group = group, buffer = p.buf, callback = show_cursor })
  end
  api.nvim_create_autocmd("TabLeave", { group = group, callback = show_cursor })

  -- The base window only frames the panels, so focus goes back to them.
  api.nvim_create_autocmd("WinEnter", {
    group = group,
    buffer = base_buf,
    callback = function()
      vim.schedule(function()
        if not closed then pcall(api.nvim_set_current_win, focus_win()) end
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
        if not closed then pcall(api.nvim_set_current_win, focus_win()) end
      end,
    })
  end

  draw()
  timer:start(0, interval, vim.schedule_wrap(function()
    -- A background tab isn't seen, so it waits until you come back.
    if not closed and api.nvim_get_current_tabpage() == tab then refresh() end
  end))
  return dash
end

return M
