-- Native git diff/history viewer — a workspace-integrated replacement for
-- diffview.nvim. Everything renders in the single center window (per the shell
-- region model) instead of a private tabpage, so it never fights the layout and
-- `q` always closes cleanly, restoring whatever was in the center before.
--
-- Views:
--   * file_diff  — side-by-side old│new for one file, via Neovim's native diff
--                  mode (real ]c/[c, folds, synced scroll, theme diff colours);
--   * file_history / repo_log — a commit list; pick one to diff or show it.
local M = {}

local api = vim.api
local fn  = vim.fn

-- ── git helpers ────────────────────────────────────────────────────────────────

-- Lines of `<rev>:<path>` (rev '' = staged index). nil when the blob is absent
-- (new/untracked file at that rev) so callers can render an empty side.
local function show(cwd, rev, path)
  local out = fn.systemlist { 'git', '-C', cwd, 'show', rev .. ':' .. path }
  if vim.v.shell_error ~= 0 then return nil end
  return out
end

local function worktree_lines(cwd, path)
  local p = cwd .. '/' .. path
  if fn.filereadable(p) == 0 then return nil end
  return fn.readfile(p)
end

local function ft_of(path)
  return vim.filetype.match { filename = path } or ''
end

-- Ordered changed-file list (for ]f/[f cycling) — staged and working-tree
-- entries, mirroring the CHANGES panel so navigation matches what's on screen.
local function changed_files(cwd)
  local files = {}
  for _, e in ipairs(require('workspace.git_ui').status_entries(cwd) or {}) do
    if e.x ~= ' ' and e.x ~= '?' and e.x ~= '!' then files[#files + 1] = { path = e.path, staged = true } end
    if e.y ~= ' ' then files[#files + 1] = { path = e.path, staged = false } end
  end
  return files
end

-- Best-granularity intra-line (word-level) diff highlighting: the internal diff
-- with histogram + linematch gives tight DiffText spans on the changed bytes.
local function ensure_diffopt()
  local seen = {}
  for _, o in ipairs(vim.opt.diffopt:get()) do seen[o:gsub(':.*', '')] = true end
  for _, o in ipairs { 'internal', 'indent-heuristic', 'algorithm:histogram', 'linematch:60' } do
    if not seen[o:gsub(':.*', '')] then vim.opt.diffopt:append(o) end
  end
end

-- ── view lifecycle ──────────────────────────────────────────────────────────────
-- A "view" owns the center window. `prev` is the buffer to restore on close;
-- `extra` are side windows (the right diff pane) to tear down first.

local function begin_view()
  -- The center window may have been closed manually (:q instead of our q map);
  -- a stale handle here would fail every later nvim_win_set_buf.
  if M._view and not api.nvim_win_is_valid(M._view.center) then M._view = nil end
  if not M._view then
    local cwin = require('workspace.shell').center()
    local prev = api.nvim_win_get_buf(cwin)
    M._view = { center = cwin, prev = prev }
    -- A wipe-on-hide screen (home, dirdash) would be gone by the time `q` wants
    -- it back; park it hidden for the lifetime of the view instead.
    local bh = vim.bo[prev].bufhidden
    if bh == 'wipe' or bh == 'delete' or bh == 'unload' then
      vim.bo[prev].bufhidden = 'hide'
      M._view.prev_bh = bh
    end
  end
  return M._view
end

-- Delete one of our parked buffers unless a window still shows it.
local function drop_hidden(buf)
  if buf and api.nvim_buf_is_valid(buf) and #fn.win_findbuf(buf) == 0 then
    vim.b[buf].cs_gitdiff = nil   -- housekeeping, not the user leaving the view
    pcall(api.nvim_buf_delete, buf, { force = true })
  end
end

-- Winbars on our scratch buffers must survive WinEnter: workspace.winbar wipes
-- the winbar of any nofile buffer unless the window carries this flag. `text` is
-- literal (labels, commit subjects) so `%` is escaped — a raw `%` would be read
-- as a statusline item (`%=`, `%f`, …) and garble the bar.
local function set_winbar(win, text)
  vim.wo[win].winbar = (text:gsub('%%', '%%%%'))
  pcall(api.nvim_win_set_var, win, 'cs_winbar', true)
end

local function clear_extra()
  local v = M._view
  if not v then return end
  if v.extra then
    for _, w in ipairs(v.extra) do
      if api.nvim_win_is_valid(w) then
        api.nvim_win_call(w, function() vim.cmd 'diffoff' end)
        pcall(api.nvim_win_close, w, true)
      end
    end
    v.extra = nil
  end
  if api.nvim_win_is_valid(v.center) then
    api.nvim_win_call(v.center, function() vim.cmd 'diffoff' end)
  end
end

-- True while we mutate our own windows (open / re-render / teardown) so the
-- BufWipeout watcher below doesn't mistake our own scratch-buffer wipes for the
-- user navigating away.
local busy = false

-- Tear the view down. Per window: if it still shows one of our diff scratch
-- buffers nobody repurposed it — restore the pre-diff buffer (center) or close
-- it (right pane); if it now holds a real file the user opened there, keep that
-- buffer and just drop the diff state + repaint the normal breadcrumb. This is
-- correct for both `q` and abandonment (opening a file into either pane).
local function teardown()
  local v = M._view
  if not v then return end
  M._view = nil
  busy = true

  local wins = {}
  for _, w in ipairs(v.extra or {}) do wins[#wins + 1] = { win = w, extra = true } end
  wins[#wins + 1] = { win = v.center, extra = false }

  for _, e in ipairs(wins) do
    local w = e.win
    if api.nvim_win_is_valid(w) then
      api.nvim_win_call(w, function() vim.cmd 'diffoff' end)
      pcall(api.nvim_win_del_var, w, 'cs_winbar')
      if vim.b[api.nvim_win_get_buf(w)].cs_gitdiff then
        if e.extra then
          pcall(api.nvim_win_close, w, true)
        elseif v.prev and api.nvim_buf_is_valid(v.prev) then
          pcall(api.nvim_win_set_buf, w, v.prev)
        else
          -- Nothing to go back to: leave an empty buffer rather than a dead diff pane.
          pcall(api.nvim_win_call, w, function() vim.cmd 'enew' end)
        end
      end
      -- Whatever real buffer the window ends on gets its breadcrumb back.
      if api.nvim_win_is_valid(w) and not vim.b[api.nvim_win_get_buf(w)].cs_gitdiff then
        pcall(function() require('workspace.winbar').apply(w) end)
      end
    end
  end
  if v.prev_bh and v.prev and api.nvim_buf_is_valid(v.prev) then
    vim.bo[v.prev].bufhidden = v.prev_bh
    drop_hidden(v.prev)   -- abandoned view: honour the original wipe-on-hide
  end
  if v.list then drop_hidden(v.list.buf) end
  busy = false
end

M.close = teardown

-- `q` inside a view: a diff/commit opened from a commit list goes back to that
-- list (cursor where it was); anything else closes the whole view.
local function back()
  local v = M._view
  local l = v and v.list
  if l and api.nvim_buf_is_valid(l.buf) and api.nvim_win_is_valid(v.center)
     and api.nvim_win_get_buf(v.center) ~= l.buf then
    busy = true
    clear_extra()
    v.nav = nil
    api.nvim_win_set_buf(v.center, l.buf)
    api.nvim_set_current_win(v.center)
    vim.wo[v.center].cursorline = true
    set_winbar(v.center, l.winbar)
    pcall(api.nvim_win_set_cursor, v.center, l.cursor)
    busy = false
    return
  end
  teardown()
end

-- A diff scratch buffer got wiped outside our own render/teardown — i.e. the
-- user opened another file into a diff pane, or closed one with :q. Drop the
-- stale view so its winbar flag, `prev`, and orphaned split don't linger.
api.nvim_create_autocmd('BufWipeout', {
  group = api.nvim_create_augroup('cs_gitdiff_view', { clear = true }),
  callback = function(ev)
    if busy or not M._view then return end
    local ok, mine = pcall(function() return vim.b[ev.buf].cs_gitdiff end)
    if ok and mine then vim.schedule(teardown) end
  end,
})

-- Read-only scratch buffer holding `lines`, with a winbar-friendly name and `q`
-- (and <Esc>) bound to close the whole view.
local function scratch(lines, name, ft)
  local b = api.nvim_create_buf(false, true)
  api.nvim_buf_set_lines(b, 0, -1, false, lines or {})
  vim.bo[b].buftype    = 'nofile'
  vim.bo[b].bufhidden  = 'wipe'
  vim.bo[b].modifiable = false
  vim.bo[b].filetype   = ft or ''
  vim.bo[b].swapfile   = false
  vim.b[b].cs_gitdiff  = true   -- tag for the BufWipeout view watcher
  pcall(api.nvim_buf_set_name, b, name)
  vim.keymap.set('n', 'q',     back, { buffer = b, nowait = true, silent = true })
  vim.keymap.set('n', '<Esc>', back, { buffer = b, nowait = true, silent = true })
  return b
end

-- ── side-by-side file diff ───────────────────────────────────────────────────────

local function same(a, b)
  if #a ~= #b then return false end
  for i = 1, #a do if a[i] ~= b[i] then return false end end
  return true
end

-- Left/right (lines,label) for a diff mode: 'staged' HEAD│index,
-- 'unstaged' index│working, 'head' HEAD│working (all changes since last commit).
local function sides(cwd, path, mode)
  local function side(spec)
    if spec == 'work' then return worktree_lines(cwd, path) or {}, 'working' end
    return show(cwd, spec, path) or {}, (spec == '' and 'index' or spec)
  end
  local lspec, rspec
  if     mode == 'staged'   then lspec, rspec = 'HEAD', ''
  elseif mode == 'head'     then lspec, rspec = 'HEAD', 'work'
  else                           lspec, rspec = '', 'work' end
  local ll, llab = side(lspec)
  local rl, rlab = side(rspec)
  return ll, path .. '  [' .. llab .. ']', rl, path .. '  [' .. rlab .. ']'
end

-- Show `path` as old│new. `opts.staged` diffs HEAD→index; otherwise index→work,
-- and when that's empty (fully-staged file) it falls back to HEAD→working so the
-- view is never a blank "identical" fold. `opts.left`/`opts.right` = explicit revs.
function M.file_diff(cwd, path, opts)
  opts = opts or {}
  local ft = ft_of(path)

  local left_lines, left_label, right_lines, right_label
  if opts.left ~= nil or opts.right ~= nil then
    local lrev, rrev = opts.left or 'HEAD', opts.right or ''
    left_lines,  left_label  = show(cwd, lrev, path) or {}, path .. '  [' .. lrev .. ']'
    right_lines, right_label = show(cwd, rrev, path) or {}, path .. '  [' .. (rrev == '' and 'index' or rrev) .. ']'
  else
    local mode = opts.staged and 'staged' or 'unstaged'
    left_lines, left_label, right_lines, right_label = sides(cwd, path, mode)
    if same(left_lines, right_lines) then
      -- No diff for the requested pair → show everything vs HEAD instead.
      local ll, llab, rl, rlab = sides(cwd, path, 'head')
      if same(ll, rl) then
        if not opts.quiet then vim.notify('No changes for ' .. path, vim.log.levels.INFO) end
        return false
      end
      left_lines, left_label, right_lines, right_label = ll, llab, rl, rlab
    end
  end

  ensure_diffopt()
  busy = true   -- our own scratch churn below must not trip the BufWipeout watcher
  local v = begin_view()
  clear_extra()
  -- A diff that was not opened from the commit list must not `q` back into it.
  if v.list and not opts.from_list then
    local stale = v.list.buf
    v.list = nil
    vim.schedule(function() drop_hidden(stale) end)
  end
  -- Remember the changed-file cursor for ]f/[f, if the caller supplied one.
  v.nav = opts.files and { cwd = cwd, files = opts.files, idx = opts.idx } or nil

  -- ]f/[f step through changed files; count shows position when navigating.
  local pos = v.nav and (' (' .. v.nav.idx .. '/' .. #v.nav.files .. ')') or ''

  local lb = scratch(left_lines, 'diff:old ' .. left_label, ft)
  api.nvim_win_set_buf(v.center, lb)
  api.nvim_set_current_win(v.center)
  set_winbar(v.center, '  ◀ ' .. left_label)

  vim.cmd 'rightbelow vsplit'
  local rwin = api.nvim_get_current_win()
  local rb   = scratch(right_lines, 'diff:new ' .. right_label, ft)
  api.nvim_win_set_buf(rwin, rb)
  local hint = (v.nav and '   ]f/[f files' or '') .. '   ]c/[c hunks   q ' .. (v.list and 'back' or 'close')
  set_winbar(rwin, '  ▶ ' .. right_label .. pos .. hint)
  v.extra = { rwin }

  if v.nav then
    for _, b in ipairs { lb, rb } do
      vim.keymap.set('n', ']f', M.next_file, { buffer = b, nowait = true, silent = true })
      vim.keymap.set('n', '[f', M.prev_file, { buffer = b, nowait = true, silent = true })
    end
  end

  for _, w in ipairs { v.center, rwin } do
    api.nvim_win_call(w, function()
      vim.cmd 'diffthis'
      vim.wo.foldlevel = 0
      vim.wo.wrap = false
    end)
  end
  api.nvim_set_current_win(rwin)
  api.nvim_win_call(rwin, function() pcall(vim.cmd, 'normal! gg]c') end)
  busy = false
  return true
end

-- Step to the next/prev changed file in the active diff view.
local function step_file(delta)
  local v = M._view
  if not (v and v.nav) then return end
  local n = v.nav
  local i = n.idx + delta
  -- Entries with nothing to show (untracked directory, submodule, empty new
  -- file) are skipped, otherwise the cursor could never get past them.
  while i >= 1 and i <= #n.files do
    local f = n.files[i]
    if M.file_diff(n.cwd, f.path, { files = n.files, idx = i, staged = f.staged, quiet = true }) then
      return
    end
    i = i + delta
  end
  vim.notify('No more changed files', vim.log.levels.INFO)
end
function M.next_file() step_file(1)  end
function M.prev_file() step_file(-1) end

-- Diff a file with ]f/[f cycling over the repo's whole changed-file set.
function M.diff_from(cwd, path, staged)
  local files = changed_files(cwd)
  for i, f in ipairs(files) do
    if f.path == path and f.staged == staged then
      M.file_diff(cwd, path, { files = files, idx = i, staged = staged })
      return
    end
  end
  M.file_diff(cwd, path, { staged = staged })
end

-- Diff whichever file is in the current buffer against the index.
function M.diff_current()
  local abs = fn.expand('%:p')
  if abs == '' then vim.notify('No file in buffer', vim.log.levels.WARN) return end
  local cwd = fn.systemlist({ 'git', '-C', fn.expand('%:p:h'), 'rev-parse', '--show-toplevel' })[1]
  -- systemlist captures stderr, so a failed rev-parse yields the "fatal: …" line,
  -- not '' — gate on the exit code, else it'd become a bogus cwd.
  if vim.v.shell_error ~= 0 or not cwd or cwd == '' then
    vim.notify('Not a git repo', vim.log.levels.WARN) return
  end
  local rel = fn.fnamemodify(abs, ':.')
  if abs:sub(1, #cwd) == cwd then rel = abs:sub(#cwd + 2) end
  M.diff_from(cwd, rel, false)
end

-- ── commit list (history / log) ──────────────────────────────────────────────────

local LOG_FMT = '%h%x09%an%x09%ad%x09%s'

local function parse_log(out)
  local commits = {}
  for _, line in ipairs(out) do
    local h, an, ad, s = line:match('^(%S+)\t(.-)\t(.-)\t(.*)$')
    if h then commits[#commits + 1] = { hash = h, author = an, date = ad, subject = s } end
  end
  return commits
end

-- A center-window list of commits. `on_select(commit)` fires on <CR>.
local function commit_list(cwd, title, commits, on_select)
  local lines, hls = {}, {}
  local function add(s, hl)
    lines[#lines + 1] = s
    if hl then hls[#hls + 1] = { #lines - 1, 0, -1, hl } end
  end
  add('')
  add('  ' .. title, 'CSTreeDir')
  add('')
  local row_to_commit = {}
  for _, c in ipairs(commits) do
    add(('  %s  %s  %s'):format(c.hash, c.date, c.subject))
    row_to_commit[#lines] = c
    hls[#hls + 1] = { #lines - 1, 2, 2 + #c.hash, 'DiagnosticHint' }               -- hash
    hls[#hls + 1] = { #lines - 1, 4 + #c.hash, 4 + #c.hash + #c.date, 'Comment' }   -- date
  end
  if #commits == 0 then add('  (no commits)', 'Comment') end
  add('')
  add('  <CR> open   q back', 'CSInfo')

  busy = true
  local v = begin_view()
  clear_extra()
  local buf = scratch(lines, title, 'cs_gitlog')
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  local lns = api.nvim_create_namespace('cs_gitlog')
  for _, h in ipairs(hls) do api.nvim_buf_add_highlight(buf, lns, h[4], h[1], h[2], h[3]) end
  -- The list outlives the commit it opens, so `q` there can come back to it.
  vim.bo[buf].bufhidden = 'hide'
  local old = v.list and v.list.buf
  v.list = { buf = buf, winbar = '  ' .. title .. '   <CR> open   q close', cursor = { 1, 0 } }
  api.nvim_win_set_buf(v.center, buf)
  api.nvim_set_current_win(v.center)
  if old ~= buf then drop_hidden(old) end
  vim.wo[v.center].cursorline = true
  set_winbar(v.center, v.list.winbar)
  busy = false

  vim.keymap.set('n', '<CR>', function()
    local c = row_to_commit[api.nvim_win_get_cursor(v.center)[1]]
    if not c then return end
    if M._view and M._view.list and M._view.list.buf == buf then
      M._view.list.cursor = api.nvim_win_get_cursor(v.center)
    end
    on_select(c)
  end, { buffer = buf, nowait = true, silent = true })
end

-- History of a single file: pick a commit → diff that file commit^ vs commit.
function M.file_history(cwd, path)
  local out = fn.systemlist { 'git', '-C', cwd, 'log', '-n', '500',
    '--format=' .. LOG_FMT, '--date=short', '--', path }
  commit_list(cwd, 'HISTORY  ' .. path, parse_log(out), function(c)
    M.file_diff(cwd, path, { left = c.hash .. '^', right = c.hash, from_list = true })
  end)
end

-- Repo-wide log: pick a commit → show its full diff (unified) in the center.
-- Synchronous git log would freeze the UI on huge histories — cap it. 500
-- commits is plenty for a picker; older history stays reachable via lazygit.
function M.repo_log(cwd)
  local out = fn.systemlist { 'git', '-C', cwd, 'log', '-n', '500',
    '--format=' .. LOG_FMT, '--date=short' }
  commit_list(cwd, 'LOG  ' .. fn.fnamemodify(cwd, ':t'), parse_log(out), function(c)
    local diff = fn.systemlist { 'git', '-C', cwd, 'show', '--stat', '-p', c.hash }
    busy = true
    local v = begin_view()
    clear_extra()
    local buf = scratch(diff, 'commit ' .. c.hash, 'git')
    api.nvim_win_set_buf(v.center, buf)
    api.nvim_set_current_win(v.center)
    set_winbar(v.center, '  commit ' .. c.hash .. '  ' .. c.subject .. '   q back')
    busy = false
  end)
end

-- ── entry points ─────────────────────────────────────────────────────────────────

-- Git toplevel for `dir` (default: the active repo, which is not necessarily
-- the cwd in a multi-repo workspace). nil — after saying so — outside a repo.
local function repo_root(dir)
  if not dir then
    local ok, repos = pcall(require, 'workspace.repos')
    dir = (ok and repos.active_cwd()) or fn.getcwd()
  end
  local top = fn.systemlist({ 'git', '-C', dir, 'rev-parse', '--show-toplevel' })[1]
  -- On failure systemlist returns the "fatal: …" stderr line, not a path.
  if vim.v.shell_error ~= 0 or not top or top == '' then
    vim.notify('Not a git repository: ' .. fn.fnamemodify(dir, ':~'), vim.log.levels.WARN)
    return nil
  end
  return top
end

function M.setup()
  ensure_diffopt()
  local map = vim.keymap.set
  local function cur_rel()
    local abs = fn.expand('%:p')
    if abs == '' then
      vim.notify('No file in buffer', vim.log.levels.WARN)
      return nil, nil
    end
    local root = repo_root(fn.expand('%:p:h'))
    if not root then return nil, nil end
    local rel  = (abs:sub(1, #root) == root) and abs:sub(#root + 2) or fn.fnamemodify(abs, ':.')
    return root, rel
  end
  local function log()
    local root = repo_root()
    if root then M.repo_log(root) end
  end

  map('n', '<leader>gd', M.diff_current,
    { desc = 'Git: diff current file (side-by-side)', silent = true })
  map('n', '<leader>gh', function()
    local root, rel = cur_rel()
    if rel then M.file_history(root, rel) end
  end, { desc = 'Git: file history', silent = true })
  map('n', '<leader>gl', log,
    { desc = 'Git: repo log', silent = true })
  map('n', '<leader>gD', M.close, { desc = 'Git: close diff', silent = true })

  local cmd = api.nvim_create_user_command
  cmd('WSDiff',        function() M.diff_current() end, { desc = 'Side-by-side diff of the current file' })
  cmd('WSFileHistory', function()
    local root, rel = cur_rel()
    if rel then M.file_history(root, rel) end
  end, { desc = 'Commit history of the current file' })
  cmd('WSLog',       log,                                    { desc = 'Repo commit log' })
  cmd('WSDiffClose', function() M.close() end,              { desc = 'Close the git diff view' })
end

return M
