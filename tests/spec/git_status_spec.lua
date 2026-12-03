-- Git status: the shared `--porcelain=v1 -z` parser behind the CHANGES panel
-- and the diff view's ]f/[f file list.
local assert = require 'luassert'

package.preload['mini.icons'] = package.preload['mini.icons'] or function()
  return { get = function() return '', 'MiniIconsGrey', false end }
end

local git_ui = require 'workspace.git_ui'

local function z(...) return table.concat({ ... }, '\0') .. '\0' end

describe('parse_status_z', function()
  it('keeps paths verbatim (spaces, quotes, non-ASCII)', function()
    local e = git_ui.parse_status_z(z(
      ' M src/orbit.lua', '?? notes vega.md', 'A  документ.md', '?? say "hi".txt'))
    assert.equals(4, #e)
    assert.same({ x = ' ', y = 'M', path = 'src/orbit.lua' }, e[1])
    assert.equals('notes vega.md', e[2].path)
    assert.equals('документ.md', e[3].path)
    assert.equals('A', e[3].x)
    assert.equals('say "hi".txt', e[4].path)
  end)

  it('reads a rename as two NUL fields: new path, then the original', function()
    local e = git_ui.parse_status_z(z('R  new name.txt', 'old name.txt', ' M lyra.lua'))
    assert.equals(2, #e)
    assert.equals('new name.txt', e[1].path)
    assert.equals('old name.txt', e[1].orig)
    assert.equals('lyra.lua', e[2].path)
    assert.is_nil(e[2].orig)
  end)

  it('does not mistake an arrow in a file name for a rename', function()
    local e = git_ui.parse_status_z(z('?? a -> b.txt'))
    assert.equals('a -> b.txt', e[1].path)
    assert.is_nil(e[1].orig)
  end)

  it('marks untracked directories and strips the trailing slash', function()
    local e = git_ui.parse_status_z(z('?? nova/', '?? nebula/aurora/'))
    assert.same({ x = '?', y = '?', path = 'nova', dir = true }, e[1])
    assert.equals('nebula/aurora', e[2].path)
    assert.is_true(e[2].dir)
  end)

  it('returns nothing for a clean tree', function()
    assert.same({}, git_ui.parse_status_z(''))
    assert.same({}, git_ui.parse_status_z(nil))
  end)
end)

describe('status_entries', function()
  if vim.fn.executable 'git' ~= 1 then return end

  local repo
  local function git(...)
    return vim.system({ 'git', '-C', repo, ... }, { text = true }):wait()
  end
  local function write(rel, text)
    vim.fn.mkdir(vim.fn.fnamemodify(repo .. '/' .. rel, ':h'), 'p')
    vim.fn.writefile({ text }, repo .. '/' .. rel)
  end

  before_each(function()
    repo = vim.fn.tempname()
    vim.fn.mkdir(repo, 'p')
    git('init', '-q')
  end)
  after_each(function() vim.fn.delete(repo, 'rf') end)

  it('lists real files by their real names', function()
    write('orbit one.txt', 'a')
    write('файл.txt', 'b')
    write('nova/inner.txt', 'c')
    git('add', '--', 'orbit one.txt')

    local by_path = {}
    for _, e in ipairs(git_ui.status_entries(repo)) do by_path[e.path] = e end
    assert.equals('A', by_path['orbit one.txt'].x)
    assert.equals('?', by_path['файл.txt'].x)
    assert.is_true(by_path['nova'].dir)
  end)

  it('is nil outside a repository', function()
    local plain = vim.fn.tempname()
    vim.fn.mkdir(plain, 'p')
    -- Stop git from discovering a repository above the temp dir.
    local saved = vim.env.GIT_CEILING_DIRECTORIES
    vim.env.GIT_CEILING_DIRECTORIES = vim.fn.fnamemodify(plain, ':h')
    local entries = git_ui.status_entries(plain)
    vim.env.GIT_CEILING_DIRECTORIES = saved
    vim.fn.delete(plain, 'rf')
    assert.is_nil(entries)
  end)
end)
