-- `rig dash`: the worktree sessions on the rig.dash board. Each one shows
-- whose turn it is (yours to approve a plan, review code, or answer Claude;
-- the agent's while it plans or builds), its plan stage, and its PR, and keys
-- run rig commands and skills or open a code review on the selected one.
local cli = require("mux.cli")
local files = require("rig.files")
local claude = require("rig.dash.claude")
local actions = require("rig.actions")
local ago = require("rig.dash").ago
local watch = require("rig.watch")
local M = {}

-- The board's sections, each with its step columns in pipeline order, and the
-- workflow's phases over them: a name, its highlight, and how many columns it
-- spans. A column's label is short because its phase heads it.
local groups = {
  { id = "ticket", title = "TICKETS", steps = { "plan", "build", "agent", "push", "you", "kit", "agent", "ready" },
    phases = { { "Plan", "RigPhasePlan", 1 }, { "Build", "RigPhaseBuild", 1 }, { "Review", "RigPhaseReview", 3 },
      { "Verify", "RigPhaseVerify", 2 }, { "Ready", "RigPhaseReady", 1 } } },
  { id = "review", title = "REVIEWS", steps = { "plan", "walk", "kit", "agent", "verdict" },
    phases = { { "Review", "RigPhaseReview", 2 }, { "Verify", "RigPhaseVerify", 2 }, { "Verdict", "RigPhaseReady", 1 } } },
  { id = "other", title = "OTHER" },
}

-- The phase of each step of group `id`, by step index: { name, highlight }.
local function step_phases(id)
  local out = {}
  for _, g in ipairs(groups) do
    if g.id == id then
      for _, p in ipairs(g.phases or {}) do
        for _ = 1, p[3] do
          table.insert(out, p)
        end
      end
    end
  end
  return out
end

local function ticket_file(dir, name) return files.path(dir, name) end

local function warn(msg) vim.notify(msg, vim.log.levels.WARN) end

-- Runs fn now, or after the one already running returns. Waiting on a
-- process (such as files.write's git) runs other callbacks, so an update that
-- lands during that wait would otherwise run inside it, and a steady stream
-- of updates nests until Lua runs out of stack.
local queue, draining = {}, false
local function serial(fn)
  table.insert(queue, fn)
  if draining then return end
  draining = true
  while #queue > 0 do
    local ok, err = pcall(table.remove(queue, 1))
    if not ok then warn("rig dash: " .. tostring(err)) end
  end
  draining = false
end

local function read(file)
  local f = io.open(file)
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  return text
end

-- The Status and PR lines and first heading of the worktree's plan, when it
-- last changed, and the Agent review and Comments lines. Those two live in
-- agent.md so the plan holds only what the user reads; plans written before
-- agent.md keep them in the plan.
local function read_plan(dir)
  local file = ticket_file(dir, "plan.md")
  local text = read(file)
  if not text then return {} end
  text = "\n" .. text
  local agent = read(ticket_file(dir, "agent.md"))
  local meta = agent and "\n" .. agent or text
  local stat = vim.uv.fs_stat(file)
  return {
    file = file,
    status = files.status(text:match("\nStatus: ([^\n]*)")),
    pr = text:match("\nPR: (https://%S+)"),
    heading = text:match("\n# ([^\n]+)"),
    -- Self-review is the line's name in agent.md files written before the rename.
    agent_review = meta:match("\nAgent review: done %(at (%x+)%)") or meta:match("\nSelf%-review: done %(at (%x+)%)"),
    comments = meta:match("\nComments: (%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ)"),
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
-- GitHub answers. landed() runs when a fetch comes back.
local prs, logins = {}, {}

local function pr_info(url, dir, landed)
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
      vim.schedule(function() serial(function()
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
        landed()
      end) end)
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

-- What the agent checks' result for commit `head` adds to the reason:
-- ", checks passed", ", failed checks accepted" or ", checks failed". Nothing when there is none for
-- that commit.
local function verified(t, head)
  local v = t.verify
  if not (v and v.at and head and head:sub(1, #v.at) == v.at) then return "" end
  if v.accepted then return ", failed checks accepted" end
  return ({ passed = ", checks passed", failed = ", checks failed" })[v.state] or ""
end

local function verifying(t) return t.verify and t.verify.state == "running" end

local same_commit = actions.same_commit

-- Whose turn it is, a few words on why, and since when. Once the PR is open
-- the steps are: review code (or check the kit, when it covers HEAD), build the test kit
-- (when the repo has a test skill), mark ready, then the teammates' review.
local function turn(t)
  local s, a = t.plan.status, t.agent
  local tests = t.tests or {}
  local building_tests = tests.state == "building"
  if a and a.state == "waiting" then return "you", a.message or "asking", a.time end
  if a and a.state == "working" then
    return "agent", building_tests and "building the test kit" or verifying(t) and "agent checking" or s or "working", a.time
  end
  if s == "planning" then return "you", "plan ready", t.plan.time end
  if s == "rework" then return "agent", "reworking plan", t.plan.time end
  if s == "approved" or s == "agent-review" or (s or ""):match("^building") then
    -- Claude stops on its own only between stages, so a stop here needs a look.
    return "you", (t.running and "stopped: " or "session down: ") .. s, a and a.time or t.plan.time
  end
  if s == "pr-open" then
    if building_tests or verifying(t) then
      -- Without the Claude hook there is no agent state, so it counts as
      -- working until the session goes down or the hook says Claude stopped.
      if not t.running or (a and a.state == "idle") then
        if building_tests then return "you", "test kit stopped", tests.time end
        return "you", "agent checks stopped", t.verify.time
      end
      if building_tests then return "agent", "building the test kit", tests.time end
      return "agent", "agent checking", t.verify.time
    end
    -- rig never pushes a merge to a PR out of draft, so it waits on you.
    if t.merge and t.unpushed > 0 then return "you", "push the merge", t.commit_time end
    local tested = same_commit(t.head, tests.at)
    if t.head and t.head ~= t.reviewed then
      return "you", (tested and "check the kit" or "review code") .. verified(t, t.head), t.commit_time
    end
    if t.pr and t.pr.teammate and t.pr.teammate > (from_iso(t.plan.comments) or t.commit_time or 0) then
      return "you", "new comments", t.pr.teammate
    end
    if t.pr and t.pr.draft then
      if t.skills and t.skills.test and not tested then return "you", "build the test kit", t.reviewed_time end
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
-- building the test kit (t), check the kit, then you submit and it waits on the author until
-- new commits or comments, which u brings into the plan as its next round. The reason names the step, so it says what to do.
local function review_turn(t)
  local info, a, plan = t.pr or {}, t.agent, t.review_plan
  if info.state and info.state ~= "OPEN" then return nil, info.state:lower(), nil end
  if a and a.state == "waiting" then return "you", a.message or "asking", a.time end
  local busy = plan and (plan.status == "drafting" or plan.status == "ask")
  local building = plan and plan.tests == "building"
  local doing = busy and (plan.status == "ask" and "answering" or "writing plan")
    or building and "building the test kit" or verifying(t) and "agent checking" or "writing plan"
  if a and a.state == "working" then return "agent", doing, a.time end
  if busy or building or verifying(t) then
    -- Without the Claude hook there is no agent state, so drafting counts as
    -- working until the session goes down or the hook says Claude stopped.
    if not t.running or (a and a.state == "idle") then
      if busy then return "you", "plan stopped: " .. plan.status, plan.time end
      if building then return "you", "test kit stopped", plan.tests_time end
      return "you", "agent checks stopped", t.verify.time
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
      if same_commit(head, plan.tests_at) then return "you", "check the kit" .. verified(t, head), plan.tests_time end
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
  if not v then return { name = "agent checks", state = "todo", note = "not run" } end
  if v.state == "running" then return { name = "agent checks", state = "agent", note = "running" } end
  local note = v.accepted and "failed, you accepted it" or v.state or "?"
  if v.at and same_commit(head, v.at) then
    return { name = "agent checks", state = (v.state == "passed" or v.accepted) and "done" or "fail", at = v.at, note = note }
  end
  return { name = "agent checks", state = "old", at = v.at, failed = v.state == "failed" and not v.accepted, note = note .. " on an older commit" }
end

-- Your own ticket's steps, in the order it goes through them.
local function ticket_steps(item)
  local s, plan, head, info = item.stage or "", item.plan or {}, item.head, item.pr_info or {}
  local steps = {}
  local function add(step) table.insert(steps, step) end
  if s == "planning" then
    add({ name = "plan", state = "you", note = "ready to approve" })
  elseif s == "rework" then
    add({ name = "plan", state = "agent", note = "reworking" })
  elseif s == "" then
    add({ name = "plan", state = item.agent == "working" and "agent" or "todo", note = "none yet" })
  else
    add({ name = "plan", state = "done", note = "approved" })
  end
  if s == "approved" or s:match("^building") then
    add({ name = "build", state = "agent", note = s == "approved" and "starting" or (s:gsub("^building ?", "")) })
  elseif s == "agent-review" or s == "pr-open" or item.pr then
    add({ name = "build", state = "done" })
  else
    add({ name = "build", state = "todo", note = "after the plan is approved" })
  end
  if s == "agent-review" then
    add({ name = "agent review", state = "agent", note = "running" })
  else
    add(piece("agent review", head, plan.agent_review, "runs after the build"))
  end
  if not item.pr then
    add({ name = "push", state = "todo", note = "no PR yet" })
  elseif (item.unpushed or 0) > 0 then
    local n = item.unpushed
    add({ name = "push", state = "you", note = ("%s%d commit%s not on the PR"):format(item.merge and "merged; " or "", n, n == 1 and "" or "s") })
  else
    add({ name = "push", state = "done" })
  end
  add(piece("your review", head, item.reviewed ~= "" and item.reviewed or nil, "c c reviews, c m marks"))
  local tests = item.tests or {}
  if tests.state == "building" then
    add({ name = "test kit", state = "agent", note = "building" })
  elseif tests.state == "baseline" then
    -- A baseline shows the base, not the change, so it gets its own mark instead of done.
    add({ name = "test kit", state = "base", at = tests.baseline, note = "today's behavior only; t adds the change's checks" })
  else
    add(piece("test kit", head, tests.at, "t builds it"))
  end
  add(verify_step(item, head))
  if not info.number then
    add({ name = "ready", state = "todo", note = "no PR yet" })
  elseif info.draft then
    add({ name = "ready", state = "todo", note = "draft; g y marks it ready" })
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
    table.insert(steps, { name = "review plan", state = "agent", note = rp.status == "ask" and "answering" or "writing" })
  else
    table.insert(steps, piece("review plan", head, rp.at, rp.at and "u updates it" or "p writes it"))
  end
  table.insert(steps, piece("walk", head, rp.walk_at, "comes with the plan"))
  if rp.tests == "building" then
    table.insert(steps, { name = "test kit", state = "agent", note = "building" })
  else
    table.insert(steps, piece("test kit", head, rp.tests_at, "t builds it"))
  end
  table.insert(steps, verify_step(item, head))
  table.insert(steps, piece("your verdict", head, item.reviewed ~= "" and item.reviewed or nil, "c c reviews, c m marks"))
  return steps
end

-- What each reason in turn() and review_turn() asks of you: the key that does
-- it and its label in the key bar, the step it belongs to, and why it waits
-- on you. A key of "⏎" means jumping into the session.
local ticket_next = {
  ["plan ready"] = { key = "pp", label = "approve the plan", step = "plan", why = "The agent wrote a plan and waits for you to approve it." },
  ["review code"] = { key = "cc", label = "review the code", step = "your review", why = "The branch has commits you haven't reviewed. c c opens the review, c m marks it done." },
  ["check the kit"] = { key = "⏎", label = "work through the test kit", step = "your review", why = "The test kit covers HEAD. Work through test.md, then c m marks the code reviewed." },
  ["push the merge"] = { key = "git push", label = "in the session", step = "push",
    why = "rig merged the base into this ready PR and left it for you to push, since reviewers may be reading its commits." },
  ["new comments"] = { key = "gu", label = "answer the comments", why = "Teammates commented since the agent last read the PR. g u has the agent respond." },
  ["build the test kit"] = { key = "tk", label = "build the test kit", step = "test kit", why = "You reviewed the code. The test kit comes next." },
  ["mark ready"] = { key = "gy", label = "mark ready", step = "ready", why = "Reviewed and tested. g y takes the PR out of draft." },
  ["test kit stopped"] = { skill = "test", label = "rebuild the test kit", step = "test kit", why = "The agent stopped before the test kit was ready." },
  ["agent checks stopped"] = { skill = "verify", label = "rerun the agent checks", step = "agent checks", why = "The agent stopped before its checks finished." },
}

local review_next = {
  ["to review"] = { key = "pp", label = "write the review plan", step = "review plan", why = "No review plan yet. p p has the agent write one." },
  ["read plan"] = { key = "pp", label = "read the plan", step = "walk",
    why = "The review plan covers the PR's newest commit. p p opens it, c c walks the code, t k builds the test kit." },
  ["check the kit"] = { key = "⏎", label = "work through the test kit", step = "your verdict", why = "The test kit covers the PR's newest commit. Work through test.md." },
  ["new commits"] = { key = "gu", label = "start the next round", why = "The author pushed since your last review. g u starts the next round." },
  ["new replies"] = { key = "gu", label = "start the next round", why = "The author replied since the plan's last round. g u starts the next round." },
  ["test kit stopped"] = ticket_next["test kit stopped"],
  ["agent checks stopped"] = ticket_next["agent checks stopped"],
}

-- item.next: { text, key, label, why }, and the matching step marked as yours.
local function next_action(item)
  local reason = item.reason or ""
  if item.turn ~= "you" then return { text = reason } end
  local bare = reason:gsub(", checks %a+$", ""):gsub(", failed checks accepted$", "")
  local n = (item.review and review_next or ticket_next)[bare]
  if not n and item.agent == "waiting" then
    n = { key = "⏎", label = "answer Claude", why = "Claude is waiting on you" .. (item.agent_info and item.agent_info.message and ": " .. item.agent_info.message or ".") }
  elseif not n and (bare:match("^stopped: ") or bare:match("^session down: ")) then
    local s = item.stage or ""
    n = { key = "pc", label = "continue", step = s == "agent-review" and "agent review" or "build",
      why = "The agent stopped partway through. ⏎ shows why, p c picks it back up.", needs = "continue" }
  elseif not n and bare:match("^plan stopped") then
    n = { key = "pp", label = "restart the review plan", step = "review plan", why = "The review plan stopped partway. p p restarts it." }
  end
  n = n or { key = "⏎" }
  local skills = item.skills or {}
  local key = n.key
  if bare == "build the test kit" and skills.test and skills.test.key then key = skills.test.key end
  -- A stopped step restarts on its skill's key, or C, when the repo has that skill;
  -- without one, jumping in is all that's left.
  local stopped = n.skill or n.needs or bare:match("^plan stopped")
  if n.skill then key = skills[n.skill] and skills[n.skill].key end
  if n.needs and not skills[n.needs] then key = nil end
  if stopped and not key then key, n = "⏎", vim.tbl_extend("force", n, { label = "see why it stopped" }) end
  for _, step in ipairs(item.steps or {}) do
    if step.name == n.step then step.state = "you" end
  end
  -- Failed agent checks don't hold up the next step, but a can accept them.
  local also = reason:match(", checks failed$") and { key = "ta", label = "accept the failed checks" } or nil
  if stopped and key ~= "⏎" then also = { key = "<CR>", label = "see why" } end
  -- Before approving, the baseline skill can show today's behavior to decide with.
  local baseline = item.skills and item.skills.baseline
  if bare == "plan ready" and baseline and baseline.key and (item.tests or {}).state ~= "baseline" then
    also = { key = baseline.key, label = "see today's behavior" }
  end
  return { text = reason, key = key, label = n.label, why = n.why, also = also }
end

-- Each worktree's line from its repo's status command, by session name.
local statuses = {}

-- What the board's phase track can't show on its own, as short flags beside
-- the item's title: { text, highlight group }. Most items have none.
local function flags(item)
  local r, out = item.reason or "", {}
  local function add(text, hl) table.insert(out, { text, hl }) end
  -- A plain worktree's row already says the rest.
  if item.group == "other" then return out end
  if item.parked then
    add("parked", "RigDashDim")
    return out
  end
  if item.agent == "waiting" then
    add("Claude asks", "RigDashYou")
  elseif r:match("stopped") or r:match("^session down") then
    add("stopped", "RigDashBad")
  end
  local new = r:match("^(new %a+)")
  if new then add(new, "RigDashYou") end
  if r == "push the merge" then add("merge to push", "RigDashYou") end
  if r:match(", checks failed$") then add("checks failed", "RigDashBad") end
  -- Nobody's turn: who it waits on, which a finished track looks the same for.
  if not item.turn and (r == "approved" or r == "in review" or r == "waiting on author") then add(r, "RigDashDim") end
  return out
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

-- How many commits `at` is behind `head` on the branch's own line (a merge
-- of the base counts once) in worktree `dir`, or nil when git can't say (such
-- as a commit it doesn't have) or hasn't answered yet, in which case landed()
-- runs once it has. Kept, since neither commit changes.
local distances = {}
local function behind(dir, at, head, landed)
  if not (at and head) then return nil end
  local key = dir .. " " .. at .. " " .. head
  if distances[key] == nil then
    distances[key] = "asked"
    vim.system({ "git", "-C", dir, "rev-list", "--first-parent", "--count", at .. ".." .. head }, { text = true }, function(r)
      distances[key] = r.code == 0 and tonumber(vim.trim(r.stdout)) or false
      vim.schedule(landed)
    end)
  end
  return type(distances[key]) == "number" and distances[key] or nil
end

-- The board item for worktree `name` from what git said: log (the newest
-- commit, its time and parents), unpushed and branch. landed() runs when an
-- answer it asked for in the background comes back.
local function build(name, def, dir, git, landed)
  -- The session this board runs in, or else the worktree nvim was opened in,
  -- so it can sit at the top.
  local here = cli.current() or vim.v.servername
  local cwd = vim.fs.normalize(vim.fn.getcwd())
  local plan = read_plan(dir)
  local running = cli.alive(cli.sock(name))
  -- A state file outlives a session that was killed, so only a running one counts.
  local agent = running and claude.state(dir) or nil
  local log = git.log
  local head, commit_time, parents = log:match("^(%x+) (%d+) ?([^\n]*)")
  local branch = vim.trim(git.branch)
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
    unpushed = tonumber(vim.trim(git.unpushed)) or 0,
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
  t.pr = url and pr_info(url, dir, landed) or nil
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
    status = statuses[name],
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
  item.flags = flags(item)
  item.repo, item.fetched, item.reviewed_time = def.parent, t.pr and t.pr.at, t.reviewed_time
  if item.group == "other" then
    item.next.text = "plain worktree, " .. (running and "no plan or PR" or "session stopped")
  end
  for _, s in ipairs(item.steps or {}) do
    if s.at and (s.state == "old" or s.state == "you") then s.behind = behind(dir, s.at, rv and t.pr and t.pr.head or head, landed) end
  end
  item.tabs, item.commands = def.tabs, def.commands
  return item
end

-- What the board knows between updates: the dash, the worktree sessions by
-- name, their items, and the names whose update runs, set to "again" when
-- asked for while it runs.
local live = { sessions = {}, items = {}, updating = {} }

-- The .rig files the board reads. Others, like a gateway's log or the files
-- the board writes itself, change often and say nothing new.
local watched_files = {
  ["plan.md"] = true, ["agent.md"] = true, ["review.json"] = true, ["review.md"] = true, ["reviewed"] = true,
  ["test.md"] = true, ["walkthrough.json"] = true, ["verify.md"] = true,
  ["verify-accepted"] = true, ["parked"] = true,
}

local update

local function show()
  if live.dash then live.dash.show() end
end

-- Updates worktree `name` once its files stop changing.
local poke = watch.settle(200, function(name) update(name) end)

-- The watches of each worktree (its .rig folder and git log) and each repo
-- (its remote refs, which a push from anywhere in the repo changes).
local watches, repos = {}, {}

local function unwatch(name)
  for _, stop in pairs(watches[name] or {}) do
    stop()
  end
  watches[name] = nil
end

-- Starts the watches worktree `name` is missing, such as a .rig folder made
-- since the last update.
local function ensure_watches(name, dir)
  local w = watches[name] or {}
  watches[name] = w
  if not w.rig then
    w.rig = watch.folder(files.dir(dir), function(file)
      if watched_files[file] then poke(name) end
    end)
  end
  if w.git and w.common then return end
  local gitdir, common = watch.git_dirs(dir)
  if not gitdir then return end
  -- logs/HEAD changes on every commit, rebase, reset, and checkout.
  w.git = w.git or watch.folder(vim.fs.joinpath(gitdir, "logs"), function(file)
    if file == "HEAD" then poke(name) end
  end)
  w.common = common
  local repo = repos[common]
  if not repo then
    repo = { names = {} }
    repos[common] = repo
    repo.stop = watch.folder(vim.fs.joinpath(common, "logs", "refs", "remotes"), function()
      for n in pairs(repo.names) do
        poke(n)
      end
    end, { recursive = true })
  end
  repo.names[name] = true
end

-- Watches shared by every worktree: Claude's state files, named after the
-- worktree's folder, and mux's sockets, named after the session.
local function watch_shared()
  watch.folder(claude.dir(), function(file)
    for name, def in pairs(live.sessions) do
      if vim.fs.basename(claude.file(vim.fn.expand(def.path))) == file then poke(name) end
    end
  end)
  watch.folder(cli.dir(), function(file)
    local name = file:match("^(.+)%.sock$")
    if name and live.sessions[name] then poke(name) end
  end)
end

-- Reads worktree `name` again: its git in the background, then its files.
-- Shows the board when done, or, while the first update of every worktree
-- runs, once all of them are, so the selection starts on the current one.
function update(name)
  if live.updating[name] then
    live.updating[name] = "again"
    return
  end
  local def = live.sessions[name]
  if not def then return end
  live.updating[name] = true
  local dir = vim.fn.expand(def.path)
  local git, left = {}, 3
  local function finish()
    local again = live.updating[name] == "again"
    live.updating[name] = nil
    if live.sessions[name] == def then
      local ok, item = pcall(build, name, def, dir, git, function() update(name) end)
      if ok then live.items[name] = item else warn("rig dash: " .. tostring(item)) end
      ensure_watches(name, dir)
    end
    if live.first then
      live.first[name] = nil
      if next(live.first) == nil then live.first = nil end
    end
    if not live.first then show() end
    if again then update(name) end
  end
  local function run(key, cmd)
    vim.system(vim.list_extend({ "git", "-C", dir }, cmd), { text = true }, function(r)
      git[key] = r.stdout or ""
      left = left - 1
      if left == 0 then vim.schedule(function() serial(finish) end) end
    end)
  end
  run("log", { "log", "-1", "--format=%H %ct %P" })
  run("unpushed", { "rev-list", "--count", "@{upstream}..HEAD" })
  run("branch", { "symbolic-ref", "--short", "-q", "HEAD" })
end

-- Reads the config again, drops worktrees that went away, and updates every
-- worktree in the background.
local function update_all(dash)
  local first = not live.dash
  live.dash = dash
  local ok, sessions = pcall(require("rig.config").sessions)
  if not ok then return warn(sessions) end
  local now = {}
  for name, def in pairs(sessions) do
    if def.parent then now[name] = def end
  end
  local gone = false
  for name in pairs(live.sessions) do
    if not now[name] then
      live.items[name], gone = nil, true
      unwatch(name)
      for _, repo in pairs(repos) do
        repo.names[name] = nil
      end
    end
  end
  live.sessions = now
  if first then
    watch_shared()
    live.first = vim.tbl_map(function() return true end, now)
    if next(live.first) == nil then live.first = nil end
  end
  if gone then show() end
  for name in pairs(now) do
    update(name)
  end
end

-- Runs each repo's status command and puts each line's text on the
-- worktree it names, redrawing when one changes. A run still going when the
-- next is due is left to finish, so a slow command never piles up.
local polling = {}
local function poll()
  local by_cmd = {}
  for name, def in pairs(live.sessions) do
    if def.status then
      by_cmd[def.status] = by_cmd[def.status] or {}
      by_cmd[def.status][vim.fs.basename(vim.fs.normalize(vim.fn.expand(def.path)))] = name
    end
  end
  for cmd, names in pairs(by_cmd) do
    if not polling[cmd] then
      polling[cmd] = true
      vim.system({ "sh", "-c", cmd }, { text = true }, vim.schedule_wrap(function(r)
        polling[cmd] = nil
        local found = {}
        for line in (r.stdout or ""):gmatch("[^\n]+") do
          local folder, text = line:match("^%s*(%S+)%s+(.-)%s*$")
          if folder and names[folder] and text ~= "" then found[names[folder]] = text end
        end
        local changed = false
        for _, name in pairs(names) do
          if statuses[name] ~= found[name] then
            statuses[name], changed = found[name], true
            local item = live.items[name]
            if item then item.status = found[name] end
          end
        end
        if changed then show() end
      end))
    end
  end
end

-- The items as the last updates left them.
local function items()
  local list = {}
  for _, item in pairs(live.items) do
    table.insert(list, item)
  end
  return list
end

-- Branch, distance from the default branch, changes, and the newest commits
-- on the branch's own line, so a merged base shows as one merge commit (each
-- line "L", sha, parents, commit time, author, subject, tab-separated), from
-- one shell so it stays a single async job.
local git_script = [[
git status --porcelain=v2 --branch -uno
base=$(git rev-parse -q --abbrev-ref upstream/HEAD 2>/dev/null || git rev-parse -q --abbrev-ref origin/HEAD 2>/dev/null)
[ -n "$base" ] && echo "# base $base $(git rev-list --left-right --count "$base...HEAD")"
git log --first-parent -n 60 --format='L%x09%H%x09%P%x09%ct%x09%an%x09%s'
]]

-- The last git state per worktree, shown while git runs again, so a refresh
-- doesn't blank it.
local branches = {}

local dash_ui = require("rig.dash")
local glyphs = dash_ui.glyphs

local decisions = {
  APPROVED = { "approved", "RigDashOk" },
  CHANGES_REQUESTED = { "changes requested", "RigDashBad" },
  REVIEW_REQUIRED = { "needs review", "RigDashDim" },
}

local function short(sha) return sha and sha:sub(1, 7) or "" end

local function plural(n, word) return ("%d %s%s"):format(n, word, n == 1 and "" or "s") end

-- A step as a pin on the commit it covers. One at an older commit shows what
-- it was there: failed, or done.
local function pin(step, review)
  local name = step.name
  if step.state == "old" then
    if step.failed then return { "✕ " .. name .. " failed", "RigDashBad" } end
    return { "▢ " .. name, "RigDashDim" }
  end
  local g = glyphs[step.state] or glyphs.todo
  local note = step.state == "agent" and step.note and step.note ~= "" and " " .. step.note or ""
  if step.state == "fail" then note = " failed" end
  return { g[1] .. " " .. name .. note, g[2] }
end

-- The commit rail: the commits from the oldest one a step covers up to HEAD,
-- oldest on the left, each with its steps pinned above it. Runs of commits
-- without steps fold into one column past what fits. Returns its lines and
-- where each step landed (its index in `log`, 1 being HEAD).
local function rail(item, log, head, W, context)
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
  -- Steps the agent is on have no commit yet, so they sit at the newest one.
  local top = {}
  for _, s in ipairs(steps) do
    if (s.state == "agent" or s.state == "you") and not placed[s] then table.insert(top, s) end
  end
  local deepest = 0
  for i in pairs(pins) do
    deepest = math.max(deepest, i)
  end
  -- Without a review to measure from, a few commits give HEAD some context.
  if deepest == 0 or context then deepest = math.max(deepest, math.min(#log, 4)) end

  -- The PR's newest push, when this worktree doesn't have it yet.
  local unfetched = head and log[1] and not same_commit(log[1].sha, head) and not same_commit(head, log[1].sha)
  local maxcols = math.max(math.floor(W / 20), 2) - (unfetched and 1 or 0)
  local function columns(recent)
    local cols, run = {}, 0
    for i = deepest, 1, -1 do
      if i == 1 or i == deepest or pins[i] or i <= recent then
        if run > 0 then table.insert(cols, { more = run }) end
        run = 0
        table.insert(cols, { i = i })
      else
        run = run + 1
      end
    end
    return cols
  end
  local recent = deepest
  local cols = columns(recent)
  while #cols > maxcols and recent > 1 do
    recent = recent - 1
    cols = columns(recent)
  end
  if unfetched then table.insert(cols, { new = head }) end

  local cw = math.floor(W / #cols)
  local P = #top
  for _, c in ipairs(cols) do
    local list = c.i and vim.deepcopy(pins[c.i] or {}) or {}
    if (c.new or (c.i == 1 and not unfetched)) then vim.list_extend(list, top) end
    c.pins = list
    P = math.max(P, #list)
  end

  local out = {}
  for r = 1, P do
    local line = {}
    for _, c in ipairs(cols) do
      local list = c.pins
      local k = r - (P - #list)
      local bw = 0
      for _, s in ipairs(list) do
        bw = math.max(bw, dash_ui.width(pin(s)[1]))
      end
      bw = math.min(bw, cw - 1)
      local off = math.max(math.floor((cw - bw) / 2), 0)
      if k >= 1 then
        local p = pin(list[k])
        table.insert(line, { string.rep(" ", off) .. dash_ui.pad(vim.trim(dash_ui.fit(p[1], bw)), cw - off), p[2] })
      else
        table.insert(line, { string.rep(" ", cw) })
      end
    end
    table.insert(out, line)
  end
  table.insert(out, "")

  -- The line through the commits, a dot on each.
  local dots, shas, msg1, msg2 = {}, {}, {}, {}
  for n, c in ipairs(cols) do
    local half = math.floor((cw - 1) / 2)
    local dot, hl
    if c.new then
      dot, hl = "◌", "RigDashChanged"
    elseif c.more then
      dot, hl = "┄", "RigDashBorder"
    elseif c.i == 1 then
      dot, hl = "●", unfetched and "RigDashDim" or "RigDashAge"
    elseif pins[c.i] then
      dot, hl = "○", "RigDashDim"
    else
      dot, hl = "•", "RigDashBorder"
    end
    table.insert(dots, { n == 1 and string.rep(" ", half) or string.rep("─", half), "RigDashBorder" })
    table.insert(dots, { dot, hl })
    table.insert(dots, { n == #cols and string.rep(" ", cw - half - 1) or string.rep("─", cw - half - 1), "RigDashBorder" })
    local sha, text
    if c.new then
      sha, text = short(c.new), "the PR's newest push, not here yet; u brings it in"
    elseif c.more then
      sha, text = "", plural(c.more, "more commit")
    else
      local commit = log[c.i]
      sha, text = short(commit.sha), (c.i == 1 and "HEAD · " or "") .. commit.subject
    end
    local current = c.new or (c.i == 1 and not unfetched)
    table.insert(shas, { dash_ui.center(sha, cw), current and "RigDashBold" or "RigDashDim" })
    local lines = dash_ui.wrap(text, cw - 2)
    table.insert(msg1, { dash_ui.center(lines[1] or "", cw), "RigDashDim" })
    local second = lines[2] or ""
    if lines[3] then second = vim.trim(dash_ui.fit(second .. " " .. lines[3], cw - 2)) end
    table.insert(msg2, { dash_ui.center(second, cw), "RigDashDim" })
  end
  vim.list_extend(out, { dots, "", shas, msg1, msg2 })
  return out, placed, cols
end

-- Each step as it stands at the commit the steps are measured against.
local function coverage(item)
  local out = {}
  local phases, last = step_phases(item.group), nil
  for i, s in ipairs(item.steps or {}) do
    local p = phases[i]
    if p and p ~= last then
      table.insert(out, { { p[1], p[2] } })
      last = p
    end
    local g = glyphs[s.state] or glyphs.todo
    local text
    if s.state == "done" then
      text = s.at and "at " .. short(s.at) .. (s.note and s.note ~= "passed" and ", " .. s.note or "") or (s.note or "done")
    elseif s.state == "old" or (s.state == "you" and s.at) then
      text = (s.failed and "failed at " or "covers ") .. short(s.at)
        .. (s.behind and ", " .. plural(s.behind, "commit") .. " behind" or ", an older commit")
        .. (s.note and s.note ~= "" and ". " .. s.note:gsub("^%l", string.upper) or "")
    elseif s.state == "fail" then
      text = "failed at " .. short(s.at)
    elseif s.state == "base" then
      text = "baseline at " .. short(s.at) .. ". " .. s.note:gsub("^%l", string.upper)
    else
      text = s.note or "not yet"
    end
    table.insert(out, {
      { "  " .. g[1] .. "  ", g[2] }, { dash_ui.pad(s.name, 14), "RigDashBold" },
      { text, s.state == "fail" and "RigDashBad" or "Normal" },
    })
  end
  local info = item.pr_info
  local seen = from_iso(item.review and (item.review_plan or {}).comments or (item.plan or {}).comments) or item.commit_time or 0
  if info and info.teammate and info.teammate > seen then
    table.insert(out, { { glyphs.you[1] .. "  ", "RigDashYou" }, { dash_ui.pad("comments", 14), "RigDashBold" }, { "new; u brings them in", "Normal" } })
  end
  return out
end

-- The panel beside the board: the selected worktree's name and title, then
-- its steps under their phases.
local function side(item, width)
  local out = { { { item.name, "RigDashBold" } } }
  local title = (item.title or ""):gsub("^%u+%-%d+:?%s+", "")
  for _, l in ipairs(dash_ui.wrap(title, width)) do
    table.insert(out, { { l, "RigDashDim" } })
  end
  table.insert(out, "")
  vim.list_extend(out, coverage(item))
  return out
end

-- What happened on the worktree, newest first: Claude's state, commits, the
-- skills' files, your mark, and teammates' comments.
local function activity(item, log, upto)
  local ev = {}
  local function add(time, g, hl, text)
    if time then table.insert(ev, { time = time, g = g, hl = hl, text = text }) end
  end
  local a = item.agent_info
  if a and item.running then
    if a.state == "working" then add(a.time, "◐", "RigDashAge", "agent started: " .. (item.reason or "working"))
    elseif a.state == "waiting" then add(a.time, "◆", "RigDashYou", "Claude asked: " .. (a.message or "waiting on you"))
    else add(a.time, "·", "RigDashDim", "Claude stopped") end
  end
  -- Commits in a row by one author read as one push.
  local i = 1
  while i <= math.min(upto, #log) do
    local c = log[i]
    if c.merge then
      add(c.time, "↻", "Normal", c.author .. ": " .. c.subject)
      i = i + 1
    else
      local j = i
      while log[j + 1] and j + 1 <= upto and not log[j + 1].merge and log[j + 1].author == c.author do
        j = j + 1
      end
      add(c.time, "↑", "Normal", j > i and ("%s added %d commits"):format(c.author, j - i + 1) or c.author .. ": " .. c.subject)
      i = j + 1
    end
  end
  local info = item.pr_info
  if info and info.teammate then add(info.teammate, "✎", "Normal", "a teammate commented on the PR") end
  if item.reviewed ~= "" then add(item.reviewed_time, "◆", "RigDashYou", "you marked the code reviewed at " .. short(item.reviewed)) end
  local v = item.verify
  if v and v.time then
    if v.state == "running" then add(v.time, "◐", "RigDashAge", "agent checks started")
    else add(v.time, v.state == "passed" and "■" or "✕", v.state == "passed" and "RigDashOk" or "RigDashBad",
      "agent checks " .. (v.state or "?") .. (v.at and " at " .. short(v.at) or "")) end
    if v.accepted then add(v.accepted_time, "◆", "RigDashYou", "you accepted the failed checks") end
  end
  local rp = item.review_plan
  local tests = rp and { state = rp.tests, at = rp.tests_at, time = rp.tests_time } or item.tests
  if tests and tests.time then
    if tests.state == "building" then add(tests.time, "◐", "RigDashAge", "test kit building")
    elseif tests.state == "baseline" then add(tests.time, "◇", "RigDashOk", "baseline built" .. (tests.baseline and " at " .. short(tests.baseline) or ""))
    else add(tests.time, "■", "RigDashOk", "test kit ready" .. (tests.at and " at " .. short(tests.at) or "")) end
  end
  if rp and rp.time then add(rp.time, "✎", "Normal", "review plan " .. (rp.status or "") .. (rp.at and " at " .. short(rp.at) or ""))
  elseif item.plan and item.plan.time then add(item.plan.time, "✎", "Normal", "plan " .. (item.plan.status or "written")) end
  table.sort(ev, function(x, y) return x.time > y.time end)
  local out = {}
  for _, e in ipairs({ unpack(ev, 1, 12) }) do
    table.insert(out, { { dash_ui.pad("", 4 - dash_ui.width(ago(e.time))) .. ago(e.time) .. "  ", "RigDashDim" }, { e.g .. "  ", e.hl }, { e.text, "Normal" } })
  end
  return out
end

-- The detail page: who and where, a rail of the commits with each step pinned
-- to the one it covers, then the steps as they stand and what happened.
local function details(item, done, W)
  local function page(git)
    local info = item.pr_info or {}
    local head = item.review and info.head or item.head
    -- Top: the worktree, its PR and branch on the left, whose turn on the right.
    local id_line = { { " " .. item.name, "RigDashBrand" } }
    if info.number then
      table.insert(id_line, { "  #" .. info.number .. (item.review and info.author and " by " .. info.author or "")
        .. (info.draft and " draft" or ""), "RigDashDim" })
      local d = decisions[info.decision or ""]
      if d then table.insert(id_line, { "  " .. d[1], d[2] }) end
    end
    local branch_line
    if git then
      branch_line = { { " " .. git.head, "RigDashDim" } }
      if git.base then
        vim.list_extend(branch_line, {
          { "  ↑" .. git.ahead, git.ahead == "0" and "RigDashDim" or "RigDashOk" },
          { " ↓" .. git.behind, git.behind == "0" and "RigDashDim" or "RigDashBad" },
          { " " .. git.base, "RigDashDim" },
        })
      end
      table.insert(branch_line, { "  " .. (git.changed == 0 and "clean" or git.changed .. " files changed"), git.changed == 0 and "RigDashDim" or "RigDashChanged" })
    else
      branch_line = { { " " .. (item.branch ~= "" and item.branch or "…"), "RigDashDim" } }
    end
    local whose = ({ you = { "◆ your turn", "RigDashYouBold" }, agent = { "◐ agent's turn", "RigDashAgeBold" } })[item.turn]
      or { "nobody's turn", "RigDashDim" }
    local n = item.next or {}
    local now = (item.busy or item.reason or "") .. (item.since and " · " .. ago(item.since) or "")
    local then_line
    if item.turn == "you" and n.key then
      then_line = { (n.key == "git push" and "run git push in the session" or "press " .. dash_ui.key_name(n.key) .. ": " .. (n.text or "")) .. " ", "RigDashDim" }
    elseif item.agent_info and item.running then
      then_line = { "Claude " .. item.agent_info.state .. " · " .. ago(item.agent_info.time) .. " ", "RigDashDim" }
    else
      then_line = { item.running and "" or "session not running ", "RigDashDim" }
    end
    local top = {
      dash_ui.spread(id_line, { { whose[1] .. " ", whose[2] } }, W),
      dash_ui.spread({ { " " .. (item.title or ""), "Normal" } }, { { now .. " ", "RigDashDim" } }, W),
      dash_ui.spread(branch_line, { then_line }, W),
    }

    local body = { "" }
    if not item.steps then
      vim.list_extend(body, { { { " " .. ((item.next or {}).text or ""), "RigDashDim" } } })
      return { head = top, body = body }
    end
    local seen = item.reviewed ~= "" and item.reviewed or nil
    table.insert(body, { { seen and " COMMITS SINCE YOUR LAST REVIEW" or " COMMITS", "RigDashSection" } })
    table.insert(body, "")
    local upto = 1
    if git and #git.log > 0 then
      local lines, _, cols = rail(item, git.log, head, W - 2, not seen)
      for _, l in ipairs(lines) do
        if type(l) == "string" then l = { { l } } end
        table.insert(l, 1, { " " })
        table.insert(body, l)
      end
      for _, c in ipairs(cols) do
        if c.i then upto = math.max(upto, c.i) end
      end
    else
      table.insert(body, { { " …", "RigDashDim" } })
    end
    table.insert(body, "")
    table.insert(body, { { " " .. string.rep("─", W - 2), "RigDashBorder" } })
    table.insert(body, "")
    local lw = math.floor((W - 1) / 2)
    local left = { { { " AT HEAD " .. short(head), "RigDashSection" } }, "" }
    for _, l in ipairs(coverage(item)) do
      table.insert(l, 1, { " " })
      table.insert(left, l)
    end
    local right = { { { "ACTIVITY", "RigDashSection" } }, "" }
    vim.list_extend(right, git and activity(item, git.log, upto) or { { { "…", "RigDashDim" } } })
    vim.list_extend(body, dash_ui.beside(left, right, lw, { "│  ", "RigDashBorder" }))
    return { head = top, body = body, note = { "▢ hollow = done at an older commit ", "RigDashDim" } }
  end
  done(page(branches[item.id]))
  vim.system({ "sh", "-c", git_script }, { cwd = item.dir, text = true }, function(r)
    local git = { head = "?", changed = 0, log = {} }
    for line in (r.stdout or ""):gmatch("[^\n]+") do
      local h = line:match("^# branch%.head (.+)")
      local b, behind_n, ahead = line:match("^# base (%S+) (%d+)%s+(%d+)")
      local sha, parents, time, author, subject = line:match("^L\t(%x+)\t([^\t]*)\t(%d+)\t([^\t]*)\t(.*)")
      if sha then
        table.insert(git.log, { sha = sha, merge = parents:find(" ") ~= nil, time = tonumber(time), author = author, subject = subject })
      elseif h then
        git.head = h
      elseif b then
        git.base, git.ahead, git.behind = b, ahead, behind_n
      elseif not line:match("^#") then
        git.changed = git.changed + 1
      end
    end
    branches[item.id] = git
    vim.schedule(function() done(page(git)) end)
  end)
end

-- Runs rig with `args` in the background and shows what it says. Until it
-- ends, opts.item's row (or the title, without one) shows a spinner and
-- opts.label. opts.cwd is the folder to run in.
local function rig(dash, args, opts)
  opts = opts or {}
  local done = dash.busy(opts.item and opts.item.id, opts.label or "rig " .. args[1])
  vim.system(vim.list_extend({ require("rig.paths").bin() }, args), { text = true, cwd = opts.cwd }, function(r)
    vim.schedule(function()
      done()
      local msg = vim.trim((r.stderr or "") .. (r.stdout or ""))
      vim.notify(msg ~= "" and msg or "rig " .. args[1] .. " done", r.code == 0 and vim.log.levels.INFO or vim.log.levels.ERROR)
      dash.refresh()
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
    open_tab = function(tab, cmd, keys)
      if open_in(require("mux.cli").open_tab, item.name, tab, cmd, keys) then return end
      vim.cmd.tabnew()
      vim.fn.jobstart(cmd, { term = true })
      vim.cmd.startinsert()
    end,
    open_review = function(opts)
      if open_in(require("rig.open").review_tab, opts) then return end
      require("rig.open").review(opts, {
        refresh = dash.refresh,
        apply = function() rig(dash, { "apply", item.name }, { item = item, label = "sending your review to the agent" }) end,
      })
    end,
    skill = function(name, label) rig(dash, { name, item.name }, { item = item, label = label }) end,
    rig = function(args, label) rig(dash, args, { item = item, label = label }) end,
  }
end

-- An action that makes a worktree: asks for its argument, then runs it in the
-- background from the selected worktree's repo, so the new one goes there too.
local function start(action)
  return function(item, dash)
    vim.ui.input({ prompt = action.prompt }, function(text)
      if not (text and vim.trim(text) ~= "") then return end
      local args = vim.split(vim.trim(text), "%s+")
      local cwd = repo_dir(item)
      rig(dash, { action.verb, unpack(args) }, {
        cwd = cwd,
        label = "rig " .. action.verb .. " " .. text,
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
  end, desc = "open the session", group = "move" },
}
-- n: one menu for everything that makes a worktree, so those don't each take a
-- key. w n opens it too, so it's also found under Worktree.
local function start_menu(item, dash)
  local choices = {}
  for _, a in ipairs(actions.list) do
    if a.start then
      table.insert(choices, { key = a.start, label = a.label, note = a.note, run = function() start(a)(item, dash) end })
    end
  end
  require("rig.dash").menu("Start new", choices, item and item.repo and "in " .. item.repo)
end
table.insert(keys, { "n", start_menu, desc = "start new: ticket, review, adopt, plain", group = "start" })
table.insert(keys, { "wn", start_menu, desc = "start new", note = "A ticket, a teammate's PR to review, one of your PRs, or a plain worktree." })
for _, a in ipairs(actions.list) do
  if a.key then
    table.insert(keys, { a.key, function(item, dash)
      if item then a.run(item, board_ui(item, dash)) end
    end, desc = a.desc, note = a.note, off = a.off })
  end
end

-- Why the skill on board key `key` doesn't apply to `item` now, or nil. It
-- follows rig <skill>'s own checks (lua/rig/worktree.lua) as far as the board's
-- data goes.
local function skill_off(item, key)
  local name, s
  for n, spec in pairs(item.skills or {}) do
    if spec.key == key then name, s = n, spec end
  end
  if not name then return "no such skill in this repo" end
  if item.review then
    local status = item.review_plan and item.review_plan.status
    if s.needs and name ~= "apply" and (status == "drafting" or status == "ask") then return "the review plan isn't done yet" end
    return nil
  end
  local needs = name == "apply" and "pr-open" or s.needs
  local status = item.plan and item.plan.status
  if not files.meets(needs, status, item.plan and item.plan.pr, name == "apply") and not (s.url and not status) then
    return "needs Status: " .. needs .. " (now " .. (status or "no plan") .. ")"
  end
end

-- Keys for the skills in the config that name one, each running that skill on
-- the selected worktree when its repo has it. A skill that takes a PR URL asks
-- for one first. Each lists under its key's group, left out where the
-- worktree's repo lacks the skill or the plan isn't at the status it needs.
local function skill_keys()
  local found = {}
  for _, def in pairs(require("rig.config").sessions()) do
    for name, s in pairs(def.skills) do
      if s.key and not found[s.key] then found[s.key] = { name = name, desc = s.desc, note = s.note } end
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
    end, desc = k.desc or ("rig " .. k.name), note = k.note, off = function(item) return skill_off(item, key) end })
  end
  table.sort(list, function(a, b) return a[1] < b[1] end)
  return list
end

-- Runs command `c` from the config in `item`'s folder, and warns with its last
-- line when it fails.
local function run_command(item, c)
  vim.system({ "sh", "-c", c.cmd }, { cwd = item.dir, text = true }, function(r)
    if r.code == 0 then return end
    local out = vim.trim((r.stderr or "") ~= "" and r.stderr or r.stdout or "")
    vim.schedule(function() warn(("rig: %s in %s failed: %s"):format(c.name, item.name, out:match("[^\n]*$") or "")) end)
  end)
end

-- Keys for the tabs and commands in the config. A tab key opens that tab in the
-- selected worktree's session with its command typed in; a command key runs
-- the command in the worktree's folder.
local function tab_keys()
  local found, list = {}, {}
  for _, def in pairs(require("rig.config").sessions()) do
    for _, kind in ipairs({ "tabs", "commands" }) do
      for _, t in ipairs(def[kind] or {}) do
        if not found[t.key] then
          found[t.key] = true
          table.insert(list, { t.key, function(item)
            if not item then return end
            for _, mine in ipairs(item[kind] or {}) do
              if mine.key == t.key then
                if kind == "tabs" then return require("rig.tabs").open(item, mine) end
                return run_command(item, mine)
              end
            end
            warn(("%s has no %s on %s in the rig config"):format(item.name, kind:sub(1, -2), t.key))
          end, desc = kind == "tabs" and "open the " .. t.name .. " tab" or t.name, off = function(item)
            for _, mine in ipairs(item[kind] or {}) do
              if mine.key == t.key then return nil end
            end
            return "not set up for this repo"
          end })
        end
      end
    end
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
  local all = vim.list_extend(vim.list_extend(vim.list_extend({}, keys), skill_keys()), tab_keys())
  -- Nothing on disk changes when a gateway starts or stops, so the status
  -- commands run on a timer of their own.
  local timer = assert(vim.uv.new_timer())
  timer:start(1000, 5000, vim.schedule_wrap(poll))
  require("rig.dash").open({
    groups = groups, items = items, update = update_all, details = details, side = side, keys = all,
    prefixes = actions.prefixes,
    -- Watches bring changes in, so the full update only catches what they
    -- miss, such as a new worktree, and keeps the side panel's ages current.
    interval = 60000,
    on_close = function()
      timer:stop()
      timer:close()
    end,
  })
end

return M
