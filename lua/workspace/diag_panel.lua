-- Workspace diagnostics panel (sidebar slot). Lists all diagnostics across open
-- buffers; <CR> jumps. Lives to the right of the activity bar when anchored.
local M = {}

local api = vim.api
local S = { win = nil, buf = nil, anchor = nil, items = {} }
local ns = api.nvim_create_namespace 'cs_diagpanel'

local SEV = {
  [vim.diagnostic.severity.ERROR] = { ic = vim.fn.nr2char(0xf057), hl = 'DiagnosticError' },
  [vim.diagnostic.severity.WARN]  = { ic = vim.fn.nr2char(0xf071), hl = 'DiagnosticWarn' },
  [vim.diagnostic.severity.INFO]  = { ic = vim.fn.nr2char(0xf05a), hl = 'DiagnosticInfo' },
  [vim.diagnostic.severity.HINT]  = { ic = vim.fn.nr2char(0xf059), hl = 'DiagnosticHint' },
}

-- What makes a row "the same diagnostic" across re-renders.
local function ident(d)
  return table.concat({ d.bufnr, d.lnum, d.col, d.severity or 0, d.message or '' }, '\0')
end

local function render()
  if not (S.buf and api.nvim_buf_is_valid(S.buf)) then return end
  -- The selection follows the diagnostic, not the row number: a re-render that
  -- inserts rows above must not silently move the cursor onto another item.
  local keep
  if S.win and api.nvim_win_is_valid(S.win) then
    local cur = S.items[api.nvim_win_get_cursor(S.win)[1]]
    keep = cur and cur.id
  end
  local all = vim.diagnostic.get(nil)
  table.sort(all, function(a, b)
    if a.bufnr ~= b.bufnr then return a.bufnr < b.bufnr end
    return a.lnum < b.lnum
  end)
  local lines, hls = {}, {}
  local names, keep_row = {}, nil   -- file tail per buffer: one lookup, not one per row
  S.items = {}
  if #all == 0 then
    lines = { '  ✓ no problems' }
    hls[1] = { { 'CSUiOk', 0, -1 } }
  else
    for _, d in ipairs(all) do
      local sev  = SEV[d.severity] or SEV[vim.diagnostic.severity.INFO]
      local file = names[d.bufnr]
      if not file then
        file = vim.fn.fnamemodify(api.nvim_buf_get_name(d.bufnr), ':t')
        names[d.bufnr] = file
      end
      local msg  = (d.message or ''):gsub('%s*\n%s*', ' ')
      -- Column 0 stays blank: workspace.ui draws the selection bar there.
      local pos  = ':' .. (d.lnum + 1)
      lines[#lines + 1] = string.format(' %s %s%s  %s', sev.ic, file, pos, msg)
      local f0 = 2 + #sev.ic
      hls[#lines] = { { sev.hl, 1, 1 + #sev.ic }, { 'CSUiStrong', f0, f0 + #file },
                      { 'CSUiMuted', f0 + #file, f0 + #file + #pos } }
      local id = ident(d)
      S.items[#lines]   = { bufnr = d.bufnr, lnum = d.lnum, col = d.col, id = id }
      if id == keep and not keep_row then keep_row = #lines end
    end
  end
  vim.bo[S.buf].modifiable = true
  api.nvim_buf_set_lines(S.buf, 0, -1, false, lines)
  vim.bo[S.buf].modifiable = false
  api.nvim_buf_clear_namespace(S.buf, ns, 0, -1)
  for i, row in pairs(hls) do
    for _, h in ipairs(row) do
      api.nvim_buf_add_highlight(S.buf, ns, h[1], i - 1, h[2], h[3])
    end
  end
  if keep_row then pcall(api.nvim_win_set_cursor, S.win, { keep_row, 0 }) end
  local n = #all
  require('workspace.ui').panel(S.buf, 'Diagnostics', n == 0 and 'no problems'
    or (n .. (n == 1 and ' problem' or ' problems')))
  if S.bar then S.bar() end
end

-- A language server publishes diagnostics file by file: one DiagnosticChanged
-- per buffer, dozens in a row. Render once after the burst, not once per event.
local RENDER_DELAY = 80
local render_timer

local function schedule_render()
  render_timer = render_timer or vim.uv.new_timer()
  render_timer:stop()
  render_timer:start(RENDER_DELAY, 0, vim.schedule_wrap(function()
    if S.win and api.nvim_win_is_valid(S.win) then render() end
  end))
end

local function editor_win()
  return require('workspace.shell').center()
end

-- Focus the diagnostic under the panel cursor in the center window; returns it.
local function goto_item()
  local it = S.items[api.nvim_win_get_cursor(S.win)[1]]
  if not it or not api.nvim_buf_is_valid(it.bufnr) then return nil end
  api.nvim_set_current_win(editor_win())
  pcall(api.nvim_win_set_buf, 0, it.bufnr)
  pcall(api.nvim_win_set_cursor, 0, { it.lnum + 1, it.col })
  vim.cmd 'normal! zz'
  return it
end

local function jump() goto_item() end

-- LSP quickfix: jump to the diagnostic and open the code-action menu there.
local function fix_lsp()
  local it = goto_item()
  if not it then return end
  if not next(vim.lsp.get_clients { bufnr = it.bufnr }) then
    vim.notify('No LSP attached — no code actions', vim.log.levels.WARN); return
  end
  vim.lsp.buf.code_action()
end

-- AI quickfix: jump and hand the diagnostic to the headless Claude fixer
-- (diff preview, applied only on confirm).
local function fix_claude()
  if goto_item() then require('workspace.claude.fix').fix() end
end

function M.open(anchor_win)
  if S.win and api.nvim_win_is_valid(S.win) then api.nvim_set_current_win(S.win); return end
  S.buf = api.nvim_create_buf(false, true)
  vim.bo[S.buf].buftype   = 'nofile'
  vim.bo[S.buf].bufhidden = 'wipe'   -- a fresh buffer is made on every open
  vim.bo[S.buf].swapfile  = false
  vim.bo[S.buf].filetype  = 'cs_diagpanel'

  if anchor_win and api.nvim_win_is_valid(anchor_win) then S.anchor = anchor_win end
  if S.anchor and api.nvim_win_is_valid(S.anchor) then
    api.nvim_set_current_win(S.anchor)
    vim.cmd 'rightbelow vsplit'
  else
    S.anchor = nil
    vim.cmd 'botright vsplit'
  end
  S.win = api.nvim_get_current_win()
  api.nvim_win_set_buf(S.win, S.buf)
  api.nvim_win_set_width(S.win, 50)
  local wo = vim.wo[S.win]
  wo.number = false; wo.relativenumber = false; wo.signcolumn = 'no'
  wo.wrap = false; wo.cursorline = true; wo.winfixwidth = true
  -- Keymap hints live in the winbar: always visible, unlike a footer line that
  -- scrolls away once the list is longer than the panel.
  local ui = require('workspace.ui')
  ui.set_winbar(S.win, nil, nil,
    { { '<CR>', 'open' }, { 'f', 'fix' }, { 'c', 'claude' }, { 'r', 'refresh' }, { 'q', 'close' } })
  S.bar = ui.selection(S.win, S.buf, function(r) return S.items[r] ~= nil end)

  local o = { buffer = S.buf, nowait = true, silent = true }
  vim.keymap.set('n', '<CR>', jump,       o)
  vim.keymap.set('n', 'f',    fix_lsp,    o)
  vim.keymap.set('n', 'c',    fix_claude, o)
  vim.keymap.set('n', 'q',    M.close,    o)
  vim.keymap.set('n', '<Esc>', M.close,   o)
  vim.keymap.set('n', 'r',    render,     o)

  api.nvim_create_autocmd('WinClosed', {
    pattern = tostring(S.win), once = true,
    callback = function()
      S.win = nil
      -- q / :q inside the panel must also un-mark the activity-bar icon.
      pcall(function() require('workspace.sidebar').deactivated 'diagnostics' end)
    end,
  })
  render()
end

function M.close()
  if S.win and api.nvim_win_is_valid(S.win) then pcall(api.nvim_win_close, S.win, true) end
  S.win = nil
end

-- Live refresh while the panel is open.
api.nvim_create_autocmd('DiagnosticChanged', {
  group = api.nvim_create_augroup('cs_diagpanel', { clear = true }),
  callback = function()
    if S.win and api.nvim_win_is_valid(S.win) then schedule_render() end
  end,
})

-- test seam
M._render = render
M._items  = function() return S.items end

return M
