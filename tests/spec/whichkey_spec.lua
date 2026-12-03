-- which-key popup: langmap translation and hidden-but-runnable maps.
local assert = require 'luassert'

vim.g.mapleader = ' '
local wk = require 'workspace.whichkey'

describe('whichkey langmap', function()
  local saved
  before_each(function() saved = vim.o.langmap end)
  after_each(function() vim.o.langmap = saved end)

  it('translates "from;to" items character by character', function()
    vim.o.langmap = 'йцу;qwe,ф;a'
    local map = wk._langmap()
    assert.equals('q', map['й'])
    assert.equals('e', map['у'])
    assert.equals('a', map['ф'])
    assert.is_nil(map['q'])
  end)

  it('translates pair items', function()
    vim.o.langmap = 'аf,пg'
    local map = wk._langmap()
    assert.equals('f', map['а'])
    assert.equals('g', map['п'])
  end)

  it('rebuilds when the option changes', function()
    vim.o.langmap = 'а;f'
    assert.equals('f', wk._langmap()['а'])
    vim.o.langmap = 'а;g'
    assert.equals('g', wk._langmap()['а'])
  end)
end)

describe('whichkey collect', function()
  before_each(function()
    vim.keymap.set('n', '<leader>7', function() end, { desc = 'hidden leaf' })
    vim.keymap.set('n', '<leader>78', function() end, { desc = 'hidden deeper' })
    vim.keymap.set('n', '<leader>qa', function() end, { desc = 'visible leaf' })
    wk.hide { '<leader>7' }
  end)
  after_each(function()
    pcall(vim.keymap.del, 'n', '<leader>7')
    pcall(vim.keymap.del, 'n', '<leader>78')
    pcall(vim.keymap.del, 'n', '<leader>qa')
  end)

  it('keeps hidden maps runnable but out of the display', function()
    local entries, leaves, any = wk._collect(' ')
    assert.is_true(any)
    assert.is_nil(entries['7'])
    assert.is_table(leaves['7'])
    assert.equals('hidden leaf', leaves['7'].desc)
    assert.is_table(entries['q'])
    assert.is_true(entries['q'].is_group)
  end)

  it('lists visible leaves under their prefix', function()
    local entries, leaves = wk._collect(' q')
    assert.equals('visible leaf', entries['a'].label)
    assert.is_table(leaves['a'])
  end)
end)
