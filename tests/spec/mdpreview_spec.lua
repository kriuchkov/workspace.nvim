-- Markdown preview: emphasis detection, anchors, heading scan, and the
-- window-local options that must not leak to other buffers.
local assert = require 'luassert'

local md = require 'workspace.mdpreview'

local function spans(line)
  local out = {}
  for _, sp in ipairs(md._italics(line)) do out[#out + 1] = line:sub(sp[1], sp[2]) end
  return out
end

describe('italic spans', function()
  it('finds *text* and _text_', function()
    assert.same({ '*orbit*' }, spans('an *orbit* here'))
    assert.same({ '_vega_' }, spans('a _vega_ there'))
    assert.same({ '_lyra_' }, spans('(_lyra_)'))
  end)

  it('leaves snake_case identifiers alone', function()
    assert.same({}, spans('use my_var_name here'))
    assert.same({}, spans('MY_ENV_VAR=1 and nvim_buf_set_lines'))
    assert.same({}, spans('https://example.invalid/a_b_c'))
  end)

  it('ignores anything inside inline code', function()
    assert.same({}, spans('call `_private_` and `a * b * c`'))
    assert.same({ '*nova*' }, spans('`x_y_z` then *nova*'))
  end)

  it('does not treat spaced asterisks as emphasis', function()
    assert.same({}, spans('2 * 3 * 4'))
    assert.same({ '*emph*' }, spans('* item with *emph* x'))
  end)

  it('does not read bold markers as italics', function()
    assert.same({}, spans('some **bold** text'))
  end)
end)

describe('slugify', function()
  it('matches GitHub anchors for ASCII headings', function()
    assert.equals('getting-started', md._slugify('Getting Started'))
    assert.equals('bugs--fixes', md._slugify('Bugs & Fixes'))
    assert.equals('snake_case-name', md._slugify('snake_case name'))
  end)

  it('keeps non-ASCII headings distinct', function()
    local a, b = md._slugify('Установка'), md._slugify('Настройка')
    assert.equals('установка', a)
    assert.are_not.equal(a, b)
    assert.equals('быстрый-старт', md._slugify('Быстрый старт'))
  end)
end)

describe('headings', function()
  it('skips # lines inside fenced code', function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      '# Orbit', '', '```bash', '# install deps', 'make', '```', '', '## Vega',
    })
    local hs = md._headings(buf)
    vim.api.nvim_buf_delete(buf, { force = true })
    assert.equals(2, #hs)
    assert.same({ lnum = 1, level = 1, text = 'Orbit' }, hs[1])
    assert.same({ lnum = 8, level = 2, text = 'Vega' }, hs[2])
  end)
end)

describe('window options', function()
  it('stay with the markdown buffer', function()
    local api = vim.api
    local function show_new()
      local b = api.nvim_create_buf(true, false)
      api.nvim_set_current_buf(b)
      return b
    end
    md.setup()
    vim.o.hidden = true
    local code = show_new()
    local fde = vim.wo.foldexpr

    local doc = show_new()
    api.nvim_buf_set_lines(doc, 0, -1, false, { '# Orbit', '', 'text' })
    vim.bo[doc].filetype = 'markdown'
    assert.equals(2, vim.wo.conceallevel)
    assert.equals('v:lua.CSMdFold()', vim.wo.foldexpr)

    -- A buffer this window has never shown inherits the window defaults.
    show_new()
    assert.equals(0, vim.wo.conceallevel)
    assert.equals(fde, vim.wo.foldexpr)

    api.nvim_set_current_buf(code)
    assert.equals(0, vim.wo.conceallevel)

    api.nvim_set_current_buf(doc)
    assert.equals(2, vim.wo.conceallevel)

    md.disable(doc)
    assert.equals(0, vim.wo.conceallevel)
    assert.equals(fde, vim.wo.foldexpr)
  end)
end)
