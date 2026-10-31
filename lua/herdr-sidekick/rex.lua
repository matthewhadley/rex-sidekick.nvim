-- The same wrapper as herdr.lua, for Neovim in a Rex terminal, through the
-- `rex` CLI. Every function takes and returns what herdr.lua's does --
-- agents as `{ pane_id, tab_id, workspace_id, agent, name, cwd }`, tabs and
-- workspaces with herdr's fields -- so nothing above here knows which one it
-- has.
--
-- Rex knows terminals rather than agents: a pane holds an agent while its
-- foreground program is one (by name), its kind is that name, and its name is
-- the pane's label when someone gave it one. A Rex session is herdr's
-- workspace and a Rex window its tab; a pane is named by its block id, which
-- it keeps wherever it moves, so $REX_BLOCK never goes stale the way
-- $HERDR_PANE_ID can, and the window and session around it are looked up
-- live.
--
-- Each call is one `rex do` of a Lua script below (a few tens of ms), all
-- synchronous, as herdr.lua's are.
local M = {}

M.name = "Rex"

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
return { pane_id = r.block_ids[1], tab_id = w, workspace_id = s }
]]

-- Name a pane by its label and type `line` into its shell, then Return.
local START = [[
local a = rex.args
local s = find(a.block_id)
rex.session.set_block_label{ session_id = s, block_id = a.block_id, label = a.name }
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

---The agent in a pane from LIST, in herdr's shape, if its foreground program
---is one. The foreground decides, not the status: a `done` an agent reported
---outlives it in a shell.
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
    pane_id = pane.block_id,
    tab_id = pane.window_id,
    workspace_id = pane.session_id,
    agent = kind,
    name = not default_label(label, kind) and label or nil,
    cwd = cwd,
    agent_status = record and str(record.state) or nil,
  }
end

---@param args table
---@return table
local function list(args)
  return run(LIST, args) or {}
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

---@return table?, string?
function M.current_pane()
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
  return { pane_id = pane.block_id, tab_id = pane.window_id, workspace_id = pane.session_id }
end

---@return table[]
function M.list_agents()
  local agents = {}
  for _, pane in ipairs(list({ panes = true }).panes or {}) do
    local agent = M.agent_from(pane)
    if agent then
      table.insert(agents, agent)
    end
  end
  return agents
end

---Rex's sessions, as herdr's workspaces: numbered in Rex's order from 1.
---@return table[]
function M.list_workspaces()
  local workspaces = {}
  for i, session in ipairs(list({ panes = false }).sessions or {}) do
    table.insert(workspaces, {
      workspace_id = session.session_id,
      label = given_label(session.label, session.session_id),
      number = i,
    })
  end
  return workspaces
end

---Rex's windows, as herdr's tabs: numbered from 1 in their session, and
---labelled by their number while Rex's made-up label stands.
---@return table[]
function M.list_tabs()
  local tabs = {}
  for _, session in ipairs(list({ panes = false }).sessions or {}) do
    for j, window in ipairs(type(session.windows) == "table" and session.windows or {}) do
      table.insert(tabs, {
        tab_id = window.window_id,
        workspace_id = session.session_id,
        label = given_label(window.label, window.window_id) or tostring(j),
        number = j,
      })
    end
  end
  return tabs
end

---@param opts { direction?: "right"|"down", ratio?: number, cwd?: string, no_focus?: boolean }
---@return table?, string?
function M.split_pane(opts)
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

---Types `kind cmd...` into the pane's shell, as `herdr agent start` does, so
---the shell is left when the agent quits, and labels the pane `name`. Ready
---once the agent runs there and has reported a status, as herdr's start
---returns once the agent is up.
---@param name string
---@param kind string
---@param pane_id string
---@param cmd string[]
---@return boolean, string?
function M.agent_start(name, kind, pane_id, cmd)
  local words = { quote(kind) }
  for _, word in ipairs(cmd) do
    table.insert(words, quote(word))
  end
  local _, err = run(START, { block_id = pane_id, name = name, line = table.concat(words, " ") })
  if err then
    return false, err
  end
  local seen
  local ready = vim.wait(M.start_timeout_ms, function()
    local pane = (list({ panes = true, block_id = pane_id }).panes or {})[1]
    local agent = pane and M.agent_from(pane)
    if not agent or agent.agent ~= kind then
      return false
    end
    seen = seen or vim.uv.now()
    return agent.agent_status ~= nil or vim.uv.now() - seen >= M.report_wait_ms
  end, 250)
  if not ready then
    return false, kind .. " did not start in " .. pane_id
  end
  return true
end

---@param target string pane id
---@return boolean, string?
function M.focus_agent(target)
  local _, err = run(FOCUS, { block_id = target })
  return err == nil, err
end

---@param pane_id string
---@param text string
---@return boolean, string?
function M.send_text(pane_id, text)
  local _, err = run(SEND, { block_id = pane_id, text = text })
  return err == nil, err
end

---@param pane_id string
---@return boolean, string?
function M.submit(pane_id)
  local _, err = run(SEND, { block_id = pane_id, submit = true })
  return err == nil, err
end

return M
