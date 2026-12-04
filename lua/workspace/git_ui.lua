-- Git source control:
--   * a REPOSITORIES overview panel (sidebar) — every workspace repo with its
--     branch/dirty/ahead/behind, nested under group dirs like the file tree;
--   * <CR> on a repo opens that repo's CHANGES / staging view in the center
--     window (roomy), where files are staged, diffed, committed and pushed.
local M = {}

local api = vim.api
local fn  = vim.fn
local G   = require('workspace.git')
local ns  = api.nvim_create_namespace('cs_gitui')

local _mini_icons_ok, MiniIcons = pcall(require, 'mini.icons')

-- Status letter + colour per porcelain code, VS Code-style (untracked → green U).
local STATUS_HL = {
  M = 'DiagnosticWarn',  A = 'DiagnosticOk',
  D = 'DiagnosticError', R = 'DiagnosticHint',
  ['?'] = 'DiagnosticOk', U = 'DiagnosticOk', ['!'] = 'Comment',
}
local STATUS_LETTER = { ['?'] = 'U' }

local function active_repo()
  local ok, repos = pcall(require, 'workspace.repos')
  local m = ok and repos.active()
  return (m and m.abspath) or fn.getcwd()
end

-- A workspace member is only shown in source control if it is actually a git
-- repo. Container dirs matched by the workspace globs (e.g. `services/`) have no
-- `.git` and nothing to commit — they still appear as group headers via their
-- children's paths, just not as a bare row. Cheap stat, no subprocess.
local function is_git_repo(abspath)
  return vim.uv.fs_stat(abspath .. '/.git') ~= nil
end

-- render() runs on every fold/cursor keystroke, and a fold doesn't change the
-- file list: a status younger than this is drawn as is, an older one is drawn
-- and refreshed in the background. r/s/commit force a refresh.
local STATUS_TTL_MS = 2000

-- Run git in `cwd` without a shell; returns (code, stdout, stderr).
local function git(cwd, args)
  local cmd = { 'git', '-C', cwd }
  vim.list_extend(cmd, args)
  local ok, res = pcall(function() return vim.system(cmd, { text = true }):wait() end)
  if not ok then return -1, '', tostring(res) end
  return res.code, res.stdout or '', res.stderr or ''
end

local function git_err(out, err)
  local msg = vim.trim(err ~= '' and err or out)
  return msg ~= '' and msg or 'git failed'
end

-- The `-z` status parser and the blocking entry list live in the shared git
-- layer; re-exported here for the diff view and existing callers.
M.parse_status_z = G.parse_status_z
M.status_entries = G.status_entries

-- Both panels show the same repo state, so an action in either one (or a save,
-- a focus return, a finished terminal job) repaints both.
local refresh = {}

-- Statuses arrive asynchronously, several repos in one burst: one repaint.
local repaint_pending = false
local function repaint()
  if repaint_pending then return end
  repaint_pending = true
  vim.schedule(function()
    repaint_pending = false
    if refresh.repos   then refresh.repos()   end
    if refresh.changes then refresh.changes() end
  end)
end

-- True while refresh_all re-renders: the repos are known to have changed, so
-- every status drawn in that pass is fetched again whatever its age.
local _force = false

-- Last known status of `root` for drawing now (nil before the first answer);
-- a missing / old / forced one is fetched in the background and repaints.
local function fetch(root)
  return (G.status(root, { max_age = STATUS_TTL_MS, force = _force or nil, delay = 0 }, repaint))
end

-- Staged / unstaged file lists for one repo; nil until its status is known.
local function parse_status(cwd)
  local res = fetch(cwd)
  if not res then return nil end
  local unstaged, staged = {}, {}
  for _, e in ipairs(res.entries) do
    if e.x ~= ' ' and e.x ~= '?' then
      table.insert(staged,   { status = e.x, path = e.path, orig = e.orig, dir = e.dir })
    end
    if e.y ~= ' ' then
      table.insert(unstaged, { status = e.y, path = e.path, orig = e.orig, dir = e.dir })
    end
  end
  return unstaged, staged
end

-- Repository root for `dir` (nil outside a repository) — a filesystem lookup.
local function toplevel(dir) return G.root(dir) end

-- Per-repo status line data: branch + dirty/ahead/behind; nil until known.
local function repo_status(abspath)
  local res = fetch(abspath)
  if not res then return nil end
  return { branch = res.detached and 'HEAD' or res.branch, upstream = res.upstream,
           ahead = res.ahead, behind = res.behind, dirty = #res.entries }
end

-- ── buffer render helper ───────────────────────────────────────────────────────

local function paint(buf, lines, hls)
  -- The CHANGES buffer is bufhidden='wipe'; an async flow (e.g. the Claude
  -- commit-message generation) can refresh after it's gone.
  if not api.nvim_buf_is_valid(buf) then return end
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, h in ipairs(hls) do
    api.nvim_buf_add_highlight(buf, ns, h[4], h[1], h[2], h[3])
  end
end

local function refresh_all()
  _force = true
  local ok, err = pcall(function()
    if refresh.repos   then refresh.repos()   end
    if refresh.changes then refresh.changes() end
  end)
  _force = false
  if not ok then error(err, 0) end
end

-- ── REPOSITORIES overview (sidebar) ────────────────────────────────────────────

-- The repo tree as a workspace.ui doc: its items are the row actions.
local function build_repos(selected)
  local ui = require('workspace.ui')
  local d  = ui.doc()

  local ok, repos = pcall(require, 'workspace.repos')
  local list = ok and repos.list() or {}
  -- No manifest: the scan only reports repos nested *under* the root (submodules,
  -- vendored clones, worktrees), so the repo we are standing in — resolved to its
  -- toplevel, since the cwd may be a subdirectory — has to be added here.
  if #list == 0 or (ok and repos.is_implicit and repos.is_implicit()) then
    local extra = {}
    for _, dir in ipairs { fn.getcwd(), active_repo() } do
      local top = toplevel(dir)
      local have = false
      for _, m in ipairs(list)  do if m.abspath == top then have = true end end
      for _, m in ipairs(extra) do if m.abspath == top then have = true end end
      if top and not have then
        local name = fn.fnamemodify(top, ':t')
        extra[#extra + 1] = { abspath = top, label = name, path = name }
      end
    end
    list = vim.list_extend(extra, list)
  end

  -- Build a path tree from the members. A node is a *repo* when a git member
  -- sits exactly at its path, a *container* when members nest under it — and can
  -- be both (e.g. `services` is a repo that also holds `services/*`). A both-node
  -- renders once, as a foldable repo header, so nothing is duplicated.
  local root = { children = {}, order = {} }
  local function ensure(path)
    local node = root
    local acc = ''
    for _, seg in ipairs(vim.split(path, '/')) do
      acc = acc == '' and seg or (acc .. '/' .. seg)
      if not node.children[seg] then
        node.children[seg] = { label = seg, path = acc, children = {}, order = {} }
        table.insert(node.order, seg)
      end
      node = node.children[seg]
    end
    return node
  end
  local count = 0
  for _, m in ipairs(list) do
    if is_git_repo(m.abspath) then           -- only real repos; container-only dirs stay implicit
      local n = ensure(m.path or m.label or '')
      if not n.is_repo then count = count + 1 end
      n.is_repo, n.abspath = true, m.abspath
    end
  end

  d:blank()
  d:section('Repositories', count)

  local collapsed = M._collapsed or {}
  local function walk(node, depth)
    table.sort(node.order)
    for _, seg in ipairs(node.order) do
      local n        = node.children[seg]
      local has_kids = #n.order > 0
      local folded   = collapsed[n.path] or false
      local indent   = '  ' .. string.rep('  ', depth)
      local chev     = (folded and ui.glyph.closed or ui.glyph.open) .. ' '
      if n.is_repo then
        local st  = repo_status(n.abspath)  -- fetched only for visible rows
        local sel = n.abspath == selected
        -- Foldable repo: chevron. Leaf repo: the mark of the repo whose changes show.
        local row = {
          { indent },
          has_kids and { chev, 'CSUiMuted' } or { sel and (ui.glyph.active .. ' ') or '  ', 'CSUiActive' },
          { n.label, sel and 'CSUiActive' or 'CSUiStrong' },
        }
        if not st then
          row[#row + 1] = { '  …', 'CSUiFaint' }
        else
          row[#row + 1] = { '  ' .. st.branch, 'CSUiBranch' }
          if st.dirty  > 0 then row[#row + 1] = { ' ' .. ui.glyph.dirty  .. st.dirty,  'CSUiDirty' } end
          if st.ahead  > 0 then row[#row + 1] = { ' ' .. ui.glyph.ahead  .. st.ahead,  'CSUiOk' }    end
          if st.behind > 0 then row[#row + 1] = { ' ' .. ui.glyph.behind .. st.behind, 'CSUiWarn' }  end
        end
        d:line(row, { section = 'repo', abspath = n.abspath, path = n.path, foldable = has_kids })
      else
        d:line({ { indent }, { chev, 'CSUiMuted' }, { n.label, 'CSTreeDir' } },
          { section = 'group', path = n.path })
      end
      if has_kids and not folded then walk(n, depth + 1) end
    end
  end
  walk(root, 0)
  if #root.order == 0 then d:note('not a git repository') end
  d:blank()
  return d, count
end

local REPO_HINTS = { { '<CR>', 'open' }, { 'h/l', 'fold' }, { 'F', 'pull all' }, { 'r', 'refresh' } }
local CHANGES_HINTS = {
  { '<CR>', 'open' }, { 's', 'stage' }, { 'd', 'diff' }, { 'D', 'split' },
  { 'c', 'commit' }, { 'P', 'push' }, { 'q', 'back' },
}
-- The ones that fit a 44-column sidebar winbar.
local CHANGES_HINTS_NARROW = {
  { '<CR>', 'open' }, { 's', 'stage' }, { 'd', 'diff' }, { 'c', 'commit' }, { 'P', 'push' },
}

-- Floats: the repos panel and its changes panel open side by side, centered
-- as a pair, at the same row and height.
local PAIR = { repos = 44, changes = 62, gap = 0 }
local function pair_geometry()
  local h    = math.max(10, math.floor(vim.o.lines * 0.7))
  local row  = math.max(0, math.floor((vim.o.lines - h) / 2) - 1)
  local full = PAIR.repos + 2 + PAIR.gap + PAIR.changes + 2
  local col  = math.max(0, math.floor((vim.o.columns - full) / 2))
  return { row = row, height = h, col = col, changes_col = col + PAIR.repos + 2 + PAIR.gap }
end

function M.open(anchor_win)
  -- One panel at a time: a second open (keymap/palette while the sidebar panel
  -- is up) would orphan the first window behind a stale M._panel_win.
  if M._panel_win and api.nvim_win_is_valid(M._panel_win) then
    api.nvim_set_current_win(M._panel_win)
    return
  end
  M._selected = M._selected or toplevel(active_repo()) or active_repo()

  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].buftype   = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].filetype  = 'cs_gitui'

  local ui = require('workspace.ui')
  local actions, doc, count, bar = {}, nil, 0, nil
  local function render()
    doc, count = build_repos(M._selected)
    doc:paint(buf, ns)
    actions = doc.items
    if bar then bar() end
  end
  render()

  local win
  if anchor_win and api.nvim_win_is_valid(anchor_win) then
    api.nvim_set_current_win(anchor_win)
    vim.cmd 'rightbelow vsplit'
    win = api.nvim_get_current_win()
    api.nvim_win_set_buf(win, buf)
    api.nvim_win_set_width(win, 44)   -- matches sidebar FIXED_WIDTH.cs_gitui
    vim.wo[win].winfixwidth = true
    ui.set_winbar(win, nil, nil, REPO_HINTS)
  else
    local g = pair_geometry()
    win = ui.float(buf, {
      title = 'Source control', count = count, icon = ui.icon.git,
      width = PAIR.repos, height = g.height, row = g.row, col = g.col,
      hints = REPO_HINTS,
    })
  end
  vim.wo[win].number = false
  M._panel_win = win
  bar = ui.selection(win, buf, function(r) return actions[r] ~= nil end)
  for r = 1, #doc.lines do
    local a = actions[r]
    if a and a.abspath == M._selected then ui.focus(win, r); break end
  end
  if not actions[api.nvim_win_get_cursor(win)[1]] then ui.focus(win, doc:first_item()) end

  local o = { buffer = buf, nowait = true, silent = true }
  local function cur() return actions[api.nvim_win_get_cursor(win)[1]] end
  local close = function()
    if M._changes_win and api.nvim_win_is_valid(M._changes_win) then
      pcall(api.nvim_win_close, M._changes_win, true)
    end
    M._changes_win = nil
    pcall(api.nvim_win_close, win, true); M._panel_win = nil
  end
  -- Closed from inside (q, <Esc>, :q): un-mark the activity-bar icon, else the
  -- next click only "toggles" a panel that is already gone.
  api.nvim_create_autocmd('WinClosed', {
    pattern = tostring(win), once = true,
    callback = vim.schedule_wrap(function()
      if M._panel_win == win then M._panel_win = nil end
      if refresh.repos_win == win then refresh.repos = nil end
      if M._panel_win then return end   -- already reopened
      if M._changes_win and api.nvim_win_is_valid(M._changes_win) then
        pcall(api.nvim_win_close, M._changes_win, true)
      end
      M._changes_win = nil
      pcall(function() require('workspace.sidebar').deactivated 'git' end)
    end),
  })

  -- Re-render in place, keeping the cursor on its row (group headers stay put
  -- when folding, so the row is a stable anchor).
  local function rerender()
    local row = api.nvim_win_get_cursor(win)[1]
    render()
    pcall(api.nvim_win_set_cursor, win, { math.min(row, api.nvim_buf_line_count(buf)), 0 })
    ui.set_title(win, 'Source control', count, ui.icon.git)
    bar()
  end

  refresh.repos_win = win
  refresh.repos = function()
    if api.nvim_win_is_valid(win) and api.nvim_buf_is_valid(buf) then rerender()
    else refresh.repos = nil end
  end

  local function set_fold(path, want)
    M._collapsed = M._collapsed or {}
    M._collapsed[path] = want or nil
    rerender()
  end

  vim.keymap.set('n', 'q',     close,  o)
  vim.keymap.set('n', '<Esc>', close,  o)
  vim.keymap.set('n', 'r',     refresh_all, o)

  local function open_repo(abspath)
    M._selected = abspath
    render()                    -- move the ▸ marker
    M.show_changes(abspath)     -- open its changes in the center window
  end

  vim.keymap.set('n', '<CR>', function()
    local a = cur()
    if not a then return end
    if a.section == 'group' then
      set_fold(a.path, not (M._collapsed and M._collapsed[a.path]))
    elseif a.section == 'repo' then
      open_repo(a.abspath)
    end
  end, o)

  -- h collapse / l expand-or-open, tree-style. A repo that is also a container
  -- (foldable) collapses/expands with h/l but still opens on <CR>.
  vim.keymap.set('n', 'h', function()
    local a = cur()
    if not a then return end
    if a.section == 'group' or (a.section == 'repo' and a.foldable) then set_fold(a.path, true) end
  end, o)
  vim.keymap.set('n', 'l', function()
    local a = cur()
    if not a then return end
    if a.section == 'group' then
      set_fold(a.path, false)
    elseif a.section == 'repo' then
      if a.foldable and M._collapsed and M._collapsed[a.path] then set_fold(a.path, false)
      else open_repo(a.abspath) end
    end
  end, o)

  -- Fleet action: fetch + fast-forward pull every workspace repo at once.
  vim.keymap.set('n', 'F', function()
    local ok, repos = pcall(require, 'workspace.repos')
    local list = ok and repos.list() or {}
    if #list == 0 then vim.notify('Not a multi-repo workspace', vim.log.levels.INFO); return end
    local remaining, results, failed = #list, {}, 0
    vim.notify('Fetch/pull ' .. remaining .. ' repos…', vim.log.levels.INFO)
    local function finish(label, code, err)
      if code == 0 then
        results[#results + 1] = '  ' .. label .. ' ✓'
      else
        failed = failed + 1
        local why = vim.trim(err or ''):gsub('%s*\n%s*', ' · ')
        results[#results + 1] = '  ' .. label .. ' ✗' .. (why ~= '' and ('  ' .. why) or '')
      end
      remaining = remaining - 1
      if remaining == 0 then
        table.sort(results)
        vim.notify('Pull all repos:\n' .. table.concat(results, '\n'),
          failed > 0 and vim.log.levels.WARN or vim.log.levels.INFO)
        refresh_all()
      end
    end
    for _, m in ipairs(list) do
      local label = m.label or fn.fnamemodify(m.abspath, ':t')
      local ok_job, err = pcall(vim.system,
        { 'git', '-C', m.abspath, 'pull', '--ff-only' },
        -- No tty to answer a credential prompt: fail fast instead of hanging.
        { text = true, env = { GIT_TERMINAL_PROMPT = '0' } },
        vim.schedule_wrap(function(res) finish(label, res.code, res.stderr) end))
      -- A failed launch never fires the callback — count it now so the summary still fires.
      if not ok_job then finish(label, -1, tostring(err)) end
    end
  end, o)
end

-- ── CHANGES / staging (center window) ──────────────────────────────────────────

local function file_icon(name)
  if not _mini_icons_ok then return '', nil end
  local ok, ic, hl = pcall(MiniIcons.get, 'file', name)
  if ok then return ic, hl end
  return '', nil
end

-- Terminal grids can't shrink a font per-cell, so the "smaller" path is faked:
-- intermediate dirs collapse to their first letter (internal/app/commands →
-- i/a/commands) and the whole thing is painted very faint.
local function abbrev_dir(dir)
  local parts = vim.split(dir, '/', { plain = true })
  for i = 1, #parts - 1 do
    -- First whole character, not first byte — :sub(1,1) would split a multibyte
    -- directory name (e.g. Cyrillic/accented) into an invalid UTF-8 fragment.
    if #parts[i] > 0 then parts[i] = fn.strcharpart(parts[i], 0, 1) end
  end
  return table.concat(parts, '/')
end

local function apply_hl()
  local ok, theme = pcall(require, 'workspace.theme')
  local c = ok and theme.colors() or {}
  api.nvim_set_hl(0, 'CSGitDimPath', { fg = c.fg_faint })
end
apply_hl()
api.nvim_create_autocmd('User', { pattern = 'CSThemeApplied', callback = apply_hl })

local function build_changes(cwd, width)
  width = width or 42
  local lines, hls, actions = {}, {}, {}
  -- Whole-line highlight (headers, dividers, hints).
  local function add(line, hl)
    table.insert(lines, line)
    if hl then table.insert(hls, { #lines - 1, 0, -1, hl }) end
  end

  -- One VS Code-style file row: icon + basename, then a faint directory path
  -- (truncated with a leading … when it won't fit), and the status letter
  -- pinned to the right edge so it's always visible in the narrow panel.
  local function file_rows(files, section_name)
    for _, f in ipairs(files) do
      local base = fn.fnamemodify(f.path, ':t') .. (f.dir and '/' or '')
      local dir  = fn.fnamemodify(f.path, ':h')
      if dir == '.' then dir = '' else dir = abbrev_dir(dir) end
      local icon, ihl = file_icon(base)

      local segs = { { '  ', nil } }
      if icon ~= '' then table.insert(segs, { icon .. '  ', ihl }) end
      table.insert(segs, { base, 'CSTreeFile' })
      local content, col, seg_hls = '', 0, {}
      for _, s in ipairs(segs) do
        if s[2] and s[1] ~= '' then table.insert(seg_hls, { col, col + #s[1], s[2] }) end
        content = content .. s[1]; col = col + #s[1]
      end
      local lw = fn.strdisplaywidth(content)

      -- Faint dir fills the gap between the name and the right-pinned status,
      -- keeping the tail (most specific folder) when truncated.
      local status_col = width - 1          -- display col of the status letter
      local avail = status_col - lw - 2     -- 1 space after name, 1 before status
      local dir_txt = ''
      if dir ~= '' and avail >= 4 then
        if fn.strdisplaywidth(dir) <= avail then
          dir_txt = dir
        else
          local keep = avail - 1
          dir_txt = dir
          -- Strip whole characters, not bytes — byte-wise :sub(2) leaves broken
          -- UTF-8 heads on multibyte path components.
          while dir_txt ~= '' and fn.strdisplaywidth(dir_txt) > keep do
            dir_txt = fn.strcharpart(dir_txt, 1)
          end
          dir_txt = '…' .. dir_txt
        end
      end

      local mid  = dir_txt ~= '' and (' ' .. dir_txt) or ''
      local used = lw + fn.strdisplaywidth(mid)
      local pad  = string.rep(' ', math.max(1, status_col - used))
      local letter = STATUS_LETTER[f.status] or f.status

      table.insert(lines, content .. mid .. pad .. letter)
      local li = #lines - 1
      for _, sh in ipairs(seg_hls) do table.insert(hls, { li, sh[1], sh[2], sh[3] }) end
      if dir_txt ~= '' then
        local ds = #content + 1             -- byte col just after the ' ' in mid
        table.insert(hls, { li, ds, ds + #dir_txt, 'CSGitDimPath' })
      end
      local scol = #content + #mid + #pad
      table.insert(hls, { li, scol, scol + #letter, STATUS_HL[f.status] or 'Normal' })
      actions[li + 1] = { section = section_name, path = f.path, status = f.status, orig = f.orig }
    end
  end

  -- `  ▾ STAGED · 2`: a foldable section header in the workspace.ui style.
  local collapsed = M._changes_collapsed or {}
  local function section(which, label, files)
    if #files == 0 then return end
    local c    = collapsed[which]
    local chev = (c and '▸' or '▾') .. ' '
    local cnt  = ' · ' .. #files
    table.insert(lines, '  ' .. chev .. label .. cnt)
    local li = #lines - 1
    table.insert(hls, { li, 2, 2 + #chev, 'CSUiMuted' })
    table.insert(hls, { li, 2 + #chev, 2 + #chev + #label, 'CSUiSection' })
    table.insert(hls, { li, 2 + #chev + #label, -1, 'CSUiCount' })
    actions[#lines] = { header = which }
    if not c then file_rows(files, which) end
    add('')
  end

  add('')

  local unstaged, staged = parse_status(cwd)
  if not unstaged then
    add('  …', 'CSUiFaint')   -- first status still on its way; repaints when it lands
    add('')
  else
    section('staged',   'STAGED', staged)
    section('unstaged', 'CHANGES', unstaged)
    if #unstaged == 0 and #staged == 0 then
      add('  ✓ working tree clean', 'CSUiOk')
      add('')
    end
  end
  return lines, hls, actions, unstaged and (#unstaged + #staged) or nil
end

function M.show_changes(cwd)
  -- Porcelain paths are relative to the repo root, so every git call and file
  -- path below has to be anchored there even when given a subdirectory.
  cwd = toplevel(cwd) or cwd
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].buftype   = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].filetype  = 'cs_gitchanges'

  local ui = require('workspace.ui')
  local label = fn.fnamemodify(cwd, ':t')
  local actions, total, placed = {}, nil, false
  local win, bar
  local function header()
    local st = G.cached(cwd)
    local branch = st and (st.detached and 'HEAD' or st.branch) or nil
    local detail = label .. ((branch and branch ~= '') and (' · ' .. branch) or '')
    ui.panel(buf, 'Changes', detail)
    if win and api.nvim_win_is_valid(win) then
      if api.nvim_win_get_config(win).relative ~= '' then
        ui.set_title(win, 'Changes', detail .. (total and (' · ' .. total) or ''), ui.icon.git)
      end
    end
  end
  local function render()
    local tw = 42
    if win and api.nvim_win_is_valid(win) then
      tw = math.max(20, api.nvim_win_get_width(win) - 2)  -- minus signcolumn
    end
    local l, h, a, n = build_changes(cwd, tw)
    paint(buf, l, h)
    actions, total = a, n
    header()
    if not (win and api.nvim_win_is_valid(win)) then return end
    -- Start on the first changed file, once the status is in.
    if not placed then
      for r = 1, #l do
        if a[r] and a[r].path then ui.focus(win, r); placed = true; break end
      end
      if not placed and n then placed = true; ui.focus(win, 2) end
    end
    if bar then bar() end
  end
  render()

  -- Stack CHANGES below the REPOSITORIES panel, in the same narrow sidebar
  -- column (VS Code Source Control layout). Reuse the sub-window if it's open;
  -- otherwise horizontally split it off the repos panel so both share 44 cols.
  if M._changes_win and api.nvim_win_is_valid(M._changes_win) then
    win = M._changes_win
    api.nvim_win_set_buf(win, buf)
    api.nvim_set_current_win(win)
  elseif M._panel_win and api.nvim_win_is_valid(M._panel_win)
      and api.nvim_win_get_config(M._panel_win).relative ~= '' then
    -- Float panel (keymap/palette): a :split issued from a float divides the
    -- last regular window instead, so CHANGES gets its own float beside it.
    local pc = api.nvim_win_get_config(M._panel_win)
    local w  = PAIR.changes
    local col = pc.col + pc.width + 2 + PAIR.gap
    if col + w + 2 > vim.o.columns then
      w = math.max(30, vim.o.columns - col - 2)
      if col + w + 2 > vim.o.columns then col = math.max(0, pc.col - w - 2 - PAIR.gap) end
    end
    win = ui.float(buf, {
      title = 'Changes', count = label, icon = ui.icon.git,
      width = w, height = pc.height, row = pc.row, col = col,
      hints = w >= 60 and CHANGES_HINTS or CHANGES_HINTS_NARROW,
    })
  elseif M._panel_win and api.nvim_win_is_valid(M._panel_win) then
    local rbuf = api.nvim_win_get_buf(M._panel_win)
    local rh   = math.min(api.nvim_buf_line_count(rbuf) + 1, 12)
    api.nvim_set_current_win(M._panel_win)
    vim.cmd 'rightbelow split'
    win = api.nvim_get_current_win()
    api.nvim_win_set_buf(win, buf)
    vim.wo[win].winfixwidth = true
    pcall(api.nvim_win_set_height, M._panel_win, rh)
    vim.wo[M._panel_win].winfixheight = true
  else
    -- Fallback (no repos panel open): a fresh left panel, never the center —
    -- sidebar.repin_widths pins cs_gitchanges windows to 44 cols and would
    -- clamp a center window holding this buffer.
    vim.cmd 'topleft vsplit'
    win = api.nvim_get_current_win()
    api.nvim_win_set_buf(win, buf)
    api.nvim_win_set_width(win, 44)
    vim.wo[win].winfixwidth = true
  end
  M._changes_win = win
  vim.wo[win].number     = false
  vim.wo[win].wrap       = false
  if api.nvim_win_get_config(win).relative == '' then
    ui.set_winbar(win, nil, nil, CHANGES_HINTS_NARROW)
  end
  bar = ui.selection(win, buf, function(r) return actions[r] ~= nil end)
  render()   -- now at the window's width, with the cursor placed

  local o = { buffer = buf, nowait = true, silent = true }
  local function cur() return actions[api.nvim_win_get_cursor(win)[1]] end

  -- Fold a section (staged/unstaged). `which` from a header row or a file row's
  -- own section; nil `want` toggles. Re-render, then keep the cursor in bounds.
  local function fold(which, want)
    if not which then return end
    M._changes_collapsed = M._changes_collapsed or {}
    if want == nil then want = not M._changes_collapsed[which] end
    M._changes_collapsed[which] = want or nil
    render()
    local n = api.nvim_buf_line_count(buf)
    if api.nvim_win_get_cursor(win)[1] > n then
      pcall(api.nvim_win_set_cursor, win, { n, 0 })
    end
  end
  local function section_of(a) return a and (a.header or a.section) end

  refresh.changes = function()
    if not (api.nvim_win_is_valid(win) and api.nvim_buf_is_valid(buf)
            and api.nvim_win_get_buf(win) == buf) then
      refresh.changes = nil
      return
    end
    render()
    local n = api.nvim_buf_line_count(buf)
    if api.nvim_win_get_cursor(win)[1] > n then pcall(api.nvim_win_set_cursor, win, { n, 0 }) end
  end

  vim.keymap.set('n', 'r', refresh_all, o)
  vim.keymap.set('n', 'q', function()
    local floating = api.nvim_win_get_config(win).relative ~= ''
    if M._panel_win and api.nvim_win_is_valid(M._panel_win) then
      api.nvim_set_current_win(M._panel_win)
    end
    if floating then
      pcall(api.nvim_win_close, win, true)
      M._changes_win = nil
    end
  end, o)
  vim.keymap.set('n', 'h', function() fold(section_of(cur()), true)  end, o)
  vim.keymap.set('n', 'l', function() fold(section_of(cur()), false) end, o)

  vim.keymap.set('n', 's', function()
    local a = cur()
    if not (a and a.path) then return end
    local args = a.section == 'unstaged' and { 'add', '--', a.path }
                                          or  { 'restore', '--staged', '--', a.path }
    -- A staged rename is two index entries; unstage both halves.
    if a.section == 'staged' and a.orig then args[#args + 1] = a.orig end
    local code, out, err = git(cwd, args)
    if code ~= 0 then
      vim.notify(('git %s failed: %s'):format(args[1], git_err(out, err)), vim.log.levels.ERROR)
    end
    refresh_all()   -- staging changed the status; repaint both panels
  end, o)

  vim.keymap.set('n', '<CR>', function()
    local a = cur()
    if not a then return end
    if a.header then fold(a.header) return end
    if not a.path then return end
    -- Open in the center window, not this narrow sidebar sub-panel.
    api.nvim_set_current_win(require('workspace.shell').center())
    pcall(vim.cmd, 'edit ' .. fn.fnameescape(cwd .. '/' .. a.path))
  end, o)

  -- D: side-by-side (native) diff in the center window; d: quick unified popup.
  -- diff_from wires ]f/[f cycling across the panel's changed files.
  vim.keymap.set('n', 'D', function()
    local a = cur()
    if not (a and a.path) then return end
    require('workspace.gitdiff').diff_from(cwd, a.path, a.section == 'staged')
  end, o)

  vim.keymap.set('n', 'd', function()
    local a = cur()
    if not (a and a.path) then return end
    -- Untracked files have no diff against the index; show the whole file as
    -- added via --no-index against /dev/null (exits 1, so ignore the status).
    local diff_cmd = a.status == '?'
      and 'diff --no-index --no-color -- /dev/null ' .. fn.shellescape(a.path)
      or (a.section == 'staged'
      and 'diff --staged -- ' .. fn.shellescape(a.path)
      or  'diff -- '          .. fn.shellescape(a.path))
    local diff = fn.system('git -C ' .. fn.shellescape(cwd) .. ' ' .. diff_cmd)
    if diff == '' then
      vim.notify('No diff for ' .. a.path, vim.log.levels.INFO)
      return
    end
    -- Drop the technical header noise (diff --git, index, mode, +++/--- file
    -- lines, rename/binary markers) — the title already names the file, so the
    -- body is just @@ hunks and content.
    local NOISE = {
      '^diff %-%-git', '^index ', '^%-%-%- ', '^%+%+%+ ', '^new file mode',
      '^deleted file mode', '^old mode', '^new mode', '^similarity index',
      '^rename ', '^copy ', '^Binary files', '^\\ No newline',
    }
    local dlines = {}
    -- The `--- ` / `+++ ` file-header lines only precede the first @@ hunk; once
    -- inside a hunk those prefixes are real deleted/added content (a Lua `-- foo`
    -- shows up as `--- foo`), so they must NOT be stripped there.
    local in_hunk = false
    for _, l in ipairs(vim.split(diff, '\n')) do
      if l:match('^@@') then in_hunk = true end
      local drop = false
      for _, pat in ipairs(NOISE) do
        if l:match(pat) then
          local is_file_hdr = pat == '^%-%-%- ' or pat == '^%+%+%+ '
          drop = not (is_file_hdr and in_hunk)
          break
        end
      end
      if not drop then table.insert(dlines, l) end
    end

    local dbuf = api.nvim_create_buf(false, true)
    vim.bo[dbuf].buftype = 'nofile'; vim.bo[dbuf].bufhidden = 'wipe'
    vim.bo[dbuf].filetype = 'diff'; vim.bo[dbuf].modifiable = true
    api.nvim_buf_set_lines(dbuf, 0, -1, false, dlines)
    vim.bo[dbuf].modifiable = false

    local adds, dels = 0, 0
    for _, l in ipairs(dlines) do
      if l:match('^%+') then adds = adds + 1
      elseif l:match('^%-') then dels = dels + 1 end
    end

    local ui = require('workspace.ui')
    local dwin = ui.float(dbuf, {
      width = math.floor(vim.o.columns * 0.8), height = math.floor(vim.o.lines * 0.8),
      hints = { { ']c/[c', 'hunk' }, { 'q', 'close' } },
    })
    local title = ui.title(a.path, nil, ui.icon.diff)
    table.insert(title, #title, { '  +' .. adds, 'CSUiTitleOk' })
    table.insert(title, #title, { ' −' .. dels, 'CSUiTitleErr' })
    api.nvim_win_set_config(dwin, { title = title, title_pos = 'left' })
    ui.panel(dbuf, 'Diff', a.path)
    vim.wo[dwin].cursorline = true
    vim.wo[dwin].signcolumn = 'yes:1'   -- 'minimal' style hides it; re-enable for the markers

    -- Gutter markers + intra-line (word-level) emphasis: highlight only the
    -- bytes that actually changed between a removed line and its paired added
    -- line, GitHub-style. The DiffAdd/DiffDelete backgrounds come straight from
    -- the theme palette, so the emphasis follows light/dark and re-tints.
    local ns = api.nvim_create_namespace('cs_gitdiff')

    -- Differing middle of two strings after stripping the common prefix/suffix.
    -- Returns nil when the strings are identical or share nothing (whole-line
    -- change — the line background already conveys that).
    -- A UTF-8 continuation byte (10xxxxxx); a common prefix/suffix that ends on
    -- one has cut a multibyte char in half.
    local function cont(byte) return byte and byte >= 0x80 and byte < 0xC0 end
    local function mid(a, b)
      if a == b then return nil end
      local la, lb, p = #a, #b, 0
      while p < la and p < lb and a:byte(p + 1) == b:byte(p + 1) do p = p + 1 end
      while p > 0 and p < la and cont(a:byte(p + 1)) do p = p - 1 end   -- snap to char start
      local s = 0
      while s < la - p and s < lb - p and a:byte(la - s) == b:byte(lb - s) do s = s + 1 end
      while s > 0 and cont(a:byte(la - s + 1)) do s = s - 1 end          -- snap to char start
      if p == 0 and s == 0 then return nil end
      return p, la - s, lb - s   -- common prefix len, del-end, add-end (byte offsets)
    end

    local i = 1
    while i <= #dlines do
      local c = dlines[i]:sub(1, 1)
      if c == '-' then
        -- A run of '-' lines immediately followed by '+' lines → pair them up.
        local dstart = i
        while dlines[i] and dlines[i]:sub(1, 1) == '-' do
          api.nvim_buf_set_extmark(dbuf, ns, i - 1, 0,
            { sign_text = '▍', sign_hl_group = 'diffRemoved' })
          i = i + 1
        end
        local astart = i
        while dlines[i] and dlines[i]:sub(1, 1) == '+' do
          api.nvim_buf_set_extmark(dbuf, ns, i - 1, 0,
            { sign_text = '▍', sign_hl_group = 'diffAdded' })
          i = i + 1
        end
        local dcount, acount = astart - dstart, i - astart
        for k = 0, math.min(dcount, acount) - 1 do
          local p, de, ae = mid(dlines[dstart + k]:sub(2), dlines[astart + k]:sub(2))
          if p then
            if de > p then api.nvim_buf_set_extmark(dbuf, ns, dstart + k - 1, 1 + p,
              { end_col = 1 + de, hl_group = 'DiffDelete' }) end
            if ae > p then api.nvim_buf_set_extmark(dbuf, ns, astart + k - 1, 1 + p,
              { end_col = 1 + ae, hl_group = 'DiffAdd' }) end
          end
        end
      elseif c == '+' then
        api.nvim_buf_set_extmark(dbuf, ns, i - 1, 0,
          { sign_text = '▍', sign_hl_group = 'diffAdded' })
        i = i + 1
      else
        i = i + 1
      end
    end

    local dclose = function() pcall(api.nvim_win_close, dwin, true) end
    local do_ = { buffer = dbuf, nowait = true, silent = true }
    vim.keymap.set('n', 'q',     dclose, do_)
    vim.keymap.set('n', '<Esc>', dclose, do_)

    -- Hunk navigation: jump the cursor to the next/prev "@@ … @@" header,
    -- keeping it centered. ]c/[c mirror Neovim's native diff-mode motions.
    local function hunk(flags) fn.search('^@@', flags); vim.cmd 'normal! zz' end
    vim.keymap.set('n', ']c', function() hunk('W')  end, do_)
    vim.keymap.set('n', '[c', function() hunk('bW') end, do_)
    vim.keymap.set('n', '<Tab>',   function() hunk('W')  end, do_)
    vim.keymap.set('n', '<S-Tab>', function() hunk('bW') end, do_)
  end, o)

  vim.keymap.set('n', 'c', function()
    local _, diff = git(cwd, { 'diff', '--staged' })
    diff = vim.trim(diff)
    if diff == '' then
      vim.notify('Nothing staged to commit', vim.log.levels.WARN)
      return
    end

    local function do_commit(prefill)
      vim.ui.input({ prompt = 'Commit message: ', default = prefill or '' }, function(msg)
        if not msg or msg == '' then return end
        local code, out, err = git(cwd, { 'commit', '-m', msg })
        if code ~= 0 then
          vim.notify('git commit failed: ' .. git_err(out, err), vim.log.levels.ERROR)
        else
          vim.notify(vim.trim(out), vim.log.levels.INFO)
        end
        refresh_all()   -- committed files leave the staged list; ahead count moves
      end)
    end

    -- Message generation is optional: without the CLI, when the run cannot be
    -- launched, or on a second `c` while a generation is still pending (a run
    -- that fails later reports its own error but never calls back), fall back
    -- to the plain prompt.
    if fn.executable('claude') == 0 or M._commit_gen[cwd] then
      M._commit_gen[cwd] = nil
      do_commit()
      return
    end

    -- Keep the request bounded: a lockfile/vendor diff adds nothing to a subject line.
    local MAX_DIFF = 200000
    if #diff > MAX_DIFF then diff = diff:sub(1, MAX_DIFF) .. '\n[diff truncated]' end
    local prompt = 'Generate a concise, conventional-commits git commit message for this diff.\n'
                .. 'Rules: imperative mood, ≤72 chars, no quotes, no explanation — output ONLY the message.\n\n'
                .. diff
    local token = {}
    M._commit_gen[cwd] = token
    local ok, job = pcall(function()
      return require('workspace.claude.util').run(prompt, 'Generating commit message…', function(text)
        if M._commit_gen[cwd] ~= token then return end   -- superseded by a manual commit
        M._commit_gen[cwd] = nil
        do_commit(vim.trim(text):match('[^\n]+'))
      end, { cwd = cwd })
    end)
    if not ok or not job then
      M._commit_gen[cwd] = nil
      do_commit()
    end
  end, o)

  vim.keymap.set('n', 'P', function()
    if M._pushing[cwd] then
      vim.notify('Push already running', vim.log.levels.INFO)
      return
    end
    -- The prompt states what is about to be pushed: that has to be current.
    local st = G.status_sync(cwd)
    local what = ('Push %s → %s (%d ahead)?'):format(
      st.branch ~= '' and st.branch or 'HEAD', st.upstream or 'no upstream', st.ahead)
    if fn.confirm(what, '&Push\n&Cancel', 2) ~= 1 then return end

    M._pushing[cwd] = true
    vim.notify('Pushing…', vim.log.levels.INFO)
    local function done(code, out, err)
      M._pushing[cwd] = nil
      if code ~= 0 then
        vim.notify('git push failed: ' .. git_err(out, err), vim.log.levels.ERROR)
      else
        -- git reports a successful push on stderr.
        local msg = vim.trim(err ~= '' and err or out)
        vim.notify(msg ~= '' and msg or 'Push complete.', vim.log.levels.INFO)
      end
      refresh_all()
    end
    local ok, launch_err = pcall(vim.system, { 'git', '-C', cwd, 'push' },
      -- No tty to answer a credential prompt: fail fast instead of hanging.
      { text = true, env = { GIT_TERMINAL_PROMPT = '0' } },
      vim.schedule_wrap(function(res) done(res.code, res.stdout or '', res.stderr or '') end))
    if not ok then done(-1, '', tostring(launch_err)) end
  end, o)
end

M._commit_gen = {}   -- cwd -> token of a pending commit-message generation
M._pushing    = {}   -- cwd -> true while a push is running

function M.close()
  if M._changes_win and api.nvim_win_is_valid(M._changes_win) then
    pcall(api.nvim_win_close, M._changes_win, true)
  end
  M._changes_win = nil
  if M._panel_win and api.nvim_win_is_valid(M._panel_win) then
    pcall(api.nvim_win_close, M._panel_win, true)
  end
  M._panel_win = nil
end

function M.setup()
  -- <leader>gG = Git source-control panel (uppercase to distinguish from gitsigns hunks)
  vim.keymap.set('n', '<leader>gG', function() M.open() end, { desc = 'Git: source control', silent = true })

  -- Scriptable :Workspace* commands over the same entry points as the keymaps,
  -- so the UI is callable from `:`, mappings, and other Lua without <leader>.
  local function dir_arg(a) return (a and a ~= '') and fn.fnamemodify(a, ':p') or active_repo() end

  api.nvim_create_user_command('WorkspaceGit', function()
    M.open()
  end, { desc = 'Open the git source-control (REPOSITORIES) panel' })

  api.nvim_create_user_command('WorkspaceGitClose', function()
    M.close()
  end, { desc = 'Close the git source-control panels' })

  api.nvim_create_user_command('WorkspaceGitToggle', function()
    if M._panel_win and api.nvim_win_is_valid(M._panel_win) then M.close() else M.open() end
  end, { desc = 'Toggle the git source-control panel' })

  api.nvim_create_user_command('WorkspaceChanges', function(a)
    M.show_changes(dir_arg(a.args))
  end, { nargs = '?', complete = 'dir', desc = 'Show CHANGES for a repo (default: active repo)' })

  -- Keep the panels honest after changes made elsewhere (a save, a commit in
  -- lazygit or a terminal, another app). Debounced: saves arrive in bursts.
  local timer = assert(vim.uv.new_timer())
  api.nvim_create_autocmd({ 'BufWritePost', 'FocusGained', 'TermClose' }, {
    group = api.nvim_create_augroup('cs_gitui_refresh', { clear = true }),
    callback = function()
      if not (refresh.repos or refresh.changes) then return end
      timer:stop()
      timer:start(200, 0, vim.schedule_wrap(refresh_all))
    end,
  })
end

return M
