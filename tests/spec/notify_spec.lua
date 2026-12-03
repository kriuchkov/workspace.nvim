-- Notifications: history collapsing, level names, toast stacking.
local assert = require 'luassert'
local notify = require 'workspace.notify'

describe('notify history', function()
  local saved, passed
  before_each(function()
    saved, passed = vim.notify, {}
    vim.notify = function(msg, level) passed[#passed + 1] = { msg, level } end
    notify.setup()
  end)
  after_each(function() vim.notify = saved end)

  it('collapses identical consecutive messages', function()
    vim.notify('orbit saved', vim.log.levels.INFO)
    vim.notify('orbit saved', vim.log.levels.INFO)
    vim.notify('vega saved', vim.log.levels.INFO)
    local h = notify._history()
    assert.equals('vega saved', h[1].msg)
    assert.equals(1, h[1].count)
    assert.equals('orbit saved', h[2].msg)
    assert.equals(2, h[2].count)
  end)

  it('accepts a level given by name', function()
    vim.notify('lyra failed', 'error')
    assert.equals(vim.log.levels.ERROR, notify._history()[1].level)
    assert.equals(vim.log.levels.ERROR, passed[#passed][2])
  end)

  it('keeps INFO off the message line and passes WARN through', function()
    vim.notify('nova info')
    assert.equals(0, #passed)
    vim.notify('nova warn', vim.log.levels.WARN)
    assert.equals(1, #passed)
  end)
end)

describe('notify toasts', function()
  local function clear()
    local ts = notify._toasts()
    for i = #ts, 1, -1 do
      local t = ts[i]
      if t.timer then pcall(function() t.timer:stop(); t.timer:close() end) end
      pcall(vim.api.nvim_win_close, t.win, true)
      table.remove(ts, i)
    end
  end
  after_each(clear)

  it('does not stack a copy of the newest toast', function()
    notify._toast('aurora', vim.log.levels.INFO)
    notify._toast('aurora', vim.log.levels.INFO)
    assert.equals(1, #notify._toasts())
  end)

  it('shows at most three, never focused', function()
    local cur = vim.api.nvim_get_current_win()
    for _, name in ipairs { 'orbit', 'vega', 'lyra', 'nova' } do notify._toast(name, vim.log.levels.INFO) end
    local ts = notify._toasts()
    assert.equals(3, #ts)
    assert.equals('vega', ts[1].msg)
    assert.equals(cur, vim.api.nvim_get_current_win())
    for _, t in ipairs(ts) do
      assert.is_false(vim.api.nvim_win_get_config(t.win).focusable)
    end
  end)
end)
