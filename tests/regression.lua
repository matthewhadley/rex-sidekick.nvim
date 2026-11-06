-- Run from the repository root:
-- NVIM_LOG_FILE=/tmp/rex-sidekick-test.log nvim --headless -u NONE -i NONE -l tests/regression.lua
vim.opt.rtp:prepend(vim.fn.getcwd())
-- Keeps show.lua's registry out of the real ~/.local/state.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
local real_system = vim.system
local passed = 0
local M, A, R, source, agents, calls, pending, notices, fail, sessions
local serial = 0

local function eq(actual, expected)
  assert(vim.deep_equal(actual, expected), vim.inspect(actual) .. ' ~= ' .. vim.inspect(expected))
end
-- What the last `rex do` (or the `index`th) sent: its args, decoded.
local function sent(index)
  return calls[index or #calls].args
end
local function contains(text, needle)
  assert(text and text:find(needle, 1, true), vim.inspect(text) .. ' missing ' .. needle)
end
local function key(lhs)
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(0, 'n')) do
    if map.lhs == lhs then map.callback(); return end
  end
  error('Missing mapping: ' .. lhs)
end
local function reset()
  vim.cmd('stopinsert')
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= '' then vim.api.nvim_win_close(win, true) end
  end
  for _, module in ipairs({'rex-sidekick', 'rex-sidekick.annotate', 'rex-sidekick.rex', 'rex-sidekick.show'}) do
    package.loaded[module] = nil
  end
  calls, pending, notices, fail, sessions = {}, nil, {}, nil, {}
  agents = {{block_id='agent1', window_id='other', session_id='ws', kind='claude', name='reviewer', cwd='/tmp/other-project'}}
  vim.notify = function(message) table.insert(notices, message) end
  vim.ui.select = function(items, opts, callback)
    pending = {items=items, opts=opts, callback=callback}
  end
  -- Only sends reach `rex do` here; `fail` ('text' or 'submit') fails one.
  vim.system = function(cmd)
    local args = vim.json.decode(cmd[5])
    table.insert(calls, {cmd=cmd, args=args})
    local failed = fail ~= nil and args[fail] ~= nil
    return {wait=function()
      return {code=failed and 1 or 0, stdout='', stderr=failed and 'no pane block:x' or ''}
    end}
  end
  R = require('rex-sidekick.rex')
  R.list_agents = function() return agents end
  R.list_sessions = function() return sessions end
  R.current_block = function() return {block_id='nvim', window_id='own', session_id='ws'} end
  R.focus = function() return true end
  M = require('rex-sidekick')
  A = require('rex-sidekick.annotate')
  M.setup({submit_delay_ms=0})
  source = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(source)
  serial = serial + 1
  vim.api.nvim_buf_set_name(source, vim.fn.getcwd() .. '/example-' .. serial .. '.lua')
  vim.api.nvim_buf_set_lines(source, 0, -1, false, {'one', 'two', 'three', 'four'})
end
local function add(range)
  vim.api.nvim_set_current_buf(source)
  A.add(source, range or {2,2})
  vim.api.nvim_buf_set_lines(0, 0, -1, false, {'Please fix this'})
  key('<CR>')
end
local function choose(index)
  local picker = assert(pending)
  pending = nil
  picker.callback(index and picker.items[index] or nil)
end
local function test(name, fn)
  reset()
  local ok, err = pcall(fn)
  if not ok then error(name .. ': ' .. tostring(err)) end
  passed = passed + 1
  print('ok: ' .. name)
end

for _, single in ipairs({false, true}) do
  test(single and 'single annotation cancellation' or 'batch cancellation', function()
    add()
    local callback_count = 0
    if single then M.send_annotation(1)
    else M.send_annotations({on_sent=function() callback_count=callback_count+1 end}) end
    assert(not A.is_empty())
    assert(pending)
    choose(nil)
    assert(not A.is_empty())
    eq(#calls, 0)
    eq(callback_count, 0)
  end)
end

for _, other in ipairs({false, true}) do
  for _, command in ipairs({'text', 'submit'}) do
    test((other and 'other' or 'default') .. ' retains annotations on ' .. command .. ' failure', function()
      if not other then M.assign_default_agent() end
      add()
      fail = command
      local count, cancelled = 0, 0
      local send = other and M.send_annotations_to_agent or M.send_annotations
      send({on_sent=function() count=count+1 end, on_cancel=function() cancelled=cancelled+1 end})
      assert(not A.is_empty())
      eq(count, 0)
      eq(cancelled, 1)
      eq(#calls, command == 'text' and 1 or 2)
      contains(notices[#notices], 'no pane block:x')
      fail = nil
      calls = {}
      send({on_sent=function() count=count+1 end})
      assert(A.is_empty())
      eq(count, 1)
      eq(#calls, 2)
      contains(sent(1).text, vim.api.nvim_buf_get_name(source) .. ':2-2')
    end)
  end
end

test('prompt survives cancellation and paste failure, closes on success', function()
  M.prompt()
  local prompt_buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(prompt_buf, 0, -1, false, {'Keep this draft'})
  key('<CR>')
  assert(vim.api.nvim_buf_is_valid(prompt_buf))
  choose(nil)
  eq(vim.api.nvim_get_current_buf(), prompt_buf)
  eq(vim.api.nvim_buf_get_lines(prompt_buf, 0, -1, false), {'Keep this draft'})
  key('<CR>')
  fail = 'text'
  choose(2)
  assert(vim.api.nvim_buf_is_valid(prompt_buf))
  fail = nil
  key('<CR>')
  assert(not vim.api.nvim_buf_is_valid(prompt_buf))
  eq(sent().submit, true)
end)

test('failed new-agent start preserves prompt', function()
  agents = {}
  R.split = function() return nil, 'split failed' end
  M.prompt()
  local prompt_buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(prompt_buf, 0, -1, false, {'Keep after start failure'})
  key('<CR>')
  choose(1)
  assert(vim.api.nvim_buf_is_valid(prompt_buf))
  eq(vim.api.nvim_get_current_buf(), prompt_buf)
  eq(#calls, 0)
end)

test('references follow target cwd and respect explicit overrides', function()
  M.assign_default_agent()
  local full = vim.api.nvim_buf_get_name(source)
  local relative = vim.fn.fnamemodify(full, ':.')
  M.send({range={1,2}})
  eq(sent().text, full .. ':1-2\n')
  M.send({full_path=false})
  eq(sent().text, relative .. '\n')
  agents[1].cwd = vim.fn.getcwd()
  M.send()
  eq(sent().text, relative .. '\n')
  M.send({full_path=true})
  eq(sent().text, full .. '\n')
end)

test('explorer buffers reference the node under the cursor', function()
  M.assign_default_agent()
  local dir = vim.fn.getcwd() .. '/lua'
  package.loaded['neo-tree.sources.manager'] = {
    get_state_for_window = function() return {tree={get_node=function() return {path=dir} end}} end,
  }
  local tree = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(tree, 'neo-tree filesystem [1]')
  vim.api.nvim_set_current_buf(tree)
  vim.bo[tree].filetype = 'neo-tree'
  -- Range dropped: the visual lines are rows of the tree, not of the node.
  M.send({range={1,2}})
  package.loaded['neo-tree.sources.manager'] = nil
  eq(sent().text, vim.fn.fnamemodify(dir, ':p') .. '\n')
end)

test('file reference survives asynchronous window changes', function()
  local full = vim.api.nvim_buf_get_name(source)
  M.send({range={1,2}})
  vim.api.nvim_set_current_buf(vim.api.nvim_create_buf(false, true))
  choose(2)
  eq(sent(1).text, full .. ':1-2\n')
end)

for _, full_path in ipairs({'auto', false}) do
  test('visual prompt path: ' .. tostring(full_path), function()
    M.assign_default_agent()
    local full = vim.api.nvim_buf_get_name(source)
    vim.cmd('normal! ggVj')
    eq(vim.fn.mode(), 'V')
    local opts = {}
    if full_path ~= 'auto' then opts.full_path = full_path end
    M.prompt(opts)
    key('<CR>')
    local path = full_path == 'auto' and full or vim.fn.fnamemodify(full, ':.')
    eq(sent(1).text, path .. ':1-2\n')
  end)
end

test('custom name still reveals agent by kind', function()
  agents[1].window_id = 'own'
  M.setup({tools={claude={name='custom'}}})
  R.split = function() error('must reveal the existing agent') end
  local ready = false
  M.start_sidekick_agent_pane({kind='claude', on_ready=function() ready=true end})
  assert(ready)
end)

test('every running-agent picker displays kind and name', function()
  agents[2] = {block_id='agent2', window_id='other', session_id='ws', kind='codex', name='implementer', cwd='/tmp'}
  local function check(skip)
    assert(pending)
    for index, agent in ipairs(pending.items) do
      if not skip or index > 1 then
        local label = pending.opts.format_item(agent)
        contains(label, agent.kind)
        contains(label, agent.name)
      end
    end
    choose(nil)
  end
  M.assign_default_agent(); check()
  M.send(); check(true)
  M.send_to_agent(); check()
  agents[1].window_id, agents[2].window_id = 'own', 'own'
  M.start_sidekick_agent_pane(); check()
end)

test('deleted annotated tail and emptied buffer remain navigable', function()
  add({4,4})
  vim.api.nvim_buf_set_lines(source, 3, -1, false, {})
  contains(A.render(false), ':3-3\n')
  A.list()
  key('<CR>')
  eq(vim.api.nvim_win_get_cursor(0)[1], 3)
  vim.api.nvim_buf_set_lines(source, 0, -1, false, {})
  contains(A.render(false), ':1-1\n')
  A.list()
  key('q')
  eq(vim.api.nvim_get_current_buf(), source)
end)

test('new-agent picker shows configured names and preserves cancellation', function()
  agents = {}
  M.setup({tools={claude={name='reviewer'}, codex={name='implementer'}}})
  local cancelled = false
  M.send({text='draft', on_cancel=function() cancelled=true end})
  choose(1)
  eq(pending.opts.prompt, 'Start which agent?')
  for _, kind in ipairs(pending.items) do
    local label = pending.opts.format_item(kind)
    contains(label, kind)
    contains(label, M.opts.tools[kind].name)
  end
  choose(nil)
  assert(cancelled)
  eq(#calls, 0)
end)

test('single annotation successful send uses target path and removes only itself', function()
  add({1,1})
  add({3,3})
  M.send_annotation(1)
  assert(A.render_one(1, false))
  choose(2)
  eq(A.render_one(1, false), nil)
  assert(A.render_one(2, false))
  contains(sent(1).text, vim.api.nvim_buf_get_name(source) .. ':1-1')
end)

test('copying annotations puts them on the clipboard and clears them', function()
  add({1,1})
  add({3,3})
  local registers = {}
  local real_setreg = vim.fn.setreg
  vim.fn.setreg = function(reg, text) registers[reg] = text end
  M.copy_annotation(1)
  contains(registers['+'], '\nexample-' .. serial .. '.lua:1-1')
  eq(A.render_one(1, false), nil)
  assert(A.render_one(2, false))
  M.copy_annotations()
  vim.fn.setreg = real_setreg
  contains(registers['+'], 'Review these annotations')
  contains(registers['+'], '\nexample-' .. serial .. '.lua:3-3')
  assert(A.is_empty())
end)

test('process launch failure retains pending annotations', function()
  M.assign_default_agent()
  add()
  vim.system = function() error('rex executable missing') end
  M.send_annotations()
  assert(not A.is_empty())
  contains(notices[#notices], 'rex executable missing')
end)

test('missing text does not report a successful send', function()
  M.assign_default_agent()
  local count = 0
  M.send({text=function() return nil end, on_sent=function() count=count+1 end})
  eq(count, 0)
  eq(#calls, 0)
end)

test('selection references carry the exact selected columns', function()
  M.assign_default_agent()
  local full = vim.api.nvim_buf_get_name(source)
  local function ref(keys)
    vim.api.nvim_set_current_buf(source)
    vim.cmd('normal! ' .. keys)
    M.send_selection()
    return sent().text
  end
  -- Columns are 1-indexed and inclusive at both ends, unlike the 0-indexed
  -- half-open pair they are stored as.
  eq(ref('3gg0lvll'), full .. ':3:2-3:4\n')
  eq(ref('gg0lvjl'), full .. ':1:2-2:3\n')
  -- Linewise says nothing about columns, and neither does a charwise
  -- selection that happens to cover several lines end to end.
  eq(ref('ggVj'), full .. ':1-2\n')
  eq(ref('gg0vj$'), full .. ':1-2\n')
  -- Under 'selection' = "exclusive" the end mark already sits one past the
  -- last selected character, so the same run must still report the same
  -- columns. Restored before asserting, since it is a global option.
  vim.o.selection = 'exclusive'
  local exclusive = ref('3gg0lvlll')
  vim.o.selection = 'inclusive'
  eq(exclusive, full .. ':3:2-3:4\n')
end)

test('a single line covered end to end still reports its columns', function()
  M.assign_default_agent()
  local full = vim.api.nvim_buf_get_name(source)
  local function ref(keys)
    vim.api.nvim_set_current_buf(source)
    vim.cmd('normal! ' .. keys)
    M.send_selection()
    return sent().text
  end
  -- A mouse press anywhere right of a short line's last character clamps to
  -- it, so a drag back to column 1 is indistinguishable from a deliberate
  -- whole-line selection: reporting the columns is what keeps a selection
  -- that was drawn over them visible. `V` is the deliberate way to ask for
  -- the plain form, and still gets it.
  eq(ref('gg0v$'), full .. ':1:1-1:3\n')
  eq(ref('ggV'), full .. ':1-1\n')
  -- An empty line has no columns worth reporting -- the pair would render as
  -- the backwards-reading 1:1-1:0.
  vim.api.nvim_buf_set_lines(source, 0, -1, false, {'', 'two'})
  eq(ref('ggv'), full .. ':1-1\n')
end)

test('a multi-line selection keeps the end column it actually ended on', function()
  M.assign_default_agent()
  local full = vim.api.nvim_buf_get_name(source)
  vim.api.nvim_buf_set_lines(source, 0, -1, false, {'one two three', 'alpha beta'})
  vim.api.nvim_set_current_buf(source)
  -- Dragging down and to the left -- or `v` then `j0` -- ends a range at a
  -- column before the one it started at, on a different line, so the two are
  -- not comparable quantities. The selection here is "hree\na"; clamping the
  -- end up to the start column reported `2:9` instead, nine characters of
  -- line 2 that were never selected.
  vim.cmd('normal! gg0' .. string.rep('l', 9) .. 'vj0l')
  M.send_selection()
  eq(sent().text, full .. ':1:10-2:2\n')
end)

test('column references advance past a whole multibyte character', function()
  M.assign_default_agent()
  local full = vim.api.nvim_buf_get_name(source)
  -- Byte columns, as col() itself reports them: selecting 'aé' has to end
  -- after both of é's bytes, not split it down the middle.
  vim.api.nvim_buf_set_lines(source, 0, -1, false, {'aéb'})
  vim.api.nvim_set_current_buf(source)
  vim.cmd('normal! gg0vl')
  M.send_selection()
  eq(sent().text, full .. ':1:1-1:3\n')
end)

test('column annotations track edits within their line and stay distinct', function()
  vim.api.nvim_buf_set_lines(source, 0, -1, false, {'alpha beta'})
  add({1, 1, start_col=6, end_col=10})
  contains(A.render(false), ':1:7-1:10\n')
  -- Text inserted before the span moves its columns, not just its line.
  vim.api.nvim_buf_set_text(source, 0, 0, 0, 0, {'xx '})
  contains(A.render(false), ':1:10-1:13\n')
  -- A different run of the same line is its own annotation rather than an
  -- edit of the first, and sorts by column within the line.
  add({1, 1, start_col=0, end_col=2})
  local rendered = A.render(false)
  contains(rendered, ':1:1-1:2\n')
  assert(rendered:find(':1:1-1:2', 1, true) < rendered:find(':1:10-1:13', 1, true))
end)

test('an annotation loses its columns once its text is deleted', function()
  vim.api.nvim_buf_set_lines(source, 0, -1, false, {'alpha beta'})
  add({1, 1, start_col=6, end_col=10})
  vim.api.nvim_buf_set_text(source, 0, 6, 0, 10, {})
  contains(A.render(false), ':1-1\n')
end)

test('list preview highlights exactly the annotated columns', function()
  vim.api.nvim_buf_set_lines(source, 0, -1, false, {'alpha beta'})
  add({1, 1, start_col=6, end_col=10})
  A.list()
  local preview_ns = vim.api.nvim_get_namespaces()['rex_sidekick_annotate_preview']
  local marks = vim.api.nvim_buf_get_extmarks(source, preview_ns, 0, -1, {details=true})
  eq(#marks, 1)
  eq({marks[1][2], marks[1][3], marks[1][4].end_row, marks[1][4].end_col}, {0, 6, 0, 10})
  eq(marks[1][4].hl_eol, false)
  key('q')
end)

test('whole-line annotations still preview whole lines', function()
  add({2, 3})
  A.list()
  local preview_ns = vim.api.nvim_get_namespaces()['rex_sidekick_annotate_preview']
  local marks = vim.api.nvim_buf_get_extmarks(source, preview_ns, 0, -1, {details=true})
  eq({marks[1][2], marks[1][3], marks[1][4].end_row, marks[1][4].end_col}, {1, 0, 3, 0})
  eq(marks[1][4].hl_eol, true)
  key('q')
end)

test('show publishes stops, steps through them and clears', function()
  local S = require('rex-sidekick.show')
  local file = vim.api.nvim_buf_get_name(source)
  local reply = vim.json.decode(S.rpc(vim.json.encode({refs={
    {file=file, line=2, end_line=3, note="it's \"quoted\""},
    {file=file, line=99},
  }})))
  eq({reply.ok, reply.index, reply.total}, {true, 1, 2})
  local show_ns = vim.api.nvim_get_namespaces()['rex_sidekick_show']
  local marks = vim.api.nvim_buf_get_extmarks(source, show_ns, 0, -1, {details=true})
  eq(#marks, 3)  -- two tinted lines plus the note
  eq(vim.api.nvim_win_get_cursor(0), {2, 0})
  M.show_next()
  eq(vim.api.nvim_win_get_cursor(0), {4, 0})  -- line 99 clamps to the last line
  M.show_next()
  eq(S.status().index, 1)
  M.show_clear()
  eq(#vim.api.nvim_buf_get_extmarks(source, show_ns, 0, -1, {}), 0)
  eq(vim.json.decode(S.rpc('{"action":"nope"}')).ok, false)
  eq(vim.json.decode(S.rpc('[{"line":1}]')).ok, false)
  S.clear()
end)

test('show floats a clickable bar near the bottom of the window', function()
  local S = require('rex-sidekick.show')
  local file = vim.api.nvim_buf_get_name(source)
  S.show({{file=file, line=1}, {file=file, line=2}})
  local host = vim.api.nvim_get_current_win()
  local function bar()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(win).relative == 'win' then return win end
    end
  end
  local win = bar()
  assert(win, 'no bar')
  local text = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)[1]
  contains(text, '1/2')
  eq(vim.api.nvim_win_get_config(win).row, vim.api.nvim_win_get_height(host) - 2)
  local function click(needle)
    local col = vim.fn.strdisplaywidth(text:sub(1, text:find(needle, 1, true) - 1)) + 1
    local real = vim.fn.getmousepos
    vim.fn.getmousepos = function() return {winid=win, line=1, wincol=col} end
    vim.api.nvim_set_current_win(win)
    for _, map in ipairs(vim.api.nvim_buf_get_keymap(0, 'n')) do
      if map.lhs == '<LeftRelease>' then map.callback() end
    end
    vim.fn.getmousepos = real
  end
  click('next')
  eq({S.status().index, vim.api.nvim_get_current_win()}, {2, host})
  contains(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)[1], '2/2')
  click('✕')
  eq({S.status().total, bar()}, {0, nil})
  eq(vim.api.nvim_get_current_win(), host)
end)

test('show_keys maps the tour keys and lists them under the bar', function()
  M.setup({submit_delay_ms=0, show_keys={next='<C-n>', prev='<C-p>', clear='<leader>ah', bogus='x'}})
  contains(notices[#notices], 'bogus')
  local S = require('rex-sidekick.show')
  local file = vim.api.nvim_buf_get_name(source)
  S.show({{file=file, line=1}, {file=file, line=2}})
  local host = vim.api.nvim_get_current_win()
  local win
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(w).relative == 'win' then win = w end
  end
  local lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)
  eq(lines, {' ◀ prev  1/2  next ▶  ✕ ', ' ctrl+p       ctrl+n \\ah'})
  -- A key wider than its button widens it, and the click targets move too.
  vim.g.mapleader = ' '
  S.focus(1)
  lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)
  eq(lines, {' ◀ prev  1/2  next ▶    ✕    ', ' ctrl+p       ctrl+n space+ah'})
  vim.g.mapleader = nil
  local col = vim.fn.strdisplaywidth(lines[1]:sub(1, lines[1]:find('✕', 1, true) - 1)) + 1
  local real = vim.fn.getmousepos
  vim.fn.getmousepos = function() return {winid=win, line=2, wincol=col} end
  vim.api.nvim_set_current_win(win)
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(0, 'n')) do
    if map.lhs == '<LeftRelease>' then map.callback() end
  end
  eq(S.status().index, 1)  -- the hint line isn't a button
  vim.fn.getmousepos = function() return {winid=win, line=1, wincol=col} end
  vim.api.nvim_set_current_win(win)
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(0, 'n')) do
    if map.lhs == '<LeftRelease>' then map.callback() end
  end
  vim.fn.getmousepos = real
  eq({S.status().total, vim.api.nvim_get_current_win()}, {0, host})
  S.show({{file=file, line=1}, {file=file, line=2}})
  vim.fn.maparg('<C-p>', 'n', false, true).callback()
  eq(S.status().index, 2)
  vim.fn.maparg('<leader>ah', 'n', false, true).callback()
  eq(S.status().total, 0)
  for _, lhs in ipairs({'<C-n>', '<C-p>', '<leader>ah'}) do vim.keymap.del('n', lhs) end
end)

test('assigning a default registers this Neovim for the show script', function()
  local S = require('rex-sidekick.show')
  M.assign_default_agent()  -- one candidate, so no picker
  eq(vim.fn.readfile(S.registry_file('agent1')), {vim.v.servername})
  M.send_show_instructions()
  local text = sent(1).text
  contains(text, 'For the rest of this session: ')
  contains(text, 'bin/rex-sidekick-show')
  assert(not text:find(vim.v.servername, 1, true), 'socket leaked into the instructions')
end)

test('registering prunes entries whose Neovim is gone', function()
  local S = require('rex-sidekick.show')
  local dir = vim.fs.dirname(S.registry_file('x'))
  vim.fn.mkdir(dir, 'p')
  local live = vim.fn.tempname()
  local server = vim.fn.serverstart(live)
  vim.fn.writefile({live}, S.registry_file('live'))
  vim.fn.writefile({vim.fn.tempname()}, S.registry_file('dead'))  -- never listened on
  S.register('mine')
  eq(vim.fn.filereadable(S.registry_file('dead')), 0)
  eq(vim.fn.filereadable(S.registry_file('live')), 1)
  eq(vim.fn.filereadable(S.registry_file('mine')), 1)
  vim.fn.serverstop(server)
end)

test('install_skill links the skill, repoints its own links, spares the rest', function()
  local root, source = vim.fn.tempname(), vim.fn.getcwd() .. '/skills/rex-sidekick-show'
  local fresh, stale, foreign = root .. '/fresh', root .. '/stale', root .. '/foreign'
  vim.fn.mkdir(stale, 'p')
  vim.uv.fs_symlink('/old/checkout/skills/rex-sidekick-show', stale .. '/rex-sidekick-show')
  vim.fn.mkdir(foreign .. '/rex-sidekick-show', 'p')  -- a real directory, not ours
  M.setup({install_skill = {fresh, stale, foreign}})
  eq(vim.uv.fs_readlink(fresh .. '/rex-sidekick-show'), source)
  eq(vim.uv.fs_readlink(stale .. '/rex-sidekick-show'), source)
  eq(vim.uv.fs_lstat(foreign .. '/rex-sidekick-show').type, 'directory')
  contains(notices[#notices], 'not replacing')
  M.install_skill(fresh)  -- idempotent
  eq(vim.uv.fs_readlink(fresh .. '/rex-sidekick-show'), source)
  eq(vim.fn.filereadable(fresh .. '/rex-sidekick-show/scripts/rex-sidekick-show'), 1)
end)

test('auto_assign_default takes the one agent in the next tab over', function()
  local S = require('rex-sidekick.show')
  -- This pane's tab comes first in its session, so "first other" skips it.
  sessions = {{session_id='ws', label='1', windows={{window_id='own', label='1'}, {window_id='other', label='2'}}}}
  os.remove(S.registry_file('agent1'))  -- earlier tests registered it too
  M.setup({auto_assign_default=true, submit_delay_ms=0})
  vim.wait(0)
  eq(vim.fn.readfile(S.registry_file('agent1')), {vim.v.servername})
end)

-- rex.lua, from what `rex do` returns.
local function rex_mock(answer)
  local seen = {}
  vim.system = function(cmd, opts)
    local args = vim.json.decode(cmd[5])
    table.insert(seen, {cmd = cmd, args = args, script = opts.stdin})
    return {wait = function()
      return {code = 0, stdout = vim.json.encode(answer(args)), stderr = ''}
    end}
  end
  -- Not the copy reset() mocked for the plugin's own tests.
  package.loaded['rex-sidekick.rex'] = nil
  return seen, require('rex-sidekick.rex')
end
local claude_pane = {session_id = 'session:s1', window_id = 'window:w1', block_id = 'block:01a1-5861',
  label = 'shell',
  status = {records = {{state = 'idle', app = 'claude', updated_at = '2026-10-30T19:33:44.311-05:00'}}},
  process = {foreground = {pid = 10, name = 'claude-code-wrapper-1.15.0', argv0 = 'claude', cwd = '/src/tsk'}}}

test('Rex: a pane holds an agent while its program is one', function()
  local _, R = rex_mock(function() return {} end)
  eq(R.agent_from(claude_pane), {block_id = 'block:01a1-5861', window_id = 'window:w1',
    session_id = 'session:s1', kind = 'claude', cwd = '/src/tsk', status = 'idle'})
  -- A shell with what the agent left behind is no agent.
  eq(R.agent_from({block_id = 'block:2', status = {records = {{state = 'done', app = 'claude'}}},
    process = {foreground = {argv0 = '-zsh', name = 'zsh'}}}), nil)
  -- Named, reporting nothing, and JSON's nulls where Rex has nothing to say.
  local codex = R.agent_from(vim.json.decode([[{"block_id":"block:3","label":"codex-t12",
    "status":{"records":{}},"process":{"foreground":{"argv0":"node","script":"/usr/lib/codex","cwd":null}}}]]))
  eq({codex.kind, codex.name, codex.status}, {'codex', 'codex-t12', nil})
  eq({R.kind_of('gemini'), R.kind_of('gemini-tool'), R.kind_of(vim.NIL)}, {'gemini', nil, nil})
end)

local listing = {sessions = {
  {session_id = 'session:a', label = 'busy', windows = {
    {window_id = 'window:01a1-bb2c8996', label = 'Window bb2c8996'},
    {window_id = 'window:01a1-08fb9193', label = 'review'}}},
  {session_id = 'session:01a1-0b0b0b0b', label = 'Session 0b0b0b0b', windows = vim.empty_dict()}}}

test('Rex: sessions keep their order, and made-up labels become numbers', function()
  local _, R = rex_mock(function() return listing end)
  eq(R.list_sessions(), {
    {session_id = 'session:a', label = 'busy', windows = {
      {window_id = 'window:01a1-bb2c8996', label = '1'},
      {window_id = 'window:01a1-08fb9193', label = 'review'}}},
    {session_id = 'session:01a1-0b0b0b0b', label = '2', windows = {}}})
end)

test('Rex: agents carry the labels of their session and tab', function()
  local _, R = rex_mock(function()
    local pane = vim.deepcopy(claude_pane)
    pane.session_id, pane.window_id = 'session:a', 'window:01a1-08fb9193'
    return vim.tbl_extend('force', listing, {panes = {pane}})
  end)
  local agent = R.list_agents()[1]
  eq({agent.kind, agent.session_label, agent.window_label}, {'claude', 'busy', 'review'})
end)

test('Rex: starting types the command into the shell and waits for the agent', function()
  local seen, R = rex_mock(function(args)
    if args.line then return {ok = true} end
    return {sessions = {}, panes = {claude_pane}}
  end)
  local ok = R.start_agent('block:01a1-5861', 'claude',
    {'--append-system-prompt-file', "/tmp/it's here"}, 'reviewer')
  eq(ok, true)
  eq(seen[1].args, {block_id = 'block:01a1-5861', label = 'reviewer',
    line = [[claude --append-system-prompt-file '/tmp/it'\''s here']]})
  contains(seen[1].script, 'set_block_label')
  eq(seen[2].args, {panes = true, block_id = 'block:01a1-5861'})
end)

test('Rex: text over lines goes as a paste, and Return on its own', function()
  local seen, R = rex_mock(function() return {ok = true} end)
  eq(R.send_text('block:1', 'one\ntwo'), true)
  eq(R.submit('block:1'), true)
  eq(seen[1].args, {block_id = 'block:1', text = 'one\ntwo'})
  eq(seen[2].args, {block_id = 'block:1', submit = true})
  contains(seen[1].script, 'type = "paste"')
end)

vim.system = real_system
print(string.format('%d regression tests passed', passed))
vim.cmd('qa!')
