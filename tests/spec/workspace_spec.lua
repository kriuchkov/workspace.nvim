-- Workspace manager — user-case tests.
-- Uses a temp WDIR per test so nothing touches real workspace state.
local assert = require 'luassert'
local ws     = require 'workspace.workspace'

-- ── Fixtures ──────────────────────────────────────────────────────────────────

local wdir, projdir, orig_cwd

local function make_file(path, content)
  vim.fn.writefile({ content or '-- test' }, path)
end

local function listed_paths()
  local paths = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buflisted then
      local p = vim.api.nvim_buf_get_name(buf)
      if p ~= '' then table.insert(paths, p) end
    end
  end
  return paths
end

local function close_all_bufs()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end
end

-- Outer describe so before_each/after_each have a valid describe context.
describe('workspace', function()

before_each(function()
  orig_cwd = vim.fn.getcwd()
  -- resolve() to avoid /var vs /private/var symlink mismatch on macOS
  wdir     = vim.fn.resolve(vim.fn.tempname())
  projdir  = vim.fn.resolve(vim.fn.tempname())
  vim.fn.mkdir(wdir,    'p')
  vim.fn.mkdir(projdir, 'p')
  ws._set_wdir(wdir)
  ws._current = nil
  make_file(projdir .. '/a.lua')
  make_file(projdir .. '/b.lua')
  vim.cmd('cd ' .. vim.fn.fnameescape(projdir))
end)

after_each(function()
  close_all_bufs()
  vim.cmd('cd ' .. vim.fn.fnameescape(orig_cwd))
  vim.fn.delete(wdir,    'rf')
  vim.fn.delete(projdir, 'rf')
  ws._current   = nil
  ws._ws_launch = nil
  ws._dropped   = nil
  ws._deleted   = {}
end)

local function ws_files()
  return vim.fn.glob(wdir .. '/ws_*.json', true, true)
end

local function with_confirm(answer, fn_)
  local orig, asked = vim.fn.confirm, 0
  vim.fn.confirm = function() asked = asked + 1; return answer end
  local ok, err = pcall(fn_)
  vim.fn.confirm = orig
  assert(ok, err)
  return asked
end

local function capture_notify(fn_)
  local got, orig = {}, vim.notify
  vim.notify = function(msg, level) table.insert(got, { msg = msg, level = level }) end
  local ok, err = pcall(fn_)
  vim.notify = orig
  assert(ok, err)
  return got
end

-- ── save() ────────────────────────────────────────────────────────────────────

describe('workspace save()', function()
  it('creates a workspace JSON file on disk', function()
    ws.save('proj')
    assert.equals(1, vim.fn.filereadable(wdir .. '/ws_proj.json'))
  end)

  it('persists cwd, name, and active file', function()
    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/a.lua'))
    ws.save('proj')
    local raw  = table.concat(vim.fn.readfile(wdir .. '/ws_proj.json'), '')
    local data = vim.fn.json_decode(raw)
    assert.equals('proj',   data.name)
    assert.equals(projdir,  data.cwd)
    assert.is_truthy(data.active:find('a%.lua'))
  end)

  it('includes all listed file buffers', function()
    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/a.lua'))
    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/b.lua'))
    ws.save('proj')
    local data = vim.fn.json_decode(
      table.concat(vim.fn.readfile(wdir .. '/ws_proj.json'), ''))
    assert.equals(2, #data.files)
  end)

  it('sets _current to the saved name', function()
    ws.save('proj')
    assert.equals('proj', ws._current)
  end)

  it('writes _last so it survives restart', function()
    ws.save('proj')
    assert.equals('proj', ws._read_last())
  end)

  it('uses cwd basename as default name', function()
    local base = vim.fn.fnamemodify(projdir, ':t')
    ws.save()
    assert.equals(base, ws._current)
  end)

  it('silent=true skips the notify', function()
    local got = {}
    local orig = vim.notify
    vim.notify = function(msg) table.insert(got, msg) end
    ws.save('proj', true)
    vim.notify = orig
    assert.equals(0, #got)
  end)

  it('silent=false (default) shows a notify', function()
    local got = {}
    local orig = vim.notify
    vim.notify = function(msg) table.insert(got, msg) end
    ws.save('proj')
    vim.notify = orig
    assert.equals(1, #got)
    assert.is_truthy(got[1]:find('proj'))
  end)
end)

-- ── list() / _update_index ────────────────────────────────────────────────────

describe('workspace list()', function()
  it('returns empty table when no workspaces saved', function()
    assert.same({}, ws.list())
  end)

  it('returns saved workspaces', function()
    ws.save('alpha')
    ws.save('beta')
    local list = ws.list()
    assert.equals(2, #list)
    local names = {}
    for _, w in ipairs(list) do names[w.name] = true end
    assert.is_truthy(names['alpha'])
    assert.is_truthy(names['beta'])
  end)

  it('does not duplicate on repeated saves with same name', function()
    ws.save('proj')
    ws.save('proj')
    assert.equals(1, #ws.list())
  end)
end)

-- ── current_name() ────────────────────────────────────────────────────────────

describe('workspace current_name()', function()
  it('returns _current when set', function()
    ws._current = 'myws'
    assert.equals('myws', ws.current_name())
  end)

  it('falls back to cwd basename when _current is nil', function()
    ws._current = nil
    local expected = vim.fn.fnamemodify(vim.fn.getcwd(), ':t')
    assert.equals(expected, ws.current_name())
  end)
end)

-- ── _write_last / _read_last ──────────────────────────────────────────────────

describe('workspace last persistence', function()
  it('roundtrips the workspace name', function()
    ws._write_last('myproject')
    assert.equals('myproject', ws._read_last())
  end)

  it('returns nil when no last file exists', function()
    assert.is_nil(ws._read_last())
  end)
end)

-- ── load() ────────────────────────────────────────────────────────────────────

describe('workspace load()', function()
  it('restores cwd to the saved directory', function()
    local other = vim.fn.resolve(vim.fn.tempname())
    vim.fn.mkdir(other, 'p')
    vim.cmd('cd ' .. vim.fn.fnameescape(other))
    ws.save('other')
    ws._current = nil
    vim.cmd('cd ' .. vim.fn.fnameescape(projdir))

    ws.load('other')
    assert.equals(other, vim.fn.getcwd())

    vim.fn.delete(other, 'rf')
  end)

  it('opens saved files as listed buffers', function()
    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/a.lua'))
    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/b.lua'))
    ws.save('proj')
    close_all_bufs()
    ws._current = nil

    ws.load('proj')

    local paths = listed_paths()
    local has_a = vim.tbl_contains(paths, projdir .. '/a.lua')
    local has_b = vim.tbl_contains(paths, projdir .. '/b.lua')
    assert.is_truthy(has_a)
    assert.is_truthy(has_b)
  end)

  it('focuses the previously active file', function()
    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/a.lua'))
    ws.save('proj')
    close_all_bufs()
    ws._current = nil

    ws.load('proj')

    local active = vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf())
    assert.is_truthy(active:find('a%.lua'))
  end)

  it('sets _current to the loaded workspace name', function()
    ws.save('proj')
    ws._current = nil
    ws.load('proj')
    assert.equals('proj', ws._current)
  end)

  it('closes unmodified listed buffers before restoring', function()
    -- open a file that is NOT part of the workspace
    local extra = projdir .. '/extra.lua'
    make_file(extra)
    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/a.lua'))
    ws.save('proj')
    close_all_bufs()

    -- open extra as a fresh unmodified buffer
    vim.cmd('edit ' .. vim.fn.fnameescape(extra))
    ws._current = nil
    ws.load('proj')

    local paths = listed_paths()
    assert.is_falsy(vim.tbl_contains(paths, extra))
  end)

  it('preserves modified buffers during load', function()
    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/a.lua'))
    ws.save('proj')

    -- create and dirty a buffer that is not in the workspace
    local extra = projdir .. '/dirty.lua'
    make_file(extra)
    vim.cmd('edit ' .. vim.fn.fnameescape(extra))
    local dirty_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(dirty_buf, 0, -1, false, { '-- dirty' })
    -- buffer now has unsaved changes
    assert.is_truthy(vim.bo[dirty_buf].modified)

    ws._current = nil
    ws.load('proj')

    assert.is_truthy(vim.api.nvim_buf_is_valid(dirty_buf))
  end)

  it('shows an error and does not crash for a missing workspace', function()
    local errors = {}
    local orig = vim.notify
    vim.notify = function(msg, level)
      if level == vim.log.levels.ERROR then table.insert(errors, msg) end
    end
    ws.load('does_not_exist')
    vim.notify = orig
    assert.equals(1, #errors)
    assert.is_truthy(errors[1]:find('not found'))
  end)

  it('shows an error and does not crash for corrupt JSON', function()
    vim.fn.writefile({ '{bad json' }, wdir .. '/ws_bad.json')
    local errors = {}
    local orig = vim.notify
    vim.notify = function(msg, level)
      if level == vim.log.levels.ERROR then table.insert(errors, msg) end
    end
    ws.load('bad')
    vim.notify = orig
    assert.equals(1, #errors)
    assert.is_truthy(errors[1]:find('corrupt'))
  end)
end)

-- ── save + load roundtrip ─────────────────────────────────────────────────────

describe('workspace save/load roundtrip', function()
  it('restores the exact file list after a session break', function()
    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/a.lua'))
    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/b.lua'))
    ws.save('session')

    -- simulate "closing Neovim"
    close_all_bufs()
    ws._current = nil

    ws.load('session')

    local paths = listed_paths()
    assert.equals(2, #paths)
    assert.is_truthy(vim.tbl_contains(paths, projdir .. '/a.lua'))
    assert.is_truthy(vim.tbl_contains(paths, projdir .. '/b.lua'))
  end)
end)

-- ── delete() ─────────────────────────────────────────────────────────────────

describe('workspace delete()', function()
  it('removes the workspace file from disk', function()
    ws.save('todel')
    -- bypass confirm dialog
    local orig = vim.fn.confirm
    vim.fn.confirm = function() return 1 end
    ws.delete('todel')
    vim.fn.confirm = orig
    assert.equals(0, vim.fn.filereadable(wdir .. '/ws_todel.json'))
  end)

  it('removes the workspace from the index', function()
    ws.save('todel')
    local orig = vim.fn.confirm
    vim.fn.confirm = function() return 1 end
    ws.delete('todel')
    vim.fn.confirm = orig
    local names = {}
    for _, w in ipairs(ws.list()) do names[w.name] = true end
    assert.is_falsy(names['todel'])
  end)

  it('clears _current when the active workspace is deleted', function()
    ws.save('todel')
    assert.equals('todel', ws._current)
    local orig = vim.fn.confirm
    vim.fn.confirm = function() return 1 end
    ws.delete('todel')
    vim.fn.confirm = orig
    assert.is_nil(ws._current)
  end)

  it('does nothing when user cancels the confirm', function()
    ws.save('keep')
    local orig = vim.fn.confirm
    vim.fn.confirm = function() return 2 end  -- "No"
    ws.delete('keep')
    vim.fn.confirm = orig
    assert.equals(1, vim.fn.filereadable(wdir .. '/ws_keep.json'))
  end)

  it('reports an unknown name instead of "deleting" it', function()
    local asked
    local notes = capture_notify(function()
      asked = with_confirm(1, function() ws.delete('aurora') end)
    end)
    assert.equals(0, asked)
    assert.equals(1, #notes)
    assert.is_truthy(notes[1].msg:find('not found'))
  end)
end) -- describe workspace delete()

-- ── snapshot filenames ────────────────────────────────────────────────────────

describe('workspace snapshot filenames', function()
  it('keeps the plain path for names made of [%w-_]', function()
    ws.save('orbit-1_a', true)
    assert.equals(1, vim.fn.filereadable(wdir .. '/ws_orbit-1_a.json'))
  end)

  it('gives names that only differ in sanitised characters their own file', function()
    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/a.lua'))
    ws.save('orbit vega', true)
    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/b.lua'))
    ws.save('orbit_vega', true)
    assert.equals(2, #ws_files())
    assert.are_not.equal(ws._get_ws_file('orbit vega'), ws._get_ws_file('orbit_vega'))

    local data = vim.fn.json_decode(
      table.concat(vim.fn.readfile(ws._get_ws_file('orbit vega')), ''))
    assert.equals('orbit vega', data.name)
    assert.is_truthy(data.active:find('a%.lua'))
  end)

  it('does not collide for non-ASCII names of equal length', function()
    ws.save('lyra α', true)
    ws.save('lyra β', true)
    assert.equals(2, #ws_files())
  end)

  it('still reads a snapshot written under the old sanitised name', function()
    vim.fn.writefile({ vim.fn.json_encode {
      name = 'nova nebula', cwd = projdir, files = { projdir .. '/a.lua' },
      active = projdir .. '/a.lua',
    } }, wdir .. '/ws_nova_nebula.json')

    assert.equals(wdir .. '/ws_nova_nebula.json', ws._get_ws_file('nova nebula'))
    ws.load('nova nebula')
    assert.equals('nova nebula', ws._current)
    assert.is_truthy(vim.api.nvim_buf_get_name(0):find('a%.lua'))
  end)

  it('does not mistake another workspace\'s file for a legacy one', function()
    ws.save('nova_nebula', true)   -- plain name: lives at the legacy path of "nova nebula"
    ws._current = nil
    local notes = capture_notify(function() ws.load('nova nebula') end)
    assert.is_nil(ws._current)
    assert.is_truthy(notes[1].msg:find('not found'))
  end)

  it('moves a legacy snapshot to the new path on save', function()
    vim.fn.writefile({ vim.fn.json_encode { name = 'nova nebula', cwd = projdir, files = {}, active = '' } },
      wdir .. '/ws_nova_nebula.json')
    ws.save('nova nebula', true)
    assert.equals(0, vim.fn.filereadable(wdir .. '/ws_nova_nebula.json'))
    assert.equals(1, #ws_files())
  end)
end)

-- ── exit autosave ─────────────────────────────────────────────────────────────

describe('workspace exit autosave', function()
  it('saves nothing for a session that is not a workspace launch', function()
    -- `nvim <file>` / git commit editor: no workspace loaded, argv is a file
    ws._ws_launch = false
    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/a.lua'))
    ws._autosave()
    assert.equals(0, #ws_files())
    assert.is_nil(ws._read_last())
  end)

  it('does not overwrite the project snapshot from a single-file session', function()
    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/a.lua'))
    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/b.lua'))
    ws.save(nil, true)                      -- the project's snapshot: 2 files
    local name = ws._current
    close_all_bufs()
    ws._current, ws._ws_launch = nil, false -- next session: `nvim a.lua`
    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/a.lua'))
    ws._autosave()
    local data = vim.fn.json_decode(
      table.concat(vim.fn.readfile(ws._get_ws_file(name)), ''))
    assert.equals(2, #data.files)
  end)

  it('saves under the cwd name for a workspace launch', function()
    ws._ws_launch = true
    ws._autosave()
    assert.equals(vim.fn.fnamemodify(projdir, ':t'), ws._current)
    assert.equals(1, #ws_files())
  end)

  it('always saves the workspace that is loaded', function()
    ws.save('orbit', true)
    ws._ws_launch = false
    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/b.lua'))
    ws._autosave()
    local data = vim.fn.json_decode(table.concat(vim.fn.readfile(wdir .. '/ws_orbit.json'), ''))
    assert.is_truthy(data.active:find('b%.lua'))
  end)

  it('does not resurrect a workspace deleted in this session', function()
    ws._ws_launch = true
    ws.save(nil, true)                      -- default name = cwd basename
    with_confirm(1, function() ws.delete(ws._current) end)
    ws._autosave()
    assert.equals(0, #ws_files())
    assert.same({}, ws.list())
  end)

  it('saves again once the user saves explicitly after a delete', function()
    ws._ws_launch = true
    ws.save('orbit', true)
    with_confirm(1, function() ws.delete('orbit') end)
    ws.save('orbit', true)
    ws._autosave()
    assert.equals(1, #ws_files())
  end)
end)

-- ── load() safety ─────────────────────────────────────────────────────────────

describe('workspace load() safety', function()
  it('closes nothing when the saved directory no longer exists', function()
    local gone = vim.fn.resolve(vim.fn.tempname())
    vim.fn.mkdir(gone, 'p')
    vim.cmd('cd ' .. vim.fn.fnameescape(gone))
    ws.save('vega', true)
    ws._current = nil
    vim.cmd('cd ' .. vim.fn.fnameescape(projdir))
    vim.fn.delete(gone, 'rf')

    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/a.lua'))
    local notes = capture_notify(function() ws.load('vega') end)

    assert.equals(projdir, vim.fn.getcwd())
    assert.is_nil(ws._current)
    assert.is_truthy(vim.tbl_contains(listed_paths(), projdir .. '/a.lua'))
    assert.equals(vim.log.levels.ERROR, notes[1].level)
  end)

  it('keeps the window when the shown buffer is closed by a switch', function()
    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/b.lua'))
    ws.save('orbit', true)
    ws._current = nil
    close_all_bufs()

    -- two windows; the one showing a soon-to-be-closed buffer must survive
    vim.cmd('edit ' .. vim.fn.fnameescape(projdir .. '/a.lua'))
    local win = vim.api.nvim_get_current_win()
    vim.cmd 'topleft vsplit'
    local side = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(side, vim.api.nvim_create_buf(false, true))
    vim.wo[side].winfixwidth = true
    vim.wo[side].winfixbuf = true

    ws.load('orbit')

    assert.is_true(vim.api.nvim_win_is_valid(win))
    assert.is_truthy(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win)):find('b%.lua'))
    vim.wo[side].winfixbuf = false
    vim.cmd 'only!'
  end)
end)

end) -- describe workspace (outer)
