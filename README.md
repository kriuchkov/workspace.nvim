<p align="center">
  <img src="docs/logo.png" width="112" height="112" alt="" />
</p>

<h1 align="center">workspace.nvim</h1>

<p align="center">
  Neovim, rebuilt as a multi-repo workspace IDE.<br />
  Many repos, one active context — and layouts you switch in a keystroke.
</p>

<p align="center">
  <a href="https://github.com/kriuchkov/workspace.nvim/releases">
    <img src="https://img.shields.io/github/v/release/kriuchkov/workspace.nvim?style=flat-square" alt="Release" />
  </a>
  <a href="LICENSE">
    <img src="https://img.shields.io/badge/license-MIT-green?style=flat-square" alt="License: MIT" />
  </a>
  <a href="https://github.com/kriuchkov/workspace.nvim/actions/workflows/check.yml">
    <img src="https://github.com/kriuchkov/workspace.nvim/actions/workflows/check.yml/badge.svg?branch=master" alt="Check" />
  </a>
  <a href="#requirements">
    <img src="https://img.shields.io/badge/Neovim-0.12%2B-57A143?style=flat-square&logo=neovim&logoColor=white" alt="Neovim 0.12 or newer" />
  </a>
  <a href="#install">
    <img src="https://img.shields.io/badge/plugins-vim.pack-1450C8?style=flat-square" alt="Plugins via vim.pack, no lazy.nvim" />
  </a>
  <img src="https://img.shields.io/badge/Lua-2C2D72?style=flat-square&logo=lua&logoColor=white" alt="Written in Lua" />
</p>

<p align="center">
  <a href="#highlights"><strong>Highlights</strong></a>
  <span>&nbsp;•&nbsp;</span>
  <a href="#getting-started"><strong>Getting started</strong></a>
  <span>&nbsp;•&nbsp;</span>
  <a href="#features"><strong>Features</strong></a>
  <span>&nbsp;•&nbsp;</span>
  <a href="#keymaps"><strong>Keymaps</strong></a>
  <br />
  <a href="#customization"><strong>Customization</strong></a>
  <span>&nbsp;•&nbsp;</span>
  <a href="#architecture"><strong>Architecture</strong></a>
  <span>&nbsp;•&nbsp;</span>
  <a href="#license"><strong>License</strong></a>
</p>

**workspace.nvim** is a Neovim distribution built around real workspaces: many repos under one root, one active repo that Git, the tree, search and tasks follow, and named layout snapshots you switch between in a keystroke. The interface — tabline, file tree, statusline, source control, markdown preview, theme — is plain, forkable Lua built on Neovim 0.12's `vim.pack`.

Optional **Claude Code helpers** (commit messages, review, PR text, generate, fix) call the official `claude` CLI, and only when you ask.

<img src="docs/demo.svg" width="100%" alt="workspace.nvim in the terminal: the file tree with every repo root, the repos overview, the finder, gopls hover across repos, source control, a diff, tasks, markdown preview, the keymap popup and the light theme" />

## Highlights

- **Workspaces, not just sessions.** Save the layout, open files, buffer groups and active repo under a name and switch projects in one keypress. A manifest (`.workspace/workspace.json`) groups many repos under one root.
- **One region layout.** The editor never splits by accident: every file opens in the single center window.

  ```
  top bar  ┃ tabs (buffer groups)
  ─────────╂───────────────────────────────
   left    ┃                        ┃ right
   activity┃      center            ┃ outline
   bar +   ┃   (the one content     ┃  / TOC
   panels  ┃    window)             ┃
  ─────────╂───────────────────────────────
   status  ┃ mode · repo · git · diagnostics · position
  ```
- **You own every pixel.** No lazy.nvim, neo-tree, lualine, telescope, which-key or external colorscheme — the UI is readable Lua you can fork.
- **Fast by default.** Lua is byte-compiled through `vim.loader`; the debugger, test runner and completion load on first use; Git status runs off the main loop, so the editor never waits on it.
- **AI when you ask, invisible otherwise.** The helpers stream answers live, show tool activity, report cost and turns, and can be cancelled (`<leader>cx`).

## Getting started

### Requirements

- **Neovim ≥ 0.12** and Git
- A **Nerd Font** in the terminal
- Recommended: `ripgrep` (live grep), `lazygit`, `jq` (JSON formatting)
- A terminal that reports its background (OSC 11) for automatic dark/light; otherwise toggle with `<leader>ub`
- Optional: the **`claude` CLI**, installed and logged in, for the AI helpers

### Install

```bash
git clone https://github.com/kriuchkov/workspace.nvim ~/.config/nvim
nvim
```

Plugins install on the first launch through `vim.pack`.

To keep your current config, install it under its own name instead:

```bash
git clone https://github.com/kriuchkov/workspace.nvim ~/workspace.nvim
ln -s ~/workspace.nvim ~/.config/workspace
NVIM_APPNAME=workspace nvim
```

### Try a demo

```bash
scripts/demo.sh          # the multi-repo "orbit" workspace from the demo above
scripts/demo.sh go       # or: rust — a single repo with tasks and tests
```

The demo is copied to a throwaway directory first. See [demo/README.md](demo/README.md) for a guided tour.

### Verify

```bash
bash scripts/check.sh    # syntax, module load and unit tests (also runs in CI)
```

Inside Neovim: `:checkhealth workspace` (or `:WorkspaceHealth`).

## Features

**Workspaces**
- Named workspaces: layout, open files, buffer groups and the active repo, restored on a bare `nvim`
- Multi-repo manifest with an active repo; Git, tree, search, tasks and terminals follow it
- Home screen with every workspace, its branch and recent files; repos overview with each repo's branch, changes, last commit and language
- Project templates: Go service, TypeScript / Node, Python, Rust, Neovim plugin (Lua)

**Editor & UI**
- Dark and light theme that follows the terminal and the OS appearance
- Chrome-style tab groups: coloured, collapsible, pinned, saved per directory
- File tree with repo roots, git status, gitignore dimming, diagnostic badges and file operations that keep open buffers in sync
- VS Code-style activity bar: Explorer, Search, Git, Outline, Diagnostics, Buffers, Tests, TODO, Marks, Tasks
- Fuzzy finder (files, grep, buffers, recent, help, symbols) with preview; it also backs `vim.ui.select`
- Markdown preview in the buffer: aligned tables, callouts, task lists, `<details>` folds, TOC panel, link navigation, focus mode
- Native which-key popup, a live keymap cheatsheet and a command palette
- One look for every panel and float: the title and a count in the top border, `key action` hints in the bottom one, `NAME · count` sections, a ▌ on the selected row, and the panel's name in the statusline
- Winbar breadcrumbs, LSP outline, notification toasts with history, quick marks, zen mode, a directory dashboard instead of netrw

**Git**
- Source control panel for every repo in the workspace: branch, dirty / ahead / behind, stage, commit, push; `F` fast-forwards all repos
- Side-by-side diff, file history and repo log in the center window
- Inline hunks and blame (gitsigns) and lazygit

**Development**
- LSP (servers installed with Mason), Treesitter, completion, DAP and neotest
- Task runner from `tasks.json` or `.tasks.lua` in the active repo, with a pass/fail banner
- Live grep scoped by glob (`*.go`, `!*_test.go`, `services/vega/**`) or to the active repo
- Project-wide search and replace, a TODO list, clipboard history, JSON formatting

**AI helpers (optional)**
- Commit messages from the staged diff, code review into the quickfix list, PR descriptions
- Generate tests, docs or code at the cursor; edit a selection with a diff preview; multi-file compose
- Fix the diagnostic under the cursor, explain code, run your `.claude/commands/*.md`

> These helpers are a thin frontend for [Claude Code](https://www.anthropic.com/claude-code): they run the official `claude` binary with documented flags (`--print`, `--output-format stream-json`) and your existing `~/.claude` config, `CLAUDE.md`, MCP servers and permission mode. No API keys and nothing reverse-engineered — usage stays within [Claude Code's Terms of Use](https://www.anthropic.com/legal/consumer-terms). The editor is complete without them.

## Keymaps

`<leader>` is `Space`. Pause after `<leader>` for the which-key popup, or press `<leader>?` for a cheatsheet built from the maps that are actually defined.

| Key | Action |
|-----|--------|
| `<leader>e` / `\` | Sidebar / file tree |
| `<leader>ff` / `<leader>fg` | Find files / live grep |
| `<leader>fr` / `<leader>fb` | Recent files / buffers |
| `<leader>P` | Command palette |
| `<leader>ws` / `<leader>wS` | Switch / save workspace |
| `<leader>gG` | Source control panel |
| `gd` / `gr` / `K` | Definition / references / hover |
| `<leader>la` / `<leader>ln` | Code action / rename |
| `<leader>xx` | Diagnostics panel |
| `<A-,>` / `<A-.>` | Previous / next tab |
| `<leader>R` | Run a task |
| `<F5>` | Start / continue debugging |
| `<leader>mp` | Markdown preview |

<details>
<summary><strong>Workspace</strong></summary>

| Key | Action |
|-----|--------|
| `<leader>wS` / `<leader>ws` | Save / switch workspace |
| `<leader>wl` / `<leader>wd` | List / delete workspaces |
| `<leader>wh` | Home screen |
| `<leader>wp` | Repos overview (`:WorkspaceRepos`) |
| `<leader>wt` | New project from a template |
| `<leader>wT` | Terminal in the active repo |
| `<leader>ww1` … `<leader>ww3` | Workspace terminals 1–3 |
| `:WorkspaceInit` | Write a `.workspace/workspace.json` for the repos found |

</details>

<details>
<summary><strong>Find & search</strong></summary>

| Key | Action |
|-----|--------|
| `<leader>ff` / `<leader>fF` | Find files / in the active repo |
| `<leader>fg` / `<leader>fR` / `<leader>fG` | Live grep / in the active repo / scoped by glob |
| `<leader>fr` / `<leader>fb` / `<leader>fh` | Recent files / buffers / help |
| `<leader>fs` | Functions and types in this file |
| `<leader>ft` / `<leader>fy` | TODOs / clipboard history |
| `<leader>sr` / `<leader>sR` | Search and replace the word or selection / anything |
| `<C-f>` / `<C-b>` · `<C-u>` | In a picker: scroll the preview · clear the query |

</details>

<details>
<summary><strong>Panels & navigation</strong></summary>

| Key | Action |
|-----|--------|
| `\` | File tree |
| `<leader>e` / `<leader>E` | Toggle / focus the activity bar |
| `<leader>xx` / `<leader>xb` | Diagnostics panel / this buffer's diagnostics |
| `<leader>xd` | Diagnostic under the cursor |
| `<leader>xs` / `<leader>xo` | Symbols panel / outline |
| `<leader>xt` / `<leader>xq` / `<leader>xL` | TODO / quickfix / location list |
| `]d` `[d` · `]f` `[f` · `]t` `[t` | Next / previous diagnostic · function · TODO |
| `<leader>m1`…`5` / `<leader>j1`…`5` / `<leader>M` | Set / jump to a quick mark / marks panel |
| `<leader>N` | Notification history |
| `<leader>z` | Zen / reading mode |
| `<leader>ub` / `<leader>uw` | Dark / light theme · word wrap |

</details>

<details>
<summary><strong>LSP</strong></summary>

| Key | Action |
|-----|--------|
| `gd` / `gD` / `gi` / `gr` | Definition / declaration / implementation / references |
| `K` · `<C-k>` (insert) | Hover · signature help |
| `<leader>la` / `<leader>ln` / `<leader>lf` | Code action / rename / format |
| `<leader>lr` / `<leader>xl` | Usages / references list |
| `<leader>lt` / `<leader>lw` | Type definition / workspace symbols |
| `<leader>li` | Toggle inlay hints |
| `<leader>lm` / `<leader>lu` | Methods of the type / usages lens |
| `]R` / `[R` | Next / previous reference of the symbol |

</details>

<details>
<summary><strong>Git</strong></summary>

| Key | Action |
|-----|--------|
| `<leader>gG` / `<leader>gg` | Source control panel / lazygit |
| `<leader>gd` / `<leader>gD` | Side-by-side diff of this file / close it |
| `<leader>gh` / `<leader>gl` | File history / repo log |
| `]h` / `[h` | Next / previous hunk |
| `<leader>gs` / `<leader>gS` / `<leader>gu` | Stage hunk / stage buffer / undo stage |
| `<leader>gr` / `<leader>gR` | Reset hunk / reset buffer |
| `<leader>gp` · `<leader>gi` / `<leader>gI` | Preview hunk · diff against index / `HEAD~` |
| `<leader>gb` / `<leader>gB` | Blame line / file |
| `<leader>gtb` / `<leader>gtd` | Toggle line blame / deleted lines |
| `<leader>gc` | Commit message from the staged diff (Claude) |

</details>

<details>
<summary><strong>Tabs</strong></summary>

| Key | Action |
|-----|--------|
| `<A-,>` / `<A-.>` · `<A-1>`…`<A-9>` | Previous / next tab · tab by number |
| `<A-c>` / `<A-w>` | Close / save and close the tab |
| `<leader>1`…`9` · `<leader>11`…`99` | Jump to group N · to tab M of group N |
| `<leader>tw` / `<leader>to` / `<leader>tx` | Close tab / others / all but pinned |
| `<leader>th` / `<leader>tl` | Close tabs to the left / right |
| `<leader>t,` / `<leader>t.` / `<leader>tp` | Move left / right · pin |
| `<leader>tg` / `<leader>tG` / `<leader>tq` | Add to / remove from a group · close the group |
| `<leader>tr` / `<leader>tc` / `<leader>tR` | Rename / recolour the group · rename the tab |
| `<leader>tt` / `<leader>tT` / `<leader>tA` | Collapse group / pick a group to collapse / auto-group by repo |

</details>

<details>
<summary><strong>Markdown</strong></summary>

| Key | Action |
|-----|--------|
| `<leader>mp` / `<leader>mt` | Preview / TOC panel |
| `<leader>mf` | Focus the current section |
| `]]` / `[[` · `]l` / `[l` | Next / previous heading · link |
| `<CR>` / `gx` | Follow the link (`#anchor`, URL or file) |

</details>

<details>
<summary><strong>Tasks, tests & debugging</strong></summary>

| Key | Action |
|-----|--------|
| `<leader>R` | Pick and run a task |
| `<leader>rb` / `<leader>rt` / `<leader>rl` / `<leader>rx` | Task: build / test / lint / run |
| `<leader>rr` / `<leader>rR` / `<leader>rd` | Test: nearest / file / debug nearest |
| `<leader>ru` / `<leader>rs` | Run tests with the results panel / summary |
| `<leader>ro` / `<leader>rp` | Test output / output panel |
| `]r` / `[r` | Next / previous failed test |
| `<F5>` · `<F10>` / `<F11>` / `<F12>` | Continue · step over / into / out |
| `<leader>db` / `<leader>dB` / `<leader>dx` | Breakpoint / conditional / clear all |
| `<leader>dc` / `<leader>do` / `<leader>di` / `<leader>dO` | Continue / over / into / out |
| `<leader>dl` / `<leader>dq` | Run last / terminate |
| `<leader>du` / `<leader>dr` / `<leader>de` | Debug UI / REPL / evaluate |

</details>

<details>
<summary><strong>AI helpers</strong></summary>

| Key | Action |
|-----|--------|
| `<leader>ck` | Explain code (normal or visual) |
| `<leader>cf` | Fix the diagnostic under the cursor |
| `<leader>cge` | Edit the selection (visual) |
| `<leader>cgc` / `<leader>cgd` | Generate at the cursor / docs |
| `<leader>cgt` / `<leader>cgr` | Tests / review — file, or the selection |
| `<leader>cgm` / `<leader>cgp` | Multi-file compose / PR description |
| `<leader>c!` | Shell command → Claude |
| `<leader>cC` | Run a `.claude/commands/*.md` command |
| `<leader>cm` | Open or create `CLAUDE.md` |
| `<leader>cx` | Cancel running jobs (`:ClaudeCancel`) |
| `:ClaudeLastResult` / `:ClaudeUsage` | Last result / runs, turns and cost this session |

</details>

In JSON buffers, `<leader>=` formats the file with `jq` and `<leader>uj` shows a formatted read-only view.

## Customization

Machine-local settings go in `lua/custom/init.lua`. The directory is gitignored and loaded last, so it can override anything:

```lua
-- lua/custom/init.lua
vim.o.scrolloff = 12
require('workspace.lsp_reflens').config.auto = false  -- no reference lens on CursorHold
vim.keymap.set('n', '<leader>X', '<cmd>WorkspaceGit<CR>')
```

## Architecture

<details>
<summary>Module map</summary>

```
init.lua                     # vim.loader, then options → keymaps → plugins → AI helpers → lua/custom
lua/workspace/
├── options.lua / keymaps.lua / health.lua
├── shell.lua                # region layout: the single center content window
├── theme/                   # dark + light palettes, terminal-driven switch
├── ui.lua                   # the panel kit: frames, key hints, sections, selection bar
├── plugins/
│   ├── lazy.lua             # load-on-first-use helpers (keys, commands, require)
│   ├── ui.lua               # theme, which-key, icons
│   ├── core.lua             # picker, treesitter, folds
│   ├── lsp.lua              # LSP + completion (loads on first insert)
│   ├── langs.lua            # language extras
│   ├── git.lua              # gitsigns
│   └── debug.lua            # DAP + neotest (load on first use)
├── git.lua                  # async git: status cache, root/branch without a process
├── repos.lua / workspace.lua / layout.lua   # manifest, active repo, snapshots
├── tabline.lua / sidebar.lua / filetree.lua / statusline.lua / winbar.lua
├── picker.lua / whichkey.lua / palette.lua / cheatsheet.lua
├── git_ui.lua / gitdiff.lua / lazygit.lua
├── mdpreview.lua / mdtoc.lua / zen.lua
├── home.lua / dirdash.lua / outline.lua / notify.lua / marks.lua
├── tasks.lua / test_ui.lua / templates.lua
└── claude/                  # optional headless AI helpers (runner, codegen, review, fix, commands)
```

</details>

## License

[MIT](LICENSE). Third-party code bundled in `lua/workspace/` keeps its own license — see [THIRD-PARTY-LICENSES.md](THIRD-PARTY-LICENSES.md).
