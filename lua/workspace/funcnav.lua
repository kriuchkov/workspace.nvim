-- Jump between function/method declarations via treesitter.
-- ]f / [f (and aliases ]m / [m) move to the next/previous function or method.
local M = {}

-- Node types that count as a "function" per treesitter language.
local FUNC_NODES = {
  go     = { function_declaration = true, method_declaration = true },
  rust   = { function_item = true },
  lua    = { function_declaration = true },
  python = { function_definition = true },
  ts     = { function_declaration = true, method_definition = true,
             generator_function_declaration = true },
}

local FT = {
  go = 'go', rust = 'rust', lua = 'lua', python = 'python',
  typescript = 'ts', typescriptreact = 'ts',
  javascript = 'ts', javascriptreact = 'ts',
}

-- Collect start positions of function nodes (prefer the name's position).
local function collect(node, want, out)
  for child in node:iter_children() do
    if want[child:type()] then
      local nm = child:field('name')[1]
      local r, c = (nm or child):start()
      out[#out + 1] = { r, c }
    end
    collect(child, want, out)
  end
end

---Move the cursor to the next (dir>0) or previous (dir<0) function/method.
function M.goto_func(dir)
  local ok, parser = pcall(vim.treesitter.get_parser)
  if not ok or not parser then return end
  local want = FUNC_NODES[FT[vim.bo.filetype] or parser:lang()]
  if not want then return end
  local tree = parser:parse()[1]
  if not tree then return end

  local pos = {}
  collect(tree:root(), want, pos)
  if #pos == 0 then return end
  table.sort(pos, function(a, b)
    return a[1] < b[1] or (a[1] == b[1] and a[2] < b[2])
  end)

  local cur = vim.api.nvim_win_get_cursor(0)
  local cr, cc = cur[1] - 1, cur[2]
  local target
  if dir > 0 then
    for _, p in ipairs(pos) do
      if p[1] > cr or (p[1] == cr and p[2] > cc) then target = p; break end
    end
  else
    for i = #pos, 1, -1 do
      local p = pos[i]
      if p[1] < cr or (p[1] == cr and p[2] < cc) then target = p; break end
    end
  end
  if target then
    vim.cmd "normal! m'"
    vim.api.nvim_win_set_cursor(0, { target[1] + 1, target[2] })
    vim.cmd 'normal! zz'
  else
    vim.notify('No ' .. (dir > 0 and 'next' or 'previous') .. ' function', vim.log.levels.INFO)
  end
end

-- ── File symbols picker (functions & structures) ──────────────────────────────

-- LSP SymbolKinds we surface; covers Go (func/method/struct/interface/type),
-- Rust (fn/struct/enum/trait/impl) and TS (function/class/interface/type/enum).
local WANT_KIND = {
  [5] = true,  -- Class
  [6] = true,  -- Method
  [9] = true,  -- Constructor
  [10] = true, -- Enum
  [11] = true, -- Interface  (Go interface, Rust trait)
  [12] = true, -- Function
  [23] = true, -- Struct
}
local KIND_NAME = {
  [5] = 'class', [6] = 'method', [9] = 'ctor', [10] = 'enum',
  [11] = 'interface', [12] = 'func', [23] = 'struct',
}

-- Treesitter struct/type nodes for the LSP-less fallback.
local TYPE_NODES = {
  go   = { type_declaration = true },
  rust = { struct_item = true, enum_item = true, trait_item = true },
  ts   = { class_declaration = true, interface_declaration = true,
           type_alias_declaration = true, enum_declaration = true },
}

-- Jump inside the window/buffer the symbols were requested for; if that window
-- has moved on to another file, reopen the file rather than moving its cursor.
local function jump(s, buf, win)
  if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
    vim.api.nvim_set_current_win(win)
    vim.cmd "normal! m'"
    pcall(vim.api.nvim_win_set_cursor, win, { s.lnum, s.col })
    vim.cmd 'normal! zz'
  elseif s.path ~= '' then
    require('workspace.picker').open_file(s.path, s.lnum, s.col + 1)
  end
end

local function flatten_lsp(symbols, out)
  out = out or {}
  for _, s in ipairs(symbols or {}) do
    local r = s.range or (s.location and s.location.range)
    if r and WANT_KIND[s.kind or 0] then
      out[#out + 1] = { name = s.name, kind = s.kind,
                        lnum = r.start.line + 1, col = r.start.character }
    end
    if s.children then flatten_lsp(s.children, out) end
  end
  return out
end

local function show(syms, buf, win)
  if #syms == 0 then
    vim.notify('No functions or structures found', vim.log.levels.INFO); return
  end
  local navic = require 'workspace.navic'
  local fmt = function(s)
    return navic.kind_icon(s.kind) .. ' ' .. s.name
        .. '   ' .. (KIND_NAME[s.kind] or '') .. '  :' .. s.lnum
  end
  local picker = require 'workspace.picker'
  local fname  = vim.api.nvim_buf_get_name(buf)
  local items  = {}
  for _, s in ipairs(syms) do
    items[#items + 1] = { text = fmt(s), path = fname, lnum = s.lnum, col = s.col }
  end
  picker.open {
    title = 'Functions & structures',
    items = items,
    preview = picker.file_preview,
    on_select = function(it) jump(it, buf, win) end,
  }
end

local function pick_treesitter(buf, win)
  local ok, parser = pcall(vim.treesitter.get_parser, buf)
  if not ok or not parser then
    vim.notify('No LSP or treesitter for this file', vim.log.levels.WARN); return
  end
  local lang    = FT[vim.bo[buf].filetype] or parser:lang()
  local want_fn = FUNC_NODES[lang] or {}
  local want_ty = TYPE_NODES[lang] or {}
  local tree = parser:parse()[1]; if not tree then return end
  local syms = {}
  local function walk(node)
    for child in node:iter_children() do
      local t = child:type()
      if want_fn[t] or want_ty[t] then
        local nm   = child:field('name')[1]
        local r, c = (nm or child):start()
        local name = nm and vim.treesitter.get_node_text(nm, buf) or t
        syms[#syms + 1] = { name = name, kind = want_fn[t] and 12 or 23,
                            lnum = r + 1, col = c }
      end
      walk(child)
    end
  end
  walk(tree:root())
  table.sort(syms, function(a, b) return a.lnum < b.lnum end)
  show(syms, buf, win)
end

-- Pick a function/struct in the current file and jump to it. Uses LSP document
-- symbols (language-accurate), falling back to treesitter when no LSP attached.
function M.pick()
  -- Captured now: the reply is asynchronous and "current" may be something else by then.
  local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
  local clients = vim.tbl_filter(function(c)
    return c:supports_method('textDocument/documentSymbol')
  end, vim.lsp.get_clients({ bufnr = buf }))
  if #clients == 0 then pick_treesitter(buf, win); return end
  local params = { textDocument = vim.lsp.util.make_text_document_params(buf) }
  clients[1]:request('textDocument/documentSymbol', params, function(err, result)
    -- The user moved on while the server was answering: do not pop a picker
    -- over whatever they are doing now.
    if not vim.api.nvim_buf_is_valid(buf) or vim.api.nvim_get_current_buf() ~= buf then return end
    if err or not result then pick_treesitter(buf, win); return end
    show(flatten_lsp(result), buf, win)
  end, buf)
end

function M.setup()
  local map = vim.keymap.set
  local o = { silent = true }
  map('n', ']f', function() M.goto_func(1) end,  vim.tbl_extend('force', o, { desc = 'Next function/method' }))
  map('n', '[f', function() M.goto_func(-1) end, vim.tbl_extend('force', o, { desc = 'Prev function/method' }))
  map('n', ']m', function() M.goto_func(1) end,  o)   -- aliases
  map('n', '[m', function() M.goto_func(-1) end, o)
  map('n', '<leader>fs', M.pick, { silent = true, desc = 'File symbols (functions & structs)' })

  -- Clickable winbar button next to the filename opens the picker.
  _G.CSSymbolsPick = function() M.pick() end
end

return M
