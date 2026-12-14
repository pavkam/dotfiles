-- Makes the LuaRocks modules the plugin uses (luaposix, penlight) loadable from
-- Rex's plain `lua` processes, which start without LUA_PATH. ~/.dotfiles/install.sh
-- installs them into .config/rex/rocks beside the plugins, found here from this
-- file's own path so a changed HOME (SSH authorities, tests) still loads them.
-- A viewer bundled for another Rex host runs from a cache directory, so the
-- rocks linked into the Rex config directory and `luarocks --local`
-- (~/.luarocks) are tried too. tasks_system.lua requires this first.
local M = {}

local version = _VERSION:match("%d+%.%d+")
local here = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$") or "."
local home = os.getenv("HOME")
local config = os.getenv("XDG_CONFIG_HOME") or (home and home .. "/.config")
local trees = { here .. "/../../rocks" }
if config then trees[#trees + 1] = config .. "/rex/rocks" end
if home then trees[#trees + 1] = home .. "/.luarocks" end

for i = #trees, 1, -1 do
  local share, lib = trees[i] .. "/share/lua/" .. version, trees[i] .. "/lib/lua/" .. version
  if not package.path:find(share, 1, true) then
    package.path = share .. "/?.lua;" .. share .. "/?/init.lua;" .. package.path
  end
  if not package.cpath:find(lib, 1, true) then
    package.cpath = lib .. "/?.so;" .. package.cpath
  end
end

-- require() that names the missing rock and how to install it.
function M.require(module, rock)
  local ok, value = pcall(require, module)
  if ok then return value end
  error(("Lua module %s is missing for %s. Run ~/.dotfiles/install.sh --rex-only (luarocks install %s)")
    :format(module, _VERSION, rock), 0)
end

return M
