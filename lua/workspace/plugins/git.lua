local map = vim.keymap.set
local lazy = require 'workspace.plugins.lazy'

-- One failed clone (offline first run, a moved repo) must not abort the rest of
-- startup: vim.pack.add raises for the whole call.
local function pack_add(specs, opts)
  local ok, err = pcall(vim.pack.add, specs, opts)
  if not ok then
    vim.notify('workspace: plugin install failed\n' .. tostring(err), vim.log.levels.WARN)
  end
end

-- ── gitsigns ──────────────────────────────────────────────────────────────────
-- Inline hunks, blame, stage/reset without leaving the buffer.
-- Signs and the branch name only appear once git has answered, so nothing on the
-- first screen depends on gitsigns: it is set up right after startup and then
-- attaches to the buffers that are already open. It stays off 'runtimepath'
-- until then because its plugin/ file would set it up (with defaults) on load.

pack_add({ 'https://github.com/lewis6991/gitsigns.nvim' }, { load = function() end })

local gitsigns_loaded = false
local function load_gitsigns()
  if gitsigns_loaded then return end
  gitsigns_loaded = true
  lazy.packadd({ 'gitsigns.nvim' }, true)
  if not lazy.has 'lua/gitsigns.lua' then return end
  require('gitsigns').setup {
    signs = {
      add          = { text = '▎' },
      change       = { text = '▎' },
      delete       = { text = '▁' },
      topdelete    = { text = '▔' },
      changedelete = { text = '▎' },
      untracked    = { text = '▎' },
    },
    current_line_blame = true,
    current_line_blame_opts = {
      delay = 600,
      virt_text_pos = 'eol',
    },
    current_line_blame_formatter = ' <author>, <author_time:%d %b %Y> · <summary>',
    on_attach = function(bufnr)
      local gs = require 'gitsigns'
      local o  = { buffer = bufnr, silent = true }

      -- Hunk navigation
      map('n', ']h', function()
        if vim.wo.diff then vim.cmd.normal { ']c', bang = true }
        else gs.nav_hunk 'next' end
      end, vim.tbl_extend('force', o, { desc = 'Next hunk' }))
      map('n', '[h', function()
        if vim.wo.diff then vim.cmd.normal { '[c', bang = true }
        else gs.nav_hunk 'prev' end
      end, vim.tbl_extend('force', o, { desc = 'Prev hunk' }))

      -- Stage / reset
      map({ 'n', 'v' }, '<leader>gs', gs.stage_hunk,   vim.tbl_extend('force', o, { desc = 'Stage hunk' }))
      map({ 'n', 'v' }, '<leader>gr', gs.reset_hunk,   vim.tbl_extend('force', o, { desc = 'Reset hunk' }))
      map('n', '<leader>gS', gs.stage_buffer,           vim.tbl_extend('force', o, { desc = 'Stage buffer' }))
      map('n', '<leader>gR', gs.reset_buffer,           vim.tbl_extend('force', o, { desc = 'Reset buffer' }))
      map('n', '<leader>gu', gs.undo_stage_hunk,        vim.tbl_extend('force', o, { desc = 'Undo stage' }))

      -- Preview / blame
      map('n', '<leader>gp', gs.preview_hunk,           vim.tbl_extend('force', o, { desc = 'Preview hunk' }))
      map('n', '<leader>gb', function() gs.blame_line { full = true } end,
        vim.tbl_extend('force', o, { desc = 'Blame line' }))
      map('n', '<leader>gB', gs.blame,                  vim.tbl_extend('force', o, { desc = 'Blame file' }))

      -- Diff
      map('n', '<leader>gi', gs.diffthis,               vim.tbl_extend('force', o, { desc = 'Diff index' }))
      map('n', '<leader>gI', function() gs.diffthis '~' end,
        vim.tbl_extend('force', o, { desc = 'Diff HEAD~' }))

      -- Toggle
      map('n', '<leader>gtb', gs.toggle_current_line_blame,
        vim.tbl_extend('force', o, { desc = 'Toggle blame' }))
      map('n', '<leader>gtd', gs.toggle_deleted,
        vim.tbl_extend('force', o, { desc = 'Toggle deleted' }))

      -- Text object: ih = inner hunk
      map({ 'o', 'x' }, 'ih', gs.select_hunk, o)
    end,
  }
end

lazy.on_module({ 'gitsigns' }, load_gitsigns)
lazy.stub_commands({ 'Gitsigns' }, load_gitsigns)
lazy.after_startup(load_gitsigns)

-- ── diff / history ──────────────────────────────────────────────────────────────
-- Native, workspace-integrated diff & log viewer (replaces diffview.nvim). Renders
-- in the center window using Neovim's own diff mode; registers <leader>gd/gh/gl/gD
-- and :WSDiff / :WSFileHistory / :WSLog / :WSDiffClose.

require('workspace.gitdiff').setup()

-- ── lazygit ───────────────────────────────────────────────────────────────────
-- Floating terminal wrapper around the lazygit CLI.

require('workspace.lazygit').setup()
map('n', '<leader>gg', '<cmd>LazyGit<cr>', { desc = 'Git: lazygit', silent = true })
