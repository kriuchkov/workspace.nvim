-- Test runner UI: detect framework, run tests, parse output, show summary.
local M = {}

local api = vim.api
local fn  = vim.fn
local ns  = api.nvim_create_namespace('cs_testui')

-- ── Framework detection ───────────────────────────────────────────────────────

local function detect_framework()
  local cwd = require('workspace.repos').active_cwd()
  if fn.filereadable(cwd .. '/go.mod') == 1 then
    -- -v: without it `--- PASS:` lines are never printed and nothing is counted.
    return 'go', 'go test -v ./... 2>&1'
  elseif fn.filereadable(cwd .. '/Cargo.toml') == 1 then
    return 'cargo', 'cargo test 2>&1'
  elseif fn.filereadable(cwd .. '/package.json') == 1 then
    local pkg = table.concat(fn.readfile(cwd .. '/package.json'), '')
    if pkg:match('"vitest"') then
      return 'vitest', 'npx vitest run 2>&1'
    else
      return 'jest', 'npx jest --no-coverage 2>&1'
    end
  elseif fn.filereadable(cwd .. '/pyproject.toml') == 1
      or fn.filereadable(cwd .. '/pytest.ini') == 1
      or fn.filereadable(cwd .. '/setup.py') == 1 then
    return 'pytest', 'python -m pytest -v 2>&1'
  end
  return 'unknown', nil
end

-- ── Output parsers ────────────────────────────────────────────────────────────

local PARSERS = {
  go = function(lines)
    local pass, fail, skip = {}, {}, {}
    for _, l in ipairs(lines) do
      local name = l:match('^%s*%-%-%- PASS: (%S+)')
      if name then table.insert(pass, name) end
      name = l:match('^%s*%-%-%- FAIL: (%S+)')
      if name then table.insert(fail, name) end
      name = l:match('^%s*%-%-%- SKIP: (%S+)')
      if name then table.insert(skip, name) end
    end
    return pass, fail, skip
  end,
  cargo = function(lines)
    local pass, fail, skip = {}, {}, {}
    for _, l in ipairs(lines) do
      local name, result = l:match('^test (%S+) %.%.%. (%a+)')
      if name then
        if result == 'ok'      then table.insert(pass, name)
        elseif result == 'FAILED' then table.insert(fail, name)
        elseif result == 'ignored' then table.insert(skip, name)
        end
      end
    end
    return pass, fail, skip
  end,
  pytest = function(lines)
    local pass, fail, skip = {}, {}, {}
    for _, l in ipairs(lines) do
      if l:match('PASSED') then
        local name = l:match('^(%S+) PASSED')
        if name then table.insert(pass, name) end
      elseif l:match('FAILED') then
        local name = l:match('^(%S+) FAILED')
        if name then table.insert(fail, name) end
      elseif l:match('SKIPPED') then
        local name = l:match('^(%S+) SKIPPED')
        if name then table.insert(skip, name) end
      end
    end
    return pass, fail, skip
  end,
}
-- jest / vitest default reporters: one `PASS file` / `FAIL file` line per test
-- file (jest), `✓ name` / `✕|× name` per file or test (vitest, jest --verbose).
-- Best effort only — the exit code, not this parser, decides the verdict.
local function js_parser(lines)
  local pass, fail, skip = {}, {}, {}
  local seen = {}
  local function put(list, name)
    name = vim.trim(name)
    if name ~= '' and not seen[name] then seen[name] = true; table.insert(list, name) end
  end
  for _, l in ipairs(lines) do
    local name = l:match('^%s*PASS%s+(.+)') or l:match('^%s*✓%s+(.+)')
    if name then put(pass, name) end
    name = l:match('^%s*FAIL%s+(.+)') or l:match('^%s*✕%s+(.+)') or l:match('^%s*×%s+(.+)')
    if name then put(fail, name) end
    name = l:match('^%s*○%s+(.+)') or l:match('^%s*↓%s+(.+)')
    if name then put(skip, name) end
  end
  return pass, fail, skip
end
PARSERS.jest   = js_parser
PARSERS.vitest = js_parser

local function parse(framework, output_lines)
  local parser = PARSERS[framework]
  if parser then return parser(output_lines) end
  return {}, {}, {}
end

-- ── Result panel ─────────────────────────────────────────────────────────────

local result_win   -- the last result float, replaced by the next run's

local function show_results(framework, pass, fail, skip, raw_lines, code)
  local ui = require('workspace.ui')
  local d  = ui.doc()

  local total = #pass + #fail + #skip
  -- The exit code decides. A build error, a missing runner or output this
  -- parser cannot read all exit non-zero without a single parsed failure.
  local failed = #fail > 0 or (code or 0) ~= 0

  d:blank()
  d:line({ { '  ' },
    { ui.glyph.ok .. ' ' .. #pass .. ' passed', #pass > 0 and 'CSUiOk' or 'CSUiFaint' },
    { '   ' .. ui.glyph.fail .. ' ' .. #fail .. ' failed', #fail > 0 and 'CSUiErr' or 'CSUiFaint' },
    { '   ' .. #skip .. ' skipped', #skip > 0 and 'CSUiWarn' or 'CSUiFaint' },
    { '   · ' .. total .. ' total', 'CSUiFaint' } })
  if failed and #fail == 0 then
    d:note(('exit code %d, no failing test parsed — o for the full output'):format(code), 'CSUiWarn')
  elseif total == 0 then
    d:note('no individual results parsed — o for the full output')
  end
  d:blank()

  if #fail > 0 then
    d:section('Failed', #fail)
    for _, name in ipairs(fail) do
      d:line({ { '  ' }, { ui.glyph.fail .. ' ', 'CSUiErr' }, { name } }, name)
    end
    d:blank()
  end

  if #pass > 0 then
    d:section('Passed', #pass)
    for _, name in ipairs(pass) do
      d:line({ { '  ' }, { ui.glyph.ok .. ' ', 'CSUiOk' }, { name, 'CSUiMuted' } }, name)
    end
    d:blank()
  end

  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = 'nofile'; vim.bo[buf].bufhidden = 'wipe'
  d:paint(buf, ns)

  local W = math.min(72, vim.o.columns - 4)
  local H = math.min(#d.lines, math.floor(vim.o.lines * 0.7))
  if result_win and api.nvim_win_is_valid(result_win) then pcall(api.nvim_win_close, result_win, true) end
  -- The run finishes whenever it finishes — possibly mid-keystroke — so the
  -- float opens unfocused, out of the way in the top-right corner.
  local win = ui.float(buf, {
    enter = false, title = 'Tests', icon = ui.icon.tests,
    count = framework .. ' · ' .. (failed and 'failed' or 'passed'),
    width = W, height = H, row = 1, col = math.max(0, vim.o.columns - W - 2),
    hints = { { '<C-w> w', 'focus' }, { 'o', 'full output' }, { 'q', 'close' } },
  })
  result_win = win
  vim.wo[win].number = false
  ui.panel(buf, 'Tests', framework)
  ui.selection(win, buf, function(r) return d:item(r) ~= nil end)
  ui.focus(win, d:first_item())

  local o = { buffer = buf, nowait = true, silent = true }
  local close = function() pcall(api.nvim_win_close, win, true) end
  vim.keymap.set('n', 'q',     close, o)
  vim.keymap.set('n', '<Esc>', close, o)
  vim.keymap.set('n', 'o', function()
    close()
    local rbuf = api.nvim_create_buf(false, true)
    vim.bo[rbuf].buftype = 'nofile'; vim.bo[rbuf].bufhidden = 'wipe'
    vim.bo[rbuf].filetype = 'text'; vim.bo[rbuf].modifiable = true
    api.nvim_buf_set_lines(rbuf, 0, -1, false, raw_lines)
    vim.bo[rbuf].modifiable = false
    vim.cmd 'botright split'
    api.nvim_set_current_buf(rbuf)
    api.nvim_win_set_height(0, math.floor(vim.o.lines * 0.35))
    vim.keymap.set('n', 'q', function() vim.cmd 'bd' end, { buffer = rbuf, silent = true })
  end, o)
end

-- ── Runner ────────────────────────────────────────────────────────────────────

function M.run()
  local framework, cmd = detect_framework()
  if not cmd then
    vim.notify('Unknown test framework (no go.mod, Cargo.toml, package.json, pyproject.toml)', vim.log.levels.WARN)
    return
  end

  if M._running then
    vim.notify('Tests are already running', vim.log.levels.WARN)
    return
  end
  vim.notify('Running ' .. framework .. ' tests…', vim.log.levels.INFO)

  local output = {}
  M._running = true
  local ok, job = pcall(vim.fn.jobstart, cmd, {
    cwd = require('workspace.repos').active_cwd(),
    stdout_buffered = true,
    stderr_buffered = true,
    on_stdout = function(_, data) if data then vim.list_extend(output, data) end end,
    on_stderr = function(_, data) if data then vim.list_extend(output, data) end end,
    on_exit = function(_, code)
      vim.schedule(function()
        M._running = false
        local pass, fail, skip = parse(framework, output)
        show_results(framework, pass, fail, skip, output, code)
        if code ~= 0 and #fail == 0 then
          vim.notify('Tests exited with code ' .. code, vim.log.levels.WARN)
        end
      end)
    end,
  })
  -- A failed launch never reaches on_exit.
  if not ok or job <= 0 then
    M._running = false
    vim.notify('Could not start: ' .. cmd, vim.log.levels.ERROR)
  end
end

M._parsers = PARSERS   -- test seam

function M.setup()
  vim.keymap.set('n', '<leader>ru', M.run, { desc = 'Test: run + show results' })
end

return M
