-- herdr-sidekick.annotate: build up per-line/range comments as you read
-- through code, then batch-send all of them to the agent in one shot.
--
-- A small floating box per annotation, a gutter sign so you can see what's
-- marked (the comment text itself only shows in the list view or the live
-- preview highlight, not written inline into the buffer), and re-annotating
-- an already-annotated spot edits it in place rather than stacking a
-- duplicate. Wired into herdr-sidekick's own send()/send_to_agent() for the
-- batch step.
--
-- Pure UI + storage: this module knows nothing about herdr or agents.
-- init.lua's M.annotate()/M.annotation_list()/M.send_annotations*() do that
-- wiring (and the list view's own <C-s>/<C-t> keymaps below reach back into
-- it via a lazy `require("herdr-sidekick")` inside the callback -- safe
-- because it only runs on a later keypress, well after both modules have
-- finished loading, unlike a require at this file's top level would be).
local M = {}

local ns = vim.api.nvim_create_namespace("herdr_sidekick_annotate")

-- list()'s live preview highlight, in its own namespace (kept separate from
-- ns's persistent per-annotation extmarks so clearing one never touches the
-- other). `link` rather than a copied+edited highlight table (unlike
-- init.lua's FloatTitle/FloatFooter handling): there's no attribute to strip
-- here, so following "Visual" as the colorscheme changes needs no
-- ColorScheme autocmd of its own.
local preview_ns = vim.api.nvim_create_namespace("herdr_sidekick_annotate_preview")
vim.api.nvim_set_hl(0, "HerdrSidekickAnnotatePreview", { link = "Visual", default = true })

-- list()'s dimmed reference text (`path:` plus format_range()'s suffix), in
-- its own namespace so refresh() can clear and reapply it independently of
-- anything else in that buffer. Linked to "Comment" (a muted/darker color in
-- effectively every colorscheme) rather than a copied+edited table: nothing
-- here needs to strip an attribute, just follow the theme, same reasoning as
-- the preview highlight above.
local list_ref_ns = vim.api.nvim_create_namespace("herdr_sidekick_annotate_list_ref")
vim.api.nvim_set_hl(0, "HerdrSidekickAnnotateRef", { link = "Comment", default = true })

---A line range, optionally narrowed to exact columns. Without them it
---covers whole lines, which is what a linewise selection or a bare cursor
---position gives; with them it is the precise run a charwise selection
---actually covered. Columns are 0-indexed byte offsets, `start_col`
---inclusive and `end_col` exclusive -- extmark conventions, since that is
---what every consumer here ultimately hands them to. They are always set or
---unset together.
---@class herdr-sidekick.Range
---@field [1] integer 1-indexed start line
---@field [2] integer 1-indexed end line
---@field start_col? integer
---@field end_col? integer

---The `:15-18` / `:15:11-18:4` suffix for a reference, appended to a path by
---format_one() and the list view below, and by init.lua's own reference().
---Lives here (rather than in init.lua, which can't be required from this
---file's top level) so the three of them share one definition of the
---format. Columns are rendered 1-indexed and inclusive on both ends -- how
---an editor reports a column, and how `col()` would have reported the ones
---this range was built from -- rather than in the 0-indexed half-open form
---they're stored in.
---@param range herdr-sidekick.Range
---@return string
function M.format_range(range)
  if range.start_col and range.end_col then
    return string.format("%d:%d-%d:%d", range[1], range.start_col + 1, range[2], range.end_col)
  end
  return string.format("%d-%d", range[1], range[2])
end

---@class herdr-sidekick.Annotation
---@field id integer
---@field bufnr integer
---@field file string absolute path, resolved when the annotation was made
---@field extmark_id integer
---@field start_line integer 1-indexed; kept live via the extmark while the buffer stays loaded
---@field end_line integer
---@field start_col integer? 0-indexed byte offset; nil for a whole-line annotation
---@field end_col integer? 0-indexed, exclusive
---@field text string

---@type herdr-sidekick.Annotation[]
local annotations = {}
local next_id = 1

-- Set by list() while it's open, cleared when it closes: lets add()/
-- delete()/clear() keep an already-open list in sync with itself -- e.g.
-- annotating a new spot via M.add() while the list is open used to leave it
-- showing a stale set until manually reopened.
local on_change

-- Tracks the one list() float allowed open at a time (mirrors prompt()'s
-- own active_prompt in init.lua): a second call refocuses it rather than
-- stacking a duplicate on top. Holds { win } or nil.
local active_list

local function notify_change()
  if on_change then
    on_change()
  end
end

---@return boolean
function M.is_empty()
  return #annotations == 0
end

---An annotation's current range, following its extmark while the buffer is
---loaded (so edits above it keep the numbers correct); falls back to the
---range captured at its last edit once the buffer's gone.
---@param a herdr-sidekick.Annotation
---@param target_bufnr? integer reopened buffer to use for bounds checking
---@return herdr-sidekick.Range
local function current_range(a, target_bufnr)
  local start_line, end_line = a.start_line, a.end_line
  local start_col, end_col = a.start_col, a.end_col
  if vim.api.nvim_buf_is_loaded(a.bufnr) then
    local ok, mark = pcall(vim.api.nvim_buf_get_extmark_by_id, a.bufnr, ns, a.extmark_id, { details = true })
    if ok and mark and mark[1] then
      local end_row = (mark[3] and mark[3].end_row) or mark[1]
      start_line, end_line = mark[1] + 1, end_row + 1
      -- Only for an annotation that had columns to begin with: a whole-line
      -- one's extmark sits at column 0 of each end and means "these lines",
      -- not "this zero-width run at the start of them".
      if start_col then
        start_col = mark[2]
        end_col = (mark[3] and mark[3].end_col) or mark[2]
      end
    end
  end
  -- Deleting the annotated tail can leave an extmark just past EOF. Keep
  -- the comment attached to the nearest surviving line, including in an
  -- emptied buffer. The extmark itself stays intact so undo restores it.
  local bufnr = target_bufnr or a.bufnr
  local loaded = vim.api.nvim_buf_is_loaded(bufnr)
  local range = { start_line, end_line }
  if loaded then
    local last = vim.api.nvim_buf_line_count(bufnr)
    range[1] = math.max(1, math.min(start_line, last))
    range[2] = math.max(range[1], math.min(end_line, last))
  end
  if start_col and loaded then
    -- The same clamp one dimension down, for the same reason: the annotated
    -- text itself can be shortened or deleted from under the extmark. A span
    -- left covering nothing at all degrades to the whole line rather than
    -- rendering as an empty (or backwards) run.
    local function length(lnum)
      return #(vim.api.nvim_buf_get_lines(bufnr, lnum - 1, lnum, false)[1] or "")
    end
    local sc = math.max(0, math.min(start_col, length(range[1])))
    local ec = math.max(0, math.min(end_col, length(range[2])))
    if range[1] ~= range[2] or ec > sc then
      range.start_col, range.end_col = sc, ec
    end
  elseif start_col then
    range.start_col, range.end_col = start_col, end_col
  end
  return range
end

---Every pending annotation, grouped by file (alphabetically) and ordered by
---where it currently sits within that file -- rather than `annotations`'
---own creation order, which is what you'd get iterating it directly. Used
---anywhere annotations are shown or sent as a set (M.render(), the list
---view); a fresh copy each call, since current_range() reflects live
---extmark positions that can shift between calls.
---@return herdr-sidekick.Annotation[]
local function sorted_annotations()
  local sorted = {}
  for _, a in ipairs(annotations) do
    table.insert(sorted, a)
  end
  table.sort(sorted, function(a, b)
    if a.file ~= b.file then
      return a.file < b.file
    end
    local ra = current_range(a)
    local rb = current_range(b)
    if ra[1] ~= rb[1] then
      return ra[1] < rb[1]
    end
    -- Two annotations can now share a line, covering different columns of
    -- it, so the start line alone no longer orders them. A whole-line one
    -- sorts first: it starts at column 0, which is where a missing
    -- start_col effectively is.
    return (ra.start_col or 0) < (rb.start_col or 0)
  end)
  return sorted
end

---(Re)place `a`'s extmark at `range` on `bufnr` for `text`, dropping any
---previous one first -- simplest correct way to handle both a fresh
---annotation and moving an edited one onto a different buffer (the file was
---closed and reopened since), rather than branching update-in-place logic
---for the common case.
---@param a herdr-sidekick.Annotation
---@param bufnr integer
---@param range herdr-sidekick.Range
---@param text string
local function place_extmark(a, bufnr, range, text)
  if a.extmark_id and vim.api.nvim_buf_is_valid(a.bufnr) then
    pcall(vim.api.nvim_buf_del_extmark, a.bufnr, ns, a.extmark_id)
  end

  -- Column 0 to column 0 for a whole-line range (a single line therefore
  -- getting a zero-width mark at its start, which is all that's needed to
  -- track it), or the selection's own byte offsets when it had them -- so
  -- the mark shifts with edits *within* the line too, not just with lines
  -- inserted above it.
  a.extmark_id = vim.api.nvim_buf_set_extmark(bufnr, ns, range[1] - 1, range.start_col or 0, {
    end_row = range[2] - 1,
    end_col = range.end_col or 0,
    right_gravity = false,
    end_right_gravity = true,
    -- sign_text/sign_hl_group attached directly to the extmark (rather than
    -- a legacy sign_place()) is what keeps the gutter mark riding along with
    -- the range as the buffer is edited, with no autocmd bookkeeping needed.
    -- No virt_text: the comment itself only shows in the list view
    -- (annotation_list()) and the live preview highlight, not inline in the
    -- buffer.
    sign_text = "C>",
    sign_hl_group = "DiagnosticInfo",
  })
  a.bufnr = bufnr
  a.start_line, a.end_line = range[1], range[2]
  a.start_col, a.end_col = range.start_col, range.end_col
  a.text = text
end

---@param id integer
function M.delete(id)
  for i, a in ipairs(annotations) do
    if a.id == id then
      if vim.api.nvim_buf_is_valid(a.bufnr) then
        pcall(vim.api.nvim_buf_del_extmark, a.bufnr, ns, a.extmark_id)
      end
      table.remove(annotations, i)
      notify_change()
      return
    end
  end
end

function M.clear()
  for _, a in ipairs(annotations) do
    if vim.api.nvim_buf_is_valid(a.bufnr) then
      pcall(vim.api.nvim_buf_del_extmark, a.bufnr, ns, a.extmark_id)
    end
  end
  annotations = {}
  notify_change()
end

---Combined text for every pending annotation, one reference-then-comment
---block per annotation (blank line separated), prefixed with a fixed
---instruction line so the agent isn't left guessing whether a bare list of
---file:line + comment means "fix these", "explain these", or just FYI. For
---handing to send()/send_to_agent(). `full` picks path/to/file.lua vs its
---full-path form, same meaning as reference()'s own `full` elsewhere in this
---plugin.
---@param a herdr-sidekick.Annotation
---@param full boolean
---@return string
local function format_one(a, full)
  local shown = vim.fn.fnamemodify(a.file, full and ":p" or ":.")
  local ref = shown .. ":" .. M.format_range(current_range(a))
  return ref .. "\n" .. a.text
end

---@param full boolean
---@return string?
function M.render(full)
  if #annotations == 0 then
    return nil
  end
  local chunks = {}
  for _, a in ipairs(sorted_annotations()) do
    table.insert(chunks, format_one(a, full))
  end
  return "Review these annotations:\n\n" .. table.concat(chunks, "\n\n")
end

---Same as render(), but for a single annotation -- annotate()'s own
---`<C-s>`/`<C-t>` use this to send just the one being captured, immediately,
---rather than adding it to the pending batch.
---@param id integer
---@param full boolean
---@return string?
function M.render_one(id, full)
  for _, a in ipairs(annotations) do
    if a.id == id then
      return "Review this annotation:\n\n" .. format_one(a, full)
    end
  end
  return nil
end

---Open the small, one-line-tall floating comment box: `initial_text`
---pre-fills it (editing an existing annotation), or nil for a blank one.
---`<CR>` calls `callback` with the buffer's final text and `"save"`; `<C-s>`/
---`<C-t>` do the same but with `"send"`/`"send_other"`, for M.add() to send
---just this one annotation immediately instead of adding it to the pending
---batch; `<C-y>` likewise, with `"copy"`, to copy it to the clipboard
---instead; `<Esc>` calls `callback` with nil (cancelled, no change). `<S-CR>`/
---`<M-CR>` (Option+Enter) insert a literal newline instead.
---@param initial_text string?
---@param callback fun(text: string?, action: "save"|"send"|"send_other"|"copy"?)
local function open_dialog(initial_text, callback)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false

  local initial = initial_text and vim.split(initial_text, "\n", { plain = true }) or { "" }
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, initial)

  -- One line tall to start, growing (up to max_height, then it scrolls
  -- instead) to fit however many screen rows the buffer's content actually
  -- needs -- not just its logical line count, but each line's own wrapped
  -- height too (linebreak below wraps at word boundaries rather than
  -- mid-word), so a single long line growing past the window's width grows
  -- the box instead of leaving it showing a truncated, scrolled view (the
  -- "<<<" indicator Neovim uses when a window is too short to show a
  -- wrapped line in full).
  local max_height = 10
  local width = math.max(30, math.min(70, math.floor(vim.o.columns * 0.5)))
  local function needed_height()
    local total = 0
    for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
      total = total + math.max(1, math.ceil(vim.fn.strdisplaywidth(line) / width))
    end
    return math.min(max_height, math.max(1, total))
  end
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "cursor",
    width = width,
    height = needed_height(),
    row = 1,
    col = 0,
    style = "minimal",
    border = "rounded",
    title = { { " Annotation ", "HerdrSidekickFloatTitle" } },
    title_pos = "center",
    footer = { { " [<CR>] Save · [<C-s>] Send · [<C-t>] To Other Agent · [<C-y>] Copy ", "HerdrSidekickFloatFooter" } },
    footer_pos = "center",
  })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  -- Covers wrapping as you type (TextChangedI does fire for that); newline()
  -- below additionally calls needed_height() directly since its own
  -- nvim_buf_set_lines() is a programmatic edit that these don't fire for.
  vim.api.nvim_create_autocmd({ "TextChangedI", "TextChanged" }, {
    buffer = buf,
    callback = function()
      if vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_win_set_config(win, { height = needed_height() })
      end
    end,
  })

  local function finish(save, action)
    local text
    if save then
      text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    end
    -- Insert mode is global editor state, not tied to this window -- closing
    -- the box while still in it would otherwise leave whatever becomes the
    -- current window right back in insert mode, typing into it unexpectedly.
    vim.cmd("stopinsert")
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_delete(buf, { force = true })
    end
    callback(text, action)
  end

  -- Splits the current line at the cursor rather than feeding a literal
  -- <CR> through nvim_feedkeys: that would need "n" mode (skip remapping)
  -- to avoid recursing into this same box's own <CR>-saves mapping, and
  -- this reads more directly either way.
  local function newline()
    local row, col = unpack(vim.api.nvim_win_get_cursor(win))
    local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
    vim.api.nvim_buf_set_lines(buf, row - 1, row, false, { line:sub(1, col), line:sub(col + 1) })
    vim.api.nvim_win_set_cursor(win, { row + 1, 0 })
    -- Grows the box with the new line, capped at max_height (beyond that it
    -- scrolls in place rather than the box eating the whole screen).
    vim.api.nvim_win_set_config(win, { height = needed_height() })
    if vim.fn.mode() ~= "i" then
      vim.cmd("startinsert")
    end
  end

  local map_opts = { buffer = buf, nowait = true }
  vim.keymap.set({ "n", "i" }, "<CR>", function() finish(true, "save") end, map_opts)
  vim.keymap.set({ "n", "i" }, "<Esc>", function() finish(false) end, map_opts)
  vim.keymap.set({ "n", "i" }, "<C-s>", function() finish(true, "send") end, map_opts)
  vim.keymap.set({ "n", "i" }, "<C-t>", function() finish(true, "send_other") end, map_opts)
  vim.keymap.set({ "n", "i" }, "<C-y>", function() finish(true, "copy") end, map_opts)
  vim.keymap.set({ "n", "i" }, "<S-CR>", newline, map_opts)
  vim.keymap.set({ "n", "i" }, "<M-CR>", newline, map_opts)

  vim.api.nvim_win_set_cursor(win, { #initial, #initial[#initial] })
  vim.cmd("startinsert!")
end

---Add or edit an annotation for `range` on `bufnr`. Matches against pending
---annotations by file + exact current range, columns included: re-annotating
---an already-annotated spot edits it instead of stacking a duplicate, while
---a different run of the same line is its own annotation. Saving with the
---box left empty removes an existing annotation (a "clear this" gesture); a
---new one just isn't created.
---@param bufnr integer
---@param range herdr-sidekick.Range
function M.add(bufnr, range)
  local path = vim.api.nvim_buf_get_name(bufnr)
  if path == "" then
    vim.notify("herdr-sidekick: can't annotate an unnamed buffer", vim.log.levels.WARN)
    return
  end

  local existing
  for _, a in ipairs(annotations) do
    if a.file == path then
      local r = current_range(a)
      if r[1] == range[1] and r[2] == range[2] and r.start_col == range.start_col and r.end_col == range.end_col then
        existing = a
        break
      end
    end
  end

  open_dialog(existing and existing.text or nil, function(text, action)
    if text == nil then
      return
    end
    if vim.trim(text) == "" then
      if existing then
        M.delete(existing.id)
      end
      return
    end

    local a
    if existing then
      place_extmark(existing, bufnr, range, text)
      a = existing
    else
      a = { id = next_id, bufnr = bufnr, file = path }
      next_id = next_id + 1
      place_extmark(a, bufnr, range, text)
      table.insert(annotations, a)
    end
    notify_change()

    -- <C-s>/<C-t>/<C-y> in the box: send (or copy) just this one annotation
    -- right away instead of leaving it pending for a later batch. Lazy require --
    -- this only runs on a later keypress, well after both modules have
    -- finished loading, unlike a require at this file's top level would be.
    if action == "send" then
      require("herdr-sidekick").send_annotation(a.id)
    elseif action == "send_other" then
      require("herdr-sidekick").send_annotation_to_agent(a.id)
    elseif action == "copy" then
      require("herdr-sidekick").copy_annotation(a.id)
    end
  end)
end

---Floating list of every pending annotation, each shown as its
---`path:Lstart-Lend` (or `path:Lstart:Cstart-Lend:Cend`) reference followed
---by its comment text in full (as written -- not flattened to just the
---first line), one after another with no blank line between them (each
---entry's own reference line is what
---marks where it starts). Sized to fit that content, up to a small cap --
---long lines wrap rather than being cut off, and the window grows enough to
---show one big multi-line annotation properly, but not to fit the entire
---list at once regardless of how much is pending; it scrolls beyond the
---cap instead, same as with more entries than fit. Moving the cursor
---previews the entry under it in the window behind the list -- opening its
---file there if needed and highlighting its exact range -- restored to
---whatever that window had once the list closes, unless you actually jump
---to one. `d` deletes the one under the cursor; `<CR>` jumps to its
---location (closing the list, leaving the annotation in place, and --
---unlike preview -- not restoring the window afterward), not advertised in
---the footer since moving the list cursor already previews each spot;
---`<C-s>`/`<C-t>` batch-send everything to our agent or another one, same
---as prompt()'s own keys; `<C-y>` copies everything to the clipboard
---instead, clearing it the same way a send does; `q`/`<Esc>` close (also
---not advertised, but always available).
function M.list()
  if #annotations == 0 then
    vim.notify("herdr-sidekick: no annotations", vim.log.levels.INFO)
    return
  end

  -- Only one of these open at a time: refocus it rather than stacking a
  -- second one on top.
  if active_list and vim.api.nvim_win_is_valid(active_list.win) then
    vim.api.nvim_set_current_win(active_list.win)
    return
  end

  -- The window "behind" the list float: previewing an annotation as the
  -- cursor moves through the list shows and highlights it there, restored
  -- to whatever it had before opening the list once you close without
  -- jumping via <CR> -- unlike preview, that's a deliberate, permanent
  -- navigation, so it's left as the final state instead of restored.
  local origin_win = vim.api.nvim_get_current_win()
  local origin_buf = vim.api.nvim_win_get_buf(origin_win)
  local origin_cursor = vim.api.nvim_win_get_cursor(origin_win)
  local previewed = false
  local preview_bufnr

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false

  -- Docked to the bottom-right of origin_win (relative to that window, not
  -- the whole editor, so this still makes sense next to a sidebar) rather
  -- than centered over it: the list's own point is to preview an
  -- annotation's location as you move through it, so it shouldn't itself
  -- sit on top of the range being highlighted. row/col leave a couple of
  -- lines/columns of margin rather than flush against that window's own
  -- bottom-right edge -- the float's own border (2 rows, 2 cols) counts
  -- toward its footprint too, so the margin has to be subtracted on top of
  -- that, not instead of it.
  local origin_width = vim.api.nvim_win_get_width(origin_win)
  local origin_height = vim.api.nvim_win_get_height(origin_win)
  local width = math.max(30, math.floor(origin_width * 0.75))
  local margin = 2
  -- A small fixed cap (not one that scales with how much is pending, e.g.
  -- origin_height itself) -- growing is meant to fit one big multi-line
  -- annotation properly, not to show the entire list at once; beyond this
  -- it scrolls instead, same as it would with more entries than fit. Still
  -- bounded by origin_height as a safety floor/ceiling so it never exceeds
  -- the window it's docked to on a short split.
  local min_height = 3
  local max_height = math.max(min_height, math.min(10, origin_height - 6))

  -- row -> the annotation that row belongs to: its reference line, or one
  -- of its own comment lines when multi-line. Rebuilt on every refresh(),
  -- since row numbers shift as annotations are added, edited or removed.
  local row_annotation = {}
  -- record_rows[i] is the row `displayed[i]` (below) starts at -- its
  -- reference line -- what jump_record() below moves between, so
  -- j/k/arrows step by whole annotation regardless of how many comment
  -- lines one has, rather than stopping on every row inside it.
  local record_rows = {}
  -- The file-grouped, in-file-order list build_lines() last iterated --
  -- jump_record() below indexes into this (not `annotations` itself, whose
  -- order is unrelated) to find where the annotation under the cursor sits
  -- among record_rows.
  local displayed = {}
  -- {row (0-indexed), end_col} for each entry's reference text --
  -- applied via list_ref_ns after the buffer content is set, since
  -- build_lines() only returns plain strings.
  local ref_highlights = {}

  ---@return string[]
  local function build_lines()
    local lines = {}
    row_annotation = {}
    record_rows = {}
    ref_highlights = {}
    displayed = sorted_annotations()
    for _, a in ipairs(displayed) do
      table.insert(record_rows, #lines + 1)
      -- Captured before either branch below: #lines right now is exactly
      -- the 0-indexed row the reference line is about to land on, in both
      -- the single- and multi-line cases alike.
      local ref_row = #lines
      local rel = vim.fn.fnamemodify(a.file, ":.")
      local ref = rel .. ":" .. M.format_range(current_range(a))
      local comment_lines = vim.split(a.text, "\n", { plain = true })
      if #comment_lines == 1 then
        table.insert(lines, ref .. "  " .. comment_lines[1])
        row_annotation[#lines] = a
      else
        table.insert(lines, ref)
        row_annotation[#lines] = a
        for _, cl in ipairs(comment_lines) do
          table.insert(lines, cl)
          row_annotation[#lines] = a
        end
      end
      table.insert(ref_highlights, { row = ref_row, end_col = #ref })
    end
    return lines
  end

  local function apply_ref_highlights()
    vim.api.nvim_buf_clear_namespace(buf, list_ref_ns, 0, -1)
    for _, spec in ipairs(ref_highlights) do
      vim.api.nvim_buf_add_highlight(buf, list_ref_ns, "HerdrSidekickAnnotateRef", spec.row, 0, spec.end_col)
    end
  end

  ---@param lines string[]
  ---@return integer
  local function needed_height(lines)
    local total = 0
    for _, line in ipairs(lines) do
      total = total + math.max(1, math.ceil(math.max(1, vim.fn.strdisplaywidth(line)) / width))
    end
    return math.max(min_height, math.min(max_height, total))
  end

  local initial_lines = build_lines()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, initial_lines)
  apply_ref_highlights()
  local height = needed_height(initial_lines)
  -- Fixed once and reused by refresh() below: only `row` moves as the
  -- window's height changes, docked to the same right-hand edge throughout.
  local col = math.max(0, origin_width - width - 2 - margin)

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "win",
    win = origin_win,
    width = width,
    height = height,
    row = math.max(0, origin_height - height - 2 - margin),
    col = col,
    style = "minimal",
    border = "rounded",
    title = { { " Annotations ", "HerdrSidekickFloatTitle" } },
    title_pos = "center",
    footer = { { " [d] Delete · [<C-s>] Send · [<C-t>] To Other Agent · [<C-y>] Copy ", "HerdrSidekickFloatFooter" } },
    footer_pos = "center",
  })
  vim.wo[win].cursorline = true
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  active_list = { win = win }

  ---Rebuilds the buffer content and resizes the window (height, and row to
  ---keep it docked to the bottom) to fit it. Returns the new lines so
  ---callers can clamp the cursor against the new count.
  ---@return string[]
  local function refresh()
    local lines = build_lines()
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    apply_ref_highlights()
    if vim.api.nvim_win_is_valid(win) then
      local h = needed_height(lines)
      -- `relative`/`win`/`col` must all be re-specified alongside `row`
      -- here (unlike the height-only resizes elsewhere in this plugin) --
      -- confirmed via real "Required: ..." errors otherwise, first for
      -- `relative`, then for `col` once that was added.
      vim.api.nvim_win_set_config(win, {
        relative = "win",
        win = origin_win,
        height = h,
        row = math.max(0, origin_height - h - 2 - margin),
        col = col,
      })
    end
    return lines
  end

  -- Shows the annotation under the list cursor in origin_win: loads its
  -- file there if needed, jumps to its range, and highlights the full
  -- range (rather than just moving the cursor) so it's obvious at a glance
  -- which lines the comment is about.
  local function preview()
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local a = row_annotation[row]
    if not a or not vim.api.nvim_win_is_valid(origin_win) then
      return
    end

    if preview_bufnr and vim.api.nvim_buf_is_valid(preview_bufnr) then
      vim.api.nvim_buf_clear_namespace(preview_bufnr, preview_ns, 0, -1)
    end

    local target = vim.fn.bufadd(a.file)
    vim.fn.bufload(target)
    if vim.api.nvim_win_get_buf(origin_win) ~= target then
      vim.api.nvim_win_set_buf(origin_win, target)
    end
    previewed = true
    preview_bufnr = target

    local r = current_range(a, target)
    vim.api.nvim_win_set_cursor(origin_win, { r[1], r.start_col or 0 })
    vim.api.nvim_win_call(origin_win, function()
      vim.cmd("normal! zz")
    end)
    -- A column-precise annotation highlights exactly the run it covers; a
    -- whole-line one highlights through the end of its last line, which
    -- needs both the extra row (end_col 0 of the line *after* it) and
    -- hl_eol to colour past the last character rather than stopping at it.
    if r.start_col then
      vim.api.nvim_buf_set_extmark(target, preview_ns, r[1] - 1, r.start_col, {
        end_row = r[2] - 1,
        end_col = r.end_col,
        hl_group = "HerdrSidekickAnnotatePreview",
      })
    else
      vim.api.nvim_buf_set_extmark(target, preview_ns, r[1] - 1, 0, {
        end_row = r[2],
        end_col = 0,
        hl_group = "HerdrSidekickAnnotatePreview",
        hl_eol = true,
      })
    end
  end

  local function close()
    on_change = nil
    active_list = nil
    if previewed then
      if preview_bufnr and vim.api.nvim_buf_is_valid(preview_bufnr) then
        pcall(vim.api.nvim_buf_clear_namespace, preview_bufnr, preview_ns, 0, -1)
      end
      if vim.api.nvim_win_is_valid(origin_win) then
        vim.api.nvim_win_set_buf(origin_win, origin_buf)
        pcall(vim.api.nvim_win_set_cursor, origin_win, origin_cursor)
      end
    end
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end

  ---Moves the list cursor to the next/previous annotation's own first row
  ---(its reference line) rather than the next/previous buffer row -- so
  ---j/k/arrows step by whole record, not by every row inside a multi-line
  ---one. A no-op past either end, like the plain motions it replaces.
  ---CursorMoved (below) fires preview() for the new position same as any
  ---other cursor movement, so this doesn't need to call it itself.
  ---@param delta 1|-1
  local function jump_record(delta)
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local a = row_annotation[row]
    if not a then
      return
    end
    local idx
    for i, ann in ipairs(displayed) do
      if ann == a then
        idx = i
        break
      end
    end
    local target = idx and record_rows[idx + delta]
    if target then
      vim.api.nvim_win_set_cursor(win, { target, 0 })
    end
  end

  local map_opts = { buffer = buf, nowait = true }
  vim.keymap.set("n", "q", close, map_opts)
  vim.keymap.set("n", "<Esc>", close, map_opts)
  vim.keymap.set("n", "j", function() jump_record(1) end, map_opts)
  vim.keymap.set("n", "k", function() jump_record(-1) end, map_opts)
  vim.keymap.set("n", "<Down>", function() jump_record(1) end, map_opts)
  vim.keymap.set("n", "<Up>", function() jump_record(-1) end, map_opts)
  vim.api.nvim_create_autocmd("CursorMoved", { buffer = buf, callback = preview })
  preview() -- show the first entry immediately, not just after the first move

  -- Keeps this list in sync with itself: add()/delete()/clear() all notify
  -- through this regardless of what triggered them, including another
  -- M.add() call made elsewhere while this list is still open (annotating a
  -- new spot used to leave an already-open list showing a stale set).
  on_change = function()
    if not vim.api.nvim_win_is_valid(win) then
      on_change = nil
      return
    end
    if #annotations == 0 then
      close()
      return
    end
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local lines = refresh()
    vim.api.nvim_win_set_cursor(win, { math.min(row, #lines), 0 })
    preview()
  end

  vim.keymap.set("n", "d", function()
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local a = row_annotation[row]
    if a then
      M.delete(a.id)
    end
  end, map_opts)

  vim.keymap.set("n", "<CR>", function()
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local a = row_annotation[row]
    if not a then
      return
    end
    close()
    if not vim.api.nvim_win_is_valid(origin_win) then
      return
    end
    -- bufadd()/bufload()/win_set_buf() rather than `:edit`: close() just
    -- restored origin_win to whatever it had before the list opened, and if
    -- THAT buffer has unsaved changes, `:edit` (a different file) refuses
    -- with E37 -- happened in practice. Switching the window's buffer via
    -- the API doesn't have that "abandon unsaved changes" guard, since
    -- nothing is actually being closed or discarded, just no longer shown
    -- in this one window.
    local target = vim.fn.bufadd(a.file)
    vim.fn.bufload(target)
    vim.api.nvim_win_set_buf(origin_win, target)
    local r = current_range(a, target)
    vim.api.nvim_win_set_cursor(origin_win, { r[1], r.start_col or 0 })
    vim.api.nvim_set_current_win(origin_win)
  end, map_opts)

  -- Left open across send_annotations_to_agent()'s picker (mirrors
  -- prompt()'s <C-t>): closed only in on_sent, so cancelling the picker
  -- leaves the list intact with everything still pending.
  vim.keymap.set("n", "<C-s>", function()
    require("herdr-sidekick").send_annotations({ on_sent = close })
  end, map_opts)

  vim.keymap.set("n", "<C-t>", function()
    require("herdr-sidekick").send_annotations_to_agent({ on_sent = close })
  end, map_opts)

  vim.keymap.set("n", "<C-y>", function()
    require("herdr-sidekick").copy_annotations({ on_copied = close })
  end, map_opts)
end

return M
