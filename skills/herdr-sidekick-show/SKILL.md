---
name: herdr-sidekick-show
description: Show the user code in their Neovim -- jump to it, highlight the lines and put a note beside them. Use when running in a herdr or Rex pane alongside Neovim and walking the user through code, answering "where is X", "show me", or explaining a change.
---

To show the user code in their Neovim -- when walking them through code, answering
"where is X", or explaining a change -- run this, and Neovim jumps to the first stop,
highlights its lines and displays your note inline beside them:

scripts/herdr-sidekick-show <<'JSON'
{"refs": [{"file": "/absolute/path", "line": 10, "end_line": 24, "note": "why this matters"}]}
JSON

Use absolute paths. `end_line` and `note` are optional; keep notes to a sentence or two.
Give several refs for a tour in reading order; the user steps through them from Neovim.
Add "mode": "append" to add stops without replacing the current ones.
Instead of stdin, the arguments next, prev, clear, status or `focus N` drive an existing tour.
It prints a JSON reply; ok=false carries an error. If it says no Neovim has this agent,
ask the user to assign you as their herdr-sidekick default from Neovim, then retry.
