-- Deferred loading for the plugin setup files: keeps plugins that are not needed
-- for the first screen out of startup while every key, command and `require`
-- still works on first use.
local M = {}

local api = vim.api

-- True when `path` (e.g. 'lua/dap.lua') is on 'runtimepath' — "is the plugin
-- installed" without requiring (and so loading) it.
function M.has(path)
  return #api.nvim_get_runtime_file(path, false) > 0
end

local function guarded(fn, ...)
  local ok, err = pcall(fn, ...)
  if not ok then
    vim.schedule(function()
      vim.notify('workspace: plugin setup failed\n' .. tostring(err), vim.log.levels.ERROR)
    end)
  end
end

-- ── configure on first require ───────────────────────────────────────────────

-- Run `configure(mod)` the first time module `name` is required by anyone — a
-- keymap, a command the plugin defines itself, the palette, user overrides —
-- instead of loading and configuring the plugin at startup.
function M.on_require(name, configure)
  package.preload[name] = function()
    package.preload[name] = nil
    -- require() has already marked the module as "being loaded"; clear the mark
    -- so the nested require below finds the real module instead of a loop.
    package.loaded[name] = nil
    local mod = require(name)
    guarded(configure, mod)
    return mod
  end
end

-- ── plugins kept off 'runtimepath' until needed ──────────────────────────────

-- Put plugins that were added with `load = function() end` on 'runtimepath' and
-- source their plugin/ files. With `bang`, only extend 'runtimepath'.
function M.packadd(names, bang)
  for _, name in ipairs(names) do
    pcall(vim.cmd.packadd, { name, bang = bang or false })
  end
end

-- module root → loader, for plugins that are not on 'runtimepath' yet.
local on_demand = {}

-- If something requires a module of a deferred plugin before its own trigger
-- fired (user overrides, another plugin), call `load` on the spot instead of
-- failing with "module not found".
function M.on_module(roots, load)
  for _, root in ipairs(roots) do on_demand[root] = load end
end

-- Last in the chain, so it only sees modules nobody else could find.
table.insert(package.loaders, function(name)
  local root = name:match '^[^.]+'
  local load = on_demand[root]
  if not load then return end
  for r, l in pairs(on_demand) do
    if l == load then on_demand[r] = nil end
  end
  load()
  -- The loader may have required this very module while configuring. Hand back
  -- that value: require() overwrites package.loaded[name] with its "loading"
  -- mark before it calls the function returned here.
  local mod = package.loaded[name]
  if mod ~= nil then
    return function() return mod end
  end
  for i = 2, #package.loaders - 1 do
    local found = package.loaders[i](name)
    if type(found) == 'function' then return found end
  end
end)

-- ── commands of plugins that are not loaded yet ──────────────────────────────

-- Stand-ins for user commands that only exist once a plugin is set up. Using
-- one (or completing its arguments) calls `load`, which must define the real
-- commands, then runs the command line as it was typed.
function M.stub_commands(names, load)
  local function swap()
    for _, name in ipairs(names) do pcall(api.nvim_del_user_command, name) end
    load()
  end
  for _, name in ipairs(names) do
    api.nvim_create_user_command(name, function(o)
      swap()
      local range = o.range == 2 and (o.line1 .. ',' .. o.line2)
        or o.range == 1 and tostring(o.line1) or ''
      vim.cmd(('%s %s%s%s %s'):format(o.mods, range, name, o.bang and '!' or '', o.args))
    end, {
      nargs = '*', bang = true, range = true,
      complete = function(_, line)
        swap()
        return vim.fn.getcompletion(line, 'cmdline')
      end,
    })
  end
end

-- ── work that can wait until startup is over ─────────────────────────────────

local queue, running = {}, false

local function step()
  local fn = table.remove(queue, 1)
  if not fn then running = false; return end
  guarded(fn)
  vim.schedule(step)
end

local function kick()
  if running or #queue == 0 then return end
  running = true
  vim.schedule(step)
end

-- Run `fn` once startup has finished and the first screen is drawn. Callbacks
-- run in the order queued, one per event-loop tick, so the deferred work never
-- adds up to a single long stall.
function M.after_startup(fn)
  queue[#queue + 1] = fn
  if vim.v.vim_did_enter == 1 then kick() end
end

api.nvim_create_autocmd('VimEnter', { once = true, callback = kick })

return M
