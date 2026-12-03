-- Shared git layer. Everything that runs on a hot path (startup, render,
-- autocmds) asks git through here, so the main loop never waits for a process:
--   * root()   — repository root from the filesystem, no process at all;
--   * branch() — current branch read from HEAD, git only for the odd cases;
--   * status() — `git status` run asynchronously, one process per repository
--                however many views ask, with a short-lived cache.
local M = {}

local uv = vim.uv

local FORCE_DELAY = 150    -- ms: forced refreshes of one repo in this window share a spawn
local DEFAULT_TTL = 2000   -- ms: a cached status younger than this is not re-fetched

local function now() return uv.hrtime() / 1e6 end

-- ── Processes ─────────────────────────────────────────────────────────────────

-- Run `git -C cwd <args>` without blocking; `cb(code, stdout, stderr)` is called
-- on the main loop (code -1 when git could not be started).
function M.run(cwd, args, cb, opts)
  local cmd = { 'git', '-C', cwd }
  vim.list_extend(cmd, args)
  local ok = pcall(vim.system, cmd, { text = true, env = opts and opts.env or nil },
    vim.schedule_wrap(function(res) cb(res.code, res.stdout or '', res.stderr or '') end))
  if not ok then vim.schedule(function() cb(-1, '', 'git could not be started') end) end
end

-- ── Repository root / branch (filesystem only) ────────────────────────────────

-- Root of the repository containing `path` (a file or a directory); nil outside
-- one. `.git` may be a directory or the pointer file of a worktree / submodule.
function M.root(path)
  if not path or path == '' then return nil end
  return vim.fs.root(path, '.git')
end

-- The directory holding HEAD: `<root>/.git`, or where its `gitdir:` file points.
local function git_dir(root)
  local dot  = root .. '/.git'
  local stat = uv.fs_stat(dot)
  if not stat then return nil end
  if stat.type == 'directory' then return dot end
  local f = io.open(dot, 'r')
  if not f then return nil end
  local target = (f:read('*l') or ''):match('^gitdir:%s*(.-)%s*$')
  f:close()
  if not target or target == '' then return nil end
  if target:sub(1, 1) ~= '/' then target = root .. '/' .. target end
  return target
end

-- Current branch of the repository at `root`, read from HEAD. Returns nil when
-- HEAD does not name a branch that can be read this way (detached, reftable
-- storage, unreadable); `cb(name)` then gets git's own answer ('' = no branch).
function M.branch(root, cb)
  local dir = root and git_dir(root)
  local f   = dir and io.open(dir .. '/HEAD', 'r')
  if f then
    local name = (f:read('*l') or ''):match('^ref: refs/heads/(.+)$')
    f:close()
    if name and name ~= '.invalid' then return name end
  end
  if cb and root then
    M.run(root, { 'branch', '--show-current' }, function(code, out)
      cb(code == 0 and vim.trim(out) or '')
    end)
  end
  return nil
end

-- ── Status parsing ────────────────────────────────────────────────────────────

-- Parse `git status --porcelain=v1 -z`. The NUL-separated form is the only one
-- that carries paths verbatim: the line form C-quotes non-ASCII names, spaces
-- and quotes. A rename/copy entry is followed by a second field holding the
-- original path. Each entry: { x, y, path, orig?, dir? } (path repo-relative).
function M.parse_status_z(out)
  local fields = vim.split(out or '', '\0', { plain = true })
  local entries, i = {}, 1
  while i <= #fields do
    local f = fields[i]
    if #f >= 4 then
      local e = { x = f:sub(1, 1), y = f:sub(2, 2), path = f:sub(4) }
      if e.x == 'R' or e.x == 'C' or e.y == 'R' or e.y == 'C' then
        e.orig = fields[i + 1]
        i = i + 1
      end
      -- An untracked directory is listed as `dir/`.
      if e.path:sub(-1) == '/' then e.path, e.dir = e.path:sub(1, -2), true end
      entries[#entries + 1] = e
    end
    i = i + 1
  end
  return entries
end

local function empty_status(ok)
  return { ok = ok, branch = '', ahead = 0, behind = 0, entries = {}, ignored = {} }
end

-- Parse `git status --porcelain=v1 -z --branch [--ignored]` into
-- { ok, branch, detached?, upstream?, ahead, behind, entries, ignored }.
-- `entries` never contains ignored paths; those are listed in `ignored`.
function M.parse_status(out)
  local res  = empty_status(true)
  local body = out or ''
  if body:sub(1, 3) == '## ' then
    local stop = body:find('\0', 1, true) or (#body + 1)
    local head = body:sub(4, stop - 1)
    body = body:sub(stop + 1)
    if head:match('^No commits yet on ') then
      res.branch = (head:gsub('^No commits yet on ', ''))
    elseif head:match('%(no branch%)') then
      res.detached = true
    else
      -- "<branch>...<upstream> [ahead N, behind M]"; the branch may contain dots
      res.branch   = head:match('^(.-)%.%.%.') or head:match('^(%S+)') or ''
      res.upstream = head:match('%.%.%.(%S+)')
    end
    res.ahead  = tonumber(head:match('ahead (%d+)'))  or 0
    res.behind = tonumber(head:match('behind (%d+)')) or 0
  end
  for _, e in ipairs(M.parse_status_z(body)) do
    if e.x == '!' then res.ignored[#res.ignored + 1] = e
    else res.entries[#res.entries + 1] = e end
  end
  return res
end

-- ── Status: async, coalesced, cached ──────────────────────────────────────────

-- root -> { cache, running = { cbs, ignored }, queued = { cbs, due }, ignored }
local slots = {}

local function slot(root)
  local s = slots[root]
  if not s then s = {}; slots[root] = s end
  return s
end

local function status_args(s)
  local args = { 'status', '--porcelain=v1', '-z', '--branch' }
  if s.ignored then args[#args + 1] = '--ignored' end
  return args
end

-- Read-only: never take index.lock, a refresh must not make the user's own
-- `git commit` in a terminal fail.
local STATUS_ENV = { GIT_OPTIONAL_LOCKS = '0' }

local function store(s, res, with_ignored)
  res.has_ignored = with_ignored
  res.ts = now()
  s.cache = res
  return res
end

local spawn

local function start_queued(root, s)
  local q = s.queued
  s.queued = nil
  spawn(root, s, q.cbs)
end

-- Starting a process is itself synchronous (a millisecond or two each): a
-- workspace of dozens of repos asked at once would stall the caller as long as
-- one slow status used to. A few run at a time, the rest start as those finish.
local MAX_JOBS = 4
local jobs, waiting = 0, {}

local function pump()
  while jobs < MAX_JOBS and #waiting > 0 do
    jobs = jobs + 1
    table.remove(waiting, 1)()
  end
end

function spawn(root, s, cbs)
  local run  = { cbs = cbs, ignored = s.ignored or false }
  local args = status_args(s)
  s.running = run
  waiting[#waiting + 1] = function()
    M.run(root, args, function(code, out)
      jobs = jobs - 1
      local res = store(s, code == 0 and M.parse_status(out) or empty_status(false), run.ignored)
      if s.running == run then s.running = nil end
      for _, cb in ipairs(run.cbs) do
        local ok, err = pcall(cb, res)
        if not ok then vim.schedule(function() error(err, 0) end) end
      end
      if s.queued and s.queued.due and not s.running then start_queued(root, s) end
      pump()
    end, { env = STATUS_ENV })
  end
  pump()
end

-- Join (or open) the next round for `root`: it starts `delay` ms after it was
-- opened, and never while another status of the same repo is still running.
local function queue(root, s, cb, delay)
  local q = s.queued
  if not q then
    q = { cbs = {} }
    s.queued = q
    vim.defer_fn(function()
      if s.queued ~= q then return end
      if s.running then q.due = true else start_queued(root, s) end
    end, delay)
  end
  if cb then q.cbs[#q.cbs + 1] = cb end
end

-- The last known status of `root` (any age), or nil. Never starts a process.
function M.cached(root)
  local s = slots[root]
  return s and s.cache or nil
end

-- Status of the repository at `root`. Returns `cached, refreshing`: the last
-- known result (possibly stale, nil when there is none) for an immediate
-- render, and whether a newer one is on its way — only then is `cb(result)`
-- called, later, on the main loop.
--   opts.ignored  also list ignored paths (sticky per repo once asked for)
--   opts.max_age  ms a cached result counts as fresh (default 2000)
--   opts.force    the repo is known to have changed: fetch again. Forced
--                 requests arriving within opts.delay ms (default 150) share
--                 one process — a save notifies several views at once.
function M.status(root, opts, cb)
  opts = opts or {}
  local s = slot(root)
  if opts.ignored then s.ignored = true end
  local c = s.cache
  if opts.force then
    queue(root, s, cb, opts.delay or FORCE_DELAY)
    return c, true
  end
  -- Something newer than the cache is already on its way: wait for that, even
  -- if the cache still counts as fresh (it predates whatever forced the round).
  if s.queued then
    queue(root, s, cb)
    return c, true
  end
  if s.running and (s.running.ignored or not opts.ignored) then
    if cb then table.insert(s.running.cbs, cb) end
    return c, true
  end
  local usable = c and (c.has_ignored or not opts.ignored)
  if usable and (now() - c.ts) < (opts.max_age or DEFAULT_TTL) then return c, false end
  if s.running then
    queue(root, s, cb, 0)              -- the running one lacks the ignored list
  else
    spawn(root, s, { cb })
  end
  return c, true
end

-- Blocking variant for one-shot, user-initiated actions that need the answer
-- before they can go on (a confirm prompt, a file list to step through).
function M.status_sync(root)
  local s   = slot(root)
  local cmd = { 'git', '-C', root }
  vim.list_extend(cmd, status_args(s))
  local ok, r = pcall(function()
    return vim.system(cmd, { text = true, env = STATUS_ENV }):wait()
  end)
  local good = ok and r.code == 0
  return store(s, good and M.parse_status(r.stdout) or empty_status(false), s.ignored or false)
end

-- Status entries for the repo at `cwd`; nil when it is not a git repository.
function M.status_entries(cwd)
  local res = M.status_sync(cwd)
  return res.ok and res.entries or nil
end

-- test seam
function M._reset() slots = {} end

return M
