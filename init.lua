-- workspace.nvim
-- A multi-repo workspace IDE built as a Neovim distribution, with optional
-- headless Claude Code helpers
-- https://github.com/kriuchkov/workspace.nvim

require 'workspace.options'
require 'workspace.keymaps'
require 'workspace.plugins'

-- vim.pack.add installs missing plugins synchronously while workspace.plugins
-- loads, so nothing is pending here and no restart is needed after a first run.
-- Only report the case where plugins are still absent (declined prompt, failed
-- clone); the next start retries the install.
vim.schedule(function()
  if not pcall(require, 'gitsigns') then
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
