# herdr-sidekick

Link a coding-agent in a [herdr](https://herdr.dev) pane with Neovim. Send prompts, file
references and code annotations to agents without leaving your buffer.

## Requirements

- Neovim >= 0.10 (uses `vim.system`)
- herdr, with Neovim running inside a herdr pane
- The agent CLI (`claude`, ...) on `$PATH`

## Install

With `vim.pack`:

```lua
vim.pack.add({ "https://github.com/matthewhadley/herdr-sidekick" })
require("herdr-sidekick").setup({})
```

Or a local checkout:

```lua
vim.opt.rtp:prepend(vim.fn.expand("~/dev/herdr-sidekick"))
require("herdr-sidekick").setup({})
```

## Usage

No default keymaps -- map the functions you want:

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

### Two ways to send

- **Your sidekick agent** -- `start_sidekick_agent_pane()`, `send()`,
  `send_selection()`, `prompt()` and the annotation sends all talk to one
  agent: your assigned default. The first time you send anything, or
  whenever that agent stops running, you'll be asked to start a new one or
  pick a currently running agent -- that choice becomes the new default.
  Reassign it any time with `assign_default_agent()` (`<leader>ad`).
- **Any other agent** -- `send_to_agent()`/`send_selection_to_agent()` hand
  a reference to a different running herdr agent elsewhere in your herdr
  session, picking automatically if there's only one candidate.

### Commands

References use a relative path by default, and switch to a full path
automatically when the target agent isn't running in this same directory.
In a neo-tree window the reference is the file or directory under the
cursor, not the tree buffer itself.

A reference names the lines you selected -- `src/init.lua:15-18` -- and
narrows to `src/init.lua:15:11-18:4` when a charwise (`v`) selection covered
only part of a line, so selecting a word references the word rather than
everything around it. Columns are 1-indexed and inclusive at both ends. A
linewise (`V`) selection, a charwise one that runs several lines end to end,
and a bare cursor position all stay in the plain line form; a single line
covered end to end still reports its columns, since a mouse drag cannot say
whether you meant the whole line.

- `start_sidekick_agent_pane({ kind? })` -- start or reveal your sidekick
  agent's pane. Asks which tool to start if you've configured more than
  one.
- `assign_default_agent()` -- pick which running agent `send()`/`prompt()`/
  the annotation sends should target from now on.
- `send({ text?, range?, submit?, kind?, full_path? })` -- send text to the
  sidekick agent, or a reference to the current file (or `range`) if no
  `text` is given. Doesn't submit by default -- press Enter in the agent
  pane yourself, or pass `submit = true`.
- `send_selection({ submit?, kind?, full_path? })` -- reference for the
  current visual selection.
- `prompt({ kind?, full_path? })` -- a floating multiline box to compose a
  message before sending, pre-filled with a selection reference if you have
  one selected. `<CR>` sends to the sidekick agent, `<C-t>` to another one,
  `<C-CR>`/`<M-CR>` insert a newline, `<Esc>` cancels.
- `send_to_agent({ text?, range?, submit?, full_path? })` /
  `send_selection_to_agent()` -- same, but to another running agent.

## Annotations

Leave short comments as you read through code, then send them all to the
agent in one batch.

- `annotate()` -- opens a small comment box for the current selection or
  line. `<CR>` saves it to the pending batch; `<C-s>`/`<C-t>` also send just
  that one comment immediately. A `C>` sign in the gutter marks annotated
  lines; re-annotating the same spot edits it instead of duplicating it, and
  saving an empty box removes it. Two different runs of the same line count
  as different spots, so a line can carry more than one comment.
- `annotation_list()` (`<leader>al`) -- a floating list of everything
  pending. Moving through it previews each spot in your buffer, highlighting
  exactly what the comment covers; `d` deletes, `<CR>` jumps to it,
  `<C-s>`/`<C-t>` send the whole batch, `q`/`<Esc>` close.
- `send_annotation(id)` / `send_annotation_to_agent(id)` -- send one pending
  annotation immediately.
- `send_annotations()` / `send_annotations_to_agent()` -- send and clear
  everything pending.

Annotations live in memory only and don't survive a Neovim restart.

## Configuration

Defaults shown:

```lua
require("herdr-sidekick").setup({
  tools = {
    -- Keyed by herdr agent `--kind`. `cmd` is extra CLI args for the tool
    -- (or a function returning them), not the binary name.
    claude = { cmd = {} },
  },
  direction = "right", -- pane split direction: "right" | "down"
  ratio = 0.6, -- share of the split kept by your original (Neovim) pane
  start_retries = 8, -- `agent start` retries while the new pane's shell boots
  start_retry_ms = 400,
  submit_delay_ms = 200, -- gap between pasting text and submitting it
  auto_assign_default = false, -- see below
})
```

`auto_assign_default`, once `true`, silently picks a default agent at
`setup()` whenever it's unambiguous: one agent already running in this tab,
or failing that, one running in the next tab over. Handy for a declarative
layout (e.g.
[herdr-plugin-workspace-manager](https://github.com/razajamil/herdr-plugin-workspace-manager))
that always starts an agent pane alongside Neovim's own. Anything ambiguous
is left for `assign_default_agent()` or the normal chooser instead.

## Status

Regression tests run in headless Neovim against mocked herdr responses (see
`tests/regression.lua`).
