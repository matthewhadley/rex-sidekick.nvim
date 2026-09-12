-- herdr-sidekick: drive a coding-agent CLI in a real herdr pane from Neovim,
-- and send file/selection references into it without submitting.
--
-- Written from scratch after two existing approaches didn't hold up:
-- folke/sidekick.nvim embeds the CLI tool in a Neovim `:terminal`, which
-- makes it invisible to herdr's agent tracking (annotate, catchup, memex,
-- herdr-topbar, `herdr agent list` -- all of it works by inspecting a
-- *pane's* foreground process, and that process is nvim, never claude, for
-- anything run inside it). UN-9BOT/sidekick_herdr tried to patch sidekick
-- into using herdr as a session backend, but it calls `herdr agent start`
-- with `--cwd`/`--no-focus` flags that don't exist on herdr 0.9.0 -- that
-- CLI now requires an existing `--pane` already at a shell prompt, plus
-- `--kind`. This plugin only ever calls the herdr CLI as it actually is.
--
-- Two independent flows:
--  - "own" agent: toggle()/send()/send_selection() work against a pane this
--    plugin opened for the current project (cached per cwd, or rediscovered
--    via `herdr agent list` if nvim was restarted).
--  - "other" agent: send_to_agent()/send_selection_to_agent() target any
--    other running herdr agent, picked from `herdr agent list` -- for
--    handing a selection to a session you didn't start from here.
--
-- No passive buffer awareness: the only channel into a pane is pasting text
-- (unsubmitted) or pressing Enter, so pushing an update on every BufEnter
-- would either pile up unsent text or spam a message per file switch.
-- send()/send_selection() give the agent a fresh reference on demand
-- instead, which it reads live off disk -- never stale, just not passive.
local Herdr = require("herdr-sidekick.herdr")

local M = {}

---@class herdr-sidekick.Tool
---@field cmd? string[]|fun(): string[] extra CLI args for the agent (e.g. `{ "--continue" }`), or a
---function returning them, evaluated at start time (for args built from live editor state, e.g. the
---current buffer). NOT the executable.
---@field name? string agent name passed to `herdr agent start`; defaults to the tool key

---@class herdr-sidekick.Opts
local defaults = {
  ---@type table<string, herdr-sidekick.Tool>
  -- Keyed by herdr agent `--kind`, which is ALSO the canonical executable
  -- herdr runs for that kind ("Supported agent kind and canonical
  -- executable", per `herdr agent start --help`) -- `cmd` is extra args for
  -- it, not the binary name again. One tool entry: toggle() uses it
  -- directly, no picker. More than one: toggle() with no explicit kind shows
  -- a chooser.
  tools = {
    claude = { cmd = {} },
  },
  direction = "right", -- pane split direction: "right" | "down"
  -- `herdr pane split --ratio` is the *original* pane's share, not the new
  -- one's -- confirmed empirically, opposite of what the flag name suggests.
  -- 0.6 here means the agent pane ends up with roughly 40%.
  ratio = 0.6,
  start_retries = 8, -- `agent start` retries while the split's shell boots
  start_retry_ms = 400,
}

M.opts = vim.deepcopy(defaults)

-- cwd -> pane_id, for whichever agent toggle()/start() most recently
-- resolved as "ours" in that project. Session-local; empty after a restart,
-- in which case find_own_agent falls back to `herdr agent list`.
M._own = {}

---@param opts? herdr-sidekick.Opts
function M.setup(opts)
  M.opts = vim.tbl_deep_extend("force", defaults, opts or {})
end

---@return string?
local function pick_kind()
  local kinds = vim.tbl_keys(M.opts.tools)
  if #kinds == 0 then
    vim.notify("herdr-sidekick: no tools configured", vim.log.levels.ERROR)
    return nil
  end
  if #kinds == 1 then
    return kinds[1]
  end
  table.sort(kinds)
  -- vim.ui.select's callback runs later (possibly async, e.g. Telescope), so
  -- callers that need the result synchronously can't use this -- toggle()
  -- below restructures around that instead of calling this directly.
  return kinds
end

---Any agent already running for this cwd, regardless of kind. Used as the
---fallback when M._own has no entry (fresh nvim session).
---@param cwd string
---@return table?
local function any_agent_for_cwd(cwd)
  for _, agent in ipairs(Herdr.list_agents()) do
    if agent.foreground_cwd == cwd or agent.cwd == cwd then
      return agent
    end
  end
  return nil
end

---Resolve "our" agent for the current project: the cached pane if it still
---exists, else any agent already running for this cwd.
---@param cwd string
---@return table?
local function find_own_agent(cwd)
  local pane_id = M._own[cwd]
  if pane_id then
    for _, agent in ipairs(Herdr.list_agents()) do
      if agent.pane_id == pane_id then
        return agent
      end
    end
    M._own[cwd] = nil -- stale: pane closed since
  end
  return any_agent_for_cwd(cwd)
end

---Split a new pane and start `kind` in it, retrying `agent start` a few
---times: the pane needs a moment to reach its shell prompt after the split,
---and `herdr agent start` requires the pane to already be there.
---@param cwd string
---@param kind string
---@param on_ready? fun(pane_id: string) called once the agent is confirmed running
function M.start(cwd, kind, on_ready)
  cwd = cwd or vim.fn.getcwd()
  local tool = M.opts.tools[kind]
  if not tool then
    vim.notify("herdr-sidekick: unknown tool `" .. tostring(kind) .. "`", vim.log.levels.ERROR)
    return
  end

  local pane, split_err = Herdr.split_pane({
    direction = M.opts.direction,
    ratio = M.opts.ratio,
    cwd = cwd,
  })
  if not pane or not pane.pane_id then
    vim.notify("herdr-sidekick: pane split failed: " .. (split_err or "no pane_id in response"),
      vim.log.levels.ERROR)
    return
  end

  -- Resolved here, not earlier: a function `cmd` builds its args from live
  -- editor state (e.g. the current buffer), which should reflect the moment
  -- the agent is actually starting, not whenever `tools` was configured.
  local cmd = type(tool.cmd) == "function" and tool.cmd() or (tool.cmd or {})

  local ok, start_err
  for _ = 1, M.opts.start_retries do
    ok, start_err = Herdr.agent_start(tool.name or kind, kind, pane.pane_id, cmd)
    if ok then
      break
    end
    vim.wait(M.opts.start_retry_ms)
  end

  if not ok then
    vim.notify("herdr-sidekick: agent start failed: " .. (start_err or "?"), vim.log.levels.ERROR)
    return
  end

  M._own[cwd] = pane.pane_id
  Herdr.focus_agent(pane.pane_id)
  if on_ready then
    -- `agent start` reports ready the instant the TUI first renders; a paste
    -- landing right then can arrive while its input handler is still
    -- settling and get truncated (seen as "only the filename" going through
    -- on a fresh start, the trailing `:12-34` dropped). A short pause here
    -- is cheap insurance -- only on the just-started path, not on send() to
    -- an agent that was already running.
    vim.wait(300)
    on_ready(pane.pane_id)
  end
end

---Reveal our agent for this project, or start one. `on_ready` fires either
---way -- immediately if one's already running, or once a freshly started one
---is confirmed up (including through the kind picker, which is async).
---@param opts? { kind?: string, on_ready?: fun(pane_id: string) }
function M.toggle(opts)
  opts = opts or {}
  local cwd = vim.fn.getcwd()

  local agent = find_own_agent(cwd)
  if agent then
    M._own[cwd] = agent.pane_id
    Herdr.focus_agent(agent.pane_id)
    if opts.on_ready then
      opts.on_ready(agent.pane_id)
    end
    return
  end

  if opts.kind then
    M.start(cwd, opts.kind, opts.on_ready)
    return
  end

  local kinds = pick_kind()
  if not kinds then
    return
  end
  if type(kinds) == "string" then
    M.start(cwd, kinds, opts.on_ready)
    return
  end
  vim.ui.select(kinds, { prompt = "Start which agent?" }, function(choice)
    if choice then
      M.start(cwd, choice, opts.on_ready)
    end
  end)
end

---A bare reference to the current file, or `path:Lstart-Lend` for a range.
---Mirrors the {file}/{line} style: the agent reads the file itself rather
---than getting the buffer pasted into its input.
---@param range? [integer, integer]
---@param full? boolean absolute path instead of cwd-relative -- needed when
---the receiving agent isn't running in this cwd, since a relative path would
---resolve against the wrong project.
---@return string?
local function reference(range, full)
  local path = vim.api.nvim_buf_get_name(0)
  if path == "" then
    return nil
  end
  local rel = vim.fn.fnamemodify(path, full and ":p" or ":.")
  if range then
    return string.format("%s:%d-%d", rel, range[1], range[2])
  end
  return rel
end

---Visual selection range from the '<,'> marks. Exits visual mode first so
---the marks are set (they otherwise only update on leaving visual mode).
---@return [integer, integer]?
local function selection_range()
  local mode = vim.fn.mode()
  if mode == "v" or mode == "V" or mode == "\22" then
    vim.cmd("normal! " .. vim.keycode("<Esc>"))
  end
  local s, e = vim.fn.line("'<"), vim.fn.line("'>")
  if s == 0 or e == 0 then
    return nil
  end
  if s > e then
    s, e = e, s
  end
  return { s, e }
end

---Send text (unsubmitted by default) to a specific pane.
---@param pane_id string
---@param opts? { text?: string, range?: [integer, integer], submit?: boolean, focus?: boolean, full_path?: boolean }
local function send_to_pane(pane_id, opts)
  opts = opts or {}
  local text = opts.text or reference(opts.range, opts.full_path)
  if not text then
    return
  end
  if not opts.submit then
    -- Leaves the cursor on a fresh line so you can start typing your own
    -- message instead of it running on right after the reference. Safe
    -- because send-text pastes literal content rather than simulating
    -- keystrokes -- the same reason colons and backticks in a reference
    -- have never triggered anything -- so an embedded newline lands as a
    -- line break in the input, not an Enter submit.
    text = text .. "\n"
  end
  Herdr.send_text(pane_id, text)
  if opts.submit then
    Herdr.submit(pane_id)
  end
  if opts.focus then
    Herdr.focus_agent(pane_id)
  end
end

---Send text (unsubmitted) to our agent for this project. If none is
---running yet, opens one first -- same picker as toggle() when more than one
---tool is configured and no `kind` is given -- then sends once it's ready.
---@param opts? { text?: string, range?: [integer, integer], submit?: boolean, focus?: boolean, kind?: string, full_path?: boolean }
function M.send(opts)
  opts = opts or {}
  local agent = find_own_agent(vim.fn.getcwd())
  if agent then
    send_to_pane(agent.pane_id, opts)
    return
  end
  M.toggle({
    kind = opts.kind,
    on_ready = function(pane_id)
      send_to_pane(pane_id, opts)
    end,
  })
end

---Send a reference for the active visual selection to our agent, opening
---one first if needed (see send()).
---@param opts? { submit?: boolean, focus?: boolean, kind?: string, full_path?: boolean }
function M.send_selection(opts)
  opts = opts or {}
  local range = selection_range()
  M.send({
    range = range,
    submit = opts.submit,
    focus = opts.focus,
    kind = opts.kind,
    full_path = opts.full_path,
  })
end

---Workspace/tab id -> label, for a readable picker entry (`herdr agent list`
---only carries the ids).
---@return table<string, string>, table<string, string>
local function label_maps()
  local workspaces, tabs = {}, {}
  for _, ws in ipairs(Herdr.list_workspaces()) do
    workspaces[ws.workspace_id] = ws.label
  end
  for _, tab in ipairs(Herdr.list_tabs()) do
    tabs[tab.tab_id] = tab.label
  end
  return workspaces, tabs
end

---@param agent table
---@param workspaces table<string, string>
---@param tabs table<string, string>
---@return string
local function describe_agent(agent, workspaces, tabs)
  local ws = workspaces[agent.workspace_id] or agent.workspace_id or "?"
  local tab = tabs[agent.tab_id] or agent.tab_id or "?"
  return string.format("%-8s [%s:%s]  %s", agent.agent or "?", ws, tab, vim.fn.fnamemodify(agent.cwd or "", ":~"))
end

---Send to any other running herdr agent: direct if exactly one candidate
---exists, otherwise a picker.
---@param opts? { text?: string, range?: [integer, integer], submit?: boolean, focus?: boolean, exclude_self?: boolean, full_path?: boolean }
function M.send_to_agent(opts)
  opts = opts or {}
  local exclude_self = opts.exclude_self
  if exclude_self == nil then
    exclude_self = true
  end
  -- A different agent isn't guaranteed to share our cwd, so a relative path
  -- could resolve against the wrong project on its end. Full path unless
  -- explicitly turned off.
  if opts.full_path == nil then
    opts.full_path = true
  end
  local own_pane = find_own_agent(vim.fn.getcwd())
  local own_pane_id = own_pane and own_pane.pane_id

  local candidates = {}
  for _, agent in ipairs(Herdr.list_agents()) do
    if not (exclude_self and agent.pane_id == own_pane_id) then
      table.insert(candidates, agent)
    end
  end

  if #candidates == 0 then
    vim.notify("herdr-sidekick: no other agents running", vim.log.levels.WARN)
    return
  end

  if #candidates == 1 then
    send_to_pane(candidates[1].pane_id, opts)
    return
  end

  local workspaces, tabs = label_maps()
  vim.ui.select(candidates, {
    prompt = "Send to which agent?",
    format_item = function(agent)
      return describe_agent(agent, workspaces, tabs)
    end,
  }, function(choice)
    if choice then
      send_to_pane(choice.pane_id, opts)
    end
  end)
end

---Send a reference for the active visual selection to another agent.
---@param opts? { submit?: boolean, focus?: boolean, exclude_self?: boolean, full_path?: boolean }
function M.send_selection_to_agent(opts)
  opts = opts or {}
  local range = selection_range()
  M.send_to_agent({
    range = range,
    submit = opts.submit,
    focus = opts.focus,
    exclude_self = opts.exclude_self,
    full_path = opts.full_path,
  })
end

return M
