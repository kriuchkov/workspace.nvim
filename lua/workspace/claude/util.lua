-- Shared helpers for Claude modules.
local M = {}

-- ── Window helpers ────────────────────────────────────────────────────────────

local function special(win)
  if not vim.api.nvim_win_is_valid(win) then return true end
  local b = vim.api.nvim_win_get_buf(win)
  return vim.wo[win].winfixbuf
      or vim.bo[b].buftype ~= ''
      or vim.bo[b].filetype:match('^cs_') ~= nil
end

-- Move focus to the center content window (creating one if needed). Delegates to
-- the shell so every caller lands in the single center region.
function M.ensure_editor_win()
  local ok, shell = pcall(require, 'workspace.shell')
  if ok then pcall(vim.api.nvim_set_current_win, shell.center()) end
end

-- Put the last line at the bottom of the window (tail view). Shared by the
-- read-only float, the streaming float, and the live transcript viewer.
function M.scroll_to_bottom(win)
  if not (win and vim.api.nvim_win_is_valid(win)) then return end
  local n = vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(win))
  pcall(vim.api.nvim_win_set_cursor, win, { n, 0 })
  pcall(vim.api.nvim_win_call, win, function() vim.cmd 'normal! zb' end)
end

-- ── Selections, ranges, replies ───────────────────────────────────────────────

-- Line range (1-based, inclusive) of the live visual selection. '< and '> are
-- only written when visual mode ends, so inside a visual-mode mapping they still
-- describe the previous selection; read the live ends instead, then leave visual
-- mode so the marks match what was used.
function M.visual_range()
  local s, e = vim.fn.line 'v', vim.fn.line '.'
  if s > e then s, e = e, s end
  pcall(vim.cmd.normal, { vim.keycode '<Esc>', bang = true })
  return s, e
end

local ANCHOR_NS = vim.api.nvim_create_namespace 'cs_claude_anchor'

-- Pin lines [s, e) (0-based, end-exclusive) with an extmark so the target follows
-- edits made while a request is in flight. Pass e == s to pin a single line.
function M.anchor(buf, s, e)
  local ok, id = pcall(vim.api.nvim_buf_set_extmark, buf, ANCHOR_NS, s, 0,
    { end_row = e, end_col = 0 })
  return ok and id or nil
end

function M.release(buf, id)
  if id and vim.api.nvim_buf_is_valid(buf) then
    pcall(vim.api.nvim_buf_del_extmark, buf, ANCHOR_NS, id)
  end
end

-- Current position of an anchor as s, e (0-based, end-exclusive), releasing it.
-- nil when the buffer was wiped or unloaded meanwhile.
local function resolve(buf, id)
  if not (id and vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf)) then
    return nil
  end
  local ok, m = pcall(vim.api.nvim_buf_get_extmark_by_id, buf, ANCHOR_NS, id, { details = true })
  M.release(buf, id)
  if not ok or not m[1] then return nil end
  return m[1], (m[3] and m[3].end_row) or m[1]
end

local function refuse(why)
  vim.notify('workspace: ' .. why .. ' — nothing applied', vim.log.levels.WARN)
  return false
end

-- Replace the anchored range with `new`, but only while it still holds `orig`:
-- the preview was computed from `orig`, so anything else would overwrite text the
-- user never saw in the diff.
function M.apply_range(buf, id, orig, new)
  local s, e = resolve(buf, id)
  if not s then return refuse 'the buffer is gone' end
  if not vim.deep_equal(vim.api.nvim_buf_get_lines(buf, s, e, false), orig) then
    return refuse 'the code changed while Claude was working'
  end
  local ok, err = pcall(vim.api.nvim_buf_set_lines, buf, s, e, false, new)
  if not ok then return refuse(tostring(err)) end
  return true
end

-- Insert `new` above the anchored line (or below it with `after`). Returns the
-- 0-based row of the first inserted line, or nil when nothing was inserted.
function M.insert_at(buf, id, new, after)
  local s = resolve(buf, id)
  if not s then refuse 'the buffer is gone'; return nil end
  local at = s + (after and 1 or 0)
  local ok, err = pcall(vim.api.nvim_buf_set_lines, buf, at, at, false, new)
  if not ok then refuse(tostring(err)); return nil end
  return at
end

-- Drop a markdown fence wrapped around the whole reply. Models add one despite
-- "no fences" instructions; only a matching open + close pair is removed so a
-- fence that is part of the content survives.
function M.strip_fences(s)
  return s:match('^%s*```[^\n]*\n(.-)\n?```%s*$') or s
end

-- Name a scratch result buffer, replacing an earlier result of the same name
-- (naming a second buffer identically raises E95 and would lose the new result).
function M.name_scratch(buf, name)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if b ~= buf and vim.bo[b].buftype == 'nofile'
        and vim.fn.fnamemodify(vim.api.nvim_buf_get_name(b), ':t') == name then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
  pcall(vim.api.nvim_buf_set_name, buf, name)
end

-- One-line run summary shared by every runner front-end.
function M.done_line(res)
  local turns = res.num_turns or 0
  return ('done · %.1fs · %d turn%s · $%.4f'):format(
    (res.duration_ms or 0) / 1000, turns, turns == 1 and '' or 's', res.cost or 0)
end

-- ── Spinner ───────────────────────────────────────────────────────────────────

local FRAMES = { '⣾', '⣽', '⣻', '⢿', '⡿', '⣟', '⣯', '⣷' }

-- Bottom-right rows held by live spinners, so concurrent runs stack instead of
-- drawing on top of each other.
local slots = {}

local function start_spinner(label)
  local slot = 1
  while slots[slot] do slot = slot + 1 end
  slots[slot] = true

  local started = vim.uv.hrtime()
  local function text(frame)
    return (' %s %s · %ds · <leader>cx cancels '):format(
      frame, label, math.floor((vim.uv.hrtime() - started) / 1e9))
  end
  local function geometry(width)
    width = math.max(1, math.min(width, vim.o.columns - 2))
    return {
      relative = 'editor', width = width, height = 1,
      -- 3 rows per spinner: the line plus its border.
      row = math.max(0, vim.o.lines - 3 * slot),
      col = math.max(0, vim.o.columns - width - 2),
    }
  end

  local buf   = vim.api.nvim_create_buf(false, true)
  local width = vim.fn.strdisplaywidth(text(FRAMES[1]))
  local win   = vim.api.nvim_open_win(buf, false, vim.tbl_extend('force', geometry(width), {
    style     = 'minimal',
    border    = 'rounded',
    focusable = false,
    zindex    = 150,
  }))
  vim.wo[win].winblend = 15

  local idx     = 1
  local stopped = false
  local timer   = vim.uv.new_timer()

  local function tick()
    if stopped or not vim.api.nvim_buf_is_valid(buf) then return end
    local line = text(FRAMES[idx])
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line })
    -- The label (live tool activity) and the elapsed counter change the width.
    local w = vim.fn.strdisplaywidth(line)
    if w ~= width and vim.api.nvim_win_is_valid(win) then
      width = w
      pcall(vim.api.nvim_win_set_config, win, geometry(w))
    end
    idx = (idx % #FRAMES) + 1
  end
  tick()
  timer:start(0, 80, vim.schedule_wrap(tick))

  -- Replace the label (used to show live progress, e.g. the tool Claude is
  -- currently running); the next tick resizes the float to fit.
  local function set_label(l) label = l end

  local function stop()
    if stopped then return end
    stopped = true
    slots[slot] = nil
    timer:stop()
    timer:close()
    pcall(vim.api.nvim_win_close, win, true)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end

  return stop, set_label
end

-- Public spinner: returns stop(), set_label(text). Used by the command runners.
function M.spinner(label) return start_spinner(label) end

-- ── Core async runner ─────────────────────────────────────────────────────────

-- Repo-scoped work runs in the active repo, not wherever Neovim was started (in
-- a multi-repo workspace that is the workspace root). nil keeps Neovim's cwd.
local function default_cwd()
  local ok, dir = pcall(function() return require('workspace.repos').active_cwd() end)
  if ok and type(dir) == 'string' and vim.fn.isdirectory(dir) == 1 then return dir end
end

local function report(label, res)
  local denied = res.denials and #res.denials > 0
  -- Headless can't prompt: a blocked tool means Claude did less than asked.
  vim.notify(('Claude · %s — %s%s'):format((label:gsub('…$', '')), M.done_line(res),
    denied and (' · blocked: ' .. table.concat(res.denials, ', ')) or ''),
    denied and vim.log.levels.WARN or vim.log.levels.INFO)
end

-- opts.model: optional model ID string passed as --model flag
-- opts.cwd:   directory to run in (default: the active repo)
-- Backed by workspace.claude.runner (structured stream-json): no shell string,
-- no tempfile, real error/tool reporting. Preserves the (prompt,label,cb) contract:
-- callback receives the final answer text on success.
function M.run(prompt, label, callback, opts)
  opts = opts or {}
  local runner = require('workspace.claude.runner')
  if not runner.ready() then return end
  label = label or 'thinking…'
  local stop = start_spinner(label)
  return runner.run {
    prompt = prompt,
    model  = opts.model,
    cwd    = opts.cwd or default_cwd(),
    label  = label,
    on_result = function(res)
      stop()
      if res.is_error then
        vim.notify('workspace: ' .. (res.text or 'Claude error'), vim.log.levels.ERROR)
        return
      end
      report(label, res)
      -- Not vim.trim: the first line's indentation is part of the code that gets
      -- written back. Only blank lines around the reply are dropped.
      local result = (res.text or ''):gsub('^%s*\n', ''):gsub('%s+$', '')
      if result:find('%S') then
        callback(result)
      else
        vim.notify('workspace: Claude returned an empty reply', vim.log.levels.WARN)
      end
    end,
    on_error = function(msg)
      stop()
      vim.notify('workspace: ' .. msg, vim.log.levels.ERROR)
    end,
    on_cancel = stop,
  }
end

-- ── Shared floats ─────────────────────────────────────────────────────────────

-- Float with y=apply / n/q/Esc=cancel. The keys live in the border footer so a
-- long preview can't scroll them out of view.
-- opts: { ft?, on_cancel?() }  on_cancel runs when the float goes away unapplied.
function M.preview_float(lines, title, on_apply, opts)
  opts = opts or {}
  -- A buffer line can't hold a newline: a multi-line item (a shell command with
  -- continuations) becomes several rows.
  local display = {}
  for _, l in ipairs(lines) do
    vim.list_extend(display, vim.split(l, '\n', { plain = true }))
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, display)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden  = 'wipe'
  if opts.ft then vim.bo[buf].filetype = opts.ft end

  local width  = math.min(math.floor(vim.o.columns * 0.72), 110)
  local height = math.max(1, math.min(#display, math.floor(vim.o.lines * 0.6)))
  local win    = vim.api.nvim_open_win(buf, true, {
    relative = 'editor', style = 'minimal', border = 'rounded',
    width = width, height = height,
    col = math.floor((vim.o.columns - width) / 2),
    row = math.floor((vim.o.lines  - height) / 2),
    title = title, title_pos = 'center',
    footer = ' y apply · n/q cancel ', footer_pos = 'center',
  })
  vim.wo[win].wrap = false

  local applied = false
  vim.api.nvim_create_autocmd('WinClosed', {
    pattern = tostring(win), once = true,
    callback = function()
      if not applied and opts.on_cancel then opts.on_cancel() end
    end,
  })

  local function close() pcall(vim.api.nvim_win_close, win, true) end
  vim.keymap.set('n', 'y', function()
    applied = true
    close()
    vim.schedule(on_apply)
  end, { buffer = buf, nowait = true })
  for _, k in ipairs { 'n', 'q', '<Esc>' } do
    vim.keymap.set('n', k, close, { buffer = buf, nowait = true })
  end
end

-- preview_float showing a real unified diff of old → new lines.
function M.diff_preview(old, new, title, on_apply, opts)
  opts = opts or {}
  local diff = (vim.text and vim.text.diff or vim.diff)(
    table.concat(old, '\n') .. '\n', table.concat(new, '\n') .. '\n',
    { result_type = 'unified', ctxlen = 3 })
  if not diff or diff == '' then
    vim.notify('workspace: Claude proposed no changes', vim.log.levels.INFO)
    if opts.on_cancel then opts.on_cancel() end
    return
  end
  M.preview_float(vim.split((diff:gsub('\n$', '')), '\n', { plain = true }), title, on_apply,
    vim.tbl_extend('force', { ft = 'diff' }, opts))
end

-- Read-only float; q/Esc/Enter to close.
function M.read_float(lines, title, ft, opts)
  opts = opts or {}
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden  = 'wipe'
  if ft then vim.bo[buf].filetype = ft end

  local width  = opts.width  or math.min(math.floor(vim.o.columns * 0.72), 110)
  local height = opts.height or math.min(#lines + 2, math.floor(vim.o.lines * 0.6))
  local win    = vim.api.nvim_open_win(buf, true, {
    relative = 'editor', style = 'minimal', border = 'rounded',
    width = width, height = height,
    col = math.floor((vim.o.columns - width) / 2),
    row = math.floor((vim.o.lines  - height) / 2),
    title = title, title_pos = 'center',
  })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true   -- wrap at word boundaries, not mid-word
  vim.wo[win].breakindent = true

  -- Start at the end (last line at the bottom of the view) — used for transcripts
  -- where the latest message matters most.
  if opts.at_end then M.scroll_to_bottom(win) end

  local function close() pcall(vim.api.nvim_win_close, win, true) end
  for _, k in ipairs { 'q', '<Esc>', '<CR>' } do
    vim.keymap.set('n', k, close, { buffer = buf, nowait = true })
  end
  return win
end

-- ── Streaming answer float ─────────────────────────────────────────────────────

-- Open a float that fills token-by-token as Claude answers. A 60ms repaint timer
-- decouples redraw rate from token rate (so a long answer isn't O(n²) rewrites).
-- Closing the float — q/Esc, :q, <C-w>c — stops the job if it's still running.
-- opts: { model?, cwd?, on_done?(res, text) }
function M.stream_float(prompt, title, opts)
  opts = opts or {}
  local runner = require('workspace.claude.runner')
  if not runner.ready() then return end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype  = 'markdown'
  vim.bo[buf].bufhidden = 'wipe'

  local width  = math.min(math.floor(vim.o.columns * 0.72), 110)
  local height = math.max(1, math.floor(vim.o.lines * 0.6))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor', style = 'minimal', border = 'rounded',
    width = width, height = height,
    col = math.floor((vim.o.columns - width) / 2),
    row = math.floor((vim.o.lines  - height) / 2),
    title = title or ' Claude ', title_pos = 'center',
    footer = ' q close (stops the run) ', footer_pos = 'center',
  })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].breakindent = true

  local function set_footer(text)
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_set_config, win, { footer = text, footer_pos = 'center' })
    end
  end

  local acc, dirty = '', false
  local function repaint()
    if not vim.api.nvim_buf_is_valid(buf) then return end
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(acc, '\n'))
    vim.bo[buf].modifiable = false
    local line = vim.api.nvim_buf_line_count(buf)
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_set_cursor, win, { line, 0 })  -- follow the tail
    end
  end

  local timer = vim.uv.new_timer()
  timer:start(0, 60, vim.schedule_wrap(function()
    if dirty then dirty = false; repaint() end
  end))
  local function stop_timer() pcall(function() timer:stop(); timer:close() end) end

  local job
  job = runner.run {
    prompt = prompt, model = opts.model, cwd = opts.cwd or default_cwd(),
    partial = true, label = title,
    on_delta  = function(d) acc = acc .. d; dirty = true end,
    on_result = function(res)
      stop_timer()
      if acc == '' then acc = res.text or '' end       -- fallback if no partials
      repaint()
      set_footer(' ' .. M.done_line(res) .. ' · q close ')
      if opts.on_done then opts.on_done(res, acc) end
    end,
    on_error = function(msg)
      stop_timer()
      acc = acc .. '\n\n[error] ' .. msg
      repaint()
      set_footer(' q close ')
    end,
    -- Cancelled from outside (<leader>cx) while the float is still open.
    on_cancel = function()
      stop_timer()
      acc = acc .. '\n\n[cancelled]'
      repaint()
      set_footer(' cancelled · q close ')
    end,
  }

  -- Any way of closing the float ends the run: a job streaming into a window
  -- nobody can see would keep spending.
  vim.api.nvim_create_autocmd('WinClosed', {
    pattern = tostring(win), once = true,
    callback = function()
      stop_timer()
      if runner.cancel(job) then
        vim.notify('Claude: cancelled', vim.log.levels.INFO)
      end
    end,
  })

  local function close() pcall(vim.api.nvim_win_close, win, true) end
  for _, k in ipairs { 'q', '<Esc>' } do
    vim.keymap.set('n', k, close, { buffer = buf, nowait = true })
  end
end

return M
