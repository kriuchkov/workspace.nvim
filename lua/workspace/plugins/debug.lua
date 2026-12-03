local map  = vim.keymap.set
local lazy = require 'workspace.plugins.lazy'

-- One failed clone (offline first run, a moved repo) must not abort the rest of
-- startup: vim.pack.add raises for the whole call.
local function pack_add(specs)
  local ok, err = pcall(vim.pack.add, specs)
  if not ok then
    vim.notify('workspace: plugin install failed\n' .. tostring(err), vim.log.levels.WARN)
  end
end

-- ── nvim-dap ──────────────────────────────────────────────────────────────────
-- The debug stack stays on 'runtimepath' (so its own Dap* commands exist from
-- the start) but nothing below is loaded or configured until the first
-- require('dap') / require('dapui') — whichever key, command or palette entry
-- gets there first.

pack_add {
  'https://github.com/mfussenegger/nvim-dap',
  'https://github.com/nvim-neotest/nvim-nio',   -- dap-ui dependency
  'https://github.com/rcarriga/nvim-dap-ui',
}

if not lazy.has 'lua/dap.lua' then return end

-- dap-ui
lazy.on_require('dapui', function(dapui)
  dapui.setup {
    icons = { expanded = '▾', collapsed = '▸', current_frame = '▸' },
    layouts = {
      {
        elements = {
          { id = 'scopes',      size = 0.40 },
          { id = 'breakpoints', size = 0.15 },
          { id = 'stacks',      size = 0.25 },
          { id = 'watches',     size = 0.20 },
        },
        size = 40, position = 'left',
      },
      {
        elements = {
          { id = 'repl',    size = 0.5 },
          { id = 'console', size = 0.5 },
        },
        size = 12, position = 'bottom',
      },
    },
  }
  local dap = require 'dap'
  dap.listeners.after.event_initialized['dapui_config'] = function() dapui.open() end
  dap.listeners.before.event_terminated['dapui_config'] = function() dapui.close() end
  dap.listeners.before.event_exited['dapui_config']     = function() dapui.close() end
end)

lazy.on_require('dap', function(dap)
  -- Inline virtual text
  require('workspace.dap.virtual_text').setup {
    enabled       = true,
    commented     = false,
    virt_text_pos = 'eol',
    all_frames    = false,
    -- Values shown while the program runs are stale and read as current.
    clear_on_continue = true,
    highlight_changed_variables = true,
  }

  -- ── Adapter configs ─────────────────────────────────────────────────────────

  -- Go
  require('workspace.dap.go').setup()

  -- Rust: codelldb via mason
  local codelldb_bin = vim.fn.stdpath 'data' .. '/mason/packages/codelldb/extension/adapter/codelldb'
  dap.adapters.codelldb = {
    type = 'server', port = '${port}',
    executable = { command = codelldb_bin, args = { '--port', '${port}' } },
  }
  dap.configurations.rust = {
    {
      type    = 'codelldb',
      request = 'launch',
      name    = 'Debug binary',
      program = function()
        return vim.fn.input('Binary path: ', vim.fn.getcwd() .. '/target/debug/', 'file')
      end,
      cwd          = '${workspaceFolder}',
      stopOnEntry  = false,
    },
  }

  -- Breakpoint sign styling
  vim.fn.sign_define('DapBreakpoint',          { text = '●', texthl = 'DiagnosticError' })
  vim.fn.sign_define('DapBreakpointCondition', { text = '◆', texthl = 'DiagnosticWarn' })
  vim.fn.sign_define('DapBreakpointRejected',  { text = '○', texthl = 'DiagnosticHint' })
  vim.fn.sign_define('DapStopped',             { text = '▸', texthl = 'DiagnosticOk', linehl = 'CursorLine' })
  vim.fn.sign_define('DapLogPoint',            { text = '◉', texthl = 'DiagnosticInfo' })

  -- A debug session opens the UI through the listeners dap-ui's own setup
  -- registers, so it has to be configured too. When dap is being pulled in by
  -- dap-ui itself this require is a no-op and that setup follows on its own.
  pcall(require, 'dapui')
end)

-- Auto-install DAP adapters. Only when one is actually missing: asking the
-- registry costs a load of Mason and, once its cache is stale, a network round
-- trip — nothing to pay for on every start.
do
  local packages = vim.fn.stdpath 'data' .. '/mason/packages/'
  local missing = vim.tbl_filter(function(name)
    return not vim.uv.fs_stat(packages .. name)
  end, { 'delve', 'codelldb' })
  if #missing > 0 then
    -- Queued after plugins.lsp's Mason setup, which this relies on.
    lazy.after_startup(function()
      local ok_mr, mr = pcall(require, 'mason-registry')
      if not ok_mr then return end
      mr.refresh(function()
        for _, name in ipairs(missing) do
          local ok_pkg, pkg = pcall(mr.get_package, name)
          if ok_pkg and not pkg:is_installed() then
            vim.notify('DAP: installing ' .. name .. '…', vim.log.levels.INFO)
            pkg:install()
          end
        end
      end)
    end)
  end
end

-- ── Keymaps ───────────────────────────────────────────────────────────────────
-- F-keys match VS Code defaults; <leader>d prefix for discoverability.

local function dap(method)
  return function() require('dap')[method]() end
end

-- dap first: its setup is what configures dap-ui.
local function dapui()
  require 'dap'
  local ok_ui, ui = pcall(require, 'dapui')
  return ok_ui and ui or nil
end

map('n', '<F5>',        dap 'continue',          { desc = 'Debug: continue',        silent = true })
map('n', '<F10>',       dap 'step_over',         { desc = 'Debug: step over',       silent = true })
map('n', '<F11>',       dap 'step_into',         { desc = 'Debug: step into',       silent = true })
map('n', '<F12>',       dap 'step_out',          { desc = 'Debug: step out',        silent = true })
map('n', '<leader>dc',  dap 'continue',          { desc = 'Debug: continue',        silent = true })
map('n', '<leader>do',  dap 'step_over',         { desc = 'Debug: step over',       silent = true })
map('n', '<leader>di',  dap 'step_into',         { desc = 'Debug: step into',       silent = true })
map('n', '<leader>dO',  dap 'step_out',          { desc = 'Debug: step out',        silent = true })
map('n', '<leader>db',  dap 'toggle_breakpoint', { desc = 'Debug: breakpoint',      silent = true })
map('n', '<leader>dB',  function()
  require('dap').set_breakpoint(vim.fn.input 'Condition: ')
end,                                              { desc = 'Debug: cond breakpoint', silent = true })
map('n', '<leader>dl',  dap 'run_last',          { desc = 'Debug: run last',        silent = true })
map('n', '<leader>dr',  function() require('dap').repl.open() end,
                                                  { desc = 'Debug: REPL',            silent = true })
map('n', '<leader>dq',  dap 'terminate',         { desc = 'Debug: terminate',       silent = true })
map('n', '<leader>dx',  dap 'clear_breakpoints', { desc = 'Debug: clear all bp',    silent = true })
map('n', '<leader>du',  function()
  local ui = dapui()
  if ui then ui.toggle() end
end,                                              { desc = 'Debug: toggle UI',       silent = true })
map({ 'n', 'v' }, '<leader>de', function()
  local ui = dapui()
  if ui then ui.eval() end
end,                                              { desc = 'Debug: eval expr',       silent = true })

-- ── neotest ───────────────────────────────────────────────────────────────────
-- Same scheme: set up on the first require('neotest').

pack_add {
  'https://github.com/nvim-neotest/neotest',
}

if lazy.has 'lua/neotest/init.lua' then
  lazy.on_require('neotest', function(neotest)
    local adapters = {
      require('workspace.neotest_go') { experimental = { test_table = true } },
    }

    neotest.setup {
      adapters = adapters,
      output   = { open_on_run = false },
      status   = { virtual_text = true, signs = true },
      icons    = {
        passed   = '✓',
        running  = '◌',
        failed   = '✗',
        skipped  = '○',
        unknown  = '?',
        running_animated = { '◐', '◓', '◑', '◒' },
      },
      summary = { open = 'botright vsplit | vertical resize 40' },
      quickfix = { open = false },
    }
  end)

  local function nt() return require 'neotest' end

  map('n', '<leader>rr', function() nt().run.run() end,
    { desc = 'Test: run nearest',   silent = true })
  map('n', '<leader>rR', function() nt().run.run(vim.fn.expand '%') end,
    { desc = 'Test: run file',      silent = true })
  map('n', '<leader>rs', function() nt().summary.toggle() end,
    { desc = 'Test: summary panel', silent = true })
  map('n', '<leader>ro', function() nt().output.open { enter = true } end,
    { desc = 'Test: output',        silent = true })
  map('n', '<leader>rp', function() nt().output_panel.toggle() end,
    { desc = 'Test: output panel',  silent = true })
  map('n', '<leader>rd', function() nt().run.run { strategy = 'dap' } end,
    { desc = 'Test: debug nearest', silent = true })
  map('n', ']r', function() nt().jump.next { status = 'failed' } end,
    { desc = 'Next failed test',    silent = true })
  map('n', '[r', function() nt().jump.prev { status = 'failed' } end,
    { desc = 'Prev failed test',    silent = true })
end
