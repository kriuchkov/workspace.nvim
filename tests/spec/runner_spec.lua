-- Tests for the headless stream-json runner: line framing + event parsing.
local assert = require 'luassert'
local runner = require 'workspace.claude.runner'

describe('line_splitter', function()
  -- jobstart pre-splits stdout on '\n' into list elements: "a\nb\n" -> {'a','b',''}.
  -- The final element is the incomplete tail, continued by the next chunk's first.
  it('emits only complete lines, holding the partial tail', function()
    local got = {}
    local feed = runner.line_splitter(function(l) got[#got + 1] = l end)
    feed { '{"a":1}', '{"b":2}', '{"c":' }
    assert.are.same({ '{"a":1}', '{"b":2}' }, got)
    feed { '3}', '' }
    assert.are.same({ '{"a":1}', '{"b":2}', '{"c":3}' }, got)
  end)

  it('joins a line split across chunk boundaries', function()
    local got = {}
    local feed = runner.line_splitter(function(l) got[#got + 1] = l end)
    feed { 'hel' }
    feed { 'lo', '' }
    assert.are.same({ 'hello' }, got)
  end)

  it('skips empty lines', function()
    local got = {}
    local feed = runner.line_splitter(function(l) got[#got + 1] = l end)
    feed { 'x', '', 'y', '' }
    assert.are.same({ 'x', 'y' }, got)
  end)

  it('flushes a final line that never got its newline, once', function()
    local got = {}
    local feed, flush = runner.line_splitter(function(l) got[#got + 1] = l end)
    feed { 'a', 'tail' }
    assert.are.same({ 'a' }, got)
    flush()
    flush()
    assert.are.same({ 'a', 'tail' }, got)
  end)
end)

describe('parse_event', function()
  it('returns nothing for undecodable input', function()
    assert.are.same({}, runner.parse_event('not json'))
  end)

  it('parses the init event', function()
    local out = runner.parse_event(
      '{"type":"system","subtype":"init","session_id":"abc","model":"claude-opus-4-8"}')
    assert.are.equal(1, #out)
    assert.are.equal('init', out[1].kind)
    assert.are.equal('abc', out[1].session_id)
    assert.are.equal('claude-opus-4-8', out[1].model)
  end)

  it('parses assistant text blocks', function()
    local out = runner.parse_event(
      '{"type":"assistant","message":{"content":[{"type":"text","text":"Hi"}]}}')
    assert.are.equal(1, #out)
    assert.are.equal('text', out[1].kind)
    assert.are.equal('Hi', out[1].text)
  end)

  it('skips empty text blocks but keeps tool_use', function()
    local out = runner.parse_event(
      '{"type":"assistant","message":{"content":[' ..
      '{"type":"text","text":""},' ..
      '{"type":"tool_use","name":"Bash","input":{"command":"ls"}}]}}')
    assert.are.equal(1, #out)
    assert.are.equal('tool', out[1].kind)
    assert.are.equal('Bash', out[1].name)
  end)

  it('parses a successful result', function()
    local out = runner.parse_event(
      '{"type":"result","subtype":"success","is_error":false,"result":"done",' ..
      '"duration_ms":1500,"num_turns":2,"total_cost_usd":0.01,"session_id":"abc"}')
    assert.are.equal(1, #out)
    local r = out[1]
    assert.are.equal('result', r.kind)
    assert.are.equal('done', r.text)
    assert.is_false(r.is_error)
    assert.are.equal(1500, r.duration_ms)
    assert.are.equal(2, r.num_turns)
    assert.are.same({}, r.denials)
  end)

  it('treats JSON null fields as absent', function()
    local r = runner.parse_event(
      '{"type":"result","subtype":"success","result":null,"total_cost_usd":null,' ..
      '"num_turns":null,"permission_denials":null}')[1]
    assert.is_nil(r.text)
    assert.is_nil(r.cost)
    assert.is_nil(r.num_turns)
    assert.are.same({}, r.denials)
  end)

  it('flags a non-success result as an error', function()
    local r = runner.parse_event(
      '{"type":"result","subtype":"error_max_turns","is_error":true}')[1]
    assert.is_true(r.is_error)
  end)

  it('collects permission denials', function()
    local r = runner.parse_event(
      '{"type":"result","subtype":"success","permission_denials":' ..
      '[{"tool_name":"Edit"},{"tool_name":"Bash"}]}')[1]
    assert.are.same({ 'Edit', 'Bash' }, r.denials)
  end)

  it('ignores unrelated event types', function()
    assert.are.same({}, runner.parse_event('{"type":"rate_limit_event"}'))
  end)

  it('parses a partial text delta into a delta event', function()
    local out = runner.parse_event(
      '{"type":"stream_event","event":{"type":"content_block_delta",' ..
      '"index":0,"delta":{"type":"text_delta","text":"Hi"}}}')
    assert.are.same({ { kind = 'delta', text = 'Hi' } }, out)
  end)

  it('ignores non-text stream events', function()
    assert.are.same({}, runner.parse_event(
      '{"type":"stream_event","event":{"type":"message_start"}}'))
    assert.are.same({}, runner.parse_event(
      '{"type":"stream_event","event":{"type":"content_block_delta",' ..
      '"delta":{"type":"thinking_delta","thinking":"x"}}}'))
  end)
end)

-- End-to-end against a stand-in `claude` on PATH (never the real CLI): a shell
-- script whose behaviour is picked by $FAKE_MODE.
describe('run', function()
  local FAKE = [[#!/bin/sh
case "$FAKE_MODE" in
  echo)
    n=$(wc -c | tr -d ' ')
    printf '{"type":"result","subtype":"success","result":"argc=%s bytes=%s","num_turns":1}\n' "$#" "$n" ;;
  noresult)
    cat >/dev/null
    echo '{"type":"system","subtype":"init","session_id":"s","model":"m"}' ;;
  unterminated)
    cat >/dev/null
    printf '{"type":"result","subtype":"success","result":"tail","num_turns":1}' ;;
  fail)
    cat >/dev/null
    echo 'boom' >&2
    exit 3 ;;
  hang)
    echo '{"type":"system","subtype":"init","session_id":"s","model":"m"}'
    sleep 30 ;;
esac
]]

  local dir, saved_path

  before_each(function()
    dir = vim.fn.tempname()
    vim.fn.mkdir(dir, 'p')
    vim.fn.writefile(vim.split(FAKE, '\n'), dir .. '/claude')
    vim.fn.setfperm(dir .. '/claude', 'rwxr-xr-x')
    saved_path = vim.env.PATH
    vim.env.PATH = dir .. ':/usr/bin:/bin'
  end)

  after_each(function()
    runner.cancel_all()
    vim.env.PATH = saved_path
    vim.env.FAKE_MODE = nil
    vim.fn.delete(dir, 'rf')
  end)

  -- Run to completion and return every terminal callback that fired.
  local function finish(mode, opts)
    vim.env.FAKE_MODE = mode
    local ends = {}
    local job = runner.run(vim.tbl_extend('force', {
      prompt    = 'hi',
      on_result = function(res) ends[#ends + 1] = { 'result', res.text } end,
      on_error  = function(msg) ends[#ends + 1] = { 'error', msg } end,
      on_cancel = function() ends[#ends + 1] = { 'cancel' } end,
    }, opts or {}))
    return ends, job
  end

  local function settle(ends)
    vim.wait(5000, function() return #ends > 0 end, 10)
    vim.wait(100)   -- room for a wrongly fired second callback
  end

  it('sends the prompt on stdin, not argv', function()
    local prompt = '--looks-like-a-flag\n' .. string.rep('x', 300000)
    local ends = finish('echo', { prompt = prompt })
    settle(ends)
    -- argc is the fixed flag set only; the prompt arrives byte-for-byte on stdin.
    assert.are.same({ { 'result', 'argc=4 bytes=' .. #prompt } }, ends)
  end)

  it('reports an exit without a result event as one error', function()
    local ends = finish('noresult')
    settle(ends)
    assert.are.equal(1, #ends)
    assert.are.equal('error', ends[1][1])
    assert.are.equal(0, runner.active())
  end)

  it('delivers a result whose line has no trailing newline', function()
    local ends = finish('unterminated')
    settle(ends)
    assert.are.same({ { 'result', 'tail' } }, ends)
  end)

  it('reports stderr of a failed run as one error', function()
    local ends = finish('fail')
    settle(ends)
    assert.are.same({ { 'error', 'boom' } }, ends)
  end)

  it('reports a cancelled run as cancelled, not as an error', function()
    local ends, job = finish('hang')
    vim.wait(2000, function() return runner.active() == 1 end, 10)
    assert.is_true(runner.cancel(job))
    assert.are.equal(0, runner.active())
    assert.is_false(runner.cancel(job))   -- second cancel is a no-op
    settle(ends)
    assert.are.same({ { 'cancel' } }, ends)
  end)

  it('cancel_all counts only running jobs', function()
    local ends = finish('hang')
    assert.are.equal(1, runner.cancel_all())
    assert.are.equal(0, runner.cancel_all())
    settle(ends)
    assert.are.same({ { 'cancel' } }, ends)
  end)

  it('reports a missing binary through on_error without starting a job', function()
    vim.fn.delete(dir .. '/claude')
    local ends, job = finish('echo')
    assert.is_nil(job)
    assert.are.same({ { 'error', runner.MISSING } }, ends)
    assert.are.equal(0, runner.active())
  end)
end)
