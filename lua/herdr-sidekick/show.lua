-- herdr-sidekick.show: the reverse of send() -- the agent points Neovim at
-- code. It publishes a list of stops (file, line range, optional note);
-- Neovim jumps to the first, tints its lines and draws the note as virtual
-- lines beside them, and ]r/[r-style keymaps step through the rest.
--
-- The agent reaches this over Neovim's own RPC socket, through
-- bin/herdr-sidekick-show, which writes the request to a temp file and calls
-- rpc_file() with `nvim --server --remote-expr`. The file hop exists purely
-- so a note containing quotes never has to survive vimscript-inside-shell
-- escaping.
--
-- The socket changes every time Neovim starts, so the agent is never told
-- it. Instead register() files this Neovim's socket under the agent's herdr
-- pane id, and the script looks itself up by `herdr pane current --current`.
-- One set of instructions then outlives any number of Neovim restarts, as
-- long as the restarted Neovim assigns the agent as its default again.
--
-- Pure UI + state, like annotate.lua: this module knows nothing about herdr
-- or agents.
local M = {}

local ns = vim.api.nvim_create_namespace("herdr_sidekick_show")
local augroup = vim.api.nvim_create_augroup("HerdrSidekickShow", { clear = true })

-- Links rather than copied tables, so they follow the colorscheme with no
-- ColorScheme autocmd -- same reasoning as annotate.lua's preview highlight.
vim.api.nvim_set_hl(0, "HerdrSidekickShowRange", { link = "CursorLine", default = true })
vim.api.nvim_set_hl(0, "HerdrSidekickShowNote", { link = "Normal", default = true })
vim.api.nvim_set_hl(0, "HerdrSidekickShowBar", { link = "DiagnosticInfo", default = true })

local BAR = "▌ "
local MAX_NOTE_LINES = 12
local MIN_NOTE_WIDTH = 30

---@class herdr-sidekick.Stop
---@field file string absolute, or relative to Neovim's cwd
---@field line integer 1-indexed
---@field end_line? integer 1-indexed, inclusive; defaults to `line`
---@field note? string

---@type herdr-sidekick.Stop[]
local stops = {}
local index = 0
-- Buffers carrying our extmarks, so clearing never has to walk every buffer.
local marked = {}
-- The note on screen: { buf, row, above, text, id? }, re-rendered on resize
-- because virt_lines don't wrap by themselves.
local note

local function wrap(text, width)
  local lines = {}
  for _, paragraph in ipairs(vim.split(text, "\n", { plain = true })) do
    local current = ""
    for word in paragraph:gmatch("%S+") do
      if current == "" then
        current = word
      elseif vim.fn.strdisplaywidth(current .. " " .. word) <= width then
        current = current .. " " .. word
      else
        table.insert(lines, current)
        current = word
      end
    end
    table.insert(lines, current)
  end
  return lines
end

---Text width of the first ordinary window showing `buf`, less the bar and
---the sign/number columns, so wrapped notes fit without horizontal scroll.
local function note_width(buf)
  local reserved = vim.fn.strdisplaywidth(BAR) + 2
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if vim.api.nvim_win_get_config(win).relative == "" then
      local info = vim.fn.getwininfo(win)[1]
      return math.max(info.width - info.textoff - reserved, MIN_NOTE_WIDTH)
    end
  end
  return math.max(vim.o.columns - reserved, MIN_NOTE_WIDTH)
end

local function render_note()
  if not note or not vim.api.nvim_buf_is_valid(note.buf) then
    return
  end
  local header = #stops > 1 and (index .. "/" .. #stops .. "  ") or ""
  local virt_lines = {}
  for _, text in ipairs(wrap(header .. note.text, note_width(note.buf))) do
    table.insert(virt_lines, { { BAR, "HerdrSidekickShowBar" }, { text, "HerdrSidekickShowNote" } })
  end
  note.id = vim.api.nvim_buf_set_extmark(note.buf, ns, note.row, 0, {
    id = note.id,
    virt_lines = vim.list_slice(virt_lines, 1, MAX_NOTE_LINES),
    virt_lines_above = note.above,
  })
end

vim.api.nvim_create_autocmd({ "WinResized", "VimResized", "WinNew", "WinClosed" }, {
  group = augroup,
  callback = function()
    vim.schedule(render_note)
  end,
})

local function clear_marks()
  for buf in pairs(marked) do
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    end
  end
  marked, note = {}, nil
end

---Where to open a stop: a window already showing that buffer, else the
---current window if it holds a normal file, else any normal-file window in
---this tab -- never neo-tree, a quickfix list or a float. nil means open a
---new tab.
---@param buf integer
---@return integer?
local function target_window(buf)
  local windows = vim.tbl_filter(function(win)
    return vim.api.nvim_win_get_config(win).relative == ""
  end, vim.api.nvim_tabpage_list_wins(0))
  for _, win in ipairs(windows) do
    if vim.api.nvim_win_get_buf(win) == buf then
      return win
    end
  end
  local is_file = function(win)
    return vim.bo[vim.api.nvim_win_get_buf(win)].buftype == ""
  end
  local current = vim.api.nvim_get_current_win()
  if vim.tbl_contains(windows, current) and is_file(current) then
    return current
  end
  for _, win in ipairs(windows) do
    if is_file(win) then
      return win
    end
  end
end

---Jump to stop `n`, tinting its lines and drawing its note.
---@param n integer
---@return string? location `path:from-to`, nil when `n` is out of range
function M.focus(n)
  local stop = stops[n]
  if not stop then
    return nil
  end
  index = n

  local buf = vim.fn.bufadd(vim.fn.fnamemodify(stop.file, ":p"))
  vim.fn.bufload(buf)

  local win = target_window(buf)
  if win then
    vim.api.nvim_win_call(win, function()
      -- Into the jumplist first, so <C-o> returns to where you were.
      vim.cmd("normal! m'")
      vim.cmd("buffer " .. buf)
    end)
  else
    vim.cmd("tab sbuffer " .. buf)
    win = vim.api.nvim_get_current_win()
  end

  local count = vim.api.nvim_buf_line_count(buf)
  local from = math.min(math.max(tonumber(stop.line) or 1, 1), count)
  local to = math.min(math.max(tonumber(stop.end_line) or from, from), count)

  clear_marks()
  for row = from - 1, to - 1 do
    vim.api.nvim_buf_set_extmark(buf, ns, row, 0, { line_hl_group = "HerdrSidekickShowRange" })
  end
  marked[buf] = true
  if type(stop.note) == "string" and stop.note ~= "" then
    -- virt_lines_above is clipped on row 0, so a range starting at line 1
    -- carries its note below instead.
    local above = from > 1
    note = { buf = buf, row = above and (from - 1) or (to - 1), above = above, text = stop.note }
    render_note()
  end

  vim.api.nvim_win_set_cursor(win, { from, 0 })
  vim.api.nvim_win_call(win, function()
    vim.cmd("normal! zvzz")
  end)
  -- Make it current, so the jump isn't hidden behind the window you were in.
  vim.api.nvim_set_current_win(win)

  return vim.api.nvim_buf_get_name(buf) .. ":" .. from .. "-" .. to
end

---Publish stops and jump to one.
---@param refs herdr-sidekick.Stop[]
---@param opts? { mode?: "replace"|"append", focus?: integer|false }
---@return string? location of the focused stop
function M.show(refs, opts)
  opts = opts or {}
  for i, ref in ipairs(refs) do
    if type(ref) ~= "table" or type(ref.file) ~= "string" or ref.file == "" then
      error(string.format("stop %d: `file` is required", i), 0)
    end
  end
  if opts.mode == "append" then
    vim.list_extend(stops, refs)
  else
    clear_marks()
    stops, index = refs, 0
  end
  if opts.focus == false or #stops == 0 then
    return nil
  end
  return M.focus(opts.focus or (opts.mode == "append" and index > 0 and index) or 1)
end

local function step(delta)
  if #stops == 0 then
    vim.notify("herdr-sidekick: the agent hasn't shown anything", vim.log.levels.INFO)
    return nil
  end
  return M.focus((index - 1 + delta) % #stops + 1)
end

function M.next()
  return step(1)
end

function M.prev()
  return step(-1)
end

---Remove every mark and forget the stops.
function M.clear()
  clear_marks()
  stops, index = {}, 0
end

---@return { index: integer, total: integer, stops: herdr-sidekick.Stop[] }
function M.status()
  return { index = index, total = #stops, stops = stops }
end

---JSON in, JSON out, for the agent's side of the socket.
---@param payload string `{ action?, refs?, mode?, focus?, index? }`; action defaults to "show"
---@return string `{ ok, location?, index, total }` or `{ ok = false, error }`
function M.rpc(payload)
  local decoded, request = pcall(vim.json.decode, payload)
  if not decoded or type(request) ~= "table" then
    return vim.json.encode({ ok = false, error = "invalid JSON payload" })
  end
  -- A bare array is shorthand for { refs = [...] }.
  if vim.islist(request) then
    request = { refs = request }
  end

  local handlers = {
    show = function()
      return M.show(request.refs or {}, { mode = request.mode, focus = request.focus })
    end,
    focus = function()
      return M.focus(tonumber(request.index) or 1)
    end,
    next = M.next,
    prev = M.prev,
    clear = M.clear,
    status = function() end,
  }
  local action = request.action or "show"
  local handler = handlers[action]
  if not handler then
    return vim.json.encode({ ok = false, error = "unknown action: " .. tostring(action) })
  end

  local ok, location = pcall(handler)
  if not ok then
    return vim.json.encode({ ok = false, error = tostring(location) })
  end
  return vim.json.encode({ ok = true, location = location, index = index, total = #stops })
end

---rpc() on the contents of a file, deleting it afterwards. What
---bin/herdr-sidekick-show calls.
---@param path string
---@return string
function M.rpc_file(path)
  local ok, lines = pcall(vim.fn.readfile, path)
  os.remove(path)
  if not ok then
    return vim.json.encode({ ok = false, error = "could not read " .. path })
  end
  return M.rpc(table.concat(lines, "\n"))
end

-- Outside stdpath(), so the script finds it without knowing NVIM_APPNAME.
-- bin/herdr-sidekick-show builds the same path and the same file name.
local registry = (vim.env.XDG_STATE_HOME or (vim.env.HOME .. "/.local/state")) .. "/herdr-sidekick/servers"

---@param pane_id string
---@return string
function M.registry_file(pane_id)
  return registry .. "/" .. pane_id:gsub("[^%w_.-]", "_")
end

-- Panes this Neovim has registered, for VimLeavePre to remove.
local registered = {}
local pruned = false

---Remove entries whose Neovim is gone. VimLeavePre only covers a clean
---exit; a killed or crashed Neovim leaves its entry behind, and usually its
---socket file too, so the test is whether the socket still accepts a
---connection, not whether the path exists. A refused connection to a local
---socket fails at once, so this is cheap. It doesn't look at whether the
---agent's pane still exists: an entry for a closed pane points at a live
---Neovim, is harmless, and goes when that Neovim exits.
local function prune()
  for _, name in ipairs(vim.fn.readdir(registry)) do
    local path = registry .. "/" .. name
    local ok, lines = pcall(vim.fn.readfile, path)
    local server = ok and lines[1] or ""
    if server ~= vim.v.servername then
      -- v:servername is a socket path, or host:port for --listen on TCP.
      local mode = server:find("/", 1, true) and "pipe" or "tcp"
      local connected, chan = pcall(vim.fn.sockconnect, mode, server, { rpc = true })
      if connected and chan > 0 then
        vim.fn.chanclose(chan)
      else
        os.remove(path)
      end
    end
  end
end

---Record this Neovim's socket as the one the agent in `pane_id` shows code
---in. Last writer wins: with two Neovims sharing one agent, it's whichever
---assigned it most recently. The first call also prunes orphans.
---@param pane_id? string
function M.register(pane_id)
  if not pane_id or vim.v.servername == "" then
    return
  end
  vim.fn.mkdir(registry, "p")
  if not pruned then
    pruned = true
    pcall(prune)
  end
  vim.fn.writefile({ vim.v.servername }, M.registry_file(pane_id))
  registered[pane_id] = true
end

vim.api.nvim_create_autocmd("VimLeavePre", {
  group = augroup,
  callback = function()
    for pane_id in pairs(registered) do
      local path = M.registry_file(pane_id)
      -- Only our own entry: another Neovim may have taken this agent since.
      local ok, lines = pcall(vim.fn.readfile, path)
      if ok and lines[1] == vim.v.servername then
        os.remove(path)
      end
    end
  end,
})

return M
