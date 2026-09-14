# herdr-sidekick

Link a coding-agent in a [herdr](https://herdr.dev) pane with Neovim. Send 
prompts, file annotations and selection references to the agent.

## Two modes

- **The sidekick agent** -- `send()` and everything built on it
  (`send_selection()`, `prompt()`, `annotate()`'s own sends, the batch
  annotation sends) target one specific agent: the assigned default, once
  one's been assigned. Assignment happens one of two ways:
  - `assign_default_agent()` (`<leader>ad`) -- explicitly, any time: a
    picker over every currently running agent (any tab/workspace).
  - Automatically the first time `send()` runs with nothing assigned yet
    (or after the assigned one has stopped running -- re-checked fresh
    before every send, never assumed still there): a chooser to either
    start a new agent in this tab or pick one of the other currently
    running ones, whichever becomes the new default. Nothing is sent if
    that chooser is cancelled.
  - `start_sidekick_agent_pane()` (`<leader>ac`/`<leader>ax`/`<leader>aa`)
    -- whatever it reveals or starts also becomes the new default, the same
    as picking it from a chooser. It's the primitive the "start a new one"
    branch above uses too.
- **Any other agent** -- `send_to_agent()`/`send_selection_to_agent()` send
  a reference to a running herdr agent outside this tab. Sends directly if
  there's exactly one other candidate; otherwise shows a picker.

## Requirements

- Neovim >= 0.10 (uses `vim.system`)
- herdr, with Neovim running inside a herdr pane
- The agent CLI (`claude`, ...) on `$PATH`

## Install

Local checkout (no published tag yet):

```lua
vim.opt.rtp:prepend(vim.fn.expand("~/dev/herdr-sidekick"))
require("herdr-sidekick").setup({})
```

Once pushed to GitHub, with `vim.pack`:

```lua
vim.pack.add({ "https://github.com/<you>/herdr-sidekick" })
require("herdr-sidekick").setup({})
```

## Usage

No default keymaps -- map the functions:

```lua
vim.keymap.set({ "n", "x" }, "<leader>ac", function()
  require("herdr-sidekick").start_sidekick_agent_pane()
end, { desc = "herdr-sidekick: start or reveal sidekick agent pane" })

vim.keymap.set({ "n", "x" }, "<leader>ap", function()
  require("herdr-sidekick").prompt()
end, { desc = "herdr-sidekick: prompt agent" })

vim.keymap.set("x", "<leader>as", function()
  require("herdr-sidekick").send_selection()
end, { desc = "herdr-sidekick: send selection to sidekick agent" })

vim.keymap.set("n", "<leader>as", function()
  require("herdr-sidekick").send()
end, { desc = "herdr-sidekick: send file reference to sidekick agent" })

vim.keymap.set("x", "<leader>at", function()
  require("herdr-sidekick").send_selection_to_agent()
end, { desc = "herdr-sidekick: send selection to other agent" })

vim.keymap.set("n", "<leader>at", function()
  require("herdr-sidekick").send_to_agent()
end, { desc = "herdr-sidekick: send file reference to other agent" })

vim.keymap.set({ "n", "x" }, "<leader>an", function()
  require("herdr-sidekick").annotate()
end, { desc = "herdr-sidekick: annotate selection/line" })

vim.keymap.set("n", "<leader>al", function()
  require("herdr-sidekick").annotation_list()
end, { desc = "herdr-sidekick: list annotations" })

vim.keymap.set("n", "<leader>ad", function()
  require("herdr-sidekick").assign_default_agent()
end, { desc = "herdr-sidekick: assign default sidekick agent" })
```

- `start_sidekick_agent_pane({ kind? })` -- reveals the sidekick agent
  running in this Neovim pane's herdr tab, or starts one. With more than
  one tool configured and no `kind` given, shows a picker to choose which
  to start (or reveal, if more than one matching agent is already running).
  Whatever it reveals or starts becomes the new default agent (see below),
  same as picking it from a chooser; it's also the primitive the "start a
  new one" branch of `send()`'s own chooser uses.
- `assign_default_agent()` -- a picker over every currently running agent
  (any tab or workspace, skipped when there's only one candidate) to assign
  as the one `send()` targets from now on. The current default, if it's
  still running, is marked with a leading `*` in that list.
- `send({ text?, range?, submit?, kind?, full_path?, on_sent?, on_cancel? })` -- sends text into
  the target agent's input, unsubmitted by default. With no `text`, sends a
  reference to the current file, or `path/to/file.lua:12-34` if `range` is
  given. Paths default to absolute when the target agent's cwd differs
  from ours or is unknown, and relative otherwise; `full_path` overrides this.
  Focuses the pane afterward automatically, but only when it's in this
  Neovim pane's own herdr tab -- not attempted at all otherwise, same for
  every other function here that ends up sending somewhere. The target is
  the assigned default agent, re-checked fresh (never assumed still
  running); with none assigned yet, or once the assigned one has stopped
  running, shows a chooser to either start a new one in this tab or pick
  one of the other running agents -- whichever is chosen becomes the new
  default. Nothing is sent if that chooser is cancelled. `kind` only
  applies to the "start a new one" branch of that chooser. `on_sent` runs
  after successful delivery; `on_cancel` runs if selection is cancelled,
  agent startup fails, or delivery fails.
- `send_selection({ submit?, kind?, full_path? })` -- reference for the
  active visual selection, to the sidekick agent.
- `prompt({ kind?, full_path? })` -- opens a floating multiline input,
  pre-filled with a reference to the active visual selection if there is
  one (blank otherwise). `<CR>` sends the buffer's contents to the sidekick
  agent and submits; `<C-t>` sends it to a different running herdr agent instead.
  Both send keys swap a still-unedited pre-filled reference for its full-path
  form when the target agent's cwd differs from ours (unless `full_path`
  overrides this). Cancelling a picker or a failed send keeps the draft open.
  `<C-CR>`/`<M-CR>`
  (Option+Enter) insert a literal newline; `<Esc>` closes without sending.
- `send_to_agent({ text?, range?, submit?, exclude_self?, full_path?, on_sent?, on_cancel? })`
  -- same as `send()`, but to a running herdr agent outside this tab: sends
  directly if there's exactly one other agent, otherwise shows a picker
  listing each candidate as `kind  name  [workspace:tab]  cwd`. `exclude_self`
  defaults to `true`. `full_path`, left unset, defaults to full path if the
  chosen agent's cwd differs from ours, relative if it matches. `on_sent`/
  `on_cancel` are optional callbacks for the send outcome.
- `send_selection_to_agent({ submit?, exclude_self?, full_path? })`
  -- selection version.

Every running-agent picker shows both kind and name. The new-agent kind
picker shows the configured name; starting the agent appends a pane suffix
to make that name unique.

## Annotations

Build up several short comments as you read through code, then send them
all to the agent in one batch.

- `annotate()` -- opens a small floating comment box for the active visual
  selection, or the cursor line if there's none. `<CR>` saves it to the
  pending batch and closes; `<C-s>`/`<C-t>` save it and also send just this
  one annotation immediately (to the sidekick agent or a different one),
  removing it from the pending list right after. `<S-CR>`/`<M-CR>` insert a
  literal newline. `<Esc>` closes without saving. Re-annotating an
  already-annotated spot (exact same file and range) reopens it pre-filled
  for editing instead of stacking a duplicate; saving that edit with the
  box emptied out removes it. A `C>` sign in the gutter marks annotated
  lines.
- `annotation_list()` -- only one open at a time (a second call refocuses
  it). A floating list of every pending annotation, grouped by file and
  ordered by where it currently sits within that file (not creation order),
  each shown as its `path:Lstart-Lend` reference followed by its comment
  text. `j`/`k`/arrow keys move between annotations. Moving the cursor
  previews the entry in the window behind the list, opening its file if
  needed and highlighting its range. `d` deletes the one under the cursor;
  `<CR>` jumps to its location (closing the list, leaving the annotation in
  place); `<C-s>`/`<C-t>` batch-send everything to the sidekick agent or
  another one; `q`/`<Esc>` close.
- `send_annotation(id, { kind? })` / `send_annotation_to_agent(id)` -- send
  one specific pending annotation immediately and remove it from the
  pending list.
- `send_annotations({ kind?, on_sent? })` -- sends every pending annotation
  to the sidekick agent as one message (same grouping and ordering as
  `annotation_list()`) and submits immediately, then clears them all.
- `send_annotations_to_agent({ on_sent?, on_cancel? })` -- same, but to a
  different running herdr agent (a picker if there's more than one).

Annotations are in-memory only -- they don't persist across a Neovim
restart. Successful sends remove the sent annotations; cancelling selection
or a failed send leaves them pending. References use absolute paths when
the receiving agent's cwd differs from ours. If edits delete an annotated
tail of a loaded buffer, its range is clamped to the nearest surviving line.

## Configuration

Defaults shown:

```lua
require("herdr-sidekick").setup({
  tools = {
    -- Keyed by herdr agent `--kind`. `cmd` is extra CLI args for the tool
    -- (or a function returning them), not the binary name.
    claude = { cmd = {} }, -- name defaults to the key ("claude")
  },
  direction = "right", -- pane split direction: "right" | "down"
  ratio = 0.6,          -- the ORIGINAL pane's share of the split, not the new agent pane's
  start_retries = 8,    -- `agent start` retries while the pane's shell boots
  start_retry_ms = 400,
  submit_delay_ms = 200, -- gap between pasting text and the Enter that submits it
  auto_assign_default = false, -- see below
})
```

`auto_assign_default`, once `true`, silently pre-assigns the default agent at
`setup()` -- no chooser -- in either of two unambiguous cases: exactly one
agent already running in this Neovim pane's own tab, or failing that, exactly
one agent running in the *first* other tab of this pane's workspace (lowest
herdr tab-creation `number` among tabs other than this pane's own -- not tab
labels, which are arbitrary and freely renamed). Anything ambiguous at either
step (zero or multiple candidates) is left alone for
`assign_default_agent()`/the normal first-`send()` chooser instead of
guessing -- handy for a declarative layout (e.g.
[herdr-plugin-workspace-manager](https://github.com/razajamil/herdr-plugin-workspace-manager))
that always starts an agent pane alongside Neovim's own.

## Status

Regression tests run in headless Neovim with mocked herdr responses:

```sh
NVIM_LOG_FILE=/tmp/herdr-sidekick-test.log nvim --headless -u NONE -i NONE -l tests/regression.lua
```

Live herdr integration remains unverified.
