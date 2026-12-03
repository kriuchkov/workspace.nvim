#!/usr/bin/env bash
# workspace.nvim health check script
# Runs: syntax check → module load check → unit tests
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0; FAIL=0; SKIP=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Counters use $((…)) on purpose: `((PASS++))` returns 1 when PASS is 0 and
# would kill the script under `set -e`.
green()  { printf '\033[32m✓\033[0m %s\n' "$*"; PASS=$((PASS + 1)); }
red()    { printf '\033[31m✗\033[0m %s\n' "$*"; FAIL=$((FAIL + 1)); }
yellow() { printf '\033[33m–\033[0m %s\n' "$*"; SKIP=$((SKIP + 1)); }

if ! command -v nvim &>/dev/null; then
  echo "nvim not found — nothing to check" >&2
  exit 1
fi

cd "$ROOT"

# ── 1. Lua syntax check ────────────────────────────────────────────────────────
# Parsed by Neovim's own LuaJIT (not luac) so the check matches the runtime.
echo
echo "── Syntax check ──────────────────────────────────────────────────────────"

cat > "$TMP/syntax.lua" <<'LUA'
local bad = 0
for i = 1, #arg do
  local _, err = loadfile(arg[i])
  if err then
    bad = bad + 1
    io.stdout:write('BAD\t' .. err .. '\n')
  else
    io.stdout:write('OK\t' .. arg[i] .. '\n')
  end
end
os.exit(bad == 0 and 0 or 1)
LUA

LUA_FILES=()
while IFS= read -r file; do LUA_FILES+=("$file"); done \
  < <(find init.lua lua tests scripts -name '*.lua' | sort)

syntax_out=$(nvim --headless -u NONE -l "$TMP/syntax.lua" "${LUA_FILES[@]}" 2>&1 || true)
syntax_bad=$(printf '%s\n' "$syntax_out" | grep -c '^BAD' || true)
if [[ "$syntax_bad" -eq 0 ]]; then
  green "${#LUA_FILES[@]} Lua files parse"
else
  while IFS= read -r line; do red "${line#BAD	}"; done \
    < <(printf '%s\n' "$syntax_out" | grep '^BAD')
fi

# ── 2. Module load check (headless Neovim) ────────────────────────────────────
# Every module under lua/ is required in its own process. tests/minimal_init.lua
# stubs vim.pack and sandboxes the data dir, so nothing is downloaded and no
# real editor state is touched. A module that only fails because an external
# plugin is not on the runtimepath is reported as skipped, not failed.
echo
echo "── Module load check ─────────────────────────────────────────────────────"

while IFS= read -r file; do
  mod="${file#lua/}"; mod="${mod%.lua}"; mod="${mod%/init}"; mod="${mod//\//.}"
  output=$(nvim --headless -u tests/minimal_init.lua \
    -c "lua local ok, err = pcall(require, '$mod'); if not ok then io.stderr:write('LOAD_FAIL: ' .. tostring(err):match('[^\n]*') .. '\n') end" \
    -c "qa!" 2>&1 || true)

  fail_line=$(printf '%s\n' "$output" | grep 'LOAD_FAIL' | head -1 || true)
  if [[ -z "$fail_line" ]]; then
    green "require('$mod')"
    continue
  fi
  missing=$(printf '%s\n' "$fail_line" | sed -nE "s/.*module '([^']+)' not found.*/\1/p")
  if [[ -n "$missing" && "$missing" != workspace* ]]; then
    yellow "require('$mod') — needs plugin module '$missing'"
  else
    red "require('$mod')"
    echo "    $fail_line"
  fi
done < <(find lua -name '*.lua' -not -path 'lua/custom/*' | sort)

# ── 3. Unit tests (plenary) ───────────────────────────────────────────────────
echo
echo "── Unit tests ────────────────────────────────────────────────────────────"

have_plenary=$(nvim --headless -u tests/minimal_init.lua \
  -c "lua io.stdout:write(pcall(require, 'plenary.busted') and 'yes' or 'no')" \
  -c "qa!" 2>/dev/null || true)

if [[ "$have_plenary" != *yes* ]]; then
  yellow "plenary.nvim not found — unit tests skipped (set PLENARY_DIR to its checkout)"
else
  count() {  # count "<label> : N" from plenary's summary, ANSI colours stripped
    printf '%s\n' "$1" | sed $'s/\033\\[[0-9;]*m//g' \
      | sed -nE "s/^$2[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p" | tail -1
  }
  for spec in tests/spec/*_spec.lua; do
    name="$(basename "$spec")"
    status=0
    # busted.run executes the spec in this process. test_harness.test_file
    # would spawn a child Neovim that ignores -u and loads the user's config.
    output=$(nvim --headless -u tests/minimal_init.lua \
      -c "lua require('plenary.busted').run('$spec')" 2>&1) || status=$?

    nok=$(count "$output" 'Success');   nok=${nok:-0}
    nfail=$(count "$output" 'Failed');  nfail=${nfail:-0}
    nerr=$(count "$output" 'Errors');   nerr=${nerr:-0}
    if [[ "$status" -ne 0 || "$nfail" -gt 0 || "$nerr" -gt 0 || "$nok" -eq 0 ]]; then
      red "$name  ($nok passed, $nfail failed, $nerr errors, exit $status)"
      printf '%s\n' "$output" | sed $'s/\033\\[[0-9;]*m//g' \
        | grep -E '^(Fail|Error)' | head -5 | sed 's/^/    /' || true
    else
      green "$name  ($nok passed)"
    fi
  done
fi

# ── Summary ───────────────────────────────────────────────────────────────────
echo
echo "── Summary ───────────────────────────────────────────────────────────────"
echo "  Passed: $PASS  Failed: $FAIL  Skipped: $SKIP"
echo

[[ $FAIL -eq 0 ]]
