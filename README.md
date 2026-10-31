# herdr-sidekick

Link a coding-agent in a [herdr](https://herdr.dev) or
[Rex](https://www.superlogical.com/rex) pane with Neovim. Send prompts, file
references and code annotations to agents without leaving your buffer, and
let them point you back at code in it.

## Requirements

- Neovim >= 0.10 (uses `vim.system`)
- herdr or Rex, with Neovim running inside one of its panes (see
  [In Rex](#in-rex))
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
  a reference to a different running agent elsewhere in your herdr
  session (in Rex, any session), picking automatically if there's only one candidate.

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
  that one comment immediately, and `<C-y>` copies it to the clipboard
  instead. A `C>` sign in the gutter marks annotated
  lines; re-annotating the same spot edits it instead of duplicating it, and
  saving an empty box removes it. Two different runs of the same line count
  as different spots, so a line can carry more than one comment.
- `annotation_list()` (`<leader>al`) -- a floating list of everything
  pending. Moving through it previews each spot in your buffer, highlighting
  exactly what the comment covers; `d` deletes, `<CR>` jumps to it,
  `<C-s>`/`<C-t>` send the whole batch, `<C-y>` copies it to the clipboard,
  `q`/`<Esc>` close. Copying clears what it copied, the same as a send.
- `send_annotation(id)` / `send_annotation_to_agent(id)` -- send one pending
  annotation immediately.
- `send_annotations()` / `send_annotations_to_agent()` -- send and clear
  everything pending.
- `copy_annotation(id)` / `copy_annotations()` -- the same, but onto the
  clipboard (`+` register), with paths relative to Neovim's cwd.

Annotations live in memory only and don't survive a Neovim restart.

## Showing code

The other direction: the agent points *you* at code. It publishes a list of
stops -- file, line range, a short note -- and Neovim jumps to the first,
highlights its lines and draws the note inline beside them. Step through the
rest yourself; each jump goes into the jumplist, so `<C-o>` takes you back.

While a tour is up, a one-line bar floats a line above the bottom of the
window showing the stop -- `◀ prev  2/4  next ▶  ✕` -- and with `mouse` enabled
clicking it steps through the stops or, on `✕`, ends the tour.

The agent talks to Neovim's own RPC socket through `bin/herdr-sidekick-show`,
a POSIX shell script around `nvim --server` -- no MCP server or other
runtime:

```sh
herdr-sidekick-show <<'JSON'
{"refs": [{"file": "/abs/path.lua", "line": 10, "end_line": 24, "note": "why"}]}
JSON
herdr-sidekick-show next   # or prev, clear, status, focus N
```

The agent never sees Neovim's socket, since that changes every time Neovim
starts. Whenever an agent becomes your default -- `assign_default_agent()`,
the first-send chooser, starting one, or `auto_assign_default` -- Neovim
records its socket under that agent's pane in
`$XDG_STATE_HOME/herdr-sidekick/servers/` (default `~/.local/state`), and the
script looks itself up there. Restart Neovim, let it pick the same agent
again, and the agent's next call reaches the new instance.

The agent still has to know the script exists. For agents started from
Neovim, put `show_instructions()` in their system prompt through
`tools.*.cmd` (below); for one that was already running, call
`send_show_instructions()` once, which pastes the same text in as a message.
If the agent's shell is sandboxed, the sandbox has to allow connecting to
Neovim's socket (for Claude Code, `sandbox.network.allowUnixSockets`).

Or install it as an agent skill, so every agent has it without either step.
`skills/herdr-sidekick-show/` holds the same text as `show_instructions()` --
which reads it from there -- with the script alongside. Let `setup()` link
it into each agent's skills directory:

```lua
require("herdr-sidekick").setup({
  install_skill = { "~/.claude/skills", "~/.agents/skills" }, -- Claude Code, Codex
})
```

A link rather than a copy, so the skill updates with the plugin; the script
inside is itself a symlink back to `bin/`, which a copy would break. A link
left by another checkout of the plugin is repointed at the one Neovim
loaded; anything else already called `herdr-sidekick-show` there is left
alone with a warning. `install_skill(dirs)` does the same on demand.

The agent loads it when a request looks like it wants code shown; to be sure,
invoke it by name -- `/herdr-sidekick-show where is the retry logic?` in
Claude Code, `$herdr-sidekick-show ...` in Codex. The agent still has to be
your default in Neovim for the call to reach it.

- `show_next()` / `show_prev()` -- step through the stops, wrapping round.
- `show_clear()` -- remove the highlights and notes.
- `show_instructions()` -- the instructions described above, as text.
- `send_show_instructions()` -- paste them into your default agent and submit.

```lua
vim.keymap.set("n", "]r", function()
  require("herdr-sidekick").show_next()
end, { desc = "herdr-sidekick: next shown location" })

vim.keymap.set("n", "[r", function()
  require("herdr-sidekick").show_prev()
end, { desc = "herdr-sidekick: previous shown location" })

vim.keymap.set("n", "<leader>ah", function()
  require("herdr-sidekick").show_clear()
end, { desc = "herdr-sidekick: clear shown locations" })

vim.keymap.set("n", "<leader>ai", function()
  require("herdr-sidekick").send_show_instructions()
end, { desc = "herdr-sidekick: send show instructions to agent" })
```

The note, the `▌` beside it and the navigation bar are pink (`#FF8FC7`) by
default, so the agent's words stand out from the code; the stop's lines are
tinted with `CursorLine`. Override any of them:

| group | colours | default |
| --- | --- | --- |
| `HerdrSidekickShowNote` | the note text | `#FF8FC7` |
| `HerdrSidekickShowBar` | the `▌` beside the note | `#FF8FC7` |
| `HerdrSidekickShowNav` | the navigation bar | `#FF8FC7`, bold, on `StatusLine`'s background |
| `HerdrSidekickShowRange` | the stop's lines | linked to `CursorLine` |

### Giving new agents the instructions

`herdr agent start` (and in Rex, the plugin itself) types the launch
command into the new pane's shell, so
passing the full text as an argument leaves it wrapped across the
scrollback. Hand the agent a file instead.

Claude reads a system-prompt file at launch, so a temp file is fine:

```lua
claude = {
  cmd = function()
    local path = vim.fn.tempname()
    vim.fn.writefile(vim.split(require("herdr-sidekick").show_instructions(), "\n"), path)
    return { "--append-system-prompt-file", path }
  end,
},
```

Codex has no system-prompt file option. Give it a one-line
`developer_instructions` that points at the file, and it reads the file
when it first needs it. That can be after Neovim has exited, which deletes
`tempname()` files, so use a fixed path. The text is the same for every
Neovim session, so rewriting one file per launch is enough:

```lua
codex = {
  cmd = function()
    local path = vim.fn.stdpath("state") .. "/herdr-sidekick-show-instructions.md"
    vim.fn.writefile(vim.split(require("herdr-sidekick").show_instructions(), "\n"), path)
    return { "-c", "developer_instructions=" .. vim.fn.json_encode(
      "Before showing the user code, answering where something is, or walking through code, read "
        .. path .. " for how to point their Neovim at it.") }
  end,
},
```

`json_encode` gives a quoted, escaped string that is also valid TOML, which
is what `-c key=value` expects.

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
  install_skill = false, -- skills directories to link the show skill into
})
```

`auto_assign_default`, once `true`, silently picks a default agent at
`setup()` whenever it's unambiguous: one agent already running in this tab,
or failing that, one running in the next tab over. Handy for a declarative
layout (e.g.
[herdr-plugin-workspace-manager](https://github.com/razajamil/herdr-plugin-workspace-manager))
that always starts an agent pane alongside Neovim's own. Anything ambiguous
is left for `assign_default_agent()` or the normal chooser instead.

## In Rex

Everything above works the same with Neovim in a Rex terminal: the plugin
asks `rex` instead of `herdr`, choosing by `$HERDR_ENV` (herdr) or
`$REX_SESSION` (Rex), and `$SIDEKICK_MUX=herdr|rex` overrides. herdr's terms
carry over: a Rex session is a workspace, a Rex window a tab.

Rex knows terminals rather than agents, so:

- An agent is a pane whose foreground program is Claude Code, Codex,
  OpenCode or Gemini, by its name; its name is the pane's label, when it has
  one.
- Starting one splits Neovim's pane, labels the new one with the agent's
  name, and types the tool and its `cmd` into its shell, as `herdr agent
  start` does. It counts as started once the agent runs there and reports a
  status to Rex (Claude Code does), or has run for a while without one.
- Text over several lines is sent as a paste.
- `herdr-sidekick-show` finds its pane by `$REX_BLOCK`, which a pane keeps
  wherever it moves.

## Status

Regression tests run in headless Neovim against mocked herdr and Rex
responses (see
`tests/regression.lua`).
