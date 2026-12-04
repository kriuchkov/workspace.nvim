# workspace demos

Real, buildable projects for trying workspace.nvim hands-on — the multi-repo
workspace, LSP, the task/test runner, markdown preview, and Claude actions all
work out of the box.

| Demo | What it shows | Try |
|------|---------------|-----|
| [`workspace/`](workspace) | **multi-repo** monorepo: Go + Rust services, a shared package, a frontend, deploy | `scripts/demo.sh` |
| [`go/`](go)   | single Go repo | `scripts/demo.sh go` |
| [`rust/`](rust) | single Rust repo | `scripts/demo.sh rust` |

The **workspace** (`orbit`) is the headline demo — shaped like a real monorepo,
six git repos under one `.workspace/workspace.json` manifest:

- `services/vega` (Go), `services/lyra` (Go), `services/nova` (Rust)
- `packages/nebula` (Go) — shared, depended on by the Go services (`go.work`)
- `frontends/aurora` (Rust), `deploy` (docker-compose)

It has an active (pinned) repo, per-repo git status in the tree (a couple of
repos are left dirty so the ● markers show), and each repo ships a `tasks.json`,
a `CLAUDE.md`, and `.claude/commands` you can fire with `<leader>cC`.

## Launch

From the repo root:

```bash
scripts/demo.sh                  # multi-repo workspace (default)
scripts/demo.sh workspace tour   # self-driving tour (great for recordings)
scripts/demo.sh go               # or: rust — the single-repo demos
```

The script stages a **clean, isolated copy** into throwaway git repo(s) under
`$TMPDIR` and opens that — so the tree, workspace, git, and LSP see just the
demo (not the surrounding workspace.nvim checkout). For the workspace, each
member repo (`services/*`, `libs/*`) is `git init`'d on its own. It auto-detects
a normal install, a `NVIM_APPNAME=workspace` dev symlink, or falls back to
`nvim -u init.lua`.

`tour` mode loads [`scripts/demo_tour.lua`](../scripts/demo_tour.lua): a timed, caption-
driven walkthrough of the tree (repo roots), the **repos overview**, the active
repo, **LSP** across modules (hover, `gd`, outline), the **test runner**, and
**markdown preview** + theme flip — then it quits itself. LSP steps need gopls;
without it the tour skips those bits gracefully.

## A 60-second tour

1. `\` — file tree; open a source file (`services/vega/main.go`, `greeter.go`, …).
2. `<leader>ru` — run the tests, watch the results panel.
3. `<leader>cC` — run the `/review` command in the background (spinner → notification).
4. `<leader>cgt` on the file — generate tests; `<leader>gc` — a commit message from the diff.
6. Open the README, `<leader>mp` — markdown preview; `]l` / `<CR>` — follow links.
7. `<leader>ub` — flip the theme dark ⇄ light.

## Record the README demo

`docs/demo.svg`, the animation at the top of the README, is recorded, not drawn:

```bash
scripts/demo_svg.sh      # needs tmux, python3 and gopls (Mason); writes docs/demo.svg
```

It stages the workspace demo and runs Neovim in a detached tmux with a
throwaway `HOME`: the config is this checkout, plugins and Mason are symlinked
from your data dir, and nothing it writes reaches your real state. The script
drives it with real keys and captures each screen with its colors;
[`scripts/ansi_svg.py`](../scripts/ansi_svg.py) turns the captures into one
animated SVG — a window, a caption bar with the keys pressed and a progress bar.
Icons are copied as outlines from a Nerd Font, so the SVG looks right without
one installed.

To change the tour, edit the steps at the end of `scripts/demo_svg.sh`: `key`
presses keys, `text` types, `shot` captures a screen with its keys and caption.
`DEMO_FRAMES=dir` keeps the captures for a closer look.
