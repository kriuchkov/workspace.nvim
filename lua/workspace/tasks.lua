-- Task runner: reads tasks.json or .tasks.lua from project root.
-- Runs commands in a bottom terminal split.
local M = {}

local fn  = vim.fn
local api = vim.api

-- ── Config loading ────────────────────────────────────────────────────────────

-- Where to look for a task file. In a multi-repo workspace tasks.json lives in
-- each member repo, not the workspace root, so prefer the active repo's dir,
-- then the current file's dir, then the cwd. Never another member repo: a
-- `build`/`run` picked up from an unrelated repo would run there unannounced.
local function task_dirs()
  local dirs, seen = {}, {}
  local function add(d)
    if d and d ~= '' and not seen[d] then seen[d] = true; dirs[#dirs + 1] = d end
  end
  local ok, repos = pcall(require, 'workspace.repos')
  if ok then
    pcall(function()
      local active = repos.active()
      add(active and active.abspath)
    end)
  end
  if vim.bo.buftype == '' then
    local bufdir = fn.expand('%:p:h')
    if bufdir ~= '' then add(bufdir) end
  end
  add(fn.getcwd())
  return dirs
end

-- Returns (tasks_table, dir) for the first dir that has a task file, else nil.
-- A task file that exists but cannot be read is reported and ends the search
-- (third result true) rather than silently handing over to the next directory.
local function load_config()
  for _, dir in ipairs(task_dirs()) do
    -- tasks.json: { "build": "cargo build", "test": "cargo test" }
    local json = dir .. '/tasks.json'
    if fn.filereadable(json) == 1 then
      local ok, data = pcall(fn.json_decode, table.concat(fn.readfile(json), ''))
      if ok and type(data) == 'table' then return data, dir end
      vim.notify(('Tasks: %s is not valid JSON%s'):format(
        fn.fnamemodify(json, ':~'), ok and ' (expected an object)' or (': ' .. tostring(data))),
        vim.log.levels.ERROR)
      return nil, nil, true
    end
    -- .tasks.lua: return { build = 'cargo build', test = 'cargo test' }
    local lua = dir .. '/.tasks.lua'
    if fn.filereadable(lua) == 1 then
      local ok, data = pcall(dofile, lua)
      if ok and type(data) == 'table' then return data, dir end
    end
  end
  return nil
end

-- ── Execution ─────────────────────────────────────────────────────────────────

local _term_buf = nil  -- reuse the task terminal window

-- The banner: `▶ repo · task  · running…`, then passed / failed by exit code.
local function set_winbar(win, name, state, hl)
  if win and api.nvim_win_is_valid(win) then
    -- Escape % so a task name like "100% coverage" isn't read as a statusline item.
    local esc = function(t) return (t:gsub('%%', '%%%%')) end
    vim.wo[win].winbar = '%#CSUiBarTitle# ▶ ' .. esc(name) .. '%#CSUiBarCount#  · '
      .. '%#' .. hl .. '#' .. esc(state) .. ' '
  end
end

-- Show how the task ran: a winbar banner (running → passed/failed by exit code)
-- and green/red matches on the usual test/build keywords, plus a notification.
local function decorate(buf, win, name)
  vim.b[buf].cs_label = name
  require('workspace.ui').panel(buf, 'Task', name)
  set_winbar(win, name, 'running…', 'CSUiWarn')
  api.nvim_win_call(win, function()
    fn.clearmatches()
    fn.matchadd('DiagnosticOk',    [[\c\<\(ok\|pass\|passed\)\>\|✓]])
    fn.matchadd('DiagnosticError', [[\cFAIL\|\<error\|panic\|--- FAIL\|✗]])
  end)
  api.nvim_create_autocmd('TermClose', {
    buffer = buf, once = true,
    callback = function()
      -- A restart kills the old job; ignore its late TermClose if the window has
      -- already moved on to a newer task buffer.
      if not (api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf) then return end
      local code = vim.v.event.status or 0
      local ok   = code == 0
      set_winbar(win, name, ok and '✓ passed' or ('✗ failed · exit ' .. code),
        ok and 'CSUiOk' or 'CSUiErr')
      vim.notify(('Task %s: %s'):format(name, ok and 'passed ✓' or ('failed ✗ (exit ' .. code .. ')')),
        ok and vim.log.levels.INFO or vim.log.levels.ERROR)
    end,
  })
end

-- Run `cmd` from `dir` (so a member repo's task runs in that repo, not the
-- workspace root).
local function open_terminal(cmd, dir, name)
  local old = (_term_buf and api.nvim_buf_is_valid(_term_buf)) and _term_buf or nil
  -- Reuse the window of the previous task terminal, else open a new split.
  local win = old and fn.bufwinid(old) or -1
  if win ~= -1 then
    api.nvim_set_current_win(win)
    api.nvim_win_set_buf(win, api.nvim_create_buf(true, false))
  else
    vim.cmd 'botright new'
    api.nvim_win_set_height(0, math.floor(vim.o.lines * 0.28))
  end
  -- jobstart, not `:terminal {cmd}`: the Ex command expands % and # in the
  -- command line to file names, mangling `printf '%s'`, `date +%F` and the like.
  local ok, err = pcall(fn.jobstart, cmd,
    { term = true, cwd = (dir and dir ~= '') and dir or nil })
  -- The previous run's buffer would otherwise pile up as a dead listed term://.
  if old then pcall(api.nvim_buf_delete, old, { force = true }) end
  if not ok then
    _term_buf = nil
    vim.notify('Tasks: ' .. tostring(err), vim.log.levels.ERROR)
    return
  end
  _term_buf = api.nvim_get_current_buf()
  decorate(_term_buf, api.nvim_get_current_win(), name or 'task')
  vim.cmd 'startinsert'
end

function M.run(name)
  local tasks, dir, reported = load_config()
  if not tasks then
    if not reported then
      vim.notify('Tasks: no tasks.json / .tasks.lua found (active repo, file dir, cwd)',
                 vim.log.levels.WARN)
    end
    return
  end
  local cmd = tasks[name]
  if type(cmd) ~= 'string' then
    vim.notify(('Tasks: %s task "%s" in %s'):format(
      cmd == nil and 'unknown' or 'non-string', name, fn.fnamemodify(dir, ':t')),
      vim.log.levels.ERROR)
    return
  end
  -- Say whose task this is: the label is what stays visible while it runs.
  open_terminal(cmd, dir, fn.fnamemodify(dir, ':t') .. ' · ' .. name)
end

function M.pick()
  local tasks, dir, reported = load_config()
  if not tasks then
    if not reported then
      vim.notify('Tasks: no tasks.json / .tasks.lua found (active repo, file dir, cwd)',
                 vim.log.levels.WARN)
    end
    return
  end
  local items = {}
  for name, cmd in pairs(tasks) do
    if type(name) == 'string' and type(cmd) == 'string' then
      table.insert(items, { name = name, cmd = cmd })
    end
  end
  if #items == 0 then
    vim.notify('Tasks: tasks file is empty', vim.log.levels.WARN)
    return
  end
  table.sort(items, function(a, b) return a.name < b.name end)
  vim.ui.select(items, {
    prompt      = 'Run task (' .. fn.fnamemodify(dir, ':t') .. ')',
    format_item = function(item) return item.name .. '   ' .. item.cmd end,
  }, function(item)
    if item then M.run(item.name) end
  end)
end

-- ── Setup ─────────────────────────────────────────────────────────────────────

function M.setup()
  local map = vim.keymap.set
  -- <leader>R (not <leader>rr — that's neotest "run nearest test").
  map('n', '<leader>R', M.pick,
    { silent = true, desc = 'Tasks: pick and run' })
  map('n', '<leader>rb', function() M.run('build') end,
    { silent = true, desc = 'Tasks: build' })
  map('n', '<leader>rt', function() M.run('test') end,
    { silent = true, desc = 'Tasks: test' })
  map('n', '<leader>rl', function() M.run('lint') end,
    { silent = true, desc = 'Tasks: lint' })
  map('n', '<leader>rx', function() M.run('run') end,
    { silent = true, desc = 'Tasks: run' })
end

return M
