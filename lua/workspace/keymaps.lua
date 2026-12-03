local map = vim.keymap.set

-- File / buffer navigation
map({ 'n', 'i', 'v' }, '<C-s>', '<cmd>w<CR><Esc>', { desc = 'Save' })
map('n', '<leader>q', '<cmd>q<CR>', { desc = 'Quit' })
map('n', '<leader>Q', '<cmd>qa<CR>', { desc = 'Quit all' })
map('n', '<leader>?', function() require('workspace.cheatsheet').show() end, { desc = 'Keymap cheatsheet' })

-- Window navigation
map('n', '<C-h>', '<C-w>h', { desc = 'Window left' })
map('n', '<C-j>', '<C-w>j', { desc = 'Window down' })
map('n', '<C-k>', '<C-w>k', { desc = 'Window up' })
map('n', '<C-l>', '<C-w>l', { desc = 'Window right' })

-- Diagnostics
map('n', '[d', vim.diagnostic.goto_prev, { desc = 'Prev diagnostic' })
map('n', ']d', vim.diagnostic.goto_next, { desc = 'Next diagnostic' })
map('n', '<leader>xd', vim.diagnostic.open_float, { desc = 'Diagnostic float' })

-- LSP references of the symbol under the cursor, within this file: ]R / [R jump
-- to the next / previous occurrence and wrap. (]r / [r are neotest's failed tests.)
local function ref_jump(dir)
  local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
  local client = vim.lsp.get_clients({ bufnr = buf, method = 'textDocument/documentHighlight' })[1]
  if not client then
    vim.notify('No LSP here — reference jump unavailable', vim.log.levels.WARN)
    return
  end
  local params = vim.lsp.util.make_position_params(win, client.offset_encoding)
  client:request('textDocument/documentHighlight', params, function(err, result)
    if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= buf then return end
    local pos = {}
    for _, h in ipairs((not err and result) or {}) do
      local s = h.range.start
      local line = vim.api.nvim_buf_get_lines(buf, s.line, s.line + 1, false)[1]
      if line then
        pos[#pos + 1] = { s.line + 1, vim.str_byteindex(line, client.offset_encoding, s.character, false) }
      end
    end
    table.sort(pos, function(a, b) return a[1] < b[1] or (a[1] == b[1] and a[2] < b[2]) end)
    if #pos < 2 then
      vim.notify('No other reference in this file', vim.log.levels.INFO)
      return
    end
    -- The occurrence under the cursor is the last one starting at or before it.
    local cur, here = vim.api.nvim_win_get_cursor(win), 0
    for i, p in ipairs(pos) do
      if p[1] < cur[1] or (p[1] == cur[1] and p[2] <= cur[2]) then here = i end
    end
    if here == 0 and dir < 0 then here = 1 end
    local target = pos[(here - 1 + dir) % #pos + 1]
    vim.api.nvim_win_call(win, function() vim.cmd "normal! m'" end)
    vim.api.nvim_win_set_cursor(win, target)
  end, buf)
end
map('n', ']R', function() ref_jump(1) end,  { desc = 'Next LSP reference' })
map('n', '[R', function() ref_jump(-1) end, { desc = 'Prev LSP reference' })

-- Terminal: exit with double Esc
map('t', '<Esc><Esc>', '<C-\\><C-n>', { desc = 'Exit terminal mode' })

-- Toggle word wrap (word-boundary breaks + kept indent) for the current window
map('n', '<leader>uw', function()
  local on = not vim.wo.wrap
  vim.wo.wrap        = on
  vim.wo.linebreak   = on
  vim.wo.breakindent = on
  vim.notify('Word wrap ' .. (on and 'on' or 'off'), vim.log.levels.INFO)
end, { desc = 'Toggle word wrap' })

-- Clear search highlight
map('n', '<Esc>', '<cmd>nohlsearch<CR>')
