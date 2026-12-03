-- lazygit in a floating window.
-- Floating terminal + proper cleanup.
local M = {}

local api = vim.api
local fn  = vim.fn

local _buf  = nil
local _win  = nil
local _prev = nil

local GROUP = 'cs_lazygit'

local function toplevel(dir)
  if not dir or dir == '' then return nil end
  local root = fn.trim(fn.system('git -C ' .. fn.shellescape(dir) .. ' rev-parse --show-toplevel 2>/dev/null'))
  return (vim.v.shell_error == 0 and root ~= '') and root or nil
end

-- Active repo first (the cwd of a multi-repo workspace is usually not a repo),
-- then the current file's repo, then the cwd. nil when none is a repository.
local function git_root()
  local ok, repos = pcall(require, 'workspace.repos')
  local active = ok and repos.active and repos.active()
  local file_dir = vim.bo.buftype == '' and fn.expand '%:p' ~= ''
    and fn.fnamemodify(fn.resolve(fn.expand '%:p'), ':h') or nil
  return toplevel(active and active.abspath) or toplevel(file_dir) or toplevel(fn.getcwd())
end

local function geometry()
  local W = math.ceil(vim.o.columns * 0.92)
  local H = math.ceil(vim.o.lines   * 0.88) - 1
  local r = math.ceil((vim.o.lines   - H) / 2)
  local c = math.ceil((vim.o.columns - W) / 2)
  return { relative = 'editor', row = r, col = c, width = W, height = H }
end

local function open_float()
  if _buf == nil or not api.nvim_buf_is_valid(_buf) then
    _buf = api.nvim_create_buf(false, true)
  end

  _win = api.nvim_open_win(_buf, true,
    vim.tbl_extend('force', geometry(), { style = 'minimal', border = 'rounded' }))

  vim.wo[_win].winblend  = 0
  vim.wo[_win].signcolumn = 'no'
  api.nvim_set_hl(0, 'LazyGitFloat',  { link = 'Normal',      default = true })
  api.nvim_set_hl(0, 'LazyGitBorder', { link = 'FloatBorder', default = true })
  vim.wo[_win].winhl = 'NormalFloat:LazyGitFloat,FloatBorder:LazyGitBorder'

  -- Follow terminal resizes for as long as this float lives; the group is
  -- cleared with it so no callback outlives the window it was made for.
  local win = _win
  local group = api.nvim_create_augroup(GROUP, { clear = true })
  api.nvim_create_autocmd('VimResized', {
    group = group,
    callback = function()
      if api.nvim_win_is_valid(win) then api.nvim_win_set_config(win, geometry()) end
    end,
  })
  api.nvim_create_autocmd('WinClosed', {
    group = group, pattern = tostring(win), once = true,
    callback = function() pcall(api.nvim_clear_autocmds, { group = GROUP }) end,
  })
end

local function job_alive(buf)
  local job = buf and api.nvim_buf_is_valid(buf) and vim.b[buf].terminal_job_id
  return job and fn.jobwait({ job }, 0)[1] == -1 or false
end

local function on_exit(_, code)
  if code ~= 0 then return end
  vim.cmd 'silent! checktime'
  if _win  and api.nvim_win_is_valid(_win)  then api.nvim_win_close(_win, true) end
  if _buf  and api.nvim_buf_is_valid(_buf)  then api.nvim_buf_delete(_buf, { force = true }) end
  if _prev and api.nvim_win_is_valid(_prev) then api.nvim_set_current_win(_prev) end
  _win = nil; _buf = nil; _prev = nil
end

function M.open(path)
  if fn.executable 'lazygit' ~= 1 then
    vim.notify('lazygit not found in PATH', vim.log.levels.ERROR); return
  end

  -- A session left running behind a closed/unfocused float is shown again
  -- rather than started twice in the same terminal buffer.
  if job_alive(_buf) then
    if _win and api.nvim_win_is_valid(_win) then
      api.nvim_set_current_win(_win)
    else
      _prev = api.nvim_get_current_win()
      open_float()
    end
    vim.cmd 'startinsert'
    return
  end

  local root = path or git_root()
  if not root then
    vim.notify('lazygit: not a git repository', vim.log.levels.WARN); return
  end

  -- A finished (non-zero exit) terminal buffer cannot host a new job.
  if _win and api.nvim_win_is_valid(_win) then pcall(api.nvim_win_close, _win, true) end
  if _buf and api.nvim_buf_is_valid(_buf) then pcall(api.nvim_buf_delete, _buf, { force = true }) end
  _buf = nil

  _prev = api.nvim_get_current_win()
  open_float()

  local cmd = { 'lazygit', '-p', root }

  vim.schedule(function()
    fn.jobstart(cmd, { term = true, on_exit = on_exit })
    vim.cmd 'startinsert'
  end)
end

function M.setup()
  vim.api.nvim_create_user_command('LazyGit', function(o)
    M.open(o.args ~= '' and o.args or nil)
  end, { nargs = '?', complete = 'dir' })
end

return M
