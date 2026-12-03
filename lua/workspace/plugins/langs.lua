local map = vim.keymap.set

-- One failed clone (offline first run, a moved repo) must not abort the rest of
-- startup: vim.pack.add raises for the whole call.
local function pack_add(specs)
  local ok, err = pcall(vim.pack.add, specs)
  if not ok then
    vim.notify('workspace: plugin install failed\n' .. tostring(err), vim.log.levels.WARN)
  end
end

-- Rust
vim.g.rustaceanvim = {
  server = {
    default_settings = {
      ['rust-analyzer'] = {
        cargo = { allFeatures = true },
        -- rust-analyzer schema: checkOnSave is a boolean toggle; the command
        -- (clippy vs check) moved to `check.command`. The old nested-map form
        -- (`checkOnSave = { command = … }`) now errors "expected a boolean".
        checkOnSave = true,
        check = { command = 'clippy' },
      },
    },
  },
}
pack_add {
  'https://github.com/mrcjkb/rustaceanvim',
  'https://github.com/saecki/crates.nvim',
}
if pcall(require, 'crates') then
  require('crates').setup { completion = { crates = { enabled = true } } }
end

