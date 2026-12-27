#!/bin/bash
set -euo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# Regression test: the plugin hooks work on the checkout the session's
# shell is in. With the shell in a git worktree and CLAUDE_PROJECT_DIR at
# the primary checkout, format-changed.sh took its file list from the
# worktree but formatted the same paths in the primary checkout, rewriting
# another branch's files on every Stop.
#
# A stub gofmt on PATH records every path it formats, so the test needs no
# real formatter.

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
HOOKS="$REPO_ROOT/.claude-plugin/hooks"
PASS=0
FAIL=0

pass() {
    echo "PASS: $1"
    PASS=$((PASS + 1))
}
fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
}
# expect_eq <label> <actual> <expected>
expect_eq() {
    if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (got [$2], expected [$3])"; fi
}
# expect_cmd <label> <command...>
expect_cmd() {
    local label="$1"
    shift
    if "$@"; then pass "$label"; else fail "$label"; fi
}

WORK="$(mktemp -d)"
WORK="$(cd -P "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

g() { git -c commit.gpgsign=false -c user.name=t -c user.email=t@example.invalid "$@"; }

# Stub formatter: logs the absolute path and leaves a marker in the file.
mkdir -p "$WORK/bin"
cat >"$WORK/bin/gofmt" <<'EOF'
#!/bin/bash
for a in "$@"; do
    [[ "$a" == -* ]] && continue
    printf '%s\n' "$a" >>"$FORMAT_LOG"
    printf '// formatted\n' >>"$a"
done
EOF
chmod +x "$WORK/bin/gofmt"
export PATH="$WORK/bin:$PATH"
export FORMAT_LOG="$WORK/format.log"

# Primary checkout with a stub checks runtime that records the project it
# was asked to check.
PRIMARY="$WORK/primary"
mkdir -p "$PRIMARY/.cpf/runtime"
cat >"$PRIMARY/.cpf/runtime/verify.sh" <<'EOF'
#!/bin/bash
printf '%s\n' "$CLAUDE_PROJECT_DIR" >>"$VERIFY_LOG"
exit 0
EOF
export VERIFY_LOG="$WORK/verify.log"
printf 'package main\n' >"$PRIMARY/main.go"
g -C "$PRIMARY" init -q -b main
g -C "$PRIMARY" add -A
g -C "$PRIMARY" commit -q -m init

WT="$PRIMARY/.claude/worktrees/x"
g -C "$PRIMARY" worktree add -q "$WT" -b wt-branch
printf 'func f() {}\n' >>"$WT/main.go"

UNRELATED="$WORK/unrelated"
g init -q "$UNRELATED"

# --- cpf_hook_project_root ---------------------------------------------
root_of() {
    # $1 = CLAUDE_PROJECT_DIR ('' for unset), $2 = cwd, $3 = optional dir arg
    (
        cd "$2"
        if [[ -n "$1" ]]; then export CLAUDE_PROJECT_DIR="$1"; else unset CLAUDE_PROJECT_DIR; fi
        # shellcheck source=../.claude-plugin/hooks/_runtime.sh
        # shellcheck disable=SC1091
        source "$HOOKS/_runtime.sh"
        cpf_hook_project_root ${3:+"$3"}
    )
}

expect_eq "root: shell in a worktree of the project resolves to the worktree" "$(root_of "$PRIMARY" "$WT")" "$WT"
expect_eq "root: shell in the primary of a worktree project resolves to the primary" "$(root_of "$WT" "$PRIMARY")" "$PRIMARY"
expect_eq "root: an unrelated repository falls back to CLAUDE_PROJECT_DIR" "$(root_of "$PRIMARY" "$UNRELATED")" "$PRIMARY"
expect_eq "root: a directory outside any repository falls back to CLAUDE_PROJECT_DIR" "$(root_of "$PRIMARY" "$WORK")" "$PRIMARY"
expect_eq "root: without CLAUDE_PROJECT_DIR the shell's toplevel is used" "$(root_of "" "$WT")" "$WT"
expect_eq "root: a directory argument (post-edit's file) resolves to its checkout" "$(root_of "$PRIMARY" "$PRIMARY" "$WT")" "$WT"

ln -s "$PRIMARY" "$WORK/link"
expect_eq "root: a symlinked CLAUDE_PROJECT_DIR keeps its spelling" \
    "$(root_of "$WORK/link" "$WORK/link")" "$WORK/link"

# A project below the toplevel, with a .cpf of its own.
MONO="$WORK/mono"
mkdir -p "$MONO/svc/.cpf" "$MONO/svc/src" "$MONO/other"
printf '{}\n' >"$MONO/svc/.cpf/policy.json"
printf 'x\n' >"$MONO/svc/src/a" && printf 'x\n' >"$MONO/other/a"
g -C "$MONO" init -q -b main
g -C "$MONO" add -A
g -C "$MONO" commit -q -m init
g -C "$MONO" worktree add -q "$MONO/svc/wt" -b mono-wt
expect_eq "root: a subproject with its own .cpf is the project" "$(root_of "$MONO/svc" "$MONO/svc")" "$MONO/svc"
expect_eq "root: also from a directory inside it" "$(root_of "$MONO/svc" "$MONO/svc/src")" "$MONO/svc"
expect_eq "root: outside the subproject the toplevel is used" "$(root_of "$MONO/svc" "$MONO/other")" "$MONO"
expect_eq "root: in a worktree the same subproject is used" "$(root_of "$MONO/svc" "$MONO/svc/wt/svc/src")" "$MONO/svc/wt/svc"
expect_eq "root: at the worktree's top the worktree is used" "$(root_of "$MONO/svc" "$MONO/svc/wt")" "$MONO/svc/wt"
expect_eq "root: a subdirectory without .cpf resolves to the toplevel" "$(root_of "$MONO/other" "$MONO/other")" "$MONO"

# --- format-changed.sh ---------------------------------------------------
primary_before="$(cat "$PRIMARY/main.go")"
: >"$FORMAT_LOG"
(cd "$WT" && echo '{}' | CLAUDE_PROJECT_DIR="$PRIMARY" bash "$HOOKS/format-changed.sh") >/dev/null 2>&1 || true

expect_eq "format-changed: the primary checkout's copy is untouched" \
    "$(cat "$PRIMARY/main.go")" "$primary_before"
expect_eq "format-changed: the primary checkout stays clean" \
    "$(git -C "$PRIMARY" status --porcelain -- main.go)" ""
expect_eq "format-changed: only the worktree's changed file is formatted" \
    "$(cat "$FORMAT_LOG")" "$WT/main.go"

# A shell outside any repository still formats CLAUDE_PROJECT_DIR's changes.
g -C "$WT" checkout -q -- main.go
printf 'func g() {}\n' >>"$PRIMARY/main.go"
: >"$FORMAT_LOG"
(cd "$WORK" && echo '{}' | CLAUDE_PROJECT_DIR="$PRIMARY" bash "$HOOKS/format-changed.sh") >/dev/null 2>&1 || true
expect_cmd "format-changed: outside a repository, CLAUDE_PROJECT_DIR's changes are formatted" \
    grep -qxF "$PRIMARY/main.go" "$FORMAT_LOG"
g -C "$PRIMARY" checkout -q -- main.go

# --- verify-quality.sh ---------------------------------------------------
: >"$VERIFY_LOG"
(cd "$WT" && echo '{}' | CLAUDE_PROJECT_DIR="$PRIMARY" bash "$HOOKS/verify-quality.sh") >/dev/null 2>&1 || true
expect_eq "verify-quality: checks the worktree the shell is in" \
    "$(cat "$VERIFY_LOG")" "$WT"

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
