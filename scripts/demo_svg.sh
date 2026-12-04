#!/usr/bin/env bash
# Records docs/demo.svg, the animated demo at the top of the README. Runs the
# multi-repo "orbit" demo in a detached tmux, drives it with real keys, captures
# each screen with its colors and turns the captures into an SVG with
# scripts/ansi_svg.py.
#
#   scripts/demo_svg.sh [out.svg]     (needs tmux, python3 and gopls via Mason)
#
# Neovim runs with a throwaway HOME: the config is this checkout, plugins and
# Mason come from your data dir through symlinks, and everything it writes
# (workspaces, shada, tab groups) stays in the sandbox. The icons are drawn from
# a Nerd Font found in the usual font folders; DEMO_ICONS=font.ttf picks one.
# DEMO_FRAMES=dir keeps the captures there.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$ROOT/docs/demo.svg}"
cols=140
rows=36

for tool in tmux python3 nvim; do
  command -v "$tool" >/dev/null || { echo "demo_svg: $tool not found" >&2; exit 1; }
done

data="${DEMO_DATA:-${XDG_DATA_HOME:-$HOME/.local/share}/${NVIM_APPNAME:-nvim}}"
[[ -d "$data/site" ]] || echo "demo_svg: no plugins in $data/site, the first start installs them" >&2

icons="${DEMO_ICONS:-}"
if [[ -z "$icons" ]]; then
  for dir in "$HOME/Library/Fonts" /Library/Fonts "$HOME/.local/share/fonts" /usr/share/fonts; do
    [[ -d "$dir" ]] || continue
    icons="$(find "$dir" -name 'JetBrainsMonoNerdFont-Regular.ttf' 2>/dev/null | head -1)"
    [[ -n "$icons" ]] || icons="$(find "$dir" -name '*NerdFont-Regular.ttf' 2>/dev/null | head -1)"
    [[ -n "$icons" ]] && break
  done
fi
[[ -n "$icons" ]] || echo "demo_svg: no Nerd Font found, icons stay text (set DEMO_ICONS)" >&2

box="$(mktemp -d)"
box="$(cd "$box" && pwd -P)"
frames="${DEMO_FRAMES:-$box/frames}"
mkdir -p "$frames"
frames="$(cd "$frames" && pwd -P)"
rm -f "$frames"/*.ansi "$frames/screens.tsv"
home="$box/home"
mkdir -p "$home/.config" "$home/.local/share/nvim"
ln -s "$ROOT" "$home/.config/nvim"
for d in site mason; do
  [[ -d "$data/$d" ]] && ln -s "$data/$d" "$home/.local/share/nvim/$d"
done
sock="workspace-demo-$$"

tm() { tmux -u -L "$sock" -f /dev/null "$@"; }
cleanup() {
  tm kill-server 2>/dev/null || true
  rm -rf "$box"
}
trap cleanup EXIT

stage="$(env -i HOME="$home" PATH="$PATH" DEMO_STAGE="$home/orbit" "$ROOT/scripts/demo.sh" workspace stage)"
# One more change on top of demo.sh's, so the diff has a changed line to show.
sed -i.orig 's|fmt.Println("vega listening on :8080")|fmt.Println("vega: listening on http://localhost:8080")|' \
  "$stage/services/vega/main.go"
rm -f "$stage/services/vega/main.go.orig"

go_env=()
if command -v go >/dev/null; then
  go_env=(GOCACHE="$(go env GOCACHE)" GOMODCACHE="$(go env GOMODCACHE)" GOTOOLCHAIN=local)
fi

tm new-session -d -s demo -x "$cols" -y "$rows" "sleep 600"
tm set-option -g remain-on-exit on
tm set-option -g default-terminal tmux-256color
tm set-option -sa terminal-features ',*:RGB'
tm respawn-pane -k -t demo "$(printf '%q ' env -i HOME="$home" PATH="$PATH" TERM=tmux-256color \
  COLORTERM=truecolor LANG=en_US.UTF-8 ${go_env[@]+"${go_env[@]}"} \
  sh -c 'cd "$1" && exec nvim --listen "$2" services/vega/main.go' sh "$stage" "$box/nvim.sock")"

# expr EXPR: evaluates a Vim expression in the recorded Neovim.
expr() {
  env -i HOME="$home" PATH="$PATH" nvim --clean --headless --server "$box/nvim.sock" --remote-expr "$1" 2>/dev/null
}
# lua CODE: runs Lua statements there (no single quotes in CODE).
lua() { expr "luaeval('(function() $1 end)()')" >/dev/null; }
# until_true LUA SECONDS: waits until the Lua expression is true.
until_true() {
  for _ in $(seq $(( $2 * 4 ))); do
    [[ "$(expr "luaeval('($1) and 1 or 0')" || true)" == 1 ]] && return 0
    sleep 0.25
  done
  echo "demo_svg: timed out waiting for: $1" >&2
  return 1
}
# key KEYS...: presses keys (tmux names: Space, Enter, Escape, C-w ...).
key() { tm send-keys -t demo "$@"; sleep 0.35; }
# text TEXT: types TEXT a key at a time.
text() {
  local i
  for (( i = 0; i < ${#1}; i++ )); do tm send-keys -t demo -l "${1:i:1}"; sleep 0.06; done
}
# shot NAME SECONDS KEYS CAPTION: the screen as it is now, shown for SECONDS
# under the KEYS that lead to it.
shot() {
  sleep "${SETTLE:-1.2}"
  local cursor
  cursor="$(tm display -p -t demo '#{cursor_flag} #{cursor_x} #{cursor_y} #{cursor_shape}' \
    | awk '$1 == 1 { print $2, $3, ($4 == "default" ? "block" : $4) }')"
  tm capture-pane -t demo -e -p -N > "$frames/$1.ansi"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$1.ansi" "$2" "$3" "$4" "$cursor" >> "$frames/screens.tsv"
}

until_true 'vim.v.vim_did_enter == 1' 30
until_true '#vim.lsp.get_clients({ name = "gopls" }) > 0' 60
sleep 3

center='vim.api.nvim_set_current_win(require("workspace.shell").center())'

key Space e
lua "$center; require(\"workspace.filetree\").reveal()"
shot tree 3.6 "space e" "the activity bar and the file tree: each repo is a root, with its branch and git status"

key Space w p
shot repos 3.0 "space w p" "the repos overview: six repos under one manifest, one of them active"
key q

key Space f f
text "nebula.go"
shot find 3.0 "space f f" "find files across every repo, with a preview"
key Escape

lua "$center; vim.fn.search(\"New(name)\")"
key K
shot hover 3.2 "K" "gopls across repos: these docs come from the shared nebula package"
key Escape

key g d
shot active 3.2 "g d" "jump into nebula: it becomes the active repo, with its own tab group"

key Space g G
lua 'vim.fn.search("vega")'
key Enter
shot scm 3.6 "space g G" "source control for every repo: pick one, see its changes, stage, commit, push"

lua 'vim.fn.search("main.go")'
key d
shot diff 3.2 "d" "the diff of a change, highlighted down to the word"
key q
lua 'for _, w in ipairs(vim.api.nvim_list_wins()) do if vim.api.nvim_win_get_config(w).relative ~= "" then pcall(vim.api.nvim_win_close, w, true) end end'
lua "$center; vim.cmd.edit(\"services/vega/main.go\")"

key Space r t
SETTLE=4 shot tasks 3.2 "space r t" "tasks from the active repo's tasks.json, with a pass or fail banner"
lua 'for _, w in ipairs(vim.api.nvim_list_wins()) do local b = vim.api.nvim_win_get_buf(w); if vim.bo[b].buftype == "terminal" then pcall(vim.api.nvim_win_close, w, true) end end'

key Space f f
text "TOUR"
key Enter
shot markdown 3.4 "space f f" "markdown renders in place: callouts, tables, task lists, links"

key Space
SETTLE=2 shot keys 3.0 "space" "pause after space: every keymap, grouped"
key Escape

key Space u b
shot light 2.8 "space u b" "a dark and a light theme that follow the terminal"

[[ -n "$icons" ]] && icon_args=(--icons "$icons") || icon_args=()
python3 "$ROOT/scripts/ansi_svg.py" "$frames/screens.tsv" --type "scripts/demo.sh" ${icon_args[@]+"${icon_args[@]}"} \
  --title "workspace.nvim: a multi-repo workspace in Neovim — file tree, repos, finder, LSP, source control" > "$out"
echo "wrote $out"
