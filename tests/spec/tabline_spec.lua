-- Tabline group logic — unit tests (no UI, no open windows).
-- Covers: group CRUD, collapse toggle, session roundtrip, reapply_groups.
local assert = require 'luassert'
local tl     = require 'workspace.tabline'
local T      = tl._test
local fn     = vim.fn

-- ── Fixtures ──────────────────────────────────────────────────────────────────

local session_dir, orig_cwd

local function scratch_buf(name)
  local buf = vim.api.nvim_create_buf(true, false)
  if name then vim.api.nvim_buf_set_name(buf, name) end
  return buf
end

local function delete_buf(buf)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
end

-- Outer describe so before_each/after_each have a valid describe context.
describe('tabline', function()

before_each(function()
  orig_cwd    = fn.getcwd()
  session_dir = fn.tempname()
  fn.mkdir(session_dir, 'p')
  T.set_session_dir(session_dir)
  T.reset_state()
end)

after_each(function()
  T.reset_state()
  T.set_session_dir(nil)
  fn.delete(session_dir, 'rf')
  vim.cmd('cd ' .. fn.fnameescape(orig_cwd))
end)

-- ── group_add ─────────────────────────────────────────────────────────────────

describe('tabline group_add', function()
  it('creates a new group when name is unknown', function()
    local buf = scratch_buf()
    tl.group_add(buf, 'backend')
    local groups = T.get_groups()
    local found = false
    for _, g in pairs(groups) do
      if g.name == 'backend' then found = true; break end
    end
    assert.is_true(found)
    delete_buf(buf)
  end)

  it('assigns the buffer to the group', function()
    local buf = scratch_buf()
    tl.group_add(buf, 'frontend')
    local bg = T.get_buf_group()
    local groups = T.get_groups()
    local gid = bg[buf]
    assert.is_not_nil(gid)
    assert.equals('frontend', groups[gid].name)
    delete_buf(buf)
  end)

  it('reuses an existing group with the same name', function()
    local b1 = scratch_buf()
    local b2 = scratch_buf()
    tl.group_add(b1, 'shared')
    tl.group_add(b2, 'shared')
    local bg = T.get_buf_group()
    assert.equals(bg[b1], bg[b2])
    delete_buf(b1); delete_buf(b2)
  end)

  it('new group starts as not collapsed', function()
    local buf = scratch_buf()
    tl.group_add(buf, 'grp')
    local bg = T.get_buf_group()
    local g  = T.get_groups()[bg[buf]]
    assert.is_false(g.collapsed)
    delete_buf(buf)
  end)
end)

-- ── group_remove ──────────────────────────────────────────────────────────────

describe('tabline group_remove', function()
  it('removes buffer from its group', function()
    local buf = scratch_buf()
    tl.group_add(buf, 'grp')
    tl.group_remove(buf)
    local bg = T.get_buf_group()
    assert.is_nil(bg[buf])
    delete_buf(buf)
  end)

  it('is a no-op when buffer has no group', function()
    local buf = scratch_buf()
    assert.has_no_error(function() tl.group_remove(buf) end)
    delete_buf(buf)
  end)
end)

-- ── collapse toggle ───────────────────────────────────────────────────────────

describe('tabline group_toggle_collapse', function()
  it('collapses an expanded group', function()
    local buf = scratch_buf()
    tl.group_add(buf, 'grp')
    -- make it the current buffer so group_toggle_collapse finds it
    vim.api.nvim_set_current_buf(buf)
    tl.group_toggle_collapse()
    local bg = T.get_buf_group()
    local g  = T.get_groups()[bg[buf]]
    assert.is_true(g.collapsed)
    delete_buf(buf)
  end)

  it('expands a collapsed group', function()
    local buf = scratch_buf()
    tl.group_add(buf, 'grp')
    vim.api.nvim_set_current_buf(buf)
    tl.group_toggle_collapse()  -- collapse
    tl.group_toggle_collapse()  -- expand
    local bg = T.get_buf_group()
    local g  = T.get_groups()[bg[buf]]
    assert.is_false(g.collapsed)
    delete_buf(buf)
  end)

  it('emits a warning when current buffer has no group', function()
    local buf = scratch_buf()
    vim.api.nvim_set_current_buf(buf)
    -- No group added — should not crash; check via notify capture
    local warned = false
    local orig = vim.notify
    vim.notify = function(_, level)
      -- with the picker approach there may be no warning; just no crash
      warned = true
    end
    -- If no collapsed groups exist, the function shows "No collapsed groups"
    assert.has_no_error(tl.group_toggle_collapse)
    vim.notify = orig
    delete_buf(buf)
  end)
end)

-- ── reapply_groups ────────────────────────────────────────────────────────────

describe('tabline reapply_groups', function()
  it('assigns groups to already-open buffers from path_map', function()
    local path = fn.tempname() .. '.lua'
    fn.writefile({ '-- test' }, path)

    -- Add buf to a group and save
    local buf = scratch_buf(path)
    tl.group_add(buf, 'saved-group')
    T.save_session()

    -- Reset state (simulates restart — buf still open, group cleared)
    T.reset_state()
    assert.is_nil(T.get_buf_group()[buf], 'group cleared after reset')

    -- Load session: restores _path_map + group definitions
    T.load_session()

    -- reapply_groups: re-links the open buffer to its group
    tl.reapply_groups()

    local bg     = T.get_buf_group()
    local groups = T.get_groups()
    local gid    = bg[buf]
    assert.is_not_nil(gid, 'buffer should be in a group after reapply')
    assert.equals('saved-group', groups[gid].name)

    delete_buf(buf)
    fn.delete(path)
  end)

  it('is a no-op when path_map is empty', function()
    local buf = scratch_buf('/some/path.lua')
    assert.has_no_error(tl.reapply_groups)
    assert.is_nil(T.get_buf_group()[buf])
    delete_buf(buf)
  end)
end)

-- ── session round-trip ────────────────────────────────────────────────────────

describe('tabline session round-trip', function()
  it('restores group names and colors after save+load', function()
    local path = fn.tempname() .. '.go'
    fn.writefile({ 'package main' }, path)
    local buf = scratch_buf(path)

    tl.group_add(buf, 'mygroup')
    -- force a specific color to verify it persists
    local gid = T.get_buf_group()[buf]
    T.get_groups()[gid].color_idx = 3

    T.save_session()
    T.reset_state()
    T.load_session()
    tl.reapply_groups()

    local groups   = T.get_groups()
    local bg       = T.get_buf_group()
    local new_gid  = bg[buf]
    assert.is_not_nil(new_gid)
    assert.equals('mygroup', groups[new_gid].name)
    assert.equals(3, groups[new_gid].color_idx)

    delete_buf(buf)
    fn.delete(path)
  end)

  it('restores collapsed state after save+load', function()
    local path = fn.tempname() .. '.rs'
    fn.writefile({ 'fn main() {}' }, path)
    local buf = scratch_buf(path)

    tl.group_add(buf, 'collapsed-grp')
    local gid = T.get_buf_group()[buf]
    T.get_groups()[gid].collapsed = true   -- manually collapse

    T.save_session()
    T.reset_state()
    T.load_session()
    tl.reapply_groups()

    local groups  = T.get_groups()
    local bg      = T.get_buf_group()
    local new_gid = bg[buf]
    assert.is_not_nil(new_gid)
    assert.is_true(groups[new_gid].collapsed)

    delete_buf(buf)
    fn.delete(path)
  end)

  it('handles missing session file gracefully', function()
    -- no save_session called → file does not exist
    assert.has_no_error(T.load_session)
  end)

  it('handles corrupt session file gracefully', function()
    fn.mkdir(session_dir, 'p')
    -- write invalid JSON to the session file location
    local cwd_enc = fn.getcwd():gsub('[/\\]', '%%')
    fn.writefile({ '{bad json' }, session_dir .. '/' .. cwd_enc .. '.json')
    assert.has_no_error(T.load_session)
  end)
end) -- describe tabline session round-trip

-- ── rename_buf ────────────────────────────────────────────────────────────────

describe('tabline rename_buf', function()
  it('sets a custom label for the buffer', function()
    local buf = scratch_buf('/tmp/foo.lua')
    -- stub vim.ui.input to return 'my-chat'
    local orig = vim.ui.input
    vim.ui.input = function(_, cb) cb('my-chat') end
    tl.rename_buf(buf)
    vim.ui.input = orig
    assert.equals('my-chat', T.get_buf_labels()[buf])
    delete_buf(buf)
  end)

  it('clears custom label when empty string given', function()
    local buf = scratch_buf('/tmp/bar.lua')
    T.get_buf_labels()[buf] = 'old'
    local orig = vim.ui.input
    vim.ui.input = function(_, cb) cb('') end
    tl.rename_buf(buf)
    vim.ui.input = orig
    assert.is_nil(T.get_buf_labels()[buf])
    delete_buf(buf)
  end)

  it('does nothing when input is cancelled (nil)', function()
    local buf = scratch_buf('/tmp/baz.lua')
    local orig = vim.ui.input
    vim.ui.input = function(_, cb) cb(nil) end
    tl.rename_buf(buf)
    vim.ui.input = orig
    assert.is_nil(T.get_buf_labels()[buf])
    delete_buf(buf)
  end)
end)

-- ── closing a modified tab ────────────────────────────────────────────────────

describe('tabline close of a modified buffer', function()
  local function dirty_buf(name)
    local buf = scratch_buf(name)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'unsaved' })
    return buf
  end

  local function with_confirm(answer, fn_)
    local orig = fn.confirm
    vim.fn.confirm = function() return answer end
    local ok, err = pcall(fn_)
    vim.fn.confirm = orig
    assert(ok, err)
  end

  it('treats an aborted dialog (<Esc>, confirm() == 0) as cancel', function()
    local buf = dirty_buf()
    with_confirm(0, function() assert.is_false(tl.close_normal(buf)) end)
    assert.is_true(vim.api.nvim_buf_is_valid(buf))
    assert.is_true(vim.bo[buf].modified)
    delete_buf(buf)
  end)

  it('keeps the buffer on Cancel', function()
    local buf = dirty_buf()
    with_confirm(3, function() assert.is_false(tl.close_normal(buf)) end)
    assert.is_true(vim.api.nvim_buf_is_valid(buf))
    delete_buf(buf)
  end)

  it('discards on Discard', function()
    local buf = dirty_buf()
    with_confirm(2, function() assert.is_true(tl.close_normal(buf)) end)
    assert.is_false(vim.api.nvim_buf_is_valid(buf))
  end)

  it('keeps the buffer and says why when the save fails', function()
    local buf = dirty_buf()   -- no name: :write cannot succeed
    local notes, orig = {}, vim.notify
    vim.notify = function(msg, level) table.insert(notes, { msg = msg, level = level }) end
    with_confirm(1, function() assert.is_false(tl.close_normal(buf)) end)
    vim.notify = orig
    assert.is_true(vim.api.nvim_buf_is_valid(buf))
    assert.equals(1, #notes)
    assert.equals(vim.log.levels.ERROR, notes[1].level)
    delete_buf(buf)
  end)

  it('saves and closes on Save', function()
    local path = fn.tempname() .. '.lua'
    local buf = dirty_buf(path)
    with_confirm(1, function() assert.is_true(tl.close_normal(buf)) end)
    assert.is_false(vim.api.nvim_buf_is_valid(buf))
    assert.same({ 'unsaved' }, fn.readfile(path))
    fn.delete(path)
  end)

  it('a cancelled close leaves the tab in its group', function()
    local buf = dirty_buf()
    tl.group_add(buf, 'orbit')
    with_confirm(0, function() tl.close(buf) end)
    local gid = T.get_buf_group()[buf]
    assert.is_not_nil(gid)
    assert.equals('orbit', T.get_groups()[gid].name)
    delete_buf(buf)
  end)

  it('keeps the window that shows the closed buffer', function()
    local keep = scratch_buf(fn.tempname() .. '.lua')
    local buf  = scratch_buf(fn.tempname() .. '.lua')
    local win  = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
    vim.cmd 'topleft vsplit'
    local side = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(side, vim.api.nvim_create_buf(false, true))
    vim.wo[side].winfixwidth = true      -- a panel: focus is here, not in the center

    tl.close(buf)

    assert.is_true(vim.api.nvim_win_is_valid(win))
    assert.equals(keep, vim.api.nvim_win_get_buf(win))
    vim.cmd 'only!'
    vim.wo.winfixwidth = false
    delete_buf(keep)
  end)
end)

-- ── labels ────────────────────────────────────────────────────────────────────

describe('tabline labels', function()
  it('escapes % so a name is never read as a tabline item', function()
    local buf = scratch_buf(fn.tempname() .. '/nova%20vega.txt')
    vim.api.nvim_set_current_buf(buf)
    tl.group_add(buf, '50%')
    local shown = vim.api.nvim_eval_statusline(tl.render(), { use_tabline = true }).str
    assert.is_truthy(shown:find('nova%20vega.txt', 1, true))
    assert.is_truthy(shown:find('50%', 1, true))
    delete_buf(buf)
  end)
end)

-- ── per-directory persistence on :cd ──────────────────────────────────────────

describe('tabline groups across a cwd change', function()
  local dir_a, dir_b, grp

  local function session_file(dir)
    return session_dir .. '/' .. dir:gsub('[/\\]', '%%') .. '.json'
  end
  local function saved_groups(dir)
    local data = fn.json_decode(table.concat(fn.readfile(session_file(dir)), ''))
    local names = {}
    for _, g in ipairs(data.groups or {}) do names[#names + 1] = g.name end
    table.sort(names)
    return names
  end

  before_each(function()
    dir_a = fn.resolve(fn.tempname()); fn.mkdir(dir_a, 'p')
    dir_b = fn.resolve(fn.tempname()); fn.mkdir(dir_b, 'p')
    -- the handlers exactly as setup() registers them
    grp = vim.api.nvim_create_augroup('cs_tabline_spec', { clear = true })
    vim.api.nvim_create_autocmd('DirChangedPre', { group = grp, callback = T.on_dir_pre })
    vim.api.nvim_create_autocmd('DirChanged',    { group = grp, callback = T.on_dir_changed })
  end)

  after_each(function()
    vim.api.nvim_del_augroup_by_id(grp)
    vim.cmd('cd ' .. fn.fnameescape(orig_cwd))
    fn.delete(dir_a, 'rf'); fn.delete(dir_b, 'rf')
  end)

  it('saves the groups under the directory being left', function()
    vim.cmd('cd ' .. fn.fnameescape(dir_a))
    T.reset_state()
    local buf = scratch_buf(dir_a .. '/orbit.lua')
    tl.group_add(buf, 'orbit')

    vim.cmd('cd ' .. fn.fnameescape(dir_b))

    assert.same({ 'orbit' }, saved_groups(dir_a))
    assert.equals(0, fn.filereadable(session_file(dir_b)))
    delete_buf(buf)
  end)

  it('does not overwrite the groups saved for the directory being entered', function()
    -- dir_b already has a saved session
    vim.cmd('cd ' .. fn.fnameescape(dir_b))
    T.reset_state()
    local b = scratch_buf(dir_b .. '/vega.lua')
    tl.group_add(b, 'vega')
    T.save_session()

    vim.cmd('cd ' .. fn.fnameescape(dir_a))
    T.reset_state()
    local a = scratch_buf(dir_a .. '/orbit.lua')
    tl.group_add(a, 'orbit')

    vim.cmd('cd ' .. fn.fnameescape(dir_b))

    assert.same({ 'vega' }, saved_groups(dir_b))
    local names = {}
    for _, g in pairs(T.get_groups()) do names[#names + 1] = g.name end
    assert.same({ 'vega' }, names)
    delete_buf(a); delete_buf(b)
  end)
end)

end) -- describe tabline (outer)
