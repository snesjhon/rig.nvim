-- Folder watchers for the board, so it reads a worktree again when one of its
-- files changes instead of on a short timer.
local M = {}

-- Watches folder `path` and calls on_change(name) on the main loop with the
-- changed entry's name, relative to `path`. A folder rather than a file,
-- since many writers replace a file, and a watch on the old one stops firing.
-- opts.recursive also covers subfolders, where the OS supports it. Returns a
-- function that stops the watch, or nil when the folder can't be watched,
-- such as one that doesn't exist yet.
function M.folder(path, on_change, opts)
  if not vim.uv.fs_stat(path) then return nil end
  local handle = vim.uv.new_fs_event()
  if not handle then return nil end
  local ok = handle:start(path, { recursive = opts and opts.recursive or false }, function(err, name)
    if err or not name then return end
    vim.schedule(function() on_change(name) end)
  end)
  if not ok then
    handle:close()
    return nil
  end
  return function()
    if not handle:is_closing() then
      handle:stop()
      handle:close()
    end
  end
end

-- Returns a function(key) that calls fn(key) once calls for that key have
-- stopped for `ms`, since one step of a skill often writes several files.
function M.settle(ms, fn)
  local timers = {}
  return function(key)
    local t = timers[key]
    if not t then
      t = assert(vim.uv.new_timer())
      timers[key] = t
    end
    t:start(ms, 0, vim.schedule_wrap(function()
      t:close()
      timers[key] = nil
      fn(key)
    end))
  end
end

-- The git folder of the worktree at `dir` and the repo's shared folder, read
-- from the .git file a linked worktree has (or the .git folder of the main
-- one). Nil when `dir` isn't the top of a git worktree.
function M.git_dirs(dir)
  local dotgit = vim.fs.joinpath(dir, ".git")
  local stat = vim.uv.fs_stat(dotgit)
  if not stat then return nil end
  if stat.type == "directory" then return dotgit, dotgit end
  local f = io.open(dotgit)
  if not f then return nil end
  local gitdir = (f:read("*a") or ""):match("gitdir: ([^\n]+)")
  f:close()
  if not gitdir then return nil end
  if not vim.startswith(gitdir, "/") then gitdir = vim.fs.joinpath(dir, gitdir) end
  gitdir = vim.fs.normalize(gitdir)
  local common = gitdir
  f = io.open(vim.fs.joinpath(gitdir, "commondir"))
  if f then
    local rel = vim.trim(f:read("*a") or "")
    f:close()
    if rel ~= "" then
      common = vim.startswith(rel, "/") and rel or vim.fs.joinpath(gitdir, rel)
      common = vim.uv.fs_realpath(common) or vim.fs.normalize(common)
    end
  end
  return gitdir, common
end

return M
