-- Notifications center: captures vim.notify history, shows in a float.
-- INFO also pops a small auto-dismissing toast (top-right, never focused);
-- WARN/ERROR keep going to the message line.
local M = {}

local api = vim.api
local ns  = api.nvim_create_namespace('cs_notify')

local MAX     = 80
local history = {}  -- { msg, level, time, count }

-- Glyphs as codepoints so they survive tools that strip private-use characters.
local function ic(cp) return vim.fn.nr2char(cp) .. ' ' end
local LEVEL = {
  [vim.log.levels.ERROR] = { icon = ic(0xf057), hl = 'DiagnosticError' },
  [vim.log.levels.WARN]  = { icon = ic(0xf071), hl = 'DiagnosticWarn' },
  [vim.log.levels.INFO]  = { icon = ic(0xf05a), hl = 'DiagnosticInfo' },
  [vim.log.levels.DEBUG] = { icon = ic(0xf188), hl = 'Comment' },
}

-- ── Toasts ────────────────────────────────────────────────────────────────────

local TOAST_MAX, TOAST_MS, TOAST_W, TOAST_LINES = 3, 3000, 48, 4
local toasts = {}  -- oldest first: { win, msg, level, height, timer }

local function restack()
  local row = 1  -- below the tabline
  for _, t in ipairs(toasts) do
    if api.nvim_win_is_valid(t.win) then
      pcall(api.nvim_win_set_config, t.win,
        { relative = 'editor', anchor = 'NE', row = row, col = vim.o.columns - 1 })
      row = row + t.height + 2
    end
  end
end

local function dismiss(t)
  for i, x in ipairs(toasts) do
    if x == t then table.remove(toasts, i); break end
  end
  if t.timer then
    pcall(function() t.timer:stop(); t.timer:close() end)
    t.timer = nil
  end
  if api.nvim_win_is_valid(t.win) then pcall(api.nvim_win_close, t.win, true) end
  restack()
end

local function arm(t)
  if not t.timer then t.timer = vim.uv.new_timer() end
  t.timer:stop()
  t.timer:start(TOAST_MS, 0, vim.schedule_wrap(function() dismiss(t) end))
end

local function toast(msg, level)
  local last = toasts[#toasts]
  if last and last.msg == msg and last.level == level and api.nvim_win_is_valid(last.win) then
    arm(last)  -- same as the newest toast: keep that one up instead of stacking a copy
    return
  end

  local info = LEVEL[level] or LEVEL[vim.log.levels.INFO]
  local lines, width = {}, 0
  for i, part in ipairs(vim.split(msg, '\n', { plain = true })) do
    if i > TOAST_LINES then break end
    lines[i] = (i == 1 and (' ' .. info.icon) or '   ') .. part .. ' '
    width = math.max(width, vim.fn.strdisplaywidth(lines[i]))
  end
  width = math.max(1, math.min(width, TOAST_W, vim.o.columns - 4))

  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  api.nvim_buf_add_highlight(buf, ns, info.hl, 0, 0, #info.icon + 1)
  local win = api.nvim_open_win(buf, false, {
    relative = 'editor', anchor = 'NE', row = 1, col = vim.o.columns - 1,
    width = width, height = #lines, style = 'minimal', border = 'rounded',
    focusable = false, noautocmd = true, zindex = 250,
  })
  vim.wo[win].wrap = false
  vim.wo[win].winhighlight = 'FloatBorder:' .. info.hl

  local t = { win = win, msg = msg, level = level, height = #lines }
  toasts[#toasts + 1] = t
  while #toasts > TOAST_MAX do dismiss(toasts[1]) end
  restack()
  arm(t)
end

-- ── History panel ─────────────────────────────────────────────────────────────

local function build()
  local lines, hls = {}, {}
  local function add(line, hl)
    table.insert(lines, line)
    if hl then table.insert(hls, { #lines - 1, 0, -1, hl }) end
  end

  add('')
  add('  Notifications  (' .. #history .. ')', 'CSTreeDir')
  add('  ' .. string.rep('─', 54))

  if #history == 0 then
    add('')
    add('  (no notifications yet)')
  else
    for _, n in ipairs(history) do
      local info = LEVEL[n.level] or LEVEL[vim.log.levels.INFO]
      local parts = vim.split(tostring(n.msg), '\n', { plain = true })
      local times = n.count > 1 and ('  ×' .. n.count) or ''
      for i, part in ipairs(parts) do
        if i == 1 then
          add('  ' .. info.icon .. ' ' .. n.time .. '  ' .. part .. times, info.hl)
        else
          add('            ' .. part)
        end
      end
    end
  end

  add('')
  add('  d clear  ·  q close', 'CSInfo')
  return lines, hls
end

function M.open()
  local lines, hls = build()
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].buftype    = 'nofile'
  vim.bo[buf].bufhidden  = 'wipe'
  vim.bo[buf].filetype   = 'cs_notify'
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  for _, h in ipairs(hls) do
    api.nvim_buf_add_highlight(buf, ns, h[4], h[1], h[2], h[3])
  end

  local W = math.min(72, vim.o.columns - 4)
  local H = math.min(#lines, math.floor(vim.o.lines * 0.7))
  local win = api.nvim_open_win(buf, true, {
    relative  = 'editor', style = 'minimal', border = 'rounded',
    title = ' Notifications ', title_pos = 'center',
    width = W, height = H,
    row = math.floor((vim.o.lines - H) / 2),
    col = math.floor((vim.o.columns - W) / 2),
  })
  vim.wo[win].wrap = true
  vim.wo[win].number = false

  local o = { buffer = buf, nowait = true, silent = true }
  local close = function() pcall(api.nvim_win_close, win, true) end
  vim.keymap.set('n', 'q',     close, o)
  vim.keymap.set('n', '<Esc>', close, o)
  vim.keymap.set('n', 'd', function()
    history = {}
    close()
  end, o)
end

function M.setup()
  local orig = vim.notify
  vim.notify = function(msg, level, opts)
    -- Some callers pass the level by name ('error', 'warn', …).
    if type(level) == 'string' then level = vim.log.levels[level:upper()] end
    if type(level) ~= 'number' then level = vim.log.levels.INFO end
    local text = tostring(msg or '')

    local last = history[1]
    if last and last.msg == text and last.level == level then
      last.count, last.time = last.count + 1, os.date('%H:%M:%S')
    else
      table.insert(history, 1, { msg = text, level = level, time = os.date('%H:%M:%S'), count = 1 })
      if #history > MAX then history[MAX + 1] = nil end
    end

    if level >= vim.log.levels.WARN then
      orig(msg, level, opts)
    elseif level == vim.log.levels.INFO then
      -- Scheduled: vim.notify may be called from a fast event or under textlock,
      -- where a window cannot be opened. Without a UI there is nobody to show it to.
      vim.schedule(function()
        if #api.nvim_list_uis() > 0 then pcall(toast, text, level) end
      end)
    end
  end

  vim.keymap.set('n', '<leader>N', M.open, { desc = 'Notifications: history' })
end

-- test seam
M._toast   = toast
M._toasts  = function() return toasts end
M._history = function() return history end

return M
