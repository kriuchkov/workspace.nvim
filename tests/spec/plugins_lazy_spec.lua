-- Tests for the deferred-loading helpers used by the plugin setup files.
local assert = require 'luassert'
local lazy   = require 'workspace.plugins.lazy'

-- A throwaway "plugin": a directory with lua/ modules that is not on
-- 'runtimepath' until a test puts it there.
local function make_plugin(modules)
  local dir = vim.fn.tempname()
  for path, body in pairs(modules) do
    local file = dir .. '/lua/' .. path
    vim.fn.mkdir(vim.fn.fnamemodify(file, ':h'), 'p')
    vim.fn.writefile(vim.split(body, '\n'), file)
  end
  return dir
end

describe('on_require', function()
  it('configures a module on its first require, once', function()
    vim.opt.runtimepath:append(make_plugin {
      ['cs_lazy_orbit.lua'] = 'return { name = "orbit" }',
    })
    local calls, seen_inside = 0, nil
    lazy.on_require('cs_lazy_orbit', function(mod)
      calls = calls + 1
      mod.configured = true
      seen_inside = require 'cs_lazy_orbit'   -- a nested require must not loop
    end)

    assert.is_nil(package.loaded['cs_lazy_orbit'])
    local mod = require 'cs_lazy_orbit'
    assert.is_true(mod.configured)
    assert.are.equal('orbit', mod.name)
    assert.are.equal(mod, seen_inside)
    assert.are.equal(mod, require 'cs_lazy_orbit')
    assert.are.equal(1, calls)
  end)

  it('configures two modules that depend on each other, in either order', function()
    vim.opt.runtimepath:append(make_plugin {
      ['cs_lazy_vega.lua'] = 'return { name = "vega" }',
      -- like a UI plugin that requires its engine while loading
      ['cs_lazy_lyra.lua'] = 'local vega = require "cs_lazy_vega"; return { engine = vega }',
    })
    local order = {}
    lazy.on_require('cs_lazy_vega', function()
      order[#order + 1] = 'vega'
      pcall(require, 'cs_lazy_lyra')   -- the engine's setup pulls the UI in
    end)
    lazy.on_require('cs_lazy_lyra', function() order[#order + 1] = 'lyra' end)

    local lyra = require 'cs_lazy_lyra'   -- UI first
    assert.are.equal('vega', lyra.engine.name)
    assert.are.same({ 'vega', 'lyra' }, order)
  end)
end)

describe('on_module', function()
  it('loads a plugin that is off runtimepath when one of its modules is required', function()
    local dir = make_plugin {
      ['cs_lazy_nova/init.lua'] = 'return { name = "nova" }',
      ['cs_lazy_nova/sub.lua']  = 'return { name = "nova.sub" }',
    }
    local loads = 0
    lazy.on_module({ 'cs_lazy_nova' }, function()
      loads = loads + 1
      vim.opt.runtimepath:append(dir)
      require('cs_lazy_nova').configured = true   -- setup requires the module itself
    end)

    local sub = require 'cs_lazy_nova.sub'
    assert.are.equal('nova.sub', sub.name)
    local nova = require 'cs_lazy_nova'
    assert.are.equal('nova', nova.name)
    assert.is_true(nova.configured)
    assert.are.equal(1, loads)
  end)

  it('returns the module itself when the loader already required it', function()
    local dir = make_plugin { ['cs_lazy_nebula.lua'] = 'return { name = "nebula" }' }
    lazy.on_module({ 'cs_lazy_nebula' }, function()
      vim.opt.runtimepath:append(dir)
      require 'cs_lazy_nebula'
    end)
    local mod = require 'cs_lazy_nebula'
    assert.are.equal('table', type(mod))
    assert.are.equal('nebula', mod.name)
  end)

  it('leaves unknown modules to fail as usual', function()
    assert.is_false(pcall(require, 'cs_lazy_no_such_module'))
  end)
end)

describe('stub_commands', function()
  it('loads on first use and runs the command as typed', function()
    local loads, got = 0, nil
    lazy.stub_commands({ 'CsLazyAurora', 'CsLazyAuroraLog' }, function()
      loads = loads + 1
      vim.api.nvim_create_user_command('CsLazyAurora', function(o)
        got = { args = o.args, bang = o.bang, line1 = o.line1, line2 = o.line2 }
      end, { nargs = '*', bang = true, range = true })
      vim.api.nvim_create_user_command('CsLazyAuroraLog', function() end, {})
    end)
    assert.are.equal(2, vim.fn.exists ':CsLazyAurora')

    vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'a', 'b', 'c' })
    vim.cmd '2,3CsLazyAurora! one two'
    assert.are.same({ args = 'one two', bang = true, line1 = 2, line2 = 3 }, got)
    vim.cmd 'CsLazyAurora again'
    vim.cmd 'CsLazyAuroraLog'
    assert.are.equal(1, loads)
    assert.are.equal('again', got.args)
  end)

  it('completes arguments through the real command', function()
    lazy.stub_commands({ 'CsLazyOrbit' }, function()
      vim.api.nvim_create_user_command('CsLazyOrbit', function() end, {
        nargs = 1, complete = function() return { 'update', 'upgrade' } end,
      })
    end)
    assert.are.same({ 'update', 'upgrade' }, vim.fn.getcompletion('CsLazyOrbit u', 'cmdline'))
  end)

  it('fails like an unknown command when loading does not define it', function()
    lazy.stub_commands({ 'CsLazyMissing' }, function() end)
    assert.is_false(pcall(vim.cmd, 'CsLazyMissing'))
    assert.are.equal(0, vim.fn.exists ':CsLazyMissing')
  end)
end)

describe('after_startup', function()
  it('runs queued work in order, one per tick, and survives a failing step', function()
    local ran, notified = {}, 0
    local notify = vim.notify
    vim.notify = function() notified = notified + 1 end
    lazy.after_startup(function() ran[#ran + 1] = 1 end)
    lazy.after_startup(function() error 'boom' end)
    lazy.after_startup(function()
      ran[#ran + 1] = 3
      lazy.after_startup(function() ran[#ran + 1] = 4 end)   -- queued while draining
    end)
    assert.are.same({}, ran)   -- nothing runs synchronously

    -- Specs run before VimEnter; fire it the way startup would.
    vim.api.nvim_exec_autocmds('VimEnter', {})
    vim.wait(1000, function() return #ran == 3 and notified == 1 end, 5)
    vim.notify = notify
    assert.are.same({ 1, 3, 4 }, ran)
    assert.are.equal(1, notified)   -- the failing step is reported, not swallowed
  end)
end)
