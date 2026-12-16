-- rig tokens: what each skill run cost, read from Claude Code's transcripts
-- (~/.claude/projects/<folder>/<session>.jsonl, subagents under <session>/subagents/).
-- A run starts at a /<command> typed into the agent and lasts until the next one,
-- so the answers you give a plan count toward the run that wrote it. Subagents
-- count toward the run that was active in their parent session when they started.
local M = {}

local usage = [[
rig tokens [--days N] [--runs N] [--all] [skill]
  totals per skill over the last N days (default 14), then the N most costly runs
  (default 10). --all counts every slash command, not only the rig config's skills.
  skill keeps only runs of that command, such as ia-qa-verify.

  cost   input-equivalent tokens: input + 0.1 x cache reads + 1.25 or 2 x cache
         writes (5 min or 1 h) + 5 x output, the API's price ratios on one model.
         It doesn't weigh one model against another; the model column shows which.
  first  context at the run's first request: system prompt, tools, MCP and skill
         listings, and the skill file. The fixed cost every request carries.
  peak   largest context in the run.
  sub    share of cost spent in subagents.
  read/write/out  share of cost from cache reads, cache writes (and uncached
         input), and output.]]

local function fail(msg)
  io.stderr:write(msg, "\n")
  os.exit(1)
end

local function projects_dir()
  local base = vim.env.CLAUDE_CONFIG_DIR or vim.fs.joinpath(vim.env.HOME, ".claude")
  return vim.fs.joinpath(base, "projects")
end

-- The rig config's skill commands, such as /ia-ticket, by their first word.
local function skill_commands()
  local set = {}
  local ok, cfg = pcall(require("rig.config").get)
  if not ok then return set end
  for _, repo in pairs(cfg.repos or {}) do
    for _, s in pairs(repo.skills or {}) do
      local cmd = type(s) == "table" and (s.cmd or s[1]) or s
      if type(cmd) == "string" then set[cmd:match("^(%S+)")] = true end
    end
  end
  return set
end

-- A request's cost, split into cache reads, cache writes (with uncached input),
-- and output.
local function cost(u)
  local cc = u.cache_creation or {}
  local w1h = cc.ephemeral_1h_input_tokens
  local w5m = cc.ephemeral_5m_input_tokens
  if not w1h and not w5m then w5m = u.cache_creation_input_tokens or 0 end
  return {
    read = 0.1 * (u.cache_read_input_tokens or 0),
    write = (u.input_tokens or 0) + 2 * (w1h or 0) + 1.25 * (w5m or 0),
    out = 5 * (u.output_tokens or 0),
  }
end

-- Adds cost parts `c` to run or group `acc`.
local function bump(acc, c)
  acc.read = acc.read + c.read
  acc.write = acc.write + c.write
  acc.out = acc.out + c.out
  acc.cost = acc.cost + c.read + c.write + c.out
  acc.requests = acc.requests + 1
end

local function context(u)
  return (u.input_tokens or 0) + (u.cache_creation_input_tokens or 0) + (u.cache_read_input_tokens or 0)
end

-- Calls fn(entry) for each JSON line of `file`.
local function each_line(file, fn)
  local f = io.open(file, "r")
  if not f then return end
  for line in f:lines() do
    local ok, o = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
    if ok and type(o) == "table" then fn(o) end
  end
  f:close()
end

-- Adds a request's cost to run `acc` once, as an assistant reply is split over
-- one line per content block, each repeating the usage. A subagent's request
-- (`sub`) counts toward the run's cost but not its context sizes.
local function add(acc, seen, o, sub)
  local msg = o.message or {}
  local u = msg.usage
  if not u then return end
  local id = o.requestId or msg.id
  if id then
    if seen[id] then return end
    seen[id] = true
  end
  local c = cost(u)
  bump(acc, c)
  if sub then
    acc.sub = acc.sub + c.read + c.write + c.out
  else
    local ctx = context(u)
    acc.first = acc.first or ctx
    acc.peak = math.max(acc.peak, ctx)
  end
  -- <synthetic> marks messages Claude Code writes itself, with no request behind them.
  if msg.model and msg.model ~= "<synthetic>" then acc.models[msg.model:gsub("^claude%-", "")] = true end
end

local function new_acc()
  return { cost = 0, read = 0, write = 0, out = 0, sub = 0, requests = 0, peak = 0, models = {} }
end

local function new_run(cmd, args, ts, where)
  local r = new_acc()
  r.cmd, r.args, r.ts, r.where = cmd, args, ts, where
  return r
end

local function text_of(content)
  if type(content) == "string" then return content end
  if type(content) ~= "table" then return "" end
  local parts = {}
  for _, b in ipairs(content) do
    if type(b) == "table" and b.type == "text" and b.text then parts[#parts + 1] = b.text end
  end
  return table.concat(parts, "\n")
end

-- The runs in one session file, subagents included.
local function session_runs(file, since)
  local runs, seen, cur = {}, {}, nil
  each_line(file, function(o)
    if (o.timestamp or "") < since then return end
    if o.type == "user" and not o.isSidechain then
      local text = text_of((o.message or {}).content)
      local cmd = text:match("<command%-name>(/[^<%s]+)</command%-name>")
      if cmd and cmd ~= "/clear" then
        local args = vim.trim(text:match("<command%-args>(.-)</command%-args>") or "")
        cur = new_run(cmd, args, o.timestamp, vim.fs.basename(o.cwd or ""))
        runs[#runs + 1] = cur
      end
    elseif o.type == "assistant" and cur then
      add(cur, seen, o)
    end
  end)
  if #runs == 0 then return runs end
  local subdir = file:gsub("%.jsonl$", "") .. "/subagents"
  for name, kind in vim.fs.dir(subdir) do
    if kind == "file" and name:match("%.jsonl$") then
      local owner, sseen = nil, {}
      each_line(subdir .. "/" .. name, function(o)
        if o.type ~= "assistant" or not o.timestamp then return end
        if not owner then
          for _, r in ipairs(runs) do
            if r.ts <= o.timestamp then owner = r end
          end
          if not owner then return end
        end
        add(owner, sseen, o, true)
      end)
    end
  end
  return runs
end

local function k(n)
  if n >= 1e6 then return ("%.1fM"):format(n / 1e6) end
  if n >= 1e3 then return ("%.0fk"):format(n / 1e3) end
  return tostring(math.floor(n))
end

local function models(set)
  local list = vim.tbl_keys(set)
  table.sort(list)
  return table.concat(list, ",")
end

local function name_of(r)
  local word = r.args:match("^(%S+)")
  -- Subcommands such as /ia-ticket apply cost differently, so they get their own row.
  if word and not word:match("[/:%.]") and not word:match("%d") and #word <= 12 then
    return r.cmd .. " " .. word
  end
  return r.cmd
end

function M.run(args)
  local days, top, all, only = 14, 10, false, nil
  local i = 1
  while i <= #args do
    local a = args[i]
    if a == "-h" or a == "--help" then return io.stderr:write(usage, "\n") end
    if a == "--days" then
      i = i + 1
      days = tonumber(args[i]) or fail("rig tokens: --days takes a number")
    elseif a == "--runs" then
      i = i + 1
      top = tonumber(args[i]) or fail("rig tokens: --runs takes a number")
    elseif a == "--all" then
      all = true
    else
      only = "/" .. a:gsub("^/", "")
    end
    i = i + 1
  end
  local since = os.date("!%Y-%m-%dT%H:%M:%S", os.time() - days * 86400)
  local cutoff = os.time() - days * 86400
  local wanted = all and nil or skill_commands()
  local runs = {}
  local root = projects_dir()
  for proj, kind in vim.fs.dir(root) do
    if kind == "directory" then
      for name, fkind in vim.fs.dir(root .. "/" .. proj) do
        local file = root .. "/" .. proj .. "/" .. name
        local st = fkind == "file" and name:match("%.jsonl$") and vim.uv.fs_stat(file)
        if st and st.mtime.sec >= cutoff then
          for _, r in ipairs(session_runs(file, since)) do
            if r.requests > 0 and (not wanted or wanted[r.cmd]) and (not only or r.cmd == only) then
              runs[#runs + 1] = r
            end
          end
        end
      end
    end
  end
  if #runs == 0 then return io.stdout:write(("no skill runs in the last %d days\n"):format(days)) end

  local groups, order = {}, {}
  for _, r in ipairs(runs) do
    local n = name_of(r)
    local g = groups[n]
    if not g then
      g = new_acc()
      g.name, g.runs, g.first = n, 0, 0
      groups[n] = g
      order[#order + 1] = g
    end
    g.runs = g.runs + 1
    for _, f in ipairs({ "cost", "read", "write", "out", "sub", "requests" }) do g[f] = g[f] + r[f] end
    g.first = g.first + (r.first or 0)
    g.peak = math.max(g.peak, r.peak)
    for m in pairs(r.models) do g.models[m] = true end
  end
  table.sort(order, function(a, b) return a.cost > b.cost end)
  local total = 0
  for _, g in ipairs(order) do total = total + g.cost end

  local out = {}
  local function line(fmt, ...) out[#out + 1] = fmt:format(...) end
  line("Last %d days: %d runs, %s cost\n", days, #runs, k(total))
  local function pct(n, of) return math.floor(100 * n / of + 0.5) end
  line("%-26s %5s %8s %8s %6s %7s %6s %4s  %-14s  %s", "skill", "runs", "cost", "per run", "reqs", "first", "peak", "sub",
    "read/write/out", "models")
  for _, g in ipairs(order) do
    line("%-26s %5d %8s %8s %6d %7s %6s %3d%%  %3d%%/%3d%%/%3d%%  %s", g.name:sub(1, 26), g.runs, k(g.cost),
      k(g.cost / g.runs), math.floor(g.requests / g.runs + 0.5), k(g.first / g.runs), k(g.peak), pct(g.sub, g.cost),
      pct(g.read, g.cost), pct(g.write, g.cost), pct(g.out, g.cost), models(g.models))
  end
  table.sort(runs, function(a, b) return a.cost > b.cost end)
  line("\nMost costly runs:")
  line("%-16s %-26s %-22s %8s %6s %6s %4s", "when", "skill", "worktree", "cost", "reqs", "peak", "sub")
  for n = 1, math.min(top, #runs) do
    local r = runs[n]
    line("%-16s %-26s %-22s %8s %6d %6s %3d%%", r.ts:sub(1, 16):gsub("T", " "), name_of(r):sub(1, 26),
      r.where:sub(1, 22), k(r.cost), r.requests, k(r.peak), pct(r.sub, r.cost))
  end
  io.stdout:write(table.concat(out, "\n"), "\n")
end

return M
