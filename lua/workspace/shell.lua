-- Workspace shell: fixed regions around a single content area.
--
--   top bar     : tabline
--   left bar    : activity bar + its panel (tree/git/outline/diag) — winfixwidth
--   center      : THE content window — every file and buffer tab opens here
--   right bar   : outline / TOC panels — winfixwidth
--   bottom      : task / repo terminal splits — tagged, never used for content
--
-- This module owns the "center" window so nothing ever splits the editor by
-- accident: content is always routed into the one center window.
local M = {}

local api = vim.api
local fn  = vim.fn

-- Window options a center window should have. Captured from the pristine startup
-- window in setup(): a center split off a panel would otherwise inherit the
-- panel's look (no numbers, dark background, no signcolumn).
local WO = { 'number', 'relativenumber', 'signcolumn', 'foldcolumn', 'statuscolumn',
             'cursorline', 'wrap', 'scrolloff', 'winhighlight' }
local defaults = {}

-- A window is "center" when it holds replaceable content: not a float (the bars),
-- not a winfixwidth side panel and not a tagged bottom split (terminals).
-- Full-window start screens (home/dirdash) count as center, so opening a
-- file/tab replaces them.
function M.is_center(win)
  if not (win and api.nvim_win_is_valid(win)) then return false end
  if api.nvim_win_get_config(win).relative ~= '' then return false end  -- float / bar
  if vim.wo[win].winfixwidth then return false end                       -- left/right bar
  if vim.w[win].cs_bottom then return false end                          -- bottom terminal
  return true
end

-- Tag a bottom split (terminal) so content is never routed into it.
function M.mark_bottom(win)
  if not (win and api.nvim_win_is_valid(win)) then return end
  vim.w[win].cs_bottom = true
  vim.wo[win].winfixheight = true
end

local function center_in(tab)
  for _, w in ipairs(api.nvim_tabpage_list_wins(tab)) do
    if M.is_center(w) then return w end
  end
end

-- What a center window shows when its buffer goes away: the most recently used
-- listed file buffer, else an empty one (reused if one is already around).
local function fallback_buf(exclude)
  local best, used, empty
  for _, info in ipairs(fn.getbufinfo { buflisted = 1 }) do
    local b = info.bufnr
    if b ~= exclude and vim.bo[b].buftype == '' then
      if info.name == '' and info.changed == 0 and info.linecount <= 1 then
        empty = empty or b
      elseif not best or info.lastused > used then
        best, used = b, info.lastused
      end
    end
  end
  return best or empty or api.nvim_create_buf(true, false)
end

-- Create the center window next to the left panels (only bars are open).
local function new_center(buf)
  local anchor, col, sideways = nil, 0, false
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    if api.nvim_win_get_config(w).relative == '' and not vim.w[w].cs_bottom then
      sideways = true
      local c = fn.win_screenpos(w)[2]
      if c <= vim.o.columns / 2 and c >= col then anchor, col = w, c end
    end
  end
  if not (buf and api.nvim_buf_is_valid(buf)) then buf = fallback_buf() end
  local cfg
  if anchor then cfg = { split = 'right', win = anchor }
  elseif sideways then cfg = { split = 'left', win = -1 }
  else cfg = { split = 'above', win = -1 } end
  local w = api.nvim_open_win(buf, true, cfg)
  vim.wo[w].winfixwidth  = false
  vim.wo[w].winfixheight = false
  vim.wo[w].winfixbuf    = false
  for _, o in ipairs(WO) do
    if defaults[o] ~= nil then vim.wo[w][o] = defaults[o] end
  end
  return w
end

-- Return the center window, creating one if the layout has none (only bars open).
function M.center()
  local cur = api.nvim_get_current_win()
  if M.is_center(cur) then return cur end
  return center_in(0) or new_center()
end

-- Open `buf` in the center window and focus it. Returns the window.
function M.open(buf)
  local w = M.center()
  pcall(api.nvim_set_current_win, w)
  if buf and api.nvim_buf_is_valid(buf) then pcall(api.nvim_win_set_buf, w, buf) end
  return w
end

-- Call before deleting `buf`: Neovim closes every window showing a deleted
-- buffer, which would take the center with it. Re-point the content windows to
-- `repl` (default: another listed buffer or a fresh empty one) first.
function M.detach(buf, repl)
  if not (buf and api.nvim_buf_is_valid(buf)) then return end
  for _, w in ipairs(fn.win_findbuf(buf)) do
    if M.is_center(w) then
      if not (repl and repl ~= buf and api.nvim_buf_is_valid(repl)) then
        repl = fallback_buf(buf)
      end
      pcall(api.nvim_win_set_buf, w, repl)
    end
  end
end

-- Close extra content windows (keeping `keep`) that satisfy `pred(win)` — used to
-- collapse duplicate panes into the single center slot.
function M.consolidate(keep, pred)
  for _, w in ipairs(api.nvim_list_wins()) do
    if w ~= keep and api.nvim_win_is_valid(w) and #api.nvim_list_wins() > 1
       and pred(w) then
      pcall(api.nvim_win_close, w, false)
    end
  end
end

-- `:q` on the last content window means "quit", not "leave me with the panels":
-- close the panels so the quit goes through. If Neovim then refuses to quit
-- (unsaved hidden buffers, running jobs) the sidebar is brought back.
local function on_quit_pre()
  local cur = api.nvim_get_current_win()
  if not M.is_center(cur) then return end
  local panels = {}
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    if w ~= cur and api.nvim_win_get_config(w).relative == '' then
      if M.is_center(w) then return end
      panels[#panels + 1] = w
    end
  end
  if #panels == 0 then return end
  local ok, sidebar = pcall(require, 'workspace.sidebar')
  local saved = ok and sidebar.suspend and sidebar.suspend() or nil
  for _, w in ipairs(panels) do
    if api.nvim_win_is_valid(w) then pcall(api.nvim_win_close, w, true) end
  end
  vim.schedule(function()
    if vim.v.exiting ~= vim.NIL or not saved then return end
    pcall(sidebar.resume, saved)
  end)
end

-- Safety net: whatever closed the last content window, put one back.
local function ensure_center()
  if vim.v.exiting ~= vim.NIL then return end
  if fn.getcmdwintype() ~= '' then return end
  if center_in(0) then return end
  pcall(new_center)
end

function M.setup()
  for _, o in ipairs(WO) do defaults[o] = vim.wo[o] end
  local grp = api.nvim_create_augroup('cs_shell', { clear = true })
  api.nvim_create_autocmd('QuitPre', { group = grp, callback = on_quit_pre })
  api.nvim_create_autocmd('WinClosed', {
    group = grp, callback = function() vim.schedule(ensure_center) end,
  })
end

return M
