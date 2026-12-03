-- TODO comments: jumps must honour comments_only exactly like the highlighter,
-- and a search that cannot run still has to call back.
local assert = require 'luassert'

local tc = require 'workspace.todo_comments'

describe('todo jumps', function()
  local buf

  before_each(function()
    tc._config._options = {}
    tc._config._setup()
    vim.cmd 'enew'
    buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      'local orbit = 1',
      'print("INFO: starting vega")',
      'local t = { "TODO: not a comment" }',
      '-- TODO: a real one',
      'print("WARNING: lyra")',
      '-- FIXME: another real one',
    })
    vim.bo[buf].filetype = 'lua'
    vim.treesitter.start(buf, 'lua')
    vim.treesitter.get_parser(buf, 'lua'):parse()
  end)

  after_each(function() vim.api.nvim_buf_delete(buf, { force = true }) end)

  it('skips keyword matches inside strings', function()
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    tc.jump_next()
    assert.equals(4, vim.api.nvim_win_get_cursor(0)[1])
    tc.jump_next()
    assert.equals(6, vim.api.nvim_win_get_cursor(0)[1])
    tc.jump_prev()
    assert.equals(4, vim.api.nvim_win_get_cursor(0)[1])
  end)
end)

describe('todo search', function()
  it('calls back, flagged as failed, when the search command is missing', function()
    tc._config._options = { search = { command = 'cs-no-such-search-tool' } }
    tc._config._setup()
    local notify = vim.notify
    vim.notify = function() end
    local results, failed
    tc._search.search(function(r, f) results, failed = r, f end, {})
    vim.notify = notify
    assert.same({}, results)
    assert.is_true(failed)
  end)
end)
