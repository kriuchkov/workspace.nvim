-- Native fuzzy picker: a prompt + results + preview trio of floats. Fuzzy
-- ranking uses Neovim's built-in matchfuzzypos (C, fast); async sources (grep,
-- file listing) run through vim.system. Replaces the common telescope pickers
-- and backs vim.ui.select. No plugin.
--
--   static source:  opts.items = { {text=, ...}, ... }   (or opts.load(cb))
--   dynamic source: opts.dynamic = function(query, cb) -> cancel   (per keystroke)
--                   cb(items, { message = 'shown when empty', more = true })
--   preview:        opts.preview = function(item) -> { lines=, ft=, lnum= }
--   accept:         opts.on_select(item)      cancel: opts.on_cancel()
local M = {}

local api, fn = vim.api, vim.fn
local uv = vim.uv or vim.loop

local P = nil                      -- the one live picker's state
local MAX_ROWS = 500               -- rows rendered; the selection never leaves them

local CHUNK = 5000                 -- candidates ranked per event-loop turn

-- Fuzzy ranking stays on the Vim side: the candidates live in g:cs_picker_items
-- (converted once per picker instead of once per keystroke, as a list of chunks)
-- and only the rows that can be shown come back: per chunk the match count and,
-- for its best `max` matches, { index into P.items, positions, score }.
-- Big lists are ranked one chunk per loop turn and merged by (score, index) —
-- the order matchfuzzypos() itself sorts by — so the result is the same as one
-- call over everything, without one long block per keystroke.
api.nvim_exec2([==[
function! CSPickerChunk(c, q, max) abort
  let l:r = matchfuzzypos(g:cs_picker_items[a:c], a:q, {'key': 'text'})
  return [len(l:r[0]), map(l:r[0][: a:max - 1], 'v:val.i'), l:r[1][: a:max - 1], l:r[2][: a:max - 1]]
endfunction
]==], {})
local NS = api.nvim_create_namespace 'cs_picker'

-- ── Windows ───────────────────────────────────────────────────────────────────

local function scratch()
  local b = api.nvim_create_buf(false, true)
  vim.bo[b].bufhidden = 'wipe'
  return b
end

-- Prompt (top), results (bottom) and preview (right) share one frame: the
-- prompt's tee'd bottom border is the divider under it, the results box omits
-- its own top edge, and the preview has no left edge — the list's right edge
-- is the divider, joined to the outer frame with ┬ / ┴.
local B_PROMPT    = { '╭', '─', '╮', '│', '┤', '─', '├', '│' }
local B_RESULTS   = { '', '', '', '│', '╯', '─', '╰', '│' }
local B_PROMPT_P  = { '╭', '─', '┬', '│', '┤', '─', '├', '│' }
local B_RESULTS_P = { '', '', '', '│', '┴', '─', '╰', '│' }
local B_PREVIEW   = { '', '─', '╮', '│', '╯', '─', '', '' }
local BORDER_HL = 'FloatBorder:CSPickerBorder,FloatTitle:CSPickerTitle'
local HINT_HL   = { key = 'CSPickerKey', action = 'CSPickerAction', edge = 'CSPickerBorder' }

local function footer(hints)
  if type(hints) == 'string' then return { { hints, 'CSPickerBorder' } } end
  return require('workspace.ui').hint_chunks(hints, HINT_HL)
end

local PNS = api.nvim_create_namespace 'cs_picker_prompt'

local function open_windows(has_preview)
  local W   = math.floor(vim.o.columns * 0.82)
  local H   = math.floor(vim.o.lines * 0.78)
  local row = math.floor((vim.o.lines - H) / 2)
  local col = math.floor((vim.o.columns - W) / 2)

  local list_w = has_preview and math.floor(W * 0.42) or W
  local prev_w = W - list_w - 1

  local function mk(buf, cfg, border, wh)
    cfg.style, cfg.relative, cfg.zindex, cfg.noautocmd, cfg.border = 'minimal', 'editor', 100, true, border
    local w = api.nvim_open_win(buf, false, cfg)
    vim.wo[w].fillchars   = 'eob: '
    vim.wo[w].winhighlight = wh
    return w
  end

  P.prompt_win = mk(P.prompt_buf,
    { row = row, col = col, width = list_w, height = 1, title = ' ' .. P.title .. ' ', title_pos = 'left' },
    has_preview and B_PROMPT_P or B_PROMPT, 'Normal:CSPickerPrompt,' .. BORDER_HL)
  P.list_win = mk(P.list_buf,
    -- row + 3: below the prompt's bottom border, which would cover the first result.
    { row = row + 3, col = col, width = list_w, height = math.max(1, H - 2),
      footer = footer(P.hints), footer_pos = 'left' },
    has_preview and B_RESULTS_P or B_RESULTS,
    'Normal:CSPickerList,CursorLine:CSPickerSel,' .. BORDER_HL .. ',FloatFooter:CSPickerBorder')
  vim.wo[P.list_win].cursorline = true

  if has_preview then
    -- No left edge: its first column is right after the list's right edge.
    P.prev_win = mk(P.prev_buf,
      { row = row, col = col + list_w + 2, width = prev_w, height = H,
        title = { { ' Preview ', 'CSPickerPrevTitle' } }, title_pos = 'left' },
      B_PREVIEW, 'Normal:CSPickerPrev,FloatBorder:CSPickerPrevBorder')
    vim.wo[P.prev_win].wrap = false
  end
end

-- keep_insert: the caller opens another picker right away, so Insert mode stays.
local function close(keep_insert)
  local p = P
  if not p then return end
  P = nil                    -- first, so a re-entrant WinClosed callback no-ops
  vim.g.cs_picker_items = nil
  if p.timer then pcall(function() p.timer:stop(); p.timer:close() end) end
  if p.prev_timer then pcall(function() p.prev_timer:stop(); p.prev_timer:close() end) end
  if p.cancel then pcall(p.cancel) end
  for _, w in ipairs { p.prompt_win, p.list_win, p.prev_win } do
    if w and api.nvim_win_is_valid(w) then pcall(api.nvim_win_close, w, true) end
  end
  if keep_insert or api.nvim_get_mode().mode:sub(1, 1) ~= 'i' then return end
  -- Leaving Insert mode moves the cursor one column left in the window that regains
  -- focus. Put it back the moment the mode has really ended (InsertLeave fires
  -- after that shift, and before any scheduled on_select / on_cancel callback).
  local w, cur, buf = p.origin_win, p.origin_cur, p.origin_buf
  if w and cur then
    api.nvim_create_autocmd('InsertLeave', {
      once = true,
      callback = function()
        if api.nvim_win_is_valid(w) and api.nvim_win_get_buf(w) == buf then
          pcall(api.nvim_win_set_cursor, w, cur)
        end
      end,
    })
  end
  vim.cmd 'stopinsert'
end

-- ── Rendering ─────────────────────────────────────────────────────────────────

-- The picker name + live match count live in the prompt's top border.
local function set_title()
  if not (P and P.prompt_win and api.nvim_win_is_valid(P.prompt_win)) then return end
  local n = P.total or #P.matches
  local shown = n == 0 and 0 or math.min(P.sel, n)
  pcall(api.nvim_win_set_config, P.prompt_win, { title = {
    { ' ' .. P.title, 'CSPickerTitle' },
    { string.format(' · %d/%d%s ', shown, n, P.more and '+' or ''), 'CSPickerCount' },
  }, title_pos = 'left' })
end

-- Icon + match highlights for rows up to `upto`. Done on demand, for the rows
-- that have come into view so far, instead of for all MAX_ROWS on every keystroke.
local function highlight_rows(upto)
  upto = math.min(upto, #P.matches, MAX_ROWS)
  for i = (P.hl_rows or 0) + 1, upto do
    local it = P.matches[i]
    -- Match positions from matchfuzzypos index into it.text; shift past the icon.
    local off = it.icon and (#it.icon + 1) or 0
    if it.icon and it.icon_hl then
      pcall(api.nvim_buf_add_highlight, P.list_buf, NS, it.icon_hl, i - 1, 0, #it.icon)
    end
    if it.pos then
      -- matchfuzzypos reports character indices; highlights need byte columns.
      local wide = it.text:find('[\128-\255]') ~= nil
      for _, cpos in ipairs(it.pos) do
        local s, e = cpos, cpos + 1
        if wide then s, e = fn.byteidx(it.text, cpos), fn.byteidx(it.text, cpos + 1) end
        pcall(api.nvim_buf_add_highlight, P.list_buf, NS, 'CSPickerMatch', i - 1, s + off, e + off)
      end
    end
  end
  if upto > (P.hl_rows or 0) then P.hl_rows = upto end
end

-- Last row that can be on screen while row `sel` is.
local function view_bottom(sel)
  local ok, h = pcall(api.nvim_win_get_height, P.list_win)
  return sel + (ok and h or MAX_ROWS)
end

local function render()
  if not P then return end
  local empty = #P.matches == 0
  local lines = {}
  if empty then
    local hint = P.message or ((P.dynamic and P.query == '') and 'Type to search…' or 'No matches')
    lines = { '   ' .. hint }
  else
    for i, it in ipairs(P.matches) do
      if i > MAX_ROWS then break end
      lines[i] = (it.icon and (it.icon .. ' ') or '') .. it.text
    end
  end
  vim.bo[P.list_buf].modifiable = true
  api.nvim_buf_set_lines(P.list_buf, 0, -1, false, lines)
  vim.bo[P.list_buf].modifiable = false

  api.nvim_buf_clear_namespace(P.list_buf, NS, 0, -1)
  P.hl_rows = 0
  if empty then
    pcall(api.nvim_buf_add_highlight, P.list_buf, NS, 'CSPickerHint', 0, 0, -1)
  end

  if api.nvim_win_is_valid(P.list_win) then
    -- No full-width selection bar on an empty list.
    vim.wo[P.list_win].cursorline = not empty
    P.sel = math.min(math.max(P.sel or 1, 1), math.max(math.min(#P.matches, MAX_ROWS), 1))
    pcall(api.nvim_win_set_cursor, P.list_win, { P.sel, 0 })
  end
  if not empty then highlight_rows(view_bottom(P.sel)) end
  set_title()
  M._schedule_preview()
end

function M._schedule_preview()
  if not (P and P.prev_win) then return end
  if not P.prev_timer then P.prev_timer = uv.new_timer() end
  P.prev_timer:stop()
  P.prev_timer:start(50, 0, vim.schedule_wrap(function()
    if not (P and P.prev_win and api.nvim_win_is_valid(P.prev_win)) then return end
    local it = P.matches[P.sel]
    local pv = (it and P.preview) and P.preview(it) or { lines = {} }
    vim.bo[P.prev_buf].modifiable = true
    api.nvim_buf_set_lines(P.prev_buf, 0, -1, false, pv.lines or {})
    vim.bo[P.prev_buf].modifiable = false
    api.nvim_buf_clear_namespace(P.prev_buf, NS, 0, -1)
    pcall(function() vim.bo[P.prev_buf].filetype = pv.ft or '' end)
    local ttl = (it and it.path) and (' ' .. fn.fnamemodify(it.path, ':t') .. ' ') or ' Preview '
    pcall(api.nvim_win_set_config, P.prev_win, { title = { { ttl, 'CSPickerPrevTitle' } }, title_pos = 'left' })
    if pv.lnum and pv.lnum > 0 then
      local n = api.nvim_buf_line_count(P.prev_buf)
      local l = math.min(pv.lnum, n)
      pcall(api.nvim_win_set_cursor, P.prev_win, { l, 0 })
      api.nvim_win_call(P.prev_win, function() vim.cmd 'normal! zz' end)
      pcall(api.nvim_buf_add_highlight, P.prev_buf, NS, 'CSPickerPrevLine', l - 1, 0, -1)
    end
  end))
end

-- ── Filtering ─────────────────────────────────────────────────────────────────

local function refilter_static()
  local q = P.query
  P.rank = (P.rank or 0) + 1   -- a newer query abandons a ranking still in flight
  if q == '' then
    for _, it in ipairs(P.items) do it.pos = nil end   -- clear stale match highlights
    P.matches, P.total = P.items, nil
    P.sel = 1
    render()
    return
  end

  local self, rank = P, P.rank
  local found, total, chunk = {}, 0, 0   -- found: { index, score, positions }
  local function step()
    if P ~= self or P.rank ~= rank then return end
    local ok, ret = pcall(fn.CSPickerChunk, chunk, q, MAX_ROWS)
    chunk = chunk + 1
    if ok and ret and ret[2] then
      total = total + ret[1]
      for k, idx in ipairs(ret[2]) do found[#found + 1] = { idx, ret[4][k], ret[3][k] } end
    end
    if chunk < (P.chunks or 1) then
      -- Through a timer, not vim.schedule: the loop must get a turn in between.
      if not P.timer then P.timer = uv.new_timer() end
      P.timer:start(1, 0, vim.schedule_wrap(step))
      return
    end
    if chunk > 1 then
      table.sort(found, function(a, b)
        if a[2] ~= b[2] then return a[2] > b[2] end
        return a[1] < b[1]
      end)
    end
    local matches = {}
    for k = 1, math.min(#found, MAX_ROWS) do
      local it = P.items[found[k][1]]
      it.pos = found[k][3]
      matches[k] = it
    end
    P.matches, P.total = matches, total
    P.sel = 1
    render()
  end
  step()
end

local function run_dynamic()
  local self = P                     -- identity: a result from a closed picker must not land in its successor
  local q = P.query
  if P.cancel then pcall(P.cancel); P.cancel = nil end
  -- A cancelled job still reports whatever it had printed, so identity alone is
  -- not enough: only the most recent query may land.
  P.gen = (P.gen or 0) + 1
  local gen = P.gen
  P.cancel = P.dynamic(q, vim.schedule_wrap(function(items, info)
    if P ~= self or P.gen ~= gen then return end
    P.matches, P.total = items or {}, nil
    P.message = info and info.message or nil
    P.more    = info and info.more or false
    P.sel = 1
    render()
  end))
end

local function on_query_change()
  if not P then return end
  local first = api.nvim_buf_get_lines(P.prompt_buf, 0, 1, false)[1] or ''
  P.query = first
  if P.dynamic then
    if not P.timer then P.timer = uv.new_timer() end
    P.timer:stop()
    P.timer:start(120, 0, vim.schedule_wrap(function()
      if P then run_dynamic() end
    end))
  elseif #P.items > CHUNK then
    -- Debounce fuzzy ranking over very large lists so fast typing doesn't
    -- re-rank on every keystroke; small lists stay instant.
    if not P.timer then P.timer = uv.new_timer() end
    P.timer:stop()
    P.timer:start(60, 0, vim.schedule_wrap(function()
      if P then refilter_static() end
    end))
  else
    refilter_static()
  end
end

-- ── Actions ───────────────────────────────────────────────────────────────────

local function move(delta)
  if not P or #P.matches == 0 then return end
  local n = math.min(#P.matches, MAX_ROWS)
  P.sel = ((P.sel - 1 + delta) % n) + 1   -- wrap around top/bottom
  pcall(api.nvim_win_set_cursor, P.list_win, { P.sel, 0 })
  highlight_rows(view_bottom(P.sel))
  set_title()
  M._schedule_preview()
end

local function cancel()
  local cb = P and P.on_cancel
  close()
  if cb then vim.schedule(cb) end
end

local function accept()
  local it = P and P.matches[P.sel]
  if not it then return cancel() end   -- <CR> on empty results = cancel
  local cb = P.on_select
  close()
  if cb then vim.schedule(function() cb(it) end) end
end

local function scroll_preview(delta)
  if P and P.prev_win and api.nvim_win_is_valid(P.prev_win) then
    api.nvim_win_call(P.prev_win, function()
      -- Scroll the view (CTRL-E / CTRL-Y), not the cursor: with 'scrolloff' a cursor
      -- move shows nothing until it gets near the window edge.
      pcall(vim.cmd, ('normal! %d%s'):format(math.abs(delta), delta > 0 and '\5' or '\25'))
    end)
  end
end

-- ── Open ──────────────────────────────────────────────────────────────────────

local function wrap_items(list)
  local out = {}
  for i, it in ipairs(list) do
    out[i] = type(it) == 'table' and it or { text = tostring(it) }
  end
  return out
end

-- Install the static candidates, and their text on the Vim side for CSPickerChunk.
local function set_items(list)
  P.items = wrap_items(list)
  local chunks = {}
  for i, it in ipairs(P.items) do
    local c = math.floor((i - 1) / CHUNK) + 1
    chunks[c] = chunks[c] or {}
    chunks[c][#chunks[c] + 1] = { text = it.text, i = i }
  end
  P.chunks = #chunks
  vim.g.cs_picker_items = chunks
end

function M.open(opts)
  -- A picker replaced before it resolved still owes its caller an answer
  -- (vim.ui.select must always get on_choice).
  local superseded = P and P.on_cancel
  close(true)
  if superseded then vim.schedule(superseded) end
  local origin = api.nvim_get_current_win()
  P = {
    origin_win = origin, origin_buf = api.nvim_win_get_buf(origin),
    origin_cur = api.nvim_win_get_cursor(origin),
    query = '', sel = 1, matches = {}, items = {}, title = opts.title or 'Pick',
    hints = opts.hints or (opts.preview
      and { { '<CR>', 'open' }, { '<C-n>/<C-p>', 'move' }, { '<C-f>/<C-b>', 'preview' }, { '<Esc>', 'close' } }
      or  { { '<CR>', 'open' }, { '<C-n>/<C-p>', 'move' }, { '<Esc>', 'close' } }),
    preview = opts.preview, on_select = opts.on_select, on_cancel = opts.on_cancel,
    dynamic = opts.dynamic,
    prompt_buf = scratch(), list_buf = scratch(),
  }
  local has_preview = opts.preview ~= nil
  if has_preview then P.prev_buf = scratch() end
  vim.bo[P.list_buf].modifiable = false

  open_windows(has_preview)

  local o = { buffer = P.prompt_buf, nowait = true, silent = true }
  local map = vim.keymap.set
  map({ 'i', 'n' }, '<CR>',   accept, o)
  map({ 'i', 'n' }, '<Esc>',  cancel, o)
  map({ 'i', 'n' }, '<C-c>',  cancel, o)
  map({ 'i', 'n' }, '<Down>', function() move(1)  end, o)
  map({ 'i', 'n' }, '<Up>',   function() move(-1) end, o)
  map({ 'i', 'n' }, '<C-n>',  function() move(1)  end, o)
  map({ 'i', 'n' }, '<C-p>',  function() move(-1) end, o)
  map({ 'i', 'n' }, '<C-j>',  function() move(1)  end, o)
  map({ 'i', 'n' }, '<C-k>',  function() move(-1) end, o)
  map({ 'i', 'n' }, '<C-f>',  function() scroll_preview(10)  end, o)
  map({ 'i', 'n' }, '<C-b>',  function() scroll_preview(-10) end, o)

  -- Mouse: a click on a result row selects it (double-click opens it); a click
  -- outside the picker dismisses it instead of leaving the floats behind.
  local function click(open)
    if not P then return end
    local m = fn.getmousepos()
    if m.winid == P.list_win then
      if m.line >= 1 and m.line <= math.min(#P.matches, MAX_ROWS) then
        move(m.line - P.sel)
        if open then accept() end
      end
    elseif m.winid ~= P.prompt_win and m.winid ~= P.prev_win then
      cancel()
    end
  end
  map({ 'i', 'n' }, '<LeftMouse>',   function() click(false) end, o)
  map({ 'i', 'n' }, '<2-LeftMouse>', function() click(true)  end, o)
  map({ 'i', 'n' }, '<LeftDrag>',    '<Nop>', o)
  map({ 'i', 'n' }, '<LeftRelease>', '<Nop>', o)

  -- Extra per-key actions: run fn(item) after closing the picker.
  for key, fn2 in pairs(opts.actions or {}) do
    map({ 'i', 'n' }, key, function()
      local it = P and P.matches[P.sel]
      close()
      if it then vim.schedule(function() fn2(it) end) end
    end, o)
  end

  api.nvim_create_autocmd({ 'TextChangedI', 'TextChanged' }, {
    buffer = P.prompt_buf, callback = on_query_change,
  })
  -- Closing the prompt window (click away, :q) tears the whole picker down.
  api.nvim_create_autocmd('WinClosed', {
    pattern = tostring(P.prompt_win), once = true,
    callback = function() if P then cancel() end end,
  })
  -- Focus left the prompt some other way (<C-w> commands, another window grabbing
  -- focus): without this the floats stay up with Insert mode live in the user's file.
  local self = P
  -- Rows are highlighted as they come into view; the wheel scrolls the list
  -- without going through move().
  api.nvim_create_autocmd('WinScrolled', {
    group = api.nvim_create_augroup('cs_picker', { clear = true }),
    pattern = tostring(P.list_win),
    callback = function()
      if P == self and api.nvim_win_is_valid(P.list_win) then
        highlight_rows(fn.line('w$', P.list_win))
      end
    end,
  })
  api.nvim_create_autocmd('WinLeave', {
    buffer = P.prompt_buf,
    callback = function()
      vim.schedule(function()
        if P == self and api.nvim_get_current_win() ~= P.prompt_win then cancel() end
      end)
    end,
  })

  api.nvim_set_current_win(P.prompt_win)
  vim.cmd 'startinsert'

  if opts.default_text and opts.default_text ~= '' then
    api.nvim_buf_set_lines(P.prompt_buf, 0, 1, false, { opts.default_text })
    api.nvim_win_set_cursor(P.prompt_win, { 1, #opts.default_text })
  end

  -- Prompt indicator (inline virt text, so it isn't part of the query).
  -- right_gravity=false: otherwise text typed at column 0 pushes the mark along
  -- and the icon ends up after the query.
  pcall(api.nvim_buf_set_extmark, P.prompt_buf, PNS, 0, 0,
    { virt_text = { { '❯ ', 'CSPickerPromptIcon' } }, virt_text_pos = 'inline', right_gravity = false })

  if opts.items then
    set_items(opts.items)
    refilter_static()
  elseif opts.load then
    local self = P                   -- identity: guard against a late load landing in a later picker
    opts.load(vim.schedule_wrap(function(list)
      if P ~= self then return end
      set_items(list)
      refilter_static()
    end))
  elseif opts.dynamic then
    on_query_change()
  end
end

-- ── Previews / open helpers ───────────────────────────────────────────────────

local function editor_win()
  local ok, shell = pcall(require, 'workspace.shell')
  if ok and shell.center then return shell.center() end
  return api.nvim_get_current_win()
end

local function edit_file(path, lnum, col)
  if not path then return end
  api.nvim_set_current_win(editor_win())
  vim.cmd('edit ' .. fn.fnameescape(path))
  if lnum then
    pcall(api.nvim_win_set_cursor, 0, { lnum, math.max((col or 1) - 1, 0) })
    vim.cmd 'normal! zz'
  end
end

local PREVIEW_LINES = 500

local function preview_file(item)
  local path = item.path
  if not path or fn.filereadable(path) == 0 then return { lines = { '— no preview —' } } end
  -- Show a window of PREVIEW_LINES around the hit, so a match deep in the file is
  -- actually in the preview (and highlighted on its own line, not on the last one read).
  local lnum, want = item.lnum, PREVIEW_LINES
  if lnum and lnum > PREVIEW_LINES / 2 then want = lnum + PREVIEW_LINES / 2 end
  local ok, lines = pcall(fn.readfile, path, '', want)
  if not ok then return { lines = { '— unreadable —' } } end
  -- readfile() turns NUL into a newline, which nvim_buf_set_lines rejects.
  for _, l in ipairs(lines) do
    if l:find('\n', 1, true) then return { lines = { '— binary file —' } } end
  end
  local first = 1
  if #lines > PREVIEW_LINES then
    first = #lines - PREVIEW_LINES + 1
    lines = vim.list_slice(lines, first)
  end
  return { lines = lines, ft = vim.filetype.match { filename = path } or '',
    lnum = lnum and (lnum - first + 1) }
end

-- ── Built-in pickers ──────────────────────────────────────────────────────────

-- File-type glyph via mini.icons (nil if unavailable), for the file pickers.
local mini_icons
local function file_icon(path)
  if mini_icons == nil then
    local ok, m = pcall(require, 'mini.icons')
    mini_icons = ok and m or false
  end
  if not mini_icons then return nil, nil end
  local ok, ic, hl = pcall(mini_icons.get, 'file', fn.fnamemodify(path, ':t'))
  if ok then return ic, hl end
  return nil, nil
end

local function file_cmd()
  if fn.executable 'rg' == 1 then
    return { 'rg', '--files', '--hidden', '--glob', '!.git' }
  elseif fn.executable 'fd' == 1 then
    return { 'fd', '--type', 'f', '--hidden', '--exclude', '.git' }
  end
  return nil
end

function M.files(opts)
  opts = opts or {}
  local cwd = opts.cwd or fn.getcwd()
  local cmd = file_cmd()
  M.open {
    title = opts.title or ('Files · ' .. fn.fnamemodify(cwd, ':t')),
    preview = preview_file,
    on_select = function(it) edit_file(it.path) end,
    load = function(cb)
      if not cmd then
        local list = fn.globpath(cwd, '**/*', false, true)
        local items = {}
        for _, p in ipairs(list) do
          if fn.isdirectory(p) == 0 then items[#items + 1] = { text = fn.fnamemodify(p, ':.'), path = p } end
        end
        cb(items); return
      end
      local obj = vim.system(cmd, { text = true, cwd = cwd }, function(res)
        local items = {}
        for line in (res.stdout or ''):gmatch '[^\n]+' do
          local ic, hl = file_icon(line)
          items[#items + 1] = { text = line, path = cwd .. '/' .. line, icon = ic, icon_hl = hl }
        end
        cb(items)
      end)
      -- close() cancels this so a slow listing can't outlive the picker.
      if P then P.cancel = function() pcall(function() obj:kill(9) end) end end
    end,
  }
end

local GREP_CAP = 2000   -- hits kept; a one-letter query would otherwise buffer the whole tree

function M.grep(opts)
  opts = opts or {}
  if fn.executable 'rg' == 0 then
    vim.notify('Live grep needs ripgrep (rg) on PATH', vim.log.levels.WARN)
    return
  end
  local cwd = opts.cwd or fn.getcwd()
  M.open {
    title = opts.title or 'Live Grep',
    default_text = opts.default_text,
    preview = preview_file,
    on_select = function(it) edit_file(it.path, it.lnum, it.col) end,
    dynamic = function(query, cb)
      if query == '' then cb {}; return function() end end
      local cmd = { 'rg', '--vimgrep', '--smart-case', '--color=never',
        '--max-columns=300', '--max-columns-preview' }
      vim.list_extend(cmd, opts.rg_args or {})
      cmd[#cmd + 1] = '--'; cmd[#cmd + 1] = query
      local chunks, hits, capped, obj = {}, 0, false, nil
      obj = vim.system(cmd, {
        text = true, cwd = cwd,
        stdout = function(_, data)
          if not data or capped then return end
          chunks[#chunks + 1] = data
          hits = hits + select(2, data:gsub('\n', ''))
          if hits >= GREP_CAP then capped = true; pcall(function() obj:kill(15) end) end
        end,
      }, function(res)
        local out = table.concat(chunks)
        if capped then out = out:match '^(.*)\n' or '' end   -- the last line may be cut short
        local items = {}
        for line in out:gmatch '[^\n]+' do
          if #items >= GREP_CAP then break end
          local f, l, c, t = line:match '^(.-):(%d+):(%d+):(.*)$'
          if f then
            local ic, hl = file_icon(f)
            items[#items + 1] = {
              text = string.format('%s:%s: %s', f, l, t),
              path = cwd .. '/' .. f, lnum = tonumber(l), col = tonumber(c),
              icon = ic, icon_hl = hl,
            }
          end
        end
        local info
        if capped then
          info = { more = true }
        elseif #items == 0 and (res.code or 0) > 1 then
          -- rg exits 2 on a bad regex or glob; its last stderr line names the problem.
          local msg
          for l in (res.stderr or ''):gmatch '[^\n]+' do msg = l end
          info = { message = msg and vim.trim(msg):gsub('^rg: ', '') or 'ripgrep failed' }
        end
        cb(items, info)
      end)
      return function() pcall(function() obj:kill(9) end) end
    end,
  }
end

function M.buffers()
  local items = {}
  for _, b in ipairs(fn.getbufinfo { buflisted = 1 }) do
    if b.name ~= '' then
      local ic, hl = file_icon(b.name)
      items[#items + 1] = { text = fn.fnamemodify(b.name, ':~:.'), path = b.name,
        lnum = b.lnum > 0 and b.lnum or nil, icon = ic, icon_hl = hl }
    end
  end
  M.open { title = 'Buffers', items = items, preview = preview_file,
    on_select = function(it) edit_file(it.path, it.lnum) end }
end

function M.oldfiles()
  local items = {}
  for _, p in ipairs(vim.v.oldfiles or {}) do
    if fn.filereadable(p) == 1 then items[#items + 1] = { text = fn.fnamemodify(p, ':~:.'), path = p } end
  end
  M.open { title = 'Recent Files', items = items, preview = preview_file,
    on_select = function(it) edit_file(it.path) end }
end

function M.help()
  local items = {}
  for _, tag in ipairs(fn.getcompletion('', 'help')) do items[#items + 1] = { text = tag } end
  M.open { title = 'Help', items = items,
    on_select = function(it) vim.cmd('help ' .. it.text) end }
end

-- ── vim.ui.select backend ─────────────────────────────────────────────────────

function M.select(items, opts, on_choice)
  opts = opts or {}
  local fmt = opts.format_item or tostring
  local wrapped = {}
  for i, it in ipairs(items) do wrapped[i] = { text = fmt(it), idx = i } end
  M.open {
    title = opts.prompt or 'Select',
    items = wrapped,
    on_select = function(w) on_choice(items[w.idx], w.idx) end,
    on_cancel = function() on_choice(nil, nil) end,
  }
end

-- ── Highlights ────────────────────────────────────────────────────────────────

local function setup_highlights()
  local ok, theme = pcall(require, 'workspace.theme')
  if not ok then return end
  local c, hi = theme.colors(), api.nvim_set_hl
  hi(0, 'CSPickerPrompt',     { fg = c.fg,     bg = c.bg_dark })
  hi(0, 'CSPickerList',       { fg = c.fg,     bg = c.bg_dark })
  hi(0, 'CSPickerPrev',       { fg = c.fg,     bg = c.bg })
  hi(0, 'CSPickerSel',        { bg = c.bg_sel })
  hi(0, 'CSPickerMatch',      { fg = c.cyan,   bold = true })
  hi(0, 'CSPickerPrevLine',   { bg = c.bg_sel })
  hi(0, 'CSPickerBorder',     { fg = c.fg_faint, bg = c.bg_dark })
  hi(0, 'CSPickerTitle',      { fg = c.fg,     bg = c.bg_dark, bold = true })
  hi(0, 'CSPickerCount',      { fg = c.fg_dim, bg = c.bg_dark })
  hi(0, 'CSPickerKey',        { fg = c.fg_dim, bg = c.bg_dark })
  hi(0, 'CSPickerAction',     { fg = c.fg,     bg = c.bg_dark })
  -- One frame around all three windows: the preview's edge is the list's colour.
  hi(0, 'CSPickerPrevBorder', { fg = c.fg_faint, bg = c.bg_dark })
  hi(0, 'CSPickerPrevTitle',  { fg = c.fg, bg = c.bg_dark, bold = true })
  hi(0, 'CSPickerPromptIcon', { fg = c.green,  bg = c.bg_dark, bold = true })
  hi(0, 'CSPickerHint',       { fg = c.fg_dim, bg = c.bg_dark, italic = true })
end

function M.setup()
  setup_highlights()
  api.nvim_create_autocmd('User', { pattern = 'CSThemeApplied', callback = setup_highlights })
  vim.ui.select = M.select
end

-- Reusable helpers for callers porting their own pickers.
M.file_preview = preview_file
M.open_file    = edit_file

-- test seam
M._picker = function() return P end
M._move   = move
M._close  = function() close() end

return M
