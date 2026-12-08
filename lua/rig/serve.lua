-- `rig serve [name]`: the worktree's plan as a page you can answer, served on
-- 127.0.0.1 until you approve it or ask for a rework. It runs in a tab of the
-- worktree's session (E on the board), so you can see it is running; it stops
-- after the answer is written, or after 30 minutes without a request.
--
-- Answers go into plan.md as you would type them: each decision's Answer line,
-- then the Status line, which is what wakes the agent. The page carries a hash
-- of the plan's Open section, and nothing is written when the plan changed
-- since the page was built.
local files = require("rig.files")
local html = require("rig.html")
local M = {}

local idle_limit = 30 * 60 * 1000

-- Lines of plan.md in Open's top-level items: each { first, last, answer },
-- line numbers into `lines`, answer the item's Answer line if it has one.
local function open_items(lines)
  local start
  for i, l in ipairs(lines) do
    if l:match("^## Open%s*$") then start = i break end
  end
  if not start then return {} end
  local list = {}
  for i = start + 1, #lines do
    local l = lines[i]
    if l:match("^#") then break end
    if l:match("^[-*] ") or l:match("^%d+[.)] ") then
      table.insert(list, { first = i, last = i })
    elseif list[#list] and (l:match("^%s") or l == "") then
      if l ~= "" then list[#list].last = i end
      if l:match("^%s+Answer:") then list[#list].answer = i end
    elseif l ~= "" then
      break
    end
  end
  return list
end

-- Writes `answers` (one { option, name, note } per open decision, in order)
-- and Status `status` into worktree `dir`'s plan. Returns nil, or an error
-- and whether it is because the plan changed.
function M.write(dir, version, answers, status)
  if status ~= "approved" and status ~= "rework" then return "unknown status " .. tostring(status) end
  local text = files.read(dir, "plan.md")
  if not text then return "no plan" end
  if html.version(text) ~= version then return "the plan changed since this page opened", true end
  local lines = vim.split(text, "\n", { plain = true })
  local items = open_items(lines)
  -- From the last item up, so inserted lines don't move the ones still to do.
  for k = #items, 1, -1 do
    local a = answers[k] or {}
    local note = vim.trim((a.note or ""):gsub("%s*\n%s*", " "))
    local pick = a.option and (a.option .. (a.name and a.name ~= "" and (", " .. a.name) or "") .. ".") or nil
    local value = vim.trim((pick or "") .. " " .. note)
    local it = items[k]
    if it.answer then
      local indent = lines[it.answer]:match("^(%s*)")
      lines[it.answer] = indent .. "Answer: " .. value
    elseif value ~= "" then
      table.insert(lines, it.last + 1, "  Answer: " .. value)
    end
  end
  local replaced = false
  for i, l in ipairs(lines) do
    if l:match("^Status: ") then
      lines[i] = "Status: " .. status
      replaced = true
      break
    end
  end
  if not replaced then return "the plan has no Status line" end
  local ok, err = pcall(files.write, dir, "plan.md", table.concat(lines, "\n"))
  if not ok then return tostring(err) end
end

local function respond(client, code, kind, body, extra)
  local reason = ({ [200] = "OK", [400] = "Bad Request", [403] = "Forbidden", [404] = "Not Found", [409] = "Conflict", [500] = "Error" })[code]
  local head = {
    ("HTTP/1.1 %d %s"):format(code, reason),
    "Content-Type: " .. kind,
    "Content-Length: " .. #body,
    "Cache-Control: no-store",
    "Connection: close",
  }
  vim.list_extend(head, extra or {})
  client:write(table.concat(head, "\r\n") .. "\r\n\r\n" .. body, function()
    client:shutdown(function() client:close() end)
  end)
end

-- One request from `data`, once it is all there: method, path, query, headers
-- and body. Nil while more is to come.
local function parse(data)
  local head_end = data:find("\r\n\r\n", 1, true)
  if not head_end then return nil end
  local head = data:sub(1, head_end - 1)
  local method, target = head:match("^(%u+) (%S+) HTTP/1%.%d")
  local headers = {}
  for k, v in head:gmatch("\r\n([^:\r\n]+):%s*([^\r\n]*)") do headers[k:lower()] = v end
  local len = tonumber(headers["content-length"] or "0") or 0
  local body = data:sub(head_end + 4)
  if #body < len then return nil end
  local path, query = (target or ""):match("^([^?]*)%??(.*)$")
  return { method = method, path = path, query = query, headers = headers, body = body:sub(1, len) }
end

function M.run(args)
  local t = require("rig.actions").target(args[1])
  local cli = require("mux.cli")
  if not files.read(t.dir, "plan.md") then cli.fail("rig: no plan yet in " .. (t.name or t.dir)) end
  local name = t.name or vim.fs.basename(t.dir)
  local prefix = "rig · " .. name
  local token = vim.text.hexencode(vim.uv.random(16))
  local server = vim.uv.new_tcp()
  assert(server:bind("127.0.0.1", 0))
  local port = server:getsockname().port
  local host = "127.0.0.1:" .. port
  local url = ("http://%s/?t=%s"):format(host, token)
  local done, last = false, vim.uv.now()

  local function allowed(req)
    if req.headers.host ~= host then return false end
    local q = req.query:match("t=(%x+)")
    local c = (req.headers.cookie or ""):match("rig=(%x+)")
    return q == token or c == token
  end

  local function handle(req, client)
    last = vim.uv.now()
    if not req.method or not allowed(req) then return respond(client, 403, "text/plain", "forbidden") end
    if req.method == "GET" and req.path == "/" then
      local page, err = html.page(t.dir, "plan.md", prefix, true)
      if not page then return respond(client, 500, "text/plain", err) end
      return respond(client, 200, "text/html; charset=utf-8", page,
        { ("Set-Cookie: rig=%s; HttpOnly; SameSite=Strict; Path=/"):format(token) })
    end
    if req.method == "GET" and req.path:match("^/[%w%-_/]+%.html$") and not req.path:find("..", 1, true) then
      -- Rounds and other pages the plan links to, built when the plan was.
      local f = io.open(files.path(t.dir, "html" .. req.path))
      if not f then return respond(client, 404, "text/plain", "not found") end
      local body = f:read("*a")
      f:close()
      return respond(client, 200, "text/html; charset=utf-8", body)
    end
    if req.method == "POST" and req.path == "/submit" then
      local ok, data = pcall(vim.json.decode, req.body)
      if not ok or type(data) ~= "table" then return respond(client, 400, "text/plain", "bad request") end
      local err, changed = M.write(t.dir, data.version, data.answers or {}, data.status)
      if err then return respond(client, changed and 409 or 500, "text/plain", err) end
      respond(client, 200, "application/json", '{"ok":true}')
      cli.say(("rig: wrote your answers, Status: %s"):format(data.status))
      vim.defer_fn(function() done = true end, 300)
      return
    end
    respond(client, 404, "text/plain", "not found")
  end

  server:listen(16, function(e)
    if e then return end
    local client = vim.uv.new_tcp()
    server:accept(client)
    local data = ""
    client:read_start(function(rerr, chunk)
      if rerr or not chunk then return client:close() end
      data = data .. chunk
      if #data > 1024 * 1024 then return client:close() end
      local req = parse(data)
      if req then
        client:read_stop()
        vim.schedule(function() handle(req, client) end)
      end
    end)
  end)

  local function open()
    local view = (require("rig.config").get().view or {}).open
    if view then
      local ok, err = pcall(view, { file = url, url = url, title = prefix .. " · plan" })
      if not ok then cli.say("rig: view.open: " .. tostring(err)) end
    else
      vim.ui.open(url)
    end
  end
  open()
  cli.say(("rig: answering %s's plan at %s\nEnter opens the page again; Ctrl-C stops."):format(name, url))

  -- Enter in this tab opens the page again (E on the board types it).
  local stdin = vim.uv.new_pipe(false)
  if stdin and stdin:open(0) then
    stdin:read_start(function(_, chunk)
      if chunk and chunk:find("[\r\n]") then vim.schedule(open) end
    end)
  end

  vim.wait(math.huge, function()
    return done or vim.uv.now() - last > idle_limit
  end, 200)
  if not done then cli.say("rig: stopped after 30 minutes without a request") end
  os.exit(0)
end

return M
