-- Native picker: selection bounds, stale async results, preview windowing.
local assert = require 'luassert'

package.preload['mini.icons'] = package.preload['mini.icons'] or function()
  return { get = function() return '', 'MiniIconsGrey', false end }
end

local picker = require 'workspace.picker'

local function items(n)
  local out = {}
  for i = 1, n do out[i] = { text = 'item ' .. i } end
  return out
end

describe('picker selection', function()
  after_each(function() picker._close() end)

  it('never leaves the rendered rows', function()
    picker.open { title = 'T', items = items(620) }
    local p = picker._picker()
    assert.equals(620, #p.matches)
    assert.equals(1, p.sel)
    picker._move(-1)                 -- wraps to the last *rendered* row
    assert.equals(500, p.sel)
    assert.equals(500, vim.api.nvim_win_get_cursor(p.list_win)[1])
    picker._move(1)
    assert.equals(1, p.sel)
  end)

  it('wraps over the real length for short lists', function()
    picker.open { title = 'T', items = items(3) }
    picker._move(-1)
    assert.equals(3, picker._picker().sel)
  end)
end)

describe('picker ranking', function()
  after_each(function() picker._close() end)

  local NAMES = { 'orbit', 'vega', 'lyra', 'nova', 'nebula', 'aurora' }
  local KINDS = { 'model', 'handler', 'mode', 'demo', 'main', 'módulo' }
  local function corpus(n)
    local out = {}
    for i = 1, n do
      out[i] = { text = ('%s/pkg%03d/%s_%d.lua'):format(NAMES[i % #NAMES + 1], i % 97, KINDS[i % #KINDS + 1], i) }
    end
    return out
  end

  local function type_query(p, q)
    vim.api.nvim_buf_set_lines(p.prompt_buf, 0, 1, false, { q })
    vim.api.nvim_exec_autocmds('TextChangedI', { buffer = p.prompt_buf })
  end

  -- What one matchfuzzypos() over the whole list gives: the reference order.
  local function expect_same(p, list, q)
    local ref = vim.fn.matchfuzzypos(list, q, { key = 'text' })
    assert.equals(#ref[1], p.total, 'match count for ' .. q)
    assert.equals(math.min(#ref[1], 500), #p.matches, 'rows for ' .. q)
    for k = 1, #p.matches do
      assert.equals(ref[1][k].text, p.matches[k].text, ('row %d for %s'):format(k, q))
      assert.same(ref[2][k], p.matches[k].pos, ('positions of row %d for %s'):format(k, q))
    end
  end

  it('orders a small list exactly like matchfuzzypos', function()
    local list = corpus(900)
    picker.open { title = 'T', items = list }
    local p = picker._picker()
    for _, q in ipairs { 'm', 'mod', 'hand', 'orbmod', 'mó', 'zzzz' } do
      type_query(p, q)
      expect_same(p, list, q)
    end
  end)

  it('orders a big list exactly like matchfuzzypos (ranked in chunks)', function()
    local list = corpus(12345)
    picker.open { title = 'T', items = list }
    local p = picker._picker()
    for _, q in ipairs { 'm', 'mod', 'mode1', 'vegahand', 'zzzz' } do
      p.total = nil
      type_query(p, q)
      vim.wait(2000, function() return p.total ~= nil end)
      expect_same(p, list, q)
    end
  end)

  it('drops a chunked ranking that a newer query overtakes', function()
    local list = corpus(12345)
    picker.open { title = 'T', items = list }
    local p = picker._picker()
    type_query(p, 'mod')
    vim.wait(70)                      -- past the debounce: ranking of "mod" is under way
    type_query(p, 'aurora9')
    p.total = nil
    vim.wait(2000, function() return p.total ~= nil end)
    vim.wait(50)
    expect_same(p, list, 'aurora9')
  end)

  it('highlights only the rows that have been in view', function()
    picker.open { title = 'T', items = corpus(900) }
    local p = picker._picker()
    type_query(p, 'm')
    local ns = vim.api.nvim_get_namespaces().cs_picker
    local function highlighted_rows()
      local rows = {}
      for _, m in ipairs(vim.api.nvim_buf_get_extmarks(p.list_buf, ns, 0, -1, {})) do rows[m[2]] = true end
      return vim.tbl_count(rows)
    end
    local height = vim.api.nvim_win_get_height(p.list_win)
    assert.equals(500, vim.api.nvim_buf_line_count(p.list_buf))
    assert.is_true(highlighted_rows() <= height + 1)
    picker._move(-1)                   -- wrap to the last row: everything above came into view
    assert.equals(500, highlighted_rows())
  end)
end)

describe('picker dynamic source', function()
  after_each(function() picker._close() end)

  it('drops a result that belongs to an older query', function()
    local calls = {}
    picker.open {
      title = 'T',
      dynamic = function(query, cb)
        calls[#calls + 1] = { query = query, cb = cb }
        return function() end
      end,
    }
    local p = picker._picker()
    vim.wait(1000, function() return #calls == 1 end)
    assert.equals(1, #calls)

    vim.api.nvim_buf_set_lines(p.prompt_buf, 0, 1, false, { 'nova' })
    vim.api.nvim_exec_autocmds('TextChanged', { buffer = p.prompt_buf })
    vim.wait(1000, function() return #calls == 2 end)
    assert.equals('nova', calls[2].query)

    calls[1].cb { { text = 'stale' } }
    calls[2].cb({ { text = 'fresh' } }, { more = true })
    vim.wait(200, function() return #p.matches > 0 end)
    assert.equals(1, #p.matches)
    assert.equals('fresh', p.matches[1].text)
    assert.is_true(p.more)

    calls[1].cb { { text = 'stale again' } }
    vim.wait(50)
    assert.equals('fresh', p.matches[1].text)
  end)

  it('shows the source message instead of "No matches"', function()
    local call
    picker.open { title = 'T', dynamic = function(_, cb) call = cb; return function() end end }
    local p = picker._picker()
    vim.wait(1000, function() return call ~= nil end)
    call({}, { message = 'error: unclosed group' })
    vim.wait(200, function() return p.message ~= nil end)
    local line = vim.api.nvim_buf_get_lines(p.list_buf, 0, 1, false)[1]
    assert.is_truthy(line:find('unclosed group', 1, true))
  end)
end)

describe('picker.select', function()
  after_each(function() picker._close() end)

  it('answers a superseded select with nil', function()
    local first = 'unset'
    picker.select({ 'lyra', 'nova' }, {}, function(choice) first = choice end)
    picker.select({ 'orbit' }, {}, function() end)
    vim.wait(200, function() return first ~= 'unset' end)
    assert.is_nil(first)
  end)
end)

describe('picker.file_preview', function()
  local dir
  before_each(function() dir = vim.fn.tempname(); vim.fn.mkdir(dir, 'p') end)
  after_each(function() vim.fn.delete(dir, 'rf') end)

  it('keeps a deep match inside the preview window', function()
    local lines = {}
    for i = 1, 3000 do lines[i] = 'line ' .. i end
    local path = dir .. '/aurora.txt'
    vim.fn.writefile(lines, path)
    local pv = picker.file_preview { path = path, lnum = 1800 }
    assert.is_true(#pv.lines <= 500)
    assert.equals('line 1800', pv.lines[pv.lnum])
  end)

  it('leaves shallow matches at their own line', function()
    local lines = {}
    for i = 1, 3000 do lines[i] = 'line ' .. i end
    local path = dir .. '/nebula.txt'
    vim.fn.writefile(lines, path)
    local pv = picker.file_preview { path = path, lnum = 12 }
    assert.equals(12, pv.lnum)
    assert.equals('line 12', pv.lines[12])
  end)

  it('does not feed binary content to the preview buffer', function()
    local path = dir .. '/vega.bin'
    local f = assert(io.open(path, 'wb'))
    f:write('abc\0def\nxyz\0\0q\n'); f:close()
    local pv = picker.file_preview { path = path }
    assert.equals(1, #pv.lines)
    assert.is_nil(pv.lines[1]:find('\n', 1, true))
  end)
end)
