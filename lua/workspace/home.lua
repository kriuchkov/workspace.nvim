-- Home screen: workspace list + recent files, shown on bare nvim startup.
local M = {}

local api = vim.api
local fn  = vim.fn
local ns  = api.nvim_create_namespace('cs_home')

-- ── Helpers ───────────────────────────────────────────────────────────────────

-- Branch of a workspace directory, without a process per row: read from HEAD.
-- The odd cases (detached, …) are asked from git in the background; until the
-- answer is in the row shows "…", then `on_late()` repaints.
local late = {}   -- cwd -> branch answered by git ('' = none; false = still asking)

local function git_branch(cwd, on_late)
  if fn.isdirectory(cwd) == 0 then return '' end
  local git  = require('workspace.git')
  local root = git.root(cwd)
  if not root then return '' end
  local name = git.branch(root)
  if name then return name end
  if late[cwd] ~= nil then return late[cwd] or '…' end
  late[cwd] = false   -- asked; not answered yet
  git.branch(root, function(answer)
    late[cwd] = answer
    on_late()
  end)
  return '…'
end

-- ── Build ─────────────────────────────────────────────────────────────────────

local CONTENT_W = 76
local HINTS = { { '<CR>', 'open' }, { 'n', 'new workspace' }, { 'r', 'refresh' }, { 'q', 'close' } }

local function saved_at(ws, name)
  local ok, path = pcall(ws._get_ws_file, name)
  local st = ok and path and vim.uv.fs_stat(path)
  return st and st.mtime.sec or nil
end

-- The dashboard as a workspace.ui doc, `pad` cells in from the left so the
-- column sits in the middle of the window.
local function build(on_late, pad)
  local ui = require('workspace.ui')
  local ws = require('workspace.workspace')
  local d  = ui.doc()
  local P  = string.rep(' ', pad)
  local inner = CONTENT_W - 4

  d:line({ { P }, { '⬡ ', 'CSUiAccent' }, { 'workspace.nvim', 'CSUiStrong' } })
  d:line({ { P }, { 'a multi-repo workspace IDE, built on Neovim', 'CSUiMuted' } })
  d:blank()

  -- ── Workspaces ──────────────────────────────────────────────────────────
  local workspaces = ws.list()
  if #workspaces > 0 then
    d:line({ { P }, { 'WORKSPACES', 'CSUiSection' }, { ' · ' .. #workspaces, 'CSUiCount' } })
    local nw = 8
    for _, w in ipairs(workspaces) do nw = math.max(nw, fn.strdisplaywidth(w.name)) end
    nw = math.min(nw, 22)
    local tw, bw = 4, 16
    local pw = math.max(10, inner - nw - bw - tw - 6)
    for _, w in ipairs(workspaces) do
      local cur    = w.name == ws._current
      local branch = git_branch(w.cwd, on_late)
      d:line({
        { P },
        { cur and (ui.glyph.active .. ' ') or '  ', 'CSUiActive' },
        { ui.pad(w.name, nw), cur and 'CSUiActive' or 'CSUiStrong' },
        { '  ' },
        { ui.pad(fn.fnamemodify(w.cwd or '', ':~'), pw), 'CSUiMuted' },
        { '  ' },
        { ui.pad(branch, bw), 'CSUiBranch' },
        { ui.pad(ui.ago(saved_at(ws, w.name)), tw, 'right'), 'CSUiFaint' },
      }, function() ws.load(w.name) end)
    end
    d:blank()
  end

  -- ── Recent files ────────────────────────────────────────────────────────
  local recent = {}
  for _, path in ipairs(vim.v.oldfiles or {}) do
    if #recent >= 8 then break end
    if fn.filereadable(path) == 1 then recent[#recent + 1] = path end
  end
  if #recent > 0 then
    d:line({ { P }, { 'RECENT FILES', 'CSUiSection' }, { ' · ' .. #recent, 'CSUiCount' } })
    local ok_icons, icons = pcall(require, 'mini.icons')
    for _, path in ipairs(recent) do
      local name = fn.fnamemodify(path, ':t')
      local dir  = fn.fnamemodify(path, ':~:.:h')
      local icon, ihl = '', nil
      if ok_icons then
        local ok, ic, hl = pcall(icons.get, 'file', name)
        if ok then icon, ihl = ic, hl end
      end
      d:line({
        { P }, { '  ' }, { icon ~= '' and (icon .. ' ') or '', ihl },
        { name, 'CSUiStrong' }, { '  ' },
        { ui.truncate(dir == '.' and '' or dir, math.max(10, inner - fn.strdisplaywidth(name) - 6)), 'CSUiFaint' },
      }, function() pcall(vim.cmd, 'edit ' .. fn.fnameescape(path)) end)
    end
    d:blank()
  end

  if #workspaces == 0 and #recent == 0 then
    d:line({ { P }, { 'No workspaces yet: n saves this directory as one.', 'CSUiMuted' } })
    d:blank()
  end

  -- Key hints, the same `key action` pairs as a float's footer.
  local hint = { { P } }
  for i, h in ipairs(HINTS) do
    if i > 1 then hint[#hint + 1] = { '   ' } end
    hint[#hint + 1] = { ui.key(h[1]), 'CSUiMuted' }
    hint[#hint + 1] = { ' ' .. h[2] }
  end
  d:line(hint)
  return d
end

-- ── Open ──────────────────────────────────────────────────────────────────────

function M.open()
  local ui  = require('workspace.ui')
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].buftype    = 'nofile'
  vim.bo[buf].bufhidden  = 'wipe'
  vim.bo[buf].filetype   = 'cs_home'

  late = {}
  local doc, win, bar
  local pad = 2
  local repaint_pending = false
  local function paint()
    if not api.nvim_buf_is_valid(buf) then return end
    local W = (win and api.nvim_win_is_valid(win)) and api.nvim_win_get_width(win) or vim.o.columns
    local H = (win and api.nvim_win_is_valid(win)) and api.nvim_win_get_height(win) or vim.o.lines
    pad = math.max(2, math.floor((W - CONTENT_W) / 2))
    doc = build(function()
      -- a late branch answer; several rows may answer in one burst
      if repaint_pending then return end
      repaint_pending = true
      vim.schedule(function() repaint_pending = false; paint() end)
    end, pad)
    -- A third of the free height above the column: it reads as centered.
    local top = math.max(1, math.floor((H - #doc.lines) / 3))
    local d2 = ui.doc()
    for _ = 1, top do d2:blank() end
    for i, l in ipairs(doc.lines) do
      d2.lines[#d2.lines + 1] = l
      if doc.items[i] ~= nil then d2.items[#d2.lines] = doc.items[i] end
    end
    for _, h in ipairs(doc.hls) do d2.hls[#d2.hls + 1] = { h[1] + top, h[2], h[3], h[4] } end
    doc = d2
    local row = win and api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf
      and api.nvim_win_get_cursor(win)[1]
    doc:paint(buf, ns)
    if row then
      if not doc:item(row) then row = doc:first_item() end
      ui.focus(win, row)
    end
    if bar then bar() end
  end
  paint()

  -- Into the center: from the tree / a panel the current window is winfixbuf.
  require('workspace.shell').open(buf)
  win = api.nvim_get_current_win()
  local wo = vim.wo[win]
  wo.number = false; wo.relativenumber = false
  wo.signcolumn = 'no'; wo.winbar = ''
  ui.panel(buf, 'Home')
  bar = ui.selection(win, buf, function(r) return doc:item(r) ~= nil end,
    function() return pad - 2 end)
  paint()   -- now centered in the window it is in
  ui.focus(win, doc:first_item())

  api.nvim_create_autocmd({ 'WinResized', 'VimResized' }, {
    callback = function()
      if not api.nvim_buf_is_valid(buf) then return true end
      if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then paint() end
    end,
  })

  local o = { buffer = buf, nowait = true, silent = true }

  vim.keymap.set('n', '<CR>', function()
    local fn_ = doc:item(api.nvim_win_get_cursor(0)[1])
    if fn_ then fn_() end
  end, o)

  vim.keymap.set('n', 'n', function()
    vim.ui.input({ prompt = 'Workspace name: ',
                   default = fn.fnamemodify(fn.getcwd(), ':t') }, function(name)
      if name and name ~= '' then require('workspace.workspace').save(name); paint() end
    end)
  end, o)

  vim.keymap.set('n', 'r', function()
    late = {}
    paint()
  end, o)

  -- Not :bd — that closes the window too, and this window is the center.
  vim.keymap.set('n', 'q', function()
    require('workspace.shell').detach(buf)
    pcall(api.nvim_buf_delete, buf, { force = true })
  end, o)
end

-- ── Setup ─────────────────────────────────────────────────────────────────────

function M.setup()
  api.nvim_create_autocmd('VimEnter', {
    once = true,
    callback = function()
      -- `nvim .` (единственный аргумент — директория) трактуем как открытие
      -- проекта и восстанавливаем его воркспейс. С файловыми аргументами
      -- (`nvim foo.go`) restore не делаем — открываем то, что попросили.
      local dir
      if fn.argc() == 1 then
        local p = fn.fnamemodify(fn.argv(0), ':p')
        if fn.isdirectory(p) == 1 then dir = (p:gsub('/$', '')) end
      end
      if fn.argc() ~= 0 and not dir then return end

      vim.schedule(function()
        local ws = require('workspace.workspace')
        if dir then
          local name
          for _, w in ipairs(ws.list()) do
            if w.cwd and (w.cwd:gsub('/$', '')) == dir then name = w.name break end
          end
          -- Нет сохранённого воркспейса для этой папки → пусть dirdash покажет дашборд.
          if name and fn.filereadable(ws._get_ws_file(name)) == 1 then
            ws.load(name)
          end
          return
        end
        local last = ws._read_last()
        if last and fn.filereadable(ws._get_ws_file(last)) == 1 then
          ws.load(last)
        elseif #ws.list() > 0 then
          M.open()
        end
      end)
    end,
  })
end

return M
