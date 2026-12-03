-- nvim-cmp formatting with LSP kind icons.
local M = {}

local ICONS = {
  Text          = '󰉿', Method      = '󰆧', Function    = '󰊕',
  Constructor   = '',  Field       = '󰜢', Variable    = '󰀫',
  Class         = '󰠱', Interface   = '',  Module      = '',
  Property      = '󰜢', Unit        = '󰑭', Value       = '󰎠',
  Enum          = '',  Keyword     = '󰌋', Snippet     = '',
  Color         = '󰏘', File        = '󰈙', Reference   = '󰈇',
  Folder        = '󰉋', EnumMember  = '',  Constant    = '󰏿',
  Struct        = '󰙅', Event       = '',  Operator    = '󰆕',
  TypeParameter = '',
}

-- Kinds without a literal above reuse the SymbolKind glyphs from workspace.navic
-- (the single source for those); Snippet has no SymbolKind, so it gets its own.
local FROM_SYMBOL = {
  Constructor = 9, Interface = 11, Module = 2, Enum = 10,
  EnumMember = 22, Event = 24, TypeParameter = 26,
}
do
  local navic = require 'workspace.navic'
  for name, kind in pairs(FROM_SYMBOL) do ICONS[name] = vim.trim(navic.kind_icon(kind)) end
  ICONS.Snippet = vim.fn.nr2char(0xf0c4)
end

local function abbrev(str, max, ellipsis)
  if vim.fn.strchars(str) > max then
    return vim.fn.strcharpart(str, 0, max) .. ellipsis
  end
  return str
end

---Returns a nvim-cmp `formatting.format` function.
---@param opts {mode?:string, maxwidth?:integer, ellipsis_char?:string, before?:function}
function M.cmp_format(opts)
  opts = opts or {}
  local mode      = opts.mode or 'symbol'
  local maxwidth  = opts.maxwidth or 40
  local ellipsis  = opts.ellipsis_char or '…'

  return function(entry, item)
    if opts.before then item = opts.before(entry, item) end

    local icon = ICONS[item.kind] or ''
    if mode == 'symbol' then
      item.kind = icon
    elseif mode == 'symbol_text' then
      item.kind = icon .. ' ' .. (item.kind or '')
    elseif mode == 'text_symbol' then
      item.kind = (item.kind or '') .. ' ' .. icon
    end

    if item.abbr then item.abbr = abbrev(item.abbr, maxwidth, ellipsis) end
    if item.menu then item.menu = abbrev(item.menu, 20, ellipsis) end

    return item
  end
end

return M
