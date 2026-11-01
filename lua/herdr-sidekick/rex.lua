-- Thin wrapper around the `rex` CLI: the sessions, windows and terminal
-- blocks of Neovim's Rex server, and the agents running in them. Rex's app
-- shows a window as a tab and a block as a pane, which are the words the
-- plugin uses to the user.
--
-- Rex knows terminals rather than agents: a block holds an agent while its
-- foreground program is one (by name), its kind is that name, and its name is
-- the block's label when someone gave it one. A block keeps its id wherever
-- it moves, so $REX_BLOCK never goes stale, and the window and session around
-- it are looked up live.
--
-- Each call is one `rex do` of a Lua script below (a few tens of ms), run
-- synchronously: the plugin's flows are user-initiated and fine to block on.
local M = {}

-- What every script starts with: the server's every session to hand, and a
-- way to find the session and window holding a block.
local PRELUDE = [[
local T = "com.superlogical.terminal"
-- A script hears from no session but its own until it attaches, and answers about none either.
rex.call("session.attach_all", { event_scope = "session" })
local function call(s, b, method, args)
  return rex.call("block.method", { session_id = s, block_id = b, method = method, args = args or {} })
end
local function views()
  local out = {}
  local list = rex.call("session.list") or {}
  for _, s in ipairs(list.sessions or {}) do
    local v = rex.call("session.view", { session_id = s.session_id })
    if v then table.insert(out, v) end
  end
  return out
end
local function each_block(v, fn)
  for _, w in ipairs(v.windows or {}) do
    for _, layer in ipairs(w.layers or {}) do
      for _, b in ipairs(layer.blocks or {}) do fn(w, b) end
    end
  end
end
local function find(block_id)
  for _, v in ipairs(views()) do
    local found
    each_block(v, function(w, b) if b.block_id == block_id then found = w.window_id end end)
    if found then return v.session_id, found end
  end
  error("no pane " .. block_id, 0)
end
]]

-- Every session and its windows, in order; with `panes`, every terminal too
-- (just `block_id`'s, when given), with what it runs and the status it reports.
local LIST = [[
local out = { sessions = {}, panes = {} }
for _, v in ipairs(views()) do
  local windows = {}
  for _, w in ipairs(v.windows or {}) do
    table.insert(windows, { window_id = w.window_id, label = w.label })
  end
  table.insert(out.sessions, { session_id = v.session_id, label = v.label, windows = windows })
  if rex.args.panes then
    each_block(v, function(w, b)
      if b.creator_name == T and (rex.args.block_id == nil or rex.args.block_id == b.block_id) then
        table.insert(out.panes, {
          session_id = v.session_id, window_id = w.window_id, block_id = b.block_id, label = b.label,
          status = call(v.session_id, b.block_id, "program_status"),
          process = call(v.session_id, b.block_id, "process"),
        })
      end
    end)
  end
end
return out
]]

-- A pane split off `block_id`, which keeps `ratio` of the space, running a
-- shell in `cwd`.
local SPLIT = [[
local a = rex.args
local s = find(a.block_id)
local options = {}
if a.cwd then options.cwd = a.cwd end
local r, e = rex.session.new_split{
  session_id = s,
  anchor_id = a.block_id,
  direction = a.direction,
  side = "after",
  ratio = a.ratio,
  focus = a.focus,
  layout = { block = { flavor = T .. ".shell", options = options } },
}
if r == nil then error(e, 0) end
local _, w = find(r.block_ids[1])
return { block_id = r.block_ids[1], window_id = w, session_id = s }
]]

-- Label a pane `label` and type `line` into its shell, then Return.
local START = [[
local a = rex.args
local s = find(a.block_id)
rex.session.set_block_label{ session_id = s, block_id = a.block_id, label = a.label }
local r, e = call(s, a.block_id, "write", { data = a.line .. "\r" })
if r == nil then error(e, 0) end
return { ok = true }
]]

-- Type `text` into a pane: pasted when it runs over lines, so they arrive as
-- one message rather than one each; and Return on its own when `submit`.
local SEND = [[
local a = rex.args
local s = find(a.block_id)
local r, e
if a.submit then
  r, e = call(s, a.block_id, "write", { data = "\r" })
elseif a.text:find("\n") then
  r, e = rex.call("block.event", { session_id = s, block_id = a.block_id, event = { type = "paste", payload = { text = a.text } } })
else
  r, e = call(s, a.block_id, "write", { data = a.text })
end
if r == nil then error(e, 0) end
return { ok = true }
]]

-- Focus a pane, and have the app show its session and window.
local FOCUS = [[
local b = rex.args.block_id
local s, w = find(b)
local r, e = rex.session.focus_block{ session_id = s, block_id = b }
if r == nil then error(e, 0) end
pcall(rex.client.queue, "session.select", { session_id = s, window_id = w })
return { ok = true }
]]

---Runs `script` (after PRELUDE) with `args`: what it returns, decoded, or nil
---and what went wrong.
---@param script string
---@param args table
---@return table?, string?
local function run(script, args)
  local ok, process = pcall(vim.system, { "rex", "do", "-", "--args", vim.json.encode(args) },
    { text = true, stdin = PRELUDE .. "\n" .. script })
  if not ok then
    return nil, tostring(process)
  end
  local result = process:wait()
  if result.code ~= 0 then
    local said = vim.trim(result.stderr ~= "" and result.stderr or result.stdout or "")
    said = said:gsub("^Error: ", "")
    return nil, said ~= "" and said or ("exit " .. result.code)
  end
  if vim.trim(result.stdout or "") == "" then
    return {}
  end
  local decoded_ok, decoded = pcall(vim.json.decode, result.stdout)
  if not decoded_ok or type(decoded) ~= "table" then
    return nil, "could not decode rex output: " .. result.stdout
  end
  return decoded
end

---A field that is a string, as JSON's null decodes to vim.NIL.
local function str(value)
  return type(value) == "string" and value or nil
end

---The agents known by their program's name: Claude Code and Codex by their
---name anywhere in it (as in `claude-code-wrapper-1.15.0`), the rest by the
---name alone.
local KINDS = { "claude", "codex", "opencode", "gemini" }

---@param name? string
---@return string?
function M.kind_of(name)
  name = str(name)
  if not name then
    return nil
  end
  name = name:match("[^/]*$"):gsub("^%-+", "")
  for _, kind in ipairs(KINDS) do
    if kind == "claude" or kind == "codex" then
      if name:find(kind, 1, true) then
        return kind
      end
    elseif name == kind then
      return kind
    end
  end
end

---The pane's root status record, the program's own; any other when there is
---none.
local function root_record(status)
  local records = type(status) == "table" and status.records
  if type(records) ~= "table" then
    return nil
  end
  for _, record in ipairs(records) do
    if not str(record.id) then
      return record
    end
  end
  return records[1]
end

---A label Rex gives a pane of its own accord, as against one a person gave it.
local function default_label(label, kind)
  return label == nil or label == "" or label == "shell" or label == "terminal"
    or label == "Terminal" or label == kind
end

---The agent in a pane from LIST, if its foreground program is one:
---`{ block_id, window_id, session_id, kind, name?, cwd?, status? }`. The
---foreground decides, not the status: a `done` an agent reported outlives it
---in a shell.
---@param pane table
---@return table?
function M.agent_from(pane)
  local process = type(pane.process) == "table" and pane.process or {}
  local fg = type(process.foreground) == "table" and process.foreground or nil
  local record = root_record(pane.status)
  local kind
  if fg then
    kind = M.kind_of(fg.script) or M.kind_of(fg.argv0) or M.kind_of(fg.name)
  elseif record then
    kind = M.kind_of(record.effective_app) or M.kind_of(record.app)
  end
  if not kind then
    return nil
  end
  local label = str(pane.label)
  local cwd = (fg and str(fg.cwd))
    or (type(process.ancestors) == "table" and type(process.ancestors[1]) == "table" and str(process.ancestors[1].cwd))
  return {
    block_id = pane.block_id,
    window_id = pane.window_id,
    session_id = pane.session_id,
    kind = kind,
    name = not default_label(label, kind) and label or nil,
    cwd = cwd,
    status = record and str(record.state) or nil,
  }
end

---A label, unless it is the one Rex makes up from the id (`Window c30d0d42`).
local function given_label(label, id)
  label = str(label)
  if not label or label == "" then
    return nil
  end
  local tail = label:match("^%S+ (%S+)$")
  if tail and #tail >= 8 and id:sub(-#tail) == tail then
    return nil
  end
  return label
end

---LIST's sessions, in Rex's order, each with its windows in theirs. One
---still wearing the label Rex made up is labelled by its number instead.
---@param result table
---@return table[]
local function sessions_from(result)
  local sessions = {}
  for i, session in ipairs(type(result.sessions) == "table" and result.sessions or {}) do
    local windows = {}
    for j, window in ipairs(type(session.windows) == "table" and session.windows or {}) do
      table.insert(windows, {
        window_id = window.window_id,
        label = given_label(window.label, window.window_id) or tostring(j),
      })
    end
    table.insert(sessions, {
      session_id = session.session_id,
      label = given_label(session.label, session.session_id) or tostring(i),
      windows = windows,
    })
  end
  return sessions
end

---The pane Neovim runs in: `{ block_id, window_id, session_id }`.
---@return table?, string?
function M.current_block()
  local block = vim.env.REX_BLOCK
  if (block or "") == "" then
    return nil, "not running in a Rex pane ($REX_BLOCK is not set)"
  end
  local result, err = run(LIST, { panes = true, block_id = block })
  if not result then
    return nil, err
  end
  local pane = (result.panes or {})[1]
  if not pane then
    return nil, "Rex does not know this pane (" .. block .. ")"
  end
  return { block_id = pane.block_id, window_id = pane.window_id, session_id = pane.session_id }
end

---Every agent in every session, as agent_from() has them, plus the labels of
---the session and window each is in (`session_label`, `window_label`).
---@return table[]
function M.list_agents()
  local result = run(LIST, { panes = true }) or {}
  local labels = {}
  for _, session in ipairs(sessions_from(result)) do
    labels[session.session_id] = session.label
    for _, window in ipairs(session.windows) do
      labels[window.window_id] = window.label
    end
  end
  local agents = {}
  for _, pane in ipairs(result.panes or {}) do
    local agent = M.agent_from(pane)
    if agent then
      agent.session_label, agent.window_label = labels[agent.session_id], labels[agent.window_id]
      table.insert(agents, agent)
    end
  end
  return agents
end

---Every session, in Rex's order: `{ session_id, label, windows = { { window_id,
---label } } }`, the windows in theirs.
---@return table[]
function M.list_sessions()
  return sessions_from(run(LIST, { panes = false }) or {})
end

---Split a shell off Neovim's pane: `{ block_id, window_id, session_id }`.
---@param opts { direction?: "right"|"down", ratio?: number, cwd?: string, no_focus?: boolean }
---@return table?, string?
function M.split(opts)
  local block = vim.env.REX_BLOCK
  if (block or "") == "" then
    return nil, "not running in a Rex pane ($REX_BLOCK is not set)"
  end
  return run(SPLIT, {
    block_id = block,
    direction = opts.direction == "down" and "vertical" or "horizontal",
    ratio = opts.ratio or 0.5,
    cwd = opts.cwd,
    focus = not opts.no_focus,
  })
end

---A word for a POSIX shell: single-quoted, unless it needs none.
---@param word string
---@return string
local function quote(word)
  if word:match("^[%w%-_./=:@,+]+$") then
    return word
  end
  return "'" .. word:gsub("'", [['\'']]) .. "'"
end

-- How long a new agent has to come up, and to report itself once up before
-- it is taken as ready anyway: one that reports no status never will.
M.start_timeout_ms = 60000
M.report_wait_ms = 10000

---Types `kind cmd...` into the pane's shell, so the shell is left when the
---agent quits, and labels the pane `label`. Ready once the agent runs there
---and has reported a status.
---@param block_id string
---@param kind string
---@param cmd string[]
---@param label string
---@return boolean, string?
function M.start_agent(block_id, kind, cmd, label)
  local words = { quote(kind) }
  for _, word in ipairs(cmd) do
    table.insert(words, quote(word))
  end
  local _, err = run(START, { block_id = block_id, label = label, line = table.concat(words, " ") })
  if err then
    return false, err
  end
  local seen
  local ready = vim.wait(M.start_timeout_ms, function()
    local pane = (run(LIST, { panes = true, block_id = block_id }) or { panes = {} }).panes[1]
    local agent = pane and M.agent_from(pane)
    if not agent or agent.kind ~= kind then
      return false
    end
    seen = seen or vim.uv.now()
    return agent.status ~= nil or vim.uv.now() - seen >= M.report_wait_ms
  end, 250)
  if not ready then
    return false, kind .. " did not start in " .. block_id
  end
  return true
end

---Focus a pane, showing its session and window.
---@param block_id string
---@return boolean, string?
function M.focus(block_id)
  local _, err = run(FOCUS, { block_id = block_id })
  return err == nil, err
end

---@param block_id string
---@param text string
---@return boolean, string?
function M.send_text(block_id, text)
  local _, err = run(SEND, { block_id = block_id, text = text })
  return err == nil, err
end

---@param block_id string
---@return boolean, string?
function M.submit(block_id)
  local _, err = run(SEND, { block_id = block_id, submit = true })
  return err == nil, err
end

return M
