local map = vim.keymap.set
local lazy = require 'workspace.plugins.lazy'

-- One failed clone (offline first run, a moved repo) must not abort the rest of
-- startup: vim.pack.add raises for the whole call.
local function pack_add(specs, opts)
  local ok, err = pcall(vim.pack.add, specs, opts)
  if not ok then
    vim.notify('workspace: plugin install failed\n' .. tostring(err), vim.log.levels.WARN)
  end
end

-- Readable hover/signature popups: rounded border + capped width so long doc
-- lines wrap at ~90 cols instead of stretching across the whole editor.
local FLOAT = { border = 'rounded', max_width = 90, max_height = 25, wrap = true }
local function hover()     vim.lsp.buf.hover(FLOAT) end
local function signature() vim.lsp.buf.signature_help(FLOAT) end

-- Match border for diagnostic float popups too.
pcall(vim.diagnostic.config, { float = { border = 'rounded', max_width = 90 } })

-- ── LSP servers ───────────────────────────────────────────────────────────────

pack_add {
  'https://github.com/neovim/nvim-lspconfig',
  'https://github.com/williamboman/mason.nvim',
  'https://github.com/williamboman/mason-lspconfig.nvim',
}

-- Neovim-aware lua_ls: knows the `vim` global and runtime API, otherwise every
-- config file drowns in "Undefined global `vim`" warnings. mason-lspconfig v2
-- auto-enables servers via vim.lsp.enable(), which merges this vim.lsp.config
-- override (its v1 `handlers` table is gone and would be silently ignored).
vim.lsp.config('lua_ls', {
  settings = {
    Lua = {
      runtime     = { version = 'LuaJIT' },
      diagnostics = { globals = { 'vim' } },
      workspace   = {
        library         = { vim.env.VIMRUNTIME, '${3rd}/luv/library' },
        checkThirdParty = false,
      },
      telemetry = { enable = false },
    },
  },
})

-- ── Mason ─────────────────────────────────────────────────────────────────────
-- Loading Mason and letting mason-lspconfig enable the installed servers reads
-- the whole package registry — the most expensive step in this file — and goes
-- to the network once the registry cache is a day old. So the servers this
-- config wants are enabled directly (a stat per package), which is all the
-- first buffer needs, and the real Mason setup follows once startup is over.

-- { lspconfig name, Mason package }
local SERVERS = {
  { 'lua_ls',  'lua-language-server' },
  { 'gopls',   'gopls' },
  { 'ts_ls',   'typescript-language-server' },
  { 'pyright', 'pyright' },
  { 'vimls',   'vim-language-server' },
}

if lazy.has 'lua/mason-lspconfig/init.lua' then
  local root = vim.fn.stdpath 'data' .. '/mason'

  -- What mason.setup() does to the environment; the servers must be found on
  -- PATH by the time the first buffer starts a client.
  vim.env.MASON = root
  vim.env.PATH  = root .. '/bin' .. (vim.fn.has 'win32' == 1 and ';' or ':') .. vim.env.PATH

  local wanted, all_installed = {}, true
  for _, s in ipairs(SERVERS) do
    wanted[#wanted + 1] = s[1]
    if vim.uv.fs_stat(root .. '/packages/' .. s[2]) then
      vim.lsp.enable(s[1])
    else
      all_installed = false
    end
  end

  local loaded = false
  local function load_mason()
    if loaded then return end
    loaded = true
    pcall(function() require('mason').setup { PATH = 'skip' } end)   -- PATH is set above
    pcall(function()
      -- mason-lspconfig refreshes the registry on setup. With every wanted
      -- server installed there is nothing to look up, so don't go to the
      -- network for it; :Mason and :MasonInstall refresh on their own.
      local cache = require('mason.settings').current.registry_cache
      local refresh = cache.refresh
      if all_installed then cache.refresh = false end
      -- Installs what is missing and enables every other server installed
      -- through Mason; those attach to the buffers that are already open.
      require('mason-lspconfig').setup { ensure_installed = wanted }
      cache.refresh = refresh
    end)
  end

  lazy.stub_commands({
    'Mason', 'MasonInstall', 'MasonUninstall', 'MasonUninstallAll', 'MasonUpdate', 'MasonLog',
    'LspInstall', 'LspUninstall',
  }, load_mason)
  lazy.after_startup(load_mason)
end

-- ── navic: breadcrumb in winbar ───────────────────────────────────────────────

require('workspace.navic').setup {
  lsp       = { auto_attach = false },
  highlight = true,
  depth_limit = 5,
}

-- ── Goto fallbacks (global) ──────────────────────────────────────────────────
-- Buffer-local gd/gD (set on LspAttach below) take precedence in LSP buffers.
-- Everywhere else (Claude terminals, plain buffers) these fire instead of the
-- built-in gd/gD, whose whole-word search spams "E486: Pattern not found".
local function goto_or_notify(lsp_fn, what)
  return function()
    if next(vim.lsp.get_clients { bufnr = 0 }) then
      lsp_fn()
    else
      vim.notify('No LSP here — ' .. what .. ' unavailable', vim.log.levels.WARN)
    end
  end
end
-- Wrapped so that vim.lsp.buf is only loaded when a key is used.
map('n', 'gd', goto_or_notify(function() vim.lsp.buf.definition() end,  'definition'),
  { silent = true, desc = 'LSP: definition (or notify)' })
map('n', 'gD', goto_or_notify(function() vim.lsp.buf.declaration() end, 'declaration'),
  { silent = true, desc = 'LSP: declaration (or notify)' })

-- ── LSP keymaps + per-buffer features ────────────────────────────────────────
-- Applied once when an LSP client attaches to a buffer.

vim.api.nvim_create_autocmd('LspAttach', {
  callback = function(ev)
    local o = { buffer = ev.buf, silent = true }
    local b = function(desc) return vim.tbl_extend('force', o, { desc = desc }) end

    -- Goto
    map('n', 'gd', vim.lsp.buf.definition,     b 'LSP: definition')
    map('n', 'gD', vim.lsp.buf.declaration,    b 'LSP: declaration')
    map('n', 'gi', vim.lsp.buf.implementation, b 'LSP: implementation')
    map('n', 'gr', vim.lsp.buf.references,     b 'LSP: references')
    map('n', '<leader>lr', require('workspace.lsp_reflens').open_references, b 'LSP: usages')
    map('n', 'K',  hover,     b 'LSP: hover docs')
    map('i', '<C-k>', signature, b 'LSP: signature help')

    -- Actions
    map('n', '<leader>ln', vim.lsp.buf.rename,    b 'LSP: rename')
    map({ 'n', 'v' }, '<leader>la', vim.lsp.buf.code_action, b 'LSP: code action')
    map('n', '<leader>lf', function() vim.lsp.buf.format { async = true } end, b 'LSP: format')
    map('n', '<leader>ls', signature,  b 'LSP: signature')
    map('n', '<leader>lt', vim.lsp.buf.type_definition, b 'LSP: type definition')
    map('n', '<leader>lw', function()
      vim.lsp.buf.workspace_symbol(vim.fn.input 'Symbol: ')
    end, b 'LSP: workspace symbol')
    map('n', '<leader>li', function()
      if vim.lsp.inlay_hint then
        local enabled = vim.lsp.inlay_hint.is_enabled {}
        vim.lsp.inlay_hint.enable(not enabled)
        vim.notify('Inlay hints ' .. (enabled and 'off' or 'on'), vim.log.levels.INFO)
      end
    end, b 'LSP: toggle inlay hints')

    local client = vim.lsp.get_client_by_id(ev.data and ev.data.client_id)

    -- Inlay hints
    if vim.lsp.inlay_hint then
      vim.lsp.inlay_hint.enable(true, { bufnr = ev.buf })
    end

    -- navic breadcrumb
    if client and client.server_capabilities.documentSymbolProvider then
      require('workspace.navic').attach(client, ev.buf)
    end

    -- Document highlight (LSP-aware, not just text match) — skip on huge files
    if client and client.server_capabilities.documentHighlightProvider
      and vim.api.nvim_buf_line_count(ev.buf) <= 6000 then
      local grp = vim.api.nvim_create_augroup('cs_lsp_hi_' .. ev.buf, { clear = true })
      vim.api.nvim_create_autocmd({ 'CursorHold', 'CursorHoldI' }, {
        buffer = ev.buf, group = grp, callback = vim.lsp.buf.document_highlight,
      })
      vim.api.nvim_create_autocmd({ 'CursorMoved', 'CursorMovedI' }, {
        buffer = ev.buf, group = grp, callback = vim.lsp.buf.clear_references,
      })
    end
  end,
})

-- Reference lens: «N usages» virtual text above symbol
require('workspace.lsp_reflens').setup()

-- ── Completion ────────────────────────────────────────────────────────────────
-- nvim-cmp, LuaSnip and autopairs only matter once text is being typed, and
-- LuaSnip's plugin/ file alone pulls in its snippet loaders for the first
-- buffer. They are installed as before but stay off 'runtimepath' until the
-- first InsertEnter (or the first require / command of theirs).
-- LSP clients are not affected by when this loads: no completion capabilities
-- are overridden here, so a client started before cmp and one started after
-- advertise the same (Neovim default) capabilities.

local off_rtp = { load = function() end }

pack_add({
  'https://github.com/hrsh7th/nvim-cmp',
  'https://github.com/L3MON4D3/LuaSnip',
}, off_rtp)

-- ── Autopairs ─────────────────────────────────────────────────────────────────

pack_add({ 'https://github.com/windwp/nvim-autopairs' }, off_rtp)

local completion_loaded = false
local function load_completion()
  if completion_loaded then return end
  completion_loaded = true
  lazy.packadd { 'LuaSnip', 'nvim-cmp', 'nvim-autopairs' }

  pcall(function()
    local cmp = require 'cmp'

    require('workspace.sources.nvim_lsp').setup()
    cmp.register_source('buffer', require('workspace.sources.buffer').new())
    cmp.register_source('path',   require('workspace.sources.path').new())

    local cs_luasnip = require 'workspace.sources.luasnip'
    cmp.register_source('luasnip', cs_luasnip.new())
    local grp = vim.api.nvim_create_augroup('cs_cmp_luasnip', {})
    vim.api.nvim_create_autocmd('User', {
      pattern = 'LuasnipCleanup',       group = grp,
      callback = function() cs_luasnip.clear_cache() end,
    })
    vim.api.nvim_create_autocmd('User', {
      pattern = 'LuasnipSnippetsAdded', group = grp,
      callback = function() cs_luasnip.refresh() end,
    })

    cmp.setup {
      snippet = { expand = function(args) require('luasnip').lsp_expand(args.body) end },
      mapping = cmp.mapping.preset.insert {
        ['<C-Space>'] = cmp.mapping.complete(),
        ['<CR>']      = cmp.mapping.confirm { select = true },
        ['<Tab>']     = cmp.mapping.select_next_item(),
        ['<S-Tab>']   = cmp.mapping.select_prev_item(),
        ['<C-e>']     = cmp.mapping.abort(),
        ['<C-d>']     = cmp.mapping.scroll_docs(4),
        ['<C-u>']     = cmp.mapping.scroll_docs(-4),
      },
      sources = cmp.config.sources {
        { name = 'nvim_lsp' },
        { name = 'luasnip' },
        { name = 'buffer' },
        { name = 'path' },
      },
      formatting = {
        format = require('workspace.sources.format').cmp_format {
          mode = 'symbol_text', maxwidth = 40, ellipsis_char = '…',
        },
      },
      window = {
        completion    = cmp.config.window.bordered(),
        documentation = cmp.config.window.bordered(),
      },
      performance = { debounce = 120 },
    }
  end)

  pcall(function() require('nvim-autopairs').setup() end)
end

lazy.on_module({ 'cmp', 'luasnip', 'nvim-autopairs' }, load_completion)
lazy.stub_commands({ 'CmpStatus', 'LuaSnipListAvailable', 'LuaSnipUnlinkCurrent' }, load_completion)

vim.api.nvim_create_autocmd('InsertEnter', {
  once = true,
  callback = function()
    if completion_loaded then return end   -- its own InsertEnter handlers exist already
    load_completion()
    -- Autocmds created while an event is being handled do not run for that
    -- event, so replay this InsertEnter for the handlers that were just set up:
    -- cmp's (keymaps, first completion) and the per-client LSP source.
    pcall(function() require('cmp.utils.autocmd').emit 'InsertEnter' end)
    pcall(vim.api.nvim_exec_autocmds, 'InsertEnter', { group = 'cs_cmp_nvim_lsp' })
  end,
})
