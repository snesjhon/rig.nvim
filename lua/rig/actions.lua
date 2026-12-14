-- The worktree actions, defined once for both the board (lua/rig/board.lua) and
-- the rig command (lua/rig/cli.lua), so each board key has a command of the same
-- name and the two do the same thing. Each action is:
--   verb    the rig command: `rig <verb> [name]`, by default on the worktree
--           this shell is in
--   key     its board key, two presses starting with its group's key (see
--           M.prefixes), desc its label in the group's popup and note a dim
--           line under it
--   off     function(t) returning why the action doesn't apply to board item
--           `t` now, or nil; the popup leaves it out
--   run     function(t, ui) acting on worktree `t` (see M.target), through `ui`,
--           which the board and the command each give (see board_ui in
--           lua/rig/board.lua and cli_ui below); the board's ui also has
--           pr_changed(url), so a PR change shows without waiting for its next fetch
--   cli     function(args) when the command runs differently from run, such as
--           the actions that create a worktree
--   prompt  for actions that create a worktree: what the board asks for, then
--           passes to `rig <verb>`
--   start   for those same actions: their key in the board's Start menu (n),
--           with label and note shown beside it
--   skill   true when the verb is a skill name from the config (rig apply), so
--           the command runs it as a skill and config may define it
local cli = require("mux.cli")
local files = require("rig.files")
local M = {}

local function git(dir, args)
  return vim.system(vim.list_extend({ "git", "-C", dir }, args), { text = true }):wait()
end

local function decode(text)
  local ok, v = pcall(vim.json.decode, text or "")
  return ok and type(v) == "table" and v or nil
end

-- Whether commit `sha` is the one a short or full `at` names.
function M.same_commit(sha, at) return sha and at and sha:sub(1, #at) == at end

-- The Tests line the test skill writes in test.md: "building", "baseline" with
-- the base commit the kit shows today's behavior at, or "ready" with the
-- commit the kit covers, and when the file last changed. `fallback` is
-- text to read the line from when there is no test.md (review.md, in review
-- worktrees from before test.md), with `fallback_time` its time. Nil when
-- neither has the line.
function M.tests(dir, fallback, fallback_time)
  local text = files.read(dir, "test.md")
  local stat = text and vim.uv.fs_stat(files.path(dir, "test.md"))
  text = "\n" .. (text or fallback or "")
  local state = text:match("\nTests: (%a+)")
  if not state then return nil end
  return {
    state = state,
    at = text:match("\nTests: ready %(at (%x+)%)"),
    baseline = text:match("\nTests: baseline %(at (%x+)%)"),
    time = stat and stat.mtime.sec or fallback_time,
  }
end

-- A rig review worktree's review plan (review-plan skill): its Status, the
-- commit its newest round covers, the time of the newest PR comment it read,
-- the test kit's state (M.tests), and the commit walkthrough.json covers.
function M.review_plan(dir)
  local file = files.path(dir, "review.md")
  local text = files.read(dir, "review.md")
  if not text then return nil end
  text = "\n" .. text
  local stat = vim.uv.fs_stat(file)
  local tests = M.tests(dir, text, stat and stat.mtime.sec) or {}
  local walk = decode(files.read(dir, "walkthrough.json"))
  return {
    file = file,
    status = text:match("\nStatus: ([^\n]*)"),
    at = text:match("\nRound: %d+ %(at (%x+)%)"),
    comments = text:match("\nComments: (%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ)"),
    tests = tests.state,
    tests_at = tests.at,
    walk_at = walk and type(walk.head) == "string" and walk.head or nil,
    time = stat and stat.mtime.sec,
    tests_time = tests.time or (stat and stat.mtime.sec),
  }
end

-- The Verify line of verify.md, written by a skill that checks the change in
-- the running app: "running", or "passed" or "failed" with the commit it ran
-- on. accepted is set when you accepted that failed result (t a). Nil when
-- there is no verify.md.
function M.verify(dir)
  local text = files.read(dir, "verify.md")
  if not text then return nil end
  text = "\n" .. text
  local stat = vim.uv.fs_stat(files.path(dir, "verify.md"))
  local v = {
    state = text:match("\nVerify: (%a+)"),
    at = text:match("\nVerify: %a+ %(at (%x+)%)"),
    time = stat and stat.mtime.sec,
  }
  local ok = vim.trim(files.read(dir, "verify-accepted") or "")
  if v.state == "failed" and v.at and ok ~= "" and M.same_commit(ok, v.at) then
    local okstat = vim.uv.fs_stat(files.path(dir, "verify-accepted"))
    v.accepted, v.accepted_time = true, okstat and okstat.mtime.sec
  end
  return v
end

-- What a parked worktree waits on: a new stage, commit, PR push, test kit,
-- verify result, or teammate comment ends the parking. `t` has plan,
-- review_plan, tests, head, and pr (PR details from GitHub, which only the
-- board has).
function M.signature(t)
  local pr = t.pr or {}
  return {
    stage = t.plan.status,
    review_plan = t.review_plan and t.review_plan.status,
    tests = t.review_plan and t.review_plan.tests or t.tests and t.tests.state,
    verify = t.verify and t.verify.state,
    head = t.head,
    pr_head = pr.head,
    pr_state = pr.state,
    teammate = pr.teammate,
  }
end

-- Brings a rig review worktree's review/<their branch> up to the PR's newest
-- push, and returns the commit it is at and the PR's newest (nil when the fetch
-- failed). It only moves when it has no changes of its own, so a checkout you
-- were testing in is left alone.
local function catch_up(t, ui)
  local rv = t.review
  -- A review worktree without a branch name on record gets one, saved for next time.
  if not rv.branch and t.pr_info and t.pr_info.branch then
    rv.branch = "review/" .. t.pr_info.branch
    pcall(files.write, t.dir, "review.json", vim.json.encode(rv) .. "\n")
  end
  local done = ui.busy("fetching #" .. rv.number)
  local r = git(t.dir, { "fetch", "-q", rv.remote, ("refs/pull/%d/head"):format(rv.number) })
  done()
  local newest
  if r.code ~= 0 then
    ui.warn("couldn't fetch #" .. rv.number .. ": " .. vim.trim(r.stderr))
  else
    newest = vim.trim(git(t.dir, { "rev-parse", "FETCH_HEAD" }).stdout or "")
  end
  if newest and vim.trim(git(t.dir, { "status", "--porcelain", "-uno" }).stdout or "") == "" then
    git(t.dir, rv.branch and { "checkout", "-q", "-B", rv.branch, "FETCH_HEAD" } or { "checkout", "-q", "--detach", "FETCH_HEAD" })
  end
  return vim.trim(git(t.dir, { "rev-parse", "HEAD" }).stdout or ""), newest
end

-- The times (ISO, UTC) of the newest review, reply, or comment on PR `url` by
-- someone other than you, and by you, each nil when there is none. A reply on
-- a line comment arrives as a review.
-- Bots whose comments are code review, so they start a respond round like a
-- teammate's.
local review_bots = { "coderabbit", "greptile", "claude" }
-- Service accounts that post as ordinary users, so their type can't tell them
-- from a person.
local service_accounts = { devbot = true, jenkins = true }

-- Whether a comment by this login is review: a person or a review bot, not a
-- CI or build bot.
function M.reviewer(login)
  if type(login) ~= "string" or login == "" then return false end
  local lower = login:lower()
  for _, name in ipairs(review_bots) do
    if lower:find(name, 1, true) then return true end
  end
  return not (lower:match("%[bot%]$") or service_accounts[lower])
end

function M.activity(url)
  local host = url:match("^https://([^/]+)/")
  local me = vim.system({ "gh", "api", "--hostname", host, "user", "-q", ".login" }, { text = true }):wait()
  -- Without your login, nothing can count as someone else's.
  if me.code ~= 0 then return nil end
  me = vim.trim(me.stdout)
  local r = vim.system({ "gh", "pr", "view", url, "--json", "reviews,comments" }, { text = true }):wait()
  local pr = r.code == 0 and decode(r.stdout)
  if not pr then return nil end
  local newest, mine
  local function consider(time, author)
    local login = type(author) == "table" and author.login or nil
    if type(time) ~= "string" or not M.reviewer(login) then return end
    if login == me then
      if not mine or time > mine then mine = time end
    elseif not newest or time > newest then
      newest = time
    end
  end
  for _, x in ipairs(pr.reviews or {}) do consider(x.submittedAt, x.author) end
  for _, x in ipairs(pr.comments or {}) do consider(x.createdAt, x.author) end
  return newest, mine
end

-- Whether nobody is on a drafting review plan: the session is down or Claude
-- stopped. Waiting on a question still counts as on it.
local function agent_stopped(t) return not t.running or t.agent == "idle" end

-- Opens the plan, or in a rig review worktree its review plan. A review
-- worktree without one, or with one left half done, has the review-plan skill
-- write it. New pushes wait for update, so the plan and the code you read stay
-- on the same commit.
local function plan(t, ui)
  if t.review then
    local rp = M.review_plan(t.dir)
    if t.agent == "working" then
      ui.warn("the agent is still on it")
    elseif not rp or (rp.status == "drafting" and agent_stopped(t)) then
      -- The first round covers the PR's newest push; later ones wait for update.
      if not rp then catch_up(t, ui) end
      return ui.skill("review-plan", "starting the review plan")
    end
    if not rp then return ui.fail("no review plan yet") end
    return ui.open_file(rp.file)
  end
  -- A review worktree that lost its .rig folder: rig review-plan rebuilds it.
  if (t.branch or ""):match("^review/") then return ui.skill("review-plan", "starting the review plan") end
  if not t.plan.file then return ui.fail("no plan yet in " .. (t.name or t.dir)) end
  ui.open_file(t.plan.file)
end

-- On your own ticket, fetches the PR again and brings its new pushes into the
-- branch, then has the agent plan a revision for new comments: respond when
-- teammates left some (it takes yours too), else apply for yours. While a
-- round is approved but not yet built (Status other than pr-open), it stops
-- after the pull, since a new round would replace the one waiting.
local function update_ticket(t, ui)
  if not t.pr then
    return ui.fail(("%s has no PR yet (%s)"):format(t.name, t.plan.status and "Status: " .. t.plan.status or "no plan"))
  end
  if ui.pr_changed then ui.pr_changed(t.pr) end
  -- Comments are new when they are newer than the Comments line in agent.md
  -- (or the plan, for plans written before agent.md), or without one, than
  -- the commit checked out before the pull.
  local seen = files.field(files.read(t.dir, "agent.md") or files.read(t.dir, "plan.md"), "Comments")
  if not (seen and seen:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$")) then
    local ct = tonumber(vim.trim(git(t.dir, { "log", "-1", "--format=%ct" }).stdout or ""))
    seen = ct and os.date("!%Y-%m-%dT%H:%M:%SZ", ct) or ""
  end
  local done = ui.busy("fetching the PR's branch")
  local fetched = git(t.dir, { "fetch", "-q", "origin" })
  done()
  local pulled = 0
  local upstream = vim.trim(git(t.dir, { "rev-parse", "-q", "--verify", "@{upstream}" }).stdout or "")
  if fetched.code ~= 0 then
    ui.warn("couldn't fetch origin: " .. vim.trim(fetched.stderr))
  elseif upstream ~= "" then
    local counts = vim.trim(git(t.dir, { "rev-list", "--left-right", "--count", "HEAD...@{upstream}" }).stdout or "")
    local ahead, behind = counts:match("^(%d+)%s+(%d+)$")
    behind = tonumber(behind) or 0
    if behind > 0 then
      if tonumber(ahead) ~= 0 then
        return ui.fail("the branch and the PR have both moved on; rebase or merge them yourself first")
      end
      if vim.trim(git(t.dir, { "status", "--porcelain", "-uno" }).stdout or "") ~= "" then
        return ui.fail("the worktree has local changes, so it can't take the PR's new commits; stash or discard them first")
      end
      local r = git(t.dir, { "merge", "-q", "--ff-only", "@{upstream}" })
      if r.code ~= 0 then return ui.fail("couldn't pull the PR's new commits: " .. vim.trim(r.stderr)) end
      pulled = behind
    end
  end
  local m = vim.system({ "gh", "pr", "view", t.pr, "--json", "mergeable,baseRefName" }, { text = true }):wait()
  local state = m.code == 0 and decode(m.stdout) or {}
  -- GitHub says UNKNOWN while it works the answer out, so only a sure answer counts.
  if state.mergeable == "CONFLICTING" then
    ui.warn(("the PR conflicts with %s; g b fixes it"):format(state.baseRefName or "its base"))
  end
  local got = pulled > 0 and ("pulled %d commit%s; "):format(pulled, pulled == 1 and "" or "s") or ""
  if t.plan.status ~= "pr-open" then
    ui.warn(("%srefreshed the PR; the plan is at %s, so new comments wait until the agent finishes it (⏎ to check on it)")
      :format(got, t.plan.status or "no status"))
    -- On the board, ok redraws it so the refetched PR shows.
    if ui.pr_changed then ui.ok() end
    return
  end
  done = ui.busy("checking the PR for comments")
  local theirs, mine = M.activity(t.pr)
  done()
  -- ISO times in UTC compare as text.
  if theirs and theirs > seen and t.skills.respond then
    return ui.skill("respond", got .. "triaging the new comments")
  end
  if (mine and mine > seen) or (theirs and theirs > seen) then
    if not t.skills.apply then return ui.fail(t.name .. " has no apply skill in the rig config") end
    return ui.skill("apply", got .. "sending your review to the agent")
  end
  if pulled > 0 then return ui.ok((got:gsub("; $", ""))) end
  ui.warn("nothing new on the PR")
end

-- `rig update`. On your own ticket, see update_ticket. In a rig review
-- worktree it pulls in what is new on the PR since the review plan's last
-- round, new commits or new comments, and has the review-plan skill add the
-- next round (what changed, each reply with options for answering it, new risks).
local function update(t, ui)
  if t.agent == "working" then return ui.warn("the agent is still on it") end
  if not t.review then return update_ticket(t, ui) end
  local rp = M.review_plan(t.dir)
  if not rp then return ui.fail("no review plan yet; p p writes it") end
  local head, newest = catch_up(t, ui)
  if newest and head ~= newest then
    return ui.fail("the worktree has local changes, so it stays at " .. head:sub(1, 11) .. "; stash or discard them first")
  end
  local done = ui.busy("checking #" .. t.review.number .. " for comments")
  local latest = M.activity(t.review.url)
  done()
  -- ISO times in UTC compare as text.
  local new_comments = latest and latest > (rp.comments or "")
  if M.same_commit(head, rp.at) and not new_comments and rp.status ~= "drafting" then
    return ui.warn("nothing new on #" .. t.review.number .. " since the last round")
  end
  ui.skill("review-plan", "updating the review plan")
end

-- "rebase" or "merge" when one is stopped partway in worktree `dir`, else nil.
local function in_progress(dir)
  for _, p in ipairs({ { "rebase-merge", "rebase" }, { "rebase-apply", "rebase" }, { "MERGE_HEAD", "merge" } }) do
    local path = vim.trim(git(dir, { "rev-parse", "--path-format=absolute", "--git-path", p[1] }).stdout or "")
    if path ~= "" and vim.uv.fs_stat(path) then return p[2] end
  end
end

-- After a rebase or merge (`kind`) that failed with result `r`: conflicts go
-- to the resolve skill, which fixes them and notes how in the plan. Without
-- one, rig undoes the rebase or merge, so the worktree isn't left halfway.
local function conflicts(t, ui, kind, r)
  if in_progress(t.dir) ~= kind then
    return ui.fail(("couldn't %s: %s"):format(kind, vim.trim(r.stderr ~= "" and r.stderr or r.stdout)))
  end
  if not t.skills.resolve then
    git(t.dir, { kind, "--abort" })
    return ui.fail(("the %s hit conflicts, so rig undid it; add a resolve skill to the rig config, or fix them yourself"):format(kind))
  end
  ui.skill("resolve", ("the %s hit conflicts; the agent is resolving them"):format(kind))
end

-- `rig rebase`: brings your PR's branch up to date with its base. A draft is
-- rebased and force-pushed, since nobody reviews it yet. Once out of draft
-- someone may be reviewing its commits, so it gets a merge commit instead, and
-- the push is yours to make.
local function rebase(t, ui)
  if t.review then return ui.fail("this worktree reviews someone else's PR; g u brings in the author's changes") end
  if t.agent == "working" then return ui.warn("the agent is still on it") end
  if t.plan.status ~= "pr-open" or not t.pr then
    return ui.fail(("%s has no open PR to rebase (%s)"):format(t.name, t.plan.status and "Status: " .. t.plan.status or "no plan"))
  end
  local stuck = in_progress(t.dir)
  if stuck then return ui.fail(("a %s is stopped partway; finish it or run git %s --abort"):format(stuck, stuck)) end
  if vim.trim(git(t.dir, { "status", "--porcelain", "-uno" }).stdout or "") ~= "" then
    return ui.fail("the worktree has local changes; stash or discard them first")
  end
  local done = ui.busy("reading the PR")
  local r = vim.system({ "gh", "pr", "view", t.pr, "--json", "isDraft,baseRefName" }, { text = true }):wait()
  done()
  local pr = r.code == 0 and decode(r.stdout)
  if not (pr and type(pr.baseRefName) == "string") then
    return ui.fail("couldn't read the PR: " .. vim.trim(r.stderr or ""))
  end
  -- The PR targets upstream when there is one; origin is your fork.
  local remotes = vim.split(git(t.dir, { "remote" }).stdout or "", "\n", { trimempty = true })
  local base_remote = vim.tbl_contains(remotes, "upstream") and "upstream" or "origin"
  local base = base_remote .. "/" .. pr.baseRefName
  done = ui.busy("fetching " .. base)
  local fetched = git(t.dir, { "fetch", "-q", "origin" })
  if fetched.code == 0 and base_remote ~= "origin" then
    fetched = git(t.dir, { "fetch", "-q", base_remote, pr.baseRefName })
  end
  done()
  if fetched.code ~= 0 then return ui.fail("couldn't fetch: " .. vim.trim(fetched.stderr)) end
  if git(t.dir, { "rev-parse", "-q", "--verify", base }).code ~= 0 then return ui.fail("no branch " .. base) end
  -- Catch up with the PR first, so the rebase or merge starts from what it has.
  local upstream = vim.trim(git(t.dir, { "rev-parse", "-q", "--abbrev-ref", "@{upstream}" }).stdout or "")
  local remote, branch = upstream:match("^([^/]+)/(.+)$")
  if not remote then return ui.fail("the branch has no upstream to push to") end
  local counts = vim.trim(git(t.dir, { "rev-list", "--left-right", "--count", "HEAD...@{upstream}" }).stdout or "")
  local ahead, behind = counts:match("^(%d+)%s+(%d+)$")
  ahead, behind = tonumber(ahead) or 0, tonumber(behind) or 0
  if ahead > 0 and behind > 0 then
    return ui.fail("the branch and the PR have both moved on; rebase or merge them yourself first")
  end
  if ahead > 0 then
    return ui.fail(("the branch has %d commit%s the PR doesn't; push first"):format(ahead, ahead == 1 and "" or "s"))
  end
  if behind > 0 then
    local ff = git(t.dir, { "merge", "-q", "--ff-only", "@{upstream}" })
    if ff.code ~= 0 then return ui.fail("couldn't pull the PR's new commits: " .. vim.trim(ff.stderr)) end
  end
  if vim.trim(git(t.dir, { "rev-list", "--count", "HEAD.." .. base }).stdout or "") == "0" then
    return ui.warn("already up to date with " .. base)
  end
  if pr.isDraft then
    local lease = vim.trim(git(t.dir, { "rev-parse", "@{upstream}" }).stdout or "")
    done = ui.busy("rebasing on " .. base)
    r = git(t.dir, { "rebase", "-q", base })
    done()
    if r.code ~= 0 then return conflicts(t, ui, "rebase", r) end
    -- The lease refuses the push when someone else pushed since the fetch.
    done = ui.busy("pushing the rebase")
    local p = git(t.dir, { "push", "-q", ("--force-with-lease=%s:%s"):format(branch, lease), remote, "HEAD:" .. branch })
    done()
    if p.code ~= 0 then return ui.fail("rebased, but couldn't push: " .. vim.trim(p.stderr)) end
    if ui.pr_changed then ui.pr_changed(t.pr) end
    return ui.ok(("rebased on %s and pushed"):format(base))
  end
  done = ui.busy("merging " .. base)
  r = git(t.dir, { "merge", "-q", "--no-edit", base })
  done()
  if r.code ~= 0 then return conflicts(t, ui, "merge", r) end
  ui.ok(("merged %s; push when ready"):format(base))
end

-- The PR this ticket's branch was stacked on (rig ticket --on): .rig/on, or in
-- worktrees made before that file, the URL in the note rig ticket wrote.
local function parent_pr(dir)
  local on = vim.trim(files.read(dir, "on") or "")
  if on ~= "" then return on end
  return (files.read(dir, "notes.md") or ""):match("This builds on (https://%S-/pull/%d+)")
end

-- For rig replan: when the branch was stacked on a PR that has since merged,
-- moves the branch's own commits onto the base the parent merged into. The
-- parent's commits are dropped by cutting at the point the branch left them, so
-- this works however the parent was merged (squash, rebase, or merge commit).
-- A pushed branch is force-pushed with a lease, and only while its PR is a
-- draft, since a reviewer may be reading the commits of one out of draft.
-- Returns "conflicts" when the rebase stopped on them, which the replan skill
-- resolves; nil when there was nothing to move.
local function restack(t, ui)
  local url = parent_pr(t.dir)
  if not url then return nil end
  local done = ui.busy("reading " .. url)
  local r = vim.system({ "gh", "pr", "view", url, "--json", "state,number,headRefOid,baseRefName" }, { text = true }):wait()
  done()
  local parent = r.code == 0 and decode(r.stdout)
  if not parent then return ui.fail("couldn't read " .. url .. ": " .. vim.trim(r.stderr or "")) end
  if parent.state ~= "MERGED" then return nil end
  local remotes = vim.split(git(t.dir, { "remote" }).stdout or "", "\n", { trimempty = true })
  local base_remote = vim.tbl_contains(remotes, "upstream") and "upstream" or "origin"
  local base = base_remote .. "/" .. parent.baseRefName
  -- The parent's branch may be deleted once merged; its pull ref stays.
  done = ui.busy("fetching " .. base .. " and #" .. parent.number)
  local fetched = git(t.dir, { "fetch", "-q", base_remote, parent.baseRefName, ("refs/pull/%d/head"):format(parent.number) })
  if fetched.code == 0 then fetched = git(t.dir, { "fetch", "-q", "origin" }) end
  done()
  if fetched.code ~= 0 then return ui.fail("couldn't fetch: " .. vim.trim(fetched.stderr)) end
  local fork = vim.trim(git(t.dir, { "merge-base", "HEAD", parent.headRefOid }).stdout or "")
  -- No shared history, or the branch already starts from the base.
  if fork == "" or git(t.dir, { "merge-base", "--is-ancestor", fork, base }).code == 0 then return nil end
  if vim.trim(git(t.dir, { "status", "--porcelain", "-uno" }).stdout or "") ~= "" then
    return ui.fail("the worktree has local changes; stash or discard them first")
  end
  local upstream = vim.trim(git(t.dir, { "rev-parse", "-q", "--abbrev-ref", "@{upstream}" }).stdout or "")
  local remote, branch = upstream:match("^([^/]+)/(.+)$")
  local lease
  if remote then
    if t.pr then
      local d = vim.system({ "gh", "pr", "view", t.pr, "--json", "isDraft" }, { text = true }):wait()
      local pr = d.code == 0 and decode(d.stdout)
      if not pr then return ui.fail("couldn't read the PR: " .. vim.trim(d.stderr or "")) end
      if not pr.isDraft then
        return ui.fail(("%s merged, but the PR is out of draft, so rig won't rewrite its commits; "
          .. "rebase it onto %s yourself (git rebase --onto %s %s), then replan"):format(url, base, base, fork:sub(1, 11)))
      end
    end
    local counts = vim.trim(git(t.dir, { "rev-list", "--left-right", "--count", "HEAD...@{upstream}" }).stdout or "")
    local ahead, behind = counts:match("^(%d+)%s+(%d+)$")
    ahead, behind = tonumber(ahead) or 0, tonumber(behind) or 0
    if ahead > 0 and behind > 0 then
      return ui.fail("the branch and the PR have both moved on; rebase or merge them yourself first")
    end
    if behind > 0 then
      local ff = git(t.dir, { "merge", "-q", "--ff-only", "@{upstream}" })
      if ff.code ~= 0 then return ui.fail("couldn't pull the PR's new commits: " .. vim.trim(ff.stderr)) end
    end
    lease = vim.trim(git(t.dir, { "rev-parse", "@{upstream}" }).stdout or "")
  end
  done = ui.busy("moving the branch onto " .. base)
  r = git(t.dir, { "rebase", "-q", "--onto", base, fork })
  done()
  if r.code ~= 0 then
    if in_progress(t.dir) == "rebase" then return "conflicts" end
    return ui.fail("couldn't rebase: " .. vim.trim(r.stderr ~= "" and r.stderr or r.stdout))
  end
  if lease then
    done = ui.busy("pushing the rebase")
    local p = git(t.dir, { "push", "-q", ("--force-with-lease=%s:%s"):format(branch, lease), remote, "HEAD:" .. branch })
    done()
    if p.code ~= 0 then return ui.fail("moved onto " .. base .. ", but couldn't push: " .. vim.trim(p.stderr)) end
    if ui.pr_changed and t.pr then ui.pr_changed(t.pr) end
  end
  ui.ok(("%s merged; moved the branch onto %s%s"):format(url, base, lease and " and pushed" or ""))
  return nil
end

-- `rig replan`: has the agent reread the ticket and rewrite the plan for where
-- the work stands now, such as after the PR it was stacked on merged (restack
-- first moves the branch onto that PR's base).
local function replan(t, ui)
  if t.review then return ui.fail("this worktree reviews someone else's PR; g u starts its next round") end
  if t.agent == "working" then return ui.warn("the agent is still on it") end
  if not t.plan.file then return ui.fail("no plan yet in " .. t.name .. "; rig ticket writes the first one") end
  if not t.skills.replan then return ui.fail(t.name .. " has no replan skill in the rig config") end
  local stuck = in_progress(t.dir)
  if stuck then return ui.fail(("a %s is stopped partway; finish it or run git %s --abort"):format(stuck, stuck)) end
  local moved = restack(t, ui)
  ui.skill("replan", moved == "conflicts" and "the move hit conflicts; the agent resolves them, then replans"
    or "the agent is rewriting the plan")
end

-- Opens the worktree's code review (see lua/rig/open.lua), at the commit
-- checked out, which update moves.
local function review(t, ui)
  ui.open_review({ name = t.name, dir = t.dir, number = t.review and t.review.number })
end

local function mark(t, ui)
  -- The commit checked out is what you read, even when the PR has moved on.
  local head = t.head or ""
  if head == "" or not pcall(files.write, t.dir, "reviewed", head .. "\n") then
    return ui.fail("couldn't mark " .. (t.name or t.dir) .. " reviewed")
  end
  ui.ok(("marked %s reviewed at %s"):format(t.name or t.dir, head:sub(1, 11)))
end

-- Accepts a failed verify, so the board counts it as done for the commit it
-- checked; again undoes it. A new verify result replaces it.
local function accept(t, ui)
  local v = M.verify(t.dir)
  if v and v.accepted then
    os.remove(files.path(t.dir, "verify-accepted"))
    return ui.ok("took back accepting the failed checks")
  end
  if not (v and v.state == "failed" and v.at) then return ui.fail("no failed checks to accept") end
  if not pcall(files.write, t.dir, "verify-accepted", v.at .. "\n") then
    return ui.fail("couldn't accept the checks for " .. (t.name or t.dir))
  end
  ui.ok(("accepted the failed checks at %s"):format(v.at:sub(1, 11)))
end

local function pr(t, ui)
  if not t.pr then return ui.fail("no PR yet") end
  local job, err = vim.ui.open(t.pr)
  if not job then return ui.fail(err or "couldn't open " .. t.pr) end
  job:wait()
end

-- Shows the plan, or a review worktree's review plan, as a page in the browser
-- through the config's view.open, else the system's opener. The page is built
-- from the Markdown each time (lua/rig/html.lua), so it is never stale.
local function view(t, ui)
  local rel = t.review and "review.md" or "plan.md"
  if not files.read(t.dir, rel) then
    return ui.fail(("no %s yet in %s"):format(t.review and "review plan" or "plan", t.name or t.dir))
  end
  local name = t.name or vim.fs.basename(t.dir)
  local page, err = require("rig.html").render(t.dir, rel, "rig · " .. name)
  if not page then return ui.fail(err) end
  local open = (require("rig.config").get().view or {}).open
  if open then
    local ok, open_err = pcall(open, { file = page, title = "rig · " .. name .. " · " .. rel:gsub("%.md$", "") })
    if not ok then return ui.fail("view.open: " .. tostring(open_err)) end
    return
  end
  local job, open_err = vim.ui.open(page)
  if not job then return ui.fail(open_err or "couldn't open " .. page) end
  job:wait()
end

-- Opens the plan as a page you can answer, served by rig serve in the
-- session's answer tab; Enter there opens the page again when it already runs.
local function answer(t, ui)
  if t.review then return ui.fail("answering works on your own plans; p b shows the review plan") end
  if not t.plan.file then return ui.fail("no plan yet in " .. (t.name or t.dir)) end
  if not t.name then return ui.fail(t.dir .. " is not a worktree session") end
  ui.open_tab("answer", { require("rig.paths").bin(), "serve", t.name }, "\r")
end

-- Takes your draft PR out of draft, which asks its reviewers to review it.
local function ready(t, ui)
  if t.review then return ui.fail("this worktree reviews someone else's PR") end
  if not t.pr then return ui.fail("no PR yet") end
  if not ui.confirm("Mark " .. t.pr .. " ready for review? Its reviewers are notified.") then return end
  local done = ui.busy("marking the PR ready")
  local r = vim.system({ "gh", "pr", "ready", t.pr }, { text = true }):wait()
  done()
  if r.code ~= 0 then return ui.fail("couldn't mark it ready: " .. vim.trim(r.stderr)) end
  if ui.pr_changed then ui.pr_changed(t.pr) end
  ui.ok("marked " .. t.pr .. " ready for review")
end

-- Stops the session and hides it from your turn until something changes; again
-- on a parked worktree whose session is down, unparks it.
local function park(t, ui)
  if not t.name then return ui.fail(t.dir .. " is not a worktree session") end
  if t.parked and not t.running then
    os.remove(files.path(t.dir, "parked"))
    return ui.ok("unparked " .. t.name)
  end
  if t.running then
    local sock = cli.sock(t.name)
    -- Quitting the session this runs in would close it too.
    if cli.current() == sock then return ui.fail("switch to another session to park " .. t.name) end
    if not ui.confirm("Stop session " .. t.name .. " and everything running in it?") then return end
    local done = ui.busy("stopping the session")
    cli.kill_procs({ sock })
    cli.quit_one(sock)
    done()
  end
  -- What the session started outside it (on_stop) can run with the session down.
  local stop_err
  if t.on_stop then
    local done = ui.busy("running on_stop")
    stop_err = require("rig.worktree").on_stop(t, t.dir)
    done()
  end
  local sig = t.signature
    or M.signature({ plan = t.plan, review_plan = M.review_plan(t.dir), tests = M.tests(t.dir), head = t.head })
  if not pcall(files.write, t.dir, "parked", vim.json.encode(sig) .. "\n") then
    return ui.fail("couldn't park " .. t.name)
  end
  ui.ok("parked " .. t.name .. (stop_err and "; on_stop failed: " .. stop_err or ""))
end

-- Has the agent pick a stopped build or agent review back up from the plan's
-- Status. It keeps the conversation (no /clear), so the agent still sees why it
-- stopped.
local function continue(t, ui)
  if t.review then return ui.fail("p c continues your own tickets; p p restarts a review plan") end
  if t.agent == "working" then return ui.warn("the agent is still on it") end
  if t.agent == "waiting" then return ui.warn("Claude is asking something; ⏎ answers it") end
  local s = t.plan.status or ""
  if not (s == "approved" or s == "agent-review" or s:match("^building")) then
    return ui.fail(("nothing to continue at %s"):format(s ~= "" and "Status: " .. s or "no plan"))
  end
  if not t.skills.continue then return ui.fail(t.name .. " has no continue skill in the rig config") end
  ui.skill("continue", "continuing the build", { keep = true })
end

local function apply(t, ui)
  if not t.skills.apply then return ui.fail(t.name .. " has no apply skill in the rig config") end
  ui.skill("apply", "sending your review to the agent")
end

local function rm(t, ui)
  if ui.confirm("Remove worktree " .. t.name .. "? Its branch is kept.") then
    ui.rig({ "rm", t.name }, "removing the worktree")
  end
end

local cli_ui

-- `rig review [name]` opens the code review; `rig review <PR URL> [-n name]`
-- only finds or makes that PR's worktree, so the review opens when you ask (c c).
local function review_cli(args)
  if args[1] and args[1]:match("^https://") then
    require("rig.worktree").review(args)
    return
  end
  local t = M.target(args[1])
  review(t, cli_ui(t))
end

-- The board runs rig replan as a command, since it can push and then starts the
-- skill; from the command, the skill starts directly.
local function replan_board(t, ui)
  if not t.name then return ui.fail(t.dir .. " is not a worktree session") end
  if ui.confirm("Replan " .. t.name .. "? The agent rereads the ticket and rewrites the plan. "
    .. "A branch stacked on a merged PR first moves onto that PR's base (pushed while the PR is a draft).") then
    ui.rig({ "replan", t.name }, "replanning")
  end
end

local function replan_cli(args)
  local t = M.target(args[1])
  replan(t, cli_ui(t))
end

local function worktree(fn)
  return function(args) return require("rig.worktree")[fn](args) end
end

-- Board keys are two presses: a group key, which opens a popup of the
-- group's keys, then the key for the action. Each group is a thing you act on,
-- not a phase, so one question (what am I acting on?) finds the key.
M.prefixes = {
  { "p", "Plan" }, { "c", "Code" }, { "t", "Tests" }, { "g", "GitHub" }, { "s", "Shells" }, { "w", "Worktree" },
}

-- Why an action doesn't apply to board item `t` now, or nil. The group popup
-- leaves out what doesn't apply. These read only what the board already has,
-- and the action still runs its own checks when pressed.
local function busy(t) return t.agent == "working" and "the agent is still on it" or nil end
local function own(what)
  return function(t) return t.review and what .. " is for your own tickets" or nil end
end
local function first(...)
  local checks = { ... }
  return function(t)
    for _, c in ipairs(checks) do
      local why = c(t)
      if why then return why end
    end
  end
end
local function has_plan(t) return not t.plan.file and "no plan yet" or nil end
local function has_skill(name)
  return function(t) return not (t.skills or {})[name] and "no " .. name .. " skill in the rig config" or nil end
end
local function open_pr(t)
  return t.plan.status ~= "pr-open" and "no open PR yet" or nil
end

M.list = {
  { verb = "plan", key = "pp", run = plan, desc = "open the plan", note = "The agent's plan, or a review's plan. The agent writes one if there is none.",
    off = function(t) return not t.review and not (t.branch or ""):match("^review/") and has_plan(t) or nil end },
  { verb = "view", key = "pb", run = view, desc = "read it in the browser", note = "The plan as a page in the browser.",
    off = function(t)
      if t.review then return not t.review_plan and "no review plan yet" or nil end
      return has_plan(t)
    end },
  { verb = "answer", key = "pa", run = answer, desc = "answer it in the browser", note = "A page where you answer the plan's questions.",
    off = first(own("answering"), has_plan) },
  { verb = "replan", key = "pr", run = replan_board, cli = replan_cli, desc = "rewrite it from the ticket", note = "The agent rereads the ticket and writes a new plan.",
    off = first(own("replanning"), busy, has_plan, has_skill("replan")) },
  { verb = "continue", key = "pc", run = continue, desc = "continue a stopped build", note = "The agent picks the build back up where it stopped.",
    off = first(own("continuing"), busy, function(t)
      local s = t.plan.status or ""
      if not (s == "approved" or s == "agent-review" or s:match("^building")) then return "no stopped build" end
    end, has_skill("continue")) },
  { verb = "review", key = "cc", run = review, cli = review_cli, desc = "review the code", note = "Open the diff at the commit checked out." },
  { verb = "mark", key = "cm", run = mark, desc = "mark it reviewed", note = "Records that you read the code up to the commit checked out." },
  { verb = "apply", key = "cs", run = apply, skill = true, desc = "send my review to the agent", note = "The agent turns your review comments into commits.",
    off = first(has_skill("apply"), function(t) return not t.review and open_pr(t) or nil end) },
  { verb = "accept", key = "ta", run = accept, desc = "accept failed agent checks (again to undo)", note = "The board counts them as passed for that commit.",
    off = function(t)
      local v = t.verify
      return not (v and v.state == "failed") and "no failed checks" or nil
    end },
  { verb = "update", key = "gu", run = update, desc = "pull in the PR's new commits and comments", note = "The agent reads what changed on the PR and responds.",
    off = function(t)
      if t.review then return busy(t) or (not t.review_plan and "no review plan yet") or nil end
      return open_pr(t)
    end },
  { verb = "rebase", key = "gb", run = rebase, desc = "catch up with its base", note = "A draft is rebased and pushed. Out of draft, it gets a merge commit you push.",
    off = first(own("rebasing"), busy, open_pr) },
  { verb = "pr", key = "go", run = pr, desc = "open in the browser", note = "The PR on GitHub.",
    off = function(t) return not t.pr and "no PR yet" or nil end },
  { verb = "ready", key = "gy", run = ready, desc = "mark ready for review", note = "Takes the PR out of draft, which asks its reviewers to review it.",
    off = first(own("marking ready"), function(t)
      if not t.pr then return "no PR yet" end
      if t.pr_info and t.pr_info.draft == false then return "already out of draft" end
    end) },
  -- The Start menu's choices (n or w n on the board): start is the choice's key there.
  { verb = "ticket", start = "t", label = "Ticket", note = "The agent plans it, builds it and opens a draft PR.",
    prompt = "Ticket id or URL, then any notes: ", cli = worktree("ticket"), desc = "start a ticket with the agent" },
  -- The same command as r: given a PR URL, rig review finds or makes its worktree.
  { verb = "review", start = "r", label = "Review a teammate's PR", note = "The agent writes a review plan, you walk the code.",
    prompt = "PR URL to review: ", desc = "review someone else's PR" },
  { verb = "adopt", start = "a", label = "Adopt one of my PRs", note = "Bring a PR you opened by hand into this flow.",
    prompt = "Your PR's URL, then any notes: ", cli = worktree("adopt"), desc = "adopt one of your PRs" },
  { verb = "new", start = "w", label = "Plain worktree", note = "A branch and session, no agent.",
    prompt = "Branch name: ", cli = worktree("new"), desc = "new worktree without an agent" },
  { verb = "park", key = "wx", run = park, desc = "park (again to unpark)", note = "Stops the session and hides it from your turn." },
  { verb = "rm", key = "wd", run = rm, cli = worktree("rm"), desc = "remove the worktree", note = "Removes the worktree's folder. The branch is kept." },
}

-- The worktree in `name`'s folder, or without a name the git worktree this shell
-- is in, else this window's session. It has the fields the board's items have
-- that actions use: name (nil for a worktree that is no session), dir, skills,
-- plan { file, status }, review (.rig/review.json), pr (its URL), running,
-- agent (Claude's state), branch, head, and parked.
function M.target(name)
  local function fail(msg) cli.fail("rig: " .. msg) end
  local sessions = require("rig.config").sessions()
  local dir
  if name then
    local def = sessions[name] or fail("no session named " .. name)
    dir = vim.fn.expand(def.path)
  else
    local r = vim.system({ "git", "rev-parse", "--show-toplevel" }, { text = true }):wait()
    if r.code == 0 then
      dir = vim.trim(r.stdout)
      -- The shell's path and the config's can name the same folder differently.
      local real = vim.uv.fs_realpath(dir)
      for n, def in pairs(sessions) do
        if vim.uv.fs_realpath(vim.fn.expand(def.path)) == real then name = n end
      end
    else
      local current = cli.current()
      name = current and (vim.fs.basename(current):gsub("%.sock$", ""))
      if not (name and sessions[name]) then fail("not in a git worktree") end
      dir = vim.fn.expand(sessions[name].path)
    end
  end
  local def = name and sessions[name] or {}
  local rv = decode(files.read(dir, "review.json"))
  local plan_file = files.path(dir, "plan.md")
  local status = files.plan_status(dir)
  local plan_pr = files.field(files.read(dir, "plan.md"), "PR")
  local running = name and cli.alive(cli.sock(name)) or false
  local agent = running and require("rig.dash.claude").state(dir) or nil
  return {
    id = name,
    name = name,
    dir = dir,
    skills = def.skills or {},
    on_stop = def.on_stop,
    plan = { file = vim.uv.fs_stat(plan_file) and plan_file or nil, status = status },
    review = rv,
    pr = rv and rv.url or (plan_pr and plan_pr:match("^https://%S+")),
    running = running,
    agent = agent and agent.state,
    branch = vim.trim(git(dir, { "symbolic-ref", "--short", "-q", "HEAD" }).stdout or ""),
    head = vim.trim(git(dir, { "rev-parse", "HEAD" }).stdout or ""),
    parked = vim.uv.fs_stat(files.path(dir, "parked")) ~= nil,
  }
end

-- What actions do through, for the rig command: errors stop it, files and the
-- code review open in an nvim in this terminal, and skills run directly.
function cli_ui(t)
  local function say(msg) cli.say("rig: " .. msg) end
  local function fail(msg) cli.fail("rig: " .. msg) end
  -- An nvim needs the terminal, which :Rig and other callers don't give.
  local function exec(cmd)
    if vim.uv.guess_handle(1) ~= "tty" then fail("this opens nvim, so run it in a terminal (or use rig dash)") end
    cli.exec(cmd)
  end
  return {
    fail = fail,
    warn = say,
    ok = say,
    busy = function(label)
      say(label .. "...")
      return function() end
    end,
    confirm = function() return true end,
    -- Inside a session they open in its plan or review tab, else in nvim here.
    open_file = function(file)
      local inside, err = require("rig.open").file_tab(t.name, file)
      if err then fail(err) end
      if not inside then exec({ vim.v.progpath, file }) end
    end,
    open_review = function(opts)
      if not (require("rig.config").get().review or {}).open then fail("set review.open in the rig config to review code") end
      local inside, err = require("rig.open").review_tab(opts)
      if err then fail(err) end
      if not inside then exec({ vim.v.progpath, "-c", require("rig.open").review_command(opts) }) end
    end,
    -- Inside a session it opens in that session's tab, else in this terminal.
    open_tab = function(tab, cmd, keys)
      local inside, err = cli.open_tab(t.name, tab, cmd, keys)
      if err then fail(err) end
      if not inside then cli.exec(cmd) end
    end,
    skill = function(name, _, opts)
      if not t.name then fail(t.dir .. " is not a worktree session") end
      require("rig.worktree").skill(name, { t.name }, opts)
    end,
  }
end

-- Runs `action` for the rig command with its arguments.
function M.cli(action, args)
  if action.cli then return action.cli(args) end
  local t = M.target(args[1])
  action.run(t, cli_ui(t))
end

-- The action for rig command `verb`, or nil. Verbs that are skill names run as skills.
function M.command(verb)
  for _, a in ipairs(M.list) do
    if a.verb == verb and (a.run or a.cli) and not a.skill then return a end
  end
end

-- The verbs and board keys rig uses itself, which the config can't reuse.
function M.verbs()
  local list = {}
  for _, a in ipairs(M.list) do
    if not a.skill and not vim.tbl_contains(list, a.verb) then table.insert(list, a.verb) end
  end
  return list
end

-- The board keys the actions take, with n and w n for the Start menu, . for
-- the next step, and the group keys.
function M.keys()
  local list = { "n", "wn", "." }
  for _, p in ipairs(M.prefixes) do
    table.insert(list, p[1])
  end
  for _, a in ipairs(M.list) do
    if a.key then table.insert(list, a.key) end
  end
  return list
end

return M
