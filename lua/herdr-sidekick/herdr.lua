-- Thin wrapper around the `herdr` CLI. Every call is synchronous
-- (vim.system(...):wait()) -- these are all short-lived, local-socket calls,
-- and the plugin's own flows (start_sidekick_agent_pane, send) are already
-- user-initiated and fine to block on for a few hundred ms.
local M = {}

---@param args string[]
---@return vim.SystemCompleted
local function run(args)
  local cmd = { "herdr" }
  vim.list_extend(cmd, args)
  local ok, process = pcall(vim.system, cmd, { text = true })
  if not ok then
    return { code = 1, stdout = "", stderr = tostring(process) }
  end
  return process:wait()
end

---@param result vim.SystemCompleted
---@return string
local function cli_error(result)
  return vim.trim(result.stderr ~= "" and result.stderr or result.stdout or ("exit " .. result.code))
end

---Runs `args` and reports only whether it succeeded, for commands whose
---result is just "did it work" (agent_start, focus_agent) rather than a
---JSON payload to decode.
---@param args string[]
---@return boolean, string?
local function run_ok(args)
  local result = run(args)
  if result.code ~= 0 then
    return false, cli_error(result)
  end
  return true
end

---@param args string[]
---@return table?, string?
local function call(args)
  local result = run(args)
  if result.code ~= 0 then
    return nil, cli_error(result)
  end
  local ok, decoded = pcall(vim.json.decode, result.stdout)
  if not ok or type(decoded) ~= "table" then
    return nil, "could not decode herdr output: " .. result.stdout
  end
  return decoded.result
end

---The pane Neovim itself is running in, live-resolved server-side via
---`--current` rather than a cached id -- per herdr's own guidance
---("Prefer `--current` when a pane command should target the calling pane.
---Omitting a target may use the UI-focused pane, which can belong to the
---user or another client"). Also correct across a pane/tab move: env vars
---like $HERDR_TAB_ID are captured once at process start and go stale the
---moment the pane is moved, since nothing updates a running process's
---environment -- `--current` instead asks the server where this calling
---context's pane actually is right now.
---@return table?, string?
function M.current_pane()
  local result, err = call({ "pane", "current", "--current" })
  if not result then
    return nil, err
  end
  return result.pane or result
end

---@return table[]
function M.list_agents()
  local result = call({ "agent", "list" })
  return (result and result.agents) or {}
end

---@return table[]
function M.list_workspaces()
  local result = call({ "workspace", "list" })
  return (result and result.workspaces) or {}
end

---@return table[]
function M.list_tabs()
  local result = call({ "tab", "list" })
  return (result and result.tabs) or {}
end

---@param opts { direction?: "right"|"down", ratio?: number, cwd?: string, no_focus?: boolean }
---@return table?, string?
function M.split_pane(opts)
  -- `--current`: split off the pane Neovim itself is running in, not
  -- whichever pane happens to be UI-focused (which may belong to the user
  -- or another client) -- same reasoning as current_pane() above.
  local args = { "pane", "split", "--current", "--direction", opts.direction or "right" }
  if opts.ratio then
    vim.list_extend(args, { "--ratio", tostring(opts.ratio) })
  end
  if opts.cwd then
    vim.list_extend(args, { "--cwd", opts.cwd })
  end
  if opts.no_focus then
    table.insert(args, "--no-focus")
  end
  local result, err = call(args)
  if not result then
    return nil, err
  end
  -- Inferred from `pane current`/`pane list`, which nest under `result.pane`;
  -- fall back to a flat shape in case split's response differs. Confirm the
  -- first time this runs for real and adjust here if it doesn't match.
  return result.pane or result
end

---@param name string
---@param kind string
---@param pane_id string
---@param cmd string[]
---@return boolean, string?
function M.agent_start(name, kind, pane_id, cmd)
  local args = { "agent", "start", name, "--kind", kind, "--pane", pane_id, "--" }
  vim.list_extend(args, cmd)
  return run_ok(args)
end

---@param target string pane id (or anything else `herdr agent` accepts as TARGET)
---@return boolean, string?
function M.focus_agent(target)
  return run_ok({ "agent", "focus", target })
end

---@param pane_id string
---@param text string
---@return boolean, string?
function M.send_text(pane_id, text)
  return run_ok({ "pane", "send-text", pane_id, text })
end

---@param pane_id string
---@return boolean, string?
function M.submit(pane_id)
  return run_ok({ "pane", "send-keys", pane_id, "Enter" })
end

return M
