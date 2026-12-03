-- nvim_lsp completion source: request bookkeeping against a fake client.
local assert = require 'luassert'
local source = require('workspace.sources.nvim_lsp')._source

local function fake_client()
  local c = { name = 'orbit', sent = {}, cancelled = {} }
  function c:request(method, params, handler)
    local id = #self.sent + 1
    self.sent[id] = { method = method, params = params, handler = handler }
    return true, id
  end
  function c:cancel_request(id) self.cancelled[#self.cancelled + 1] = id end
  function c:is_stopped() return false end
  return c
end

describe('nvim_lsp source _request', function()
  it('hands the server response to the callback', function()
    local client = fake_client()
    local src, got = source.new(client), nil
    src:_request('textDocument/completion', {}, function(_, res) got = res end)
    client.sent[1].handler(nil, { items = { { label = 'vega' } } })
    assert.is_table(got)
    assert.equals('vega', got.items[1].label)
    assert.is_nil(src.request_ids['textDocument/completion'])
  end)

  it('cancels the previous request and ignores its late response', function()
    local client = fake_client()
    local src, calls = source.new(client), {}
    src:_request('textDocument/completion', { n = 1 }, function(_, res) calls[#calls + 1] = res end)
    src:_request('textDocument/completion', { n = 2 }, function(_, res) calls[#calls + 1] = res end)
    assert.same({ 1 }, client.cancelled)
    client.sent[1].handler(nil, 'stale')
    assert.equals(0, #calls)
    client.sent[2].handler(nil, 'fresh')
    assert.same({ 'fresh' }, calls)
  end)

  it('retries when the server reports ContentModified', function()
    local client = fake_client()
    local src, got = source.new(client), nil
    src:_request('textDocument/completion', {}, function(_, res) got = res end)
    client.sent[1].handler({ code = -32801 }, nil)
    assert.equals(2, #client.sent)
    assert.is_nil(got)
    client.sent[2].handler(nil, 'ok')
    assert.equals('ok', got)
  end)
end)
