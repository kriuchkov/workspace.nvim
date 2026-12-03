local map = vim.keymap.set

-- ── indent-blankline ──────────────────────────────────────────────────────────
-- Vertical indent guides — shows code structure at a glance.

-- A failed clone (offline first start) must not abort the rest of startup.
do
  local ok, err = pcall(vim.pack.add, { 'https://github.com/lukas-reineke/indent-blankline.nvim' })
  if not ok then vim.notify('indent-blankline: ' .. tostring(err), vim.log.levels.WARN) end
end
if pcall(require, 'ibl') then
  require('ibl').setup {
    indent = {
      char      = '│',
      tab_char  = '│',
    },
    scope = {
      enabled   = true,
      char      = '│',
      -- Highlight the current scope's indent line
      show_start = false,
      show_end   = false,
    },
    exclude = {
      filetypes = {
        'help', 'dashboard', 'alpha', 'lazy', 'mason',
        'cs_home', 'cs_notify', 'cs_outline', 'cs_filetree',
        'cs_gitui', 'cs_tasks', 'cs_testui', 'terminal',
      },
      buftypes = { 'terminal', 'nofile', 'quickfix', 'prompt' },
    },
  }
end

-- ── todo-comments ─────────────────────────────────────────────────────────────
-- Highlights TODO/FIXME/HACK/NOTE/WARN/PERF in comments.
-- Lists via the sidebar TODO panel (<leader>xt) and a fuzzy picker (:TodoSearch).

local tc = require 'workspace.todo_comments'
tc.setup {
  signs         = true,
  sign_priority = 8,
  keywords = {
    FIX  = { icon = ' ', color = 'error',   alt = { 'FIXME', 'BUG', 'FIXIT', 'ISSUE' } },
    TODO = { icon = ' ', color = 'info' },
    HACK = { icon = ' ', color = 'warning', alt = { 'TEMP', 'TEMPORARY' } },
    WARN = { icon = ' ', color = 'warning', alt = { 'WARNING', 'XXX' } },
    PERF = { icon = ' ', color = 'default', alt = { 'OPTIM', 'PERFORMANCE', 'OPTIMIZE' } },
    NOTE = { icon = ' ', color = 'hint',    alt = { 'INFO' } },
  },
  highlight = {
    before        = '',
    keyword       = 'wide',
    after         = 'fg',
    pattern       = [[.*<(KEYWORDS)\s*:]],
    comments_only = true,
  },
}

-- Jump between TODOs
map('n', ']t', tc.jump_next, { desc = 'Next TODO',  silent = true })
map('n', '[t', tc.jump_prev, { desc = 'Prev TODO',  silent = true })

-- List all TODOs in the sidebar panel. Route through sidebar.select so the key
-- toggles the panel closed on a second press and keeps the activity-bar icon in
-- sync (calling tc.workspace directly bypasses S.active and can't close).
map('n', '<leader>xt', function() require('workspace.sidebar').select 'todo' end,
  { desc = 'TODOs list', silent = true })
map('n', '<leader>ft', '<cmd>TodoSearch<cr>',
  { desc = 'Find TODOs',  silent = true })

-- ── yanky: clipboard ring ─────────────────────────────────────────────────────
-- Keeps a history of yanked text; cycle through it after pasting.

local yanky = require 'workspace.yanky'
yanky.setup {
  ring = {
    history_length               = 20,
    storage                      = 'shada',
    sync_with_numbered_registers = true,
  },
  highlight = { on_put = true, on_yank = true, timer = 150 },
}
-- p/P track history; behaviour is identical to native p/P. The visual flag
-- makes a later [y / ]y cycle replace the selection again instead of pasting
-- next to the restored text.
local function put(kind)
  return function() yanky.put(kind, vim.fn.mode():find('^[vV\22]') ~= nil) end
end
map({ 'n', 'x' }, 'p',  put 'p',  { desc = 'Put after',  silent = true })
map({ 'n', 'x' }, 'P',  put 'P',  { desc = 'Put before', silent = true })
map({ 'n', 'x' }, 'gp', put 'gp', { desc = 'GPut after', silent = true })
map({ 'n', 'x' }, 'gP', put 'gP', { desc = 'GPut before',silent = true })
-- Cycle through clipboard ring after a paste
map('n', '[y', function() yanky.cycle(1)  end, { desc = 'Clipboard: older entry', silent = true })
map('n', ']y', function() yanky.cycle(-1) end, { desc = 'Clipboard: newer entry', silent = true })
-- Picker for clipboard history (uses vim.ui.select)
map('n', '<leader>fy', '<cmd>YankyRingHistory<cr>', { desc = 'Clipboard history', silent = true })
