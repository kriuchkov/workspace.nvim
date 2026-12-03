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

local function build(dir, g)
  local lines, hls = {}, {}
  local function add(line, hl)
    table.insert(lines, line)
    if hl then table.insert(hls, { #lines - 1, 0, -1, hl }) end
  end
  local SEP = '  ' .. string.rep('─', 50)

  add('')
  add('  ⬡ workspace', 'CSWorkspace')
  add('  AI-native workspace for Claude', 'CSInfo')
  add('')
  add('  ' .. fn.fnamemodify(dir, ':~'), 'CSTreeDir')

  -- Show workspace name if this directory is a saved workspace
  local ok_ws, ws = pcall(require, 'workspace.workspace')
  if ok_ws then
    for _, w in ipairs(ws.list()) do
      if w.cwd == dir then
        local marker = (ws._current == w.name) and ' (active)' or ''
        add('  ⬡ workspace: ' .. w.name .. marker, 'CSWorkspace')
        break
      end
    end
  end
  add('')

  if g then
    add('  Git', 'CSWinbarDir')
    add(SEP)
    add('   branch   ' .. (not g.branch and '…' or (g.branch ~= '' and g.branch or '(detached HEAD)')), 'CSGit')
    if not g.log1 then add('   commit   …')
    elseif g.log1 ~= '' then add('   commit   ' .. g.log1) end
    local st = ''
    if not g.mod then
      add('   status   …')
    else
      if g.mod  > 0 then st = g.mod  .. ' modified' end
      if g.new  > 0 then st = st .. (st ~= '' and ', ' or '') .. g.new .. ' untracked' end
      if st == '' then add('   status   clean', 'CSTreeGitAdd')
      else             add('   status   ' .. st, 'CSTreeGitMod') end
    end
    add('')

    if g.log5 and g.log5 ~= '' then
      add('  Recent commits', 'CSWinbarDir')
      add(SEP)
      for line in g.log5:gmatch('[^\n]+') do
        if line ~= '' then add('  ' .. line) end
      end
      add('')
    end
  end

  local readme
  for _, name in ipairs({ 'README.md', 'readme.md', 'README', 'README.txt', 'README.rst' }) do
    if fn.filereadable(dir .. '/' .. name) == 1 then readme = dir .. '/' .. name; break end
  end
  if readme then
    add('  ' .. fn.fnamemodify(readme, ':t'), 'CSWinbarDir')
    add(SEP)
    for _, l in ipairs(fn.readfile(readme, '', 30)) do
      add('  ' .. l)
    end
  end

  return lines, hls
end

-- ── Buffer management ─────────────────────────────────────────────────────────

local function apply(buf, lines, hls)
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, h in ipairs(hls) do
    api.nvim_buf_add_highlight(buf, ns, h[4], h[1], h[2], h[3])
  end
end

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
