-- Pages for the .rig Markdown files you read (the plan, the review plan and
-- their rounds), so a browser can show them. The Markdown stays the only
-- source: rig rebuilds a page from it each time it opens one, into .rig/html,
-- and never reads a page back.
--
-- The plan's known sections (docs/contract.md) get their own layout: open
-- decisions as a question with option cards, How it works today as a row of
-- steps, Fix as a list of steps with their state, Decided and Rounds side by
-- side, and Problem and Tests folded under Background. Rig rewrites them as
-- Markdown with pandoc's fenced divs and spans, then pandoc makes one page.
-- Other sections and other files pass through as they are.
local files = require("rig.files")
local M = {}

local template = vim.fs.joinpath(require("rig.paths").root(), "assets", "page.html")

local function esc(s)
  return (s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"))
end

local function trim(s) return vim.trim(s or "") end

-- The file's sections: the text before the first heading, then one per # or
-- ## heading, each { level, title, lines }. Headings in code blocks don't count.
local function sections(text)
  local out = { { level = 0, lines = {} } }
  local fence = false
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    if line:match("^```") then fence = not fence end
    local hashes, title = nil, nil
    if not fence then hashes, title = line:match("^(##?)%s+(.-)%s*$") end
    if hashes then
      table.insert(out, { level = #hashes, title = title, lines = {} })
    else
      table.insert(out[#out].lines, line)
    end
  end
  return out
end

-- A list's top-level items, each { head, lines, n }, and the lines after the
-- list that belong to none (like Fix's "Rejected:" line).
local function items(lines)
  local list, after, cur = {}, {}, nil
  for _, l in ipairs(lines) do
    local n, rest = l:match("^(%d+)[.)] (.*)$")
    if not n then rest = l:match("^[-*] (.*)$") end
    if rest then
      cur = { head = rest, lines = {}, n = tonumber(n) }
      table.insert(list, cur)
    elseif l:match("^%S") then
      cur = nil
      table.insert(after, l)
    elseif cur then
      table.insert(cur.lines, l)
    elseif trim(l) ~= "" then
      table.insert(after, l)
    end
  end
  return list, after
end

-- "**Name.** rest" as name and rest; nil name without one.
local function named(s)
  s = s:gsub("^%[[ xX]%]%s*", "")
  local name, rest = s:match("^%*%*(.-)%*%*%s*(.*)$")
  if not name then return nil, s end
  return (name:gsub("[.:]$", "")), rest
end

local function prose(lines)
  local out = {}
  for _, l in ipairs(lines) do
    if trim(l) ~= "" then table.insert(out, trim(l)) end
  end
  return table.concat(out, " ")
end

-- "X, Y, or Z" as its parts, leaving commas inside parentheses and code alone.
local function split_options(list)
  local parts, depth, code, start, i = {}, 0, false, 1, 1
  while i <= #list do
    local c = list:sub(i, i)
    if c == "`" then code = not code
    elseif not code and c == "(" then depth = depth + 1
    elseif not code and c == ")" then depth = depth - 1
    elseif not code and depth == 0 then
      local sep = list:match("^,?%s+or%s+", i) or (c == "," and list:match("^,%s+", i))
      if sep then
        table.insert(parts, trim(list:sub(start, i - 1)))
        i = i + #sep
        start = i
        goto continue
      end
    end
    i = i + 1
    ::continue::
  end
  table.insert(parts, trim(list:sub(start)))
  return parts
end

-- One Open item: its name, the question (the first sentence ending in ?), the
-- rest as context, its options (a sub-list), the agent's leaning, your answer
-- and any ">>" comments.
local function decision(it)
  local name, rest = named(it.head)
  local text, options, comments, answer, opt = { rest }, {}, {}, nil, nil
  for _, l in ipairs(it.lines) do
    local t = trim(l)
    local a = t:match("^Answer:%s*(.*)$")
    local key, body = t:match("^[-*]%s+([A-Z])[.)]%s+(.*)$")
    if not key then key, body = t:match("^(%d+)[.)]%s+(.*)$") end
    if not key and t:match("^[-*]%s+") then key, body = tostring(#options + 1), t:gsub("^[-*]%s+", "") end
    if a then
      answer, opt = a, nil
    elseif t:match("^>") then
      table.insert(comments, t)
      opt = nil
    elseif key then
      opt = { key = key, text = body }
      table.insert(options, opt)
    elseif t == "" then
      -- A blank line ends nothing: an option's text may go on after it.
    elseif opt and l:match("^%s%s%s%s") then
      opt.text = opt.text .. " " .. t
    else
      table.insert(text, t)
      opt = nil
    end
  end
  local body = table.concat(text, " ")
  local leaning
  local i = body:find("(leaning:", 1, true)
  if i then
    leaning = trim(body:sub(i + 9):gsub("%)%s*$", ""))
    body = trim(body:sub(1, i - 1))
  end
  local q = body:find("?", 1, true)
  local question, context = nil, body
  if q then question, context = trim(body:sub(1, q)), trim(body:sub(q + 1)) end
  -- Plans can list the options inline in the context, as "Options: X, or Y."
  if #options == 0 then
    local before, list, after = context:match("^(.-)%s*Options:%s*(.-%.)%s+(.*)$")
    if not list then before, list, after = context:match("^(.-)%s*Options:%s*(.-)$"), nil, nil end
    if not list then before, list = context:match("^(.-)%s*Options:%s*(.-)$") end
    local parts = list and split_options((list:gsub("%.$", ""))) or {}
    if #parts > 1 then
      for n, part in ipairs(parts) do
        table.insert(options, { key = tostring(n), text = "**" .. part:sub(1, 1):upper() .. part:sub(2) .. ".**" })
      end
      context = trim(before .. " " .. (after or ""))
    end
  end
  local pick, why
  if leaning then
    pick, why = leaning:match("^(.-),%s*because%s+(.*)$")
    pick, why = pick or leaning, why
    local k = pick:match("^%s*([A-Z0-9])%f[^%w]")
    -- An option named in words matches the option it starts.
    local lower = trim(pick):lower()
    for _, o in ipairs(options) do
      local text = (o.text:gsub("[*`]", "")):lower()
      if o.key == k or (lower ~= "" and text:sub(1, #lower) == lower) then o.pick = true end
    end
  end
  return { name = name, question = question, context = context, options = options,
    pick = pick, why = why, answer = answer, comments = comments }
end

-- `i` is the decision's place in Open, which edit mode names its fields by.
local function render_decision(d, out, i, edit)
  table.insert(out, ":::: {.decision}")
  table.insert(out, "")
  -- The name sits above the question, since Fix and Decided refer to
  -- decisions by name. Without a question, the name heads it.
  if d.question and d.name then
    table.insert(out, "::: dname")
    table.insert(out, d.name)
    table.insert(out, ":::")
    table.insert(out, "")
  end
  -- A div, not a heading: pandoc would merge a heading's classes into the
  -- decision's div when the heading comes first.
  table.insert(out, "::: question")
  table.insert(out, d.question or d.name or "Open")
  table.insert(out, ":::")
  table.insert(out, "")
  if d.context ~= "" then table.insert(out, d.context) table.insert(out, "") end
  local matched = false
  if #d.options > 0 then
    table.insert(out, "::: {.options}")
    for _, o in ipairs(d.options) do
      matched = matched or o.pick
      local name, rest = named(o.text)
      -- In edit mode the radio marks your choice; it starts on the agent's
      -- pick only while the decision has no answer.
      table.insert(out, ('<div class="option%s">'):format(o.pick and not edit and " pick" or ""))
      table.insert(out, "")
      if edit then
        local checked = o.pick and (d.answer or "") == "" and " checked" or ""
        table.insert(out, ('<input type="radio" class="dot" name="d%d" value="%s" data-name="%s"%s>')
          :format(i, esc(o.key), esc((name or ""):gsub("[*`]", "")), checked))
      else
        table.insert(out, ("[%s]{.dot}"):format(o.key))
      end
      table.insert(out, "")
      table.insert(out, "::: head")
      table.insert(out, (name and ("**" .. name .. "**") or "") .. (o.pick and " [agent's pick]{.tag}" or ""))
      table.insert(out, ":::")
      table.insert(out, "")
      table.insert(out, rest)
      table.insert(out, "")
      if o.pick and d.why then
        table.insert(out, "::: why")
        table.insert(out, "**Why.** " .. d.why:sub(1, 1):upper() .. d.why:sub(2))
        table.insert(out, ":::")
        table.insert(out, "")
      end
      table.insert(out, "</div>")
    end
    table.insert(out, ":::")
    table.insert(out, "")
  end
  if d.pick and not matched then
    table.insert(out, "::: why")
    table.insert(out, "**Agent's pick:** " .. d.pick .. (d.why and (", because " .. d.why) or "") .. ".")
    table.insert(out, ":::")
    table.insert(out, "")
  end
  for _, c in ipairs(d.comments) do table.insert(out, c) end
  if #d.comments > 0 then table.insert(out, "") end
  if edit then
    table.insert(out, ('<label class="answer-label" for="n%d">%s</label>'):format(i,
      #d.options > 0 and "Note for the agent (optional)" or "Your answer"))
    table.insert(out, "")
    table.insert(out, ('<textarea class="answer" id="n%d" rows="2">%s</textarea>'):format(i, esc(d.answer or "")))
    table.insert(out, "")
    table.insert(out, "::::")
    table.insert(out, "")
    return
  end
  table.insert(out, "::: answer-label")
  table.insert(out, "Your answer")
  table.insert(out, ":::")
  if (d.answer or "") == "" then
    table.insert(out, "::: {.answer .empty}")
    table.insert(out, "No answer yet")
  else
    table.insert(out, "::: answer")
    table.insert(out, d.answer)
  end
  table.insert(out, ":::")
  table.insert(out, "")
  table.insert(out, "::::")
  table.insert(out, "")
end

-- How it works today as numbered steps read top to bottom, the order data
-- flows through them. An item that ends in "(changed by <what>)" is a step the
-- fix or a decision changes, and is marked with what changes it.
local function render_flow(sec, out)
  local list, after = items(sec.lines)
  if #list == 0 then return false end
  table.insert(out, "## " .. sec.title)
  table.insert(out, "")
  table.insert(out, "::::: flow")
  for n, it in ipairs(list) do
    local name, rest = named(it.head)
    rest = trim(rest .. " " .. prose(it.lines))
    local by = rest:match("%(changed by ([^)]*)%)%.?%s*$")
    if by then rest = trim(rest:gsub("%s*%(changed by [^)]*%)%.?%s*$", "")) end
    table.insert(out, by and ":::: {.step .changed}" or ":::: step")
    table.insert(out, "::: n")
    table.insert(out, tostring(it.n or n))
    table.insert(out, ":::")
    table.insert(out, "::: body")
    if name then
      table.insert(out, "**" .. name .. "**")
      table.insert(out, "")
    end
    table.insert(out, rest)
    if by then table.insert(out, "") table.insert(out, "[Changed by " .. by .. "]{.by}") end
    table.insert(out, ":::")
    table.insert(out, "::::")
  end
  table.insert(out, ":::::")
  table.insert(out, "")
  for _, l in ipairs(after or {}) do table.insert(out, l) end
  table.insert(out, "")
  return true
end

-- The commits each Fix step was built in, from agent.md's Phases list.
local function phase_commits(dir)
  local text = files.read(dir, "agent.md") or ""
  local out = {}
  for n, line in text:gmatch("\n(%d+)%. ([^\n]*)") do
    local commits = line:match("Commits: ([%x, ]+)")
    local last = commits and commits:match("(%x+)%s*$")
    if last then out[tonumber(n)] = last:sub(1, 7) end
  end
  return out
end

local function render_fix(sec, out, dir, status)
  local body, rejected = {}, {}
  local into = body
  for _, l in ipairs(sec.lines) do
    local r = l:match("^Rejected:%s*(.*)$")
    if r then
      into = rejected
      if r ~= "" then table.insert(rejected, "- " .. r) end
    else
      table.insert(into, l)
    end
  end
  local list = items(body)
  if #list == 0 then return false end
  local commits = phase_commits(dir)
  local building = tonumber((status or ""):match("^building phase (%d+)"))
  local done = 0
  local rows = {}
  for i, it in ipairs(list) do
    local n = it.n or i
    local name, rest = named(it.head)
    rest = trim(rest .. " " .. prose(it.lines))
    -- A step that waits on a decision starts or ends with "(if ...)" or
    -- "(<decision> A or B)"; plans also mark finished steps with "Done.".
    local cond = rest:match("^%(([^)]*)%)")
    if cond then
      rest = trim(rest:sub(#cond + 3))
    else
      cond = rest:match("%(([Oo]?n?l?y? ?if [^)]*)%)%.?$")
      if cond then rest = trim(rest:sub(1, #rest - #rest:match("%s*%([^)]*%)%.?$"))) end
    end
    local said_done = rest:match("%f[%w]Done[.,]") ~= nil
    -- The state column says it, so a closing "Done." sentence goes.
    rest = trim(rest:gsub("%s*Done%.$", ""))
    local state, kind
    if commits[n] then
      state, kind = "Done · " .. commits[n], "done"
    elseif said_done then
      state, kind = "Done", "done"
    elseif building == n then
      state, kind = "Building", "now"
    elseif cond then
      local c = cond:gsub("^[Oo]nly ", "")
      state, kind = (c:match("^[Ii]f ") and c or "If " .. c):gsub("^%l", string.upper), "if"
    else
      state, kind = "To do", "todo"
    end
    if kind == "done" then done = done + 1 end
    table.insert(rows, { n = n, name = name, rest = rest, state = state, kind = kind })
  end
  table.insert(out, ("## %s · %d of %d built"):format(sec.title, done, #rows))
  table.insert(out, "")
  for _, r in ipairs(rows) do
    table.insert(out, ":::: {.fix-step ." .. r.kind .. "}")
    table.insert(out, "::: num")
    table.insert(out, tostring(r.n))
    table.insert(out, ":::")
    table.insert(out, "::: body")
    table.insert(out, (r.name and ("**" .. r.name .. ".** ") or "") .. r.rest)
    table.insert(out, ":::")
    table.insert(out, "::: state")
    table.insert(out, r.state)
    table.insert(out, ":::")
    table.insert(out, "::::")
  end
  table.insert(out, "")
  local rej = {}
  for _, it in ipairs((items(rejected))) do
    table.insert(rej, trim(it.head .. " " .. prose(it.lines)))
  end
  if #rej > 0 then
    table.insert(out, "::: rejected")
    table.insert(out, "**Rejected:** " .. table.concat(rej, " · "))
    table.insert(out, ":::")
    table.insert(out, "")
  end
  return true
end

local function render_rounds(sec, out)
  table.insert(out, "## " .. sec.title)
  table.insert(out, "")
  for _, it in ipairs((items(sec.lines))) do
    local link, state = it.head:match("^(.-),%s*(%a+)%s*$")
    if link then
      table.insert(out, ("- %s [%s]{.state .%s}"):format(link, state, state))
    else
      table.insert(out, "- " .. it.head)
    end
  end
  table.insert(out, "")
end

local function plain(sec, out)
  if sec.title then
    table.insert(out, ("#"):rep(sec.level) .. " " .. sec.title)
    table.insert(out, "")
  end
  vim.list_extend(out, sec.lines)
  table.insert(out, "")
end

-- Status words for the line under the title.
local said = {
  planning = "plan waits on you", rework = "agent is reworking the plan", approved = "agent is building",
  building = "agent is building", ["self-review"] = "agent is reviewing its code", ["pr-open"] = "PR open",
}

-- The hash of the plan's Open section: an answer from a page built on another
-- version of it is not written (lua/rig/serve.lua).
function M.version(text)
  local open = ("\n" .. text .. "\n"):match("\n## Open%s*\n(.-)\n#") or ("\n" .. text):match("\n## Open%s*\n(.*)$") or ""
  return vim.fn.sha256(open)
end

-- The buttons and keys under the decisions, in edit mode.
local actions = {
  '<div class="actions" id="actions">',
  '<button type="button" class="primary" data-status="approved">Approve</button>',
  '<button type="button" data-status="rework">Rework</button>',
  '<span class="keys"><kbd>1</kbd>–<kbd>9</kbd> pick · <kbd>a</kbd> approve · <kbd>w</kbd> rework, each pressed twice</span>',
  "</div>",
  "",
  '<p class="sent" id="sent" hidden></p>',
  "",
}

-- `text` laid out as a plan page: Markdown for pandoc. `edit` adds the fields
-- and buttons that answer it.
local function layout(text, dir, edit)
  local version = edit and M.version(text)
  text = "\n" .. text
  local status = text:match("\nStatus: ([^\n]*)")
  local pr = text:match("\nPR: (https://%S+)")
  text = text:gsub("\nStatus: [^\n]*", "", 1):gsub("\nPR: https://[^\n]*", "", 1):gsub("\n_To answer:[^\n]*_", "", 1)

  local by = {}
  local rest = {}
  local title
  for _, sec in ipairs(sections(text)) do
    local key = (sec.title or ""):lower()
    if sec.level == 1 and not title and sec.title then
      title = sec.title
    elseif sec.level == 1 and key == "background" then
      -- Its sections are placed by name below.
    elseif sec.level == 2 and ({ ["where it stands"] = 1, open = 1, ["how it works today"] = 1, fix = 1,
      decided = 1, rounds = 1, problem = 1, tests = 1 })[key] then
      by[key] = sec
    elseif sec.level > 0 or trim(table.concat(sec.lines)) ~= "" then
      table.insert(rest, sec)
    end
  end

  local out = {}
  if title then
    local id, name = title:match("^([%w%-]*%d[%w%-]*):%s+(.*)$")
    table.insert(out, "# " .. (name or title))
    table.insert(out, "")
    local meta = {}
    if id then table.insert(meta, '<span class="id">' .. esc(id) .. "</span>") end
    local s = files.status((status or ""):match("^(%S+)"))
    if s then table.insert(meta, esc(said[s] or status)) end
    if pr then
      local number = pr:match("/pull/(%d+)")
      table.insert(meta, ('<a href="%s">%s ↗</a>'):format(esc(pr), number and "PR #" .. number or "PR"))
    end
    if #meta > 0 then
      table.insert(out, '<p class="meta">' .. table.concat(meta, " · ") .. "</p>")
      table.insert(out, "")
    end
  end
  if by["where it stands"] then
    table.insert(out, "::: lead")
    vim.list_extend(out, by["where it stands"].lines)
    table.insert(out, ":::")
    table.insert(out, "")
  end
  if by.open then
    local list = items(by.open.lines)
    if #list == 0 then
      table.insert(out, "::: nothing")
      table.insert(out, "Nothing waits on you.")
      table.insert(out, ":::")
      table.insert(out, "")
    end
    for i, it in ipairs(list) do render_decision(decision(it), out, i, edit) end
  end
  if edit then
    table.insert(out, ('<input type="hidden" id="version" value="%s">'):format(version))
    table.insert(out, "")
    vim.list_extend(out, actions)
  end
  if by.problem and (status == "planning" or status == "rework") then
    plain(by.problem, out)
    by.problem = nil
  end
  if by["how it works today"] and not render_flow(by["how it works today"], out) then
    plain(by["how it works today"], out)
  end
  if by.fix and not render_fix(by.fix, out, dir, status) then plain(by.fix, out) end
  if by.decided or by.rounds then
    table.insert(out, ":::: pair")
    for _, key in ipairs({ "decided", "rounds" }) do
      if by[key] then
        table.insert(out, "::: col")
        if key == "rounds" then render_rounds(by[key], out) else plain(by[key], out) end
        table.insert(out, ":::")
      end
    end
    table.insert(out, "::::")
    table.insert(out, "")
  end
  for _, sec in ipairs(rest) do plain(sec, out) end
  if by.problem or by.tests then
    -- Open while the plan is new, when Problem is what you read first.
    local open = (status == "planning" or status == "rework") and " open" or ""
    table.insert(out, "<details class=\"background\"" .. open .. ">")
    table.insert(out, "<summary>Background</summary>")
    table.insert(out, "")
    if by.problem then plain(by.problem, out) end
    if by.tests then plain(by.tests, out) end
    table.insert(out, "</details>")
    table.insert(out, "")
  end
  return table.concat(out, "\n")
end

local function pandoc(text, title, edit)
  local cmd = {
    "pandoc", "-f", "commonmark_x", "-t", "html5", "--standalone", "--wrap=preserve",
    "--template", template, "--metadata", "pagetitle=" .. title,
  }
  if edit then vim.list_extend(cmd, { "--metadata", "edit=true" }) end
  local r = vim.system(cmd, { stdin = text, text = true }):wait()
  if r.code ~= 0 then return nil, "pandoc: " .. trim(r.stderr) end
  return r.stdout
end

-- Links to other .rig Markdown files point to their pages, rendered too, so
-- links between the plan and its rounds work in the browser. Links with a
-- scheme (https:) stay as they are.
local function relink(html, dir, rel, prefix, seen)
  local base = vim.fs.dirname(rel)
  return (html:gsub('href="([^":#]+)%.md(#?[^"]*)"', function(path, anchor)
    local target = vim.fs.normalize((base == "." and "" or base .. "/") .. path .. ".md")
    if target:match("^%.%./") or target:match("^/") then return nil end
    M.render(dir, target, prefix, seen)
    return ('href="%s.html%s"'):format(path, anchor)
  end))
end

-- The page for `rel`, a Markdown file under worktree `dir`'s .rig folder, as
-- HTML, with the pages it links to written next to it. Its title is `prefix`,
-- a dot and the file's name, so an opener can find its window by it. `edit`
-- adds the fields that answer it. Returns the HTML, or nil and an error.
function M.page(dir, rel, prefix, edit, seen)
  local text = files.read(dir, rel)
  if not text then return nil, "no " .. rel end
  if vim.fn.executable("pandoc") ~= 1 then return nil, "pandoc isn't installed (brew install pandoc)" end
  local html, err = pandoc(layout(text, dir, edit), prefix .. " · " .. rel:gsub("%.md$", ""), edit)
  if not html then return nil, err end
  seen = seen or {}
  seen[rel] = seen[rel] or files.path(dir, vim.fs.joinpath("html", (rel:gsub("%.md$", ".html"))))
  return relink(html, dir, rel, prefix, seen)
end

-- Writes the page for `rel` to .rig/html/<rel>.html, and the pages it links
-- to. Returns the page's path, or nil and an error.
function M.render(dir, rel, prefix, seen)
  seen = seen or {}
  if seen[rel] then return seen[rel] end
  local out = files.path(dir, vim.fs.joinpath("html", (rel:gsub("%.md$", ".html"))))
  seen[rel] = out
  local html, err = M.page(dir, rel, prefix, false, seen)
  if not html then return nil, err end
  vim.fn.mkdir(vim.fs.dirname(out), "p")
  local f, open_err = io.open(out, "w")
  if not f then return nil, open_err end
  f:write(html)
  f:close()
  return out
end

-- For tests: the Markdown rig hands pandoc for `text`.
M._layout = layout

return M
