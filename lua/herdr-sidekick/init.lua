-- herdr-sidekick: drive a coding-agent CLI in a real herdr pane from Neovim,
-- with ability to send file/selection references and annotaions. In Rex too:
-- what follows says herdr, and rex.lua answers the same questions in herdr's
-- terms (see mux.lua).
--
-- The agent runs in its own herdr pane rather than a Neovim `:terminal`,
-- because herdr's agent tracking (annotate, catchup, memex, herdr-topbar,
-- `herdr agent list`) works by inspecting a *pane's* foreground process --
-- embedding the CLI inside nvim's terminal would make that process nvim,
-- never claude, so none of that tracking would see it. This plugin only
-- ever calls the herdr CLI as it actually is: `herdr agent start` requires
-- an existing `--pane` already at a shell prompt, plus `--kind`.
--
-- Two independent flows:
--  - sidekick agent: start_sidekick_agent_pane()/send()/send_selection()/prompt()
--    target whichever agent(s) are running in the same herdr *tab* as this
--    Neovim pane -- always where `M.start` actually puts a freshly started
--    one, since `Herdr.split_pane` splits off the current pane. Resolved
--    live from `herdr agent list` on every call (via `herdr pane current`
--    for this tab_id); no session cache, so it's correct across a Neovim
--    restart or after panes open or close elsewhere. A tab with more than
--    one matching agent (e.g. both claude and codex started there) shows a
--    picker rather than guessing.
--  - "other" agent: send_to_agent()/send_selection_to_agent() target any
--    other running herdr agent (any agent NOT in this tab), picked from
--    `herdr agent list` -- for handing a selection to a session you didn't
--    start from here.
--
-- No passive buffer awareness: the only channel into a pane is pasting text
-- (unsubmitted) or pressing Enter, so pushing an update on every BufEnter
-- would either pile up unsent text or spam a message per file switch.
-- send()/send_selection() give the agent a fresh reference on demand
-- instead, which it reads live off disk -- never stale, just not passive.
--
-- A third flow sits on top of "sidekick"/"other" rather than beside them:
-- annotate()/annotation_list()/send_annotations()/send_annotations_to_agent()
-- (backed by annotate.lua, which knows nothing about herdr/agents itself)
-- let several comments build up across different spots before sending
-- anything, then hand them all to send()/send_to_agent() as one batch.
--
-- And one in the other direction: show.lua lets the agent point Neovim at
-- code (show_next()/show_prev()/show_clear()/show_instructions() below).
-- herdr.lua or rex.lua, by the multiplexer Neovim runs in (see mux.lua). Both
-- speak herdr's terms -- workspaces, tabs, panes -- so the rest of this file
-- is written in them.
local Herdr = require("herdr-sidekick.mux")
local Annotate = require("herdr-sidekick.annotate")
local Show = require("herdr-sidekick.show")

local M = {}

-- The repository root: bin/ and skills/ are found relative to it.
local plugin_root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")

-- Forward-declared: M.setup() below needs to reference it before its actual
-- definition further down (once default_agent and the agent-listing helpers
-- it uses are in scope) -- a plain `local` here captures the right upvalue
-- slot; the real assignment later is a bare `auto_assign_default = ...`,
-- not `local function`, which would instead shadow this with a new local.
local auto_assign_default

-- Our floating windows' titles/footers use these dedicated groups instead of
-- passing a plain string (which defaults to "FloatTitle"/"FloatFooter"):
-- those are typically bold (often linked to "Title"), and overriding them
-- globally would debold every OTHER plugin's floating window title too (LSP
-- hover, diagnostics, ...). Resolving the colorscheme's own FloatTitle/
-- FloatFooter colors first and just clearing `bold` keeps ours matching the
-- theme otherwise. Names are shared, global vim state -- annotate.lua's
-- floats reference them by string with no need to require this module.
local function define_float_highlights()
  for base, ours in pairs({ FloatTitle = "HerdrSidekickFloatTitle", FloatFooter = "HerdrSidekickFloatFooter" }) do
    local resolved = vim.api.nvim_get_hl(0, { name = base, link = false })
    vim.api.nvim_set_hl(0, ours, vim.tbl_extend("force", resolved, { bold = false }))
  end
end
define_float_highlights()
-- Otherwise a runtime `:colorscheme` change would leave these stale.
vim.api.nvim_create_autocmd("ColorScheme", { callback = define_float_highlights })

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
  -- it, not the binary name again. One tool entry: start_sidekick_agent_pane() uses
  -- it directly, no picker. More than one: start_sidekick_agent_pane() with no
  -- explicit kind shows a chooser.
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
  -- Gap between pasting text and sending the Enter that submits it, when
  -- submitting at all. Some agent CLIs' input handlers need a moment to
  -- digest a longer paste before they're ready for the next keystroke --
  -- confirmed for real with codex (a submit landing right after the paste
  -- went unsubmitted, though pressing Enter manually moments later worked
  -- fine); claude hasn't shown the same issue, but the delay is cheap
  -- enough to apply unconditionally rather than needing to know which kind
  -- is on the other end.
  submit_delay_ms = 200,
  -- Silently pre-assign a default_agent at setup() -- see
  -- auto_assign_default() below -- instead of leaving it unset until
  -- <leader>ad or the first send()'s chooser. Off by default: unlike this
  -- plugin's other options, this one takes an action (herdr CLI calls) at
  -- startup rather than just being read later, so it's opt-in.
  auto_assign_default = false,
  -- Agent skills directories (e.g. "~/.claude/skills") to link the
  -- herdr-sidekick-show skill into at setup(). Off by default for the same
  -- reason: it writes outside Neovim's own directories.
  ---@type string|string[]|false
  install_skill = false,
}

M.opts = vim.deepcopy(defaults)

local SKILL = "herdr-sidekick-show"

---Symlink skills/herdr-sidekick-show into each directory, so the skill
---follows this checkout as it updates. A link left by another copy of the
---plugin is repointed at this one; anything else already at that name is
---left alone.
---@param dirs string|string[]
function M.install_skill(dirs)
  local source = plugin_root .. "/skills/" .. SKILL
  for _, dir in ipairs(type(dirs) == "table" and dirs or { dirs }) do
    local target = vim.fs.normalize(dir) .. "/" .. SKILL
    local stat = vim.uv.fs_lstat(target)
    local link = stat and stat.type == "link" and vim.uv.fs_readlink(target)
    if stat and not (link and link:match("/skills/" .. vim.pesc(SKILL) .. "$")) then
      vim.notify("herdr-sidekick: not replacing " .. target .. ", which it didn't create", vim.log.levels.WARN)
    elseif link ~= source then
      if link then
        os.remove(target)
      end
      vim.fn.mkdir(vim.fs.dirname(target), "p")
      local ok, err = vim.uv.fs_symlink(source, target)
      if not ok then
        vim.notify("herdr-sidekick: could not link " .. target .. ": " .. err, vim.log.levels.WARN)
      end
    end
  end
end

---@param opts? herdr-sidekick.Opts
function M.setup(opts)
  M.opts = vim.tbl_deep_extend("force", defaults, opts or {})
  if M.opts.install_skill then
    M.install_skill(M.opts.install_skill)
  end
  if M.opts.auto_assign_default then
    -- Deferred rather than run inline here: these are several blocking
    -- herdr CLI round-trips (vim.system():wait() each), which would
    -- otherwise add to Neovim's own synchronous startup time.
    vim.schedule(auto_assign_default)
  end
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
  -- callers that need the result synchronously can't use this --
  -- start_sidekick_agent_pane() below restructures around that instead of calling
  -- this directly.
  return kinds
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

---Resolves Herdr.current_pane(), centralizing the "couldn't resolve current
---pane" notification every call site otherwise repeated on its own. `level`
---controls whether/how loudly a failure is reported -- nil stays silent
---(auto_assign_default's best-effort startup check, which just gives up
---rather than erroring at Neovim launch).
---@param level? integer vim.log.levels
---@return table?
local function resolve_current_pane(level)
  local pane, err = Herdr.current_pane()
  if not pane or not pane.tab_id then
    if level then
      vim.notify("herdr-sidekick: couldn't resolve current pane: " .. (err or "no tab_id in response"), level)
    end
    return nil
  end
  return pane
end

---@param agent table
---@param workspaces table<string, string>
---@param tabs table<string, string>
---@return string
local function describe_agent(agent, workspaces, tabs)
  local ws = workspaces[agent.workspace_id] or agent.workspace_id or "?"
  local tab = tabs[agent.tab_id] or agent.tab_id or "?"
  return string.format("%-8s %s  [%s:%s]  %s", agent.agent or "?", agent.name or "",
    ws, tab, vim.fn.fnamemodify(agent.cwd or "", ":~"))
end

-- The explicitly-assigned default sidekick agent (M.assign_default_agent(),
-- `<leader>ad`), if any -- takes over send()'s resolution entirely once set
-- (see there), in place of the tab-scoped lookup below. Holds one entry
-- from `herdr agent list`; re-validated fresh against that list on every
-- send() rather than trusted as a cache, since the pane it names can close
-- at any time.
local default_agent

---Every assignment of default_agent goes through here, so the show channel's
---registry always knows which Neovim this agent's show calls belong to.
---Registering is a local file write, not a message to the agent, so it is
---safe even on auto_assign_default's silent path.
---@param agent table
local function set_default_agent(agent)
  default_agent = agent
  Show.register(agent.pane_id)
end

---Shows a picker over every currently running agent (any tab/workspace --
---unlike resolve_tab_agent() below, deliberately not scoped to this Neovim
---pane's own tab, since the whole point is being able to pin one that
---isn't necessarily here) and assigns the choice as default_agent. Skips
---the picker when there's only one candidate, same as elsewhere in this
---plugin. `on_done` fires with the chosen agent, or nil if there was
---nothing to choose from or the picker was cancelled.
---@param on_done? fun(agent: table?)
local function pick_default_agent(on_done)
  local candidates = Herdr.list_agents()
  if #candidates == 0 then
    vim.notify("herdr-sidekick: no agents running to assign as default", vim.log.levels.WARN)
    if on_done then
      on_done(nil)
    end
    return
  end
  if #candidates == 1 then
    set_default_agent(candidates[1])
    vim.notify("herdr-sidekick: default agent set", vim.log.levels.INFO)
    if on_done then
      on_done(default_agent)
    end
    return
  end
  local workspaces, tabs = label_maps()
  vim.ui.select(candidates, {
    prompt = "Assign default sidekick agent",
    format_item = function(agent)
      local marker = (default_agent and agent.pane_id == default_agent.pane_id) and "* " or "  "
      return marker .. describe_agent(agent, workspaces, tabs)
    end,
  }, function(choice)
    if choice then
      set_default_agent(choice)
    end
    if on_done then
      on_done(choice)
    end
  end)
end

---Resolves a usable default agent for send(): default_agent itself if
---still running (re-checked fresh, never trusted as a cache); otherwise a
---combined chooser -- start a new one in this tab (adopting it as the new
---default once ready, via start_sidekick_agent_pane() -- which reveals
---rather than duplicating if this tab already has one) or pick one of
---every other currently running agent (any tab/workspace) to become the
---new default instead. Nothing happens if that chooser is cancelled.
---`on_agent` fires once a default is resolved, one way or another.
---@param kind? string only relevant to the "start a new one" branch
---@param on_agent fun(agent: table)
---@param on_cancel? fun()
local function resolve_default_agent(kind, on_agent, on_cancel)
  if default_agent then
    for _, agent in ipairs(Herdr.list_agents()) do
      if agent.pane_id == default_agent.pane_id then
        on_agent(agent)
        return
      end
    end
    default_agent = nil
  end

  local start_new = {} -- sentinel table, distinct from any real agent entry
  local items = { start_new }
  for _, agent in ipairs(Herdr.list_agents()) do
    table.insert(items, agent)
  end

  local workspaces, tabs = label_maps()
  vim.ui.select(items, {
    prompt = "No default sidekick agent -- start one or pick one",
    format_item = function(item)
      if item == start_new then
        return "+ New agent in this tab"
      end
      return describe_agent(item, workspaces, tabs)
    end,
  }, function(choice)
    if not choice then
      if on_cancel then on_cancel() end
      return
    end
    if choice ~= start_new then
      set_default_agent(choice)
      on_agent(choice)
      return
    end
    M.start_sidekick_agent_pane({
      kind = kind,
      -- start_sidekick_agent_pane() itself already sets default_agent to
      -- the full agent record before this fires -- just read it back.
      on_ready = function()
        on_agent(default_agent)
      end,
      on_cancel = on_cancel,
    })
  end)
end

---Silently pre-assigns default_agent at setup() (opts.auto_assign_default),
---without any chooser -- only in unambiguous cases, on the theory that
---guessing wrong here is worse than just leaving it for <leader>ad or the
---normal first-send() chooser:
---1. Exactly one agent already running in this Neovim pane's own tab.
---2. Failing that, exactly one agent running in the *first* other tab of
---   this pane's workspace -- "first" meaning lowest `number` (herdr's own
---   raw per-tab creation-order counter) among tabs other than this pane's
---   own. Deliberately not `label`: that's an arbitrary, freely-renamed
---   string (a workspace-manager-style layout might rename every tab to
---   something semantic), not something to pattern-match against. This
---   pane's own tab is excluded from the candidates outright rather than
---   just checked afterward -- mode 1 above already ruled it out, and
---   `number` alone doesn't reliably avoid landing back on it (confirmed
---   for real: a Neovim pane's tab can have a *lower* number than another
---   tab in the same workspace, if it simply happened to be created first).
---Zero or multiple candidates at either step: left alone.
auto_assign_default = function()
  local pane = resolve_current_pane()
  if not pane then
    return
  end

  ---@param tab_id string
  ---@return table[]
  local function agents_in_tab(tab_id)
    local matches = {}
    for _, agent in ipairs(Herdr.list_agents()) do
      if agent.tab_id == tab_id then
        table.insert(matches, agent)
      end
    end
    return matches
  end

  local same_tab = agents_in_tab(pane.tab_id)
  if #same_tab == 1 then
    set_default_agent(same_tab[1])
    return
  end
  if #same_tab > 1 or not pane.workspace_id then
    return
  end

  local first_tab_id, first_number
  for _, tab in ipairs(Herdr.list_tabs()) do
    if tab.workspace_id == pane.workspace_id and tab.tab_id ~= pane.tab_id
        and (not first_number or tab.number < first_number) then
      first_tab_id, first_number = tab.tab_id, tab.number
    end
  end
  if not first_tab_id then
    return
  end

  local first_tab_agents = agents_in_tab(first_tab_id)
  if #first_tab_agents == 1 then
    set_default_agent(first_tab_agents[1])
  end
end

---Resolve "our" agent(s): whichever agent(s) are running in the same herdr
---tab as this Neovim pane. Re-derived from `herdr agent list` every call --
---no session cache -- so it's correct even across a Neovim restart or after
---panes open/close elsewhere in that tab. When `kind` is given, only agents
---of that kind count as candidates.
---
---Exactly one candidate: `on_found` fires with it directly. More than one
---(e.g. both claude and codex toggled in this tab): a picker, same pattern
---as send_to_agent()'s -- `on_found` fires with the choice, or nothing
---happens if the picker is cancelled (deliberately NOT falling through to
---`on_none`, which would otherwise start yet another agent the user didn't
---ask for). Zero candidates: `on_none` fires, if given.
---@param tab_id string
---@param kind? string
---@param on_found fun(agent: table)
---@param on_none? fun()
---@param on_cancel? fun()
local function resolve_tab_agent(tab_id, kind, on_found, on_none, on_cancel)
  local candidates = {}
  for _, agent in ipairs(Herdr.list_agents()) do
    if agent.tab_id == tab_id and (not kind or agent.agent == kind) then
      table.insert(candidates, agent)
    end
  end

  if #candidates == 0 then
    if on_none then
      on_none()
    end
    return
  end
  if #candidates == 1 then
    on_found(candidates[1])
    return
  end

  local workspaces, tabs = label_maps()
  vim.ui.select(candidates, {
    prompt = "Which agent in this tab?",
    format_item = function(agent)
      return describe_agent(agent, workspaces, tabs)
    end,
  }, function(choice)
    if choice then
      on_found(choice)
    elseif on_cancel then
      on_cancel()
    end
  end)
end

---Split a new pane and start `kind` in it, retrying `agent start` a few
---times: the pane needs a moment to reach its shell prompt after the split,
---and `herdr agent start` requires the pane to already be there.
---@param cwd string
---@param kind string
---@param on_ready? fun(pane_id: string) called once the agent is confirmed running
---@param on_cancel? fun() called if starting fails
function M.start(cwd, kind, on_ready, on_cancel)
  cwd = cwd or vim.fn.getcwd()
  local tool = M.opts.tools[kind]
  if not tool then
    vim.notify("herdr-sidekick: unknown tool `" .. tostring(kind) .. "`", vim.log.levels.ERROR)
    if on_cancel then on_cancel() end
    return
  end

  -- Splits off the *current* pane, so the new one always lands in the same
  -- herdr tab as this Neovim pane -- that's what makes tab-scoping in
  -- resolve_tab_agent() correct.
  local pane, split_err = Herdr.split_pane({
    direction = M.opts.direction,
    ratio = M.opts.ratio,
    cwd = cwd,
  })
  if not pane or not pane.pane_id then
    vim.notify("herdr-sidekick: pane split failed: " .. (split_err or "no pane_id in response"),
      vim.log.levels.ERROR)
    if on_cancel then on_cancel() end
    return
  end

  -- Resolved here, not earlier: a function `cmd` builds its args from live
  -- editor state (e.g. the current buffer), which should reflect the moment
  -- the agent is actually starting, not whenever `tools` was configured.
  local cmd = type(tool.cmd) == "function" and tool.cmd() or (tool.cmd or {})

  -- Suffixed with this pane's own id (always unique) rather than passed as
  -- the bare kind/configured name: reusing that name for a second agent of
  -- the same kind can fail with agent_name_taken (confirmed for real by
  -- moving an agent's pane to its own tab, then starting a new one back in
  -- the original tab -- the exact scope herdr enforces uniqueness within
  -- isn't confirmed, but colliding at all means it's not simply "per tab").
  -- Matching reads the `agent` field (the bare kind), independently of
  -- this name. Lowercased, not just stripped of
  -- non-word characters: herdr agent names must be lowercase-only (plus
  -- digits/-/_), and pane ids like "wM:p7" contain uppercase letters --
  -- confirmed by a real invalid_agent_name error otherwise.
  -- A Rex pane's id is a UUID (`block:01a1...5861`), of which the last four
  -- digits say enough.
  local suffix = pane.pane_id:gsub("%W", ""):lower()
  if pane.pane_id:find("^block:") then
    suffix = suffix:sub(-4)
  end
  local agent_name = (tool.name or kind) .. "-" .. suffix

  local ok, start_err
  for _ = 1, M.opts.start_retries do
    ok, start_err = Herdr.agent_start(agent_name, kind, pane.pane_id, cmd)
    if ok then
      break
    end
    vim.wait(M.opts.start_retry_ms)
  end

  if not ok then
    vim.notify("herdr-sidekick: agent start failed: " .. (start_err or "?"), vim.log.levels.ERROR)
    if on_cancel then on_cancel() end
    return
  end

  local focus_ok, focus_err = Herdr.focus_agent(pane.pane_id)
  if not focus_ok then
    vim.notify("herdr-sidekick: focus failed: " .. (focus_err or "?"), vim.log.levels.WARN)
  end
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

---Reveal the sidekick agent for this tab, or start one. `on_ready` fires
---either way -- immediately if one's already running, or once a freshly
---started one is confirmed up (including through the kind picker, which is
---async). Either way, that agent also becomes the new default_agent: an
---explicit start/reveal here (`<leader>ac`/`<leader>ax`/`<leader>aa`, or
---resolve_default_agent()'s own "start a new one" branch above) is exactly
---the same "I want THIS one" signal as picking it from a chooser.
---@param opts? { kind?: string, on_ready?: fun(pane_id: string), on_cancel?: fun() }
function M.start_sidekick_agent_pane(opts)
  opts = opts or {}
  local cwd = vim.fn.getcwd()
  local user_on_ready = opts.on_ready

  ---@param pane_id string
  local function on_ready(pane_id)
    local found
    for _, agent in ipairs(Herdr.list_agents()) do
      if agent.pane_id == pane_id then
        set_default_agent(agent)
        found = true
        break
      end
    end
    if not found then
      vim.notify("herdr-sidekick: agent is no longer running", vim.log.levels.WARN)
      if opts.on_cancel then opts.on_cancel() end
      return
    end
    if user_on_ready then
      user_on_ready(pane_id)
    end
  end

  local pane = resolve_current_pane(vim.log.levels.ERROR)
  if not pane then
    if opts.on_cancel then opts.on_cancel() end
    return
  end

  resolve_tab_agent(pane.tab_id, opts.kind, function(agent)
    local focus_ok, focus_err = Herdr.focus_agent(agent.pane_id)
    if not focus_ok then
      vim.notify("herdr-sidekick: focus failed: " .. (focus_err or "?"), vim.log.levels.WARN)
    end
    on_ready(agent.pane_id)
  end, function()
    if opts.kind then
      M.start(cwd, opts.kind, on_ready, opts.on_cancel)
      return
    end

    local kinds = pick_kind()
    if not kinds then
      if opts.on_cancel then opts.on_cancel() end
      return
    end
    if type(kinds) == "string" then
      M.start(cwd, kinds, on_ready, opts.on_cancel)
      return
    end
    vim.ui.select(kinds, {
      prompt = "Start which agent?",
      format_item = function(kind)
        return string.format("%-8s %s", kind, M.opts.tools[kind].name or kind)
      end,
    }, function(choice)
      if choice then
        M.start(cwd, choice, on_ready, opts.on_cancel)
      elseif opts.on_cancel then
        opts.on_cancel()
      end
    end)
  end, opts.on_cancel)
end

---A file explorer's own buffer has no file: its `nvim_buf_get_name` is a
---synthetic label (neo-tree's is `neo-tree <source> [<winid>]`), which is
---what a reference from there used to send. What's actually being pointed
---at is the node under the cursor -- a real file OR directory path -- and
---only the explorer knows it, so ask it.
---@return string?
local function explorer_path()
  if vim.bo.filetype ~= "neo-tree" then
    return nil
  end
  -- neo-tree keeps its trees in per-source state outside the buffer, keyed
  -- by tabpage for a sidebar but by window for a "current"-position tree.
  -- get_state_for_window() is what picks between those (off the buffer's
  -- own neo_tree_source/neo_tree_position vars) -- calling get_state()
  -- directly with a winid instead silently CREATES an empty window-state
  -- for a sidebar tree, whose `tree` is nil, so the node lookup finds
  -- nothing and the reference falls back to the buffer name. pcall'd as a
  -- whole: this reaches past neo-tree's documented surface, so a future
  -- rename should degrade to that same fallback rather than erroring on
  -- `<leader>as`.
  local ok, path = pcall(function()
    local manager = require("neo-tree.sources.manager")
    local state = manager.get_state_for_window()
    local node = state and state.tree and state.tree:get_node()
    -- `path` isn't set on every node type; the id is the absolute path for
    -- the file-backed sources. Neither is a path at all for a message node
    -- ("(empty folder)"), hence the stat below rather than trusting it.
    return node and (node.path or node:get_id())
  end)
  if not ok or type(path) ~= "string" or not vim.uv.fs_stat(path) then
    return nil
  end
  return path
end

---A bare reference to the current file, or `path:Lstart-Lend` for a range --
---`path:Lstart:Cstart-Lend:Cend` when the range carries columns (a charwise
---selection of part of a line). Mirrors the {file}/{line} style: the agent
---reads the file itself rather than getting the buffer pasted into its
---input.
---@param range? herdr-sidekick.Range
---@param full? boolean absolute path instead of cwd-relative -- needed when
---the receiving agent isn't running in this cwd, since a relative path would
---resolve against the wrong project.
---@return string?
local function reference(range, full)
  local path = explorer_path()
  if path then
    -- A range here would be rows of the tree, not lines of the thing the
    -- cursor is on -- the file may not even be open.
    range = nil
  else
    path = vim.api.nvim_buf_get_name(0)
    if path == "" then
      return nil
    end
  end
  local rel = vim.fn.fnamemodify(path, full and ":p" or ":.")
  if range then
    return rel .. ":" .. Annotate.format_range(range)
  end
  return rel
end

---Byte offsets bounding the visual selection on its last line, as a
---0-indexed exclusive end column -- the counterpart to `'<`'s own column,
---which needs no such conversion (col() is 1-indexed inclusive, so minus one
---is already the 0-indexed inclusive start).
---
---Three corrections the raw mark doesn't give us. `'>` points at the *first*
---byte of the last selected character under the default 'selection' of
---"inclusive", so the exclusive end is the start of the character after it
---(byteidx/charidx rather than +1: a multibyte character would otherwise cut
---mid-codepoint). Under 'selection' = "exclusive" the mark is already one
---past, so it only needs the 1-to-0-indexing shift. And a selection extended
---with `$` leaves MAXCOL there, well past the line.
---@param lnum integer
---@param col integer 1-indexed byte column, as from col()
---@return integer, integer end-of-line byte length, and the exclusive end
local function exclusive_end_col(lnum, col)
  local line = vim.api.nvim_buf_get_lines(0, lnum - 1, lnum, false)[1] or ""
  if vim.o.selection == "exclusive" then
    return #line, math.max(0, math.min(col - 1, #line))
  end
  if col > #line then
    return #line, #line
  end
  local after = vim.fn.byteidx(line, vim.fn.charidx(line, col - 1) + 1)
  return #line, after < 0 and #line or after
end

---Visual selection range from the '<,'> marks, but only when currently
---*in* visual mode -- those marks persist from the last visual selection
---ever made in the buffer, so reading them unconditionally would pick up a
---stale range from mode() == "n" (bit us in prompt(), which -- unlike
---send_selection()'s visual-only mapping -- can be invoked from normal
---mode). Exits visual mode first so the marks are set (they otherwise only
---update on leaving visual mode).
---
---Columns come back too, for a charwise (`v`) or blockwise (`<C-v>`)
---selection that covers part of a line -- so annotating the word under the
---cursor references the word, not its whole line. Left off for a linewise
---(`V`) selection, and for a *multi-line* charwise one that spans its lines
---end to end: the range really is whole lines there, and `path:15-18` says
---so more plainly than spelling out columns that add nothing. A blockwise
---selection is reported as the bounding span of its rectangle, since a
---range is a single start-to-end run rather than a shape.
---
---A single line covered end to end keeps its columns, though it too is a
---whole line: with the mouse there is no way to tell that selection from a
---partial one, since a press anywhere right of the last character clamps to
---it -- dragging from the middle of a short line (`# herdr-sidekick`, and
---the middle of an 80-column *window* is well past its 16th column) back to
---the start reported a bare `path:1-1` for a selection that had been drawn
---over columns. `V` still gets the plain form, which is the deliberate way
---to ask for it.
---@return herdr-sidekick.Range?
local function selection_range()
  local mode = vim.fn.mode()
  if mode ~= "v" and mode ~= "V" and mode ~= "\22" then
    return nil
  end
  vim.cmd("normal! " .. vim.keycode("<Esc>"))
  local s, e = vim.fn.line("'<"), vim.fn.line("'>")
  if s == 0 or e == 0 then
    return nil
  end
  local start_col, end_col = vim.fn.col("'<"), vim.fn.col("'>")
  if s > e then
    s, e = e, s
    start_col, end_col = end_col, start_col
  end
  local range = { s, e }
  if mode == "V" then
    return range
  end
  -- Drawn right-to-left, a block's corners arrive with the higher column
  -- first; a charwise selection's can't, its marks being ordered by
  -- position rather than by corner.
  if mode == "\22" and start_col > end_col then
    start_col, end_col = end_col, start_col
  end
  local eol, ec = exclusive_end_col(e, end_col)
  local sc = math.max(0, start_col - 1)
  -- Whole lines, with nothing a column pair would add: several lines run
  -- start to end, or one line's span covering no text at all -- a selection
  -- on an empty line, where columns would render as the backwards-reading
  -- `path:1:1-1:0`.
  if (s < e and sc == 0 and ec >= eol) or (s == e and ec <= sc) then
    return range
  end
  -- Never `math.max(sc, ec)`: the two are columns on *different* lines once
  -- the range spans more than one, so clamping the end up to the start
  -- reported a span the selection never covered -- marks 1:10-2:2 came out as
  -- `path:1:10-2:9`, nine characters of the last line instead of two. On a
  -- single line the early return above has already rejected `ec <= sc`.
  range.start_col, range.end_col = sc, ec
  return range
end

---True if `agent`'s cwd differs from Neovim's current one (or is unknown),
---meaning a relative path reference could resolve against the wrong project
---once it lands there. ":p" on both sides normalizes trailing slashes so a
---bare string compare doesn't false-negative on that alone. Freshly reads
---vim.fn.getcwd() every call rather than caching it, since a caller can
---:cd mid-session.
---@param agent table
---@return boolean
local function needs_full_path(agent)
  if not agent.cwd then
    return true
  end
  return vim.fn.fnamemodify(agent.cwd, ":p") ~= vim.fn.fnamemodify(vim.fn.getcwd(), ":p")
end

---Resolve `opts` against the agent about to receive it: an `opts.text`
---function (`fun(agent): string`, rather than a plain string) is called with
---it, for a caller that builds agent-specific content (e.g. prompt()'s
---relative-vs-full-path choice) without knowing the target ahead of
---either send route's picker, which may resolve it asynchronously.
---@param opts table
---@param agent table
---@return table
local function resolve_send_opts(opts, agent)
  if type(opts.text) == "function" then
    local resolved = vim.tbl_extend("force", {}, opts)
    resolved.text = opts.text(agent)
    return resolved
  end
  return opts
end

-- Capture the source before an asynchronous picker can change windows.
local function prepare_send_opts(opts)
  opts = vim.tbl_extend("force", {}, opts or {})
  if opts.text == nil then
    local relative, full = reference(opts.range, false), reference(opts.range, true)
    local cwd = vim.fn.fnamemodify(vim.fn.getcwd(), ":p")
    opts.text = function(agent)
      local use_full = opts.full_path
      if use_full == nil then
        use_full = not agent.cwd or vim.fn.fnamemodify(agent.cwd, ":p") ~= cwd
      end
      return use_full and full or relative
    end
  end
  return opts
end

---Send text (unsubmitted by default) to `agent`'s pane, focusing it
---afterward -- not a caller-set option; always attempted, but only actually
---takes effect within the same herdr tab as this Neovim pane (skipped
---outright otherwise, not just left to fail): with default_agent able to
---point anywhere (any tab/workspace), a focus request is often for an agent
---that isn't onscreen at all right now, and jumping the user's view to a
---different tab on every send would be more disruptive than useful. Takes
---the full agent record (not just a pane_id) since that decision needs its
---`tab_id`.
---@param agent table full agent record, as from `herdr agent list`
---@param opts? { text?: string, range?: herdr-sidekick.Range, submit?: boolean, full_path?: boolean }
---@param own_tab_id? string this Neovim pane's own tab_id, when a caller
---(send_to_agent()) has already resolved it -- e.g. to filter candidates --
---so it's reused here instead of a second `herdr pane current` round-trip
---for the same value. Omit to have it resolved here.
---@return boolean
local function send_to_pane(agent, opts, own_tab_id)
  opts = opts or {}
  local text = opts.text
  if not text then
    return false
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
  local ok, err = Herdr.send_text(agent.pane_id, text)
  if not ok then
    vim.notify("herdr-sidekick: send failed: " .. (err or "?"), vim.log.levels.ERROR)
    return false
  end
  if opts.submit then
    vim.wait(M.opts.submit_delay_ms)
    ok, err = Herdr.submit(agent.pane_id)
    if not ok then
      vim.notify("herdr-sidekick: submit failed (text was pasted): " .. (err or "?"), vim.log.levels.ERROR)
      return false
    end
  end

  if own_tab_id == nil then
    local pane = resolve_current_pane(vim.log.levels.WARN)
    own_tab_id = pane and pane.tab_id
  end
  if own_tab_id == agent.tab_id then
    local ok, focus_err = Herdr.focus_agent(agent.pane_id)
    if not ok then
      vim.notify("herdr-sidekick: focus failed: " .. (focus_err or "?"), vim.log.levels.WARN)
    end
  end
  return true
end

local function deliver(agent, opts, own_tab_id)
  local sent = send_to_pane(agent, resolve_send_opts(opts, agent), own_tab_id)
  if sent then
    if opts.on_sent then opts.on_sent() end
  elseif opts.on_cancel then
    opts.on_cancel()
  end
end

---Send text (unsubmitted) to the sidekick agent -- resolved via
---resolve_default_agent() above: the assigned default if it's still
---running, otherwise a chooser to start a new one (in this tab) or pick an
---existing one, whose result becomes the new default. Nothing is sent if
---that chooser is cancelled.
---@param opts? { text?: string|fun(agent: table): string?, range?: herdr-sidekick.Range, submit?: boolean, kind?: string, full_path?: boolean, on_sent?: fun(), on_cancel?: fun() }
function M.send(opts)
  opts = prepare_send_opts(opts)
  resolve_default_agent(opts.kind, function(agent)
    deliver(agent, opts)
  end, opts.on_cancel)
end

---Opens the assignment picker (see pick_default_agent() above) for
---`<leader>ad`: choose which running agent (any tab/workspace) send()/
---prompt()/annotate() and everything built on them should target by
---default from now on, until it stops running or this is called again.
function M.assign_default_agent()
  pick_default_agent()
end

---Send a reference for the active visual selection to our agent, opening
---one first if needed (see send()).
---@param opts? { submit?: boolean, kind?: string, full_path?: boolean }
function M.send_selection(opts)
  opts = opts or {}
  local range = selection_range()
  M.send({
    range = range,
    submit = opts.submit,
    kind = opts.kind,
    full_path = opts.full_path,
  })
end

---Send to any other running herdr agent -- any agent NOT in this Neovim
---pane's tab: direct if exactly one candidate exists, otherwise a picker.
---`on_sent`/`on_cancel` (both optional) exist for callers like prompt() that
---need to tell a completed send apart from a cancelled picker -- the picker
---is async, so a caller that closes its own UI before calling this can't
---otherwise distinguish "sent" from "cancelled" to react differently.
---@param opts? { text?: string|fun(agent: table): string, range?: herdr-sidekick.Range, submit?: boolean, exclude_self?: boolean, full_path?: boolean, on_sent?: fun(), on_cancel?: fun() }
function M.send_to_agent(opts)
  opts = prepare_send_opts(opts)
  local exclude_self = opts.exclude_self
  if exclude_self == nil then
    exclude_self = true
  end

  local own_tab_id
  if exclude_self then
    local pane = resolve_current_pane(vim.log.levels.ERROR)
    if not pane then
      if opts.on_cancel then
        opts.on_cancel()
      end
      return
    end
    own_tab_id = pane.tab_id
  end

  local candidates = {}
  for _, agent in ipairs(Herdr.list_agents()) do
    if not (exclude_self and agent.tab_id == own_tab_id) then
      table.insert(candidates, agent)
    end
  end

  if #candidates == 0 then
    vim.notify("herdr-sidekick: no other agents running", vim.log.levels.WARN)
    if opts.on_cancel then
      opts.on_cancel()
    end
    return
  end

  if #candidates == 1 then
    deliver(candidates[1], opts, own_tab_id)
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
      deliver(choice, opts, own_tab_id)
    elseif opts.on_cancel then
      opts.on_cancel()
    end
  end)
end

---Send a reference for the active visual selection to another agent.
---@param opts? { submit?: boolean, exclude_self?: boolean, full_path?: boolean }
function M.send_selection_to_agent(opts)
  opts = opts or {}
  local range = selection_range()
  M.send_to_agent({
    range = range,
    submit = opts.submit,
    exclude_self = opts.exclude_self,
    full_path = opts.full_path,
  })
end

-- Tracks the one prompt() float allowed open at a time (unlike annotate()'s
-- comment boxes, which are fine to have several of at once -- each is tied
-- to its own file/range, whereas a second prompt would just be another
-- editor for the same underlying send). Holds { win } or nil.
local active_prompt

---Close a prompt() float: the window if still open, then wipe the buffer.
---Guarded with is_valid checks since <C-s> and <Esc> both route here on
---their own paths and either could already have torn it down.
---@param win integer
---@param buf integer
local function close_prompt(win, buf)
  -- Insert mode is global editor state, not tied to this window -- closing
  -- the float while still in it would otherwise leave whatever becomes the
  -- current window right back in insert mode, typing into it unexpectedly.
  vim.cmd("stopinsert")
  if vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_win_close(win, true)
  end
  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_delete(buf, { force = true })
  end
  if active_prompt and active_prompt.win == win then
    active_prompt = nil
  end
end

---Open a floating multiline prompt for our agent in this tab, pre-filled
---with a selection reference if `prompt()` was invoked from visual mode
---(mirrors send()/send_selection() being separate entry points for the same
---underlying send, but here one function covers both since the float itself
---is mode-agnostic). `<CR>` submits the buffer's full contents to the agent
---immediately; `<C-t>` submits it to a *different* running herdr agent
---instead (mirrors send_to_agent(), same as `<leader>at`); `<C-CR>`/`<M-CR>`
---(Option+Enter) insert a literal newline instead, same keys as the
---annotate() comment box; `<Esc>` discards it without sending.
---@param opts? { kind?: string, full_path?: boolean }
function M.prompt(opts)
  opts = opts or {}

  -- Only one of these open at a time: refocus it rather than stacking a
  -- second one on top. Checked before selection_range() below, which exits
  -- visual mode as a side effect -- no reason to drop the user's selection
  -- just to refocus an existing box instead of opening a new one.
  if active_prompt and vim.api.nvim_win_is_valid(active_prompt.win) then
    vim.api.nvim_set_current_win(active_prompt.win)
    vim.cmd("startinsert!")
    return
  end

  -- Captured now, before the float steals the window: selection_range()
  -- reads the '<,'> marks, which only exist while (or just after) visual
  -- mode is active in the buffer the mapping was invoked from.
  local range = selection_range()
  local ref = range and reference(range, opts.full_path)
  -- Full-path form of the same reference, for send_other() below: like
  -- send_to_agent()'s own `full_path` default, a relative path could
  -- resolve against the wrong project once it lands in a different agent's
  -- (possibly different-cwd) pane.
  local ref_full = range and reference(range, true)

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false

  -- Reference pre-filled on its own line with a blank line below for the
  -- user's message; just the blank line when there was no selection.
  local initial = ref and { ref, "" } or { "" }
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, initial)

  -- Narrower than before (was up to 100 cols / 70% of the editor): wide
  -- enough to read comfortably without commonly running past the window's
  -- right edge or (with a naive left-shift to compensate, tried and
  -- reverted -- it pushed the box's own left edge into the gutter instead)
  -- needing one.
  local width = math.max(40, math.min(80, math.floor(vim.o.columns * 0.6)))
  -- 2 lines to start, growing (up to max_height, then it scrolls instead)
  -- to fit however many screen rows the content actually needs -- not just
  -- its logical line count, but each line's own wrapped height too (a long
  -- line wrapping past the window's width otherwise leaves it showing a
  -- truncated, scrolled view -- the "<<<" indicator Neovim uses when a
  -- window is too short to show a wrapped line in full).
  local min_height, max_height = 2, 10
  local function needed_height()
    local total = 0
    for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
      total = total + math.max(1, math.ceil(vim.fn.strdisplaywidth(line) / width))
    end
    return math.min(max_height, math.max(min_height, total))
  end
  local win = vim.api.nvim_open_win(buf, true, {
    -- Anchored under the cursor rather than editor-centered, so the prompt
    -- opens right where you're looking instead of jumping your eyes to the
    -- screen center. Neovim itself clamps this back on-screen if the cursor
    -- is too close to an edge for the window to fit as given.
    relative = "cursor",
    width = width,
    height = needed_height(),
    row = 1,
    col = 0,
    style = "minimal",
    border = "rounded",
    title = { { " Agent Prompt ", "HerdrSidekickFloatTitle" } },
    title_pos = "center",
    footer = { { " [<CR>] Send · [<C-t>] To Other Agent · [<Esc>] Cancel ", "HerdrSidekickFloatFooter" } },
    footer_pos = "center",
  })
  -- linebreak wraps at word boundaries rather than mid-word (plain `wrap`
  -- alone breaks at the window edge regardless of where that falls).
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  active_prompt = { win = win }

  -- Covers wrapping as you type (TextChangedI does fire for that);
  -- newline() below additionally calls needed_height() directly since its
  -- own nvim_buf_set_lines() is a programmatic edit that these don't fire
  -- for.
  vim.api.nvim_create_autocmd({ "TextChangedI", "TextChanged" }, {
    buffer = buf,
    callback = function()
      if vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_win_set_config(win, { height = needed_height() })
      end
    end,
  })

  -- `full` swaps the pre-filled reference line for its full-path form --
  -- only if it's still there unedited, since once the user has changed it
  -- we can no longer be sure it's still a bare reference to substitute.
  local function prompt_text(full)
    if not vim.api.nvim_buf_is_valid(buf) then
      return nil
    end
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    if full and ref and lines[1] == ref then
      lines[1] = ref_full
    end
    return table.concat(lines, "\n")
  end

  local function send_prompt(to_other)
    if vim.trim(prompt_text(false)) == "" then
      close_prompt(win, buf)
      return
    end
    -- Preserve the editor across selection and failures in either route.
    local sender = to_other and M.send_to_agent or M.send
    sender({
      -- Resolved once the target agent is known (send_to_agent() calls this
      -- with it), so the relative-vs-full choice is per-agent even when a
      -- picker is involved.
      text = function(agent)
        local full = opts.full_path
        if full == nil then full = needs_full_path(agent) end
        return prompt_text(full)
      end,
      submit = true,
      kind = opts.kind,
      on_sent = function()
        close_prompt(win, buf)
      end,
      on_cancel = function()
        if vim.api.nvim_win_is_valid(win) then
          vim.api.nvim_set_current_win(win)
          vim.cmd("startinsert!")
        end
      end,
    })
  end

  local function cancel()
    close_prompt(win, buf)
  end

  -- <CR> now means submit, same as annotate()'s comment box, so plain Enter
  -- no longer inserts a newline on its own -- this replaces that. Splits
  -- the current line at the cursor rather than feeding a literal <CR>
  -- through nvim_feedkeys, which would need "n" mode (skip remapping) to
  -- avoid recursing into this same box's own <CR>-submits mapping.
  local function newline()
    local row, col = unpack(vim.api.nvim_win_get_cursor(win))
    local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
    vim.api.nvim_buf_set_lines(buf, row - 1, row, false, { line:sub(1, col), line:sub(col + 1) })
    vim.api.nvim_win_set_cursor(win, { row + 1, 0 })
    vim.api.nvim_win_set_config(win, { height = needed_height() })
    if vim.fn.mode() ~= "i" then
      vim.cmd("startinsert")
    end
  end

  -- Buffer-local and mapped in both modes: all of these work whether the
  -- user is still typing (insert) or stepped out to normal mode first. This
  -- deliberately overrides <Esc>'s usual "leave insert mode" behavior --
  -- here it always closes the float instead, per the "esc to quit" ask.
  local map_opts = { buffer = buf, nowait = true }
  vim.keymap.set({ "n", "i" }, "<CR>", function() send_prompt(false) end, map_opts)
  vim.keymap.set({ "n", "i" }, "<C-t>", function() send_prompt(true) end, map_opts)
  vim.keymap.set({ "n", "i" }, "<Esc>", cancel, map_opts)
  vim.keymap.set({ "n", "i" }, "<C-CR>", newline, map_opts)
  vim.keymap.set({ "n", "i" }, "<M-CR>", newline, map_opts)

  vim.api.nvim_win_set_cursor(win, { #initial, 0 })
  vim.cmd("startinsert!")
end

---Add or edit an annotation for the active visual selection, or the cursor
---line if there is none -- same selection-or-line rule as prompt()'s
---reference prefill, via the same selection_range(), so a charwise
---selection annotates exactly the columns it covered while a bare cursor
---annotates the whole line it sits on.
function M.annotate()
  local range = selection_range()
  if not range then
    local line = vim.api.nvim_win_get_cursor(0)[1]
    range = { line, line }
  end
  Annotate.add(vim.api.nvim_get_current_buf(), range)
end

---Open the floating list of pending annotations (see annotate.lua's list()).
function M.annotation_list()
  Annotate.list()
end

---Batch-send every pending annotation to the default agent, resolving paths
---for its cwd. Clear only after successful delivery.
---@param opts? { kind?: string, on_sent?: fun(), on_cancel?: fun() }
function M.send_annotations(opts)
  opts = opts or {}
  if Annotate.is_empty() then
    vim.notify("herdr-sidekick: no annotations to send", vim.log.levels.WARN)
    return
  end
  M.send({
    text = function(agent)
      return Annotate.render(needs_full_path(agent))
    end,
    submit = true,
    kind = opts.kind,
    on_sent = function()
      Annotate.clear()
      if opts.on_sent then opts.on_sent() end
    end,
    on_cancel = opts.on_cancel,
  })
end

---Batch-send every pending annotation to a different running herdr agent,
---then clear them. Relative-vs-full-path is resolved per the actual target
---once send_to_agent() knows it, same needs_full_path() prompt()'s <C-t>
---uses -- `text` is a function for exactly that reason.
---@param opts? { on_sent?: fun(), on_cancel?: fun() }
function M.send_annotations_to_agent(opts)
  opts = opts or {}
  if Annotate.is_empty() then
    vim.notify("herdr-sidekick: no annotations to send", vim.log.levels.WARN)
    return
  end
  M.send_to_agent({
    text = function(agent)
      return Annotate.render(needs_full_path(agent))
    end,
    submit = true,
    on_sent = function()
      Annotate.clear()
      if opts.on_sent then
        opts.on_sent()
      end
    end,
    on_cancel = opts.on_cancel,
  })
end

---Send one specific pending annotation to our agent immediately, then
---remove it from the pending list -- annotate()'s own `<C-s>`, for sending
---a single comment on the spot rather than adding it to a later batch.
---@param id integer
---@param opts? { kind?: string }
function M.send_annotation(id, opts)
  opts = opts or {}
  if not Annotate.render_one(id, false) then
    return
  end
  M.send({
    text = function(agent)
      return Annotate.render_one(id, needs_full_path(agent))
    end,
    submit = true,
    kind = opts.kind,
    on_sent = function() Annotate.delete(id) end,
  })
end

---Same, but to a different running herdr agent (annotate()'s `<C-t>`) --
---same per-agent relative-vs-full-path choice as send_annotations_to_agent().
---@param id integer
function M.send_annotation_to_agent(id)
  M.send_to_agent({
    text = function(agent)
      return Annotate.render_one(id, needs_full_path(agent))
    end,
    submit = true,
    on_sent = function()
      Annotate.delete(id)
    end,
  })
end

---Put `text` on the system clipboard (the `+` register).
---@param text string
---@param what string
local function copy_to_clipboard(text, what)
  vim.fn.setreg("+", text)
  vim.notify("herdr-sidekick: copied " .. what .. " to the clipboard", vim.log.levels.INFO)
end

---Copy every pending annotation to the clipboard, in the same form a batch
---send delivers, then clear them -- the list's `<C-y>`, treated as one more
---place to send them.
---@param opts? { on_copied?: fun() }
function M.copy_annotations(opts)
  opts = opts or {}
  local text = Annotate.render(false)
  if not text then
    vim.notify("herdr-sidekick: no annotations to copy", vim.log.levels.WARN)
    return
  end
  copy_to_clipboard(text, "annotations")
  Annotate.clear()
  if opts.on_copied then
    opts.on_copied()
  end
end

---Copy one pending annotation to the clipboard, then remove it -- the
---comment box's `<C-y>`, the clipboard counterpart of send_annotation().
---@param id integer
function M.copy_annotation(id)
  local text = Annotate.render_one(id, false)
  if not text then
    return
  end
  copy_to_clipboard(text, "annotation")
  Annotate.delete(id)
end

-- ── Show: the agent points at code ─────────────────────────────────────────
-- The reverse channel (see show.lua): the agent publishes stops over
-- Neovim's socket, these step through them. The agent learns how from
-- show_instructions(), either in its system prompt at start or pasted later
-- by send_show_instructions(); which Neovim it reaches is resolved per call
-- by the registry that set_default_agent() keeps up to date.


---Jump to the next stop the agent published, wrapping round.
function M.show_next()
  Show.next()
end

---Jump to the previous stop, wrapping round.
function M.show_prev()
  Show.prev()
end

---Remove the agent's highlights and notes and forget its stops.
function M.show_clear()
  Show.clear()
end

---Text telling an agent how to point Neovim at code. The same for every
---Neovim session -- the socket is looked up per call, never included -- so
---an agent that saw it once keeps working across Neovim restarts.
---
---The body of skills/herdr-sidekick-show/SKILL.md, so the skill and the
---system-prompt route can't drift apart. The skill names the script relative
---to its own directory; here it becomes an absolute path.
---@return string
function M.show_instructions()
  local lines = vim.fn.readfile(plugin_root .. "/skills/herdr-sidekick-show/SKILL.md")
  -- Drop the frontmatter: everything up to the second `---`.
  local body, fences = {}, 0
  for _, line in ipairs(lines) do
    if fences >= 2 then
      table.insert(body, line)
    elseif line == "---" then
      fences = fences + 1
    end
  end
  local cmd = vim.fn.shellescape(plugin_root .. "/bin/herdr-sidekick-show")
  local text = vim.trim(table.concat(body, "\n"))
  return (text:gsub("scripts/herdr%-sidekick%-show", function()
    return cmd
  end))
end

---Paste show_instructions() into the default agent as a message and submit
---it, for an agent that was already running when it became the default and
---so never had them in its system prompt. Also (re)registers this Neovim
---for it, in case another Neovim had claimed it since.
function M.send_show_instructions()
  M.send({
    text = function(agent)
      Show.register(agent.pane_id)
      return "For the rest of this session: " .. M.show_instructions()
    end,
    submit = true,
  })
end

return M
