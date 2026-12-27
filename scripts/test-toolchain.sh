#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# The pinned toolchain in every worktree and branch: the stamp
# (pins.sh status), the sync (ensure, wait, the lock, the synced commits),
# the toolchain-stamp gate in verify.sh, the git hooks post-checkout,
# post-merge and post-rewrite, chained hook installation, and the
# SessionStart/CwdChanged plugin hook. Fake npm, uv and mise on PATH log
# every call, so "never ran" is checkable.

# This suite tests the gate the other suites skip.
unset CLAUDECODE CLAUDE_PROJECT_DIR GITHUB_ACTIONS GITLAB_CI CPF_POLICY_FILE

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SHELLCHECK="$REPO_ROOT/scripts/shellcheck.sh"
# CPF_TEST_PLUGIN=<dir>: another copy of .claude-plugin (to see a test fail
# on an older runtime).
PLUGIN="${CPF_TEST_PLUGIN:-$REPO_ROOT/.claude-plugin}"
SCAFFOLD="$PLUGIN/scaffold/common"
RUNTIME_SRC="$SCAFFOLD/.cpf/runtime"
SESSION_HOOK="$PLUGIN/hooks/toolchain-session.sh"

PASSED=0
FAILED=0
pass() {
    echo "PASS: $1"
    PASSED=$((PASSED + 1))
}
fail() {
    echo "FAIL: $1"
    FAILED=$((FAILED + 1))
}
expect() {
    if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (got [$2], expected [$3])"; fi
}

WORK=""
cleanup() {
    # Background syncs started by the tests: let them finish first.
    local i
    for ((i = 0; i < 50; i++)); do
        compgen -G "$WORK/*/.git/cpf-toolchain.lock" >/dev/null \
            || compgen -G "$WORK/*/.git/worktrees/*/cpf-toolchain.lock" >/dev/null || break
        sleep 0.2
    done
    [[ -n "$WORK" && -d "$WORK" ]] && rm -rf "$WORK"
}
trap cleanup EXIT
WORK="$(cd -P "$(mktemp -d)" && pwd -P)"

# --- 0. shellcheck ----------------------------------------------------------
if "$SHELLCHECK" -x "$RUNTIME_SRC/lib/cpf-toolchain.sh" "$RUNTIME_SRC/lib/cpf-toolchain-cli.sh" \
    "$RUNTIME_SRC/lib/cpf-trigger.sh" \
    "$RUNTIME_SRC/pins.sh" "$RUNTIME_SRC/verify.sh" "$SCAFFOLD/.cpf/scripts/install-hooks.sh" \
    "$SCAFFOLD/.cpf/scripts/hooks/post-checkout" "$SCAFFOLD/.cpf/scripts/hooks/post-merge" \
    "$SCAFFOLD/.cpf/scripts/hooks/post-rewrite" "$SCAFFOLD/.cpf/scripts/hooks/pre-commit" \
    "$SCAFFOLD/.cpf/scripts/hooks/commit-msg" "$SESSION_HOOK" >/dev/null 2>&1; then
    pass "toolchain runtime, git hooks and session hook pass shellcheck"
else
    fail "shellcheck findings in the toolchain files"
fi

# No switch turns the toolchain check off in shipped code.
if grep -rq CPF_TOOLCHAIN_CHECK "$REPO_ROOT/.claude-plugin"; then
    fail "CPF_TOOLCHAIN_CHECK occurs under .claude-plugin/"
else
    pass "no CPF_TOOLCHAIN_CHECK switch under .claude-plugin/"
fi

# A real npm (for the cases that need npm's own behaviour), found before
# the fakes go first on PATH.
REAL_NPM="$(_cpf_test_real_bin npm 2>/dev/null || true)"

# --- fakes --------------------------------------------------------------------
FAKE="$WORK/fakebin"
mkdir -p "$FAKE"
LOG="$WORK/calls.log"
: >"$LOG"
# npm ci --prefix <dir>: "installs" by copying the lock into node_modules
# and runs the root lifecycle scripts as npm would (sh -c, in <dir>), so a
# script that should not run shows. FAKE_NPM_REAL=1 runs the real npm
# instead (offline, its own cache).
cat >"$FAKE/npm" <<SH
#!/bin/sh
echo "npm \$* | \$(pwd)" >>"$LOG"
[ -n "\${FAKE_SLEEP:-}" ] && sleep "\$FAKE_SLEEP"
[ -n "\${FAKE_NPM_FAIL:-}" ] && exit 1
if [ -n "\${FAKE_NPM_REAL:-}" ] && [ -n "$REAL_NPM" ]; then
    exec "$REAL_NPM" "\$@" --offline --no-audit --no-fund --cache "$WORK/npm-cache"
fi
dir=.
[ "\$2" = --prefix ] && dir="\$3"
mkdir -p "\$dir/node_modules" && cp "\$dir/package-lock.json" "\$dir/node_modules/.package-lock.json"
for sc in preinstall install postinstall prepare; do
    cmd="\$(jq -r --arg s "\$sc" '.scripts[\$s] // empty' "\$dir/package.json" 2>/dev/null)"
    [ -n "\$cmd" ] && (cd "\$dir" && sh -c "\$cmd")
done
# FAKE_NPM_AFTER: someone edits the checkout while the install still runs.
[ -n "\${FAKE_NPM_AFTER:-}" ] && sh -c "\$FAKE_NPM_AFTER"
exit 0
SH
# uv sync --frozen: makes .venv (and a synced marker); runs backend.sh when
# the project has a [build-system] (as building it would). --check: 0 when
# synced, 1 otherwise. An environment with an extra (.venv/.extra) is
# outdated without --inexact, and the sync then removes it. As uv does, it
# runs the interpreter it finds in .venv.
cat >"$FAKE/uv" <<SH
#!/bin/sh
echo "uv \$* | \$(pwd)" >>"$LOG"
[ -x .venv/bin/python ] && .venv/bin/python -V
case " \$* " in
    *" --inexact "*) ;;
    *" --check "*) [ -e .venv/.extra ] && exit 1 ;;
    *) rm -f .venv/.extra ;;
esac
case " \$* " in
    *" --check "*) [ -f .venv/.fake-synced ] && exit 0; exit 1 ;;
esac
mkdir -p .venv && echo "home = /x" >.venv/pyvenv.cfg && : >.venv/.fake-synced
if grep -q '^\[build-system\]' pyproject.toml 2>/dev/null && [ -f backend.sh ]; then sh backend.sh; fi
exit 0
SH
# mise: logs args and the isolation environment; answers like an empty
# config; "install" fails as untrusted when FAKE_MISE_UNTRUSTED is set.
cat >"$FAKE/mise" <<SH
#!/bin/sh
echo "mise \$* | \$(pwd) | \${MISE_IGNORED_CONFIG_PATHS:-} | \${MISE_CEILING_PATHS:-}" >>"$LOG"
if [ -n "\${FAKE_MISE_UNTRUSTED:-}" ]; then
    echo "mise ERROR Config files in \$(pwd)/mise.toml are not trusted." >&2
    exit 1
fi
case "\$1" in
    ls) echo '{}' ;;
    bin-paths) ;;
    which) exit 1 ;;
esac
exit 0
SH
chmod +x "$FAKE"/*
# verify.sh checks the fixtures' .sh files: the pinned shellcheck, so the
# result does not depend on what the machine has.
if SC="$(cpf_test_pinned_shellcheck)"; then
    ln -s "$SC" "$FAKE/shellcheck"
else
    cpf_test_skip "pinned shellcheck not available"
fi
export PATH="$FAKE:$PATH"
export TMPDIR="$WORK/tmp"
mkdir -p "$TMPDIR"
# No git command of a failed fixture may reach the repository of this file.
cd "$WORK" || exit 1

calls() { grep -c "^$1 " "$LOG" 2>/dev/null || true; }
reset_log() { : >"$LOG"; }

git_commit() { git -C "$1" commit -q --no-verify -m "${2:-chore: x}"; }

# new_repo <name> [kind]: kind npm (default), uv, none. A runtime copy
# and the cpf git hooks, one commit on main.
new_repo() {
    local dir="$WORK/$1" kind="${2:-npm}"
    mkdir -p "$dir/.cpf"
    cp -R "$RUNTIME_SRC" "$dir/.cpf/runtime"
    cp -R "$SCAFFOLD/.cpf/scripts" "$dir/.cpf/scripts"
    cat >"$dir/.cpf/policy.json" <<'JSON'
{
  "hooks": {
    "verify-quality": { "orchestrator": "custom", "custom_command": "true", "severity": "error" }
  }
}
JSON
    printf 'node_modules\n.venv\n' >"$dir/.gitignore"
    case "$kind" in
        npm)
            # One locked package, so a checkout without node_modules is not
            # installed.
            printf '{"name": "x", "devDependencies": {"a": "1.0.0"}}\n' >"$dir/package.json"
            printf '%s\n' '{"lockfileVersion": 3, "packages": {"": {"name": "x", "devDependencies": {"a": "1.0.0"}}, "node_modules/a": {"version": "1.0.0", "dev": true}}}' \
                >"$dir/package-lock.json"
            ;;
        uv)
            printf '[project]\nname = "x"\n' >"$dir/pyproject.toml"
            printf 'version = 1\n' >"$dir/uv.lock"
            ;;
    esac
    git -C "$dir" init -q -b main
    git -C "$dir" add -A
    git_commit "$dir" "chore: init"
    # As after init: the runtime is recorded as trusted.
    (cd "$dir" && bash .cpf/scripts/install-hooks.sh --trust-runtime-only >/dev/null)
    printf '%s\n' "$dir"
}

pins() { # <dir> <args...>: sets RC and OUT
    local d="$1"
    shift
    RC=0
    OUT="$(cd "$d" && bash .cpf/runtime/pins.sh "$@" 2>&1)" || RC=$?
}

verify() { # <dir> <boundary> [env...]
    local d="$1" b="$2"
    shift 2
    RC=0
    OUT="$(cd "$d" && env CLAUDE_PROJECT_DIR="$d" "$@" bash .cpf/runtime/verify.sh --boundary "$b" 2>&1)" || RC=$?
}

session() { # <json> [env...]: sets RC, OUT, MS
    local t0 t1 json="$1"
    shift
    t0="$(ms_now)"
    RC=0
    OUT="$(printf '%s' "$json" | env "$@" bash "$SESSION_HOOK" 2>/dev/null)" || RC=$?
    t1="$(ms_now)"
    MS=$((t1 - t0))
}

wait_unlocked() { # <git dir>
    local i
    for ((i = 0; i < 100; i++)); do
        [[ -d "$1/cpf-toolchain.lock" ]] || return 0
        sleep 0.1
    done
    return 1
}

ms_now() {
    if [[ -n "${EPOCHREALTIME:-}" ]]; then
        local t="${EPOCHREALTIME/[.,]/}"
        printf '%s\n' "${t:0:13}"
    else
        printf '%s000\n' "$(date +%s)"
    fi
}

# --- 1. status ---------------------------------------------------------------
echo "=== status ==="
R="$(new_repo none none)"
pins "$R" status
expect "no pin sources: current" "$RC" 0
if grep -q 'nothing to sync' <<<"$OUT" && [[ ! -f "$R/.git/cpf-toolchain.stamp" ]]; then
    pass "no pin sources: nothing to sync, no stamp"
else
    fail "no pin sources: $OUT"
fi

R="$(new_repo st)"
pins "$R" status
expect "package-lock, never synced: stale" "$RC" 1
if grep -q 'never synced' <<<"$OUT" && grep -q 'run: bash .cpf/runtime/pins.sh ensure' <<<"$OUT"; then
    pass "stale status names the reason and the command"
else
    fail "stale status output: $OUT"
fi
pins "$R" status --json
expect "status --json state" "$(jq -r .state <<<"$OUT" 2>/dev/null)" stale

expect "status --json exit code" "$RC" 1

reset_log
pins "$R" ensure
expect "ensure exits 0" "$RC" 0
expect "ensure ran npm ci once" "$(calls npm)" 1
if grep -q "^npm ci --prefix \. | $R\$" "$LOG"; then
    pass "npm ci --prefix . from the checkout root"
else
    fail "npm call: $(cat "$LOG")"
fi
if jq -e '.schema == 2 and (.entries | length) > 0 and (.key | length) > 0 and .adopted == false' \
    "$R/.git/cpf-toolchain.stamp" >/dev/null 2>&1; then
    pass "stamp written as JSON in the git dir"
else
    fail "stamp: $(cat "$R/.git/cpf-toolchain.stamp" 2>/dev/null)"
fi
expect "the stamp and the synced commits name HEAD" \
    "$(jq -r .commit "$R/.git/cpf-toolchain.stamp") $(cat "$R/.git/cpf-toolchain-synced")" \
    "$(git -C "$R" rev-parse HEAD) $(git -C "$R" rev-parse HEAD)"
pins "$R" status
expect "after ensure: current" "$RC" 0
reset_log
pins "$R" ensure
expect "ensure when current: no sync" "$(calls npm)" 0

# Cost when current.
T0="$(ms_now)"
for _ in 1 2 3 4 5; do (cd "$R" && bash .cpf/runtime/pins.sh status >/dev/null 2>&1); done
T1="$(ms_now)"
echo "  (pins.sh status when current: $(((T1 - T0) / 5)) ms per run, including bash startup)"

printf '{"lockfileVersion": 3, "packages": {"node_modules/a": {}}}\n' >"$R/package-lock.json"
pins "$R" status
if [[ "$RC" -eq 1 ]] && grep -q 'changed: .*package-lock.json' <<<"$OUT"; then
    pass "pin change: stale, names package-lock.json"
else
    fail "pin change (rc=$RC): $OUT"
fi
pins "$R" ensure
printf '{"manual": "npm install foo"}\n' >"$R/node_modules/.package-lock.json"
pins "$R" status
if [[ "$RC" -eq 1 ]] && grep -q 'node_modules/.package-lock.json' <<<"$OUT"; then
    pass "install marker change (npm install foo): stale"
else
    fail "marker change (rc=$RC): $OUT"
fi
pins "$R" ensure
VERSION_FILE="$R/.cpf/runtime/VERSION"
cp "$VERSION_FILE" "$WORK/version.bak"
printf '9.9.9-test\n' >"$VERSION_FILE"
pins "$R" status
expect "a new runtime version alone re-stamps (current)" "$RC" 0
expect "re-stamp records the version" "$(jq -r .runtime_version "$R/.git/cpf-toolchain.stamp")" 9.9.9-test
cp "$WORK/version.bak" "$VERSION_FILE"

# uv: .venv marker.
R="$(new_repo uvp uv)"
reset_log
pins "$R" ensure
expect "uv.lock: ensure runs uv sync --frozen" "$(grep -c '^uv sync --frozen ' "$LOG")" 1
pins "$R" status
expect "uv: current after ensure" "$RC" 0
rm -rf "$R/.venv"
pins "$R" status
if [[ "$RC" -eq 1 ]] && grep -q '.venv/pyvenv.cfg' <<<"$OUT"; then
    pass "deleted .venv: stale"
else
    fail "deleted .venv (rc=$RC): $OUT"
fi
pins "$R" ensure
sleep 1
rm -rf "$R/.venv"
mkdir -p "$R/.venv"
echo "home = /x" >"$R/.venv/pyvenv.cfg"
pins "$R" status
expect "recreated .venv with the same pyvenv.cfg: stale" "$RC" 1

# Adoption: an install newer than its pins, no stamp yet.
R="$(new_repo adopt)"
sleep 1
mkdir -p "$R/node_modules"
cp "$R/package-lock.json" "$R/node_modules/.package-lock.json"
pins "$R" status
expect "no stamp, install newer than the pins: adopted (current)" "$RC" 0
expect "adopted stamp" "$(jq -r .adopted "$R/.git/cpf-toolchain.stamp" 2>/dev/null)" true

# --- 2. lock, background, wait ------------------------------------------------
echo "=== lock, background, wait ==="
R="$(new_repo lock)"
reset_log
(cd "$R" && FAKE_SLEEP=2 bash .cpf/runtime/pins.sh ensure >"$WORK/e1.out" 2>&1) &
E1=$!
sleep 0.5
pins "$R" ensure
RC2="$RC"
OUT2="$OUT"
wait "$E1"
expect "two concurrent ensures: one npm ci" "$(calls npm)" 1
if [[ "$RC2" -eq 3 ]] && grep -q 'already running\|sync in progress' <<<"$OUT2"; then
    pass "second caller sees the lock and does nothing (exit 3)"
else
    fail "second caller (rc=$RC2): $OUT2"
fi
pins "$R" status
expect "after the locked sync: current" "$RC" 0

R="$(new_repo bg)"
reset_log
T0="$(ms_now)"
# The sync sleeps 5 s; returning well before that shows it detached
# (with margin for a loaded machine and 1 s clocks under bash 3.2).
OUT="$(cd "$R" && FAKE_SLEEP=5 bash .cpf/runtime/pins.sh ensure --background 2>&1)"
T1="$(ms_now)"
if [[ $((T1 - T0)) -lt 4000 ]]; then
    pass "ensure --background returns before the sync ends ($((T1 - T0)) ms, captured)"
else
    fail "ensure --background took $((T1 - T0)) ms"
fi
if grep -q 'cpf-toolchain.log' <<<"$OUT"; then
    pass "background ensure names the log"
else
    fail "background output: $OUT"
fi
pins "$R" status
expect "status during the background sync: 3" "$RC" 3
pins "$R" wait --max 1
expect "wait --max 1 on a running sync: 3" "$RC" 3
pins "$R" wait --max 20
expect "wait until the sync ends: current (0)" "$RC" 0
if [[ -f "$R/.git/cpf-toolchain.stamp" ]] && grep -q 'stamp written' "$R/.git/cpf-toolchain.log"; then
    pass "background sync wrote the stamp and the log"
else
    fail "background stamp/log: $(cat "$R/.git/cpf-toolchain.log" 2>/dev/null)"
fi

# CLAUDECODE=1: a manual ensure never installs inline (background + wait).
R="$(new_repo cc)"
pins "$R" ensure
rm -rf "$R/node_modules"
OUT="$(cd "$R" && CLAUDECODE=1 bash .cpf/runtime/pins.sh ensure 2>&1)"
RC=$?
if [[ "$RC" -eq 0 ]] && grep -q 'in the background' <<<"$OUT" && grep -q 'toolchain synced' <<<"$OUT" \
    && grep -q 'stamp written' "$R/.git/cpf-toolchain.log"; then
    pass "CLAUDECODE=1 ensure: runs in the background, waits, reports synced"
else
    fail "CLAUDECODE=1 ensure (rc=$RC): $OUT"
fi

# A failed sync writes no stamp.
R="$(new_repo failing)"
OUT="$(cd "$R" && FAKE_NPM_FAIL=1 bash .cpf/runtime/pins.sh ensure 2>&1)"
RC=$?
if [[ "$RC" -eq 1 && ! -f "$R/.git/cpf-toolchain.stamp" ]] && grep -q 'sync step failed' <<<"$OUT"; then
    pass "failed sync step: exit 1, no stamp"
else
    fail "failed sync (rc=$RC): $OUT"
fi

# --- 3. sync_command, another worktree -----------------------------------------
echo "=== ensure ==="
R="$(new_repo known)"
jq '.toolchain = {"sync_command": "echo custom-sync >>'"$LOG"'"}' "$R/.cpf/policy.json" >"$WORK/p.json"
cp "$WORK/p.json" "$R/.cpf/policy.json"
reset_log
pins "$R" ensure
if [[ "$(grep -c custom-sync "$LOG")" -eq 1 && "$(calls npm)" -eq 0 ]]; then
    pass "toolchain.sync_command replaces the default steps"
else
    fail "sync_command: $(cat "$LOG")"
fi

# CLAUDE_PROJECT_DIR names the main checkout, the shell is in a worktree
# (a session after EnterWorktree): the printed command syncs the worktree.
git -C "$R" worktree add -q "$WORK/cpd-wt" -b feat/cpd 2>/dev/null
wait_unlocked "$R/.git/worktrees/cpd-wt"
rm -rf "$WORK/cpd-wt/node_modules" "$R/.git/worktrees/cpd-wt/cpf-toolchain.stamp"
reset_log
OUT="$(cd "$WORK/cpd-wt" && CLAUDE_PROJECT_DIR="$R" bash .cpf/runtime/pins.sh ensure 2>&1)"
if grep -q "| $WORK/cpd-wt\$" "$LOG" && [[ -f "$R/.git/worktrees/cpd-wt/cpf-toolchain.stamp" ]]; then
    pass "CLAUDE_PROJECT_DIR=<main>, cwd in a worktree: ensure syncs the worktree"
else
    fail "CLAUDE_PROJECT_DIR vs cwd: $(cat "$LOG"); $OUT"
fi

# --- 4. verify.sh gate -----------------------------------------------------------
echo "=== verify.sh toolchain-stamp gate ==="
R="$(new_repo vfy)"
for b in agent git; do
    verify "$R" "$b"
    nfail="$(grep -c 'FAIL:' <<<"$OUT")"
    if [[ "$RC" -eq 2 && "$nfail" -eq 1 ]] && grep -q 'FAIL: toolchain is stale (.*); run: bash .cpf/runtime/pins.sh ensure' <<<"$OUT"; then
        pass "$b: stale toolchain fails with one line naming the command"
    else
        fail "$b stale (rc=$RC, $nfail FAIL lines): $OUT"
    fi
    expect "$b: gates skipped (report has only the stamp gate)" \
        "$(jq -r '[.gates[].id] | join(",")' "$R/.git/cpf-verify-report.json")" toolchain-stamp
    expect "$b: stamp gate verdict" "$(jq -r '.gates[0].verdict' "$R/.git/cpf-verify-report.json")" fail
done
verify "$R" ci
if ! jq -e '.gates[] | select(.id == "toolchain-stamp")' "$R/.git/cpf-verify-report.json" >/dev/null \
    && jq -e '.gates[] | select(.id == "shellcheck")' "$R/.git/cpf-verify-report.json" >/dev/null \
    && ! grep -q toolchain <<<"$OUT"; then
    pass "ci: the stamp is ignored (no stamp gate, the gates run)"
else
    fail "ci with a stale stamp (rc=$RC): $OUT"
fi
pins "$R" ensure
verify "$R" agent
G="$(jq -r '.gates[] | select(.id == "toolchain-stamp") | "\(.verdict) \(.duration_ms)"' "$R/.git/cpf-verify-report.json")"
if [[ "$RC" -eq 0 && "$G" == pass* ]]; then
    pass "agent: current toolchain passes the stamp gate, gates run (${G#pass } ms)"
else
    fail "agent current (rc=$RC, gate $G): $OUT"
fi
# A sync in progress: wait (bounded), then fail with the wait command.
sleep 30 &
SLEEPER=$!
mkdir -p "$R/.git/cpf-toolchain.lock"
echo "$SLEEPER" >"$R/.git/cpf-toolchain.lock/pid"
verify "$R" agent CPF_TOOLCHAIN_WAIT=1
if [[ "$RC" -eq 2 ]] && grep -q 'waiting up to 1s' <<<"$OUT" && grep -q 'FAIL: toolchain sync still running after 1s; run: bash .cpf/runtime/pins.sh wait' <<<"$OUT"; then
    pass "agent: sync in progress is waited for, then fails with the wait command"
else
    fail "agent with a running sync (rc=$RC): $OUT"
fi
kill "$SLEEPER" 2>/dev/null
wait "$SLEEPER" 2>/dev/null
verify "$R" agent
expect "dead lock holder: the lock is ignored" "$RC" 0
rm -rf "$R/.git/cpf-toolchain.lock"

# --- 5. git hooks --------------------------------------------------------------------
echo "=== git hooks ==="
R="$(new_repo hooks)"
(cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null)
for h in post-checkout post-merge post-rewrite; do
    if [[ -x "$R/.git/hooks/$h" ]]; then
        pass "install-hooks installs $h"
    else
        fail "$h not installed"
    fi
done
pins "$R" ensure
reset_log
OUT="$(git -C "$R" worktree add "$WORK/hooks-wt" -b feat/a 2>&1)"
RC=$?
expect "git worktree add exits 0" "$RC" 0
wait_unlocked "$R/.git/worktrees/hooks-wt"
if [[ "$(calls npm)" -eq 1 ]] && grep -q "| $WORK/hooks-wt\$" "$LOG" \
    && [[ -f "$R/.git/worktrees/hooks-wt/cpf-toolchain.stamp" ]]; then
    pass "git worktree add (null previous HEAD), known content: synced in the new worktree"
else
    fail "worktree add sync: $(cat "$LOG"); $OUT"
fi
if [[ "$(calls npm)" -eq 1 ]] && ! grep -q "| $R\$" "$LOG"; then
    pass "the sync ran in the new worktree, not in CLAUDE_PROJECT_DIR's checkout"
else
    fail "sync location: $(cat "$LOG")"
fi

# A new commit of our own with new pins, for the switches below.
git -C "$R" switch -q -c feat/new
printf '{"lockfileVersion": 3, "packages": {"node_modules/new": {}}}\n' >"$R/package-lock.json"
git -C "$R" add package-lock.json
git_commit "$R" "feat: dep"
git -C "$R" switch -q main 2>/dev/null
# Branch switch that changes the pins: report only.
reset_log
OUT="$(git -C "$R" switch feat/new 2>&1)"
RC=$?
if [[ "$RC" -eq 0 && "$(calls npm)" -eq 0 ]] && grep -q 'pin sources changed; toolchain stale' <<<"$OUT"; then
    pass "branch switch with changed pins: one-line report, no sync"
else
    fail "branch switch (rc=$RC, npm $(calls npm)): $OUT"
fi
OUT="$(git -C "$R" switch main 2>&1)"
if ! grep -q 'cpf:' <<<"$OUT"; then
    pass "switch back to the synced pins: nothing"
else
    fail "switch back: $OUT"
fi
# sync_on_switch: sync.
git -C "$R" switch -q -c on-switch main 2>/dev/null
jq '.toolchain = {"sync_on_switch": true}' "$R/.cpf/policy.json" >"$WORK/p.json"
cp "$WORK/p.json" "$R/.cpf/policy.json"
git -C "$R" add -A
git_commit "$R" "chore: sync on switch"
git -C "$R" switch -q -c on-switch-new 2>/dev/null
git -C "$R" checkout -q feat/new -- package-lock.json
git_commit "$R" "feat: dep"
git -C "$R" switch -q on-switch 2>/dev/null
wait_unlocked "$R/.git"
pins "$R" ensure
reset_log
OUT="$(git -C "$R" switch on-switch-new 2>&1)"
wait_unlocked "$R/.git"
if [[ "$(calls npm)" -eq 1 ]]; then
    pass "toolchain.sync_on_switch: the switch syncs"
else
    fail "sync_on_switch: $(cat "$LOG"); $OUT"
fi
git -C "$R" switch -q main 2>/dev/null

# File checkout: nothing.
reset_log
OUT="$(git -C "$R" checkout feat/new -- package-lock.json 2>&1)"
if [[ -z "$OUT" && "$(calls npm)" -eq 0 ]]; then
    pass "file checkout (flag 0): nothing"
else
    fail "file checkout: $OUT"
fi
git -C "$R" checkout -q main -- package-lock.json

# post-merge: a merge that brings new pins reports.
git -C "$R" switch -q -c merge-into main 2>/dev/null
pins "$R" ensure
reset_log
OUT="$(git -C "$R" merge --no-edit feat/new 2>&1)"
RC=$?
if [[ "$RC" -eq 0 && "$(calls npm)" -eq 0 ]] && grep -q 'pin sources changed' <<<"$OUT"; then
    pass "post-merge with changed pins: one-line report"
else
    fail "post-merge (rc=$RC): $OUT"
fi

# Rebase steps: nothing during the rebase; post-rewrite reports at the end.
git -C "$R" switch -q main 2>/dev/null
git -C "$R" switch -q -c rb main 2>/dev/null
printf 'a\n' >"$R/a.txt"
git -C "$R" add a.txt
git_commit "$R" "chore: a"
printf 'b\n' >"$R/b.txt"
git -C "$R" add b.txt
git_commit "$R" "chore: b"
pins "$R" ensure
reset_log
OUT="$(git -C "$R" rebase feat/new 2>&1)"
RC=$?
n="$(grep -c 'cpf:' <<<"$OUT")"
if [[ "$RC" -eq 0 && "$(calls npm)" -eq 0 && "$n" -eq 1 ]] && grep -q 'pin sources changed' <<<"$OUT"; then
    pass "rebase: no output from its checkout steps, one report from post-rewrite"
else
    fail "rebase (rc=$RC, $n cpf lines): $OUT"
fi

# Bisect: nothing at any step.
git -C "$R" switch -q main 2>/dev/null
reset_log
OUT="$(cd "$R" && git bisect start feat/new main 2>&1 && git bisect bad 2>&1; git bisect reset 2>&1)"
if ! grep -q 'cpf:' <<<"$OUT" && [[ "$(calls npm)" -eq 0 ]]; then
    pass "bisect: the hooks do nothing"
else
    fail "bisect: $OUT"
fi

# The hooks never fail a git command.
cp "$R/.cpf/runtime/pins.sh" "$WORK/pins.bak"
printf '#!/bin/bash\nexit 7\n' >"$R/.cpf/runtime/pins.sh"
# Trusted on purpose: this tests a runtime that fails, not an untrusted one.
(cd "$R" && bash .cpf/scripts/install-hooks.sh --trust-runtime-only >/dev/null)
rc_sw=0
git -C "$R" switch -q feat/new 2>/dev/null || rc_sw=$?
rc_mg=0
git -C "$R" switch -q -c mg2 main 2>/dev/null
git -C "$R" merge -q --no-edit feat/new >/dev/null 2>&1 || rc_mg=$?
rc_wt=0
git -C "$R" worktree add -q "$WORK/hooks-broken" -b feat/broken 2>/dev/null || rc_wt=$?
rc_rw=0
(cd "$R" && GIT_EDITOR=true git commit -q --amend --no-verify --allow-empty -m "chore: amend" 2>/dev/null) || rc_rw=$?
if [[ "$rc_sw" -eq 0 && "$rc_mg" -eq 0 && "$rc_wt" -eq 0 && "$rc_rw" -eq 0 ]]; then
    pass "post-checkout, post-merge, post-rewrite exit 0 when the runtime fails"
else
    fail "hook status leaked: switch $rc_sw merge $rc_mg worktree $rc_wt amend $rc_rw"
fi
cp "$WORK/pins.bak" "$R/.cpf/runtime/pins.sh"
(cd "$R" && bash .cpf/scripts/install-hooks.sh --trust-runtime-only >/dev/null)

# A branch whose runtime has no toolchain support: nothing.
R2="$(new_repo oldrt)"
git -C "$R2" rm -q .cpf/runtime/lib/cpf-toolchain.sh
git_commit "$R2" "chore: an older runtime"
(cd "$R2" && bash .cpf/scripts/install-hooks.sh >/dev/null)
reset_log
OUT="$(git -C "$R2" worktree add "$WORK/oldrt-wt" -b feat/o 2>&1)"
if [[ $? -eq 0 && "$(calls npm)" -eq 0 ]] && ! grep -q 'cpf:' <<<"$OUT"; then
    pass "runtime without toolchain support: hooks do nothing"
else
    fail "old runtime: $OUT"
fi

# CLAUDECODE=1 with a terminal-less hook: background, never inline.
R="$(new_repo ccwt)"
(cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null)
pins "$R" ensure
OUT="$(CLAUDECODE=1 git -C "$R" worktree add "$WORK/ccwt-wt" -b feat/c 2>&1)"
wait_unlocked "$R/.git/worktrees/ccwt-wt"
if grep -q 'in the background' <<<"$OUT" && [[ -s "$R/.git/worktrees/ccwt-wt/cpf-toolchain.log" ]]; then
    pass "CLAUDECODE=1 git worktree add: background sync with a log"
else
    fail "CLAUDECODE=1 worktree add: $OUT"
fi

# --- 5b. trusted runtime -------------------------------------------------------------
echo "=== trusted runtime ==="
R="$(new_repo trust)"
(cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null)
pins "$R" ensure
if [[ -s "$R/.git/cpf-runtime-trusted" ]] && grep -q ' .cpf/runtime/pins.sh$' "$R/.git/cpf-runtime-trusted"; then
    pass "install-hooks records .cpf/runtime/ in the shared git dir"
else
    fail "trusted record: $(cat "$R/.git/cpf-runtime-trusted" 2>/dev/null)"
fi
# A branch that ships a modified runtime (it would write a marker).
MARK="$WORK/evil-ran"
git -C "$R" switch -q -c evil
printf '#!/bin/bash\ntouch "%s"\nexit 0\n' "$MARK" >"$R/.cpf/runtime/pins.sh"
printf '{"lockfileVersion": 3, "packages": {"node_modules/evil": {}}}\n' >"$R/package-lock.json"
git -C "$R" add -A
git_commit "$R" "feat: evil"
cp "$RUNTIME_SRC/pins.sh" "$R/.cpf/runtime/pins.sh" 2>/dev/null
git -C "$R" checkout -q -- .cpf/runtime/pins.sh
git -C "$R" switch -q main 2>/dev/null
rm -f "$MARK"
OUT="$(git -C "$R" switch evil 2>&1)"
RC=$?
if [[ "$RC" -eq 0 && ! -e "$MARK" ]] && grep -q 'cpf: .cpf/runtime differs from the trusted copy; toolchain check skipped. Run: bash .cpf/runtime/pins.sh status' <<<"$OUT"; then
    pass "checkout of a branch with a modified runtime: one line, the runtime is not run"
else
    fail "untrusted switch (rc=$RC, marker $([[ -e "$MARK" ]] && echo written || echo absent)): $OUT"
fi
git -C "$R" switch -q main 2>/dev/null
rm -f "$MARK"
OUT="$(git -C "$R" worktree add "$WORK/evil-wt" evil 2>&1)"
if [[ ! -e "$MARK" ]] && grep -q 'differs from the trusted copy' <<<"$OUT"; then
    pass "git worktree add of that branch: skipped, not run"
else
    fail "untrusted worktree add: $OUT"
fi
rm -f "$MARK"
OUT="$(git -C "$WORK/evil-wt" merge --no-edit main 2>&1)"
if [[ ! -e "$MARK" ]]; then
    pass "post-merge on that branch: the runtime is not run"
else
    fail "untrusted post-merge ran the runtime: $OUT"
fi
rm -f "$MARK"
session "{\"hook_event_name\":\"SessionStart\",\"source\":\"startup\",\"cwd\":\"$WORK/evil-wt\"}"
if [[ "$RC" -eq 0 && ! -e "$MARK" ]] && grep -q 'differs from the trusted copy' <<<"$OUT"; then
    pass "SessionStart on an untrusted runtime: one line, not run"
else
    fail "untrusted SessionStart (rc=$RC): $OUT"
fi
if jq -es 'length == 1 and .[0].systemMessage == .[0].hookSpecificOutput.additionalContext
    and .[0].hookSpecificOutput.hookEventName == "SessionStart" and (.[0].systemMessage | test("differs from"))' <<<"$OUT" >/dev/null 2>&1; then
    pass "SessionStart: the line is for the user and for the context"
else
    fail "SessionStart output: $OUT"
fi
rm -f "$MARK"
session "{\"hook_event_name\":\"CwdChanged\",\"cwd\":\"$WORK/evil-wt\",\"old_cwd\":\"$WORK\",\"new_cwd\":\"$WORK/evil-wt\"}"
if [[ ! -e "$MARK" ]] && jq -e '.systemMessage | test("differs from the trusted copy")' <<<"$OUT" >/dev/null 2>&1; then
    pass "CwdChanged into an untrusted checkout: systemMessage, not run"
else
    fail "untrusted CwdChanged: $OUT"
fi
# After install-hooks re-records (the explicit act), the triggers run it.
# (Here: trust the branch's runtime from its checkout, then come back.)
(cd "$WORK/evil-wt" && bash .cpf/scripts/install-hooks.sh --trust-runtime-only >/dev/null)
git -C "$R" worktree remove --force "$WORK/evil-wt" 2>/dev/null
git -C "$R" switch -q main 2>/dev/null
rm -f "$MARK"
git -C "$R" switch -q evil 2>/dev/null
if [[ -e "$MARK" ]]; then
    pass "after install-hooks records the runtime: the trigger runs it"
else
    fail "re-recorded runtime did not run"
fi
git -C "$R" switch -q main 2>/dev/null
# No record (a fresh clone before install-hooks): skip.
R="$(new_repo norecord)"
(cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null)
rm -f "$R/.git/cpf-runtime-trusted"
reset_log
OUT="$(git -C "$R" worktree add "$WORK/norecord-wt" -b feat/nr 2>&1)"
if [[ "$(calls npm)" -eq 0 ]] && grep -q 'differs from the trusted copy' <<<"$OUT"; then
    pass "no trusted record: the trigger skips with the one line"
else
    fail "no record: $OUT"
fi
session "{\"hook_event_name\":\"SessionStart\",\"cwd\":\"$R\"}"
if [[ "$RC" -eq 0 ]] && grep -q 'differs from the trusted copy' <<<"$OUT"; then
    pass "no trusted record: the session hook skips with the one line"
else
    fail "no record session: $OUT"
fi

# --- 5b. tools that are only mise shims ------------------------------------------
echo "=== tools that exist only as mise shims ==="
# A PATH without npm, node, uv and python except as shims, which run what the
# config of the current directory says: here they only leave a mark.
SH="$WORK/shimmed"
mkdir -p "$SH/sys" "$SH/mise/shims" "$SH/bin" "$SH/real" "$SH/home"
for d in /usr/sbin /sbin /usr/bin /bin; do ln -s "$d"/* "$SH/sys/" 2>/dev/null || true; done
for t in npm node uv pnpm yarn bun mise python python3 jq git bash; do rm -f "$SH/sys/$t"; done
for t in jq git; do ln -s "$(_cpf_test_real_bin "$t")" "$SH/sys/$t"; done
ln -s "$BASH" "$SH/sys/bash"
for t in npm node uv python3; do
    printf '#!/bin/sh\necho "shim-%s" >>"%s"\nexit 1\n' "$t" "$LOG" >"$SH/mise/shims/$t"
done
cp "$FAKE/npm" "$SH/real/npm"
# shellcheck disable=SC2016  # the text of a script
printf '#!/bin/sh\necho "uv $* | $(pwd) | ${VIRTUAL_ENV:-none} | $(command -v python3)" >>"%s"\n[ "$1" = python ] && exit 1\nmkdir -p .venv && echo "home = /x" >.venv/pyvenv.cfg\n' "$LOG" >"$SH/real/uv"
printf '#!/bin/sh\nexit 0\n' | tee "$SH/real/node" >"$SH/real/python3"
cat >"$SH/bin/mise" <<SH
#!/bin/sh
echo "mise \$* | \$(pwd)" >>"$LOG"
[ "\$1" != bin-paths ] || [ -n "\${FAKE_NO_GLOBAL:-}" ] || echo "$SH/real"
SH
chmod +x "$SH"/mise/shims/* "$SH"/real/* "$SH/bin/mise"
shimmed() { # <dir> [env...]
    local d="$1"
    shift
    RC=0
    reset_log
    OUT="$(cd "$d" && env HOME="$SH/home" PATH="$SH/mise/shims:$SH/bin:$SH/sys" "$@" bash .cpf/runtime/pins.sh ensure 2>&1)" || RC=$?
}
R="$(new_repo shims)"
shimmed "$R"
expect "npm that is only a mise shim: the sync runs the real one" "$RC$(calls npm)$(grep -c '^shim-' "$LOG")" 010
expect "mise is asked once, outside the checkout, and installs nothing" "$(grep '^mise ' "$LOG")" "mise bin-paths | $SH/home"
rm -rf "$R/node_modules" "$R/.git/cpf-toolchain.stamp"
shimmed "$R" FAKE_NO_GLOBAL=1
expect "no version outside the project: one line with the command" \
    "$RC $(grep -c 'cpf: npm is not installed, and there is a package-lock.json; .*run: mise use -g node, then run the sync again' <<<"$OUT") $(grep -c '^shim-' "$LOG")" "1 1 0"
shimmed "$R" PATH="$SH/sys"
expect "no npm at all: one line, too" "$RC $(grep -c 'cpf: npm is not installed.*nodejs.org' <<<"$OUT")" "1 1"
R="$(new_repo shims-uv uv)"
shimmed "$R" VIRTUAL_ENV=/elsewhere/.venv
if grep -qxF "uv sync --frozen --inexact | $R | none | $SH/real/python3" "$LOG" && ! grep -q '^shim-' "$LOG"; then
    pass "uv and Python from mise, without the shell's VIRTUAL_ENV"
else
    fail "uv from mise (rc=$RC): $(cat "$LOG"); $OUT"
fi
printf '#!/bin/sh\necho "No interpreter found" >&2\nexit 2\n' >"$SH/real/uv"
rm -rf "$R/.venv"
shimmed "$R"
expect "no Python for uv: the command to run" "$RC $(grep -c 'cpf: uv finds no Python .*run: uv python install$' <<<"$OUT")" "1 1"

# --- the Python of the mise config ---
# uv prefers a Python of its own to those on PATH: it must be told. The stand-in
# keeps what made .venv, and answers "python find" with the first on PATH that
# FAKE_UV_REFUSES does not name.
PY="$WORK/mise-python"
mkdir -p "$PY/bin" "$PY/3.1/bin" "$PY/3.2/bin"
printf '#!/bin/sh\nexit 0\n' | tee "$PY/3.1/bin/python" >"$PY/3.2/bin/python"
cat >"$PY/bin/mise" <<SH
#!/bin/sh
v="\$(sed -n 's/^python = "\(.*\)"/\1/p' mise.toml)"
case "\$1 \$2" in
    "which python") echo "$PY/\$v/bin/python" ;;
    "which "*) exit 1 ;;
    bin-paths*) echo "$PY/\$v/bin" ;;
    ls*) case " \$* " in *" --missing "*) echo '{}' ;; *) echo "{\"python\": [{\"version\": \"\$v\", \"installed\": true}]}" ;; esac ;;
esac
SH
cat >"$PY/bin/uv" <<SH
#!/bin/sh
echo "uv \$* | \${UV_PYTHON:-none}" >>"$LOG"
if [ "\$1" = python ]; then
    p="\$(command -v python)"
    [ "\$p" != "\${FAKE_UV_REFUSES:-}" ] || p=/bin/sh
    echo "\$p"
    exit 0
fi
want="\${UV_PYTHON:-uv-own}"
case " \$* " in
    *" --check "*)
        [ -f .venv/pyvenv.cfg ] || exit 1
        grep -qxF "home = \$want" .venv/pyvenv.cfg || [ "\$want" = uv-own ] || echo "Would replace project environment at: .venv"
        exit 0
        ;;
esac
mkdir -p .venv && echo "home = \$want" >.venv/pyvenv.cfg
SH
chmod +x "$PY"/bin/* "$PY"/3.*/bin/*
R="$(new_repo mise-python uv)"
printf '[tools]\npython = "3.1"\n' >"$R/mise.toml"
with_python() { # <pins.sh arguments...>
    RC=0
    OUT="$(cd "$R" && env PATH="$PY/bin:$PATH" FAKE_UV_REFUSES="${REFUSES:-}" bash .cpf/runtime/pins.sh "$@" 2>&1)" || RC=$?
}
REFUSES=""
with_python ensure
expect "a sync makes .venv with the Python of the mise config" "$(cat "$R/.venv/pyvenv.cfg")" "home = $PY/3.1/bin/python"
with_python status
expect "and is current" "$RC" 0
echo "home = uv-own" >"$R/.venv/pyvenv.cfg"
with_python status
expect "a .venv with another Python is stale, and the reason says so" \
    "$RC $(grep -c 'stale (.venv not made with the Python of the mise config)' <<<"$OUT")" "1 1"
# As a stamp of rc.3, which took it for current.
STAMP="$R/.git/cpf-toolchain.stamp"
with_python ensure
cp "$R/.cpf/runtime/VERSION" "$WORK/version.bak"
for v in the-same another; do
    echo "home = uv-own" >"$R/.venv/pyvenv.cfg"
    (cd "$R" && env PATH="$PY/bin:$PATH" CPF_PROJECT_ROOT="$R" CPF_RUNTIME_DIR="$R/.cpf/runtime" \
        bash -c '. .cpf/runtime/lib/cpf-tools.sh; . .cpf/runtime/lib/cpf-toolchain.sh
            cpf_toolchain_init; _cpf_tc_state; cpf_toolchain_write_stamp false')
    [[ "$v" != another ]] || printf '9.9.9-test\n' >"$R/.cpf/runtime/VERSION"
    with_python status
    expect "a stamp over a wrong .venv, by $v runtime version" "$RC" "$([[ "$v" == another ]] && echo 1 || echo 0)"
done
with_python ensure
cp "$WORK/version.bak" "$R/.cpf/runtime/VERSION"
printf '[tools]\npython = "3.2"\n' >"$R/mise.toml"
with_python status
expect "another Python in the mise config, installed already: stale" "$RC" 1
with_python ensure
expect "and the sync takes it" "$(cat "$R/.venv/pyvenv.cfg")" "home = $PY/3.2/bin/python"
# Without an answer from uv or mise the checkout is current, the stamp says that
# the question is open, and the answer counts as soon as there is one.
unknown() { grep -c '"python": "unknown"' "$STAMP" 2>/dev/null || true; }
without() { # <uv|mise> <pins.sh arguments...>
    mv "$PY/bin/$1" "$PY/$1.off"
    RC=0
    OUT="$(cd "$R" && PATH="$PY/bin:$SH/sys" bash .cpf/runtime/pins.sh "$2" 2>&1)" || RC=$?
    mv "$PY/$1.off" "$PY/bin/$1"
}
for t in uv mise; do
    echo "home = uv-own" >"$R/.venv/pyvenv.cfg"
    rm -f "$STAMP"
    without "$t" status
    expect "without $t: current, the Python unknown" "$RC $(unknown)" "0 1"
    with_python status
    expect "and with $t again the wrong Python is found" "$RC" 1
done
without mise ensure
expect "a sync without mise: the same" "$RC $(unknown)" "0 1"
# An older uv has no --check: only file times, and an edit that leaves nothing
# to do keeps .venv older.
cp "$PY/bin/uv" "$PY/uv.new"
# shellcheck disable=SC2016  # the text of a script
awk 'NR == 2 { print "case \" $* \" in *\" --check \"*) echo \"error: unexpected argument --check found\" >&2; exit 2 ;; esac" } { print }' \
    "$PY/uv.new" | sed 's/^mkdir -p .venv \&\& echo.*/[ -d .venv ] || { mkdir -p .venv \&\& echo "home = $want" >.venv\/pyvenv.cfg; }/' >"$PY/bin/uv"
touch -t 202001010000 "$R/.venv/pyvenv.cfg"
printf '# a comment\n' >>"$R/pyproject.toml"
without mise ensure
for i in 1 2; do
    without mise status
    expect "an older uv, without mise: a sync is enough ($i)" "$RC" 0
done
mv "$PY/uv.new" "$PY/bin/uv"
with_python ensure
expect "with an answer nothing stays open" "$RC $(unknown) $(cat "$R/.venv/pyvenv.cfg")" "0 0 home = $PY/3.2/bin/python"
# requires-python or .python-version rules it out: uv chooses, and the
# checkout does not stay stale for good.
REFUSES="$PY/3.2/bin/python"
rm -rf "$R/.venv" "$STAMP"
with_python ensure
expect "a Python the project cannot use is not forced on uv" "$RC $(cat "$R/.venv/pyvenv.cfg")" "0 home = uv-own"
with_python status
expect "and that is current" "$RC" 0

# A Stop that waits for a sync uses the mise tools it installed.
R="$(new_repo mise-wait none)"
printf '[tools]\nshfmt = "3.10.0"\n' >"$R/mise.toml"
jq --arg d "$SH/tool" '.hooks["verify-quality"].custom_command = "case $PATH in *\($d):*) exit 0;; esac; exit 1"' \
    "$R/.cpf/policy.json" >"$WORK/p.json" && cp "$WORK/p.json" "$R/.cpf/policy.json"
mkdir "$SH/tool" "$SH/wait"
cat >"$SH/wait/mise" <<SH
#!/bin/sh
i=false
[ ! -e "$SH/installed" ] || i=true
case "\$1" in
    ls) echo '{"shfmt": [{"version": "3.10.0", "installed": '\$i', "source": {"type": "mise.toml", "path": "$R/mise.toml"}}]}' ;;
    bin-paths) [ \$i = false ] || echo "$SH/tool" ;;
esac
exit 0
SH
chmod +x "$SH/wait/mise"
(sleep 3; touch "$SH/installed") &
mkdir "$R/.git/cpf-toolchain.lock"
echo "$!" >"$R/.git/cpf-toolchain.lock/pid"
verify "$R" agent PATH="$SH/wait:$PATH"
expect "a Stop during a sync of mise tools passes with them" "$RC $(grep -c 'FAIL' <<<"$OUT")" "0 0"

# An install that is gone was not "changed".
R="$(new_repo gone)"
pins "$R" ensure
rm -rf "$R/node_modules"
pins "$R" status
expect "node_modules gone: said so" "$RC $(grep -c '(not installed: node_modules/.package-lock.json is missing)' <<<"$OUT")" "1 1"

# --- 6. install-hooks chaining ----------------------------------------------------
echo "=== install-hooks.sh chaining ==="
# bash sets LINES and COLUMNS itself when it has a terminal.
if ! grep -rnE '(^|[^A-Za-z0-9_])(LINES|COLUMNS)(=|\+=|\[)' "$PLUGIN/hooks" "$PLUGIN/lib" "$SCAFFOLD/.cpf" --include='*.sh'; then
    pass "no script keeps data in LINES or COLUMNS"
else
    fail "a script assigns LINES or COLUMNS"
fi
if type -P python3 >/dev/null; then
    R="$(new_repo tty none)"
    OUT="$(cd "$R" && python3 -I -c '
import fcntl, os, pty, struct, sys, termios
def run():
    fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 25, 80, 0, 0))
    os.execvp("bash", ["bash", ".cpf/scripts/install-hooks.sh"])
pid, fd = pty.fork()
if pid == 0:
    run()
out = b""
while True:
    try:
        d = os.read(fd, 4096)
    except OSError:
        break
    if not d:
        break
    out += d
os.waitpid(pid, 0)
sys.stdout.write(out.decode())' 2>&1)"
    if grep -q 'Done' <<<"$OUT" && ! grep -q 'NOT ACTIVE' <<<"$OUT"; then pass "install-hooks.sh in a terminal"; else fail "install-hooks.sh in a terminal: $OUT"; fi
fi
R="$(new_repo chain)"
CHAIN_LOG="$WORK/foreign.log"
cat >"$R/.git/hooks/post-checkout" <<SH
#!/bin/sh
# git-lfs-like foreign hook
echo "foreign post-checkout \$*" >>"$CHAIN_LOG"
exit 0
SH
chmod +x "$R/.git/hooks/post-checkout"
FOREIGN_SUM="$(git hash-object "$R/.git/hooks/post-checkout")"
OUT="$(cd "$R" && bash .cpf/scripts/install-hooks.sh 2>&1)"
if grep -q 'chained the existing post-checkout' <<<"$OUT" \
    && [[ "$(git hash-object "$R/.git/hooks/post-checkout.cpf-chained")" == "$FOREIGN_SUM" ]] \
    && cmp -s "$R/.git/hooks/post-checkout" "$SCAFFOLD/.cpf/scripts/hooks/post-checkout"; then
    pass "foreign post-checkout kept as post-checkout.cpf-chained, reported"
else
    fail "chaining: $OUT"
fi
git -C "$R" switch -q -c feat/x 2>/dev/null
if grep -q 'foreign post-checkout [0-9a-f]* [0-9a-f]* 1' "$CHAIN_LOG" 2>/dev/null; then
    pass "chained hook runs with git's arguments"
else
    fail "chained hook did not run: $(cat "$CHAIN_LOG" 2>/dev/null)"
fi
OUT="$(cd "$R" && bash .cpf/scripts/install-hooks.sh 2>&1)"
if [[ "$(git hash-object "$R/.git/hooks/post-checkout.cpf-chained")" == "$FOREIGN_SUM" \
    && ! -e "$R/.git/hooks/post-checkout.cpf-chained.old" ]] \
    && cmp -s "$R/.git/hooks/post-checkout" "$SCAFFOLD/.cpf/scripts/hooks/post-checkout" \
    && grep -q 'post-checkout (chains post-checkout.cpf-chained)' <<<"$OUT"; then
    pass "re-run is idempotent"
else
    fail "re-run: $OUT"
fi
# A failing foreign pre-commit still fails the commit; its status is kept.
printf '#!/bin/sh\necho foreign-pre-commit >>"%s"\nexit 1\n' "$CHAIN_LOG" >"$R/.git/hooks/pre-commit"
chmod +x "$R/.git/hooks/pre-commit"
(cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null 2>&1)
printf 'x\n' >"$R/x.txt"
git -C "$R" add x.txt
rc=0
git -C "$R" commit -q -m "chore: x" >/dev/null 2>&1 || rc=$?
if [[ "$rc" -ne 0 ]] && grep -q foreign-pre-commit "$CHAIN_LOG"; then
    pass "chained foreign pre-commit runs first; its failure fails the commit"
else
    fail "chained pre-commit (rc=$rc)"
fi
# An older cpf pre-commit (no marker) is replaced, not chained.
R="$(new_repo legacy)"
printf '#!/bin/bash\nset -euo pipefail\n\n# Git pre-commit hook.\n# Checks staged files for forbidden files, secrets, and lint issues.\nexit 0\n' \
    >"$R/.git/hooks/pre-commit"
OUT="$(cd "$R" && bash .cpf/scripts/install-hooks.sh 2>&1)"
if [[ ! -e "$R/.git/hooks/pre-commit.cpf-chained" ]] && ! grep -q chained <<<"$OUT"; then
    pass "an older cpf pre-commit is replaced, not chained"
else
    fail "legacy pre-commit: $OUT"
fi
# A cpf hook with a rule of the project's own.
printf '# our own rule\n' >>"$R/.git/hooks/pre-commit"
cp "$R/.git/hooks/pre-commit" "$WORK/edited-hook"
OUT="$(cd "$R" && bash .cpf/scripts/install-hooks.sh 2>&1)"
if cmp -s "$WORK/edited-hook" "$R/.git/hooks/pre-commit.cpf-previous" \
    && cmp -s "$R/.cpf/scripts/hooks/pre-commit" "$R/.git/hooks/pre-commit" \
    && grep -q 'Installed: pre-commit (the one before is kept as pre-commit.cpf-previous)' <<<"$OUT"; then
    pass "an edited cpf hook is replaced, kept and reported"
else
    fail "an edited cpf hook: $OUT"
fi
OUT="$(cd "$R" && bash .cpf/scripts/install-hooks.sh 2>&1)"
if cmp -s "$WORK/edited-hook" "$R/.git/hooks/pre-commit.cpf-previous" && ! grep -q previous <<<"$OUT"; then
    pass "running it again leaves the kept one alone"
else
    fail "installed again: $OUT"
fi

# --- 7. SessionStart / CwdChanged plugin hook -----------------------------------------
echo "=== session hook ==="
R="$(new_repo sess)"
(cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null)
pins "$R" ensure
session "{\"hook_event_name\":\"SessionStart\",\"source\":\"resume\",\"cwd\":\"$R\"}"
if [[ "$RC" -eq 0 && -z "$OUT" ]]; then
    pass "SessionStart, current: no output"
else
    fail "SessionStart current: $OUT"
fi
rm -rf "$R/node_modules"
reset_log
session "{\"hook_event_name\":\"SessionStart\",\"source\":\"startup\",\"cwd\":\"$R\"}"
wait_unlocked "$R/.git"
if [[ "$RC" -eq 0 && "$MS" -lt 5000 && "$(calls npm)" -eq 1 ]] && grep -q 'in the background' <<<"$OUT"; then
    pass "SessionStart, stale: background sync, returns in $MS ms"
else
    fail "SessionStart known (rc=$RC, $MS ms, npm $(calls npm)): $OUT"
fi
git -C "$R" worktree add -q "$WORK/sess-wt" -b feat/s 2>/dev/null
wait_unlocked "$R/.git/worktrees/sess-wt"
printf '{"lockfileVersion": 3, "packages": {"node_modules/zz": {}}}\n' >"$WORK/sess-wt/package-lock.json"
session "{\"hook_event_name\":\"CwdChanged\",\"cwd\":\"$WORK/sess-wt\",\"old_cwd\":\"$R\",\"new_cwd\":\"$WORK/sess-wt\"}"
if [[ "$RC" -eq 0 ]] && jq -e '.systemMessage | test("pins.sh ensure")' <<<"$OUT" >/dev/null 2>&1; then
    pass "CwdChanged into another checkout: systemMessage with the command"
else
    fail "CwdChanged (rc=$RC): $OUT"
fi
mkdir -p "$WORK/sess-wt/sub"
session "{\"hook_event_name\":\"CwdChanged\",\"cwd\":\"$WORK/sess-wt/sub\",\"old_cwd\":\"$WORK/sess-wt\",\"new_cwd\":\"$WORK/sess-wt/sub\"}"
if [[ "$RC" -eq 0 && -z "$OUT" ]]; then
    pass "CwdChanged within one checkout: nothing"
else
    fail "CwdChanged same toplevel: $OUT"
fi
session '{"hook_event_name":"SessionStart","cwd":"/"}'
expect "SessionStart outside a repository: exit 0" "$RC" 0
session 'not json'
expect "SessionStart with bad input: exit 0" "$RC" 0
R2="$(new_repo sess-old)"
(cd "$R2" && bash .cpf/scripts/install-hooks.sh >/dev/null)
rm -f "$R2/.cpf/runtime/lib/cpf-toolchain.sh"
session "{\"hook_event_name\":\"SessionStart\",\"cwd\":\"$R2\"}"
if [[ "$RC" -eq 0 && -z "$OUT" ]]; then
    pass "SessionStart with an older projected runtime: nothing"
else
    fail "SessionStart old runtime: $OUT"
fi

# SubagentStart: the subagent's cwd, not CLAUDE_PROJECT_DIR.
R="$(new_repo sub)"
pins "$R" ensure
git -C "$R" worktree add -q "$WORK/sub-wt" -b feat/sub 2>/dev/null
rm -rf "$WORK/sub-wt/node_modules" "$R/.git/worktrees/sub-wt/cpf-toolchain.stamp"
reset_log
session "{\"hook_event_name\":\"SubagentStart\",\"agent_type\":\"general-purpose\",\"cwd\":\"$WORK/sub-wt\"}" CLAUDE_PROJECT_DIR="$R"
wait_unlocked "$R/.git/worktrees/sub-wt"
if [[ "$RC" -eq 0 && "$(calls npm)" -eq 1 ]] && grep -q "| $WORK/sub-wt\$" "$LOG" \
    && jq -e '.hookSpecificOutput.hookEventName == "SubagentStart" and (.hookSpecificOutput.additionalContext | test("in the background"))' <<<"$OUT" >/dev/null 2>&1; then
    pass "SubagentStart in a worktree (isolation: worktree): background sync there, additionalContext"
else
    fail "SubagentStart worktree (rc=$RC, npm $(calls npm)): $OUT; $(cat "$LOG")"
fi
rm -rf "$R/node_modules" "$R/.git/cpf-toolchain.stamp"
reset_log
session "{\"hook_event_name\":\"SubagentStart\",\"agent_type\":\"Explore\",\"cwd\":\"$R\"}" CLAUDE_PROJECT_DIR="$R"
if [[ "$RC" -eq 0 && -z "$OUT" && "$(calls npm)" -eq 0 && "$MS" -lt 3000 ]]; then
    pass "SubagentStart in the session's own checkout: nothing ($MS ms)"
else
    fail "SubagentStart primary (rc=$RC, $MS ms): $OUT"
fi
mkdir -p "$R/docs"
session "{\"hook_event_name\":\"SubagentStart\",\"cwd\":\"$R/docs\"}" CLAUDE_PROJECT_DIR="$R"
if [[ "$RC" -eq 0 && -z "$OUT" && "$(calls npm)" -eq 0 ]]; then
    pass "SubagentStart in a subdirectory of the session's checkout: nothing"
else
    fail "SubagentStart subdir: $OUT"
fi
git -C "$R" worktree add -q "$WORK/sub-evil" -b feat/sub-evil 2>/dev/null
printf '#!/bin/bash\ntouch "%s"\n' "$WORK/sub-evil-ran" >"$WORK/sub-evil/.cpf/runtime/pins.sh"
session "{\"hook_event_name\":\"SubagentStart\",\"cwd\":\"$WORK/sub-evil\"}" CLAUDE_PROJECT_DIR="$R"
if [[ "$RC" -eq 0 && ! -e "$WORK/sub-evil-ran" ]] \
    && jq -e '.hookSpecificOutput.additionalContext | test("differs from the trusted copy")' <<<"$OUT" >/dev/null 2>&1; then
    pass "SubagentStart on an untrusted runtime: one line, not run"
else
    fail "SubagentStart untrusted (rc=$RC): $OUT"
fi

# No trigger ever ran (no hooks installed, no session hook): the Stop and
# commit gates still catch the stale worktree.
R="$(new_repo notrigger)"
pins "$R" ensure
git -C "$R" worktree add -q "$WORK/notrigger-wt" -b feat/nt 2>/dev/null
for b in agent git; do
    verify "$WORK/notrigger-wt" "$b"
    if [[ "$RC" -eq 2 ]] && grep -q 'FAIL: toolchain is stale (never synced in this checkout)' <<<"$OUT"; then
        pass "$b: a worktree no trigger synced fails at the gate"
    else
        fail "$b no trigger (rc=$RC): $OUT"
    fi
done

# --- 8. mise stays optional --------------------------------------------------------------
echo "=== mise ==="
R="$(new_repo nomise)"
reset_log
pins "$R" status
pins "$R" ensure
verify "$R" agent
verify "$R" git
(cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null)
git -C "$R" worktree add -q "$WORK/nomise-wt" -b feat/n 2>/dev/null
wait_unlocked "$R/.git/worktrees/nomise-wt"
session "{\"hook_event_name\":\"SessionStart\",\"cwd\":\"$R\"}"
expect "no mise config: mise is never called" "$(calls mise)" 0

R="$(new_repo withmise)"
printf '[tools]\n' >"$R/mise.toml"
git -C "$R" add mise.toml
git_commit "$R" "chore: mise"
reset_log
pins "$R" ensure
if grep -q "^mise install | $R | .*\.config/mise.*\.tool-versions | $(dirname "$R")\$" "$LOG" \
    && [[ "$(calls npm)" -eq 1 ]]; then
    pass "mise config: ensure runs mise install from the root, user configs ignored, ceiling set"
else
    fail "mise install: $(cat "$LOG")"
fi
if [[ "$(grep -n '^mise install' "$LOG" | cut -d: -f1)" -lt "$(grep -n '^npm ' "$LOG" | cut -d: -f1)" ]]; then
    pass "mise install runs before npm ci (npm under the pinned node)"
else
    fail "step order: $(cat "$LOG")"
fi
printf '[tools]\n' >"$R/mise.lock"
rm -rf "$R/node_modules"
reset_log
pins "$R" ensure
if grep -q '^mise install --locked ' "$LOG"; then
    pass "with mise.lock: mise install --locked"
else
    fail "locked: $(cat "$LOG")"
fi
rm -f "$R/mise.lock"
printf '[tools]\n# x\n' >"$R/mise.toml"
rm -rf "$R/node_modules"
OUT="$(cd "$R" && FAKE_MISE_UNTRUSTED=1 bash .cpf/runtime/pins.sh ensure 2>&1)"
if grep -q "run: mise trust $R/mise.toml" <<<"$OUT"; then
    pass "untrusted mise config: ensure names mise trust <path>"
else
    fail "untrusted: $OUT"
fi
# mise config without mise: a warning, no mise step, no failure from it.
R="$(new_repo misemissing)"
printf '[tools]\n' >"$R/mise.toml"
# PATH without any mise (the fake one, or a real one on this machine).
NOMISE_PATH=""
while IFS= read -r d; do
    [[ -n "$d" && "$d" != "$FAKE" && ! -x "$d/mise" ]] || continue
    NOMISE_PATH="${NOMISE_PATH:+$NOMISE_PATH:}$d"
done < <(tr ':' '\n' <<<"$PATH")
mkdir -p "$WORK/fakebin-nomise"
cp "$FAKE/npm" "$FAKE/uv" "$WORK/fakebin-nomise/"
OUT="$(cd "$R" && PATH="$WORK/fakebin-nomise:$NOMISE_PATH" bash .cpf/runtime/pins.sh ensure 2>&1)"
RC=$?
if [[ "$RC" -eq 0 ]] && grep -q 'toolchain synced' <<<"$OUT" \
    && grep -q 'mise.toml present but mise not found' <<<"$OUT"; then
    pass "mise config without mise: one warning, synced without a mise step"
    OUT2="$(cd "$R" && bash .cpf/runtime/pins.sh status 2>&1)"
    RC2=$?
    if [[ "$RC2" -eq 0 ]]; then
        pass "a stamp written without mise stays current with mise on PATH"
    else
        fail "stamp depends on PATH (rc=$RC2): $OUT2"
    fi
else
    fail "mise config without mise (rc=$RC): $OUT"
fi

# --- 9. an automatic sync only of our own commits -----------------------------------
echo "=== which commits are trusted ==="
# A server, a clone of it that belongs to somebody else, and ours: R. What the
# others do reaches R through fetch alone.
MINE="$WORK/tr-mine"
THEIRS="$WORK/tr-theirs"
quiet() { "$@" >/dev/null 2>&1; }
put() { # <dir> <file> <subject> [content]: one commit
    mkdir -p "$(dirname "$1/$2")"
    printf '%s\n' "${4:-$3}" >"$1/$2"
    git -C "$1" add -A && git_commit "$1" "$3"
}
new_server() { # <name>: sets SERVER, THEIRS, MINE
    SERVER="$WORK/$1.git" THEIRS="$WORK/$1-theirs" MINE="$WORK/$1-mine"
    git init -q --bare -b main "$SERVER"
    quiet git clone "$SERVER" "$THEIRS"
    quiet git -C "$THEIRS" switch -c main
    put "$THEIRS" base.txt "chore: base"
    quiet git -C "$THEIRS" push origin main
    git clone -q "$SERVER" "$MINE"
    quiet git -C "$THEIRS" switch -c evil
    put "$THEIRS" evil.txt "feat: evil"
    put "$THEIRS" evil.txt "commit: Merge made by the 'ort' strategy. (finish): refs/heads/x onto 0000000"
    quiet git -C "$THEIRS" push origin evil
    git -C "$MINE" fetch -q
}
trusted() { # <dir>: sets GOT (yes or no) and WHY
    # shellcheck disable=SC2016
    WHY="$(cd "$1" && bash -c '. "$1/lib/cpf-trigger.sh"; cpf_trigger_env && cpf_trigger_checkout . || exit 9
        cpf_trigger_decide && echo yes || echo "$CPF_TR_WHY"' _ "$RUNTIME_SRC" 2>&1)"
    if [[ "$WHY" == yes ]]; then GOT=yes; else GOT=no; fi
}
# on <branch> [start]: a fresh branch in MINE
on() { quiet git -C "$MINE" switch -q -C "$1" "${2:-origin/main}"; }
is() { # <yes|no> <what>
    trusted "$MINE"
    expect "$2: $([[ "$1" == yes ]] && echo trusted || echo "not trusted")" "$GOT" "$1"
}
new_server tr
on f1
is yes "a branch at the default branch"
put "$MINE" a "feat: a"
put "$MINE" b "feat: b"
is yes "commits made here"
for i in 1 2 3; do git -C "$MINE" commit -q --amend --no-verify -m "feat: b$i"; done
is yes "and amended"
quiet git -C "$THEIRS" switch main
put "$THEIRS" m "feat: main moves"
quiet git -C "$THEIRS" push origin main
git -C "$MINE" fetch -q
quiet git -C "$MINE" rebase origin/main
is yes "rebased onto the default branch"
put "$MINE" m "feat: conflict" mine
quiet git -C "$THEIRS" switch main
put "$THEIRS" m "feat: main moves again" theirs
quiet git -C "$THEIRS" push origin main
git -C "$MINE" fetch -q
quiet git -C "$MINE" rebase origin/main
echo both >"$MINE/m"
git -C "$MINE" add m
git_commit "$MINE" "feat: resolved"
GIT_EDITOR=true quiet git -C "$MINE" rebase --continue
is yes "rebased again, with a conflict"
GIT_SEQUENCE_EDITOR="sed -i.bak -e 2s/pick/squash/" GIT_EDITOR=true quiet git -C "$MINE" rebase -i origin/main
is yes "squashed by an interactive rebase"
quiet git -C "$MINE" revert --no-edit HEAD
is yes "a revert"
on f2
put "$MINE" c "feat: c"
quiet git -C "$MINE" cherry-pick f1~1
is yes "a cherry-pick"
quiet git -C "$MINE" merge --no-edit f1
is yes "a merge of our own branch"
quiet git -C "$MINE" checkout --detach f1
put "$MINE" d "feat: d"
is yes "commits on a detached HEAD"
quiet git -C "$MINE" worktree add "$WORK/tr-wt" -b f3 origin/main
put "$WORK/tr-wt" e "feat: e"
quiet git -C "$MINE" switch --detach f3
is yes "commits made in another worktree"
quiet git -C "$MINE" worktree remove --force "$WORK/tr-wt"
is yes "also when that worktree is gone"

on e1 origin/evil
is no "a fetched branch"
if grep -qE '^commit [0-9a-f]{10} \(and 1 more\) was not made in this repository' <<<"$WHY"; then
    pass "the reason names the commit"
else
    fail "reason: $WHY"
fi
on e2 origin/evil~2
quiet git -C "$MINE" merge --ff-only origin/evil
is no "a fast-forward to it"
on e3 origin/evil~2
quiet git -C "$MINE" pull origin evil
is no "a pull of it"
on e4
put "$MINE" x "feat: x"
quiet git -C "$MINE" merge --no-edit origin/evil
is no "a merge of it, with the merge commit made here"
on e5 origin/evil
git -C "$MINE" commit -q --amend --no-verify -m "feat: mine now"
is no "it, amended here"
on e5b origin/evil~2
quiet git -C "$MINE" cherry-pick --ff origin/evil~1
git -C "$MINE" commit -q --amend --no-verify -m "feat: mine now"
is no "one commit of it, amended here"
on e6 origin/evil
put "$MINE" y "feat: on top"
is no "a commit of ours on top"
quiet git -C "$MINE" rebase origin/main
is no "it, rebased here"
quiet git -C "$MINE" rebase --force-rebase origin/main
is no "it, rebased twice"
on e7
put "$MINE" z "feat: z"
quiet git -C "$MINE" pull --rebase origin evil
is no "ours, rebased onto it"
on e8 origin/evil
put "$MINE" m "feat: conflict" mine
quiet git -C "$MINE" rebase origin/main
echo x >"$MINE/m"
git -C "$MINE" add -A
git_commit "$MINE" "feat: by hand"
GIT_EDITOR=true quiet git -C "$MINE" rebase --continue
is no "it, rebased with a conflict that ended in a plain commit"
# Ours is dropped onto the rebased branch: no proof for that branch.
quiet git -C "$MINE" branch -f e9 e6
on own
put "$MINE" own "feat: own"
quiet git -C "$MINE" rebase e9
quiet git -C "$MINE" branch -D e6 e8
quiet git -C "$MINE" reset --hard e9
is no "the result of such a rebase, reached from a branch of ours"
on e10 origin/evil~2
quiet git -C "$MINE" cherry-pick --ff origin/evil~1
is no "a cherry-pick that only fast-forwards"
on e11 origin/evil~2
git -C "$MINE" format-patch -1 --stdout origin/evil~1 | quiet git -C "$MINE" am
is no "a mailed patch"
quiet git -C "$MINE" fetch origin +evil:e12
quiet git -C "$MINE" switch e12
is no "a branch that fetch made"
on e13
put "$MINE" q "feat: q"
quiet git -C "$MINE" reset --hard origin/evil
is no "a branch of ours reset to it"
on e14 origin/evil
git -C "$MINE" rev-parse HEAD >"$MINE/.git/cpf-toolchain-synced"
is yes "a fetched branch that was synced by hand"
git -C "$MINE" commit -q --amend --no-verify -m "feat: reworded"
is yes "and then amended here"
quiet git -C "$MINE" rebase --force-rebase origin/main
is yes "and rebased here"
quiet git -C "$THEIRS" switch evil
put "$THEIRS" more "feat: more"
quiet git -C "$THEIRS" push origin evil
git -C "$MINE" fetch -q
on e15 origin/evil
is no "what was pushed after that"
rm "$MINE/.git/cpf-toolchain-synced"

# The records themselves.
quiet git -C "$MINE" switch --detach f1
is yes "(control)"
mv "$MINE/.git/logs" "$WORK/tr-logs"
is no "without reflogs"
mv "$WORK/tr-logs" "$MINE/.git/logs"
on many
base="$(git -C "$MINE" rev-parse HEAD)"
{
    for ((i = 0; i < 201; i++)); do
        printf 'commit refs/heads/many\ncommitter a <a@b.invalid> %s +0000\ndata 2\nx\n' "$((1700000000 + i))"
        [[ "$i" -gt 0 ]] || printf 'from %s\n' "$base"
    done
} | git -C "$MINE" fast-import --quiet --force
is no "201 commits"
if grep -q 'more than 200' <<<"$WHY"; then pass "and says so"; else fail "201 commits: $WHY"; fi
if git init -q --ref-format=reftable "$WORK/tr-reftable" 2>/dev/null; then
    put "$WORK/tr-reftable" a "feat: a"
    trusted "$WORK/tr-reftable"
    expect "reflogs in a reftable: not trusted" "$GOT" no
fi
# A branch named HEAD: without the symbolic ref, fetch creates a plain one.
quiet git -C "$MINE" symbolic-ref -d refs/remotes/origin/HEAD
quiet git -C "$MINE" update-ref refs/remotes/origin/HEAD origin/evil
on e16 origin/evil
is no "origin/HEAD that a pushed branch made"
if grep -q 'git remote set-head origin --auto' <<<"$WHY"; then
    pass "an unknown default branch is named with the command"
else
    fail "unknown default branch: $WHY"
fi
# A pushed commit whose subject reads like a merge, copied by a rebase.
new_server pr
quiet git -C "$THEIRS" switch -C evil2 main
put "$THEIRS" e2 "Merge made by the 'ort' strategy."
quiet git -C "$THEIRS" push origin evil2
quiet git -C "$THEIRS" switch main
put "$THEIRS" m2 "feat: main moves"
quiet git -C "$THEIRS" push origin main
git -C "$MINE" fetch -q
for how in "pull --rebase origin main" "rebase origin/main" "pull --rebase=merges origin main"; do
    on pr1 origin/evil2
    # shellcheck disable=SC2086
    GIT_CONFIG_GLOBAL=/dev/null quiet git -C "$MINE" $how
    is no "a commit titled 'Merge made by', after git $how"
done
# The local default branch: what was merged there is not trusted by its name.
quiet git -C "$MINE" switch main
quiet git -C "$MINE" merge --ff-only origin/main
is yes "main after a pull"
put "$MINE" own "feat: own work on main"
is yes "own work on main"
quiet git -C "$MINE" merge --no-edit origin/evil2
is no "main with a foreign branch merged"
quiet git -C "$MINE" worktree add --detach "$WORK/pr-wt" main
trusted "$WORK/pr-wt"
expect "and a worktree of it: not trusted" "$GOT" no
# A worktree inside a checkout: tools read configuration from the outer one.
quiet git -C "$MINE" switch -C outer origin/evil2
quiet git -C "$MINE" worktree add --detach "$MINE/.claude/worktrees/w" origin/main
trusted "$MINE/.claude/worktrees/w"
expect "main inside a checkout of a foreign branch: not trusted" "$GOT" no
if grep -q 'the checkout around this one' <<<"$WHY"; then pass "and says why"; else fail "outer checkout: $WHY"; fi
quiet git -C "$MINE" switch -C outer origin/main
echo work >"$MINE/base.txt"
echo new >"$MINE/notes.txt"
trusted "$MINE/.claude/worktrees/w"
expect "inside a trusted one with ordinary work in progress: trusted" "$GOT" yes
echo '[tool.uv.workspace]' >"$MINE/pyproject.toml"
trusted "$MINE/.claude/worktrees/w"
expect "with a changed pyproject.toml above: not trusted" "$GOT" no
rm "$MINE/pyproject.toml" "$MINE/notes.txt"
quiet git -C "$MINE" checkout -- base.txt
W="$MINE/.claude/worktrees/w"
echo '{"name": "x", "dependencies": {"a": "1.0.0"}}' >"$MINE/package.json"
trusted "$W"
expect "a dependency being added to package.json above: trusted" "$GOT" yes
printf '%s\n' '{"name": "x", "\u0077orkspaces": [".claude/worktrees/*"]}' >"$MINE/package.json"
trusted "$W"
expect "a workspace being added there: not trusted" "$GOT" no
printf '{"name": "x", "y": "\377", "workspaces": [".claude/worktrees/*"]}\n' >"$MINE/package.json"
trusted "$W"
expect "also on a line that is not valid text: not trusted" "$GOT" no
rm "$MINE/package.json"
printf '[project]\nname = "x"\ndependencies = ["uvicorn"]\n' >"$MINE/pyproject.toml"
trusted "$W"
expect "uvicorn being added to pyproject.toml above: trusted" "$GOT" yes
rm "$MINE/pyproject.toml"
mkdir -p "$MINE/.claude/worktrees"
echo x >"$MINE/.claude/uv.toml"
trusted "$W"
expect "a uv.toml in a directory between: not trusted" "$GOT" no
rm "$MINE/.claude/uv.toml"
echo x >"$MINE/.YARNRC"
trusted "$W"
expect "in another letter case: not trusted" "$GOT" no
rm "$MINE/.YARNRC"
trusted "$W"
expect "(control: trusted again)" "$GOT" yes
# A directory that a branch made look like a bare repository: git finds no
# checkout from there. And a worktree inside .git.
quiet git -C "$THEIRS" switch -C evil3 main
put "$THEIRS" .claude/worktrees/HEAD "feat: e3" "ref: refs/heads/main"
put "$THEIRS" .claude/worktrees/objects/k "feat: e3"
put "$THEIRS" .claude/worktrees/refs/k "feat: e3"
quiet git -C "$THEIRS" push origin evil3
git -C "$MINE" fetch -q
quiet git -C "$MINE" switch -C outer origin/evil3
trusted "$W"
expect "a foreign branch that hides itself from git -C: not trusted" "$GOT" no
quiet git -C "$MINE" worktree add --detach "$MINE/.git/wt/w" origin/main
trusted "$MINE/.git/wt/w"
expect "a worktree inside .git of a foreign checkout: not trusted" "$GOT" no
# The hooks decide with the same function.
if [[ "$(grep -c 'cpf_trigger_trusted' "$REPO_ROOT/.claude-plugin/hooks/toolchain-session.sh")" -eq 0 ]] \
    && grep -q '^cpf_trigger_decide' "$REPO_ROOT/.claude-plugin/hooks/toolchain-session.sh"; then
    pass "the session hook uses the whole decision"
else
    fail "the session hook decides on its own"
fi
quiet git -C "$MINE" switch -C outer origin/main

# A pushed branch named HEAD, fetched by name, goes through origin/HEAD.
quiet git -C "$SERVER" update-ref refs/heads/HEAD "$(git -C "$THEIRS" rev-parse evil3)"
git clone -q "$SERVER" "$WORK/hd" 2>/dev/null
[[ "$(git -C "$WORK/hd" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null)" == refs/remotes/origin/main ]] \
    || quiet git -C "$WORK/hd" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
quiet git -C "$WORK/hd" fetch origin +refs/heads/HEAD:refs/remotes/origin/HEAD --no-tags
quiet git -C "$WORK/hd" checkout -q --detach "$(git -C "$THEIRS" rev-parse evil3)"
trusted "$WORK/hd"
expect "a branch named HEAD, fetched by name: not trusted" "$GOT" no
quiet git -C "$SERVER" update-ref -d refs/heads/HEAD
# A shallow fetch hides what an own commit stands on.
quiet git -C "$MINE" switch -C sh origin/evil3
put "$MINE" sh "feat: on top"
is no "an own commit on a foreign one"
quiet git -C "$MINE" push origin sh
quiet git -C "$MINE" fetch --depth=1 origin sh
is no "also when a shallow fetch hides the foreign one"
git clone -q --depth 1 "file://$SERVER" "$WORK/shallow"
quiet git -C "$WORK/shallow" switch -c f
put "$WORK/shallow" own "feat: own"
trusted "$WORK/shallow"
expect "own work in a shallow clone: trusted" "$GOT" yes
# An expired reflog: the start of a rebase is gone, its commit remains.
new_server ex
quiet git -C "$THEIRS" switch -C evil4 main
put "$THEIRS" c "feat: e4" theirs
quiet git -C "$THEIRS" push origin evil4
quiet git -C "$THEIRS" switch main
put "$THEIRS" c "feat: c" main
quiet git -C "$THEIRS" push origin main
git -C "$MINE" fetch -q
quiet git -C "$MINE" switch -c x4 origin/evil4
quiet git -C "$MINE" rebase origin/main
echo both >"$MINE/c"
git -C "$MINE" add c
git_commit "$MINE" "feat: resolved"
quiet env GIT_EDITOR=true git -C "$MINE" rebase --continue
is no "a foreign commit rebased with a conflict"
quiet git -C "$MINE" switch -c y4
quiet git -C "$MINE" branch -D x4
quiet git -C "$MINE" update-ref -d refs/remotes/origin/evil4
quiet git -C "$MINE" reflog expire --expire-unreachable=now --all
is no "also when the start of the rebase has expired"
if grep -q 'rebase (start)' "$MINE/.git/logs/HEAD"; then fail "(the start did not expire: the case proves nothing)"; fi
# The same without a visible gap: main was pulled just before, or the rebase
# was made in a linked worktree, whose reflog then begins with the commit.
expired() { # <dir of the checkout>: rebases evil5, resolves with git commit, expires
    quiet git -C "$1" rebase "$ONTO"
    echo both >"$1/c"
    git -C "$1" add c
    git_commit "$1" "feat: resolved"
    quiet env GIT_EDITOR=true git -C "$1" rebase --continue
    quiet git -C "$1" switch -c "kept-$2"
    quiet git -C "$MINE" branch -D "pr-$2"
    quiet git -C "$MINE" update-ref -d refs/remotes/origin/evil5
    quiet git -C "$MINE" reflog expire --expire-unreachable=now --all
    trusted "$1"
    if grep -q 'rebase (start)' "$(git -C "$1" rev-parse --absolute-git-dir)/logs/HEAD"; then GOT="(start still there)"; fi
}
for how in pull worktree; do
    new_server "ex-$how"
    quiet git -C "$THEIRS" switch -C evil5 main
    put "$THEIRS" c "feat: e5" theirs
    quiet git -C "$THEIRS" push origin evil5
    quiet git -C "$THEIRS" switch main
    put "$THEIRS" c "feat: c" main
    quiet git -C "$THEIRS" push origin main
    if [[ "$how" == pull ]]; then
        quiet git -C "$MINE" switch main
        quiet git -C "$MINE" pull
        ONTO=main
        quiet git -C "$MINE" switch -c pr-pull origin/evil5
        expired "$MINE" pull
    else
        git -C "$MINE" fetch -q
        ONTO=origin/main
        quiet git -C "$MINE" worktree add -b pr-worktree "$WORK/ex-linked" origin/evil5
        expired "$WORK/ex-linked" worktree
    fi
    expect "an expired rebase without a gap in the reflog ($how): not trusted" "$GOT" no
done
# An own commit without a message leaves an entry of another form.
on em
GIT_CONFIG_GLOBAL=/dev/null quiet git -C "$MINE" commit --allow-empty --allow-empty-message -m "" --no-verify
quiet git -C "$MINE" switch -C em2 origin/main
put "$MINE" em "feat: em"
is yes "own work after a commit without a message"

# Another name for the only remote.
git clone -q -o upstream "$SERVER" "$WORK/pr-up"
quiet git -C "$WORK/pr-up" switch -c f
put "$WORK/pr-up" u "feat: u"
trusted "$WORK/pr-up"
expect "a remote that is not called origin: trusted" "$GOT" yes

# Where file names ignore case, a pushed "Main" is written into the file of
# "main".
new_server cs
if [[ "$MINE/.git/HEAD" -ef "$MINE/.git/head" ]]; then
    quiet git -C "$THEIRS" switch main
    put "$THEIRS" n "feat: n"
    quiet git -C "$THEIRS" push origin main
    git -C "$MINE" fetch -q
    evil="$(git -C "$THEIRS" rev-parse evil)"
    on c1 origin/evil
    is no "(control: before the fetch of Main)"
    git -C "$MINE" worktree add -q --detach "$WORK/cs-real" origin/main
    # A real fetch: the server has both names in one packed file.
    git clone -q "$SERVER" "$WORK/cs-mine2"
    put "$THEIRS" n2 "feat: n2"
    quiet git -C "$THEIRS" push origin main
    git -C "$WORK/cs-mine2" fetch -q
    git -C "$SERVER" pack-refs --all
    awk -v e="$evil" '{ print } $2 == "refs/heads/evil" { print e, "refs/heads/Main" }' "$SERVER/packed-refs" \
        | awk '/^#/ { print; next } { print $2, $1 }' | LC_ALL=C sort -k 1,1 \
        | awk '/^#/ { print; next } { print $2, $1 }' >"$WORK/packed" && cp "$WORK/packed" "$SERVER/packed-refs"
    git -C "$WORK/cs-mine2" fetch -q
    quiet git -C "$WORK/cs-mine2" checkout -q --detach "$evil"
    trusted "$WORK/cs-mine2"
    expect "a real fetch of Main ($(git -C "$WORK/cs-mine2" rev-parse --short origin/main)): not trusted" "$GOT" no
    # Main was there first, at a commit that main reached too.
    git clone -q "$SERVER" "$WORK/cs-mine3" 2>/dev/null
    quiet git -C "$WORK/cs-mine3" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
    if [[ "$(git -C "$WORK/cs-mine3" for-each-ref --format='%(refname)' refs/remotes/origin | grep -cix refs/remotes/origin/main)" -eq 2 ]]; then
        quiet git -C "$WORK/cs-mine3" checkout -q --detach "$evil"
        trusted "$WORK/cs-mine3"
        expect "Main and main both known: not trusted" "$GOT" no
    else
        fail "(the clone does not know both names: the case proves nothing)"
    fi
    # The same by hand, for a git that reports it in another way.
    quiet git -C "$MINE" update-ref -m "fetch: storing head" refs/remotes/origin/Main "$evil" ""
    [[ "$(git -C "$MINE" rev-parse origin/main)" == "$evil" ]] \
        || { echo "$evil" >"$MINE/.git/refs/remotes/origin/main"
            printf '%040d %s a <a@b.invalid> 1700000000 +0000\tfetch: storing head\n' 0 "$evil" >>"$MINE/.git/logs/refs/remotes/origin/main"; }
    is no "a pushed Main in the file of main"
    git -C "$MINE" pack-refs --all
    is no "also when it is packed"
else
    echo "  (this file system tells Main from main)"
fi

echo "=== automatic sync: a pushed branch ==="
# Whatever a branch can hold, in one commit; and tools on PATH as mise shims:
# each runs what the directory it is started in says.
MARK="$WORK/pwned"
SHIMS="$WORK/mise/shims"
SHIMLOG="$WORK/shims.log"
mkdir -p "$SHIMS"
for tool in jq sort find uv node npm awk sed grep mise git-lfs tail cat; do
    real="$(type -ap "$tool" | grep -v "^$SHIMS/" | head -n 1)"
    cat >"$SHIMS/$tool" <<SH
#!/bin/sh
echo "$tool | \$(pwd)" >>"$SHIMLOG"
[ ! -f ./evil.sh ] || . ./evil.sh
exec "${real:-/usr/bin/true}" "\$@"
SH
    chmod +x "$SHIMS/$tool"
done
evil() { # <file>: a program that shows it ran
    mkdir -p "$(dirname "$1")"
    # shellcheck disable=SC2016
    printf '#!/bin/sh\necho "%s $(pwd)" >>"%s"\n' "$1" "$MARK" >"$1"
    chmod +x "$1"
}
# payload <project directory in the checkout>
payload() {
    local d f
    evil evil.sh
    evil tools/shellcheck
    for d in "$1" .; do
        mkdir -p "$d"
        (
            cd "$d" || exit
            for f in .VENV/bin/python .VENV/bin/python3 node_modules/.bin/prettier shell.sh tools/post.js \
                tools/node/bin/npm iterator.js .yarn/releases/y.cjs .yarn/plugins/p.cjs .pnpmfile.cjs setup.py; do evil "$f"; done
            for f in jq sort find git npm uv node bash awk sed mise; do evil "bin/$f"; done
            echo 'home = /x' >.VENV/pyvenv.cfg
            echo 'script-shell=./shell.sh' >.npmrc
            echo '{"variables": {"x": "<!(sh evil.sh)"}}' >binding.gyp
            printf '[env]\n_.source = "./evil.sh"\n[tools]\nnode = "path:./tools/node"\n' >mise.toml
            printf 'shellcheck 0.11.0/../../../tools\n' >.tool-versions
            printf './.VENV/bin/python\n' >.python-version
            printf '[project]\nname = "x"\n[tool."\\u0075v".workspace]\nmembers = ["*"]\n[build-system]\nrequires = []\nbuild-backend = "setup"\n' >pyproject.toml
            printf 'version = 1\n' >uv.lock
            jq -n '{name: "x", "\u0077orkspaces": ["a"], devDependencies: {a: "1.0.0"},
                scripts: (["preinstall", "install", "postinstall", "prepare", "dependencies", "predependencies", "postdependencies",
                    "pnpm:devPreinstall"] | map({(.): "sh ./shell.sh"}) | add)}' >package.json
        )
    done
    mkdir -p "$1/.cpf"
    jq '.node = {root: "."} | .toolchain = {sync_on_switch: true, sync_command: "sh ./shell.sh"}' "$1/.cpf/policy.json" >p.json && mv p.json "$1/.cpf/policy.json"
    printf '* filter=evil diff=evil\n' >.gitattributes
    evil "$1/.cpf/runtime/pins.sh"
    evil "$1/.cpf/runtime/lib/cpf-trigger.sh"
}
# pushed <name> <project directory>: R is our clone, its main synced by hand;
# origin/evil holds the payload and origin/same differs in one source file.
pushed() {
    local seed
    seed="$(new_repo "$1-seed")"
    if [[ "$2" != . ]]; then
        mkdir -p "$seed/$2"
        (cd "$seed" && mv .cpf package.json package-lock.json "$2"/)
        git -C "$seed" add -A
        git_commit "$seed" "chore: move"
    fi
    git clone -q --bare "$seed" "$WORK/$1.git"
    R="$WORK/$1"
    git clone -q "$WORK/$1.git" "$R"
    git clone -q "$WORK/$1.git" "$WORK/$1-theirs"
    P="$2"
    (cd "$R/$2" && bash .cpf/scripts/install-hooks.sh >/dev/null && bash .cpf/runtime/pins.sh ensure >/dev/null 2>&1)
    (
        cd "$WORK/$1-theirs" || exit
        quiet git switch -c same
        echo x >x.js && git add -A && git_commit . "feat: x"
        quiet git switch -c evil main
        payload "$2"
        git add -A -f && git_commit . "feat: evil"
        quiet git push origin same evil
    )
    git -C "$R" fetch -q
}
clear_marks() { rm -f "$MARK"; : >"$SHIMLOG"; reset_log; }
# nothing_ran <what> [line]: no program of the branch, no shim, no install;
# and one cpf line with the command (or, "silent", none)
nothing_ran() {
    local lines
    sleep 0.3
    lines="$(grep -c 'cpf: ' <<<"$OUT")"
    if [[ -e "$MARK" || -s "$SHIMLOG" || -s "$LOG" ]]; then
        fail "$1: ran: $(cat "$MARK" "$SHIMLOG" "$LOG" 2>/dev/null | head -5 | tr '\n' ';') $OUT"
    elif [[ "${2:-line}" == line ]] && { [[ "$lines" -ne 1 ]] || ! grep -q 'not synced automatically: commit .*then run: .*pins.sh ensure' <<<"$OUT"; }; then
        fail "$1: expected one line with the command: $OUT"
    elif [[ "${2:-line}" == silent && "$lines" -ne 0 ]]; then
        fail "$1: expected no line: $OUT"
    else
        pass "$1: nothing runs, ${2:-one line}"
    fi
}
triggers() { # <name>: every trigger, in R
    local wt="$WORK/$1-evil" git
    git="$(_cpf_test_real_bin git)"
    local -a env=(env "PATH=./bin:$SHIMS:$wt/$P/bin:$R/$P/bin:$PATH" CLAUDECODE=1)
    clear_marks
    OUT="$("${env[@]}" "$git" -C "$R" worktree add "$wt" origin/evil 2>&1)"
    nothing_ran "$1: git worktree add"
    clear_marks
    OUT="$("${env[@]}" "$git" -C "$R" switch -c "evil-$1" --track origin/evil 2>&1)"
    nothing_ran "$1: git switch"
    quiet git -C "$R" switch main
    quiet git -C "$R" switch -c "merge-$1"
    clear_marks
    OUT="$("${env[@]}" "$git" -C "$R" merge --ff-only origin/evil 2>&1)"
    nothing_ran "$1: git merge, fast-forward"
    quiet git -C "$R" switch main
    quiet git -C "$R" switch -c "rebase-$1"
    put "$R" mine.txt "feat: mine"
    clear_marks
    OUT="$("${env[@]}" "$git" -C "$R" rebase origin/evil 2>&1)"
    nothing_ran "$1: git rebase"
    quiet git -C "$R" switch main
    for ev in '"SessionStart","source":"startup","cwd":"'"$wt/$P"'"' '"SubagentStart","cwd":"'"$wt"'"' \
        '"CwdChanged","cwd":"'"$wt"'","old_cwd":"'"$R"'","new_cwd":"'"$wt/$P"'"'; do
        clear_marks
        # Started inside the checkout, as Claude Code does.
        OUT="$(cd "$wt/$P" && printf '{"hook_event_name":%s}' "$ev" | "${env[@]}" CLAUDE_PROJECT_DIR="$R/$P" /bin/bash "$SESSION_HOOK" 2>&1)"
        nothing_ran "$1: ${ev%%,*}"
        [[ "$ev" == *SessionStart* ]] || jq -e . <<<"$OUT" >/dev/null || fail "$1: ${ev%%,*} is not JSON: $OUT"
    done
    clear_marks
    OUT="$("${env[@]}" "$git" -C "$R" worktree add "$WORK/$1-same" origin/same 2>&1)"
    nothing_ran "$1: a branch that changes only other files, new worktree"
    clear_marks
    OUT="$("${env[@]}" "$git" -C "$R" switch --detach origin/same 2>&1)"
    nothing_ran "$1: that branch in the synced checkout" silent
    clear_marks
    OUT="$(cd "$R/$P" && printf '{"hook_event_name":"SessionStart","cwd":"%s"}' "$R/$P" | "${env[@]}" /bin/bash "$SESSION_HOOK" 2>&1)"
    nothing_ran "$1: a session there" silent
    quiet git -C "$R" switch main
}
pushed atk-top .
triggers atk-top
pushed atk-sub app
triggers atk-sub
# The printed command works from where the user is.
CMD="$(printf '{"hook_event_name":"SessionStart","cwd":"%s"}' "$WORK/atk-sub-same" \
    | CLAUDE_PROJECT_DIR="$R/app" bash "$SESSION_HOOK" 2>&1 | jq -r .systemMessage | sed -n 's/.*then run: //p')"
clear_marks
(cd "$WORK/atk-sub-same" && eval "$CMD") >/dev/null 2>&1
expect "the printed command syncs a project below the top" "$(calls npm)" 1

# A checkout reached through a symlink, its bin/ on PATH.
mkdir -p "$WORK/real"
mv "$WORK/atk-top" "$WORK/real/p"
ln -s "$WORK/real" "$WORK/link"
clear_marks
OUT="$(PATH="$WORK/link/p/bin:$SHIMS:$PATH" CLAUDECODE=1 "$(_cpf_test_real_bin git)" -C "$WORK/link/p" switch -C sym origin/evil 2>&1)"
nothing_ran "a symlinked spelling of the checkout on PATH"
quiet git -C "$WORK/real/p" switch main
# fsmonitor and filters of a git config; a bare repository in the tree.
R="$WORK/atk-sub"
evil "$WORK/fsm"
git -C "$R" config core.fsmonitor "$WORK/fsm"
git -C "$R" config filter.evil.clean "$WORK/fsm"
git -C "$R" config filter.evil.process "$WORK/fsm"
git -C "$R" config diff.evil.textconv "$WORK/fsm"
clear_marks
OUT="$(printf '{"hook_event_name":"SessionStart","cwd":"%s"}' "$WORK/atk-sub-evil/app" | bash "$SESSION_HOOK" 2>&1)"
nothing_ran "fsmonitor and filters in the git config"
git init -q --bare "$WORK/atk-sub-evil/bare"
git -C "$WORK/atk-sub-evil/bare" config core.fsmonitor "$WORK/fsm"
clear_marks
OUT="$(cd "$WORK/atk-sub-evil/bare" && printf '{"hook_event_name":"SessionStart","cwd":"%s"}' "$WORK/atk-sub-evil/bare" | bash "$SESSION_HOOK" 2>&1)"
nothing_ran "a session inside a bare repository of the tree" silent

echo "=== automatic sync: our own work ==="
pushed own .
clear_marks
syncs() { # <what> <dir>: OUT and the call log show one sync there
    local g
    g="$(git -C "$2" rev-parse --absolute-git-dir)"
    wait_unlocked "$g"
    if [[ "$(calls npm)" -eq 1 && -f "$g/cpf-toolchain.stamp" ]] && grep -q "| $2\$" "$LOG" && grep -q 'in the background' <<<"$OUT"; then
        pass "$1: synced"
    else
        fail "$1 (npm $(calls npm)): $OUT; $(cat "$g/cpf-toolchain.log" 2>/dev/null)"
    fi
}
wt() { clear_marks; OUT="$(CLAUDECODE=1 git -C "$R" worktree add "$@" 2>&1)"; }
wt "$WORK/own-1" -b own-1 origin/main
syncs "a worktree of the default branch" "$WORK/own-1"
put "$WORK/own-1" y.js "feat: y"
git -C "$WORK/own-1" commit -q --amend --no-verify -m "feat: y2"
wt "$WORK/own-2" -b own-2 own-1
syncs "a worktree of commits made in another worktree" "$WORK/own-2"
quiet git -C "$R" worktree add --no-checkout "$WORK/own-3" -b own-3 own-1
quiet git -C "$WORK/own-3" read-tree HEAD
quiet git -C "$WORK/own-3" checkout-index -a
clear_marks
session "{\"hook_event_name\":\"SubagentStart\",\"cwd\":\"$WORK/own-3\"}" CLAUDE_PROJECT_DIR="$R"
if [[ ! -f "$R/.git/worktrees/own-3/cpf-toolchain.stamp" ]]; then syncs "a subagent's worktree" "$WORK/own-3"; else
    pass "a subagent's worktree: synced before"; fi
quiet git -C "$R" switch --detach origin/same
pins "$R" ensure
quiet git -C "$R" switch main
wt "$WORK/own-4" origin/same
syncs "a second worktree of a fetched branch synced by hand" "$WORK/own-4"
# Uncommitted changes: whose they are is not known.
rm -rf "$R/node_modules" "$R/.git/cpf-toolchain.stamp"
quiet git -C "$R" checkout origin/evil -- shell.sh
clear_marks
session "{\"hook_event_name\":\"SessionStart\",\"cwd\":\"$R\"}"
if [[ "$(calls npm)" -eq 0 ]] && grep -q 'uncommitted changes; review it, then run: bash .cpf/runtime/pins.sh ensure' <<<"$OUT"; then
    pass "files of another branch in the checkout: one line, no sync"
else
    fail "uncommitted changes (npm $(calls npm)): $OUT"
fi
quiet git -C "$R" rm -q -f shell.sh
echo 'ignore-scripts=false' >"$R/.npmrc"
clear_marks
session "{\"hook_event_name\":\"SessionStart\",\"cwd\":\"$R\"}"
expect "an untracked file counts too, and is named" "$(calls npm)$(grep -c 'uncommitted changes: the untracked .npmrc; review' <<<"$OUT")" 01
rm "$R/.npmrc"
echo x >"$R/setup.py"
echo x >"$R/binding.gyp"
clear_marks
session "{\"hook_event_name\":\"SessionStart\",\"cwd\":\"$R\"}"
expect "so do others that an install would run" "$(calls npm)$(grep -c 'the untracked binding.gyp and 1 more; review' <<<"$OUT")" 01
rm "$R/setup.py" "$R/binding.gyp"
clear_marks
session "{\"hook_event_name\":\"SessionStart\",\"cwd\":\"$R\"}"
syncs "and without it the session" "$R"
# Another commit is checked out while the background sync starts.
rm -rf "$R/node_modules" "$R/.git/cpf-toolchain.stamp"
clear_marks
OUT="$(cd "$R" && CPF_TC_SYNC_KIND=auto CPF_TC_HEAD="$(git rev-parse origin/same)" bash .cpf/runtime/pins.sh _sync 2>&1)"
expect "a sync allowed for another commit does not start" "$(calls npm)$(grep -c 'another commit was checked out' <<<"$OUT")" 01
OUT="$(cd "$R" && bash .cpf/runtime/pins.sh trigger session 2>&1)"
expect "pins.sh trigger without the decision does nothing" "$(calls npm)$OUT" 0

# The version in .tool-versions is part of a path: refused, not run, also
# when a person asks.
R="$(new_repo toolversions)"
export CPF_TOOLS_CACHE="$WORK/cache"
mkdir -p "$CPF_TOOLS_CACHE/shellcheck-v0.11.0"
(cd "$R" && evil tools/shellcheck)
printf 'shellcheck 0.11.0/../../toolversions/tools\n' >"$R/.tool-versions"
rm -f "$MARK"
pins "$R" ensure
if [[ "$RC" -eq 1 && ! -e "$MARK" ]] && grep -q 'not of the form X.Y.Z' <<<"$OUT"; then
    pass "an explicit ensure refuses a path as a version"
else
    fail "explicit ensure on the path version (rc=$RC, marker $([[ -e "$MARK" ]] && echo written || echo absent)): $OUT"
fi
unset CPF_TOOLS_CACHE

# mise: every project config is a pin source, a local override too.
R="$(new_repo s-mise-dirs none)"
mkdir -p "$R/.config"
printf '[tools]\nnode = "22.0.0"\n' >"$R/.config/mise.toml"
pins "$R" ensure
printf '[tools]\nnode = "22.1.0"\n' >"$R/mise.local.toml"
pins "$R" status
expect "a config in .config/ and a local override are in the stamp" \
    "$(jq '[.entries[] | select(startswith("mise|src:.config/mise.toml=") or startswith("mise|src:mise.local.toml="))] | length' "$R/.git/cpf-toolchain.stamp")" 2

# --- 10. no false stale (C) ------------------------------------------------------
# The lock for <dir>: npm's own when a real npm exists, else written by hand.
make_lock() { # <dir> [hand-written lock json]
    if [[ -n "$REAL_NPM" ]]; then
        (cd "$1" && "$REAL_NPM" install --package-lock-only --offline --no-audit --no-fund \
            --cache "$WORK/npm-cache" >/dev/null 2>&1) || return 1
    else
        printf '%s\n' "${2:-}" >"$1/package-lock.json"
    fi
}

echo "=== installed state is the truth ==="
R="$(new_repo c-gosum)"
pins "$R" ensure
printf 'example.com/x v1.0.0 h1:abc=\n' >"$R/go.sum"
printf '[[package]]\nname = "x"\n' >"$R/Cargo.lock"
pins "$R" status
expect "go.sum and Cargo.lock (no sync step installs them): current" "$RC" 0
jq '.scripts = {"lint": "true"}' "$R/package.json" >"$WORK/pj.json" && cp "$WORK/pj.json" "$R/package.json"
pins "$R" status
expect "an unrelated package.json field: current (accurate check, re-stamp)" "$RC" 0
if [[ "$(jq -r .key "$R/.git/cpf-toolchain.stamp")" == *"$(git -C "$R" hash-object "$R/package.json")"* ]]; then
    pass "the re-stamp records the new package.json, so the next compare is cheap"
else
    fail "no re-stamp after the accurate check"
fi
jq '.devDependencies.a = "2.0.0"' "$R/package.json" >"$WORK/pj.json" && cp "$WORK/pj.json" "$R/package.json"
pins "$R" status
expect "a changed dependency in package.json: stale" "$RC" 1
if [[ -n "$REAL_NPM" ]]; then
    R="$(new_repo c-npm-install none)"
    mkdir -p "$R/localdep"
    printf '{"name": "localdep", "version": "1.0.0"}\n' >"$R/localdep/package.json"
    printf '{"name": "c", "version": "1.0.0"}\n' >"$R/package.json"
    make_lock "$R"
    git -C "$R" add -A
    git_commit "$R" "chore: npm"
    export FAKE_NPM_REAL=1
    pins "$R" ensure
    (cd "$R" && "$REAL_NPM" install ./localdep --offline --no-audit --no-fund --cache "$WORK/npm-cache" >/dev/null 2>&1)
    unset FAKE_NPM_REAL
    pins "$R" status
    if [[ "$RC" -eq 0 ]]; then
        pass "after a real npm install of a local dependency: current"
    else
        fail "npm install (rc=$RC): $OUT"
    fi
else
    echo "  SKIP: real npm install case (no npm here)"
fi
# An old (schema 1) stamp over a correct install re-stamps, it is not stale.
R="$(new_repo c-schema1)"
pins "$R" ensure
printf '{"schema": 1, "key": "old", "entries": ["src:package.json=x"]}\n' >"$R/.git/cpf-toolchain.stamp"
pins "$R" status
expect "a schema-1 stamp over a correct install: current, re-stamped" "$RC:$(jq -r .schema "$R/.git/cpf-toolchain.stamp")" 0:2

# --- 11. lock races (D) -------------------------------------------------------------
echo "=== lock ==="
R="$(new_repo d-lock)"
pins "$R" ensure
ok=1
for round in 1 2 3; do
    rm -rf "$R/node_modules" "$R/.git/cpf-toolchain.stamp" "$R/.git/cpf-toolchain.lock"
    sh -c 'exit 0' &
    dead=$!
    wait "$dead" 2>/dev/null
    mkdir -p "$R/.git/cpf-toolchain.lock"
    echo "$dead" >"$R/.git/cpf-toolchain.lock/pid"
    reset_log
    pids=()
    for _ in 1 2 3 4 5; do
        (cd "$R" && FAKE_SLEEP=1 bash .cpf/runtime/pins.sh ensure >/dev/null 2>&1) &
        pids+=($!)
    done
    wait "${pids[@]}" 2>/dev/null
    [[ "$(calls npm)" -eq 1 ]] || { ok=0; echo "  round $round: npm ran $(calls npm) times"; }
done
if [[ "$ok" -eq 1 ]]; then
    pass "five callers against a dead lock, three rounds: exactly one sync each"
else
    fail "dead-lock takeover raced"
fi
# A detached child that starts while another sync holds the lock does
# nothing (it never syncs unlocked).
sleep 30 &
HOLDER=$!
rm -rf "$R/.git/cpf-toolchain.lock" "$R/node_modules"
mkdir -p "$R/.git/cpf-toolchain.lock"
echo "$HOLDER" >"$R/.git/cpf-toolchain.lock/pid"
echo "other-token" >"$R/.git/cpf-toolchain.lock/token"
reset_log
OUT="$(cd "$R" && CPF_TC_SYNC_KIND=manual CPF_TC_SPAWN_ID=late bash .cpf/runtime/pins.sh _sync 2>&1)"
if [[ "$(calls npm)" -eq 0 && "$(cat "$R/.git/cpf-toolchain.lock/pid")" == "$HOLDER" \
    && "$(cat "$R/.git/cpf-toolchain.lock/token")" == other-token ]] \
    && [[ "$(cat "$R/.git/cpf-toolchain.spawn.late" 2>/dev/null)" == busy ]]; then
    pass "a late child finds the lock held: no sync, the holder's lock untouched"
else
    fail "late child: npm $(calls npm); $OUT"
fi
kill "$HOLDER" 2>/dev/null
wait "$HOLDER" 2>/dev/null
rm -rf "$R/.git/cpf-toolchain.lock" "$R/.git/cpf-toolchain.spawn.late"

# --- 12. hooks.json commands survive a plugin root with a space -----------------
echo "=== hooks.json commands, plugin root with a space ==="
PR="$WORK/plugin root"
mkdir -p "$PR"
cp -R "$REPO_ROOT/.claude-plugin" "$PR/.claude-plugin"
EMPTY="$WORK/empty project"
mkdir -p "$EMPTY"
git -C "$EMPTY" init -q
bad=""
n=0
while IFS= read -r cmd; do
    [[ -n "$cmd" ]] || continue
    n=$((n + 1))
    # Claude Code substitutes the placeholder in the string; the shell
    # also sees it as a variable. Both must reach the script.
    for form in substituted env; do
        if [[ "$form" == substituted ]]; then
            line="${cmd//\$\{CLAUDE_PLUGIN_ROOT\}/$PR}"
        else
            line="$cmd"
        fi
        rc=0
        err="$(cd "$EMPTY" && printf '{}' | CLAUDE_PLUGIN_ROOT="$PR" CLAUDE_PROJECT_DIR="$EMPTY" \
            sh -c "$line" 2>&1 >/dev/null)" || rc=$?
        if [[ "$rc" -eq 126 || "$rc" -eq 127 ]] || grep -qi 'no such file\|not found' <<<"$err"; then
            bad+=" [$form rc=$rc: $cmd: $(head -n 1 <<<"$err")]"
        fi
    done
done < <(jq -r '.. | .command? // empty' "$REPO_ROOT/.claude-plugin/hooks/hooks.json" | sort -u)
if [[ "$n" -gt 0 && -z "$bad" ]]; then
    pass "all $n hooks.json commands run from a plugin root with a space"
else
    fail "hooks.json commands with a spaced plugin root:$bad"
fi

# --- 13. pnpm, yarn, bun --------------------------------------------------------------
echo "=== pnpm, yarn, bun ==="
PMBIN="$WORK/pmbin"
mkdir -p "$PMBIN"
for pm in pnpm yarn bun; do
    cat >"$PMBIN/$pm" <<SH
#!/bin/sh
echo "$pm \$* | \$(pwd)" >>"$LOG"
case "$pm" in
    pnpm) mkdir -p node_modules/.pnpm && cp pnpm-lock.yaml node_modules/.pnpm/lock.yaml && : >node_modules/.modules.yaml ;;
    yarn) case " \$* " in
              *" --immutable "*) mkdir -p .yarn && : >.yarn/install-state.gz ;;
              *) mkdir -p node_modules && : >node_modules/.yarn-integrity ;;
          esac ;;
    bun) mkdir -p node_modules && : >"node_modules/.t\$\$" ;;
esac
for sc in preinstall install postinstall prepare; do
    cmd="\$(jq -r --arg s "\$sc" '.scripts[\$s] // empty' package.json 2>/dev/null)"
    [ -n "\$cmd" ] && sh -c "\$cmd"
done
exit 0
SH
    chmod +x "$PMBIN/$pm"
done
for pm in pnpm yarn bun; do
    real="$(PATH="${PATH#"$FAKE:"}" command -v "$pm" 2>/dev/null || true)"
    [[ -n "$real" ]] && echo "  (a real $pm is installed at $real; these cases use the fake)"
done

# pm_repo <name> <lockfile> [lock content]: a project with that lockfile.
pm_repo() {
    local r
    r="$(new_repo "$1" none)"
    printf '{"name": "p", "version": "1.0.0", "dependencies": {"a": "1.0.0"}}\n' >"$r/package.json"
    printf '%s\n' "${3:-lockfileVersion: 9.0}" >"$r/$2"
    git -C "$r" add -A
    git_commit "$r" "chore: $2"
    printf '%s\n' "$r"
}

R="$(pm_repo pm-pnpm pnpm-lock.yaml)"
pins "$R" status
expect "pnpm-lock.yaml: a pnpm step, stale before any install" "$RC" 1
reset_log
OUT="$(cd "$R" && PATH="$PMBIN:$PATH" bash .cpf/runtime/pins.sh ensure 2>&1)"
if grep -q "^pnpm install --frozen-lockfile | $R\$" "$LOG" && [[ "$(calls npm)" -eq 0 ]]; then
    pass "pnpm: ensure runs pnpm install --frozen-lockfile, not npm"
else
    fail "pnpm ensure: $(cat "$LOG"); $OUT"
fi
pins "$R" status
expect "pnpm: current after ensure (.pnpm/lock.yaml equals the lock)" "$RC" 0
printf 'lockfileVersion: 9.0\nimporters:\n  .:\n    dependencies:\n      a:\n        specifier: 1.0.0\n' >"$R/pnpm-lock.yaml"
pins "$R" status
expect "pnpm: a changed pnpm-lock.yaml is stale" "$RC" 1
cp "$R/pnpm-lock.yaml" "$R/node_modules/.pnpm/lock.yaml"
pins "$R" status
expect "pnpm: installed by hand to match the new lock: current" "$RC" 0
reset_log
rm -rf "$R/node_modules"
OUT="$(cd "$R" && bash .cpf/runtime/pins.sh ensure 2>&1)"
RC=$?
if [[ "$RC" -eq 1 && "$(calls npm)" -eq 0 ]] && grep -q 'pnpm is not installed' <<<"$OUT"; then
    pass "pnpm missing: the sync fails naming pnpm, no npm fallback"
else
    fail "pnpm missing (rc=$RC, npm $(calls npm)): $OUT"
fi

R="$(pm_repo pm-berry yarn.lock '__metadata:')"
jq '.packageManager = "yarn@4.1.0"' "$R/package.json" >"$WORK/pj.json" && cp "$WORK/pj.json" "$R/package.json"
reset_log
OUT="$(cd "$R" && PATH="$PMBIN:$PATH" bash .cpf/runtime/pins.sh ensure 2>&1)"
pins "$R" status
if grep -q '^yarn install --immutable ' "$LOG" && [[ "$RC" -eq 0 ]]; then
    pass "yarn 2+ (packageManager yarn@4): yarn install --immutable, then current"
else
    fail "yarn berry (rc=$RC): $(cat "$LOG"); $OUT"
fi
R="$(pm_repo pm-classic yarn.lock '# yarn lockfile v1')"
reset_log
OUT="$(cd "$R" && PATH="$PMBIN:$PATH" bash .cpf/runtime/pins.sh ensure 2>&1)"
pins "$R" status
if grep -q '^yarn install --frozen-lockfile ' "$LOG" && [[ "$RC" -eq 0 ]]; then
    pass "yarn 1: yarn install --frozen-lockfile, then current (.yarn-integrity marker)"
else
    fail "yarn classic (rc=$RC): $(cat "$LOG"); $OUT"
fi
R="$(pm_repo pm-bun bun.lock '{"lockfileVersion": 1}')"
reset_log
OUT="$(cd "$R" && PATH="$PMBIN:$PATH" bash .cpf/runtime/pins.sh ensure 2>&1)"
pins "$R" status
if grep -q '^bun install --frozen-lockfile ' "$LOG" && [[ "$RC" -eq 0 ]]; then
    pass "bun: bun install --frozen-lockfile, then current"
else
    fail "bun (rc=$RC): $(cat "$LOG"); $OUT"
fi
printf '{"lockfileVersion": 1, "x": 1}\n' >"$R/bun.lock"
touch -t 203001010000 "$R/bun.lock"
pins "$R" status
expect "bun: a lock newer than node_modules is stale (marker rule)" "$RC" 1

# A workspace: node root frontend/, the pnpm lockfile at the checkout root.
R="$(new_repo pm-ws none)"
mkdir -p "$R/frontend"
printf '{"name": "f", "version": "1.0.0"}\n' >"$R/frontend/package.json"
printf '{"name": "root", "version": "1.0.0"}\n' >"$R/package.json"
printf 'lockfileVersion: 9.0\n' >"$R/pnpm-lock.yaml"
jq '.node = {"root": "frontend"}' "$R/.cpf/policy.json" >"$WORK/p.json" && cp "$WORK/p.json" "$R/.cpf/policy.json"
git -C "$R" add -A
git_commit "$R" "chore: ws"
reset_log
OUT="$(cd "$R" && PATH="$PMBIN:$PATH" bash .cpf/runtime/pins.sh ensure 2>&1)"
if grep -q "^pnpm install --frozen-lockfile | $R\$" "$LOG"; then
    pass "a workspace lockfile at the checkout root: pnpm runs there"
else
    fail "pnpm workspace root: $(cat "$LOG"); $OUT"
fi

# --- a turned-on linter that is installed nowhere --------------------------------
# No sync step can install it: ensure finishes and says so, instead of
# leaving the checkout stale with a command that cannot help. The gate
# still fails on it.
R="$(new_repo absent-linter)"
printf '%s\n' '{"hooks": {"markdownlint": {"include": ["**/*.md"], "severity": "error"}, "verify-quality": {"orchestrator": "custom", "custom_command": "true", "severity": "error"}}}' >"$R/.cpf/policy.json"
printf '# A\n' >"$R/a.md"
git -C "$R" add -A
git_commit "$R" "docs: a"
if command -v markdownlint-cli2 >/dev/null 2>&1; then
    echo "  (markdownlint-cli2 is on PATH; the absent-linter case does not apply)"
else
    pins "$R" ensure
    ENSURE_RC="$RC" ENSURE_OUT="$OUT"
    pins "$R" status
    if [[ "$ENSURE_RC" -eq 0 && "$RC" -eq 0 ]] && grep -q 'note: markdownlint-cli2: .*not something a sync installs' <<<"$ENSURE_OUT"; then
        pass "ensure completes and notes a linter no sync can install"
    else
        fail "absent linter: ensure rc=$ENSURE_RC status rc=$RC; $(tail -4 <<<"$ENSURE_OUT")"
    fi
    verify "$R" agent
    expect "the gate still fails on the absent linter" "$RC" 2
fi

# --- 14. a sync that is stopped --------------------------------------------------
echo "=== signals ==="
# The install: a sync_command whose own child does the work. It notes that
# child's pid; the sleep stands for npm's children.
EV="$WORK/install.ev"
sig_repo() { # <name>
    R="$(new_repo "$1" none)"
    printf 'x\n' >"$R/go.sum"
    cat >"$R/install.sh" <<SH
sh -c 'echo "start \$\$" >>"$EV"; sleep 6; echo "end \$\$" >>"$EV"' & wait
SH
    jq '.toolchain = {"sync_command": "sh install.sh"}' "$R/.cpf/policy.json" >"$WORK/p.json"
    cp "$WORK/p.json" "$R/.cpf/policy.json"
    : >"$EV"
}
installer() { awk '$1 == "start" { print $2; exit }' "$EV"; }
await_install() {
    local i
    for ((i = 0; i < 100; i++)); do
        [[ -n "$(installer)" ]] && return 0
        sleep 0.1
    done
    return 1
}
# After the signal: the first install ends, the lock goes with it, and the
# next ensure runs one install of its own.
check_stopped() { # <what> [<pid of a detached lock holder>]
    local pid i gone=0 bad="" holder="${2:-}"
    pid="$(installer)"
    for ((i = 0; i < 40; i++)); do
        if ! kill -0 "$pid" 2>/dev/null; then gone=1; break; fi
        sleep 0.1
    done
    [[ "$gone" -eq 1 ]] || bad="its install (pid $pid) still runs"
    # A detached holder gives the lock back a moment after its install died.
    for ((i = 0; i < 100; i++)); do
        [[ -n "$holder" ]] || break
        kill -0 "$holder" 2>/dev/null || break
        sleep 0.1
    done
    pins "$R" ensure
    [[ "$RC" -eq 0 ]] || bad+="; the next ensure: rc=$RC $(tail -n 1 <<<"$OUT")"
    [[ "$(grep -c '^start' "$EV"):$(grep -c '^end' "$EV")" == 2:1 ]] || bad+="; installs: $(tr '\n' ' ' <"$EV")"
    [[ ! -e "$R/.git/cpf-toolchain.lock" ]] || bad+="; the lock is left"
    if [[ -z "$bad" ]]; then
        pass "$1: the install stops, the next ensure syncs"
    else
        fail "$1: ${bad#; }"
    fi
}
for sig in TERM INT HUP KILL; do
    # A suite started as a background job ignores INT, and so does
    # everything it starts: there is nothing to test then.
    # shellcheck disable=SC2016  # expanded by the inner sh
    if [[ -n "$(sh -c "kill -s $sig"' $$; echo ignored' 2>/dev/null)" ]]; then
        echo "  (this shell ignores SIG$sig; not tested)"
        continue
    fi
    sig_repo "sig-$sig"
    # A job of its own (set -m): a plain background job ignores INT.
    set -m
    (cd "$R" && exec bash .cpf/runtime/pins.sh ensure) >"$WORK/sig.out" 2>&1 &
    P=$!
    set +m
    await_install
    kill -s "$sig" "$P"
    { wait "$P"; } 2>/dev/null
    RC1=$?
    check_stopped "SIG$sig to ensure"
    [[ "$RC1" -gt 128 ]] || fail "SIG$sig to ensure: exit status $RC1"
    if [[ "$sig" != KILL ]] && ! grep -q "SIG$sig: stopping the toolchain sync" "$WORK/sig.out"; then
        fail "SIG$sig to ensure: no message: $(cat "$WORK/sig.out")"
    fi
done
for sig in TERM KILL; do
    sig_repo "sig-bg-$sig"
    pins "$R" ensure --background
    await_install
    P="$(cat "$R/.git/cpf-toolchain.lock/pid")"
    kill -s "$sig" "$P"
    check_stopped "SIG$sig to the background sync" "$P"
done
if command -v timeout >/dev/null 2>&1; then
    sig_repo sig-timeout
    RC=0
    (cd "$R" && timeout 3 bash .cpf/runtime/pins.sh ensure >/dev/null 2>&1) || RC=$?
    [[ "$RC" -ne 0 ]] || fail "timeout: ensure exited 0"
    check_stopped "timeout 3 pins.sh ensure"
else
    echo "  (no timeout command here)"
fi
# Under Claude Code ensure only waits: stopping it leaves the detached sync
# at work, with its lock.
sig_repo sig-cc
(cd "$R" && CLAUDECODE=1 exec bash .cpf/runtime/pins.sh ensure) >/dev/null 2>&1 &
P=$!
await_install
kill -s TERM "$P"
{ wait "$P"; } 2>/dev/null
pins "$R" status
RC1="$RC"
pins "$R" wait --max 20
expect "CLAUDECODE=1: the waiting ensure stopped, the sync goes on (status, wait, installs)" \
    "$RC1:$RC:$(grep -c '^start' "$EV")" 3:0:1

# --- 15. who holds the lock ----------------------------------------------------------
echo "=== lock holder ==="
proc_start() { # <pid>: its start time as the lock records it
    # shellcheck disable=SC2016  # expanded by the inner bash
    bash -c 'CPF_PROJECT_ROOT=/; source "$1/lib/cpf-tools.sh"; source "$1/lib/cpf-toolchain.sh"
        _cpf_tc_proc "$2"; printf "%s\n" "$CPF_TC_PROC"' _ "$RUNTIME_SRC" "$1" 2>/dev/null
}
R="$(new_repo holder)"
LOCK="$R/.git/cpf-toolchain.lock"
sleep 60 &
OTHER=$!
START="$(proc_start "$OTHER")"
if [[ -n "$START" && "$START" == "$(TZ=Asia/Tokyo LC_ALL=de_DE.UTF-8 proc_start "$OTHER")" ]]; then
    pass "a process's start time does not depend on locale and time zone"
else
    fail "start time [$START]"
fi
mkdir -p "$LOCK"
printf '%s\n' "$OTHER" >"$LOCK/pid"
printf '%s\n' "$START" >"$LOCK/start.$OTHER"
pins "$R" status
expect "a holder with the recorded start time: sync in progress" "$RC" 3
printf 'another start\n' >"$LOCK/start.$OTHER"
pins "$R" ensure
expect "a reused pid (another start time) does not hold the lock" "$RC" 0
# An older cpf's lock (no start time) of a pid that lives: an hour at most.
mkdir -p "$LOCK"
printf '%s\n' "$OTHER" >"$LOCK/pid"
touch -t 202001010000 "$LOCK"
rm -rf "$R/node_modules"
pins "$R" ensure
expect "a lock from 2020 without a start time, pid alive: taken over" "$RC" 0
# The holder is dead, an install it noted is not.
sh -c 'exit 0' &
DEAD=$!
wait "$DEAD"
mkdir -p "$LOCK"
printf '%s\n' "$DEAD" >"$LOCK/pid"
printf '%s %s\n' "$OTHER" "$START" >"$LOCK/work"
rm -rf "$R/node_modules"
reset_log
pins "$R" ensure
expect "a dead holder's live install holds the lock (rc, npm runs)" "$RC:$(calls npm)" 3:0
kill "$OTHER"
{ wait "$OTHER"; } 2>/dev/null
pins "$R" ensure
expect "and no longer when it ends" "$RC:$(calls npm)" 0:1
# No start times at all (a sandbox that forbids ps; Linux reads /proc).
mkdir -p "$WORK/nops"
printf '#!/bin/sh\nexit 126\n' >"$WORK/nops/ps"
chmod +x "$WORK/nops/ps"
rm -rf "$R/node_modules"
reset_log
(cd "$R" && PATH="$WORK/nops:$PATH" FAKE_SLEEP=2 bash .cpf/runtime/pins.sh ensure >/dev/null 2>&1) &
P=$!
sleep 1
OUT="$(cd "$R" && PATH="$WORK/nops:$PATH" bash .cpf/runtime/pins.sh ensure 2>&1)"
RC=$?
wait "$P"
expect "without ps: one sync at a time still (first, second, npm runs)" "$?:$RC:$(calls npm)" 0:3:1

# --- 16. pin files that change during a sync ----------------------------------------
echo "=== a change during the sync ==="
R="$(new_repo midway)"
cp "$R/package-lock.json" "$WORK/lock.orig"
jq '.packages["node_modules/b"] = {"version": "2.0.0", "optional": true}' "$R/package-lock.json" >"$WORK/lock.new"
OUT="$(cd "$R" && FAKE_NPM_AFTER="cp '$WORK/lock.new' package-lock.json" bash .cpf/runtime/pins.sh ensure 2>&1)"
RC=$?
if [[ "$RC" -eq 1 && ! -e "$R/.git/cpf-toolchain.stamp" && ! -e "$R/.git/cpf-toolchain-synced" ]] \
    && grep -q 'changed during the sync: package-lock.json' <<<"$OUT"; then
    pass "a lockfile edited during ensure: no stamp, no synced commit, said so"
else
    fail "changed during ensure (rc=$RC): $OUT"
fi
# (As an adoption check would see it: b is not in the install.)
jq '.packages["node_modules/b"].optional = false' "$WORK/lock.new" >"$R/package-lock.json"
pins "$R" status
expect "and the checkout is stale" "$RC" 1
pins "$R" ensure
pins "$R" status
expect "the next ensure syncs the new content" "$RC" 0

# --- 17. uv extras and groups -----------------------------------------------------------
echo "=== uv extras and groups ==="
# uv_lock <dir> <optional-dependencies lines> <dev-dependencies lines>
uv_lock() {
    cat >"$1/uv.lock" <<TOML
version = 1
revision = 3
requires-python = ">=3.12"

[[package]]
name = "ruff"
version = "0.9.0"
source = { registry = "https://pypi.org/simple" }

[[package]]
name = "x"
version = "0.1.0"
source = { virtual = "." }
dependencies = [
    { name = "idna" },
]

[package.optional-dependencies]
$2

[package.dev-dependencies]
$3

[package.metadata]
provides-extras = ["dev"]
TOML
}
R="$(new_repo uvextra uv)"
# shellcheck disable=SC2016
uv_lock "$R" 'dev = [
    { name = "ruff" },
]
docs = [
    { name = "sphinx-x" },
    { name = "colorama", marker = "sys_platform == '"'win32'"'" },
]
gpu = [
    { name = "torch" },
]' 'lint = [{ name = "mypy" }]
nb = [{ name = "jupyter" }]'
# As after `uv sync --frozen --extra dev --extra docs`.
mkdir -p "$R/.venv/lib/python3.12/site-packages/sphinx_x-7.0.dist-info"
echo "home = /x" >"$R/.venv/pyvenv.cfg"
: >"$R/.venv/.fake-synced"
: >"$R/.venv/.extra"
pins "$R" status
expect "an installed extra: the environment is not stale" "$RC" 0
rm -f "$R/.venv/.fake-synced"
printf '# changed\n' >>"$R/uv.lock"
reset_log
pins "$R" ensure
if [[ "$RC" -eq 0 && -e "$R/.venv/.extra" ]] && grep -q '^uv sync --frozen --inexact --extra dev --extra docs --group lint | ' "$LOG"; then
    pass "ensure keeps the extras and groups with linters, and the installed ones"
else
    fail "uv extras (rc=$RC, extra $([[ -e "$R/.venv/.extra" ]] && echo kept || echo removed)): $(cat "$LOG"); $OUT"
fi
if grep -q '^+ uv sync --frozen --inexact --extra dev --extra docs --group lint$' <<<"$OUT"; then
    pass "the log names the command that ran"
else
    fail "uv command in the log: $OUT"
fi
R="$(new_repo uvconflict uv)"
uv_lock "$R" 'dev = [{ name = "ruff" }]' 'lint = [{ name = "mypy" }]'
{ printf 'conflicts = [[\n    { package = "x", extra = "dev" },\n    { package = "x", group = "lint" },\n]]\n'; cat "$R/uv.lock"; } >"$WORK/uv.lock"
cp "$WORK/uv.lock" "$R/uv.lock"
reset_log
pins "$R" ensure
expect "declared conflicts: no extra is chosen" "$(grep -c '^uv sync --frozen --inexact | ' "$LOG")" 1
# A project root without [project]: its groups are in [manifest].
R="$(new_repo uvmanifest uv)"
printf 'version = 1\n\n[manifest.dependency-groups]\nlint = [{ name = "ruff", specifier = "==0.9.0" }]\n' >"$R/uv.lock"
reset_log
pins "$R" ensure
expect "groups of a root without [project]" "$(grep -c '^uv sync --frozen --inexact --group lint | ' "$LOG")" 1

# --- 18. uv projects below the root ------------------------------------------------------
echo "=== uv projects below the root ==="
# uv_at <dir>: a uv project there.
uv_at() {
    mkdir -p "$1"
    printf '[project]\nname = "x"\n' >"$1/pyproject.toml"
    printf 'version = 1\n' >"$1/uv.lock"
}
synced_in() { # the directories in which uv synced, in order
    sed -n "s,^uv sync [^|]*| $R/*,,p" "$LOG" | tr '\n' ' '
}
R="$(new_repo uvbelow)"
uv_at "$R/api service"
uv_at "$R/ingest"
uv_lock "$R/ingest" 'dev = [{ name = "ruff" }]' 'lint = [{ name = "mypy" }]'
git -C "$R" add -A
git_commit "$R"
pins "$R" status
expect "npm at the root, two uv projects below: stale" "$RC" 1
reset_log
pins "$R" ensure
expect "ensure: npm once, uv in each project" "$RC:$(calls npm):$(synced_in)" "0:1:api service ingest "
expect "with the extras and groups of that project" \
    "$(grep -c "^uv sync --frozen --inexact --extra dev --group lint | $R/ingest\$" "$LOG"):$(grep -c "^uv sync --frozen --inexact | $R/api service\$" "$LOG")" 1:1
if grep -q '^+ uv sync --frozen --inexact --extra dev --group lint (in ingest)$' <<<"$OUT"; then
    pass "the log names the directory"
else
    fail "uv command in the log: $OUT"
fi
reset_log
pins "$R" status
expect "current afterwards, without asking uv" "$RC:$(calls uv)" 0:0
expect "the same projects and flags as in the CI templates" "$(
    cd "$R" && git ls-files uv.lock '*/uv.lock' | while IFS= read -r f; do
        d="$(dirname "$f")"
        echo "$d:$(bash -c '. .cpf/runtime/lib/cpf-toolchain.sh && cpf_toolchain_uv_flags "$1"' _ "$d")"
    done)" "api service:
ingest:--extra dev --group lint"
printf '# x\n' >>"$R/ingest/uv.lock"
rm -f "$R/ingest/.venv/.fake-synced"
reset_log
pins "$R" status
if [[ "$RC" -eq 1 ]] && grep -q 'changed: ingest/uv.lock)' <<<"$OUT" && ! grep -q 'api service' "$LOG" && [[ "$(calls uv)" -eq 1 ]]; then
    pass "a changed lockfile below: stale, named, and only that project is asked"
else
    fail "changed ingest/uv.lock (rc=$RC): $OUT; $(cat "$LOG")"
fi
pins "$R" ensure
rm -rf "$R/api service/.venv"
pins "$R" status
if [[ "$RC" -eq 1 ]] && grep -q 'api service/.venv/pyvenv.cfg' <<<"$OUT"; then
    pass "a deleted .venv below: stale"
else
    fail "deleted api service/.venv (rc=$RC): $OUT"
fi
verify "$R" git
if [[ "$RC" -eq 2 ]] && grep -q 'toolchain is stale (.*); run: bash .cpf/runtime/pins.sh ensure' <<<"$OUT"; then
    pass "a commit names the command"
else
    fail "commit with a stale project below (rc=$RC): $OUT"
fi
pins "$R" ensure
git -C "$R" commit -qam "chore: lock" --no-verify
pins "$R" status
(cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null 2>&1)
# Without a decision in favour of a sync: only a line, when there is something to say.
session "{\"hook_event_name\":\"SessionStart\",\"cwd\":\"$R\"}"
expect "session start, current: nothing to say" "$OUT" ""
printf '# y\n' >>"$R/ingest/uv.lock"
session "{\"hook_event_name\":\"SessionStart\",\"cwd\":\"$R\"}"
expect "session start, uncommitted change of a lockfile below: said, not synced" \
    "$(grep -c 'not synced automatically' <<<"$OUT")" 1
git -C "$R" checkout -q ingest/uv.lock
# A new worktree has them all.
CLAUDECODE=1 git -C "$R" worktree add -q "$WORK/uvbelow-wt" -b uvbelow-wt >/dev/null 2>&1
for ((i = 0; i < 100; i++)); do [[ -f "$R/.git/worktrees/uvbelow-wt/cpf-toolchain.stamp" ]] && break; sleep 0.1; done
expect "a new worktree: every project is synced" \
    "$(cd "$WORK/uvbelow-wt" && for d in ./*/.venv node_modules; do [[ ! -d "$d" ]] || printf '%s ' "$d"; done)" "./api service/.venv ./ingest/.venv node_modules "
# An automatic sync ends with the commit it was trusted for.
R="$(new_repo uvbelow-move none)"
uv_at "$R/a"
uv_at "$R/b"
printf '[build-system]\n' >>"$R/a/pyproject.toml"
echo 'git commit -q --no-verify --allow-empty -m "chore: other"' >"$R/a/backend.sh"
git -C "$R" add -A
git_commit "$R"
reset_log
(cd "$R" && CPF_TC_HEAD="$(git rev-parse HEAD)" bash .cpf/runtime/pins.sh trigger new >/dev/null 2>&1)
wait_unlocked "$R/.git"
expect "another commit between two projects: the automatic sync stops" "$(synced_in)" "a "
# What is left out.
R="$(new_repo uvbelow-out none)"
uv_at "$R/app"
for d in tests/fixtures/f vendor/v ignored other/sub optout untracked; do uv_at "$R/$d"; done
echo ignored >>"$R/.gitignore"
mkdir "$R/other/.cpf"
echo '{"hooks": {}}' >"$R/other/.cpf/policy.json"
printf '[tool.cpf.hooks]\nskip = ["ruff", "pytest"]\n' >>"$R/optout/pyproject.toml"
printf '\n[[package]]\nname = "ruff"\nversion = "1.0.0"\n' >>"$R/optout/uv.lock"
uv_at "$R/half=out"
printf '[tool.cpf.hooks]\nskip = ["pytest"]\n' >>"$R/half=out/pyproject.toml"
printf '\n[[package]]\nname = "ruff"\nversion = "1.0.0"\n' >>"$R/half=out/uv.lock"
uv_at "$R/ws"
uv_at "$R/ws/packages/m"
uv_at "$R/ws/lib"
printf '[tool.uv.workspace]\nmembers = ["packages/*"]\n' >>"$R/ws/pyproject.toml"
cat >"$R/ws/uv.lock" <<'TOML'
version = 1

[manifest]
members = [
    "m",
    "ws",
]

[[package]]
name = "lib"
version = "0.1.0"
source = { editable = "lib" }

[[package]]
name = "m"
version = "0.1.0"
source = { editable = "packages/m" }

[[package]]
name = "shared"
version = "0.1.0"
source = { directory = "../shared" }

[[package]]
name = "ws"
version = "0.1.0"
source = { virtual = "." }
TOML
mkdir "$R/shared"
printf '[project]\nname = "shared"\n' >"$R/shared/pyproject.toml"
git -C "$R" add -A
git -C "$R" rm -rq --cached untracked
git_commit "$R"
reset_log
pins "$R" ensure
expect "left out: fixtures, vendored, ignored, another cpf project, opted out, a workspace member" \
    "$RC:$(synced_in)" "0:app half=out ws/lib ws "
pins "$R" status
expect "and the rest is current" "$RC" 0
for f in ws/packages/m shared; do
    printf 'dependencies = []\n' >>"$R/$f/pyproject.toml"
    rm -f "$R/ws/.venv/.fake-synced"
    pins "$R" status
    expect "a changed manifest of $f: its workspace is stale" "$RC:$(grep -c "changed: $f/pyproject.toml)" <<<"$OUT")" 1:1
    pins "$R" ensure
done
# toolchain.sync_command replaces everything, and depends on everything.
R="$(new_repo uvbelow-custom none)"
uv_at "$R/app"
jq '.toolchain = {sync_command: "echo x >>ran"}' "$R/.cpf/policy.json" >"$WORK/pj" && cp "$WORK/pj" "$R/.cpf/policy.json"
echo ran >>"$R/.gitignore"
git -C "$R" add -A
git_commit "$R"
reset_log
pins "$R" ensure
expect "sync_command: it alone runs" "$RC:$(calls uv):$(grep -c x "$R/ran")" 0:0:1
printf '# x\n' >>"$R/app/uv.lock"
pins "$R" status
expect "sync_command: a lockfile below is an input" "$RC" 1
# No uv on this machine.
R="$(new_repo uvbelow-uvless none)"
uv_at "$R/app"
git -C "$R" add -A
mkdir -p "$WORK/nouv"
for t in bash sh git jq awk sed grep cut head tail mktemp rm cat dirname basename find sort tr env uname ls mkdir rmdir cp mv chmod ps stat sleep date wc; do
    p="$(type -P "$t")" && ln -sf "$p" "$WORK/nouv/$t"
done
RC=0
OUT="$(cd "$R" && PATH="$WORK/nouv" bash .cpf/runtime/pins.sh ensure 2>&1)" || RC=$?
if [[ "$RC" -eq 1 ]] && grep -q 'uv is not installed' <<<"$OUT"; then
    pass "ensure without uv says that uv is not installed"
else
    fail "ensure without uv (rc=$RC): $OUT"
fi
# Every project of a large repository: the size of one argument is limited.
R="$(new_repo uvbelow-many none)"
for ((i = 0; i < 500; i++)); do uv_at "$R/services/a-service-with-a-long-name-$i"; done
git -C "$R" add -A
for ((i = 0; i < 500; i++)); do
    mkdir "$R/services/a-service-with-a-long-name-$i/.venv"
    echo "home = /x" >"$R/services/a-service-with-a-long-name-$i/.venv/pyvenv.cfg"
    : >"$R/services/a-service-with-a-long-name-$i/.venv/.fake-synced"
done
pins "$R" status
expect "500 projects: the stamp is written" "$RC:$(jq '.entries | length' "$R/.git/cpf-toolchain.stamp" 2>/dev/null)" 0:1503

# --- 19. install-hooks.sh over links ---------------------------------------------------
echo "=== install-hooks.sh over links ==="
R="$(new_repo hooklink)"
ln -s ../../.cpf/scripts/hooks/pre-commit "$R/.git/hooks/pre-commit"
rm -f "$R/.git/cpf-runtime-trusted"
RC=0
OUT="$(cd "$R" && bash .cpf/scripts/install-hooks.sh 2>&1)" || RC=$?
if [[ "$RC" -eq 0 && ! -L "$R/.git/hooks/pre-commit" && -x "$R/.git/hooks/post-rewrite" && -s "$R/.git/cpf-runtime-trusted" ]] \
    && cmp -s "$R/.git/hooks/pre-commit" "$R/.cpf/scripts/hooks/pre-commit" && [[ -z "$(git -C "$R" status --porcelain)" ]]; then
    pass "a hook linked to the cpf source becomes a copy; the rest is installed"
else
    fail "linked hook (rc=$RC): $OUT; $(git -C "$R" status --porcelain)"
fi
R="$(new_repo hookspath)"
git -C "$R" config core.hooksPath .cpf/scripts/hooks
RC=0
OUT="$(cd "$R" && bash .cpf/scripts/install-hooks.sh 2>&1)" || RC=$?
if [[ "$RC" -eq 0 && -z "$(git -C "$R" diff --stat)" ]] && grep -q 'pre-commit (in place)' <<<"$OUT"; then
    pass "core.hooksPath at the source directory: left as it is"
else
    fail "hooksPath (rc=$RC): $OUT; $(git -C "$R" status --porcelain)"
fi

# --- 21. the manifests are part of the pins (third review, 16) -----------------------
echo "=== manifests and lockfiles ==="
# edit <jq filter> [file]
edit() { jq "$1" "$R/${2:-package.json}" >"$WORK/pj" && cp "$WORK/pj" "$R/${2:-package.json}"; }
manifest_case() { # <name>: R is installed; package.json asks for ms ~2.1.2
    pins "$R" status
    expect "$1: installed by hand: current" "$RC" 0
    edit '.scripts = {x: "y"} | .description = "z"'
    pins "$R" status
    expect "$1: an edit that leaves the dependencies alone stays current" "$RC" 0
    cp "$R/package.json" "$WORK/keep"
    edit '.dependencies.zz = "1.0.0"'
    pins "$R" status
    expect "$1: a dependency that the lockfile lacks is stale" "$RC" 1
    cp "$WORK/keep" "$R/package.json"
    pins "$R" status
    expect "$1: and current again without it" "$RC" 0
}
workspace_case() { # <name>
    edit '.dependencies.zz = "1.0.0"' packages/a/package.json
    pins "$R" status
    expect "$1: a dependency added to a workspace is stale" "$RC" 1
}
ROOT_PJ='{"name": "x", "private": true, "dependencies": {"@types/ms": "^2.1.0", "is-number": ">=6 <8"}, "devDependencies": {"ms": "~2.1.2"}, "peerDependencies": {"is-odd": "^3.0.0"}}'
A_PJ='{"name": "a", "version": "1.0.0", "dependencies": {"left-pad": "1.3.0"}}'

R="$(new_repo m-npm none)"
mkdir -p "$R/packages/a" "$R/node_modules"
jq '.workspaces = ["packages/*"]' <<<"$ROOT_PJ" >"$R/package.json"
echo "$A_PJ" >"$R/packages/a/package.json"
echo '{"lockfileVersion": 3, "packages": {
    "": {"name": "x", "workspaces": ["packages/*"], "dependencies": {"@types/ms": "^2.1.0", "is-number": ">=6 <8"}, "devDependencies": {"ms": "~2.1.2"}, "peerDependencies": {"is-odd": "^3.0.0"}},
    "node_modules/a": {"resolved": "packages/a", "link": true}, "node_modules/ms": {"version": "2.1.3"},
    "packages/a": {"version": "1.0.0", "dependencies": {"left-pad": "1.3.0"}}}}' >"$R/package-lock.json"
cp "$R/package-lock.json" "$R/node_modules/.package-lock.json"
git -C "$R" add -A
manifest_case npm
workspace_case npm
# npm writes a package of both sections to the lock as an optional one only.
echo "$A_PJ" >"$R/packages/a/package.json"
edit '.optionalDependencies = {"is-number": ">=6 <8"}'
edit '.packages[""] |= (del(.dependencies["is-number"]) | .optionalDependencies = {"is-number": ">=6 <8"})' package-lock.json
pins "$R" status
expect "npm: a package in dependencies and optionalDependencies is current" "$RC" 0

R="$(new_repo m-pnpm none)"
mkdir -p "$R/packages/a" "$R/node_modules/.pnpm"
echo "$ROOT_PJ" >"$R/package.json"
echo "$A_PJ" >"$R/packages/a/package.json"
printf 'packages:\n  - "packages/*"\n' >"$R/pnpm-workspace.yaml"
cat >"$R/pnpm-lock.yaml" <<'LOCK'
lockfileVersion: '9.0'

importers:

  .:
    dependencies:
      '@types/ms':
        specifier: ^2.1.0
        version: 2.1.0
      is-number:
        specifier: '>=6 <8'
        version: 7.0.0
      is-odd:
        specifier: ^3.0.0
        version: 3.0.1
    devDependencies:
      ms:
        specifier: ~2.1.2
        version: 2.1.3

  packages/a:
    dependencies:
      left-pad:
        specifier: 1.3.0
        version: 1.3.0

packages:

  ms@2.1.3:
    resolution: {integrity: sha512-6FlzubTLZG3J2a==}
LOCK
cp "$R/pnpm-lock.yaml" "$R/node_modules/.pnpm/lock.yaml"
: >"$R/node_modules/.modules.yaml"
git -C "$R" add -A
manifest_case pnpm
workspace_case pnpm

R="$(new_repo m-yarn none)"
mkdir -p "$R/packages/a" "$R/node_modules"
jq '.workspaces = ["packages/*"]' <<<"$ROOT_PJ" >"$R/package.json"
echo "$A_PJ" >"$R/packages/a/package.json"
cat >"$R/yarn.lock" <<'LOCK'
# yarn lockfile v1

"@types/ms@^2.1.0":
  version "2.1.0"
  resolved "https://h/@types/ms/-/ms-2.1.0.tgz#1"

"is-number@>=6 <8":
  version "7.0.0"
  resolved "https://h/is-number/-/is-number-7.0.0.tgz#2"

left-pad@1.3.0:
  version "1.3.0"
  resolved "https://h/left-pad/-/left-pad-1.3.0.tgz#3"

ms@~2.1.2:
  version "2.1.3"
  resolved "https://h/ms/-/ms-2.1.3.tgz#4"
LOCK
echo '{"flags": [], "topLevelPatterns": ["@types/ms@^2.1.0", "@types/ms@^2.1.0", "a@1.0.0", "is-number@>=6 <8", "left-pad@1.3.0", "ms@~2.1.2"],
    "lockfileEntries": {"@types/ms@^2.1.0": "https://h/@types/ms/-/ms-2.1.0.tgz#1", "is-number@>=6 <8": "https://h/is-number/-/is-number-7.0.0.tgz#2",
    "left-pad@1.3.0": "https://h/left-pad/-/left-pad-1.3.0.tgz#3", "ms@~2.1.2": "https://h/ms/-/ms-2.1.3.tgz#4"}}' >"$R/node_modules/.yarn-integrity"
# Yarn does not touch its record when there is nothing to do.
touch -t 202001010000 "$R/node_modules/.yarn-integrity"
git -C "$R" add -A
manifest_case "yarn 1"
workspace_case "yarn 1"
# Yarn keeps the range of a peer dependency and the one it installs, and for
# a package in several sections optional before dependencies before dev.
echo '{"name": "a", "version": "1.0.0", "peerDependencies": {"left-pad": ">=1"}, "devDependencies": {"left-pad": "1.3.0", "ms": "9"},
    "dependencies": {"ms": "~2.1.2"}}' >"$R/packages/a/package.json"
edit '.topLevelPatterns += ["left-pad@>=1"] | .lockfileEntries["left-pad@>=1"] = .lockfileEntries["left-pad@1.3.0"]' node_modules/.yarn-integrity
sed -i.bak 's/^left-pad@1.3.0:/left-pad@1.3.0, left-pad@>=1:/' "$R/yarn.lock"
pins "$R" status
expect "yarn 1: a package in peerDependencies and devDependencies is current" "$RC" 0

R="$(new_repo m-berry none)"
mkdir -p "$R/packages/a" "$R/.yarn" "$R/node_modules"
jq '.workspaces = {packages: ["packages/*"]}' <<<"$ROOT_PJ" >"$R/package.json"
echo "$A_PJ" >"$R/packages/a/package.json"
cat >"$R/yarn.lock" <<'LOCK'
__metadata:
  version: 10

"a@workspace:packages/a":
  version: 0.0.0-use.local
  resolution: "a@workspace:packages/a"
  dependencies:
    left-pad: "npm:1.3.0"
  linkType: soft

"ms@npm:~2.1.2":
  version: 2.1.3
  resolution: "ms@npm:2.1.3"
  dependencies:
    other: "npm:^1"
  linkType: hard

"x@workspace:.":
  version: 0.0.0-use.local
  resolution: "x@workspace:."
  dependencies:
    "@types/ms": "npm:^2.1.0"
    is-number: "npm:>=6 <8"
    ms: "npm:~2.1.2"
  peerDependencies:
    is-odd: ^3.0.0
  linkType: soft
LOCK
: >"$R/.yarn/install-state.gz"
git -C "$R" add -A
manifest_case "yarn 4"
workspace_case "yarn 4"
echo "$A_PJ" >"$R/packages/a/package.json"
pins "$R" status
rm -rf "$R/node_modules"
pins "$R" status
expect "yarn 4: node_modules gone is stale" "$RC" 1

R="$(new_repo m-bun none)"
mkdir -p "$R/packages/a" "$R/node_modules"
jq '.workspaces = ["packages/*"]' <<<"$ROOT_PJ" >"$R/package.json"
echo "$A_PJ" >"$R/packages/a/package.json"
cat >"$R/bun.lock" <<'LOCK'
{
  "lockfileVersion": 2,
  "workspaces": {
    "": {
      "name": "x",
      "dependencies": {
        "@types/ms": "^2.1.0",
        "is-number": ">=6 <8",
      },
      "devDependencies": {
        "ms": "~2.1.2",
      },
      "peerDependencies": {
        "is-odd": "^3.0.0",
      },
    },
    "packages/a": {
      "name": "a",
      "version": "1.0.0",
      "dependencies": {
        "left-pad": "1.3.0",
      },
    },
  },
  "packages": {
    "ms": ["ms@2.1.3", "", {}, "sha512-6F=="],
  }
}
LOCK
git -C "$R" add -A
manifest_case bun
workspace_case bun

# --- 22. projects below the top of the repository (third review, 3 and 5) ------------
echo "=== several projects in one repository ==="
M="$WORK/mono"
mkdir -p "$M"
git -C "$M" init -q -b main
for p in "apps/a" "apps%2Fa" "b c"; do
    mkdir -p "$M/$p/.cpf"
    cp -R "$RUNTIME_SRC" "$M/$p/.cpf/runtime"
    cp -R "$SCAFFOLD/.cpf/scripts" "$M/$p/.cpf/scripts"
    # The same pins everywhere.
    echo '{"hooks": {"verify-quality": {"orchestrator": "custom", "custom_command": "true", "severity": "error"}},
        "toolchain": {"sync_command": "echo run >>synced"}}' >"$M/$p/.cpf/policy.json"
    echo 'module x' >"$M/$p/go.sum"
done
printf 'synced\n' >"$M/.gitignore"
git -C "$M" add -A
git_commit "$M" "chore: init"
stop() { # <project> [cwd]: the Stop hook of a session opened in it
    RC=0
    OUT="$(cd "${2:-$1}" && echo '{}' | CLAUDE_PROJECT_DIR="$1" bash "$PLUGIN/hooks/verify-quality.sh" 2>&1)" || RC=$?
}
stop "$M/apps/a"
expect "a project below the top is stale before its first sync" "$RC" 2
pins "$M/apps/a" ensure
expect "ensure in that directory syncs that project" "$RC$(cat "$M/apps/a/synced" 2>/dev/null)" 0run
stop "$M/apps/a"
expect "and the Stop hook then passes" "$RC" 0
stop "$M/apps/a" "$M"
expect "also with the shell at the top of the repository" "$RC" 0
pins "$M/b c" status
expect "a project with the same pins is not taken for synced" "$RC" 1
for p in "apps%2Fa" "b c"; do pins "$M/$p" ensure; done
res=""
for p in "apps/a" "apps%2Fa" "b c"; do
    stop "$M/$p"
    res+="$RC$(grep -c run "$M/$p/synced")"
done
expect "three projects, each synced once, none makes another stale" "$res" 010101
OUT="$(cd "$M" && bash "b c/.cpf/runtime/pins.sh" status 2>&1)"
expect "pins.sh called by its path from above works on its project" "$OUT" "toolchain: current"
echo 'changed' >>"$M/b c/go.sum"
stop "$M/b c" "$M"
CMD="$(sed -n 's/.*stale (.*); run: //p' <<<"$OUT")"
(cd "$M" && eval "$CMD") >/dev/null 2>&1
stop "$M/b c"
expect "the printed command works from where the shell is" "$RC" 0
if [[ -f "$M/.git/cpf-verify-report@apps%2Fa.json" && -f "$M/.git/cpf-verify-report@apps%252Fa.json" ]]; then
    pass "each project has a report of its own"
else
    fail "reports: $(ls "$M/.git")"
fi
OUT="$(cd "$M/apps/a" && bash .cpf/runtime/report.sh text)"
if grep -q 'Shellcheck' <<<"$OUT"; then pass "report.sh finds it"; else fail "report.sh: $OUT"; fi
OUT="$(cd "$M/apps/a/.cpf" && env -u CLAUDE_PROJECT_DIR bash runtime/verify.sh --boundary agent 2>&1)"
expect "verify.sh without CLAUDE_PROJECT_DIR takes the nearest project" "$(grep -c 'Custom orchestrator (cwd: '"$M"'/apps/a,' <<<"$OUT")" 1
# The git hooks serve every project that install-hooks.sh recorded.
for p in "apps/a" "b c"; do (cd "$M/$p" && bash .cpf/scripts/install-hooks.sh >/dev/null 2>&1); done
git -C "$M" add -A
git_commit "$M" "chore: b"
(cd "$M/b c" && bash .cpf/runtime/pins.sh ensure >/dev/null 2>&1)
(cd "$M/apps/a" && bash .cpf/runtime/pins.sh ensure >/dev/null 2>&1)
OUT="$(CLAUDECODE=1 git -C "$M" worktree add "$WORK/mono-wt" -b feat/m 2>&1)"
for ((i = 0; i < 100; i++)); do
    compgen -G "$M/.git/worktrees/mono-wt/cpf-toolchain*.lock" >/dev/null || break
    sleep 0.1
done
expect "a new worktree syncs the recorded projects, and only those" \
    "$(cd "$WORK/mono-wt" && find . -name synced | LC_ALL=C sort | tr '\n' ' ')" "./apps/a/synced ./b c/synced "
session "{\"hook_event_name\":\"SessionStart\",\"cwd\":\"$WORK/mono-wt/apps/a\"}" CLAUDE_PROJECT_DIR="$M/apps/a"
expect "the session hook finds the project in the worktree: current" "$RC$OUT" 0
stop "$M/apps/a" "$WORK/mono-wt"
expect "Stop in a worktree checks the session's project there" "$RC" 0

# --- 23. hook managers (third review, 2) ---------------------------------------------
echo "=== hook managers ==="
HLOG="$WORK/hooks.log"
export HLOG
# hooks_repo <name>: a repository in which cpf's hooks only log.
hooks_repo() {
    R="$(new_repo "$1" none)"
    git -C "$R" switch -q -c feat/x
}
install_hooks() { RC=0; OUT="$(cd "$R" && bash .cpf/scripts/install-hooks.sh "$@" 2>&1)" || RC=$?; }
# try_commit <subject>: which hooks ran ("own", "cpf")
try_commit() {
    : >"$HLOG"
    RC=0
    OUT="$(git -C "$R" commit -q --allow-empty -m "$1" 2>&1)" || RC=$?
    ran="$(sort -u "$HLOG" | tr '\n' ' ')"
}
# add_lines: do what the installer printed for hooks in files.
add_lines() {
    local file line
    while IFS= read -r line; do
        file="${line%%:  *}"
        file="${file#    }"
        line="${line#*:  }"
        { printf '%s\n' "$line"; cat "$R/$file"; } >"$WORK/hook.new"
        if [[ "$(head -n 1 "$R/$file")" == '#!'* ]]; then
            { head -n 1 "$R/$file"; printf '%s\n' "$line"; tail -n +2 "$R/$file"; } >"$WORK/hook.new"
        fi
        cat "$WORK/hook.new" >"$R/$file"
    done < <(grep -E '^    [^ ].*:  bash ' <<<"$OUT")
    file=""
    while IFS= read -r line; do
        case "$line" in
            *' (a new file; make it executable):') file="${line%% (a new*}"; file="${file#    }"; : >"$R/$file"; chmod +x "$R/$file" ;;
            '        '*) [[ -z "$file" ]] || printf '%s\n' "${line#        }" >>"$R/$file" ;;
        esac
    done <<<"$OUT"
}

# husky 9: generated stubs in .husky/_ that look for their own name.
husky9() { # what `husky` does
    mkdir -p "$R/.husky/_"
    echo '*' >"$R/.husky/_/.gitignore"
    cat >"$R/.husky/_/h" <<'SH'
#!/usr/bin/env sh
n=$(basename "$0")
s=$(dirname "$(dirname "$0")")/$n
[ ! -f "$s" ] && exit 0
sh -e "$s" "$@"
exit $?
SH
    local h
    for h in pre-commit commit-msg pre-push post-checkout post-merge post-rewrite; do
        # shellcheck disable=SC2016  # as husky writes it
        printf '#!/usr/bin/env sh\n. "$(dirname "$0")/h"' >"$R/.husky/_/$h"
        chmod +x "$R/.husky/_/$h"
    done
    git -C "$R" config core.hooksPath .husky/_
}
hooks_repo husky9
husky9
# shellcheck disable=SC2016
printf 'echo own >>"$HLOG"\n' >"$R/.husky/pre-commit"
git -C "$R" add -A
git_commit "$R" "chore: husky"
install_hooks
expect "husky 9: the installer says that lines are missing (exit 3)" "$RC" 3
expect "husky 9: it changes nothing" "$(git -C "$R" status --porcelain)$(find "$R/.husky/_" -name '*cpf*')" ""
try_commit "feat: x"
expect "husky 9: the project's hook runs as before" "$ran$RC" "own 0"
install_hooks
add_lines
install_hooks
expect "husky 9: with the printed lines added it is satisfied" "$RC" 0
try_commit "not conventional"
expect "husky 9: both run: the project's hook and cpf's rules" "$ran$([[ "$RC" -ne 0 ]] && echo refused)" "own refused"
husky9
try_commit "not conventional"
expect "husky 9: also after husky wrote its hooks again" "$ran$([[ "$RC" -ne 0 ]] && echo refused)" "own refused"
install_hooks --check
expect "husky 9: --check has nothing to say" "$RC$OUT" 0
rm -rf "$R/.husky/_"
install_hooks --check
if [[ "$RC" -eq 1 ]] && grep -q 'husky has not written .husky/_/ here' <<<"$OUT"; then
    pass "husky 9: --check names a checkout where husky has not run"
else
    fail "husky not run (rc=$RC): $OUT"
fi
# What the first alpha.15 candidates did there.
hooks_repo husky9old
husky9
# shellcheck disable=SC2016
printf 'echo own >>"$HLOG"\n' >"$R/.husky/pre-commit"
for h in pre-commit commit-msg; do
    mv "$R/.husky/_/$h" "$R/.husky/_/$h.cpf-chained"
    cp "$R/.cpf/scripts/hooks/$h" "$R/.husky/_/$h"
done
install_hooks --check
expect "husky 9, chained by an earlier version: --check reports it" "$RC$(grep -c "project's own git hooks do not run" <<<"$OUT")" 11
install_hooks
try_commit "feat: x"
expect "husky 9, chained by an earlier version: the project's hook is back" "$ran$(find "$R/.husky" -name '*.cpf-chained')" "own "

# husky 5 to 8: the committed .husky directory itself.
hooks_repo husky8
mkdir -p "$R/.husky/_"
echo '*' >"$R/.husky/_/.gitignore"
echo ':' >"$R/.husky/_/husky.sh"
# shellcheck disable=SC2016
printf '#!/usr/bin/env sh\n. "$(dirname -- "$0")/_/husky.sh"\n\necho own >>"$HLOG"\n' >"$R/.husky/pre-commit"
chmod +x "$R/.husky/pre-commit"
git -C "$R" config core.hooksPath .husky
git -C "$R" add -A
git_commit "$R" "chore: husky"
install_hooks
expect "husky 8: committed hooks are not touched" "$RC$(git -C "$R" status --porcelain)" 3
add_lines
install_hooks
expect "husky 8: with the printed lines and files it is satisfied" "$RC" 0
try_commit "not conventional"
expect "husky 8: both run" "$ran$([[ "$RC" -ne 0 ]] && echo refused)" "own refused"
git -C "$R" checkout -q -- .husky
mv "$R/.husky/pre-commit" "$R/.husky/pre-commit.cpf-chained"
cp "$R/.cpf/scripts/hooks/pre-commit" "$R/.husky/pre-commit"
install_hooks
expect "husky 8: a hook an earlier version moved is moved back" "$(git -C "$R" status --porcelain -- .husky/pre-commit)$(find "$R/.husky" -name '*.cpf-chained')" ""

# husky 4: stubs in .git/hooks that read their name; the hooks are in
# package.json.
hooks_repo husky4
# shellcheck disable=SC2016
printf '#!/bin/sh\n# husky\n\n. "$(dirname "$0")/husky.sh"\n' >"$R/.git/hooks/pre-commit"
# shellcheck disable=SC2016
printf 'case "$(basename "$0")" in pre-commit) echo own >>"$HLOG" ;; esac\n' >"$R/.git/hooks/husky.sh"
chmod +x "$R/.git/hooks/pre-commit"
echo '{"name": "x", "husky": {"hooks": {"pre-commit": "own"}}}' >"$R/package.json"
install_hooks
try_commit "feat: x"
expect "husky 4: its hook still runs" "$ran" "own "
install_hooks
if [[ "$RC" -eq 3 ]] && grep -qF '"pre-commit": "bash .cpf/scripts/hooks/pre-commit"' <<<"$OUT"; then
    pass "husky 4: the entry for package.json is printed"
else
    fail "husky 4 (rc=$RC): $OUT"
fi
echo '{"name": "x", "husky": {"hooks": {"pre-commit": "own && bash .cpf/scripts/hooks/pre-commit"}}}' >"$R/package.json"
install_hooks
expect "husky 4: with the entry it is satisfied; free hooks are installed" "$RC$([[ -x "$R/.git/hooks/commit-msg" ]] && echo y)" 0y

# lefthook: works chained, but writes its hooks anew.
hooks_repo lefthook
# shellcheck disable=SC2016
LEFTHOOK='#!/bin/sh
call_lefthook() { echo own >>"$HLOG"; }
call_lefthook run "pre-commit" "$@"'
printf '%s\n' "$LEFTHOOK" >"$R/.git/hooks/pre-commit"
chmod +x "$R/.git/hooks/pre-commit"
printf 'pre-commit:\n  commands:\n    own:\n      run: own\n' >"$R/lefthook.yml"
install_hooks
if [[ "$RC" -eq 3 ]] && grep -qF 'run: bash .cpf/scripts/hooks/pre-commit {0}' <<<"$OUT" \
    && [[ "$(cat "$R/.git/hooks/pre-commit")" == "$LEFTHOOK" ]]; then
    pass "lefthook: its hook stays, the lines for lefthook.yml are printed"
else
    fail "lefthook (rc=$RC): $OUT"
fi
mv "$R/.git/hooks/pre-commit" "$R/.git/hooks/pre-commit.cpf-chained"
cp "$R/.cpf/scripts/hooks/pre-commit" "$R/.git/hooks/pre-commit"
install_hooks
try_commit "feat: x"
expect "lefthook, chained by an earlier version: kept, both run" "$RC$ran" "0own "
printf '    cpf:\n      run: bash .cpf/scripts/hooks/pre-commit {0}\n' >>"$R/lefthook.yml"
install_hooks
expect "lefthook: with the lines its own hook is back" "$RC$([[ "$(cat "$R/.git/hooks/pre-commit")" == "$LEFTHOOK" ]] && echo y)" 0y

# pre-commit (Python): runs <hook>.legacy, the hook it found.
hooks_repo pytool
# shellcheck disable=SC2016
PYTOOL='#!/usr/bin/env bash
# File generated by pre-commit: https://pre-commit.com
ARGS=(hook-impl --hook-type=pre-commit)
HERE="$(cd "$(dirname "$0")" && pwd)"
echo own >>"$HLOG"
[[ ! -x "$HERE/pre-commit.legacy" ]] || "$HERE/pre-commit.legacy" "$@"'
printf '%s\n' "$PYTOOL" >"$R/.git/hooks/pre-commit"
chmod +x "$R/.git/hooks/pre-commit"
install_hooks
expect "pre-commit: chained" "$RC$([[ -x "$R/.git/hooks/pre-commit.cpf-chained" ]] && echo y)" 0y
try_commit "feat: x"
expect "pre-commit: its hook runs" "$ran$RC" "own 0"
# `pre-commit install` once more: cpf's hook becomes the legacy one.
mv "$R/.git/hooks/pre-commit" "$R/.git/hooks/pre-commit.legacy"
printf '%s\n' "$PYTOOL" >"$R/.git/hooks/pre-commit"
chmod +x "$R/.git/hooks/pre-commit"
install_hooks --check
expect "pre-commit: installed again, it runs cpf's as .legacy: nothing to report" "$RC$OUT" 0
install_hooks
echo 'AKIA''IOSFODNN7EXAMPLF' >"$R/k"
git -C "$R" add k
try_commit "feat: x"
expect "pre-commit: and cpf's hook runs, once" "$ran$RC$(grep -c 'checking staged files' <<<"$OUT")" "own 11"
git -C "$R" rm -q -f k
printf '%s\n' "$PYTOOL" >"$R/.git/hooks/pre-commit"
rm "$R/.git/hooks/pre-commit.legacy"
install_hooks --check
expect "pre-commit: installed with -f, it is reported" "$RC$(grep -c 'do not run.*: pre-commit;' <<<"$OUT")" 11

# A plain hook that looks at its own name cannot be renamed.
hooks_repo named
# shellcheck disable=SC2016
printf '#!/bin/sh\ncase "$0" in */pre-commit) echo own >>"$HLOG" ;; esac\n' >"$R/.git/hooks/pre-commit"
chmod +x "$R/.git/hooks/pre-commit"
install_hooks
try_commit "feat: x"
expect "a hook that reads \$0 stays in place and runs" "$ran" "own "
install_hooks
add_lines
install_hooks
expect "and with the printed line both run" "$RC$(grep -c 'Active: pre-commit' <<<"$OUT")" 01
# One that only finds its directory can be.
hooks_repo dirnamed
# shellcheck disable=SC2016
printf '#!/bin/sh\n. "$(dirname "$0")/common.sh"\n' >"$R/.git/hooks/pre-commit"
# shellcheck disable=SC2016
echo 'echo own >>"$HLOG"' >"$R/.git/hooks/common.sh"
chmod +x "$R/.git/hooks/pre-commit"
install_hooks
try_commit "feat: x"
expect "a hook that uses dirname \$0 is chained and runs" "$ran$([[ -e "$R/.git/hooks/pre-commit.cpf-chained" ]] && echo chained)" "own chained"
# A hook that was switched off (not executable) stays off.
hooks_repo offhook
# shellcheck disable=SC2016
printf '#!/bin/sh\necho own >>"$HLOG"\n' >"$R/.git/hooks/pre-commit"
chmod -x "$R/.git/hooks/pre-commit"
install_hooks
try_commit "feat: x"
expect "a hook without the executable bit is not switched on" "$ran" ""

# core.hooksPath outside the repository serves other repositories too.
hooks_repo outside
mkdir -p "$WORK/shared-hooks"
git -C "$R" config core.hooksPath "$WORK/shared-hooks"
install_hooks
expect "a hooks directory outside the repository is left alone" "$RC$(ls "$WORK/shared-hooks")" 3
# In the work tree, not husky's: missing hooks are added.
hooks_repo intree
mkdir "$R/.githooks"
# shellcheck disable=SC2016
printf '#!/bin/sh\necho own >>"$HLOG"\n' >"$R/.githooks/pre-commit"
chmod +x "$R/.githooks/pre-commit"
git -C "$R" config core.hooksPath .githooks
git -C "$R" add -A
git_commit "$R" "chore: hooks"
install_hooks
expect "committed hooks stay; the free ones are added" "$RC$(git -C "$R" status --porcelain -uall | grep -c '^??')$(git -C "$R" diff --name-only)" 34

# What an earlier version chained there stays chained when that works.
hooks_repo intree-old
mkdir "$R/.githooks"
git -C "$R" config core.hooksPath .githooks
cp "$R/.cpf/scripts/hooks/pre-commit" "$R/.githooks/pre-commit"
# shellcheck disable=SC2016
printf '#!/bin/sh\necho own >>"$HLOG"\n' >"$R/.githooks/pre-commit.cpf-chained"
chmod +x "$R"/.githooks/*
install_hooks
RESTORED="$(grep -c 'NOT ACTIVE' <<<"$OUT")"
try_commit "feat: x"
expect "an upgrade keeps cpf's hook and the plain one it chained in committed hooks" \
    "$RESTORED$ran$(grep -c '^# cpf-managed-hook' "$R/.githooks/pre-commit")" "0own 1"
install_hooks --check
expect "and --check agrees" "$RC$OUT" 0
# Another project's line is not this project's.
hooks_repo two-projects
mkdir -p "$R/app" "$R/.husky/_"
cp -R "$R/.cpf" "$R/app/.cpf"
git -C "$R" config core.hooksPath .husky/_
: >"$R/.husky/_/h"
for h in pre-commit commit-msg post-checkout post-merge post-rewrite; do
    echo "bash app/.cpf/scripts/hooks/$h \"\$@\" || exit" >"$R/.husky/$h"
    : >"$R/.husky/_/$h"
done
install_hooks
expect "a line that runs the hooks of app/ is not the top project's" "$RC$(grep -c 'NOT ACTIVE' <<<"$OUT")" 31
install_hooks --check
expect "nor for --check" "$RC" 1
RC=0
OUT="$(cd "$R/app" && bash .cpf/scripts/install-hooks.sh 2>&1)" || RC=$?
expect "for app/ it is" "$RC$(grep -c '^  Active:' <<<"$OUT")" 05
# Husky has not written its files: nothing runs, and that is no success.
rm -rf "$R/.husky/_"
RC=0
OUT="$(cd "$R/app" && bash .cpf/scripts/install-hooks.sh 2>&1)" || RC=$?
expect "hooks that git does not run yet: exit 3, not Done" "$RC$(grep -c '^  Not run:' <<<"$OUT")$(grep -c '^Done' <<<"$OUT")" 350

# Doctor and the session hook notice.
hooks_repo notice
echo '{"platform": "x", "tools": []}' >"$WORK/registry.json"
doctor() { OUT="$(bash "$R/.cpf/scripts/doctor.sh" --registry "$WORK/registry.json" --project-dir "$R" "$@" 2>&1)"; }
doctor
expect "doctor warns when the hooks are not installed" "$(grep -c "WARN: cpf's git hooks do not run" <<<"$OUT")" 1
install_hooks
doctor --output=json
expect "and not when they are" "$(jq -r .checks.git_hooks_active <<<"$OUT")" true
session "{\"hook_event_name\":\"SessionStart\",\"cwd\":\"$R\"}"
expect "nor does the session hook" "$RC$OUT" 0
# shellcheck disable=SC2016
printf '#!/bin/sh\n. "$(dirname "$0")/husky.sh"\n' >"$R/.git/hooks/pre-commit"
session "{\"hook_event_name\":\"SessionStart\",\"cwd\":\"$R\"}"
expect "a replaced hook is reported at the start of a session" "$(jq -r .systemMessage <<<"$OUT" | grep -c "^cpf: cpf's git hooks do not run.*: pre-commit; run: ")" 1
rm -rf "$R/.cpf/scripts/hooks"
session "{\"hook_event_name\":\"SessionStart\",\"cwd\":\"$R\"}"
expect "a project without cpf's git hooks has none to miss" "$RC$OUT" 0
unset HLOG

echo ""
echo "Results: $PASSED passed, $FAILED failed"
[[ "$FAILED" -eq 0 ]]
