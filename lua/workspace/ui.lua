-- The shared look of every custom panel and float, so they read as one tool:
--   * a frame: title (+ count) in the top border, key hints in the bottom one;
--   * hints as `key action` pairs, keys dim and actions bright, one notation;
--   * section headers as `NAME · count`, uppercase and muted;
--   * a ▌ bar on the selected row, over the cursorline;
--   * semantic colours (ok / warn / error / dirty / branch) from the palette;
--   * a panel name for the statusline instead of `[No Name]` and a filetype.
local M = {}

local api = vim.api
local fn  = vim.fn

M.glyph = {
  dirty  = '●', ahead = '↑', behind = '↓', ok = '✓', fail = '✗', warn = '◆',
  bar    = '▌', sep   = '·', open   = '▾', closed = '▸', active = '◆', dot = '•',
}

-- Title icons by codepoint (FontAwesome, in every Nerd Font; the source stays ASCII).
local function ic(cp) return fn.nr2char(cp) end
M.icon = {
  repos = ic(0xf1b3), git = ic(0xf126), diff = ic(0xf0ec), bell = ic(0xf0f3),
  bookmark = ic(0xf02e), tests = ic(0xf0c3), bug = ic(0xf188), check = ic(0xf046),
  search = ic(0xf002), file = ic(0xf15b), history = ic(0xf1da), home = ic(0xf015),
  tasks = ic(0xf0ae), info = ic(0xf05a),
}

-- ── Highlights ────────────────────────────────────────────────────────────────

local function apply_hl()
  local c  = require('workspace.theme').colors()
  local hi = function(name, opts) api.nvim_set_hl(0, name, opts) end
  -- Frame. The border is a step brighter than the default FloatBorder so a
  -- float stays distinct from the editor behind it.
  hi('CSUiFloat',      { fg = c.fg, bg = c.bg_float })
  hi('CSUiBorder',     { fg = c.fg_faint, bg = c.bg_float })
  hi('CSUiTitle',      { fg = c.fg, bg = c.bg_float, bold = true })
  hi('CSUiTitleIcon',  { fg = c.accent, bg = c.bg_float })
  hi('CSUiTitleCount', { fg = c.fg_dim, bg = c.bg_float })
  hi('CSUiTitleOk',    { fg = c.git_add_fg, bg = c.bg_float })
  hi('CSUiTitleErr',   { fg = c.error, bg = c.bg_float })
  hi('CSUiTitleWarn',  { fg = c.warn, bg = c.bg_float })
  hi('CSUiKey',        { fg = c.fg_dim, bg = c.bg_float })
  hi('CSUiAction',     { fg = c.fg, bg = c.bg_float })
  -- The same pairs in a winbar (sidebar panels sit on the editor background).
  hi('CSUiBarTitle',   { fg = c.fg, bg = c.bg, bold = true })
  hi('CSUiBarCount',   { fg = c.fg_dim, bg = c.bg })
  hi('CSUiBarKey',     { fg = c.fg_dim, bg = c.bg })
  hi('CSUiBarAction',  { fg = c.fg, bg = c.bg })
  -- Content.
  hi('CSUiSection',    { fg = c.fg_dim, bold = true })
  hi('CSUiCount',      { fg = c.fg_dim })
  hi('CSUiMuted',      { fg = c.fg_dim })
  hi('CSUiFaint',      { fg = c.fg_faint })
  hi('CSUiStrong',     { fg = c.fg, bold = true })
  hi('CSUiAccent',     { fg = c.accent, bold = true })
  hi('CSUiActive',     { fg = c.cyan, bold = true })
  hi('CSUiOk',         { fg = c.git_add_fg })
  hi('CSUiWarn',       { fg = c.warn })
  hi('CSUiErr',        { fg = c.error })
  hi('CSUiInfo',       { fg = c.info })
  hi('CSUiDirty',      { fg = c.git_change })
  hi('CSUiBranch',     { fg = c.green, italic = true })
  hi('CSUiCursorLine', { bg = c.bg_hl })
  hi('CSUiSelBar',     { fg = c.accent, bold = true })
end

M.apply_hl = apply_hl

-- ── Keys and hints ────────────────────────────────────────────────────────────

local KEYS = {
  ['<CR>'] = '↵', ['<Enter>'] = '↵', ['<Esc>'] = 'esc', ['<Tab>'] = 'tab',
  ['<S-Tab>'] = '⇧tab', ['<BS>'] = '⌫', ['<Space>'] = 'space', ['<leader>'] = '␣',
  ['<Up>'] = '↑', ['<Down>'] = '↓', ['<Left>'] = '←', ['<Right>'] = '→',
}

-- One notation for keys everywhere: <CR> → ↵, <Esc> → esc, <C-n> → ^n.
function M.key(k)
  return (k:gsub('<[^>]+>', function(t)
    if KEYS[t] then return KEYS[t] end
    local ctrl = t:match('^<[Cc]%-(.)>$')
    if ctrl then return '^' .. ctrl:lower() end
    return t
  end))
end

-- `hints` is a list of { key, action }. Chunks for a float's title/footer; `hl`
-- overrides the groups ({ key =, action =, edge = }) for a float of another colour.
function M.hint_chunks(hints, hl)
  local key, action, edge = 'CSUiKey', 'CSUiAction', 'CSUiBorder'
  if hl then key, action, edge = hl.key or key, hl.action or action, hl.edge or edge end
  local out = { { ' ', edge } }
  for i, h in ipairs(hints) do
    if i > 1 then out[#out + 1] = { '  ', action } end
    out[#out + 1] = { M.key(h[1]), key }
    out[#out + 1] = { ' ' .. h[2], action }
  end
  out[#out + 1] = { ' ', edge }
  return out
end

local function esc(s) return (tostring(s):gsub('%%', '%%%%')) end

-- The same hints as a statusline-format string (winbars).
function M.hint_line(hints)
  local out = {}
  for i, h in ipairs(hints) do
    out[#out + 1] = (i > 1 and '%#CSUiBarAction#  ' or '')
      .. '%#CSUiBarKey#' .. esc(M.key(h[1])) .. '%#CSUiBarAction# ' .. esc(h[2])
  end
  return table.concat(out)
end

-- A winbar for a panel in a split: `Title · count` on the left, hints on the right.
-- Without a title (a sidebar panel, named by the statusline) the hints start
-- on the left.
function M.winbar(title, count, hints)
  local s = ''
  if title then
    s = '%#CSUiBarTitle# ' .. esc(title)
    if count then s = s .. '%#CSUiBarCount# · ' .. esc(count) end
    if hints and #hints > 0 then s = s .. '%#CSUiBarAction#%=' end
  end
  if hints and #hints > 0 then s = s .. '%#CSUiBarAction# ' .. M.hint_line(hints) .. ' ' end
  return s
end

-- Puts a panel winbar on `win` and keeps workspace.winbar from replacing it.
function M.set_winbar(win, title, count, hints)
  if not (win and api.nvim_win_is_valid(win)) then return end
  vim.wo[win].winbar = M.winbar(title, count, hints)
  pcall(api.nvim_win_set_var, win, 'cs_winbar', true)
end

-- ── Frames ────────────────────────────────────────────────────────────────────

function M.title(text, count, icon)
  local t = { { ' ', 'CSUiBorder' } }
  if icon and icon ~= '' then t[#t + 1] = { icon .. ' ', 'CSUiTitleIcon' } end
  t[#t + 1] = { text, 'CSUiTitle' }
  if count ~= nil then t[#t + 1] = { ' · ' .. count, 'CSUiTitleCount' } end
  t[#t + 1] = { ' ', 'CSUiBorder' }
  return t
end

local WINHL = table.concat({
  'NormalFloat:CSUiFloat', 'FloatBorder:CSUiBorder', 'FloatTitle:CSUiTitle',
  'FloatFooter:CSUiBorder', 'CursorLine:CSUiCursorLine',
}, ',')

-- The shared window look; for floats made elsewhere (the picker's three windows).
function M.style(win, extra)
  if win and api.nvim_win_is_valid(win) then
    vim.wo[win].winhighlight = extra and (WINHL .. ',' .. extra) or WINHL
  end
end

-- The window config of a frame: centered unless row/col are given, sized to fit
-- the editor. opts: title, count, icon, hints, width, height, row, col, border,
-- zindex, focusable, noautocmd.
function M.frame(opts)
  local W = math.max(10, math.min(opts.width or 60, vim.o.columns - 4))
  local H = math.max(1, math.min(opts.height or 10, vim.o.lines - 4))
  local cfg = {
    relative = 'editor', style = 'minimal', border = opts.border or 'rounded',
    width = W, height = H,
    row = opts.row or math.max(0, math.floor((vim.o.lines - H) / 2) - 1),
    col = opts.col or math.floor((vim.o.columns - W) / 2),
    zindex = opts.zindex, focusable = opts.focusable, noautocmd = opts.noautocmd,
  }
  if opts.title then cfg.title, cfg.title_pos = M.title(opts.title, opts.count, opts.icon), 'left' end
  if opts.hints then cfg.footer, cfg.footer_pos = M.hint_chunks(opts.hints), 'left' end
  return cfg
end

-- Opens a frame for `buf` (focused unless opts.enter == false); returns the window.
function M.float(buf, opts)
  local win = api.nvim_open_win(buf, opts.enter ~= false, M.frame(opts))
  M.style(win)
  vim.wo[win].wrap = opts.wrap or false
  if opts.title and not vim.b[buf].cs_panel then M.panel(buf, opts.title) end
  return win
end

function M.set_title(win, title, count, icon)
  if win and api.nvim_win_is_valid(win) and api.nvim_win_get_config(win).relative ~= '' then
    pcall(api.nvim_win_set_config, win, { title = M.title(title, count, icon), title_pos = 'left' })
  end
end

-- `status` (optional) leads the footer, dimmed: "done · 3 turns · $0.02".
function M.set_hints(win, hints, status)
  if win and api.nvim_win_is_valid(win) and api.nvim_win_get_config(win).relative ~= '' then
    local chunks = M.hint_chunks(hints)
    if status and status ~= '' then table.insert(chunks, 2, { status .. '   ', 'CSUiTitleCount' }) end
    pcall(api.nvim_win_set_config, win, { footer = chunks, footer_pos = 'left' })
  end
end

-- ── Content ───────────────────────────────────────────────────────────────────

-- Cuts `s` to `width` display cells, ending in … when cut.
function M.truncate(s, width)
  if width <= 0 then return '' end
  if fn.strdisplaywidth(s) <= width then return s end
  local out = s
  while out ~= '' and fn.strdisplaywidth(out) > width - 1 do
    out = fn.strcharpart(out, 0, fn.strchars(out) - 1)
  end
  return out .. '…'
end

-- `s` padded (or cut) to exactly `width` cells; align 'right' pads on the left.
function M.pad(s, width, align)
  s = M.truncate(s or '', width)
  local gap = string.rep(' ', width - fn.strdisplaywidth(s))
  return align == 'right' and (gap .. s) or (s .. gap)
end

-- "3m", "5h", "2d", "4w", "8mo", "2y" since a unix time.
function M.ago(t)
  if not t or t <= 0 then return '' end
  local s = math.max(0, os.time() - t)
  if s < 60 then return 'now' end
  for _, u in ipairs { { 31536000, 'y' }, { 2592000, 'mo' }, { 604800, 'w' }, { 86400, 'd' },
                       { 3600, 'h' }, { 60, 'm' } } do
    if s >= u[1] then return math.floor(s / u[1]) .. u[2] end
  end
end

-- A document: lines built from highlighted chunks, with an item (whatever the
-- caller acts on) per row.
local Doc = {}
Doc.__index = Doc

function M.doc() return setmetatable({ lines = {}, hls = {}, items = {} }, Doc) end

-- chunks: a string, or a list of { text, hl? }. `item` is returned by :item(row).
function Doc:line(chunks, item)
  if type(chunks) == 'string' then chunks = { { chunks } } end
  local text, row = {}, #self.lines
  local col = 0
  for _, c in ipairs(chunks) do
    local s = c[1] or ''
    if c[2] and s ~= '' then self.hls[#self.hls + 1] = { row, col, col + #s, c[2] } end
    text[#text + 1] = s
    col = col + #s
  end
  self.lines[#self.lines + 1] = table.concat(text)
  if item ~= nil then self.items[#self.lines] = item end
  return self
end

function Doc:blank() return self:line('') end

-- `  NAME · count · extra`, the header of a group of rows.
function Doc:section(name, count, extra, item)
  local ch = { { '  ' }, { name:upper(), 'CSUiSection' } }
  if count ~= nil then ch[#ch + 1] = { ' · ' .. count, 'CSUiCount' } end
  if extra and extra ~= '' then ch[#ch + 1] = { ' · ' .. extra, 'CSUiCount' } end
  return self:line(ch, item)
end

-- A dimmed one-liner (an empty state, a note).
function Doc:note(text, hl) return self:line({ { '  ' }, { text, hl or 'CSUiMuted' } }) end

function Doc:item(row) return self.items[row] end

-- The first row that carries an item (where a panel's cursor should start).
function Doc:first_item()
  for i = 1, #self.lines do if self.items[i] ~= nil then return i end end
end

function Doc:paint(buf, ns)
  if not api.nvim_buf_is_valid(buf) then return end
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, self.lines)
  vim.bo[buf].modifiable = false
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, h in ipairs(self.hls) do
    local e = h[3] < 0 and #self.lines[h[1] + 1] or h[3]
    pcall(api.nvim_buf_set_extmark, buf, ns, h[1], h[2], { end_col = e, hl_group = h[4] })
  end
end

-- ── Selection ─────────────────────────────────────────────────────────────────

local SEL = api.nvim_create_namespace('cs_ui_selection')

-- A ▌ in the first column of the cursor line (or column `col()`), on top of the
-- cursorline. Rows are expected to have a blank cell there. `selectable(row)`
-- (optional) limits the bar to item rows. Returns a function that redraws it
-- (after a repaint).
function M.selection(win, buf, selectable, col)
  vim.wo[win].cursorline = true
  local function draw()
    if not api.nvim_buf_is_valid(buf) then return true end
    api.nvim_buf_clear_namespace(buf, SEL, 0, -1)
    if not api.nvim_win_is_valid(win) or api.nvim_win_get_buf(win) ~= buf then return end
    local row = api.nvim_win_get_cursor(win)[1]
    if selectable and not selectable(row) then return end
    pcall(api.nvim_buf_set_extmark, buf, SEL, row - 1, col and col() or 0, {
      virt_text = { { M.glyph.bar, 'CSUiSelBar' } }, virt_text_pos = 'overlay',
      hl_mode = 'combine', priority = 200,
    })
  end
  api.nvim_create_autocmd('CursorMoved', { buffer = buf, callback = draw })
  draw()
  return draw
end

-- Puts the cursor on `row` (or the doc's first item) if the window shows `buf`.
function M.focus(win, row)
  if row and win and api.nvim_win_is_valid(win) then
    pcall(api.nvim_win_set_cursor, win, { row, 0 })
  end
end

-- ── Statusline ────────────────────────────────────────────────────────────────

-- Names a panel buffer for the statusline: `name` bold, `detail` dimmed after it.
function M.panel(buf, name, detail)
  if buf and api.nvim_buf_is_valid(buf) then
    vim.b[buf].cs_panel = name
    vim.b[buf].cs_panel_detail = detail
  end
end

function M.setup()
  apply_hl()
  api.nvim_create_autocmd('User', {
    group = api.nvim_create_augroup('cs_ui', { clear = true }),
    pattern = 'CSThemeApplied', callback = apply_hl,
  })
end

return M
