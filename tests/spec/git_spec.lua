-- Shared git layer: status parsing, root/branch from the filesystem, and the
-- async status cache (one process per repository however many callers ask).
local assert = require 'luassert'
local git    = require 'workspace.git'

local function z(...) return table.concat({ ... }, '\0') .. '\0' end

describe('git.parse_status', function()
  it('splits the --branch header from the entries', function()
    local r = git.parse_status(z('## orbit...origin/orbit [ahead 2, behind 1]', ' M src/vega.lua', '?? nova.md'))
    assert.is_true(r.ok)
    assert.equals('orbit', r.branch)
    assert.equals('origin/orbit', r.upstream)
    assert.equals(2, r.ahead)
    assert.equals(1, r.behind)
    assert.equals(2, #r.entries)
    assert.equals('src/vega.lua', r.entries[1].path)
  end)

  it('keeps dots that belong to the branch name', function()
    assert.equals('release/1.2.0', git.parse_status(z('## release/1.2.0...origin/release/1.2.0')).branch)
    assert.equals('release/1.2.0', git.parse_status(z('## release/1.2.0')).branch)
  end)

  it('reads a fresh repository and a detached HEAD', function()
    assert.equals('lyra', git.parse_status(z('## No commits yet on lyra')).branch)
    local d = git.parse_status(z('## HEAD (no branch)', ' M a.lua'))
    assert.is_true(d.detached)
    assert.equals('', d.branch)
    assert.equals(1, #d.entries)
  end)

  it('lists ignored paths apart from the changes', function()
    local r = git.parse_status(z('## orbit', ' M a.lua', '!! build/', '!! заметки.log'))
    assert.equals(1, #r.entries)
    assert.equals(2, #r.ignored)
    assert.same({ x = '!', y = '!', path = 'build', dir = true }, r.ignored[1])
    assert.equals('заметки.log', r.ignored[2].path)
  end)

  it('copes with output that has no header', function()
    local r = git.parse_status(z('?? a -> b.txt'))
    assert.equals('', r.branch)
    assert.equals('a -> b.txt', r.entries[1].path)
    assert.same({}, git.parse_status('').entries)
    assert.same({}, git.parse_status(nil).entries)
  end)
end)

if vim.fn.executable 'git' ~= 1 then return end

describe('git (throwaway repository)', function()
  local base, repo

  local function sh(dir, ...)
    local r = vim.system({ 'git', '-C', dir, '-c', 'user.name=nova', '-c', 'user.email=nova@example.invalid',
      '-c', 'commit.gpgsign=false', ... }, { text = true }):wait()
    assert(r.code == 0, r.stderr)
    return r
  end
  local function write(path, text)
    vim.fn.mkdir(vim.fn.fnamemodify(path, ':h'), 'p')
    vim.fn.writefile({ text or 'x' }, path)
  end

  -- Counts the `git status` processes started while `fn_` (and the event loop
  -- it drives) runs.
  local function count_status(fn_)
    local orig, n = vim.system, 0
    vim.system = function(cmd, ...)
      if vim.tbl_contains(cmd, 'status') then n = n + 1 end
      return orig(cmd, ...)
    end
    local ok, err = pcall(fn_)
    vim.system = orig
    assert(ok, err)
    return n
  end

  before_each(function()
    git._reset()
    base = vim.fn.resolve(vim.fn.tempname())
    repo = base .. '/orbit'
    vim.fn.mkdir(repo, 'p')
    sh(repo, 'init', '-q', '-b', 'release/1.2.0')
  end)
  after_each(function() vim.fn.delete(base, 'rf') end)

  describe('root', function()
    it('finds the repository from a file, a directory and the root itself', function()
      write(repo .. '/src/deep/vega.lua')
      assert.equals(repo, git.root(repo .. '/src/deep/vega.lua'))
      assert.equals(repo, git.root(repo .. '/src/deep'))
      assert.equals(repo, git.root(repo))
      assert.equals(repo, git.root(repo .. '/src/not-there-yet.lua'))
    end)

    it('stops at a worktree-style .git file', function()
      local wt = repo .. '/trees/lyra'
      write(wt .. '/.git', 'gitdir: ' .. repo .. '/.git/worktrees/lyra')
      write(wt .. '/pkg/a.lua')
      assert.equals(wt, git.root(wt .. '/pkg/a.lua'))
    end)

    it('is nil for nothing and outside a repository', function()
      assert.is_nil(git.root(''))
      assert.is_nil(git.root(nil))
      write(base .. '/plain/a.txt')
      assert.is_nil(git.root(base .. '/plain/a.txt'))
    end)
  end)

  describe('branch', function()
    it('reads the branch from HEAD without a process', function()
      local n = count_status(function() assert.equals('release/1.2.0', git.branch(repo)) end)
      assert.equals(0, n)
    end)

    it('follows a gitdir: pointer, absolute or relative', function()
      local abs = repo .. '/trees/lyra'
      write(abs .. '/.git', 'gitdir: ' .. repo .. '/.git/worktrees/lyra')
      write(repo .. '/.git/worktrees/lyra/HEAD', 'ref: refs/heads/lyra')
      assert.equals('lyra', git.branch(abs))

      local rel = repo .. '/mods/vega'
      write(rel .. '/.git', 'gitdir: ../../.git/modules/vega')
      write(repo .. '/.git/modules/vega/HEAD', 'ref: refs/heads/vega')
      assert.equals('vega', git.branch(rel))
    end)

    it('asks git when HEAD is detached', function()
      sh(repo, 'commit', '-q', '--allow-empty', '-m', 'init')
      sh(repo, 'checkout', '-q', '--detach')
      local answer
      assert.is_nil(git.branch(repo, function(name) answer = name end))
      vim.wait(5000, function() return answer ~= nil end)
      assert.equals('', answer)
    end)

    it('is nil outside a repository', function()
      assert.is_nil(git.branch(nil))
      assert.is_nil(git.branch(base))
    end)
  end)

  describe('status', function()
    it('reports real files by their real names', function()
      write(repo .. '/orbit one.txt')
      write(repo .. '/файл.txt')
      write(repo .. '/.gitignore', 'out/')
      write(repo .. '/out/big.bin')
      sh(repo, 'add', '--', 'orbit one.txt')

      local res
      git.status(repo, { ignored = true }, function(r) res = r end)
      vim.wait(5000, function() return res ~= nil end)

      local by = {}
      for _, e in ipairs(res.entries) do by[e.path] = e end
      assert.is_true(res.ok)
      assert.equals('release/1.2.0', res.branch)
      assert.equals('A', by['orbit one.txt'].x)
      assert.equals('?', by['файл.txt'].x)
      assert.equals('out', res.ignored[1].path)
      assert.equals(res, git.cached(repo))
    end)

    it('marks a directory that is not a repository', function()
      local plain = base .. '/plain'
      vim.fn.mkdir(plain, 'p')
      local saved = vim.env.GIT_CEILING_DIRECTORIES
      vim.env.GIT_CEILING_DIRECTORIES = base
      local res
      git.status(plain, {}, function(r) res = r end)
      vim.wait(5000, function() return res ~= nil end)
      local entries = git.status_entries(plain)
      vim.env.GIT_CEILING_DIRECTORIES = saved
      assert.is_false(res.ok)
      assert.same({}, res.entries)
      assert.is_nil(entries)
    end)

    it('starts one process for callers that ask at the same time', function()
      local got = {}
      local n = count_status(function()
        for i = 1, 3 do
          local cached, refreshing = git.status(repo, {}, function(r) got[i] = r end)
          assert.is_nil(cached)
          assert.is_true(refreshing)
        end
        vim.wait(5000, function() return got[1] and got[2] and got[3] end)
      end)
      assert.equals(1, n)
      assert.equals(got[1], got[2])
      assert.equals(got[1], got[3])
    end)

    it('answers from the cache while it is fresh', function()
      local first
      git.status(repo, {}, function(r) first = r end)
      vim.wait(5000, function() return first ~= nil end)

      local called = false
      local n = count_status(function()
        local cached, refreshing = git.status(repo, {}, function() called = true end)
        assert.equals(first, cached)
        assert.is_false(refreshing)
        vim.wait(100, function() return false end)
      end)
      assert.equals(0, n)
      assert.is_false(called)
    end)

    it('shares one process between forced refreshes of a burst', function()
      local first
      git.status(repo, {}, function(r) first = r end)
      vim.wait(5000, function() return first ~= nil end)
      write(repo .. '/new.lua')

      local got = {}
      local n = count_status(function()
        for i = 1, 3 do
          local cached, refreshing = git.status(repo, { force = true, delay = 20 }, function(r) got[i] = r end)
          assert.equals(first, cached)   -- stale result is still offered for an immediate render
          assert.is_true(refreshing)
        end
        vim.wait(5000, function() return got[1] and got[2] and got[3] end)
      end)
      assert.equals(1, n)
      assert.equals('new.lua', got[1].entries[1].path)
    end)

    it('runs a forced refresh after the one in flight, never joins it', function()
      local a, b
      local n = count_status(function()
        git.status(repo, {}, function(r) a = r end)          -- in flight
        write(repo .. '/later.lua')                           -- …then the repo changes
        git.status(repo, { force = true, delay = 0 }, function(r) b = r end)
        vim.wait(5000, function() return a ~= nil and b ~= nil end)
      end)
      assert.equals(2, n)
      assert.are_not.equal(a, b)
      assert.equals('later.lua', b.entries[1].path)
    end)

    it('runs only a few processes at a time for many repositories', function()
      local roots = {}
      for i = 1, 7 do
        roots[i] = base .. '/nebula' .. i
        vim.fn.mkdir(roots[i], 'p')
        sh(roots[i], 'init', '-q')
      end
      local orig, live, peak = vim.system, 0, 0
      vim.system = function(cmd, opts, on_exit)
        live = live + 1
        peak = math.max(peak, live)
        return orig(cmd, opts, function(res) live = live - 1; on_exit(res) end)
      end
      local done = 0
      for _, r in ipairs(roots) do git.status(r, {}, function() done = done + 1 end) end
      vim.wait(10000, function() return done == #roots end)
      vim.system = orig
      assert.equals(#roots, done)
      assert.is_true(peak <= 4)
    end)

    it('fetches again once the ignored list is wanted', function()
      write(repo .. '/.gitignore', 'out/')
      write(repo .. '/out/big.bin')
      local plain, full
      git.status(repo, {}, function(r) plain = r end)
      vim.wait(5000, function() return plain ~= nil end)
      assert.same({}, plain.ignored)

      git.status(repo, { ignored = true }, function(r) full = r end)
      vim.wait(5000, function() return full ~= nil end)
      assert.equals('out', full.ignored[1].path)
    end)
  end)
end)
