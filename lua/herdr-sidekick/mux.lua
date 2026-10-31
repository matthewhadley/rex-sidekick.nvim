-- Which terminal multiplexer Neovim runs in, and so which wrapper the plugin
-- talks to: herdr.lua or rex.lua, each with the same functions returning the
-- same shapes (herdr's). $SIDEKICK_MUX (`herdr`, `rex`) chooses; else herdr
-- when its pane says so ($HERDR_ENV), else Rex when its terminal does
-- ($REX_SESSION), else herdr, as the plugin was built for it. Herdr first, as
-- a herdr started in a Rex terminal hands its panes Rex's variables too, and
-- its own are the innermost.
local function backend()
  local chosen = vim.env.SIDEKICK_MUX
  if chosen == "herdr" or chosen == "rex" then
    return chosen
  end
  local set = function(name)
    return (vim.env[name] or "") ~= ""
  end
  if set("HERDR_ENV") then
    return "herdr"
  end
  if set("REX_SESSION") or set("REX_BLOCK") then
    return "rex"
  end
  return "herdr"
end

return require("herdr-sidekick." .. backend())
