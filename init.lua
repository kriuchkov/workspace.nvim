-- workspace.nvim
-- A multi-repo workspace IDE built as a Neovim distribution, with optional
-- headless Claude Code helpers
-- https://github.com/kriuchkov/workspace.nvim

-- Cache the byte-compiled form of every Lua module (config and plugins). Most
-- of startup is parsing Lua, so this has to come before anything is required.
-- The cache is rebuilt per file when the file changes; the first start after an
-- update is therefore a little slower than the ones that follow.
do
  local plain = loadfile
  vim.loader.enable()
  -- The loader names each cache file after the URL-encoded path of the module
  -- and raises when it cannot write it — e.g. a deeply nested data directory
  -- pushes that name past the file-name limit. Such a module must still load,
  -- just uncached.
  local cached = loadfile
  _G.loadfile = function(...)
    local ok, chunk, err = pcall(cached, ...)
    if ok then return chunk, err end
    return plain(...)
  end
end

require 'workspace.options'
require 'workspace.keymaps'
require 'workspace.plugins'

-- vim.pack.add installs missing plugins synchronously while workspace.plugins
-- loads, so nothing is pending here and no restart is needed after a first run.
-- Only report the case where plugins are still absent (declined prompt, failed
-- clone); the next start retries the install.
vim.schedule(function()
  -- Checked on disk: requiring a plugin here would load it just for the test.
  if not vim.uv.fs_stat(vim.fn.stdpath 'data' .. '/site/pack/core/opt/gitsigns.nvim') then
    vim.notify(
      'workspace: some plugins are not installed — start Neovim again to retry.',
      vim.log.levels.WARN
    )
  end
end)

require 'workspace.claude'

-- :checkhealth workspace (CheckhealthClaudespace is the pre-rename alias)
for _, name in ipairs { 'WorkspaceHealth', 'CheckhealthClaudespace' } do
  vim.api.nvim_create_user_command(name, function()
    vim.cmd 'checkhealth workspace'
  end, { desc = 'Run workspace health checks' })
end

-- Machine-local overrides (not tracked in git)
pcall(require, 'custom')
