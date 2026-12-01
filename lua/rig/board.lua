-- `rig dash`: the worktree sessions on the rig.dash board. Each one shows
-- whose turn it is (yours to approve a plan, review code, or answer Claude;
-- the agent's while it plans or builds), its plan stage, and its PR, and keys
-- run rig commands and skills or open a code review on the selected one.
local cli = require("mux.cli")
local files = require("rig.files")
local claude = require("rig.dash.claude")
local actions = require("rig.actions")
local ago = require("rig.dash").ago
local M = {}

-- The board's sections, each with its step columns, in pipeline order.
local groups = {
  { id = "ticket", title = "TICKETS", steps = { "plan", "build", "self", "push", "you", "tests", "verify", "ready" } },
  { id = "review", title = "REVIEWS", steps = { "plan", "walk", "tests", "verify", "you" } },
  { id = "other", title = "OTHER" },
}

local function ticket_file(dir, name) return files.path(dir, name) end

local function warn(msg) vim.notify(msg, vim.log.levels.WARN) end

local function read(file)
  local f = io.open(file)
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  return text
end

-- The Status, PR, Self-review and Comments lines, first heading, and last
-- Revision heading of the worktree's plan, and when it last changed.
local function read_plan(dir)
  local file = ticket_file(dir, "plan.md")
  local text = read(file)
  if not text then return {} end
  text = "\n" .. text
  local stat = vim.uv.fs_stat(file)
  local revision
  for r in text:gmatch("\n## (Revision %d+[^\n]*)") do revision = r end
  return {
    file = file,
    status = text:match("\nStatus: ([^\n]*)"),
    pr = text:match("\nPR: (https://%S+)"),
    heading = text:match("\n# ([^\n]+)"),
    self_review = text:match("\nSelf%-review: done %(at (%x+)%)"),
    comments = text:match("\nComments: (%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ)"),
    revision = revision,
    time = stat and stat.mtime.sec,
  }
end

-- Seconds since the epoch for a GitHub timestamp (2026-11-10T12:34:56Z).
local function from_iso(s)
  local y, mo, d, h, mi, sec = (s or ""):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)Z")
  if not y then return nil end
  local t = os.time({ year = y, month = mo, day = d, hour = h, min = mi, sec = sec })
  -- os.time reads the table as local time.
  return t + (os.time() - os.time(os.date("!*t")))
end

-- PR details from GitHub, fetched in the background at most every 5 minutes
-- per PR: its number, title, author, state, newest commit, draft state, review
-- decision, and the newest review or comment by someone other than you. The
-- last good fetch is saved in .rig/pr.json and read when the board opens, so
-- the first draw puts the worktree where it was instead of moving it once
-- GitHub answers.
local prs, logins = {}, {}

local function pr_info(url, dir, dash)
  local cached = prs[url]
  if not cached then
    local ok, saved = pcall(vim.json.decode, read(ticket_file(dir, "pr.json")) or "")
    if ok and type(saved) == "table" and saved.url == url and type(saved.info) == "table" then
      cached = saved.info
      prs[url] = cached
    end
  end
  if cached and (cached.pending or os.time() - cached.at < 300) then return cached end
  prs[url] = vim.tbl_extend("force", cached or {}, { pending = true, at = os.time() })
  local host = url:match("^https://([^/]+)/")
  local function fetch(me)
    vim.system({ "gh", "pr", "view", url, "--json", "number,title,author,state,headRefOid,headRefName,isDraft,reviewDecision,reviews,comments" }, { text = true }, function(r)
      vim.schedule(function()
        local info = { at = os.time() }
        local ok, pr = pcall(vim.json.decode, r.code == 0 and r.stdout or "")
        ok = ok and type(pr) == "table"
        if ok then
          info.number, info.draft, info.decision = pr.number, pr.isDraft, pr.reviewDecision
          info.title, info.state, info.head, info.branch = pr.title, pr.state, pr.headRefOid, pr.headRefName
          info.author = type(pr.author) == "table" and pr.author.login or nil
          local function consider(time, author)
            local login = type(author) == "table" and author.login or nil
            -- Without your login, nothing can count as someone else's.
            if not me or not login or login == me or login:match("%[bot%]$") then return end
            local t = from_iso(time)
            if t and t > (info.teammate or 0) then info.teammate = t end
          end
          for _, x in ipairs(pr.reviews or {}) do
            consider(x.submittedAt, x.author)
          end
          for _, x in ipairs(pr.comments or {}) do
            consider(x.createdAt, x.author)
          end
          pcall(files.write, dir, "pr.json", vim.json.encode({ url = url, info = info }) .. "\n")
        else
          -- A failed fetch keeps the last details, so the worktree doesn't
          -- jump sections while GitHub is unreachable.
          info = vim.tbl_extend("force", cached or {}, info)
        end
        prs[url] = info
        dash.refresh()
      end)
    end)
  end
  if logins[host] then
    fetch(logins[host])
  else
    vim.system({ "gh", "api", "--hostname", host, "user", "-q", ".login" }, { text = true }, function(r)
      logins[host] = r.code == 0 and vim.trim(r.stdout) or nil
      fetch(logins[host])
    end)
  end
  return prs[url]
end

-- What a verify result for commit `head` adds to the reason: ", verified" or
-- ", verify failed". Nothing when there is none for that commit.
local function verified(t, head)
  local v = t.verify
  if not (v and v.at and head and head:sub(1, #v.at) == v.at) then return "" end
  return ({ passed = ", verified", failed = ", verify failed" })[v.state] or ""
end

local function verifying(t) return t.verify and t.verify.state == "running" end

local same_commit = actions.same_commit

-- Whose turn it is, a few words on why, and since when. Once the PR is open
-- the steps are: review code (or test, when the kit covers HEAD), build tests
-- (when the repo has a test skill), mark ready, then the teammates' review.
local function turn(t)
  local s, a = t.plan.status, t.agent
  local tests = t.tests or {}
  local building_tests = tests.state == "building"
  if a and a.state == "waiting" then return "you", a.message or "asking", a.time end
  if a and a.state == "working" then
    return "agent", building_tests and "building tests" or verifying(t) and "verifying" or s or "working", a.time
  end
  if s == "planning" then return "you", "plan ready", t.plan.time end
  if s == "revise" then return "agent", "revising plan", t.plan.time end
  if s == "approved" or s == "review" or (s or ""):match("^building") then
    -- Claude stops on its own only between stages, so a stop here needs a look.
    return "you", (t.running and "stopped: " or "session down: ") .. s, a and a.time or t.plan.time
  end
  if s == "pr-open" then
    if building_tests or verifying(t) then
      -- Without the Claude hook there is no agent state, so it counts as
      -- working until the session goes down or the hook says Claude stopped.
      if not t.running or (a and a.state == "idle") then
        if building_tests then return "you", "tests stopped", tests.time end
        return "you", "verify stopped", t.verify.time
      end
      if building_tests then return "agent", "building tests", tests.time end
      return "agent", "verifying", t.verify.time
    end
    -- rig never pushes a merge to a PR out of draft, so it waits on you.
    if t.merge and t.unpushed > 0 then return "you", "push the merge", t.commit_time end
    local tested = same_commit(t.head, tests.at)
    if t.head and t.head ~= t.reviewed then
      return "you", (tested and "test" or "review code") .. verified(t, t.head), t.commit_time
    end
    if t.pr and t.pr.teammate and t.pr.teammate > (from_iso(t.plan.comments) or t.commit_time or 0) then
      return "you", "new comments", t.pr.teammate
    end
    if t.pr and t.pr.draft then
      if t.skills and t.skills.test and not tested then return "you", "build tests", t.reviewed_time end
      return "you", "mark ready" .. verified(t, t.head), t.reviewed_time
    end
    if t.pr and t.pr.decision == "APPROVED" then return nil, "approved", nil end
    return nil, "in review", nil
  end
  return nil, t.running and "no plan" or "stopped", nil
end

local read_review_plan = actions.review_plan

-- The same for a worktree reviewing someone else's PR (rig review). A review
-- goes: to review (p), writing plan, read plan (p, then r to walk the code),
-- building tests (t), test, then you submit and it waits on the author until
-- new commits or comments, which u brings into the plan as its next round. The reason names the step, so it says what to do.
local function review_turn(t)
  local info, a, plan = t.pr or {}, t.agent, t.review_plan
  if info.state and info.state ~= "OPEN" then return nil, info.state:lower(), nil end
  if a and a.state == "waiting" then return "you", a.message or "asking", a.time end
  local busy = plan and (plan.status == "drafting" or plan.status == "ask")
  local building = plan and plan.tests == "building"
  local doing = busy and (plan.status == "ask" and "answering" or "writing plan")
    or building and "building tests" or verifying(t) and "verifying" or "writing plan"
  if a and a.state == "working" then return "agent", doing, a.time end
  if busy or building or verifying(t) then
    -- Without the Claude hook there is no agent state, so drafting counts as
    -- working until the session goes down or the hook says Claude stopped.
    if not t.running or (a and a.state == "idle") then
      if busy then return "you", "plan stopped: " .. plan.status, plan.time end
      if building then return "you", "tests stopped", plan.tests_time end
      return "you", "verify stopped", t.verify.time
    end
    return "agent", doing, busy and plan.time or building and plan.tests_time or t.verify.time
  end
  -- Comments newer than the plan's last round, or than your mark for a plan
  -- that doesn't record them.
  local seen = plan and plan.comments and from_iso(plan.comments) or t.reviewed_time or 0
  if plan and plan.status == "ready" and info.teammate and info.teammate > seen then
    return "you", "new replies", info.teammate
  end
  local head = info.head or t.head
  if t.reviewed == "" or not same_commit(head, t.reviewed) then
    if plan and plan.status == "ready" and same_commit(head, plan.at) then
      if same_commit(head, plan.tests_at) then return "you", "test" .. verified(t, head), plan.tests_time end
      return "you", "read plan", plan.time
    end
    if t.reviewed == "" then return "you", "to review", t.created end
    return "you", "new commits", nil
  end
  return nil, "waiting on author", nil
end

-- A step of a worktree's pipeline: { name, state, at, note }. state is "done",
-- "agent" (the agent is on it), "you", "fail", "old" (done, but at a commit
-- older than HEAD), or "todo". at is the commit it covers, when it records one.
local function piece(name, head, at, missing)
  if at and same_commit(head, at) then return { name = name, state = "done", at = at } end
  if at then return { name = name, state = "old", at = at, note = missing } end
  return { name = name, state = "todo", note = missing }
end

local function verify_step(item, head)
  local v = item.verify
  if not v then return { name = "verify", state = "todo", note = "not run" } end
  if v.state == "running" then return { name = "verify", state = "agent", note = "running" } end
  if v.at and same_commit(head, v.at) then
    return { name = "verify", state = v.state == "passed" and "done" or "fail", at = v.at, note = v.state }
  end
  return { name = "verify", state = "old", at = v.at, failed = v.state == "failed", note = (v.state or "?") .. " on an older commit" }
end

-- Your own ticket's steps, in the order it goes through them.
local function ticket_steps(item)
  local s, plan, head, info = item.stage or "", item.plan or {}, item.head, item.pr_info or {}
  local steps = {}
  local function add(step) table.insert(steps, step) end
  if s == "planning" then
    add({ name = "plan", state = "you", note = "ready to approve" })
  elseif s == "revise" then
    add({ name = "plan", state = "agent", note = "revising" })
  elseif s == "" then
    add({ name = "plan", state = item.agent == "working" and "agent" or "todo", note = "none yet" })
  else
    add({ name = "plan", state = "done", note = "approved" })
  end
  if s == "approved" or s:match("^building") then
    add({ name = "build", state = "agent", note = s == "approved" and "starting" or (s:gsub("^building ?", "")) })
  elseif s == "review" or s == "pr-open" or item.pr then
    add({ name = "build", state = "done" })
  else
    add({ name = "build", state = "todo", note = "after the plan is approved" })
  end
  if s == "review" then
    add({ name = "self", state = "agent", note = "running" })
  else
    add(piece("self", head, plan.self_review, "runs after the build"))
  end
  if not item.pr then
    add({ name = "push", state = "todo", note = "no PR yet" })
  elseif (item.unpushed or 0) > 0 then
    local n = item.unpushed
    add({ name = "push", state = "you", note = ("%s%d commit%s not on the PR"):format(item.merge and "merged; " or "", n, n == 1 and "" or "s") })
  else
    add({ name = "push", state = "done" })
  end
  add(piece("you", head, item.reviewed ~= "" and item.reviewed or nil, "r reviews, m marks"))
  local tests = item.tests or {}
  if tests.state == "building" then
    add({ name = "tests", state = "agent", note = "building" })
  else
    add(piece("tests", head, tests.at, "t builds them"))
  end
  add(verify_step(item, head))
  if not info.number then
    add({ name = "ready", state = "todo", note = "no PR yet" })
  elseif info.draft then
    add({ name = "ready", state = "todo", note = "draft; y marks it ready" })
  else
    add({ name = "ready", state = "done", note = "out of draft" })
  end
  return steps
end

-- A teammate's PR you review, against the PR's newest commit.
local function review_steps(item)
  local rp, info = item.review_plan or {}, item.pr_info or {}
  local head = info.head or item.head
  local steps = {}
  if rp.status == "drafting" or rp.status == "ask" then
    table.insert(steps, { name = "plan", state = "agent", note = rp.status == "ask" and "answering" or "writing" })
  else
    table.insert(steps, piece("plan", head, rp.at, rp.at and "u updates it" or "p writes it"))
  end
  table.insert(steps, piece("walk", head, rp.walk_at, "comes with the plan"))
  if rp.tests == "building" then
    table.insert(steps, { name = "tests", state = "agent", note = "building" })
  else
    table.insert(steps, piece("tests", head, rp.tests_at, "t builds them"))
  end
  table.insert(steps, verify_step(item, head))
  table.insert(steps, piece("you", head, item.reviewed ~= "" and item.reviewed or nil, "r reviews, m marks"))
  return steps
end

-- What each reason in turn() and review_turn() asks of you: the key that does
-- it, the step it belongs to, why it waits on you, and who waits on it. A key
-- of "⏎" means jumping into the session.
local ticket_next = {
  ["plan ready"] = { key = "p", step = "plan", why = "The agent wrote a plan and waits for you to approve it.", unblocks = "the agent" },
  ["review code"] = { key = "r", step = "you", why = "The branch has commits you haven't reviewed. r opens the review, m marks it done." },
  test = { key = "⏎", step = "you", why = "The test kit covers HEAD. Work through test.md, then m marks the code reviewed." },
  ["push the merge"] = { key = "git push", step = "push",
    why = "rig merged the base into this ready PR and left it for you to push, since reviewers may be reading its commits.", unblocks = "reviewers" },
  ["new comments"] = { key = "u", why = "Teammates commented since the agent last read the PR. u has the agent respond.", unblocks = "teammates" },
  ["build tests"] = { key = "t", step = "tests", why = "You reviewed the code. The test kit comes next." },
  ["mark ready"] = { key = "y", step = "ready", why = "Reviewed and tested. y takes the PR out of draft.", unblocks = "reviewers" },
  ["tests stopped"] = { key = "⏎", step = "tests", why = "The agent stopped before the test kit was ready.", unblocks = "the agent" },
  ["verify stopped"] = { key = "⏎", step = "verify", why = "The agent stopped before verify finished.", unblocks = "the agent" },
}

local review_next = {
  ["to review"] = { key = "p", step = "plan", why = "No review plan yet. p has the agent write one." },
  ["read plan"] = { key = "p", step = "you", why = "The review plan covers the PR's newest commit. p opens it, r walks the code." },
  test = { key = "⏎", step = "you", why = "The test kit covers the PR's newest commit. Work through test.md." },
  ["new commits"] = { key = "u", why = "The author pushed since your last review. u starts the next round.", unblocks = "the author" },
  ["new replies"] = { key = "u", why = "The author replied since the plan's last round. u starts the next round.", unblocks = "the author" },
  ["tests stopped"] = ticket_next["tests stopped"],
  ["verify stopped"] = ticket_next["verify stopped"],
}

-- Lower ranks come first in Next up: an idle agent first, then a teammate
-- waiting on you, then the rest.
local function rank(unblocks)
  if unblocks == "the agent" then return 1 end
  if unblocks then return 2 end
  return 3
end

-- item.next: { text, key, why, unblocks }, and the matching step marked as yours.
local function next_action(item)
  local reason = item.reason or ""
  if item.turn ~= "you" then return { text = reason } end
  local bare = reason:gsub(", verif.*$", "")
  local n = (item.review and review_next or ticket_next)[bare]
  if not n and item.agent == "waiting" then
    n = { key = "⏎", why = "Claude is waiting on you" .. (item.agent_info and item.agent_info.message and ": " .. item.agent_info.message or "."), unblocks = "the agent" }
  elseif not n and (bare:match("^stopped: ") or bare:match("^session down: ")) then
    local s = item.stage or ""
    n = { key = "⏎", step = s == "review" and "self" or "build", why = "The agent stopped partway through. Jump in to see why.", unblocks = "the agent" }
  elseif not n and bare:match("^plan stopped") then
    n = { key = "p", step = "plan", why = "The review plan stopped partway. p restarts it.", unblocks = "the agent" }
  end
  n = n or { key = "⏎" }
  local key = n.key
  if bare == "build tests" and item.skills and item.skills.test and item.skills.test.key then key = item.skills.test.key end
  for _, step in ipairs(item.steps or {}) do
    if step.name == n.step then step.state = "you" end
  end
  return { text = reason, key = key, why = n.why, unblocks = n.unblocks }
end

local signature = actions.signature

-- Whether the worktree is parked (x) and nothing has changed since, which
-- ends the parking. A field missing on either side, like PR details still
-- loading, counts as unchanged. One the parked file lacks, as rig park leaves
-- the PR's, is saved the first time the board knows it, so later changes count.
local function still_parked(dir, sig)
  local file = ticket_file(dir, "parked")
  local ok, parked = pcall(vim.json.decode, read(file) or "")
  if not (ok and type(parked) == "table") then return false end
  local filled = false
  for k, v in pairs(sig) do
    if parked[k] == nil then
      parked[k], filled = v, true
    elseif v ~= parked[k] then
      os.remove(file)
      return false
    end
  end
  if filled then pcall(files.write, dir, "parked", vim.json.encode(parked) .. "\n") end
  return true
end

local function mtime(file)
  local stat = vim.uv.fs_stat(file)
  return stat and stat.mtime.sec
end

local function items(dash)
  local list = {}
  -- Every worktree's git runs at once, so a refresh waits for the slowest
  -- one instead of all of them in turn.
  local ok_cfg, sessions = pcall(require("rig.config").sessions)
  if not ok_cfg then
    warn(sessions)
    return list
  end
  -- The session this board runs in, or else the worktree nvim was opened in,
  -- so it can sit at the top.
  local here = cli.current() or vim.v.servername
  local cwd = vim.fs.normalize(vim.fn.getcwd())
  local jobs = {}
  for name, def in pairs(sessions) do
    if def.parent then
      local dir = vim.fn.expand(def.path)
      jobs[name] = {
        log = vim.system({ "git", "-C", dir, "log", "-1", "--format=%H %ct %P" }, { text = true }),
        unpushed = vim.system({ "git", "-C", dir, "rev-list", "--count", "@{upstream}..HEAD" }, { text = true }),
        branch = vim.system({ "git", "-C", dir, "symbolic-ref", "--short", "-q", "HEAD" }, { text = true }),
      }
    end
  end
  for name, def in pairs(sessions) do
    if jobs[name] then
      local dir = vim.fn.expand(def.path)
      local plan = read_plan(dir)
      local running = cli.alive(cli.sock(name))
      -- A state file outlives a session that was killed, so only a running one counts.
      local agent = running and claude.state(dir) or nil
      local log = jobs[name].log:wait().stdout or ""
      local head, commit_time, parents = log:match("^(%x+) (%d+) ?([^\n]*)")
      local branch = vim.trim(jobs[name].branch:wait().stdout or "")
      local ok, rv = pcall(vim.json.decode, read(ticket_file(dir, "review.json")) or "")
      rv = ok and type(rv) == "table" and rv or nil
      local t = {
        plan = plan,
        agent = agent,
        running = running,
        head = head,
        commit_time = tonumber(commit_time),
        -- Commits on the branch that its PR doesn't have yet, and whether
        -- HEAD is a merge (rig rebase on a PR out of draft makes one).
        unpushed = tonumber(vim.trim(jobs[name].unpushed:wait().stdout or "")) or 0,
        merge = (parents or ""):find(" ") ~= nil,
        reviewed = vim.trim(read(ticket_file(dir, "reviewed")) or ""),
        reviewed_time = mtime(ticket_file(dir, "reviewed")),
        created = rv and mtime(ticket_file(dir, "review.json")),
        review_plan = rv and read_review_plan(dir),
        verify = actions.verify(dir),
      }
      -- A review's kit is in review_plan, which also reads older review.md files.
      if not rv then t.tests = actions.tests(dir) end
      t.skills = def.skills
      local url = rv and rv.url or (plan.status == "pr-open" and plan.pr)
      t.pr = url and pr_info(url, dir, dash) or nil
      -- The PR title is kept in .rig so it shows at once, and saved again only
      -- when GitHub reports a new one. Before there is a PR, the plan's heading
      -- says what the ticket is.
      local saved = vim.trim(read(ticket_file(dir, "title")) or "")
      if saved == "" then saved = rv and rv.title or "" end
      local fresh = t.pr and t.pr.title
      -- review.json is left alone, since its time is when the review started.
      if fresh and fresh ~= saved then
        files.write(dir, "title", fresh .. "\n")
        saved = fresh
      end
      local title = saved ~= "" and saved or plan.heading
      local whose, reason, since
      if rv then
        whose, reason, since = review_turn(t)
      else
        whose, reason, since = turn(t)
      end
      local sig = signature(t)
      local parked = still_parked(dir, sig)
      if parked and whose == "you" then whose, reason = nil, "parked: " .. reason end
      local item = {
        id = name,
        name = name,
        dir = dir,
        parent = def.parent,
        skills = def.skills,
        on_stop = def.on_stop,
        running = running,
        agent = agent and agent.state,
        agent_info = agent,
        plan = plan,
        stage = plan.status,
        pr = rv and rv.url or plan.pr,
        pr_info = t.pr,
        title = title,
        review = rv,
        branch = branch,
        head = head,
        commit_time = t.commit_time,
        unpushed = t.unpushed,
        merge = t.merge,
        reviewed = t.reviewed,
        review_plan = t.review_plan,
        verify = t.verify,
        tests = t.tests,
        turn = whose,
        reason = reason,
        since = since,
        signature = sig,
        parked = parked,
        current = vim.fs.normalize(here) == vim.fs.normalize(cli.sock(name))
          or cwd == vim.fs.normalize(dir) or vim.startswith(cwd, vim.fs.normalize(dir) .. "/"),
      }
      if rv then
        item.group, item.steps = "review", review_steps(item)
      elseif plan.file or agent then
        item.group, item.steps = "ticket", ticket_steps(item)
      else
        item.group = "other"
      end
      item.next = next_action(item)
      item.rank = rank(item.next.unblocks)
      table.insert(list, item)
    end
  end
  return list
end

-- Branch, distance from the default branch, changes, and the newest commits
-- (each line "L", sha, parents, subject, tab-separated), from one shell so it
-- stays a single async job.
local git_script = [[
git status --porcelain=v2 --branch -uno
base=$(git rev-parse -q --abbrev-ref upstream/HEAD 2>/dev/null || git rev-parse -q --abbrev-ref origin/HEAD 2>/dev/null)
[ -n "$base" ] && echo "# base $base $(git rev-list --left-right --count "$base...HEAD")"
git log -n 40 --format='L%x09%H%x09%P%x09%s'
]]

-- The last git state per worktree, shown while git runs again, so a refresh
-- doesn't blank it.
local branches = {}

local glyphs = require("rig.dash").glyphs

-- A Details line: a dim label column, then the value chunks. Empty chunks drop out.
local function row(label, ...)
  local line = { { ("  %-12s"):format(label), "RigDashLabel" } }
  for _, chunk in ipairs({ ... }) do
    if chunk and chunk[1] ~= "" then table.insert(line, chunk) end
  end
  return line
end

local function heading(text) return { { text, "RigDashHeading" } } end

local decisions = {
  APPROVED = { "approved", "RigDashOk" },
  CHANGES_REQUESTED = { "changes requested", "RigDashBad" },
  REVIEW_REQUIRED = { "needs review", "RigDashDim" },
}

local agent_hl = { working = "RigDashAge", waiting = "RigDashHeading", idle = "RigDashDim" }

-- How a step shows as a pin on the commit it covers. A step at an older
-- commit shows what it was there: failed, or done.
local function pin(step)
  if step.state == "old" then
    return step.failed and { "✕", "RigDashBad" } or { "○", "RigDashDim" }
  end
  return glyphs[step.state] or glyphs.todo
end

-- The commits since the oldest one a step covers, newest first, each with
-- the steps that cover it. Commits without steps collapse to a count past the
-- first five. `log` is the parsed git log, `head` the commit the steps are
-- measured against (the PR's newest push in a review).
local function rail(item, log, head)
  local out = {}
  local steps = item.steps or {}
  local pins, placed = {}, {}
  for i, c in ipairs(log) do
    for _, s in ipairs(steps) do
      if not placed[s] and s.at and same_commit(c.sha, s.at) then
        pins[i] = pins[i] or {}
        table.insert(pins[i], s)
        placed[s] = i
      end
    end
  end
  -- Steps the agent is on have no commit yet, so they sit at HEAD.
  local top = {}
  for _, s in ipairs(steps) do
    if s.state == "agent" or (s.state == "you" and not s.at) then table.insert(top, s) end
  end
  local deepest = 1
  for i in pairs(pins) do
    deepest = math.max(deepest, i)
  end
  local function pin_chunks(line, list)
    for _, s in ipairs(list) do
      local g = pin(s)
      table.insert(line, { "  " .. g[1] .. " ", g[2] })
      table.insert(line, { s.name, s.state == "old" and "RigDashDim" or "Normal" })
    end
  end
  if head and log[1] and not same_commit(log[1].sha, head) and not same_commit(head, log[1].sha) then
    local line = { { "  ◌ ", "RigDashChanged" }, { head:sub(1, 7), "RigDashNumber" }, { "  the PR's newest push, not here yet; u brings it in", "RigDashDim" } }
    pin_chunks(line, top)
    table.insert(out, line)
    top = {}
  end
  local hidden = 0
  for i = 1, math.max(deepest, math.min(#log, 3)) do
    local c = log[i]
    if i <= 5 or pins[i] or i == deepest then
      if hidden > 0 then
        table.insert(out, { { ("  ┆ %d more"):format(hidden), "RigDashDim" } })
        hidden = 0
      end
      local mark = i == 1 and "@" or c.merge and "◇" or "│"
      local line = {
        { "  " .. mark .. " ", i == 1 and "RigDashActive" or "RigDashBorder" },
        { c.sha:sub(1, 7), i == 1 and "RigDashNumber" or "RigDashDim" },
        { "  " .. vim.fn.strcharpart(c.subject, 0, 50), i == 1 and "Normal" or "RigDashDim" },
      }
      if i == 1 then
        table.insert(line, { "  HEAD", "RigDashActive" })
        pin_chunks(line, top)
      end
      pin_chunks(line, pins[i] or {})
      table.insert(out, line)
    else
      hidden = hidden + 1
    end
  end
  -- Steps at commits past the log's reach still say where they are.
  for _, s in ipairs(steps) do
    if s.at and not placed[s] then
      local line = { { "  ┆ ", "RigDashBorder" }, { s.at:sub(1, 7), "RigDashDim" }, { "  older than the last " .. #log .. " commits", "RigDashDim" } }
      pin_chunks(line, { s })
      table.insert(out, line)
    end
  end
  return out, placed
end

-- Each step as it stands at HEAD, with how far behind an older one is.
local function coverage(item, placed)
  local out = {}
  for _, s in ipairs(item.steps or {}) do
    local g = glyphs[s.state] or glyphs.todo
    local note = s.note or ""
    if s.state == "done" and s.at then note = "at " .. s.at:sub(1, 7) .. (s.note and s.note ~= "passed" and "; " .. s.note or "") end
    if s.state == "old" then
      local behind = placed[s] and placed[s] - 1
      note = ("at %s%s%s"):format(s.at:sub(1, 7), behind and (", %d commit%s behind"):format(behind, behind == 1 and "" or "s") or "",
        s.note and "; " .. s.note or "")
    end
    table.insert(out, { { "  " .. g[1] .. " ", g[2] }, { ("%-8s"):format(s.name), "Normal" }, { "  " .. note, s.state == "fail" and "RigDashBad" or "RigDashDim" } })
  end
  return out
end

local function details(item, done)
  local function lines(git)
    local info = item.pr_info
    local out = {
      { { item.name, "RigDashHeading" }, { "  " .. item.parent, "RigDashDim" }, { "  " .. vim.fn.fnamemodify(item.dir, ":~"), "RigDashDim" } },
    }
    local pr_line = {}
    if info and info.number then
      table.insert(pr_line, { "#" .. info.number, "RigDashNumber" })
      if info.author and item.review then table.insert(pr_line, { " by " .. info.author, "RigDashDim" }) end
      if info.draft then table.insert(pr_line, { " draft", "RigDashDim" }) end
      if info.decision and info.decision ~= "" then
        local d = decisions[info.decision] or { info.decision:lower():gsub("_", " "), "Normal" }
        table.insert(pr_line, { "  " .. d[1], d[2] })
      end
      table.insert(pr_line, { "  " })
    end
    if item.title then table.insert(pr_line, { item.title, "Normal" }) end
    if #pr_line > 0 then table.insert(out, pr_line) end
    if git then
      local g = { { git.head, "RigDashOk" } }
      if git.base then
        vim.list_extend(g, {
          { "  ↑" .. git.ahead, git.ahead == "0" and "RigDashDim" or "RigDashOk" },
          { " ↓" .. git.behind, git.behind == "0" and "RigDashDim" or "RigDashBad" },
          { " " .. git.base, "RigDashDim" },
        })
      end
      table.insert(g, { "  " .. (git.changed == 0 and "clean" or git.changed .. " files changed"), git.changed == 0 and "RigDashDim" or "RigDashChanged" })
      table.insert(out, g)
    else
      table.insert(out, { { item.branch ~= "" and item.branch or "…", "RigDashOk" } })
    end

    local whose = ({ you = { "◆ your turn", "RigDashYou" }, agent = { "◐ agent's turn", "RigDashAge" } })[item.turn]
      or { "nobody's turn", "RigDashDim" }
    local status = { whose, { "  " .. (item.reason or ""), "Normal" } }
    if item.since then table.insert(status, { "  " .. ago(item.since), "RigDashAge" }) end
    local a = item.agent_info
    if not item.running then
      table.insert(status, { "   Claude: session not running", "RigDashDim" })
    elseif a then
      table.insert(status, { "   Claude: ", "RigDashDim" })
      table.insert(status, { a.state, agent_hl[a.state] or "Normal" })
      table.insert(status, { " " .. ago(a.time), "RigDashDim" })
    end
    table.insert(out, "")
    table.insert(out, status)
    if a and a.message and item.running then table.insert(out, row("says", { a.message, "Normal" })) end
    local why = item.next and item.next.why
    if why then table.insert(out, { { "  " .. why, "RigDashDim" } }) end

    if item.steps then
      local head = item.review and info and info.head or item.head
      table.insert(out, "")
      table.insert(out, heading("Commits"))
      local placed = {}
      if git and git.log and #git.log > 0 then
        local r
        r, placed = rail(item, git.log, head)
        vim.list_extend(out, r)
      else
        table.insert(out, { { "  …", "RigDashDim" } })
      end
      table.insert(out, "")
      table.insert(out, heading("At HEAD" .. (head and " " .. head:sub(1, 7) or "")))
      vim.list_extend(out, coverage(item, placed))
      if info and info.teammate and info.teammate > (from_iso(item.review and (item.review_plan or {}).comments or (item.plan or {}).comments) or item.commit_time or 0) then
        table.insert(out, { { "  ◆ ", "RigDashYou" }, { "comments", "Normal" }, { "  new; u brings them in", "RigDashDim" } })
      end
    end
    if item.pr then
      table.insert(out, "")
      table.insert(out, { { item.pr, "RigDashDim" } })
    end
    return out
  end
  done(lines(branches[item.id]))
  vim.system({ "sh", "-c", git_script }, { cwd = item.dir, text = true }, function(r)
    local git = { head = "?", changed = 0, log = {} }
    for line in (r.stdout or ""):gmatch("[^\n]+") do
      local h = line:match("^# branch%.head (.+)")
      local b, behind, ahead = line:match("^# base (%S+) (%d+)%s+(%d+)")
      local sha, parents, subject = line:match("^L\t(%x+)\t([^\t]*)\t(.*)")
      if sha then
        table.insert(git.log, { sha = sha, merge = parents:find(" ") ~= nil, subject = subject })
      elseif h then
        git.head = h
      elseif b then
        git.base, git.ahead, git.behind = b, ahead, behind
      elseif not line:match("^#") then
        git.changed = git.changed + 1
      end
    end
    branches[item.id] = git
    done(lines(git))
  end)
end

-- Runs rig with `args` in the background and shows what it says. Until it
-- ends, opts.item's row (or the title, without one) shows a spinner and
-- opts.label. opts.cwd is the folder to run in, and opts.on_done runs once it
-- succeeds.
local function rig(dash, args, opts)
  opts = opts or {}
  local done = dash.busy(opts.item and opts.item.id, opts.label or "rig " .. args[1])
  vim.system(vim.list_extend({ require("rig.paths").bin() }, args), { text = true, cwd = opts.cwd }, function(r)
    vim.schedule(function()
      done()
      local msg = vim.trim((r.stderr or "") .. (r.stdout or ""))
      vim.notify(msg ~= "" and msg or "rig " .. args[1] .. " done", r.code == 0 and vim.log.levels.INFO or vim.log.levels.ERROR)
      dash.refresh()
      if r.code == 0 and opts.on_done then opts.on_done() end
    end)
  end)
end

-- The selected worktree's repo folder, so new worktrees go in the same repo.
local function repo_dir(item)
  local def = item and require("rig.config").sessions()[item.parent]
  return def and vim.fn.expand(def.path) or nil
end

-- Whether the board runs in a session's float (rig dash --float), where plans and
-- reviews open in the session's plan or review tab instead of in this nvim.
local float = false

-- In the float: opens through `open` (file_tab or review_tab in
-- lua/rig/open.lua), which hides the float and moves this window to the
-- worktree's session. Returns false outside the float.
local function open_in(open, ...)
  if not float then return false end
  local inside, err = open(...)
  if err then warn(err) end
  return inside
end

local function open_file(item, file)
  if open_in(require("rig.open").file_tab, item.name, file) then return end
  vim.cmd.tabedit(vim.fn.fnameescape(file))
end

-- What actions (lua/rig/actions.lua) do through on the board, for `item`:
-- problems show as warnings, files and the code review open in the session's
-- plan or review tab from the float, else in this nvim, and rig commands run in the background with a
-- spinner on the item's row.
local function board_ui(item, dash)
  return {
    fail = warn,
    warn = warn,
    ok = function() dash.refresh() end,
    busy = function(label)
      local done = dash.busy(item.id, label)
      -- What follows blocks, so draw the spinner's first frame before it starts.
      vim.cmd.redraw()
      return done
    end,
    confirm = function(msg) return vim.fn.confirm(msg, "&Yes\n&No", 2) == 1 end,
    pr_changed = function(url) if prs[url] then prs[url].at = 0 end end,
    open_file = function(file) open_file(item, file) end,
    open_review = function(opts)
      if open_in(require("rig.open").review_tab, opts) then return end
      require("rig.open").review(opts, {
        refresh = dash.refresh,
        revise = function() rig(dash, { "revise", item.name }, { item = item, label = "sending your review to the agent" }) end,
      })
    end,
    skill = function(name, label) rig(dash, { name, item.name }, { item = item, label = label }) end,
    rig = function(args, label) rig(dash, args, { item = item, label = label }) end,
  }
end

-- An action that makes a worktree: asks for its argument, then runs it in the
-- background from the selected worktree's repo, so the new one goes there too.
-- rig review with a PR URL then opens the code review, as from a terminal.
local function start(action)
  return function(item, dash)
    vim.ui.input({ prompt = action.prompt }, function(text)
      if not (text and vim.trim(text) ~= "") then return end
      local args = vim.split(vim.trim(text), "%s+")
      local cwd = repo_dir(item)
      rig(dash, { action.verb, unpack(args) }, {
        cwd = cwd,
        label = "rig " .. action.verb .. " " .. text,
        on_done = action.verb == "review" and function()
          local name = require("rig.worktree").reviewing(args[1])
          if name then
            local t = actions.target(name)
            actions.command("review").run(t, board_ui(t, dash))
          end
        end or nil,
      })
    end)
  end
end

local keys = {
  { "<CR>", function(item)
    if not item then return end
    local current = cli.current()
    if not current then return warn("rig dash: not in a mux session") end
    -- The float stays behind in this session, hidden.
    if float then cli.call(current, "return require('mux.session').hide_overlay()") end
    local ok, err = cli.switch(current, item.name)
    if not ok then warn(err) end
  end, desc = "jump to session" },
}
for _, a in ipairs(actions.list) do
  if a.prompt then
    table.insert(keys, { a.key, start(a), desc = a.desc })
  else
    table.insert(keys, { a.key, function(item, dash)
      if item then a.run(item, board_ui(item, dash)) end
    end, desc = a.desc })
  end
end

-- Keys for the skills in the config that name one, each running that skill on
-- the selected worktree when its repo has it. A skill that takes a PR URL asks
-- for one first.
local function skill_keys()
  local found = {}
  for _, def in pairs(require("rig.config").sessions()) do
    for name, s in pairs(def.skills) do
      if s.key and not found[s.key] then found[s.key] = { name = name, desc = s.desc, url = s.url } end
    end
  end
  local list = {}
  for key, k in pairs(found) do
    table.insert(list, { key, function(item, dash)
      if not item then return end
      local name
      for n, s in pairs(item.skills) do
        if s.key == key then name = n end
      end
      if not name then return warn(item.name .. " has no skill on " .. key .. " in the rig config") end
      local function go(url)
        rig(dash, { name, item.name, url }, { item = item, label = "starting rig " .. name })
      end
      if not item.skills[name].url then return go() end
      vim.ui.input({ prompt = "PR URL (blank for the worktree's own): " }, function(url)
        if url then go(url ~= "" and url or nil) end
      end)
    end, desc = k.desc or ("rig " .. k.name) })
  end
  table.sort(list, function(a, b) return a[1] < b[1] end)
  return list
end

-- opts.float: it runs in a session's float (rig dash --float).
function M.open(opts)
  float = opts and opts.float or false
  -- rig dash runs in an nvim of its own, where a tabline from your config
  -- would only show the dashboard's buffer.
  if vim.g.rig_dash == 1 then vim.o.showtabline = 0 end
  local all = vim.list_extend(vim.list_extend({}, keys), skill_keys())
  require("rig.dash").open({
    groups = groups, items = items, details = details, keys = all,
    -- The float opens on what to do next; Tab shows the whole board.
    view = float and "next" or "board",
  })
end

return M
