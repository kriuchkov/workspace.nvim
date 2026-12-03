-- Reference lens: the Go method index (per-directory, re-read only on change).
local assert = require 'luassert'
local rl = require 'workspace.lsp_reflens'

local function write(path, text)
  local f = assert(io.open(path, 'w'))
  f:write(text); f:close()
end

local function names(list)
  local out = {}
  for _, m in ipairs(list) do out[#out + 1] = m.text:match('%)%s*([%w_]+)') end
  return out
end

describe('lsp_reflens go method index', function()
  local dir
  before_each(function()
    rl._clear_methods_cache()
    dir = vim.fn.tempname()
    vim.fn.mkdir(dir, 'p')
    write(dir .. '/stack.go', 'package orbit\n\ntype Stack[T any] struct{ items []T }\n\n'
      .. 'func (s *Stack[T]) Push(v T) {}\n\nfunc (s Stack[T]) Len() int { return 0 }\n')
    for i = 1, 12 do
      write(('%s/file%02d.go'):format(dir, i),
        ('package orbit\n\ntype Vega%d struct{}\n\nfunc (v *Vega%d) Get() int { return %d }\n\n'
          .. 'func (s *Stack[T]) M%02d() {}\n'):format(i, i, i, i))
    end
  end)
  after_each(function() vim.fn.delete(dir, 'rf') end)

  it('finds the methods of a type across the package, in file order', function()
    local list = rl._go_methods('Stack', dir)
    assert.equals(14, #list)
    assert.same({ 'M01', 'M02', 'M03' }, vim.list_slice(names(list), 1, 3))
    assert.same({ 'Push', 'Len' }, vim.list_slice(names(list), 13, 14))
    assert.equals(dir .. '/stack.go', list[13].filename)
    assert.equals(5, list[13].lnum)
    assert.equals(1, #rl._go_methods('Vega7', dir))
    assert.equals(0, #rl._go_methods('Nova', dir))
  end)

  it('does not read unchanged files again', function()
    rl._go_methods('Stack', dir)
    local reads, open = 0, io.open
    io.open = function(...) reads = reads + 1; return open(...) end
    local list = rl._go_methods('Stack', dir)
    rl._go_methods('Vega3', dir)
    io.open = open
    assert.equals(0, reads)
    assert.equals(14, #list)
  end)

  it('re-reads only the file that changed', function()
    rl._go_methods('Stack', dir)
    vim.uv.sleep(20)
    write(dir .. '/file03.go', 'package orbit\n\nfunc (s *Stack[T]) Renamed() {}\n\nfunc (s *Stack[T]) Extra() {}\n')
    local reads, open = 0, io.open
    io.open = function(...) reads = reads + 1; return open(...) end
    local list = rl._go_methods('Stack', dir)
    io.open = open
    assert.equals(1, reads)
    assert.equals(15, #list)
    assert.is_true(vim.tbl_contains(names(list), 'Renamed'))
    assert.is_false(vim.tbl_contains(names(list), 'M03'))
  end)

  it('notices added and removed files', function()
    rl._go_methods('Stack', dir)
    vim.uv.sleep(20)
    write(dir .. '/zeta.go', 'package orbit\n\nfunc (s *Stack[T]) Zeta() {}\n')
    vim.fn.delete(dir .. '/file01.go')
    local got = names(rl._go_methods('Stack', dir))
    assert.equals(14, #got)
    assert.is_true(vim.tbl_contains(got, 'Zeta'))
    assert.is_false(vim.tbl_contains(got, 'M01'))
  end)

  it('gives the same answer through the deferred scan', function()
    local async
    rl._go_methods_async('Stack', dir, function(list) async = list end)
    assert.is_nil(async)                       -- 13 unread files: read off the main loop
    vim.wait(2000, function() return async ~= nil end)
    assert.is_table(async)
    rl._clear_methods_cache()
    assert.same(rl._go_methods('Stack', dir), async)
  end)

  it('answers at once when the package is already indexed', function()
    rl._go_methods('Stack', dir)
    local got
    rl._go_methods_async('Stack', dir, function(list) got = list end)
    assert.equals(14, #got)
  end)
end)
