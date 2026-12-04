-- Quick marks: per-workspace file bookmarks, jump instantly.
-- <leader>M = show panel | <leader>m1-5 = set mark | <leader>j1-5 = jump
local M = {}

local api = vim.api
local fn  = vim.fn
local ns  = api.nvim_create_namespace('cs_marks')

local store = {}  -- { [ws_name] = { [slot] = { path, line, col } } }

local function ws_key()
  local ok, ws = pcall(require, 'workspace.workspace')
  return ok and (ws._current or ws.current_name()) or 'global'
end

local function get_marks()
  local key = ws_key()
  if not store[key] then store[key] = {} end
  return store[key]
end

function M.set(slot)
  local path = api.nvim_buf_get_name(0)
  if path == '' or vim.bo.buftype ~= '' then
    vim.notify('Cannot mark this buffer', vim.log.levels.WARN)
    return
  end
  local cur = api.nvim_win_get_cursor(0)
  get_marks()[slot] = { path = path, line = cur[1], col = cur[2] }
  vim.notify(
    'Mark ' .. slot .. ' → ' .. fn.fnamemodify(path, ':~:.') .. ':' .. cur[1],
    vim.log.levels.INFO)
end

function M.jump(slot)
  local mark = get_marks()[slot]
  if not mark then
    vim.notify('Mark ' .. slot .. ' not set', vim.log.levels.WARN)
    return
  end
  if fn.filereadable(mark.path) == 1 then
    -- Always into the center window: from a side panel (winfixbuf) :edit would
    -- fail and the cursor move below would land in the panel instead.
    local ok_shell, shell = pcall(require, 'workspace.shell')
    if ok_shell then pcall(api.nvim_set_current_win, shell.center()) end
    local ok, err = pcall(vim.cmd, 'edit ' .. fn.fnameescape(mark.path))
    if not ok then
      vim.notify('Mark ' .. slot .. ': ' .. tostring(err), vim.log.levels.WARN)
      return
    end
    pcall(api.nvim_win_set_cursor, 0, { mark.line, mark.col })
  else
    vim.notify('File missing: ' .. mark.path, vim.log.levels.WARN)
  end
end

-- Persist marks in workspace save/load
function M.get_state()  return store end
function M.set_state(s) store = s or {} end

function M.show()
  local ui    = require('workspace.ui')
  local marks = get_marks()
  local d     = ui.doc()
  d:blank()
  local n = 0
  for slot = 1, 5 do
    local m = marks[slot]
    if m then
      n = n + 1
      local rel = fn.fnamemodify(m.path, ':~:.')
      d:line({ { '  ' }, { tostring(slot), 'CSUiAccent' }, { '  ' },
               { fn.fnamemodify(rel, ':t'), 'CSUiStrong' }, { ':' .. m.line, 'CSUiMuted' },
               { '  ' .. ui.truncate(fn.fnamemodify(rel, ':h'), 30), 'CSUiFaint' } }, slot)
    else
      d:line({ { '  ' }, { tostring(slot), 'CSUiFaint' }, { '  empty', 'CSUiFaint' } }, slot)
    end
  end
  d:blank()

  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].buftype    = 'nofile'
  vim.bo[buf].bufhidden  = 'wipe'
  d:paint(buf, ns)

  local win = ui.float(buf, {
    title = 'Marks', count = ws_key(), icon = ui.icon.bookmark,
    width = 58, height = #d.lines,
    hints = { { '1-5', 'jump' }, { 's1-5', 'set' }, { 'x1-5', 'clear' }, { 'q', 'close' } },
  })
  vim.wo[win].number = false
  ui.panel(buf, 'Marks', n .. '/5')
  ui.selection(win, buf, function(r) return d:item(r) ~= nil end)
  ui.focus(win, d:first_item())

  local o = { buffer = buf, nowait = true, silent = true }
  local close = function() pcall(api.nvim_win_close, win, true) end
  vim.keymap.set('n', 'q',     close, o)
  vim.keymap.set('n', '<Esc>', close, o)
  vim.keymap.set('n', '<CR>', function()
    local slot = d:item(api.nvim_win_get_cursor(win)[1])
    if slot and marks[slot] then close(); M.jump(slot) end
  end, o)

  for slot = 1, 5 do
    local s = slot
    vim.keymap.set('n', tostring(s), function() close(); M.jump(s) end, o)
    vim.keymap.set('n', 's' .. s, function()
      close()
      vim.schedule(function() M.set(s) end)
    end, o)
    vim.keymap.set('n', 'x' .. s, function()
      get_marks()[s] = nil
      close()
      M.show()
    end, o)
  end
end

function M.setup()
  local map = vim.keymap.set
  map('n', '<leader>M', M.show, { desc = 'Marks: show panel' })
  for slot = 1, 5 do
    local s = slot
    map('n', '<leader>m' .. s, function() M.set(s) end,  { desc = 'Mark: set '  .. s })
    map('n', '<leader>j' .. s, function() M.jump(s) end, { desc = 'Mark: jump ' .. s })
  end
end

return M
