local map = vim.keymap.set

-- One failed clone (offline first run, a moved repo) must not abort the rest of
-- startup: vim.pack.add raises for the whole call.
local function pack_add(specs)
  local ok, err = pcall(vim.pack.add, specs)
  if not ok then
    vim.notify('workspace: plugin install failed\n' .. tostring(err), vim.log.levels.WARN)
  end
end

-- Own theme: dark (VS Code Dark Modern) + light, following the terminal's
-- background. See lua/workspace/theme/. Toggle with <leader>ub.
require('workspace.theme').setup()
-- The shared panel/float look (frames, hints, sections); see lua/workspace/ui.lua.
require('workspace.ui').setup()
map('n', '<leader>ub', '<cmd>CSThemeToggle<cr>',
  { silent = true, desc = 'Toggle dark/light background' })

-- Icons (used by neo-tree, lualine, etc.)
pack_add { 'https://github.com/echasnovski/mini.icons' }
if pcall(require, 'mini.icons') then
  require('mini.icons').setup()
  MiniIcons.mock_nvim_web_devicons()
end

-- Which-key: native leader-hints popup (no plugin). Pausing on <leader> pops up
-- the possible continuations, read live from the registered maps. Group labels
-- live in workspace.whichkey's GROUPS table; the per-key descriptions come from
-- each map's own `desc`, so nothing has to be mirrored here.
require('workspace.whichkey').setup()
