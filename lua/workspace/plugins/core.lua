local map = vim.keymap.set
local lazy = require 'workspace.plugins.lazy'

-- One failed clone (offline first run, a moved repo) must not abort the rest of
-- startup: vim.pack.add raises for the whole call.
local function pack_add(specs)
  local ok, err = pcall(vim.pack.add, specs)
  if not ok then
    vim.notify('workspace: plugin install failed\n' .. tostring(err), vim.log.levels.WARN)
  end
end

-- ── Fuzzy finder ──────────────────────────────────────────────────────────────
-- Native picker (prompt + results + preview, fuzzy via matchfuzzypos, async via
-- vim.system). Backs vim.ui.select and every workspace picker; no telescope.
-- plenary stays for neotest and the todo search job.

pack_add { 'https://github.com/nvim-lua/plenary.nvim' }

local picker = require 'workspace.picker'
picker.setup()

map('n', '<leader>ff', function() picker.files() end,    { desc = 'Find files' })
map('n', '<leader>fg', function() picker.grep() end,     { desc = 'Live grep' })
map('n', '<leader>fb', function() picker.buffers() end,  { desc = 'Buffers' })
map('n', '<leader>fh', function() picker.help() end,     { desc = 'Help' })
map('n', '<leader>fr', function() picker.oldfiles() end, { desc = 'Recent files' })

-- ── Treesitter ────────────────────────────────────────────────────────────────
-- Per-buffer activation via FileType autocmd — avoids nvim-treesitter.configs API
-- that doesn't exist on the main branch.

pack_add { 'https://github.com/nvim-treesitter/nvim-treesitter' }
if lazy.has 'lua/nvim-treesitter/init.lua' then
  local langs = {
    'lua', 'rust', 'go', 'python', 'typescript',
    'javascript', 'json', 'yaml', 'toml', 'markdown',
  }
  -- Parsers land in nvim-treesitter's install dir (its default: site/ under the
  -- data dir). Only go through its installer when one is missing, and then
  -- after startup: loading the installer on every start costs more than
  -- checking ten files.
  local parsers = vim.fn.stdpath 'data' .. '/site/parser/'
  local missing = vim.tbl_filter(function(lang)
    return not vim.uv.fs_stat(parsers .. lang .. '.so')
  end, langs)
  if #missing > 0 then
    lazy.after_startup(function() require('nvim-treesitter').install(missing) end)
  end
  vim.api.nvim_create_autocmd('FileType', {
    pattern  = langs,
    callback = function(ev)
      -- Skip treesitter on very large files — parsing/highlighting gets costly.
      if vim.api.nvim_buf_line_count(ev.buf) > 6000 then return end
      pcall(vim.treesitter.start, ev.buf)
      vim.bo[ev.buf].indentexpr = "v:lua.require'nvim-treesitter'.indentexpr()"
    end,
  })
end

-- ── Folding ───────────────────────────────────────────────────────────────────

map('n', 'zR', '<cmd>set foldlevel=99<cr>', { desc = 'Unfold all', silent = true })
map('n', 'zM', '<cmd>set foldlevel=0<cr>',  { desc = 'Fold all',   silent = true })
