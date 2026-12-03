-- Reference lens: показывает «interface · 5 usages» / «function · 3 usages» над
-- объявлением под курсором (CodeLens-стиль, как в GoLand). Срабатывает только когда
-- курсор на имени объявления (func/method/type/interface/struct/trait/enum/class/…) —
-- вид определяется по treesitter-узлу (Go/Rust/Lua/TS/JS). Запрос references по CursorHold.
-- <leader>lr открывает список использований с превью.
local M = {}

-- Resource controls:
--   auto      — show the lens automatically on CursorHold (false = only via <leader>lu)
--   max_lines — skip the auto lens on buffers larger than this (on-demand bypasses it)
M.config = { auto = true, max_lines = 4000 }

local ns = vim.api.nvim_create_namespace 'cs_reflens'

local function reflens_hl()
  vim.api.nvim_set_hl(0, 'CsRefLens', { link = 'Comment', italic = true, default = true })
end

local function clear(bufnr)
  vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
end

-- Токены-имена, на которых вообще имеет смысл искать объявление.
local NAME_NODES = {
  identifier = true, type_identifier = true, field_identifier = true,
  property_identifier = true,
}

-- Узел-объявление → вид (строка) либо функция-резолвер(decl)->вид, по языку.
-- Резолвер нужен там, где вид зависит от содержимого (Go type_spec, Rust impl, TS const).
local DECL = {
  go = {
    function_declaration = 'function',
    method_declaration   = 'method',
    const_spec           = 'constant',
    var_spec             = 'variable',
    type_spec = function(d)
      local ty = d:field('type')[1]
      local t  = ty and ty:type()
      if t == 'interface_type' then return 'interface' end
      if t == 'struct_type'    then return 'struct'    end
      return 'type'
    end,
  },
  rust = {
    struct_item = 'struct', enum_item = 'enum', trait_item = 'trait',
    type_item = 'type', const_item = 'constant', static_item = 'static',
    union_item = 'union', mod_item = 'module',
    function_item = function(d)
      local p = d:parent()
      while p do
        local t = p:type()
        if t == 'impl_item' or t == 'trait_item' then return 'method' end
        if t == 'source_file' then break end
        p = p:parent()
      end
      return 'function'
    end,
  },
  lua = {
    function_declaration = function(d)
      local nm = d:field('name')[1]
      if nm and nm:type() == 'method_index_expression' then return 'method' end
      return 'function'
    end,
  },
  -- TS и JS делят почти все типы узлов; interface/enum/type_alias безвредны для JS.
  ts = {
    function_declaration   = 'function',
    generator_function_declaration = 'function',
    method_definition      = 'method',
    class_declaration      = 'class',
    abstract_class_declaration = 'class',
    interface_declaration  = 'interface',
    enum_declaration       = 'enum',
    type_alias_declaration = 'type',
    public_field_definition = 'property',
    variable_declarator = function(d)
      local val = d:field('value')[1]
      local t   = val and val:type()
      if t == 'arrow_function' or t == 'function_expression' or t == 'function' then
        return 'function'
      end
      return 'variable'
    end,
  },
}

local FT_DECL = {
  go = DECL.go, rust = DECL.rust, lua = DECL.lua,
  typescript = DECL.ts, typescriptreact = DECL.ts,
  javascript = DECL.ts, javascriptreact = DECL.ts,
}

local function pos_le(ar, ac, br, bc) return ar < br or (ar == br and ac <= bc) end

-- node целиком внутри outer? (диапазоны treesitter: 0-инд, конец эксклюзивный)
local function within(node, outer)
  local nsr, nsc, ner, nec = node:range()
  local osr, osc, oer, oec = outer:range()
  return pos_le(osr, osc, nsr, nsc) and pos_le(ner, nec, oer, oec)
end

-- Курсор на ИМЕНИ объявления decl? (а не в его теле)
local function on_name(decl, node)
  for _, f in ipairs(decl:field 'name') do
    if within(node, f) then return true end
  end
  return false
end

-- Если курсор стоит на имени объявления — вернуть его вид, иначе nil.
local function decl_kind()
  local ok, node = pcall(vim.treesitter.get_node)
  if not ok or not node or not NAME_NODES[node:type()] then return nil end
  local set = FT_DECL[vim.bo.filetype]
  if not set then return nil end
  -- ближайший предок-объявление известного типа
  local decl, kind = node:parent(), nil
  while decl do
    kind = set[decl:type()]
    if kind then break end
    decl = decl:parent()
  end
  if not decl or not on_name(decl, node) then return nil end
  if type(kind) == 'function' then return kind(decl) end
  return kind
end

-- Go methods of a type: `func (r *Type) M(` lines anywhere in the package dir.
-- The package is indexed per directory and each file is re-read only when its
-- mtime/size changes (one stat per file), so holding the cursor on a type costs
-- a few stats instead of reading every .go file again after every save.
local uv = vim.uv
local _go_index = {}   -- dir -> { dkey, files (glob order), parsed[path] = { key, methods }, by_name }

local function stat_key(path)
  local st = uv.fs_stat(path)
  return st and (st.mtime.sec .. '.' .. st.mtime.nsec .. '.' .. st.size) or nil
end

-- Every method declaration in a file's text: { recv = type name, lnum, text }.
local function parse_go(data)
  local methods, lnum = {}, 0
  for line in (data .. '\n'):gmatch '([^\n]*)\n' do
    lnum = lnum + 1
    local recv, method = line:match '^func%s*(%b())%s*([%w_]+)'
    if recv and method then
      -- Drop type parameters first: `(s *Stack[T])` is still a method of Stack.
      local owner = recv:gsub('%b[]', ''):match('%*?([%w_]+)%s*%)$')
      if owner then methods[#methods + 1] = { recv = owner, lnum = lnum, text = vim.trim(line) } end
    end
  end
  return methods
end

-- The directory's index plus the files that must be (re)read: { path, key }.
local function go_scan(dir)
  local idx, dkey = _go_index[dir], stat_key(dir)
  if not idx or idx.dkey ~= dkey then
    -- Entries were added or removed (or first visit): list the package again.
    idx = { dkey = dkey, files = vim.fn.globpath(dir, '*.go', false, true),
            parsed = idx and idx.parsed or {}, by_name = {} }
    _go_index[dir] = idx
  end
  local stale = {}
  for _, file in ipairs(idx.files) do
    local key, p = stat_key(file), idx.parsed[file]
    if not p or p.key ~= key then stale[#stale + 1] = { file, key } end
  end
  return idx, stale
end

local function go_store(idx, file, key, data)
  idx.parsed[file] = { key = key, methods = data and parse_go(data) or {} }
  idx.by_name = {}
end

local function go_collect(idx, name)
  local list = idx.by_name[name]
  if list then return list end
  list = {}
  for _, file in ipairs(idx.files) do
    local p = idx.parsed[file]
    for _, m in ipairs(p and p.methods or {}) do
      if m.recv == name then
        list[#list + 1] = { filename = file, lnum = m.lnum, col = 1, text = m.text }
      end
    end
  end
  idx.by_name[name] = list
  return list
end

local function read_sync(path)
  local f = io.open(path, 'rb')
  if not f then return nil end
  local data = f:read '*a'
  f:close()
  return data
end

local function read_async(path, cb)
  uv.fs_open(path, 'r', 438, function(err, fd)
    if err or not fd then return cb(nil) end
    uv.fs_fstat(fd, function(_, st)
      if not st then uv.fs_close(fd, function() end); return cb(nil) end
      uv.fs_read(fd, st.size, 0, function(_, data)
        uv.fs_close(fd, function() end)
        cb(data)
      end)
    end)
  end)
end

-- Synchronous lookup (explicit actions such as the methods picker).
local function go_methods(name, dir)
  local idx, stale = go_scan(dir)
  for _, s in ipairs(stale) do go_store(idx, s[1], s[2], read_sync(s[1])) end
  return go_collect(idx, name)
end

-- Passive lookup (CursorHold): a package that has not been indexed yet is read
-- off the main loop, a few files at a time, and `cb` runs once it is complete.
local ASYNC_OVER, IN_FLIGHT = 4, 8
local function go_methods_async(name, dir, cb)
  local idx, stale = go_scan(dir)
  if idx.waiting then            -- a scan of this directory is already running
    idx.waiting[#idx.waiting + 1] = function() cb(go_collect(idx, name)) end
    return
  end
  if #stale <= ASYNC_OVER then
    for _, s in ipairs(stale) do go_store(idx, s[1], s[2], read_sync(s[1])) end
    return cb(go_collect(idx, name))
  end
  idx.waiting = { function() cb(go_collect(idx, name)) end }
  local next_i, left = 1, #stale
  local function pump()
    local s = stale[next_i]
    if not s then return end
    next_i = next_i + 1
    read_async(s[1], function(data)
      go_store(idx, s[1], s[2], data)
      left = left - 1
      if left == 0 then
        vim.schedule(function()
          local waiting = idx.waiting
          idx.waiting = nil
          -- _go_index[dir] ~= idx: the cache was cleared meanwhile; still answer.
          for _, f in ipairs(waiting or {}) do f() end
        end)
      else
        pump()
      end
    end)
  end
  for _ = 1, math.min(IN_FLIGHT, #stale) do pump() end
end

M._clear_methods_cache = function() _go_index = {} end

-- Rust/TS methods live inside the type body (impl block / class body) — find them
-- via treesitter in the current buffer.
local TS_METHOD_LANG = {
  rust = 'rust',
  typescript = 'typescript', typescriptreact = 'tsx',
  javascript = 'javascript', javascriptreact = 'javascript',   -- no separate jsx parser
}
-- container node → { field that holds the type name, method node type inside body }
local CONTAINER = {
  impl_item                  = { field = 'type', method = 'function_item' },
  class_declaration          = { field = 'name', method = 'method_definition' },
  abstract_class_declaration = { field = 'name', method = 'method_definition' },
  interface_declaration      = { field = 'name', method = 'method_signature' },
}
local BODY_TYPES = { declaration_list = true, class_body = true, object_type = true }

local function body_of(node)
  local b = node:field('body')[1]
  if b then return b end
  for c in node:iter_children() do
    if BODY_TYPES[c:type()] then return c end
  end
end

local function ts_methods(name, bufnr, ft)
  local lang = TS_METHOD_LANG[ft]
  if not lang then return {} end
  local ok, parser = pcall(vim.treesitter.get_parser, bufnr, lang)
  if not ok or not parser then return {} end
  local tree = (parser:parse() or {})[1]
  if not tree then return {} end
  local fname, list = vim.api.nvim_buf_get_name(bufnr), {}
  local function walk(node)
    for child in node:iter_children() do
      local spec = CONTAINER[child:type()]
      if spec then
        local f = child:field(spec.field)[1]
        if f and vim.treesitter.get_node_text(f, bufnr) == name then
          local body = body_of(child)
          if body then
            for m in body:iter_children() do
              if m:type() == spec.method then
                local sr = (m:field('name')[1] or m):start()
                local line = vim.api.nvim_buf_get_lines(bufnr, sr, sr + 1, false)[1] or ''
                list[#list + 1] = { filename = fname, lnum = sr + 1, col = 1, text = vim.trim(line) }
              end
            end
          end
        end
      end
      walk(child)
    end
  end
  walk(tree:root())
  return list
end

-- Methods of the named type for the current buffer's language.
local function methods_for(name, bufnr)
  local ft = vim.bo[bufnr].filetype
  if ft == 'go' then
    return go_methods(name, vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ':h'))
  end
  return ts_methods(name, bufnr, ft)
end

-- Same answer through a callback; only the Go package scan is ever deferred.
local function methods_for_async(name, bufnr, cb)
  local ft = vim.bo[bufnr].filetype
  if ft == 'go' then
    return go_methods_async(name, vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ':h'), cb)
  end
  cb(ts_methods(name, bufnr, ft))
end

-- Declaration kinds that can own methods.
local METHOD_KINDS = { struct = true, class = true, enum = true, trait = true, interface = true }

local pending   -- { client, id } of the references request still in flight

-- force=true bypasses the auto/size gates (on-demand via <leader>lu).
local function do_show(force)
  local bufnr = vim.api.nvim_get_current_buf()
  local clients = vim.lsp.get_clients { bufnr = bufnr, method = 'textDocument/references' }
  if vim.tbl_isempty(clients) then return end
  -- A new evaluation supersedes the previous one: its answer would be thrown
  -- away anyway, so tell the server to stop computing it.
  if pending then
    pcall(pending.client.cancel_request, pending.client, pending.id)
    pending = nil
  end
  -- Size gate: huge files make `references` expensive — skip the passive lens.
  if not force and vim.api.nvim_buf_line_count(bufnr) > M.config.max_lines then
    clear(bufnr)
    return
  end
  local kind = decl_kind()
  if not kind then
    clear(bufnr)
    return
  end
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  local params = vim.lsp.util.make_position_params(0, clients[1].offset_encoding)
  params.context = { includeDeclaration = false }

  -- The lens needs two answers that arrive independently: the references and,
  -- for a type that can own methods, their count (Go: package index;
  -- Rust/TS: treesitter in the current buffer). It is drawn once both are in.
  local result, methods
  local want_methods = METHOD_KINDS[kind] or false
  local draw
  if want_methods then
    methods_for_async(vim.fn.expand '<cword>', bufnr, function(list)
      methods, want_methods = #list, false
      if draw then draw() end
    end)
  end

  draw = function()
    if not result or want_methods then return end
    -- Курсор мог уйти, пока ждали ответ — рисуем только если всё ещё на той же строке.
    if vim.api.nvim_get_current_buf() ~= bufnr then return end
    if vim.api.nvim_win_get_cursor(0)[1] ~= lnum then return end

    clear(bufnr)
    local n = #result
    if n == 0 then return end
    local usages = n == 1 and '1 usage' or (n .. ' usages')
    local label  = kind .. ' · ' .. usages
    if methods and methods > 0 then
      label = label .. ' · ' .. methods .. (methods == 1 and ' method' or ' methods')
    end
    local indent = vim.api.nvim_buf_get_lines(bufnr, lnum - 1, lnum, false)[1]:match '^%s*' or ''
    vim.api.nvim_buf_set_extmark(bufnr, ns, lnum - 1, 0, {
      virt_lines_above = true,
      virt_lines = { { { indent .. '┊ ' .. label, 'CsRefLens' } } },
    })
  end

  -- One client only (the one the params were encoded for): buf_request would ask
  -- every server and let whichever answers last overwrite the count.
  local client = clients[1]
  local ok, id
  ok, id = client:request('textDocument/references', params, function(err, res)
    if pending and pending.id == id then pending = nil end
    if err or not res then return end
    result = res
    draw()
  end, bufnr)
  if ok and id then pending = { client = client, id = id } end
end

local function auto_show()
  if M.config.auto then do_show(false) end
end

-- Show the lens for the declaration under the cursor on demand (ignores gates).
function M.refresh() do_show(true) end

-- Toggle the passive (CursorHold) lens — useful in large workspaces.
function M.toggle_auto()
  M.config.auto = not M.config.auto
  vim.notify('Reference lens auto: ' .. (M.config.auto and 'on' or 'off'), vim.log.levels.INFO)
  if M.config.auto then do_show(false) else clear(vim.api.nvim_get_current_buf()) end
end

-- Native fuzzy picker over a list of quickfix-shaped items ({filename|bufnr,
-- lnum, col, text}), with a code preview. <CR> opens in the center window.
local function qf_picker(title, items)
  local picker  = require 'workspace.picker'
  local wrapped = {}
  for _, it in ipairs(items) do
    local path = it.filename or (it.bufnr and vim.api.nvim_buf_get_name(it.bufnr)) or ''
    wrapped[#wrapped + 1] = {
      text = string.format('%s:%d  %s', vim.fn.fnamemodify(path, ':.'), it.lnum or 1,
        vim.trim(it.text or '')),
      path = path, lnum = it.lnum, col = it.col,
    }
  end
  picker.open {
    title = title, items = wrapped, preview = picker.file_preview,
    on_select = function(w) picker.open_file(w.path, w.lnum, w.col) end,
  }
end

-- Список всех использований символа под курсором с превью кода. Enter — переход.
function M.open_references()
  vim.lsp.buf.references({ includeDeclaration = false }, {
    on_list = function(o)
      if not o.items or #o.items == 0 then
        vim.notify('No references', vim.log.levels.INFO); return
      end
      qf_picker(o.title or 'References', o.items)
    end,
  })
end

-- Pick a method of the type under the cursor and jump to it (with preview).
-- Go: scans the package; Rust/TS: scans the current buffer (impl/class body).
function M.struct_methods()
  local bufnr = vim.api.nvim_get_current_buf()
  local name = vim.fn.expand '<cword>'
  if name == '' then return end
  local list = methods_for(name, bufnr)
  if #list == 0 then
    vim.notify('No methods found for ' .. name, vim.log.levels.INFO)
    return
  end
  local title = name .. ' methods (' .. #list .. ')'
  qf_picker(title, list)
end

M._decl_kind    = decl_kind     -- test seam
M._go_methods   = go_methods    -- test seam
M._methods_for  = methods_for   -- test seam
M._go_methods_async = go_methods_async   -- test seam

function M.setup()
  reflens_hl()
  local grp = vim.api.nvim_create_augroup('cs_reflens', { clear = true })
  vim.api.nvim_create_autocmd('ColorScheme', { group = grp, callback = reflens_hl })
  vim.api.nvim_create_autocmd('User', { group = grp, pattern = 'CSThemeApplied', callback = reflens_hl })
  vim.api.nvim_create_autocmd('CursorHold', { group = grp, callback = auto_show })
  vim.api.nvim_create_autocmd('CursorMoved', {
    group = grp,
    callback = function() clear(vim.api.nvim_get_current_buf()) end,
  })

  -- A saved file is re-read on the next lookup even if its mtime did not move;
  -- every other directory keeps its index.
  vim.api.nvim_create_autocmd('BufWritePost', {
    group = grp,
    callback = function(a)
      local file = vim.fn.fnamemodify(a.match, ':p')
      local idx = _go_index[vim.fn.fnamemodify(file, ':h')]
      if idx and idx.parsed[file] then idx.parsed[file] = nil; idx.by_name = {} end
    end,
  })

  vim.keymap.set('n', '<leader>lu', M.refresh,
    { silent = true, desc = 'LSP: usages lens here' })
  vim.keymap.set('n', '<leader>lm', M.struct_methods,
    { silent = true, desc = 'LSP: struct methods (jump)' })
  vim.api.nvim_create_user_command('ReflensToggle', M.toggle_auto,
    { desc = 'Toggle reference-lens auto mode' })
end

return M
