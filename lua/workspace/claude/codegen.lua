-- Code generation operations: inline edit, generate at cursor, generate tests.
local util         = require 'workspace.claude.util'
local run          = util.run
local preview_float = util.preview_float
local M            = {}

-- ── Inline edit (visual selection) ───────────────────────────────────────────

local function inline_edit()
  local src_buf    = vim.api.nvim_get_current_buf()
  local start_line, end_line = util.visual_range()
  local lines      = vim.api.nvim_buf_get_lines(src_buf, start_line - 1, end_line, false)
  local ft         = vim.bo[src_buf].filetype

  vim.ui.input({ prompt = 'Claude instruction: ' }, function(instruction)
    if not instruction or instruction == '' then return end
    local anchor = util.anchor(src_buf, start_line - 1, end_line)

    run(table.concat({
      'Rewrite the following ' .. ft .. ' code according to this instruction:',
      instruction, '',
      'Return ONLY the rewritten code, no explanations, no markdown fences.',
      '', table.concat(lines, '\n'),
    }, '\n'), 'rewriting…', function(result)
      local result_lines = vim.split(util.strip_fences(result), '\n', { plain = true })

      util.diff_preview(lines, result_lines, ' Claude Edit Preview ', function()
        if util.apply_range(src_buf, anchor, lines, result_lines) then
          vim.notify('workspace: edit applied', vim.log.levels.INFO)
        end
      end, { on_cancel = function() util.release(src_buf, anchor) end })
    end)
  end)
end

vim.keymap.set('v', '<leader>cge', inline_edit, { desc = 'edit selection' })

-- ── Generate at cursor ────────────────────────────────────────────────────────

function M.generate()
  local buf   = vim.api.nvim_get_current_buf()
  local win   = vim.api.nvim_get_current_win()
  local row   = vim.api.nvim_win_get_cursor(win)[1]
  local total = vim.api.nvim_buf_line_count(buf)
  local ft    = vim.bo[buf].filetype
  local fname = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ':t')

  local before = vim.api.nvim_buf_get_lines(buf, math.max(0, row - 40), row, false)
  local after  = vim.api.nvim_buf_get_lines(buf, row, math.min(total, row + 10), false)

  vim.ui.input({ prompt = 'Generate: ' }, function(instruction)
    if not instruction or instruction == '' then return end
    local anchor = util.anchor(buf, row - 1, row - 1)

    run(table.concat({
      'File: ' .. fname .. (ft ~= '' and '  filetype: ' .. ft or ''),
      '', 'Context before insertion point:',
      table.concat(before, '\n'),
      '<<<INSERT_HERE>>>',
      table.concat(after,  '\n'),
      '', 'Task: ' .. instruction, '',
      'Return ONLY the raw text to insert. No explanation. No markdown fences.',
    }, '\n'), 'generating…', function(text)
      local result = vim.split(util.strip_fences(text), '\n', { plain = true })
      preview_float(result, ' Claude: insert preview ', function()
        local at = util.insert_at(buf, anchor, result, true)
        if not at then return end
        -- The window may have moved on to another buffer while Claude worked.
        if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
          pcall(vim.api.nvim_win_set_cursor, win, { at + 1, 0 })
        end
        vim.notify('Inserted ' .. #result .. ' line(s)', vim.log.levels.INFO)
      end, { on_cancel = function() util.release(buf, anchor) end })
    end)
  end)
end

-- ── Generate tests ────────────────────────────────────────────────────────────

local test_frameworks = {
  rust       = 'Rust built-in #[cfg(test)] with #[test] functions',
  go         = 'Go testing package with func TestXxx(t *testing.T)',
  python     = 'pytest',
  typescript = 'Jest / Vitest',
  javascript = 'Jest / Vitest',
  lua        = 'busted',
}

local function generate_tests(lines, ft)
  local framework = test_frameworks[ft] or ('appropriate test framework for ' .. ft)
  run(table.concat({
    'Generate comprehensive tests for this ' .. ft .. ' code.',
    'Use ' .. framework .. '.',
    'Cover: happy path, edge cases, error cases.',
    'Return ONLY the test code, no explanations.',
    '', table.concat(lines, '\n'),
  }, '\n'), 'generating tests…', function(result)
    vim.cmd 'vsplit'
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_win_set_buf(0, buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false,
      vim.split(util.strip_fences(result), '\n', { plain = true }))
    vim.bo[buf].filetype  = ft
    vim.bo[buf].buftype   = 'nofile'
    vim.bo[buf].bufhidden = 'wipe'
    util.name_scratch(buf, 'claude-tests.' .. ft)
    vim.notify('workspace: tests generated', vim.log.levels.INFO)
  end)
end

vim.keymap.set('n', '<leader>cgt', function()
  generate_tests(vim.api.nvim_buf_get_lines(0, 0, -1, false), vim.bo.filetype)
end, { desc = 'tests (file)' })

vim.keymap.set('v', '<leader>cgt', function()
  local s, e = util.visual_range()
  generate_tests(vim.api.nvim_buf_get_lines(0, s - 1, e, false), vim.bo.filetype)
end, { desc = 'tests (selection)' })

-- ── Setup ─────────────────────────────────────────────────────────────────────

function M.setup()
  vim.keymap.set('n', '<leader>cgc', M.generate, { desc = 'generate at cursor', silent = true })
end

return M
