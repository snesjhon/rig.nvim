# The .rig folder

Each worktree rig makes has a `.rig/` folder. rig and your skills talk through it: rig writes what the skill needs to start, the skill writes where it is, and the board reads both. rig keeps the folder out of git through the repo's `.git/info/exclude`.

## Written by rig, read by skills

| File | When | What |
|---|---|---|
| `notes.md` | `rig ticket` or `rig adopt` with words after the id or URL | Your instructions for the agent, and nothing else. |
| `base` | `rig ticket --on <PR URL>` | The branch the new PR should target. |
| `on` | `rig ticket --on <PR URL>` | The URL of the PR the branch is stacked on. |
| `review.json` | `rig review` | The PR being reviewed: `url`, `number`, `title`, `remote`, `branch`. |
| `title` | `rig adopt`, and the board when GitHub reports a new title | The PR's title, shown on the board. |
| `pr.json` | The board, after each fetch from GitHub | The PR's last known details (`url`, and `info`: draft state, review decision, newest commit, newest teammate comment), so the board opens with them instead of waiting on GitHub. |

A ticket skill gets the ticket id as its argument (`/my-ticket ABC-123`), and an adopt skill the PR URL. Any other skill gets the PR URL when you give one.

## Written by skills, read by rig

### plan.md (ticket and adopt skills)

Any Markdown, with these lines anywhere in it:

```
Status: <status>
PR: <url>
```

The plan is for you to read, so lines only the agent and rig need go in `agent.md` next to it:

```
Agent review: done (at <commit>)
Comments: <ISO time, UTC, of the newest PR review or comment a revision has read>
```

rig reads them from the plan when there is no `agent.md`, for plans written before it. It also reads `Self-review:` and Status `self-review`, the older names of `Agent review:` and `agent-review`.

`Status` is one of:

| Status | Board step | Whose turn |
|---|---|---|
| `planning` | plan | yours: the plan is ready to approve |
| `rework` | plan | the agent's: it is reworking the plan from your answers |
| `approved` | build | the agent's |
| `building` (any text after it, like `building 2/3`) | build | the agent's |
| `agent-review` | agent review | the agent's: it is reviewing its own code |
| `pr-open` | push to ready | yours: review code (or check the kit, once it covers HEAD), then build the test kit when the repo has a test skill, then mark the draft ready (`y`); after that, yours again on new teammate comments |

`PR` is the pull request's URL, once there is one. `Agent review` names the commit the agent's own code review last covered; the skill writes it when the review and its fixes are committed. Each round of changes on an open PR (apply, respond, rebase, merge) gets its own file, `rounds/NN-<kind>.md`, so `plan.md` only shows the work as it stands now. The plan links every round in a list, and Status stays in the plan:

```
## Rounds
1. [Apply: <topic>](rounds/01-apply.md), pushed
2. [Respond: <topic>](rounds/02-respond.md), open
```

An apply or respond round is `open` until the skill pushes it, then `pushed`; a rebase or merge round is `done`. While a round is open you check its Do boxes in its file and answer its decisions in the plan, then set Status in the plan as usual. `rig replan` rewrites the plan, keeps the Rounds list, and leaves `rounds/` alone.

`rig rebase` on a ticket at `pr-open` brings the branch up to date with the PR's base. A draft PR is rebased and force-pushed (with a lease, so it never overwrites someone else's push). A PR out of draft gets a merge commit that rig leaves for you to push, since a reviewer may be reading its commits; the board shows `push the merge` until you do. When the rebase or merge stops on conflicts, rig runs the `resolve` skill with it still in progress (without one, rig undoes it). The skill resolves the conflicts, runs the tests, and writes a round file that says what conflicted and how it resolved each one, under one of these headings:

```
## Rebase on <base> (at <commit>)
## Merge <base> (at <commit>)
```

It pushes a rebase when the tests pass, and never pushes a merge. A rebase or merge without conflicts adds no round.

`rig update` on a ticket with a PR fetches the PR again and fast-forwards the branch to the PR's newest push, then looks for reviews and comments newer than `Comments` (without it, newer than the commit that was checked out). When a teammate left some it runs `respond`, which takes your new comments too; when only you did, `apply`. The skill writes `Comments` when it reads them, so the next update skips them. When GitHub reports that the PR conflicts with its base, `rig update` says so and points to `rig rebase`. When Status is not `pr-open`, such as a round you approved that the agent hasn't built yet, it stops after the pull and leaves new comments for later, since a new round would replace the waiting one.

`rig continue` (C on the board) picks up a build or agent review that stopped partway, at Status `approved`, `building ...` or `agent-review`, while the agent isn't working or asking. It runs the `continue` skill without clearing the agent's conversation first, so the agent still sees why it stopped. When the session is down, it starts a new agent with the skill. The skill resumes from Status.

`rig replan` has the agent reread the ticket and rewrite the plan for where the work stands, at any Status while the agent isn't working. It runs the `replan` skill. When the branch was stacked on a PR (`on`) that has since merged, rig first moves the branch's own commits onto the base that PR merged into, cutting where the branch left the PR's commits, so a squash merge works too. A pushed branch is force-pushed with a lease, and only while its PR is a draft: rig refuses the move once the PR is out of draft. The skill learns the PR merged from `on`. When the move stops on conflicts, rig starts the skill with the rebase in progress, and the skill resolves them first.

The board shows each worktree's phases in a row, each as its name and a mark per step: `■` done, `◐` the agent is on it, `◆` yours, `✕` failed, `▢` done at a commit older than HEAD, `□` not yet, `◇` baseline only. The phase it's in is tinted. Details pins each step to the commit it covers.

| Step | Done when | Otherwise |
|---|---|---|
| plan | Status is past `planning` and `rework` | ready to approve (`p`), or reworking |
| build | Status is past `building` | the text after `building`, such as `phase 2/3` |
| agent review | `Agent review` covers HEAD | `running` while Status is `agent-review` |
| push | the branch has no commits the PR lacks | push them (`git push`) |
| your review | your mark (`m`) covers HEAD | `r` reviews, `m` marks |
| test kit | `test.md` is ready at HEAD | `t` builds it |
| agent checks | `verify.md` passed at HEAD, or failed and you accepted it (`a`) | |
| ready | the PR is out of draft | |

Skills with `needs = "pr-open"` (and `apply`) run only at `pr-open`, so rig never types into an agent that is still working. In a `rig review` worktree, which has no plan, they run unless `review.md` says `Status: drafting` or `ask`.

### review.md (review-plan skill)

```
Status: <drafting | ask | ready>
Round: <n> (at <commit>)
Comments: <ISO time, UTC, of the newest PR review or comment the plan has read>
```

`drafting` and `ask` mean the agent is on it; `ready` means the plan for the commit in `Round` is done.

rig checks out the commit to review before starting the skill: the PR's newest push for round 1 (`rig plan`), and again for each later round (`rig update`). `rig update` starts a round when the PR has new commits or comments newer than `Comments`. The skill reviews what is checked out. When the author rebased or merged the base in since the last round, the round says so, and how any conflicts were resolved.

### test.md (test skill, optional)

The checks to run by hand, kept apart from the plan so each file has one writer. rig reads only this line:

```
Tests: <building | baseline (at <commit>) | ready (at <commit>)>
```

The test skill writes `Tests: building` when it starts and `Tests: ready (at <commit>)` once the checks cover that commit.

A baseline skill (optional, usually `needs = "planning"`) builds a kit of today's behavior before the plan is approved, so you can see the problem and answer the plan's decisions. It writes `Tests: baseline (at <base commit>)`. The board offers its key next to approving the plan, and shows the test kit step as not done, since a baseline covers the base and not the change. The test skill later adds the change's checks to the same `test.md` and keeps the baseline's. The board reads it in ticket and review worktrees. In a `rig review` worktree, rig falls back to a `Tests` line in `review.md` when there is no `test.md`.

### verify.md (verify skill, optional)

The result of the agent checking the change itself in the running app, so you only look at what it couldn't check. rig reads only this line:

```
Verify: <running | passed | failed> (at <commit>)
```

The skill writes `Verify: running` when it starts and `passed` or `failed` with the commit it checked as its last edit. The rest of the file is the skill's, such as what it checked and what it couldn't. The board shows it as the agent checks step: `agent checking` while it runs, then `checks passed` or `checks failed` added to the reason when the result is for the newest commit (`review code, checks passed`, `check the kit, checks failed`), and an older result as older. A new result ends parking.

When the agent checks fail but you're fine with it, `a` (`rig accept`) writes the commit it checked to `.rig/verify-accepted`. The board then shows the step as done and the reason as `failed checks accepted`. It holds only for that result: a new run at another commit needs its own. `a` again takes it back.

In a `rig review` worktree, the board reads the `Status`, `Round` and `Tests` lines, with `walkthrough.json`'s `head`, to show each step (review plan, walk, test kit, agent checks, your verdict) as current or not for the PR's newest commit, and to name what waits on you:

| Step | Whose turn | Key |
|---|---|---|
| to review | yours: no plan yet | `p` starts the plan |
| writing plan, answering | the agent's | |
| read plan | yours: the plan is current | `p` opens it, `r` walks the code |
| building the test kit | the agent's | `t` (the test skill's key) |
| agent checking | the agent's | |
| check the kit | yours: the test kit is current | |
| waiting on author | nobody's: you submitted a review of the newest commit | |
| new commits, new replies | yours | `p` starts the next round |

### walkthrough.json (review-plan skill, optional)

The order to read the PR in, for the review tool. rig doesn't read it; it's passed along by opening the review in the worktree (`review.open` gets `opts.dir`). review.nvim shows each step as a card above its code and reopens an open review when the file changes. Steps don't need to cover every change: the rest goes under `skim` or `skip`.

```json
{
  "head": "8a820577aaf",
  "prefix": "src/charts",
  "steps": [
    {
      "title": "Line chart wires it together",
      "why": "What to check in this step.",
      "places": [
        { "path": "line-chart/utils.ts", "start": 1934, "end": 1998 },
        { "path": "common/edge-layout.ts", "start": 36, "end": 56, "side": "RIGHT", "note": "Risk 1: a note for this place." }
      ]
    }
  ],
  "skim": ["common/title-band.ts"],
  "skip": ["__test__/**", "*.def.json"]
}
```

A place can point at a file the PR doesn't change. Other fields are ignored, so a skill can add its own, like a `fix` number on a step. `side` is `RIGHT` (head, the default) or `LEFT` (base).

## rig's own files

`reviewed` (the commit you last reviewed) and `parked` (the state when you parked the worktree). Skills can ignore them.

## The plan page

`V` on the board (`rig view`) shows the plan, or a review worktree's review plan, as a page in the browser. rig builds it from the Markdown each time, into `.rig/html/`, and never reads it back, so the Markdown stays the only source. These shapes get their own layout; anything else shows as written:

- An `## Open` item is `- [ ] **<Name>.** <question ending in ?> <context>`, then its options as a numbered list (`1. **<Option>.** <what it does>`), then `(leaning: <option number>, because <why>)` and an `Answer:` line. The page shows the question, the options as cards with the agent's pick marked, and your answer or that it waits on you.
- `## How it works today` with steps as `1. **<Piece>.** <one sentence>` shows as numbered steps read top to bottom. A step that ends in `(changed by <what>)` gets a marked number and a tag naming what changes it.
- `## Fix` steps as `1. **<Name>.** <text>` show with their state: done with the last commit from `agent.md`'s Phases, building, or for a step that ends in `(only if <decision> is <option>)`, that condition. `Rejected:` lines after the list show as one line.
- `## Rounds` lists each round with its state.
- Sections keep the plan's order. Everything after `# Background` (Problem, How it works today, Fix, Tests, Decided) sits under a Background label below the decisions.
