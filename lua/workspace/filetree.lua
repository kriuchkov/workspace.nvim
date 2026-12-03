-- Minimal file tree sidebar — replaces neo-tree.
local M = {}

local api = vim.api
local fn  = vim.fn
local uv  = vim.uv
local git = require('workspace.git')
local ns  = api.nvim_create_namespace 'cs_filetree'

local ALWAYS_HIDE = { ['.git'] = true, ['.DS_Store'] = true }

local GIT_HL = {
  M = 'CSTreeGitMod', A = 'CSTreeGitAdd', D = 'CSTreeGitDel',
  R = 'CSTreeGitMod', C = 'CSTreeGitMod', U = 'CSTreeGitCon',
  ['?'] = 'CSTreeGitNew', ['!'] = 'CSTreeGitIgn',
}

-- Sidebar state
local S = {
  win          = nil,
  buf          = nil,
  root         = nil,
  expanded     = {},
  show_hidden  = true,
  entries      = {},   -- { depth, name, path, is_dir }
  git_map      = {},   -- abs_path → status char
  git_root     = nil,
  ignored_set  = {},   -- abs_path → true  (gitignored dirs/files, for subtree propagation)
  _sticky      = false, -- true = auto-reopen if window is force-closed
}

-- ── Git ───────────────────────────────────────────────────────────────────────

-- Collect the git roots whose file-level status we need. Single-repo: the tree's
-- own git root. Multi-repo: only repos the user has expanded (their files are
-- visible) — avoids running `git status` across every repo on each refresh.
local function git_roots()
  local ok, repos = pcall(require, 'workspace.repos')
  if ok and repos.is_multi() then
    local roots = {}
    for _, m in ipairs(repos.list()) do
      -- changed-only mode needs the full change set, so scan every repo then.
      if S.changed_only or S.expanded[m.abspath] then roots[#roots + 1] = m.abspath end
    end
    return roots
  end
  local gr = git.root(S.root)
  return gr and { gr } or {}
end

-- In a multi-repo workspace the tree is rooted at the workspace root so every
-- member repo is visible; otherwise it falls back to cwd.
local function default_root()
  local ok, repos = pcall(require, 'workspace.repos')
  if ok and repos.is_multi() then return repos.root() end
  return fn.getcwd()
end

local REPO_GLYPH = vim.fn.nr2char(0xf1b2)  -- cube — marks a member repo root

-- Repo lookups are hot (every dir node, every render). Cache abspath→member and
-- the active repo once per render instead of re-scanning repos.list() each time.
local function build_repo_cache()
  S.repo_set, S.active_path = {}, nil
  local ok, repos = pcall(require, 'workspace.repos')
  if not (ok and repos.is_multi()) then return end
  for _, m in ipairs(repos.list()) do S.repo_set[m.abspath] = m end
  local a = repos.active()
  S.active_path = a and a.abspath or nil
end

local function repo_member(path)      return S.repo_set and S.repo_set[path] or nil end
local function is_repo_path(path)     return repo_member(path) ~= nil end
local function active_repo_path()     return S.active_path end

-- Annotation (branch ●dirty ↑ahead ↓behind) for a repo root, from the cached
-- status — no git call here.
local function repo_annotation(m)
  local repos = require('workspace.repos')
  local st = repos.status(m)
  if not st or (st.pending and st.ts == 0) then repos.refresh_status(m); return '  …' end
  local s = st.branch ~= '' and ('  ' .. st.branch) or ''
  if st.dirty  > 0 then s = s .. ' ●' .. st.dirty  end
  if st.ahead  > 0 then s = s .. ' ↑' .. st.ahead  end
  if st.behind > 0 then s = s .. ' ↓' .. st.behind end
  return s
end

-- Name highlight for a repo root: active wins, then dirty, then ahead, else clean.
local function repo_name_hl(m, active)
  if active then return 'CSTreeRepoActive' end
  local st = require('workspace.repos').status(m)
  if st and st.dirty  and st.dirty  > 0 then return 'CSTreeRepoDirty' end
  if st and st.ahead  and st.ahead  > 0 then return 'CSTreeRepoAhead' end
  return 'CSTreeRepoClean'
end

-- ── Diagnostics ───────────────────────────────────────────────────────────────
-- Diagnostics exist only for loaded buffers (open files). Map their paths to
-- error/warn counts; dir/repo nodes aggregate the files beneath them.

local function build_diag()
  local m = {}
  for _, b in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(b) then
      local name = api.nvim_buf_get_name(b)
      if name ~= '' then
        local ok, c = pcall(vim.diagnostic.count, b)
        if ok then
          local e = c[vim.diagnostic.severity.ERROR] or 0
          local w = c[vim.diagnostic.severity.WARN] or 0
          if e > 0 or w > 0 then m[name] = { e = e, w = w } end
        end
      end
    end
  end
  return m
end

-- Returns the badge text + the byte length of its error part (for highlighting).
local function diag_badge(path, is_dir)
  if not S.diag or not next(S.diag) then return nil end
  local e, w = 0, 0
  if is_dir then
    for p, c in pairs(S.diag) do
      if p:sub(1, #path + 1) == path .. '/' then e = e + c.e; w = w + c.w end
    end
  else
    local c = S.diag[path]; if c then e, w = c.e, c.w end
  end
  if e == 0 and w == 0 then return nil end
  local etext = e > 0 and ('  ✖' .. e) or ''
  local wtext = w > 0 and ('  ⚠' .. w) or ''
  return etext .. wtext, #etext
end

-- Git status is never waited for: the tree is drawn from whatever the shared
-- git layer has cached and redrawn when a newer answer lands.

-- Rebuild git_map / ignored_set from the cached statuses of the current roots.
local function apply_git()
  S.git_stale = false
  S.git_map, S.ignored_set, S.has_git = {}, {}, false
  for _, gr in ipairs(git_roots()) do
    local res = git.cached(gr)
    if res and res.ok then
      S.has_git = true
      for _, e in ipairs(res.entries) do
        S.git_map[gr .. '/' .. e.path] = (e.x ~= ' ' and e.x) or e.y
      end
      -- ignored entries let us grey out gitignored paths
      for _, e in ipairs(res.ignored) do
        local abs = gr .. '/' .. e.path
        S.git_map[abs] = '!'
        S.ignored_set[abs] = true
      end
    end
  end
end

local render   -- defined below

-- One redraw for a burst of triggers (several repos answering, an event storm).
local render_timer = assert(uv.new_timer())
local function render_soon(ms)
  render_timer:stop()
  render_timer:start(ms, 0, vim.schedule_wrap(function()
    if S.win and api.nvim_win_is_valid(S.win) then render() end
  end))
end

-- Ask for the statuses of the current roots; returns how many were asked.
-- `force`: the repos are known to have changed (the git layer then waits
-- `delay` ms, default ~150, so every view reacting to the same save shares one
-- process per repo). The tree is redrawn when an answer lands.
local function request_git(force, delay)
  local roots = git_roots()
  for _, gr in ipairs(roots) do
    git.status(gr, { ignored = true, force = force or nil, delay = delay }, function()
      -- The tree may be gone by now. An answer for roots that are no longer
      -- shown is harmless: the redraw reads the cache of the current ones.
      if not (S.win and api.nvim_win_is_valid(S.win)) then return end
      S.git_stale = true
      render_soon(20)
    end)
  end
  return #roots
end

-- Use what is cached for the render that follows and refresh in the background.
-- `force` is for user actions that changed the repo: fetch again, right away.
local function refresh_git(force)
  request_git(force, force and 0 or nil)
  S.git_stale = true
end

-- Pure: returns true when path is a descendant of any entry in ignored_set
local function is_ignored(path, ignored_set)
  -- Walk up the ancestors: O(depth) per path instead of a pass over every
  -- ignored entry (a repo can have thousands) for every visible row.
  local up = path:match('^(.*)/[^/]*$')
  while up and up ~= '' do
    if ignored_set[up] then return true end
    up = up:match('^(.*)/[^/]*$')
  end
  return false
end

local function git_hl(path)
  if not S.has_git then return nil end
  if S.git_map[path] then return GIT_HL[S.git_map[path]] end
  if is_ignored(path, S.ignored_set) then return 'CSTreeGitIgn' end
  return nil
end

-- ── Scanning ──────────────────────────────────────────────────────────────────

local function visible(name)
  return not ALWAYS_HIDE[name] and (S.show_hidden or name:sub(1, 1) ~= '.')
end

-- A directory entry's kind comes with the listing; only a link needs a stat.
local function is_dir_entry(dir, name, kind)
  if kind == 'directory' then return true end
  if kind == 'link' or kind == 'unknown' or not kind then
    local st = uv.fs_stat(dir .. '/' .. name)
    return st ~= nil and st.type == 'directory'
  end
  return false
end

-- The single visible child of `dir` (name, is_dir), or nil when it has none or
-- several. This runs for every directory row on every render, and opening a
-- directory costs far more than a stat — so the answer is kept for as long as
-- the directory's mtime (which moves when an entry is added or removed) stands.
local child_cache = {}   -- dir -> { sec, nsec, hidden, name, is_dir }

local function only_child(dir)
  local st = uv.fs_stat(dir)
  if not st then return nil end
  local c = child_cache[dir]
  if c and c.sec == st.mtime.sec and c.nsec == st.mtime.nsec and c.hidden == S.show_hidden then
    return c.name, c.is_dir
  end
  -- A directory's link count is a lower bound on its entries (+2): with four or
  -- more, at least two are visible (only ALWAYS_HIDE can hide a non-dot name),
  -- so it is not a single-child chain — known without opening it. Filesystems
  -- that report no useful count just fall through to the read below.
  if S.show_hidden and st.nlink - 2 >= 4 then return nil end

  -- A few entries are enough; a package dir can hold thousands of files.
  local handle = uv.fs_opendir(dir, nil, 8)
  if not handle then return nil end
  local name, kind, n = nil, nil, 0
  while n < 2 do
    local batch = uv.fs_readdir(handle)
    if not batch then break end
    for _, ent in ipairs(batch) do
      if visible(ent.name) then
        n = n + 1
        name, kind = ent.name, ent.type
        if n > 1 then break end
      end
    end
  end
  uv.fs_closedir(handle)
  local is_dir = false
  if n == 1 then is_dir = is_dir_entry(dir, name, kind) else name = nil end

  -- A directory touched this very second can change again without its mtime
  -- moving (coarse filesystem clocks): not trusted until it has settled.
  if os.time() - st.mtime.sec >= 2 then
    child_cache[dir] = { sec = st.mtime.sec, nsec = st.mtime.nsec, hidden = S.show_hidden,
                         name = name, is_dir = is_dir }
  else
    child_cache[dir] = nil
  end
  return name, is_dir
end

-- "Compact folders" (VS Code style): collapse a chain of single-child directories
-- into one node (internal/core/ports). Stops at repo roots so they keep their own
-- annotated node. Returns the deepest path + the combined display name.
local function compact(dir, name)
  local disp, real = name, dir
  while true do
    local kid, kid_is_dir = only_child(real)
    if not kid then break end
    local child = real .. '/' .. kid
    if not kid_is_dir or is_repo_path(child) then break end
    disp, real = disp .. '/' .. kid, child
  end
  return real, disp
end

local function scan(dir, depth)
  local handle = uv.fs_scandir(dir)
  if not handle then return {} end
  -- One pass for names and kinds: a stat per name inside the sort comparator
  -- was most of the render time in a large directory.
  local items = {}
  while true do
    local name, kind = uv.fs_scandir_next(handle)
    if not name then break end
    if visible(name) then
      items[#items + 1] = { name = name, is_dir = is_dir_entry(dir, name, kind), key = name:lower() }
    end
  end

  table.sort(items, function(a, b)
    if a.is_dir ~= b.is_dir then return a.is_dir end
    return a.key < b.key
  end)

  local entries = {}
  for _, item in ipairs(items) do
    local name = item.name
    local path = dir .. '/' .. name
    if item.is_dir then
      local real, disp = compact(path, name)
      table.insert(entries, { depth = depth, name = disp, path = real, is_dir = true })
      if S.expanded[real] then
        for _, child in ipairs(scan(real, depth + 1)) do
          table.insert(entries, child)
        end
      end
    else
      table.insert(entries, { depth = depth, name = name, path = path, is_dir = false })
    end
  end
  return entries
end

-- Changed-only view: build the tree from git_map (changed files across repos),
-- emitting each file's ancestor dirs on first encounter. All dirs are expanded.
local function scan_changed()
  local files = {}
  for abs, ch in pairs(S.git_map) do
    if ch ~= '!' and abs:sub(1, #S.root + 1) == S.root .. '/'
       and fn.isdirectory(abs) ~= 1 then
      files[#files + 1] = abs
    end
  end
  table.sort(files)

  local entries, seen = {}, {}
  for _, abs in ipairs(files) do
    local parts = vim.split(abs:sub(#S.root + 2), '/')
    local acc = S.root
    for i = 1, #parts - 1 do
      acc = acc .. '/' .. parts[i]
      if not seen[acc] then
        seen[acc] = true
        entries[#entries + 1] = { depth = i - 1, name = parts[i], path = acc, is_dir = true }
      end
    end
    entries[#entries + 1] = { depth = #parts - 1, name = parts[#parts], path = abs, is_dir = false }
  end
  return entries
end

-- ── Icons ─────────────────────────────────────────────────────────────────────

local FALLBACK_ICONS = {
  lua='', py='', go='', rs='', ts='󰛦', js='', sh='',
  md='', json='', yaml='', yml='', toml='', txt='',
  vim='', css='', html='', c='', cpp='', h='',
  png='', jpg='', svg='', gif='',
  zip='', gz='', tar='', lock='',
}

local function get_file_icon(name, is_dir, expanded)
  if is_dir then
    return expanded and '▾ ' or '▸ ', 'CSTreeDirIcon'
  end
  -- Use mini.icons for the glyph only — always apply CSTreeFileIcon (no rainbow bg/fg)
  local ok, icon = pcall(function()
    local i = MiniIcons.get('file', name)  ---@diagnostic disable-line
    return i
  end)
  if ok and icon then return icon .. ' ', 'CSTreeFileIcon' end
  local ext = name:match('%.([^.]+)$') or ''
  return (FALLBACK_ICONS[ext] or '') .. ' ', 'CSTreeFileIcon'
end

-- ── Rendering ─────────────────────────────────────────────────────────────────

-- Mark e.is_last on every entry (no later sibling at the same depth) for the
-- indent guides. O(n · maxdepth): walk backwards tracking whether a later
-- sibling exists per depth; crossing to a shallower depth resets deeper levels.
local function compute_is_last(entries)
  local seen = {}   -- depth -> a later sibling exists
  for i = #entries, 1, -1 do
    local d = entries[i].depth
    entries[i].is_last = not seen[d]
    seen[d] = true
    for dd in pairs(seen) do if dd > d then seen[dd] = nil end end
  end
end

function render()
  if not (S.buf and api.nvim_buf_is_valid(S.buf)) then return end
  build_repo_cache()
  if S.git_stale then apply_git() end
  if S.diag == nil or S.diag_dirty then S.diag = build_diag(); S.diag_dirty = false end
  S.entries = S.changed_only and scan_changed() or scan(S.root, 0)
  compute_is_last(S.entries)

  -- Header: icon + project name (bold), dimmer full path below
  local project  = fn.fnamemodify(S.root, ':t')
  local fullpath = fn.fnamemodify(S.root, ':~')
  local hint     = S.changed_only and '  ·changes'
                or (not S.show_hidden and '  ·hidden' or '')
  local lines = {
    ' 󰉋 ' .. project .. hint,
    '  ' .. fullpath,
  }
  local hls = {}
  local function hi(ln, cs, ce, grp) table.insert(hls, { ln, cs, ce, grp }) end

  hi(0, 0, -1, 'CSTreeRoot')
  hi(1, 0, -1, 'CSTreePath')

  -- anc_last[d] = is_last of the current ancestor at depth d. Maintained as we
  -- walk in DFS order so the indent guides cost O(depth), not a backward scan.
  local anc_last = {}
  for idx, e in ipairs(S.entries) do
    -- Build indent: guide char per ancestor level
    local indent = ' '
    for d = 0, e.depth - 1 do
      indent = indent .. (anc_last[d] and '  ' or '│ ')
    end
    anc_last[e.depth] = e.is_last

    -- Connector: ├ or └ (only for depth > 0)
    local connector = e.depth == 0 and '  '
                   or (e.is_last     and '└ ' or '├ ')

    local icon, icon_hl = get_file_icon(e.name, e.is_dir, S.expanded[e.path])
    local member = e.is_dir and repo_member(e.path) or nil
    local active = member and (e.path == active_repo_path()) or false
    local glyph  = member and (REPO_GLYPH .. ' ') or ''
    local annot  = member and repo_annotation(member) or nil
    local badge, elen = diag_badge(e.path, e.is_dir)
    local line = indent .. connector .. icon .. glyph .. e.name .. (annot or '') .. (badge or '')
    lines[#lines + 1] = line

    local ln        = #lines - 1
    local icon_col  = #indent + #connector
    local glyph_col = icon_col + #icon
    local name_col  = glyph_col + #glyph
    local name_end  = name_col + #e.name
    hi(ln, 0, icon_col, 'CSTreeGuide')          -- dim the structural prefix
    hi(ln, icon_col, glyph_col, icon_hl)         -- chevron
    if member then
      hi(ln, glyph_col, name_col, active and 'CSTreeRepoActive' or 'CSTreeRepoGlyph')
      hi(ln, name_col, name_end, repo_name_hl(member, active))
    else
      hi(ln, name_col, name_end, git_hl(e.path) or (e.is_dir and 'CSTreeDir' or 'CSTreeFile'))
    end
    if annot then hi(ln, name_end, name_end + #annot, 'Comment') end
    if badge then
      local bcol = name_end + #(annot or '')
      if elen > 0          then hi(ln, bcol, bcol + elen, 'DiagnosticError') end
      if #badge > elen     then hi(ln, bcol + elen, bcol + #badge, 'DiagnosticWarn') end
    end
  end

  if S.changed_only and #S.entries == 0 then
    lines[#lines + 1] = '  (no changes)'
    hi(#lines - 1, 0, -1, 'Comment')
  end

  -- Footer hint so `?` is discoverable without opening the help first.
  lines[#lines + 1] = '  ? help'
  hi(#lines - 1, 0, -1, 'CSTreeGuide')

  api.nvim_set_option_value('modifiable', true,  { buf = S.buf })
  api.nvim_buf_set_lines(S.buf, 0, -1, false, lines)
  api.nvim_set_option_value('modifiable', false, { buf = S.buf })
  api.nvim_buf_clear_namespace(S.buf, ns, 0, -1)
  for _, h in ipairs(hls) do
    api.nvim_buf_add_highlight(S.buf, ns, h[4], h[1], h[2], h[3])
  end
end

-- ── Actions ───────────────────────────────────────────────────────────────────

local HEADER_LINES = 2  -- project name + full path

local function entry_at_cursor()
  if not (S.win and api.nvim_win_is_valid(S.win)) then return end
  local row = api.nvim_win_get_cursor(S.win)[1]
  return S.entries[row - HEADER_LINES]
end

-- Route files into the shell's single center window. Delegating here (instead of
-- a private editor-window search) keeps one source of truth for "the editor":
-- a private search with narrower criteria used to miss a center holding a
-- terminal / start screen and split a second editor beside it.
local function editor_win()
  return require('workspace.shell').center()
end

local function open_or_expand()
  local e = entry_at_cursor()
  if not e then return end
  if e.is_dir then
    S.expanded[e.path] = not S.expanded[e.path] or nil
    render()
  else
    api.nvim_set_current_win(editor_win())
    vim.cmd('noswapfile edit ' .. fn.fnameescape(e.path))
  end
end

local function collapse_or_parent()
  local e = entry_at_cursor()
  if not e then return end
  if e.is_dir and S.expanded[e.path] then
    S.expanded[e.path] = nil
    render()
    return
  end
  -- Walk up: inside a compacted chain (a/b/c shown as one node) the direct
  -- parent has no row of its own.
  local parent = fn.fnamemodify(e.path, ':h')
  while #parent > #S.root do
    for i, other in ipairs(S.entries) do
      if other.path == parent then
        api.nvim_win_set_cursor(S.win, { i + HEADER_LINES, 0 })
        return
      end
    end
    parent = fn.fnamemodify(parent, ':h')
  end
end

local function open_preview()
  local e = entry_at_cursor()
  if not e or e.is_dir then return end
  local wins = vim.tbl_filter(function(w)
    return w ~= S.win and api.nvim_win_is_valid(w)
      and vim.bo[api.nvim_win_get_buf(w)].buftype == ''
  end, api.nvim_list_wins())
  if wins[1] then
    local cur = api.nvim_get_current_win()
    api.nvim_set_current_win(wins[1])
    vim.cmd('noswapfile edit ' .. fn.fnameescape(e.path))
    api.nvim_set_current_win(cur)
  end
end

-- Absolute path with any trailing slash stripped, for buffer-name matching.
local function norm(path) return (fn.fnamemodify(path, ':p'):gsub('/$', '')) end

-- After a file/dir moves on disk, repoint open buffers so they don't keep
-- pointing at (and later overwrite) the old location. A moved directory is
-- handled by prefix-matching every buffer beneath it.
local function repoint(b, name)
  if not pcall(api.nvim_buf_set_name, b, name) then return end
  -- A renamed buffer is flagged "not edited": a plain :w then fails with E13
  -- (file exists) and the autosave's `silent! write` fails without a word.
  -- One forced write clears the flag. Unloaded buffers have no text to write.
  if api.nvim_buf_is_loaded(b) then
    pcall(api.nvim_buf_call, b, function() vim.cmd 'noautocmd silent! write!' end)
  end
end

local function sync_buffers(old, new)
  old, new = norm(old), norm(new)
  for _, b in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_valid(b) and vim.bo[b].buftype == '' then
      local name = api.nvim_buf_get_name(b)
      if name == old then
        repoint(b, new)
      elseif name:sub(1, #old + 1) == old .. '/' then
        repoint(b, new .. name:sub(#old + 1))
      end
    end
  end
end

-- Wipe any buffers backing a deleted file/dir (or files beneath a deleted dir).
local function wipe_buffers(path)
  path = norm(path)
  for _, b in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_valid(b) then
      local name = api.nvim_buf_get_name(b)
      if name == path or name:sub(1, #path + 1) == path .. '/' then
        require('workspace.shell').detach(b)
        pcall(api.nvim_buf_delete, b, { force = true })
      end
    end
  end
end

-- Directory a new entry should land in: the cursor entry when it's an expanded
-- dir, else that entry's parent; the root when the cursor is on nothing.
local function target_dir()
  local e = entry_at_cursor()
  if not e then return S.root end
  return (e.is_dir and S.expanded[e.path]) and e.path or fn.fnamemodify(e.path, ':h')
end

-- Create a file (or a folder when the name ends in '/'); intermediate dirs are
-- created too, so "a/b/c.lua" works. Reveals and selects the new entry.
local function new_file()
  local dir = target_dir()
  vim.ui.input({ prompt = 'New file (end with / for folder): ' }, function(name)
    if not name or name == '' then return end
    local is_dir = name:sub(-1) == '/'
    local path   = norm(dir .. '/' .. name)
    fn.mkdir(fn.fnamemodify(path, ':h'), 'p')
    if is_dir then
      fn.mkdir(path, 'p')
    elseif fn.filereadable(path) == 0 then
      local f = io.open(path, 'w'); if f then f:close() end
    end
    M.focus_path(path)
  end)
end

-- Create a folder (explicit counterpart to new_file's trailing-slash shortcut).
local function new_dir()
  local dir = target_dir()
  vim.ui.input({ prompt = 'New folder: ' }, function(name)
    if not name or name == '' then return end
    local path = norm(dir .. '/' .. name)
    fn.mkdir(path, 'p')
    M.focus_path(path)
  end)
end

local function rename_entry()
  local e = entry_at_cursor()
  if not e then return end
  -- A compacted chain (a/b/c) is one row but e.path is its last directory:
  -- offer just that segment, the prefix would be joined onto its parent again.
  local current = fn.fnamemodify(e.path, ':t')
  vim.ui.input({ prompt = 'Rename: ', default = current }, function(name)
    if not name or name == '' or name == current then return end
    local new_path = norm(fn.fnamemodify(e.path, ':h') .. '/' .. name)
    if fn.filereadable(new_path) == 1 or fn.isdirectory(new_path) == 1 then
      vim.notify('Target exists: ' .. name, vim.log.levels.ERROR); return
    end
    local ok, err = os.rename(e.path, new_path)
    if not ok then vim.notify('Rename failed: ' .. (err or ''), vim.log.levels.ERROR); return end
    sync_buffers(e.path, new_path)
    M.focus_path(new_path)
  end)
end

-- Move a file/dir to another path. The prompt is pre-filled with the path
-- relative to the tree root; a leading '/' or '~' is treated as absolute.
-- Missing parent directories are created.
local function move_entry()
  local e = entry_at_cursor()
  if not e then return end
  local default = e.path:sub(#S.root + 2)   -- strip "root/"
  vim.ui.input({ prompt = 'Move to: ', default = default, completion = 'dir' }, function(dest)
    if not dest or dest == '' then return end
    dest = fn.expand(dest)
    local target = norm(dest:sub(1, 1) == '/' and dest or (S.root .. '/' .. dest))
    if target == e.path then return end
    if fn.filereadable(target) == 1 or fn.isdirectory(target) == 1 then
      vim.notify('Target exists: ' .. target, vim.log.levels.ERROR); return
    end
    fn.mkdir(fn.fnamemodify(target, ':h'), 'p')
    local ok, err = os.rename(e.path, target)
    if not ok then vim.notify('Move failed: ' .. (err or ''), vim.log.levels.ERROR); return end
    sync_buffers(e.path, target)
    M.focus_path(target)
  end)
end

local function delete_entry()
  local e = entry_at_cursor()
  if not e then return end
  local label = e.is_dir and (e.name .. '/') or e.name
  local choice = vim.fn.confirm('Delete ' .. label .. '?', '&Yes\n&No', 2)
  if choice ~= 1 then return end
  if fn.delete(e.path, e.is_dir and 'rf' or '') ~= 0 then
    vim.notify('Delete failed: ' .. label, vim.log.levels.ERROR)
  else
    wipe_buffers(e.path)
  end
  refresh_git(true)
  render()
end

local function yank_path()
  local e = entry_at_cursor()
  local path = e and e.path or S.root
  local rel = fn.fnamemodify(path, ':~:.')
  vim.fn.setreg('+', rel)
  vim.fn.setreg('"', rel)
  vim.notify('Copied: ' .. rel, vim.log.levels.INFO)
end

local function change_root()
  local e = entry_at_cursor()
  if not e or not e.is_dir then return end
  S.root    = e.path
  S.expanded = {}
  refresh_git()
  render()
end

local function root_up()
  local parent = fn.fnamemodify(S.root, ':h')
  if parent == S.root then return end
  S.root = parent
  refresh_git()
  render()
end

local HELP_LINES = {
  '  Filetree keybindings',
  '  ─────────────────────────────────',
  '  <CR> / l   open file / expand dir',
  '  o          open (keep tree focus)',
  '  h          collapse / go to parent',
  '  n          new file (end / for folder)',
  '  N          new folder',
  '  r          rename',
  '  m          move',
  '  d          delete',
  '  y          yank path to clipboard',
  '  C          set dir as root',
  '  -          go up to parent root',
  '  i          repo info (workspace)',
  '  s          git stage / unstage',
  '  gd         git diff',
  '  c          changed-only view (toggle)',
  '  f          find files in this repo',
  '  H          toggle hidden files',
  '  R          refresh git status',
  '  q / <Esc>  close tree',
  '  ?          this help',
}

local function show_help()
  local buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_lines(buf, 0, -1, false, HELP_LINES)
  vim.bo[buf].modifiable = false
  local width  = 38
  local height = #HELP_LINES
  local win = api.nvim_open_win(buf, true, {
    relative  = 'editor',
    width     = width,
    height    = height,
    row       = math.floor((vim.o.lines   - height) / 2),
    col       = math.floor((vim.o.columns - width)  / 2),
    style     = 'minimal',
    border    = 'rounded',
    title     = ' Help ',
    title_pos = 'center',
  })
  local close = function() api.nvim_win_close(win, true) end
  for _, key in ipairs({ 'q', '<Esc>', '?' }) do
    vim.keymap.set('n', key, close, { buffer = buf, nowait = true, silent = true })
  end
end

-- Show the workspace info card for the repo at (or containing) the cursor entry.
local function repo_info()
  local e = entry_at_cursor()
  require('workspace.repos').show_info(e and e.path or S.root)
end

-- Fuzzy-find files within the repo at (or containing) the cursor entry.
local function find_in_repo()
  local e = entry_at_cursor()
  local path = e and e.path or S.root
  local repos = require('workspace.repos')
  repos.find_files(repos.at(path) or repos.of(path))
end

-- ── Inline git ────────────────────────────────────────────────────────────────

local function git_root_of(path)
  local ok, repos = pcall(require, 'workspace.repos')
  local m = ok and repos.of(path)
  if m then return m.abspath end
  return git.root(path)
end

-- Stage a file (or everything under a dir); toggles staged↔unstaged for a file.
local function git_stage()
  local e = entry_at_cursor()
  if not e then return end
  local root = git_root_of(e.path)
  if not root then vim.notify('Not in a git repo', vim.log.levels.WARN); return end
  local rel = e.path:sub(#root + 2)
  local C   = 'git -C ' .. fn.shellescape(root) .. ' '
  if e.is_dir then
    fn.system(C .. 'add -- ' .. fn.shellescape(rel))
  else
    local st = fn.systemlist(C .. 'status --porcelain -- ' .. fn.shellescape(rel))
    local x  = st[1] and st[1]:sub(1, 1) or ' '
    if x ~= ' ' and x ~= '?' then
      fn.system(C .. 'restore --staged -- ' .. fn.shellescape(rel))
    else
      fn.system(C .. 'add -- ' .. fn.shellescape(rel))
    end
  end
  refresh_git(true); render()
  pcall(function()
    local repos = require('workspace.repos')
    if repos.of(e.path) then repos.refresh_status(repos.of(e.path), true) end
  end)
end

-- Show the diff of the file at the cursor in a scratch split.
local function git_diff()
  local e = entry_at_cursor()
  if not e or e.is_dir then return end
  local root = git_root_of(e.path)
  if not root then vim.notify('Not in a git repo', vim.log.levels.WARN); return end
  local rel  = e.path:sub(#root + 2)
  local diff = fn.system('git -C ' .. fn.shellescape(root) .. ' diff HEAD -- ' .. fn.shellescape(rel))
  if vim.trim(diff) == '' then vim.notify('No diff for ' .. e.name, vim.log.levels.INFO); return end
  api.nvim_set_current_win(editor_win())
  vim.cmd 'botright new'
  local dbuf = api.nvim_get_current_buf()
  vim.bo[dbuf].buftype = 'nofile'; vim.bo[dbuf].bufhidden = 'wipe'
  vim.bo[dbuf].filetype = 'diff'
  api.nvim_buf_set_lines(dbuf, 0, -1, false, vim.split(diff, '\n'))
  vim.bo[dbuf].modifiable = false
  vim.keymap.set('n', 'q', '<cmd>bd<CR>', { buffer = dbuf, silent = true })
end

-- Toggle "changed-only" view: just the git-modified files across all repos.
local function toggle_changed()
  S.changed_only = (not S.changed_only) or nil
  refresh_git()   -- git_roots() now covers every repo while changed_only is on
  render()
end

-- ── Window ────────────────────────────────────────────────────────────────────

local function create_buf()
  local buf  = api.nvim_create_buf(false, true)
  vim.bo[buf].buftype   = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile  = false
  vim.bo[buf].filetype  = 'cs_filetree'

  local o = { buffer = buf, nowait = true, silent = true }
  local k = vim.keymap.set
  k('n', '<CR>',  open_or_expand,    o)
  k('n', 'l',     open_or_expand,    o)
  k('n', '<2-LeftMouse>', open_or_expand, o)
  k('n', 'o',     open_preview,      o)
  k('n', 'h',     collapse_or_parent,o)
  k('n', 'q',     M.close,           o)
  k('n', '<Esc>', M.close,           o)
  k('n', '\\',    M.close,           o)
  k('n', 'H',     function() S.show_hidden = not S.show_hidden; render() end, o)
  k('n', 'R',     function() refresh_git(true); render() end, o)
  k('n', 'n',     new_file,          o)
  k('n', 'N',     new_dir,           o)
  k('n', 'r',     rename_entry,      o)
  k('n', 'm',     move_entry,        o)
  k('n', 'd',     delete_entry,      o)
  k('n', 'y',     yank_path,         o)
  k('n', 'C',     change_root,       o)
  k('n', '-',     root_up,           o)
  k('n', 'i',     repo_info,         o)
  k('n', 's',     git_stage,         o)
  k('n', 'gd',    git_diff,          o)
  k('n', 'c',     toggle_changed,    o)
  k('n', 'f',     find_in_repo,      o)
  k('n', '?',     show_help,         o)
  -- The tree is wrap=false, so a horizontal mouse wheel shifts the whole tree
  -- sideways (names slide out of view) — never wanted in a fixed-width panel.
  k('n', '<ScrollWheelLeft>',  '<Nop>', o)
  k('n', '<ScrollWheelRight>', '<Nop>', o)
  return buf
end

-- anchor_win: when given, open to the RIGHT of it (used by the activity bar);
-- otherwise the tree is the leftmost split.
function M.open(root, anchor_win)
  if S.win and api.nvim_win_is_valid(S.win) then
    api.nvim_set_current_win(S.win)
    return
  end
  S.root = root or default_root()
  S.buf  = create_buf()

  -- Remember the anchor so reopens (toggle / reveal / sticky) stay to its right.
  if anchor_win and api.nvim_win_is_valid(anchor_win) then S.anchor = anchor_win end
  if S.anchor and api.nvim_win_is_valid(S.anchor) then
    api.nvim_set_current_win(S.anchor)
    vim.cmd 'rightbelow vsplit'
  else
    S.anchor = nil
    vim.cmd 'topleft vsplit'
  end
  S.win = api.nvim_get_current_win()
  api.nvim_win_set_buf(S.win, S.buf)
  api.nvim_win_set_width(S.win, 30)

  local wo = vim.wo[S.win]
  wo.number         = false
  wo.relativenumber = false
  wo.wrap           = false
  wo.signcolumn     = 'no'
  wo.cursorline     = true
  wo.winfixwidth    = true
  wo.winfixbuf      = true   -- Neovim 0.10+: prevents any buffer replacement in this window
  wo.scrolloff      = 0
  wo.winbar         = ''

  -- Auto-reopen if the window is closed by any means other than M.close()
  api.nvim_create_autocmd('WinClosed', {
    pattern  = tostring(S.win),
    once     = true,
    callback = function()
      S.win = nil
      pcall(function() require('workspace.sidebar').deactivated 'explorer' end)
      if S._sticky and S.buf and api.nvim_buf_is_valid(S.buf) then
        vim.schedule(M.open)
      end
    end,
  })

  refresh_git()
  render()
end

function M.close()
  S._sticky = false   -- intentional close — don't auto-reopen
  if S.win and api.nvim_win_is_valid(S.win) then
    local ok = pcall(api.nvim_win_close, S.win, true)
    if not ok and api.nvim_win_is_valid(S.win) then
      -- Tree is the last window — can't close it; show an empty buffer instead.
      api.nvim_set_current_win(S.win)
      vim.wo[S.win].winfixbuf = false
      vim.wo[S.win].winfixwidth = false   -- it is the content window now
      pcall(vim.cmd, 'enew')
      pcall(function() require('workspace.sidebar').deactivated 'explorer' end)
    end
  end
  S.win = nil
end

function M.toggle()
  if S.win and api.nvim_win_is_valid(S.win) then
    M.close()
  else
    S._sticky = true  -- reopened manually — stay sticky
    M.open()
  end
end

function M.reveal()
  local file = api.nvim_buf_get_name(0)
  if not (S.win and api.nvim_win_is_valid(S.win)) then M.open() end

  if file == '' then return end

  -- Expand all ancestor directories between root and the file
  local path = fn.fnamemodify(file, ':h')
  while path ~= S.root and #path > #S.root do
    S.expanded[path] = true
    local up = fn.fnamemodify(path, ':h')
    if up == path then break end
    path = up
  end

  refresh_git()
  render()

  for i, e in ipairs(S.entries) do
    if e.path == file then
      api.nvim_win_set_cursor(S.win, { i + HEADER_LINES, 0 })
      break
    end
  end
end

-- Reveal and focus an arbitrary path (used by the repos overview to jump into a
-- repo). Expands the target dir and all ancestors up to the tree root.
function M.focus_path(target)
  if not target or target == '' then return end
  if not (S.win and api.nvim_win_is_valid(S.win)) then M.open() end
  if target:sub(1, #S.root) ~= S.root then return end

  local path = target
  while #path >= #S.root do
    if fn.isdirectory(path) == 1 then S.expanded[path] = true end
    local up = fn.fnamemodify(path, ':h')
    if up == path or #up < #S.root then break end
    path = up
  end

  refresh_git()
  render()
  api.nvim_set_current_win(S.win)
  for i, e in ipairs(S.entries) do
    if e.path == target then
      pcall(api.nvim_win_set_cursor, S.win, { i + HEADER_LINES, 0 })
      break
    end
  end
end

-- ── Highlights ────────────────────────────────────────────────────────────────

local function setup_highlights()
  local hi = api.nvim_set_hl
  local c  = require('workspace.theme').colors()
  -- Header
  hi(0, 'CSTreeRoot',     { fg = c.fg, bold = true })
  hi(0, 'CSTreePath',     { fg = c.fg_dim })
  -- Tree entries
  hi(0, 'CSTreeGuide',    { fg = c.border })  -- structural chars: │ ├ └ connectors
  hi(0, 'CSTreeDirIcon',  { fg = c.blue })
  hi(0, 'CSTreeDir',      { fg = c.blue, bold = true })
  hi(0, 'CSTreeFile',     { fg = c.fg })
  -- Repo roots: a cube glyph + status-coloured name; active repo stands out.
  hi(0, 'CSTreeRepoGlyph',  { fg = c.fg_dim })
  hi(0, 'CSTreeRepoActive', { fg = c.cyan, bold = true })
  hi(0, 'CSTreeRepoClean',  { fg = c.fg, bold = true })
  hi(0, 'CSTreeRepoDirty',  { fg = c.warn, bold = true })
  hi(0, 'CSTreeRepoAhead',  { fg = c.green, bold = true })
  hi(0, 'CSTreeFileIcon', { fg = c.fg_dim })  -- single subdued colour for all file icons
  -- Git status
  hi(0, 'CSTreeGitMod',  { fg = c.git_change })
  hi(0, 'CSTreeGitAdd',  { fg = c.git_add_fg })
  hi(0, 'CSTreeGitDel',  { fg = c.git_delete })
  hi(0, 'CSTreeGitNew',  { fg = c.cyan })
  hi(0, 'CSTreeGitIgn',  { fg = c.fg_faint })
  hi(0, 'CSTreeGitCon',  { fg = c.red, bold = true })
end

function M.setup()
  setup_highlights()
  api.nvim_create_autocmd('User', { pattern = 'CSThemeApplied', callback = setup_highlights })

  -- Refresh diagnostic badges when diagnostics change. Debounced (300ms) — LSP
  -- pushes diagnostics rapidly while typing and a full re-render walks the FS.
  -- One reusable timer: a burst is hundreds of events, each restarting it.
  local diag_timer = assert(uv.new_timer())
  local diag_render = vim.schedule_wrap(function()
    if S.win and api.nvim_win_is_valid(S.win) then render() end
  end)
  api.nvim_create_autocmd({ 'DiagnosticChanged', 'BufDelete' }, {
    callback = function()
      S.diag_dirty = true   -- rebuild the diag map on the next render
      if not (S.win and api.nvim_win_is_valid(S.win)) then return end
      diag_timer:stop()
      diag_timer:start(300, 0, diag_render)
    end,
  })

  -- Guard: if any non-tree buffer lands in the tree window, redirect it
  api.nvim_create_autocmd('BufWinEnter', {
    callback = function()
      if not (S.win and api.nvim_win_is_valid(S.win)) then return end
      if api.nvim_get_current_win() ~= S.win then return end
      local buf = api.nvim_get_current_buf()
      if buf == S.buf then return end
      -- A foreign buffer opened in the tree window — move it out
      local path = api.nvim_buf_get_name(buf)
      -- Restore tree in its window immediately
      pcall(api.nvim_win_set_buf, S.win, S.buf)
      -- Then open the file in a proper editor window
      if path ~= '' and fn.filereadable(path) == 1 then
        local ew = editor_win()
        api.nvim_set_current_win(ew)
        pcall(vim.cmd, 'noswapfile edit ' .. fn.fnameescape(path))
      end
    end,
  })
  -- A save / focus regain: the repos (and the files on disk) may have changed.
  -- Nothing is done inline — fresh statuses are requested and the tree is
  -- redrawn once when they land (or shortly after, outside a repository).
  local function on_change()
    if not (S.win and api.nvim_win_is_valid(S.win)) then return end
    if request_git(true) == 0 then render_soon(150) end
  end
  api.nvim_create_autocmd('BufWritePost', { callback = on_change })

  -- Re-render when the active repo changes (switching files between member
  -- repos) so the active-repo root highlight follows the current file. The
  -- member list itself may have just arrived (async scan): new git roots.
  api.nvim_create_autocmd('User', {
    pattern = 'ClaudespaceRepoChanged',
    callback = function()
      if S.win and api.nvim_win_is_valid(S.win) then refresh_git(); render() end
    end,
  })

  -- Repo annotations are drawn from a cache that fills asynchronously: redraw
  -- once the answers are in (coalesced — one event per repo arrives in a burst).
  api.nvim_create_autocmd('User', {
    pattern = 'CSRepoStatus',
    callback = function()
      if S.win and api.nvim_win_is_valid(S.win) then render_soon(60) end
    end,
  })

  -- A cwd change (workspace switch, :cd) is a different project: follow it,
  -- or the tree keeps listing — and creating/deleting files in — the old one.
  api.nvim_create_autocmd('DirChanged', {
    callback = function()
      -- scheduled: repos re-reads its member list on this same event
      vim.schedule(function()
        if not (S.win and api.nvim_win_is_valid(S.win)) then return end
        local root = default_root()
        if root == S.root then return end
        S.root, S.expanded = root, {}
        refresh_git()
        render()
      end)
    end,
  })

  -- Re-scan on external changes (files added/removed outside nvim, e.g. git/CLI).
  -- render() always reads the disk fresh, so this just re-triggers it. Entering
  -- the tree only re-fetches a status that is no longer fresh.
  api.nvim_create_autocmd('FocusGained', { callback = on_change })
  api.nvim_create_autocmd('WinEnter', {
    callback = function()
      if S.win and api.nvim_get_current_win() == S.win then
        request_git()
        render_soon(150)
      end
    end,
  })

  vim.keymap.set('n', '\\', M.reveal, { silent = true, desc = 'File tree' })
end

-- ── Test exports (pure functions only, no UI) ─────────────────────────────────
M._test = {
  HEADER_LINES    = HEADER_LINES,
  compute_is_last = compute_is_last,
  is_ignored      = is_ignored,
  -- entry index → buffer row
  entry_to_row    = function(idx) return idx + HEADER_LINES end,
  -- buffer row → entry index (nil when cursor is on a header line)
  row_to_entry    = function(row) local i = row - HEADER_LINES; return i > 0 and i or nil end,
}

return M
