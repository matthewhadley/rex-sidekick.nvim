# herdr-sidekick

Drive a coding-agent CLI in a real [herdr](https://herdr.dev) pane from
Neovim, and send file/selection references into it without submitting.

## Why this exists

Two existing approaches didn't hold up:

- [folke/sidekick.nvim](https://github.com/folke/sidekick.nvim) embeds the
  CLI tool in a Neovim `:terminal`. herdr's agent tracking (`annotate`,
  `catchup`, `memex`, `herdr-topbar`, `herdr agent list`) all work by
  inspecting a *pane's* foreground process -- and for anything run inside a
  Neovim terminal, that process is `nvim`, never `claude`. The agent is
  invisible to herdr.
- [UN-9BOT/sidekick_herdr](https://github.com/UN-9BOT/sidekick_herdr) patches
  sidekick.nvim to use herdr as a session backend, but it calls `herdr agent
  start` with `--cwd`/`--no-focus` flags that don't exist on herdr 0.9.0.
  That CLI now requires an existing `--pane` already at a shell prompt, plus
  `--kind`.

herdr-sidekick only ever calls the herdr CLI as it actually is: split a pane,
wait for it to be ready, start the agent in it with `--kind`/`--pane`. The
agent is a first-class herdr agent from the moment it starts.

## Two modes

- **Your own agent** -- `toggle()` opens (or reveals) an agent pane in the
  same herdr *tab* as this Neovim pane (that's always where a freshly started
  one lands, since starting one splits off the current pane);
  `send()`/`send_selection()` send a file/selection reference to it,
  unsubmitted, with a trailing newline so you can start typing on a clean
  line. This is re-resolved from `herdr agent list` on every call -- no
  session cache -- so it survives a Neovim restart and stays correct if
  panes open or close elsewhere. If more than one matching agent is already
  running in the tab (e.g. both `claude` and `codex` toggled there), shows a
  picker instead of guessing.
- **Any other agent** -- `send_to_agent()`/`send_selection_to_agent()` send a
  reference to a running herdr agent *outside* this tab, found via `herdr
  agent list`. Sends directly if there's exactly one other candidate;
  otherwise shows a picker.

There's no passive "the agent can see whatever buffer is open" mode: the only
channel into a pane is pasting text (unsubmitted) or pressing Enter, so
pushing an update on every buffer switch would either pile up unsent text in
the pane's input or spam a new message per switch. `send()`/`send_selection()`
give the agent a reference on demand instead, which it reads live off disk --
always current, just not continuous.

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
  require("herdr-sidekick").toggle()
end, { desc = "herdr-sidekick: toggle own agent pane" })

vim.keymap.set({ "n", "x" }, "<leader>ap", function()
  require("herdr-sidekick").prompt()
end, { desc = "herdr-sidekick: prompt agent" })

vim.keymap.set("x", "<leader>as", function()
  require("herdr-sidekick").send_selection()
end, { desc = "herdr-sidekick: send selection to own agent" })

vim.keymap.set("n", "<leader>as", function()
  require("herdr-sidekick").send()
end, { desc = "herdr-sidekick: send file reference to own agent" })

vim.keymap.set("x", "<leader>at", function()
  require("herdr-sidekick").send_selection_to_agent()
end, { desc = "herdr-sidekick: send selection to another agent" })

vim.keymap.set("n", "<leader>at", function()
  require("herdr-sidekick").send_to_agent()
end, { desc = "herdr-sidekick: send file reference to another agent" })
```

- `toggle({ kind? })` -- reveal our agent (running in this Neovim pane's herdr
  tab) if one is running (`herdr agent focus`), otherwise start one. With one
  `tools` entry configured, `kind` is implied; with more than one and no
  `kind` argument, shows a picker to choose which to start. If an agent is
  already running but `kind` doesn't disambiguate it (more than one matching
  agent already in the tab), shows a picker to choose which to reveal.
- `send({ text?, range?, submit?, focus?, kind?, full_path? })` -- send text
  into our agent's input, unsubmitted by default. With no `text`, sends a
  reference to the current file (`path/to/file.lua`, cwd-relative unless
  `full_path` is set), or `path/to/file.lua:12-34` if `range` is given.
  `focus` calls `herdr agent focus` afterward, to jump to the pane. If no
  agent is running yet in this tab, opens one first (same as `toggle({ kind
  })` -- a picker if `kind` is omitted and more than one tool is configured,
  or if more than one matching agent is already running) and sends once it's
  ready.
- `send_selection({ submit?, focus?, kind?, full_path? })` -- reference for
  the active visual selection, to our agent; opens one first if needed, as
  above.
- `prompt({ kind?, full_path? })` -- opens a floating multiline input over
  Neovim, pre-filled with a reference to the active visual selection if there
  is one (blank otherwise). `<C-s>` sends the buffer's full contents to our
  agent and submits immediately (`send({ submit = true, focus = true })`
  under the hood -- opening one first if needed, as above); `<C-t>` sends it
  to a different running herdr agent instead (`send_to_agent({ submit = true,
  focus = true })`, same as `<leader>at`) -- if the pre-filled reference line
  is still there unedited, it's swapped for its full-path form first, but
  only when the chosen agent's cwd differs from ours (relative resolves fine
  against one that shares it, and reads better); `<Esc>` closes the float
  without sending anything.
- `send_to_agent({ text?, range?, submit?, focus?, exclude_self?, full_path?, on_sent?, on_cancel? })`
  -- same as `send()`, but to a running herdr agent *outside* this tab: sends
  directly if there's exactly one other agent, otherwise shows a picker
  listing each candidate as `kind  [workspace:tab]  cwd`, e.g.
  `claude   [dotfiles:claude]  ~/dev/dotfiles`. `exclude_self` defaults to
  `true`. `full_path`, left unset, defaults per-agent: full path if the
  chosen agent's cwd differs from ours (a relative path could otherwise
  resolve against the wrong project on its end), relative if it matches.
  `on_sent`/`on_cancel` fire once the
  (possibly async, via the picker) outcome is known -- `prompt()` uses these
  to reopen the float if you back out of the picker instead of losing what
  you typed.
- `send_selection_to_agent({ submit?, focus?, exclude_self?, full_path? })` -- selection
  version.

## Configuration

Defaults shown:

```lua
require("herdr-sidekick").setup({
  tools = {
    -- Keyed by herdr agent `--kind`, which is ALSO the canonical executable
    -- herdr runs for that kind -- `cmd` is extra CLI args for it (e.g.
    -- `{ "--continue" }`), not the binary name again. `cmd` may also be a
    -- function returning args, evaluated at start time (e.g. to build
    -- `--append-system-prompt` from the current buffer). One entry:
    -- toggle() uses it directly, no picker. Add more to get a chooser when
    -- toggle() isn't given a kind.
    claude = { cmd = {} }, -- name defaults to the key ("claude")
  },
  direction = "right",     -- pane split direction: "right" | "down"
  -- `herdr pane split --ratio` is the *original* pane's share, not the new
  -- one's (confirmed empirically). 0.6 leaves the agent pane roughly 40%.
  ratio = 0.6,
  start_retries = 8,       -- `agent start` retries while the pane's shell boots
  start_retry_ms = 400,
})
```

## Status

First pass, unverified against a live herdr session -- in particular the
shape of `herdr pane split`'s JSON response (`herdr.lua` assumes it nests
under `result.pane`, matching `pane current`/`pane list`, with a `pane_id`
field). Confirm on first real use and adjust `herdr.lua` if it differs.
