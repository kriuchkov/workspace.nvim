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

-- The incremental re-render must leave exactly the marks and fold levels a
-- from-scratch render of the same text produces, whatever was edited.
describe('incremental render', function()
  local api = vim.api
  local NS = api.nvim_create_namespace('cs_mdpreview')

  local POOL = {
    '# Orbit', '## Vega section', '### Lyra', '', '', 'Plain paragraph text.',
    'Some **bold**, _italic_, `code_span` and a [link](#vega-section).',
    '- item one with *emphasis*', '- item two', '  - nested item', '* star bullet',
    '- [ ] task', '- [x] done', '> a quote', '> [!NOTE]', '> [!WARNING]', '---', '***',
    '| col a | col b |', '|---|---|', '| 1 | **x** |', '| nova | `y` |', '|:--|--:|',
    '```lua', '```', 'local x = 1', '<details>', '</details>',
    '<summary>More <b>here</b></summary>', '<details><summary>Inline</summary>',
    'snake_case_name and 2 * 3 * 4', 'Text with <b>html bold</b>.',
    '- item two', '- item two', '# Orbit', '# Orbit', '---', '| 1 | **x** |',
    '~~~', '~~~sh', '> ```lua', '> ```', '```weird```', '  ```',
  }

  local function snapshot(buf)
    local out = {}
    for _, m in ipairs(api.nvim_buf_get_extmarks(buf, NS, 0, -1, { details = true })) do
      local d = m[4]
      d.ns_id = nil
      out[#out + 1] = vim.inspect({ m[2], m[3], d })
    end
    table.sort(out)
    return out
  end

  local hide = false   -- decorate as when the preview hides the fence rows itself

  local function reference(lines)
    local ref = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(ref, 0, -1, false, lines)
    md._hide_fences(ref, hide)
    md._render(ref)
    local marks, levels = snapshot(ref), vim.deepcopy(md._fold_levels(ref))
    md.disable(ref)
    api.nvim_buf_delete(ref, { force = true })
    return marks, levels
  end

  local function check(buf, what)
    local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    local marks, levels = reference(lines)
    assert.same(marks, snapshot(buf), what)
    assert.same(levels, md._fold_levels(buf), what)
  end

  local seed
  local function rnd(n)   -- deterministic, 1..n
    seed = (seed * 1103515245 + 12345) % 2147483648
    return math.floor(seed / 65536) % n + 1    -- the low bits of an LCG barely vary
  end
  local function some_lines(k)
    local out = {}
    for i = 1, k do out[i] = POOL[rnd(#POOL)] end
    return out
  end

  -- API edits made in one go share an undo block; close it so that `undo`
  -- takes back one edit, not the whole document.
  local function undo_break(buf)
    api.nvim_buf_call(buf, function() vim.cmd 'let &l:undolevels = &l:undolevels' end)
  end

  local function edit(buf)
    undo_break(buf)
    local n = api.nvim_buf_line_count(buf)
    local at = rnd(n) - 1
    local op = rnd(7)
    if op == 1 then                                    -- insert lines
      api.nvim_buf_set_lines(buf, at, at, false, some_lines(rnd(4)))
    elseif op == 2 and n > 3 then                      -- delete a range
      api.nvim_buf_set_lines(buf, at, math.min(n, at + rnd(4)), false, {})
    elseif op == 3 then                                -- replace lines
      api.nvim_buf_set_lines(buf, at, math.min(n, at + rnd(3)), false, some_lines(rnd(3)))
    elseif op == 4 and at < n - 1 then                 -- join with the next line
      local len = #api.nvim_buf_get_lines(buf, at, at + 1, false)[1]
      api.nvim_buf_set_text(buf, at, len, at + 1, 0, {})
    elseif op == 5 then                                -- type inside a line
      local len = #api.nvim_buf_get_lines(buf, at, at + 1, false)[1]
      local col = len == 0 and 0 or rnd(len + 1) - 1
      pcall(api.nvim_buf_set_text, buf, at, col, at, col, { ({ '*', '`', '|', '#', ' ', 'x', '_' })[rnd(7)] })
    elseif op == 6 then                                -- split a line
      local len = #api.nvim_buf_get_lines(buf, at, at + 1, false)[1]
      local col = len == 0 and 0 or rnd(len + 1) - 1
      pcall(api.nvim_buf_set_text, buf, at, col, at, col, { '', '' })
    else                                               -- undo something
      api.nvim_buf_call(buf, function() vim.cmd 'silent! undo' end)
    end
  end

  local function fresh_doc(k)
    local buf = api.nvim_create_buf(true, false)
    api.nvim_set_current_buf(buf)
    api.nvim_buf_set_lines(buf, 0, -1, false, some_lines(k))
    md.enable(buf)
    vim.wait(10)                 -- enable() re-checks the highlighter on the next tick
    if hide then
      md._hide_fences(buf, true)
      md._render(buf)
    end
    return buf
  end

  it('matches a full render after every kind of edit', function()
    for round = 1, 6 do
      seed = 7919 * round
      local buf = fresh_doc(60 + round * 10)
      check(buf, 'initial')
      for step = 1, 120 do
        for _ = 1, rnd(3) do edit(buf) end           -- several edits per debounce
        md._update(buf)
        check(buf, ('round %d step %d'):format(round, step))
      end
      md.disable(buf)
      api.nvim_buf_delete(buf, { force = true })
    end
  end)

  it('matches a full render when it hides the fence rows itself', function()
    hide = true
    for round = 1, 3 do
      seed = 104729 * round
      local buf = fresh_doc(80)
      check(buf, 'initial')
      for step = 1, 120 do
        for _ = 1, rnd(3) do edit(buf) end
        md._update(buf)
        check(buf, ('round %d step %d'):format(round, step))
      end
      md.disable(buf)
      api.nvim_buf_delete(buf, { force = true })
    end
    hide = false
  end)

  it('does nothing when the text did not change', function()
    seed = 42
    local buf = fresh_doc(40)
    local before = api.nvim_buf_get_extmarks(buf, NS, 0, -1, {})
    md._update(buf)
    assert.same(before, api.nvim_buf_get_extmarks(buf, NS, 0, -1, {}))   -- same ids: untouched
    md.disable(buf)
    api.nvim_buf_delete(buf, { force = true })
  end)

  it('leaves marks far from the edit alone', function()
    seed = 99
    local buf = fresh_doc(200)
    local function ids(first, last)
      local out = {}
      for _, m in ipairs(api.nvim_buf_get_extmarks(buf, NS, { first, 0 }, { last, -1 }, {})) do out[#out + 1] = m[1] end
      return out
    end
    local top, bottom = ids(0, 39), ids(160, 199)
    api.nvim_buf_set_lines(buf, 100, 101, false, { 'Edited **line** with _emphasis_' })
    md._update(buf)
    assert.same(top, ids(0, 39))
    assert.same(bottom, ids(160, 199))
    check(buf, 'after a mid-document edit')
    md.disable(buf)
    api.nvim_buf_delete(buf, { force = true })
  end)
end)

-- With 'conceallevel' > 0 the stock markdown highlighter re-parses the buffer
-- after every edit (conceal_lines). While the preview is on, the buffer runs a
-- highlighter without those directives and the preview hides the fence rows.
describe('treesitter conceal_lines', function()
  local api = vim.api
  local H = vim.treesitter.highlighter
  local NS = api.nvim_create_namespace('cs_mdpreview')
  local DOC = {
    '# Orbit', '', '```lua', 'local x = 1', '```', '', 'text', '',
    '~~~sh', 'make vega', '~~~', '', '> ```', '> quoted', '> ```', '',
    'Inline ```three``` ticks.', '```weird```', '', '```', 'unclosed',
  }

  local function doc()
    local buf = api.nvim_create_buf(true, false)
    api.nvim_set_current_buf(buf)
    api.nvim_buf_set_lines(buf, 0, -1, false, DOC)
    return buf
  end

  local function hidden_rows(buf)
    local rows = {}
    for _, m in ipairs(api.nvim_buf_get_extmarks(buf, NS, 0, -1, { details = true })) do
      if m[4].conceal_lines then rows[#rows + 1] = m[2] + 1 end
    end
    table.sort(rows)
    return rows
  end

  local have_parser = pcall(vim.treesitter.language.add, 'markdown')
    and pcall(vim.treesitter.language.inspect, 'markdown')

  it('takes the buffer over while the preview is on and gives it back', function()
    if not have_parser then return pending('no markdown parser in this runtime') end
    local buf = doc()
    vim.treesitter.start(buf, 'markdown')
    local stock = H.active[buf]
    assert.is_truthy(stock._conceal_line)

    md.enable(buf)
    local ours = H.active[buf]
    assert.are_not.equal(stock, ours)
    assert.equals(ours, md._ts_ours(buf))
    assert.is_falsy(ours._conceal_line)            -- nothing left to trigger the per-edit parse
    -- every fence row the parser would have hidden, and only those
    assert.same({ 3, 5, 9, 11, 13, 15, 20 }, hidden_rows(buf))

    md.disable(buf)
    assert.is_nil(md._ts_ours(buf))
    assert.is_truthy(H.active[buf]._conceal_line)  -- stock highlighter again
    assert.same({}, api.nvim_buf_get_extmarks(buf, NS, 0, -1, {}))

    md.enable(buf)
    assert.equals(H.active[buf], md._ts_ours(buf))
    assert.same({ 3, 5, 9, 11, 13, 15, 20 }, hidden_rows(buf))
    md.disable(buf)
    api.nvim_buf_delete(buf, { force = true })
  end)

  it('follows a highlighter that starts after the preview', function()
    if not have_parser then return pending('no markdown parser in this runtime') end
    local buf = doc()
    md.enable(buf)
    assert.same({}, hidden_rows(buf))              -- no highlighter: rows stay as they were
    vim.treesitter.start(buf, 'markdown')
    api.nvim_buf_set_lines(buf, 6, 7, false, { 'edited' })
    api.nvim_exec_autocmds('TextChanged', { buffer = buf })
    vim.wait(1000, function() return md._ts_ours(buf) ~= nil end)
    assert.equals(H.active[buf], md._ts_ours(buf))
    assert.same({ 3, 5, 9, 11, 13, 15, 20 }, hidden_rows(buf))
    md.disable(buf)
    api.nvim_buf_delete(buf, { force = true })
  end)

  it('leaves markdown buffers without the preview alone', function()
    if not have_parser then return pending('no markdown parser in this runtime') end
    local other = doc()
    vim.treesitter.start(other, 'markdown')
    local stock = H.active[other]
    local buf = doc()
    vim.treesitter.start(buf, 'markdown')
    md.enable(buf)
    assert.equals(stock, H.active[other])
    assert.is_truthy(H.active[other]._conceal_line)
    assert.is_nil(md._ts_ours(other))
    md.disable(buf)
    api.nvim_buf_delete(buf, { force = true })
    api.nvim_buf_delete(other, { force = true })
  end)

  it('hides nothing when there is no highlighter to replace', function()
    local buf = doc()
    md.enable(buf)
    vim.wait(10)
    assert.is_nil(md._ts_ours(buf))
    assert.same({}, hidden_rows(buf))
    md.disable(buf)
    api.nvim_buf_delete(buf, { force = true })
  end)
end)
