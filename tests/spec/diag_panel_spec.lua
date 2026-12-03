-- Diagnostics panel: one render per burst, selection follows the diagnostic.
local assert = require 'luassert'
local api = vim.api

local panel = require 'workspace.diag_panel'
local ns = api.nvim_create_namespace('spec_diag_panel')

local function scratch(name)
  local b = api.nvim_create_buf(true, false)
  api.nvim_buf_set_name(b, name)
  api.nvim_buf_set_lines(b, 0, -1, false, vim.split(string.rep('x\n', 40), '\n'))
  return b
end

local function diags(tag, n)
  local out = {}
  for l = 0, n - 1 do
    out[#out + 1] = { lnum = l, col = 0, message = tag .. ' problem ' .. l, severity = vim.diagnostic.severity.WARN }
  end
  return out
end

local function panel_win()
  for _, w in ipairs(api.nvim_list_wins()) do
    if vim.bo[api.nvim_win_get_buf(w)].filetype == 'cs_diagpanel' then return w end
  end
end

describe('diag_panel', function()
  local bufs
  before_each(function()
    bufs = { scratch('/spec/orbit.lua'), scratch('/spec/vega.lua'), scratch('/spec/lyra.lua') }
    panel.open()
  end)
  after_each(function()
    panel.close()
    vim.diagnostic.reset(ns)
    for _, b in ipairs(bufs) do pcall(api.nvim_buf_delete, b, { force = true }) end
  end)

  it('renders once for a burst of changes', function()
    local pbuf = api.nvim_win_get_buf(panel_win())
    local renders = 0
    api.nvim_buf_attach(pbuf, false, { on_lines = function() renders = renders + 1 end })
    for _, b in ipairs(bufs) do vim.diagnostic.set(ns, b, diags('nova', 10)) end
    assert.equals(0, renders)                       -- nothing drawn inside the burst
    vim.wait(1000, function() return renders > 0 end)
    vim.wait(150)
    assert.equals(1, renders)
    assert.equals(30, api.nvim_buf_line_count(pbuf))
    assert.equals(30, #panel._items())
  end)

  it('keeps the cursor on the same diagnostic when rows are added above', function()
    vim.diagnostic.set(ns, bufs[3], diags('lyra', 10))
    panel._render()
    local win = panel_win()
    api.nvim_win_set_cursor(win, { 6, 0 })
    local picked = panel._items()[6]
    assert.equals(bufs[3], picked.bufnr)
    assert.equals(5, picked.lnum)

    vim.diagnostic.set(ns, bufs[1], diags('orbit', 7))   -- sorts before lyra's rows
    panel._render()
    local row = api.nvim_win_get_cursor(win)[1]
    assert.equals(13, row)
    assert.same(picked.id, panel._items()[row].id)
  end)

  it('leaves the cursor row alone when its diagnostic is gone', function()
    vim.diagnostic.set(ns, bufs[2], diags('vega', 10))
    panel._render()
    local win = panel_win()
    api.nvim_win_set_cursor(win, { 4, 0 })
    vim.diagnostic.set(ns, bufs[2], diags('aurora', 10))  -- every message changed
    panel._render()
    assert.equals(4, api.nvim_win_get_cursor(win)[1])
  end)
end)
