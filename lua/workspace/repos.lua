-- Multi-repo workspace core.
-- A workspace is a root directory (the one holding .workspace/workspace.json)
-- containing several git repositories ("members"). The linchpin is the *active
-- repo*, derived from the focused buffer's path — git/Claude/tests key off it.
local M = {}

local api, fn, uv = vim.api, vim.fn, vim.uv
local git = require('workspace.git')

local MANIFEST     = '.workspace/workspace.json'
local OLD_MANIFEST = '.claudespace/workspace.json'   -- pre-rename; still read for back-compat
local STATUS_TTL = 4000  -- ms; cache window for a repo's git status

local state = {
  root    = nil,   -- workspace root (abspath)
  name    = nil,
  members = {},    -- { { path, abspath, label, group, pinned } }
  active  = nil,   -- member or nil
  status  = {},    -- abspath -> { branch, ahead, behind, dirty, ts }
  loaded  = false,
  implicit = false,-- true when members came from a scan (no manifest on disk)
}

-- ── Helpers ───────────────────────────────────────────────────────────────────

local function strip_slash(p) return (p:gsub('/+$', '')) end
local function is_repo(dir)  return fn.isdirectory(dir .. '/.git') == 1 end

local function read_json(path)
  if fn.filereadable(path) == 0 then return nil end
  local ok, data = pcall(fn.json_decode, table.concat(fn.readfile(path), '\n'))
  return ok and type(data) == 'table' and data or nil
end

-- Walk up from `start` looking for the workspace manifest.
local function find_root(start)
  local dir = strip_slash(fn.fnamemodify(start, ':p'))
  while dir and dir ~= '' do
    if fn.filereadable(dir .. '/' .. MANIFEST) == 1
      or fn.filereadable(dir .. '/' .. OLD_MANIFEST) == 1 then return dir end
    local parent = fn.fnamemodify(dir, ':h')
    if parent == dir then break end
    dir = parent
  end
end

-- Depth-limited scan for git repos under root (fallback when no manifest).
local function scan_cmd(root)
  return { 'find', root, '-maxdepth', '4', '-name', '.git', '-not', '-path', '*/node_modules/*' }
end

local function scan_dirs(root, lines)
  -- find exits non-zero when it merely could not read one directory, and its
  -- complaints are mixed into the output: keep the hits, drop the rest.
  local dirs = {}
  for _, g in ipairs(lines) do
    if g:sub(1, 1) == '/' and g:sub(-5) == '/.git' then
      local d = strip_slash(fn.fnamemodify(g, ':h'))
      if d ~= root then table.insert(dirs, d) end
    end
  end
  table.sort(dirs)
  return dirs
end

-- Blocking scan — only for the one-shot :WorkspaceInit, which needs the answer.
local function scan_repos(root)
  return scan_dirs(root, fn.systemlist(scan_cmd(root)))
end

-- The same scan without blocking (it walks the whole tree: tens of ms in a big
-- repo, at startup). Results are remembered per root; `cb(dirs)` is called on
-- the main loop when a scan that was started here lands.
local SCAN_TTL = 2000   -- ms; a :cd storm / workspace switch re-loads several times
local scans = {}        -- root -> { dirs, ts, cbs }

local function scan_async(root, cb)
  local sc = scans[root]
  if not sc then sc = {}; scans[root] = sc end
  if sc.cbs then sc.cbs[#sc.cbs + 1] = cb return end           -- already running
  if sc.dirs and (uv.hrtime() / 1e6 - sc.ts) < SCAN_TTL then return end
  sc.cbs = { cb }
  local function done(lines)
    local cbs = sc.cbs
    sc.dirs, sc.ts, sc.cbs = scan_dirs(root, lines), uv.hrtime() / 1e6, nil
    for _, f in ipairs(cbs) do f(sc.dirs) end
  end
  local ok = pcall(vim.system, scan_cmd(root), { text = true }, vim.schedule_wrap(function(res)
    done(vim.split((res.stdout or '') .. '\n' .. (res.stderr or ''), '\n', { trimempty = true }))
  end))
  if not ok then vim.schedule(function() done({}) end) end
end

local function make_member(root, abspath, group_override)
  abspath = strip_slash(fn.fnamemodify(abspath, ':p'))
  local rel    = abspath:sub(#root + 2)
  local parent = fn.fnamemodify(rel, ':h')
  return {
    path  = rel,
    abspath = abspath,
    label = fn.fnamemodify(rel, ':t'),
    group = group_override or (parent ~= '.' and parent or 'root'),
  }
end

-- Resolve a manifest's include/exclude globs into member repos.
local function resolve_manifest(root, mf)
  local excluded = {}
  for _, pat in ipairs(mf.exclude or {}) do
    for _, m in ipairs(fn.glob(root .. '/' .. pat, true, true)) do
      excluded[strip_slash(m)] = true
    end
  end
  local seen, members = {}, {}
  for _, pat in ipairs(mf.include or {}) do
    for _, m in ipairs(fn.glob(root .. '/' .. pat, true, true)) do
      m = strip_slash(m)
      if not seen[m] and not excluded[m] and is_repo(m) then
        seen[m] = true
        table.insert(members, make_member(root, m))
      end
    end
  end
  local pin = {}
  for _, p in ipairs(mf.pin or {}) do pin[strip_slash(root .. '/' .. p)] = true end
  for _, mem in ipairs(members) do mem.pinned = pin[mem.abspath] or nil end
  return members
end

local function sort_members(members)
  table.sort(members, function(a, b)
    if a.group ~= b.group then return a.group < b.group end
    return a.label < b.label
  end)
end

-- ── Load ──────────────────────────────────────────────────────────────────────

local function set_members(root, members)
  sort_members(members)
  state.root     = root
  state.members  = members
  state.loaded   = true
  state.status   = {}
  state.purpose  = {}
  state.depgraph = nil
  state.active   = nil
  state.gen      = (state.gen or 0) + 1   -- answers for an older list are dropped
  M.refresh_active(true)
end

local function same_paths(members, dirs)
  if #members ~= #dirs then return false end
  local have = {}
  for _, m in ipairs(members) do have[m.abspath] = true end
  for _, d in ipairs(dirs) do if not have[d] then return false end end
  return true
end

function M.load()
  local cwd  = fn.getcwd()
  local root = find_root(cwd)
  local members

  if root then
    local mf = read_json(root .. '/' .. MANIFEST) or read_json(root .. '/' .. OLD_MANIFEST) or {}
    state.name = mf.name or fn.fnamemodify(root, ':t')
    members = resolve_manifest(root, mf)
    state.implicit = false
  else
    -- No manifest: treat cwd (or its git root) as the workspace and scan. The
    -- scan runs in the background: start from the last known result for this
    -- root (none = no nested repos, the common case) and switch if it differs.
    root = strip_slash(fn.fnamemodify(cwd, ':p'))
    state.name = fn.fnamemodify(root, ':t')
    members = {}
    for _, d in ipairs(scans[root] and scans[root].dirs or {}) do
      table.insert(members, make_member(root, d))
    end
    state.implicit = true
    scan_async(root, function(dirs)
      -- A different workspace (or a manifest) may be loaded by now.
      if state.root ~= root or not state.implicit then return end
      if same_paths(state.members, dirs) then return end
      local found = {}
      for _, d in ipairs(dirs) do found[#found + 1] = make_member(root, d) end
      set_members(root, found)   -- fires ClaudespaceRepoChanged: views re-render
    end)
  end

  set_members(root, members)
  return members
end

-- ── Queries ───────────────────────────────────────────────────────────────────

function M.is_multi()    return #state.members > 1 end
function M.list()        return state.members end
function M.root()        return state.root end
function M.name()        return state.name end
function M.is_implicit() return state.implicit end

-- The member repo containing `path` (longest abspath prefix wins).
function M.of(path)
  if not path or path == '' then return nil end
  local p = fn.fnamemodify(path, ':p')
  local best
  for _, m in ipairs(state.members) do
    if p:sub(1, #m.abspath + 1) == m.abspath .. '/' and
       (not best or #m.abspath > #best.abspath) then
      best = m
    end
  end
  return best
end

function M.active() return state.active end

-- The member whose root is exactly `path` (repos.of matches descendants only).
function M.at(path)
  path = strip_slash(fn.fnamemodify(path, ':p'))
  for _, m in ipairs(state.members) do
    if m.abspath == path then return m end
  end
end

-- ── Workspace map (for Claude context) ────────────────────────────────────────

-- One-line purpose of a repo: first heading/prose line of its CLAUDE.md/README.
function M.purpose(member)
  if state.purpose[member.abspath] == nil then
    -- Skip uninformative titles (the filename or the repo's own name); keep the
    -- first one as a fallback but prefer a real description line.
    local generic = {
      ['claude.md'] = true, ['readme'] = true, ['readme.md'] = true,
      [member.label:lower()] = true,
    }
    local result, fallback
    for _, f in ipairs { '/CLAUDE.md', '/README.md' } do
      local p = member.abspath .. f
      if fn.filereadable(p) == 1 then
        for _, line in ipairs(fn.readfile(p, '', 20)) do
          local t = vim.trim(line):gsub('^#+%s*', '')
          if t ~= '' and not t:match('^%-%-%-') and not t:match('^!%[') then
            if generic[t:lower()] then
              fallback = fallback or t
            else
              result = t; break
            end
          end
        end
      end
      if result then break end
    end
    state.purpose[member.abspath] = result or fallback or false
  end
  return state.purpose[member.abspath] or nil
end

local function go_module_path(abspath)
  local gomod = abspath .. '/go.mod'
  if fn.filereadable(gomod) == 0 then return nil end
  for _, line in ipairs(fn.readfile(gomod, '', 5)) do
    local m = line:match('^module%s+(%S+)')
    if m then return m end
  end
end

local function js_name(abspath)
  local pkg = abspath .. '/package.json'
  if fn.filereadable(pkg) == 0 then return nil end
  local ok, data = pcall(fn.json_decode, table.concat(fn.readfile(pkg), '\n'))
  if ok and type(data) == 'table' then return data.name end
end

-- Intra-workspace dependency edges: repo.path -> { dep repo.path, ... }.
-- Resolves Go (go.mod requires → module), Rust (Cargo.toml path deps) and
-- JS/TS (package.json deps by package name) against other members.
function M.dependency_graph()
  if state.depgraph then return state.depgraph end
  local go_mod, js_pkg = {}, {}
  for _, m in ipairs(state.members) do
    local gp = go_module_path(m.abspath); if gp then go_mod[gp] = m.path end
    local jn = js_name(m.abspath);        if jn then js_pkg[jn] = m.path end
  end

  local graph = {}
  for _, m in ipairs(state.members) do
    local deps = {}
    local function edge(to) if to and to ~= m.path then deps[to] = true end end

    local gomod = m.abspath .. '/go.mod'
    if fn.filereadable(gomod) == 1 then
      for _, line in ipairs(fn.readfile(gomod)) do
        local dep = line:match('^%s+(%S+)%s+v') or line:match('^require%s+(%S+)%s+v')
        if dep then edge(go_mod[dep]) end
      end
    end

    local cargo = m.abspath .. '/Cargo.toml'
    if fn.filereadable(cargo) == 1 then
      for _, line in ipairs(fn.readfile(cargo)) do
        local p = line:match('path%s*=%s*"([^"]+)"')
        if p then
          local target = strip_slash(fn.fnamemodify(m.abspath .. '/' .. p, ':p'))
          local tm = M.at(target); if tm then edge(tm.path) end
        end
      end
    end

    local pkg = m.abspath .. '/package.json'
    if fn.filereadable(pkg) == 1 then
      local ok, data = pcall(fn.json_decode, table.concat(fn.readfile(pkg), '\n'))
      if ok and type(data) == 'table' then
        for _, field in ipairs { 'dependencies', 'devDependencies' } do
          if type(data[field]) == 'table' then
            for name in pairs(data[field]) do edge(js_pkg[name]) end
          end
        end
      end
    end

    local list = {}
    for d in pairs(deps) do list[#list + 1] = d end
    if #list > 0 then table.sort(list); graph[m.path] = list end
  end
  state.depgraph = graph
  return graph
end

function M.module_path(member) return go_module_path(member.abspath) end

-- Members that depend on `path` (reverse edges of the dependency graph).
function M.dependents(path)
  local by_path = {}
  for _, m in ipairs(state.members) do by_path[m.path] = m end
  local out = {}
  for from, tos in pairs(M.dependency_graph()) do
    for _, to in ipairs(tos) do
      if to == path then out[#out + 1] = by_path[from]; break end
    end
  end
  table.sort(out, function(a, b) return a.path < b.path end)
  return out
end

-- Members that at least one other member depends on (bump candidates).
function M.depended_upon()
  local set, by_path = {}, {}
  for _, m in ipairs(state.members) do by_path[m.path] = m end
  for _, tos in pairs(M.dependency_graph()) do
    for _, to in ipairs(tos) do set[to] = true end
  end
  local out = {}
  for p in pairs(set) do if by_path[p] then out[#out + 1] = by_path[p] end end
  table.sort(out, function(a, b) return a.path < b.path end)
  return out
end

-- The directory repo-scoped operations (Claude, tests, CLAUDE.md) should run in:
-- the active repo's root, falling back to cwd in single-repo / no-match cases.
function M.active_cwd()
  return (state.active and state.active.abspath) or fn.getcwd()
end

-- Cached status only — never shells out (safe to call from winbar redraw).
function M.status(member)
  return member and state.status[member.abspath] or nil
end

-- ── Active-repo tracking ──────────────────────────────────────────────────────

-- Recompute the active repo from the current buffer; fire an event on change.
function M.refresh_active(force)
  if not state.loaded then return end
  local name = api.nvim_buf_get_name(api.nvim_get_current_buf())
  local m = name ~= '' and M.of(name) or state.active
  if m == state.active and not force then return end
  state.active = m
  if m then M.refresh_status(m) end
  api.nvim_exec_autocmds('User', { pattern = 'ClaudespaceRepoChanged', modeline = false })
end

-- Asynchronously refresh a repo's git status, then redraw the winbar and tell
-- listeners (User CSRepoStatus) so views drawn from the cache can re-render.
-- `force` skips the TTL (after a save / focus regain the cache is known stale).
-- The process itself is shared with every other view of that repo (git layer).
function M.refresh_status(member, force)
  if not member then return end
  local cached = state.status[member.abspath]
  if cached then
    -- A forced refresh is not satisfied by an answer already on its way (it
    -- may predate the change), only by another forced one.
    if force and cached.forced then return end
    if not force and (cached.pending or (uv.now() - cached.ts) < STATUS_TTL) then return end
  end
  cached = cached or { branch = '', ahead = 0, behind = 0, dirty = 0, ts = 0 }
  cached.pending = true
  cached.forced  = force or cached.forced
  state.status[member.abspath] = cached
  local gen = state.gen
  local function apply(res)
    -- The member list may have been reloaded (other workspace) meanwhile.
    if state.gen ~= gen then return end
    local st = { branch = '', ahead = 0, behind = 0, dirty = 0, ts = uv.now() }
    if res and res.ok then
      st.branch = res.detached and 'detached' or res.branch
      st.ahead, st.behind, st.dirty = res.ahead, res.behind, #res.entries
    end
    state.status[member.abspath] = st
    pcall(vim.cmd, 'redrawstatus!')
    pcall(api.nvim_exec_autocmds, 'User', { pattern = 'CSRepoStatus', modeline = false })
  end
  local res, refreshing = git.status(member.abspath,
    { force = force or nil, max_age = STATUS_TTL }, apply)
  -- Fresh in the shared cache already (another view just fetched it).
  if not refreshing then vim.schedule(function() apply(res) end) end
end

-- ── Manifest authoring ────────────────────────────────────────────────────────

-- Generate a starter manifest from a scan: one glob per parent dir of a repo.
function M.init_manifest()
  local cwd  = fn.getcwd()
  local root = find_root(cwd) or strip_slash(fn.fnamemodify(cwd, ':p'))
  local dir  = root .. '/.workspace'
  local path = dir .. '/' .. fn.fnamemodify(MANIFEST, ':t')

  -- A hand-edited manifest (exclude / pin lists) must not be replaced silently.
  for _, existing in ipairs { path, root .. '/' .. OLD_MANIFEST } do
    if fn.filereadable(existing) == 1 then
      local choice = fn.confirm(
        fn.fnamemodify(existing, ':~') .. ' already exists. Replace it with a fresh scan?',
        '&Yes\n&No', 2)
      if choice ~= 1 then return end
      break
    end
  end

  local parents, exact = {}, {}
  for _, d in ipairs(scan_repos(root)) do
    local rel = d:sub(#root + 2)
    local p   = fn.fnamemodify(rel, ':h')
    if p == '.' then exact[rel] = true else parents[p] = true end
  end
  local include = {}
  for p in pairs(parents) do table.insert(include, p .. '/*') end
  for e in pairs(exact)   do table.insert(include, e) end
  table.sort(include)

  -- Write indented JSON by hand (json_encode is compact) so the manifest stays
  -- easy to hand-edit.
  local function arr(t)
    if #t == 0 then return '[]' end
    local items = {}
    for _, v in ipairs(t) do items[#items + 1] = '    ' .. fn.json_encode(v) end
    return '[\n' .. table.concat(items, ',\n') .. '\n  ]'
  end
  local json = table.concat({
    '{',
    '  "name": ' .. fn.json_encode(fn.fnamemodify(root, ':t')) .. ',',
    '  "include": ' .. arr(include) .. ',',
    '  "exclude": [],',
    '  "pin": []',
    '}',
  }, '\n')
  fn.mkdir(dir, 'p')
  fn.writefile(vim.split(json, '\n'), path)
  M.load()
  vim.notify(('workspace: wrote %s (%d repos)'):format(
    fn.fnamemodify(path, ':~'), #state.members), vim.log.levels.INFO)
end

-- ── Overview float ────────────────────────────────────────────────────────────

-- The language a repo is written in, from its build file; '' when unknown.
local LANG_FILES = {
  { 'go.mod', 'Go' }, { 'Cargo.toml', 'Rust' }, { 'tsconfig.json', 'TypeScript' },
  { 'package.json', 'JavaScript' }, { 'pyproject.toml', 'Python' }, { 'setup.py', 'Python' },
  { 'Gemfile', 'Ruby' }, { 'pom.xml', 'Java' }, { 'build.gradle', 'Java' },
  { 'mix.exs', 'Elixir' }, { 'CMakeLists.txt', 'C/C++' }, { 'init.lua', 'Lua' },
  { 'docker-compose.yml', 'Compose' }, { 'compose.yaml', 'Compose' },
}
local lang_cache = {}
function M.lang(member)
  local cached = lang_cache[member.abspath]
  if cached == nil then
    cached = ''
    for _, f in ipairs(LANG_FILES) do
      if uv.fs_stat(member.abspath .. '/' .. f[1]) then cached = f[2]; break end
    end
    lang_cache[member.abspath] = cached
  end
  return cached
end

-- Unix time of each repo's last commit, asked in the background (at most once
-- a minute per repo); `on_update()` fires when an answer lands.
local LAST_TTL = 60000
local last_commit = {}
local function last_commit_time(member, on_update)
  local e = last_commit[member.abspath]
  if not e or (not e.pending and uv.now() - e.ts > LAST_TTL) then
    e = e or {}
    e.pending, last_commit[member.abspath] = true, e
    git.run(member.abspath, { 'log', '-1', '--format=%ct' }, function(code, out)
      e.pending, e.ts = false, uv.now()
      e.t = code == 0 and tonumber(vim.trim(out)) or nil
      on_update()
    end)
  end
  return e.t
end

-- Status cell: ●dirty ↑ahead ↓behind, or "clean"; "…" until the first answer.
local function status_chunks(st)
  if not st or st.ts == 0 then return { { '…', 'CSUiFaint' } }, 1 end
  local out, w = {}, 0
  local function add(text, hl)
    if #out > 0 then out[#out + 1] = { ' ' }; w = w + 1 end
    out[#out + 1] = { text, hl }; w = w + fn.strdisplaywidth(text)
  end
  if st.dirty  > 0 then add('●' .. st.dirty, 'CSUiDirty') end
  if st.ahead  > 0 then add('↑' .. st.ahead, 'CSUiOk') end
  if st.behind > 0 then add('↓' .. st.behind, 'CSUiWarn') end
  if #out == 0 then add('clean', 'CSUiFaint') end
  return out, w
end

function M.show()
  if not state.loaded then M.load() end
  local ui = require('workspace.ui')
  local NS = api.nvim_create_namespace('cs_repos_overview')
  local W  = math.min(vim.o.columns - 6, 112)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].modifiable = false
  local doc, win, redraw_bar

  local function build()
    local d = ui.doc()
    local members = state.members
    local lw, bw = 8, 6
    for _, m in ipairs(members) do
      lw = math.max(lw, fn.strdisplaywidth(m.label))
      local st = state.status[m.abspath]
      if st and st.branch ~= '' then bw = math.max(bw, fn.strdisplaywidth(st.branch)) end
    end
    bw = math.min(bw, 24)
    local SW, AW, GW = 12, 4, 10
    local used = 4 + lw + 2 + bw + 2 + SW + 2 + AW + 2 + GW + 2
    local pw = W - used - 1

    d:blank()
    if state.implicit then
      d:note('No manifest: these repos were found by a scan. :WorkspaceInit writes one.')
      d:blank()
    end
    local counts = {}
    for _, m in ipairs(members) do counts[m.group] = (counts[m.group] or 0) + 1 end
    local last_group
    for _, m in ipairs(members) do
      if m.group ~= last_group then
        if last_group then d:blank() end
        d:section(m.group, counts[m.group])
        last_group = m.group
      end
      M.refresh_status(m)
      local st     = state.status[m.abspath]
      local active = m == state.active
      local schunks, sw = status_chunks(st)
      local row = {
        { '  ' },
        { active and (ui.glyph.active .. ' ') or '  ', 'CSUiActive' },
        { ui.pad(m.label, lw), active and 'CSUiActive' or 'CSUiStrong' },
        { '  ' },
        { ui.pad(st and st.branch or '', bw), 'CSUiBranch' },
        { '  ' },
      }
      vim.list_extend(row, schunks)
      row[#row + 1] = { string.rep(' ', math.max(0, SW - sw)) .. '  ' }
      row[#row + 1] = { ui.pad(ui.ago(last_commit_time(m, function() M._overview_repaint() end)), AW, 'right'), 'CSUiMuted' }
      row[#row + 1] = { '  ' }
      row[#row + 1] = { ui.pad(M.lang(m), GW), 'CSUiMuted' }
      if pw >= 12 then
        local about = M.purpose(m) or ''
        if m.pinned then about = (about ~= '' and (about .. ' · ') or '') .. 'pinned' end
        row[#row + 1] = { '  ' }
        row[#row + 1] = { ui.truncate(about, pw), 'CSUiFaint' }
      end
      d:line(row, m)
    end
    d:blank()
    return d
  end

  local function paint()
    if not api.nvim_buf_is_valid(buf) then return end
    local row = win and api.nvim_win_is_valid(win) and api.nvim_win_get_cursor(win)[1]
    doc = build()
    doc:paint(buf, NS)
    if row then ui.focus(win, math.min(row, #doc.lines)) end
    if redraw_bar then redraw_bar() end
  end

  local pending = false
  M._overview_repaint = function()
    if pending then return end
    pending = true
    vim.schedule(function() pending = false; paint() end)
  end
  paint()

  -- Statuses land asynchronously (none are cached on the first open): redraw
  -- the list while the float is up. Returning true drops the autocmd.
  api.nvim_create_autocmd('User', {
    pattern = 'CSRepoStatus',
    callback = function()
      if not api.nvim_buf_is_valid(buf) then return true end
      M._overview_repaint()
    end,
  })

  win = ui.float(buf, {
    title = 'Repos', count = (state.name or '?') .. ' · ' .. #state.members, icon = ui.icon.repos,
    width = W, height = math.min(#doc.lines, vim.o.lines - 6),
    hints = { { '<CR>', 'tree' }, { 'f', 'find' }, { 'g', 'git' }, { 'i', 'info' }, { 'q', 'close' } },
  })
  ui.panel(buf, 'Repos', state.name)
  redraw_bar = ui.selection(win, buf, function(r) return doc:item(r) ~= nil end)
  local start = doc:first_item()
  for r = 1, #doc.lines do
    if state.active and doc:item(r) == state.active then start = r; break end
  end
  ui.focus(win, start)

  local function close() pcall(api.nvim_win_close, win, true) end
  local function member_here() return doc:item(api.nvim_win_get_cursor(win)[1]) end
  local function act(f)
    return function()
      local m = member_here(); if not m then return end
      close()
      pcall(f, m)
    end
  end
  local o = { buffer = buf, nowait = true, silent = true }
  vim.keymap.set('n', '<CR>', act(function(m) require('workspace.filetree').focus_path(m.abspath) end), o)
  vim.keymap.set('n', 'g', act(function(m) require('workspace.git_ui').open(nil, m.abspath) end), o)
  vim.keymap.set('n', 'f', act(function(m) M.find_files(m) end), o)
  vim.keymap.set('n', 'i', act(function(m) M.show_info(m.abspath) end), o)
  for _, k in ipairs { 'q', '<Esc>' } do vim.keymap.set('n', k, close, o) end
end

-- Info card for a repo (resolved from an exact root or any path inside it):
-- purpose, branch/status, module, and its place in the dependency graph.
function M.show_info(path)
  if not state.loaded then M.load() end
  local m = M.at(path) or M.of(path)
  if not m then vim.notify('Not inside a workspace repo', vim.log.levels.WARN); return end

  M.refresh_status(m)  -- refresh the shared cache for other surfaces
  local st = state.status[m.abspath] or {}
  -- For the card itself, fetch branch + dirty synchronously (one repo, fast) so
  -- they always show even on the very first open before the async cache fills.
  local branch = vim.trim(fn.system({ 'git', '-C', m.abspath, 'rev-parse', '--abbrev-ref', 'HEAD' }))
  if vim.v.shell_error ~= 0 or branch == '' or branch == 'HEAD' then branch = st.branch or branch end
  local dirty = 0
  local porcelain = fn.systemlist({ 'git', '-C', m.abspath, 'status', '--porcelain' })
  if vim.v.shell_error == 0 then dirty = #porcelain end

  local ui  = require('workspace.ui')
  local doc = ui.doc()
  local function kv(key, chunks)
    local row = { { '  ' }, { ui.pad(key, 10), 'CSUiMuted' } }
    vim.list_extend(row, chunks)
    doc:line(row)
  end

  doc:blank()
  local purpose = M.purpose(m)
  if purpose then doc:line({ { '  ' }, { purpose, 'CSUiStrong' } }); doc:blank() end
  kv('path', { { m.path, 'CSTreeDir' } })
  local status = {}
  if dirty > 0 then status[#status + 1] = { ui.glyph.dirty .. dirty .. ' ', 'CSUiDirty' } end
  if st.ahead  and st.ahead  > 0 then status[#status + 1] = { ui.glyph.ahead .. st.ahead .. ' ', 'CSUiOk' } end
  if st.behind and st.behind > 0 then status[#status + 1] = { ui.glyph.behind .. st.behind .. ' ', 'CSUiWarn' } end
  if #status == 0 then status[1] = { 'clean', 'CSUiFaint' } end
  if branch ~= '' then table.insert(status, 1, { branch .. '  ', 'CSUiBranch' }) end
  kv('branch', status)
  local lang = M.lang(m)
  if lang ~= '' then kv('language', { { lang } }) end
  local mod = M.module_path(m)
  if mod then kv('module', { { mod, 'CSUiMuted' } }) end
  local last = fn.systemlist({ 'git', '-C', m.abspath, 'log', '-1', '--pretty=%h%x09%s%x09%ct' })
  if vim.v.shell_error == 0 and last[1] then
    local h, subj, t = last[1]:match('^(%S+)\t(.-)\t(%d+)$')
    if h then
      kv('last', { { h, 'CSUiAccent' }, { '  ' .. ui.truncate(subj, 36) }, { '  ' .. ui.ago(tonumber(t)), 'CSUiFaint' } })
    end
  end
  doc:blank()

  local deps = M.dependency_graph()[m.path] or {}
  doc:section('Depends on', #deps)
  if #deps > 0 then
    for _, dep in ipairs(deps) do doc:line({ { '    ' }, { '→ ', 'CSUiMuted' }, { dep } }) end
  else doc:line({ { '    ' }, { 'none', 'CSUiFaint' } }) end
  doc:blank()

  local dependents = M.dependents(m.path)
  doc:section('Depended on by', #dependents)
  if #dependents > 0 then
    for _, dep in ipairs(dependents) do doc:line({ { '    ' }, { '← ', 'CSUiMuted' }, { dep.path } }) end
  else doc:line({ { '    ' }, { 'none', 'CSUiFaint' } }) end
  doc:blank()

  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  doc:paint(buf, api.nvim_create_namespace('cs_repoinfo'))
  local win = ui.float(buf, {
    title = m.label, count = m.group, icon = ui.icon.info,
    width = 64, height = math.min(#doc.lines, vim.o.lines - 4), wrap = true,
    hints = { { '<CR>', 'tree' }, { 'g', 'git' }, { 'q', 'close' } },
  })
  vim.wo[win].linebreak = true; vim.wo[win].breakindent = true
  ui.panel(buf, 'Repo', m.label)

  local function close() pcall(api.nvim_win_close, win, true) end
  local function act(fnc) return function() close(); pcall(fnc) end end
  local o = { buffer = buf, nowait = true, silent = true }
  vim.keymap.set('n', 'g', act(function() require('workspace.git_ui').open(nil, m.abspath) end), o)
  vim.keymap.set('n', '<CR>', act(function() require('workspace.filetree').focus_path(m.abspath) end), o)
  for _, k in ipairs { 'q', '<Esc>' } do vim.keymap.set('n', k, close, o) end
end

-- Open a terminal in a bottom split rooted at the active repo (not the whole
-- workspace) — for `go test ./...` / `cargo test` in the right service.
function M.terminal()
  local cwd = M.active_cwd()
  vim.cmd 'botright split'
  api.nvim_win_set_height(0, math.floor(vim.o.lines * 0.28))
  require('workspace.shell').mark_bottom(api.nvim_get_current_win())
  local buf = api.nvim_create_buf(true, false)
  api.nvim_win_set_buf(0, buf)
  fn.termopen(vim.o.shell, { cwd = cwd })
  vim.cmd 'startinsert'
  vim.notify('Terminal in ' .. fn.fnamemodify(cwd, ':t'), vim.log.levels.INFO)
end

local function scoped_member(member)
  return member or M.at(M.active_cwd())
    or { abspath = M.active_cwd(), label = fn.fnamemodify(M.active_cwd(), ':t') }
end

-- Launch from a real editor window so the selected file doesn't try to open in
-- the tree / a winfixbuf window (which silently fails).
local function in_editor()
  pcall(function() require('workspace.claude.util').ensure_editor_win() end)
end

-- Fuzzy-find files scoped to a single repo (defaults to the active one).
function M.find_files(member)
  member = scoped_member(member)
  in_editor()
  require('workspace.picker').files { cwd = member.abspath,
    title = 'Files · ' .. (member.label or '?') }
end

-- Live-grep scoped to a single repo (defaults to the active one).
function M.grep_files(member)
  member = scoped_member(member)
  in_editor()
  require('workspace.picker').grep { cwd = member.abspath,
    title = 'Grep · ' .. (member.label or '?') }
end

-- ── Setup ─────────────────────────────────────────────────────────────────────

function M.setup()
  M.load()

  api.nvim_create_autocmd('BufEnter', { callback = function() M.refresh_active() end })
  -- A save changes the repo's dirty count even though the active repo did not.
  api.nvim_create_autocmd('BufWritePost', {
    callback = function()
      M.refresh_active()
      M.refresh_status(state.active, true)
    end,
  })
  -- A cwd change can mean a different workspace → full reload (re-scan). On mere
  -- focus regain, only re-stat the active repo (the scan is too heavy to repeat).
  api.nvim_create_autocmd('DirChanged', { callback = function() M.load() end })
  api.nvim_create_autocmd('FocusGained', {
    callback = function()
      M.refresh_status(state.active, true)
    end,
  })

  -- The Claudespace* names predate the rename; kept as aliases.
  for _, name in ipairs { 'WorkspaceInit', 'ClaudespaceWorkspaceInit' } do
    api.nvim_create_user_command(name, M.init_manifest,
      { desc = 'Generate .workspace/workspace.json from a repo scan' })
  end
  for _, name in ipairs { 'WorkspaceRepos', 'ClaudespaceRepos' } do
    api.nvim_create_user_command(name, M.show, { desc = 'Show workspace repos' })
  end

  vim.keymap.set('n', '<leader>wp', M.show, { silent = true, desc = 'Workspace: repos overview' })
  vim.keymap.set('n', '<leader>wT', M.terminal, { silent = true, desc = 'Workspace: terminal in active repo' })
  vim.keymap.set('n', '<leader>fF', function() M.find_files() end,
    { silent = true, desc = 'Find files in active repo' })
end

return M
