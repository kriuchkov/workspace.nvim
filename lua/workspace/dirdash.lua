-- Directory dashboard: replaces netrw when opening a directory.
-- Shows git status, recent commits, and README preview.
local M = {}

local api = vim.api
local fn  = vim.fn
local ns  = api.nvim_create_namespace('cs_dirdash')

-- ── Data gathering ────────────────────────────────────────────────────────────

-- Git facts for `dir`; nil outside a repository. Nothing here waits for git:
-- root and branch come from the filesystem, the rest is asked in the background.
-- A field is nil until its answer is in (drawn as "…"); `on_update()` is called
-- each time one lands.
local function git_info(dir, on_update, force)
  local git  = require('workspace.git')
  local root = git.root(dir)
  if not root then return nil end
  local g = {}
  g.branch = git.branch(root, function(name) g.branch = name; on_update() end)
  git.run(dir, { 'log', '-1', '--pretty=%h %s' }, function(code, out)
    g.log1 = code == 0 and vim.trim(out) or ''
    on_update()
  end)
  git.run(dir, { 'log', '-5', '--pretty=format:%h  %<(52,trunc)%s  %ar' }, function(code, out)
    g.log5 = code == 0 and out or ''
    on_update()
  end)
  local function count(res)
    g.mod, g.new = 0, 0
    for _, e in ipairs(res.entries) do
      if e.x == '?' then g.new = g.new + 1 else g.mod = g.mod + 1 end
    end
  end
  local res, refreshing = git.status(root, { force = force or nil, delay = 0 },
    function(r) count(r); on_update() end)
  if not refreshing then count(res) end
  return g
end

-- ── Rendering ─────────────────────────────────────────────────────────────────

local HINTS = { { '<CR>', 'file tree' }, { 'w', 'save as workspace' }, { 'r', 'refresh' }, { 'q', 'close' } }

local function build(dir, g)
  local ui = require('workspace.ui')
  local d  = ui.doc()
  local function kv(key, chunks)
    local row = { { '  ' }, { ui.pad(key, 9), 'CSUiMuted' } }
    vim.list_extend(row, chunks)
    d:line(row)
  end

  d:blank()
  d:line({ { '  ' }, { '⬡ ', 'CSUiAccent' }, { 'workspace.nvim', 'CSUiStrong' } })
  d:line({ { '  ' }, { fn.fnamemodify(dir, ':~'), 'CSTreeDir' } })

  -- Show workspace name if this directory is a saved workspace
  local ok_ws, ws = pcall(require, 'workspace.workspace')
  if ok_ws then
    for _, w in ipairs(ws.list()) do
      if w.cwd == dir then
        local active = ws._current == w.name
        d:line({ { '  ' }, { 'workspace ', 'CSUiMuted' }, { w.name, 'CSUiActive' },
                 { active and ' · active' or '', 'CSUiMuted' } })
        break
      end
    end
  end
  d:blank()

  if g then
    d:section('Git')
    kv('branch', { { not g.branch and '…' or (g.branch ~= '' and g.branch or '(detached HEAD)'), 'CSUiBranch' } })
    if not g.log1 then kv('commit', { { '…', 'CSUiFaint' } })
    elseif g.log1 ~= '' then
      local h, subj = g.log1:match('^(%S+)%s+(.*)$')
      kv('commit', { { h or g.log1, 'CSUiAccent' }, { subj and ('  ' .. subj) or '' } })
    end
    if not g.mod then
      kv('status', { { '…', 'CSUiFaint' } })
    elseif g.mod == 0 and g.new == 0 then
      kv('status', { { ui.glyph.ok .. ' clean', 'CSUiOk' } })
    else
      local st = {}
      if g.mod > 0 then st[#st + 1] = { ui.glyph.dirty .. ' ' .. g.mod .. ' modified', 'CSUiDirty' } end
      if g.new > 0 then
        if #st > 0 then st[#st + 1] = { '  ' } end
        st[#st + 1] = { '+ ' .. g.new .. ' untracked', 'CSUiOk' }
      end
      kv('status', st)
    end
    d:blank()

    if g.log5 and g.log5 ~= '' then
      local commits = {}
      for line in g.log5:gmatch('[^\n]+') do
        if line ~= '' then commits[#commits + 1] = line end
      end
      d:section('Recent commits', #commits)
      for _, line in ipairs(commits) do
        local h, rest = line:match('^(%S+)%s%s(.*)$')
        if h then
          local subj, ago = rest:match('^(.-)%s%s(%S.*)$')
          d:line({ { '  ' }, { h, 'CSUiAccent' }, { '  ' .. (subj or rest) }, { ago and ('  ' .. ago) or '', 'CSUiFaint' } })
        else
          d:line('  ' .. line)
        end
      end
      d:blank()
    end
  end

  local readme
  for _, name in ipairs({ 'README.md', 'readme.md', 'README', 'README.txt', 'README.rst' }) do
    if fn.filereadable(dir .. '/' .. name) == 1 then readme = dir .. '/' .. name; break end
  end
  if readme then
    d:section(fn.fnamemodify(readme, ':t'))
    for _, l in ipairs(fn.readfile(readme, '', 30)) do
      d:line('  ' .. l)
    end
    d:blank()
  end

  local hint = { { '  ' } }
  for i, h in ipairs(HINTS) do
    if i > 1 then hint[#hint + 1] = { '   ' } end
    hint[#hint + 1] = { ui.key(h[1]), 'CSUiMuted' }
    hint[#hint + 1] = { ' ' .. h[2] }
  end
  d:line(hint)
  return d
end

-- ── Buffer management ─────────────────────────────────────────────────────────

local function apply(buf, doc) doc:paint(buf, ns) end

function M.open(dir)
  dir = fn.fnamemodify(dir, ':p'):gsub('[/\\]+$', '')

  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].buftype   = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile  = false
  vim.bo[buf].filetype  = 'cs_dirdash'

  -- Git answers land one by one (several in a burst): one repaint for a burst,
  -- and none once the dashboard is gone.
  local g
  local repaint_pending = false
  local function repaint()
    if repaint_pending then return end
    repaint_pending = true
    vim.schedule(function()
      repaint_pending = false
      if api.nvim_buf_is_valid(buf) then apply(buf, build(dir, g)) end
    end)
  end
  local function reload(force)
    g = git_info(dir, repaint, force)
    apply(buf, build(dir, g))
  end
  reload()

  api.nvim_set_current_buf(buf)
  require('workspace.ui').panel(buf, 'Directory', fn.fnamemodify(dir, ':~'))

  -- Apply editor window options (dirdash is read-only info, not a file)
  local wo = vim.wo[0]
  wo.number         = false
  wo.relativenumber = false
  wo.signcolumn     = 'no'
  wo.wrap           = false
  wo.cursorline     = true
  wo.winbar         = ''

  local o = { buffer = buf, nowait = true, silent = true }
  -- Not :bd — that closes the window too, and this window is the center.
  vim.keymap.set('n', 'q',    function()
    require('workspace.shell').detach(buf)
    pcall(api.nvim_buf_delete, buf, { force = true })
  end, o)
  vim.keymap.set('n', 'r',    function() reload(true) end, o)
  vim.keymap.set('n', '\\',   function() require('workspace.filetree').open(dir) end, o)
  vim.keymap.set('n', '<CR>', function() require('workspace.filetree').open(dir) end, o)
  vim.keymap.set('n', 'w', function()
    local ws = require('workspace.workspace')
    vim.ui.input({ prompt  = 'Save workspace as: ',
                   default = fn.fnamemodify(dir, ':t') }, function(name)
      if name and name ~= '' then
        vim.cmd('cd ' .. fn.fnameescape(dir))
        ws.save(name)
        apply(buf, build(dir, g))
      end
    end)
  end, o)
end

-- ── Setup ─────────────────────────────────────────────────────────────────────

function M.setup()
  api.nvim_create_autocmd('BufEnter', {
    callback = function(ev)
      local name = api.nvim_buf_get_name(ev.buf)
      if fn.isdirectory(name) == 1 and vim.bo[ev.buf].filetype ~= 'cs_dirdash' then
        local orig = ev.buf
        vim.schedule(function()
          if not api.nvim_buf_is_valid(orig) then return end
          M.open(name)
          -- Remove the bare directory buffer so it doesn't linger as a tab
          if api.nvim_buf_is_valid(orig) and api.nvim_get_current_buf() ~= orig then
            pcall(api.nvim_buf_delete, orig, { force = true })
          end
        end)
      end
    end,
  })
end

return M
