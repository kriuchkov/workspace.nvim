-- Minimal init for headless tests.
-- Puts the repo on runtimepath and finds plenary, but does NOT load plugins or
-- call vim.pack (no network in CI).

local fn = vim.fn

local root = fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h:h')
vim.opt.runtimepath:prepend(root)

-- plenary (the test runner) is resolved from wherever vim.pack installed it:
-- this config's own data dir, or the default `nvim` / dev `workspace` app names.
-- PLENARY_DIR overrides the search.
local data      = fn.stdpath 'data'
local data_home = fn.fnamemodify(data, ':h')
local candidates = {}
if vim.env.PLENARY_DIR and vim.env.PLENARY_DIR ~= '' then
  candidates[#candidates + 1] = vim.env.PLENARY_DIR
end
for _, base in ipairs {
  data,
  data_home .. '/nvim',
  data_home .. '/workspace',
  fn.expand '~/.local/share/nvim',
  fn.expand '~/.local/share/workspace',
} do
  vim.list_extend(candidates, fn.glob(base .. '/site/pack/*/*/plenary.nvim', true, true))
end
for _, p in ipairs(candidates) do
  if fn.isdirectory(p) == 1 then
    vim.opt.runtimepath:append(p)
    break
  end
end

-- Modules persist workspace snapshots, tab groups and shada under the data and
-- state dirs. Redirect both to a throwaway location (after plenary was found
-- above) so a test run can never read or overwrite real editor state.
local sandbox = fn.tempname()
vim.env.XDG_DATA_HOME  = sandbox .. '/data'
vim.env.XDG_STATE_HOME = sandbox .. '/state'
-- A child Neovim (plenary's test_file / test_directory spawn one without `-u`)
-- inherits this environment. Under the real app name it would load the real
-- config against the empty sandbox and start installing every plugin; an app
-- name with no config dir makes such a child start bare instead.
vim.env.NVIM_APPNAME = 'workspace-nvim-test'
fn.mkdir(fn.stdpath 'data', 'p')
fn.mkdir(fn.stdpath 'state', 'p')

-- Stub vim.pack.add so plugin files can be sourced without network access.
vim.pack = vim.pack or {}
vim.pack.add = function() end
