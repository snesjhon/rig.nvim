# rig

Run several coding tasks side by side from Neovim: one git worktree, terminal session, and agent per task, and a board that shows whose turn each one is.

- **Worktrees.** `rig ticket ABC-123` makes a worktree and session for the ticket and starts your agent skill in it. `rig review <PR URL>` does the same for a teammate's PR, without an agent.
- **Board.** `rig dash` lists every worktree with its steps (plan, build, self-review, push, your review, tests, verify, ready), what waits on you and the key that does it. Space opens the selected one's page: its commits, each step pinned to the commit it covers so work done on an older commit stands out, the steps as they stand at HEAD, and recent activity. Tab shows Runs. The key bar shows only the keys for the selected worktree's next step, n starts a new ticket, review, adopted PR or plain worktree, and ? lists every key by what it's for.

Sessions come from [mux](https://github.com/snesjhon/mux.nvim), which rig builds on: each worktree gets its own mux session through rig's session source.

rig ships no skills. You write them for your tracker and repo, and the config says which skill each repo uses. They talk to rig through the files described in [docs/contract.md](docs/contract.md).

## Install

Needs [mux](https://github.com/snesjhon/mux.nvim), nvim 0.12 or later, git, gh, and the claude CLI.

```lua
-- in your nvim config
vim.pack.add({ "https://github.com/snesjhon/mux.nvim", "https://github.com/snesjhon/rig.nvim" })
```

rig finds mux through the `mux` command on PATH (`mux setup` links it), else next to it, as `vim.pack` puts them. Add rig's session source to the mux config, so mux lists and starts worktree sessions:

```lua
-- ~/.config/mux/config.lua
sources = { ["rig.source"] = "~/.local/share/nvim/site/pack/core/opt/rig.nvim" },
```

Then run `rig setup` once, from the plugin's `bin/rig`:

```sh
~/.local/share/nvim/site/pack/core/opt/rig.nvim/bin/rig setup
```

It checks the tools above and the mux config, links `rig` into `~/.local/bin`, and asks before adding its hooks to `~/.claude/settings.json`. The hooks tell the board whether Claude is working or waiting on you. Running it again changes nothing.

For zsh completion, add the plugin's `zsh` folder to `fpath`:

```zsh
(( $+commands[rig] )) && fpath=(${commands[rig]:A:h:h}/zsh $fpath)
```

## Config

`~/.config/rig/config.lua` (or `$RIG_CONFIG`). Repos are keyed by the name of their mux session, whose folder is the repo. A `config.local.lua` next to it is merged in by repo name, for repos you keep out of a shared config. It can be a link to a file in another repo.

```lua
return {
  repos = {
    app = {                                  -- the mux session for ~/Developer/app
      worktrees = "~/Developer/app-trees",   -- one session per worktree, made here
      copy = { "build/modules" },            -- ignored files each new worktree needs, or a
                                             -- function(dir) returning them for that checkout
      on_stop = "./dev-server stop",         -- runs in the worktree when park or rm stops its session
      runs = {                               -- long commands each worktree runs, on the Runs page
        { "build", "./build.sh", key = "b" },  -- name of the mux run tab the command opens, command, key
        { "server", "./dev-server start", key = "s", stop = "./dev-server stop", status = "./dev-server port" },
      },
      skills = {
        ticket = "/gh-ticket",               -- rig ticket <id>
        adopt = "/gh-ticket adopt",          -- rig adopt <PR URL>
        apply = "/gh-ticket apply",          -- send your review to the agent
        resolve = { "/gh-ticket resolve", needs = "pr-open" }, -- fix the conflicts rig rebase hits
        replan = "/gh-ticket replan",        -- rig replan: reread the ticket, rewrite the plan
        ["review-plan"] = "/gh-pr-review",   -- plan a review of a teammate's PR
        test = { "/gh-ticket test", needs = "pr-open", key = "t", desc = "build and test" },
      },
    },
  },
  -- How the board opens a code review. Optional.
  review = {
    open = function(opts) end, -- opts.dir, opts.pr, opts.on_submit(head)
  },
}
```

Worktree sessions get their repo session's tabs, and the agent runs in the first one. See `lua/rig/config.lua` for every field. A skill with a name of its own (`test` above) is also a command: `rig test [worktree]`. `needs` keeps it from running before the plan reaches that status, and `key` puts it on the board.

## The board in a float

Point mux's float at the board, and its float key shows or hides it over the current tab:

```lua
-- ~/.config/mux/config.lua
float = { "rig", "dash", "--float" },
```

Runs (Tab) lists each worktree's runs from the config, such as a build, a server, and an app that connects to it, and how each stands: running (with what its `status` command prints, such as the port), failed, done, or stopped. h and l pick a run, each run's key starts it, x stops the picked one, and ⏎ shows its tab. Each run's command opens a mux run tab of the worktree's session named after the run (mux's `open_tab` with `{ run = true }`). The tab closes when the command succeeds or is stopped and stays open when it fails, so the error is there to read. On the Runs page only these keys work, so a board key such as d (remove the worktree) can't fire by mistake.

On the board and the detail page, ⏎ jumps to the session, the item's key does its action, Space opens its page, Esc goes back, Tab switches between the board and Runs, n starts something new, and ? lists every key.

## Commands

```
New worktrees. On the board, n opens a menu of these: t ticket, r review, a adopt, w new.
rig ticket <id|URL> [-n name | -b branch] [--on <PR URL>] [notes...]
rig review <PR URL> [-n name]     open the code review of a teammate's PR, making its worktree first
rig adopt <PR URL> [-n name] [notes...]
rig new <branch> [base]           worktree and session, no agent

rig dash                          the board

On a worktree, by default the one this shell is in. Each is also a board key:
rig plan [name]                   p  open the plan (the review plan when reviewing)
rig update [name]                 u  bring the PR's new commits and comments into the plan (review plan when reviewing)
rig rebase [name]                 b  bring your PR up to date with its base: rebase and push a draft, merge a ready PR for you to push
rig replan [name]                 P  reread the ticket and rewrite the plan; a branch stacked on a merged PR moves onto its base first
rig review [name]                 r  open the code review
rig mark [name]                   m  mark the code reviewed
rig accept [name]                 a  accept a failed verify, so it counts as done (again to undo)
rig pr [name]                     o  open the PR in the browser
rig ready [name]                  y  mark your draft PR ready for review
rig apply [name]                  s  send your review to the agent
rig park [name]                   x  stop the session and hide it until something changes
rig rm [name]                     d  stop the session, remove the worktree, keep the branch
rig <skill> [name] [PR URL]       run a skill from the config

rig setup | hook
```

Moving between sessions, restarting and stopping them is mux's (`mux`, `mux restart`, `mux kill`).

Inside a session, `rig plan` and `rig review` open in tabs named `plan` and `review`, which close when you quit their nvim. Running one again goes back to its tab.

Inside nvim, `:Rig <command>` runs the same commands, and `:Rig dash` opens the board in a tab.
