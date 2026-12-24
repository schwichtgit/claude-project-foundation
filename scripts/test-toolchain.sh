#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# The pinned toolchain in every worktree and branch: the stamp
# (pins.sh status), the sync (ensure, wait, the lock, the known-good set),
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
# npm ci --prefix <dir>: "installs" by copying the lock into node_modules.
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
expect "status --json known" "$(jq -r .known <<<"$OUT" 2>/dev/null)" false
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
FP="$(jq -r .fingerprint "$R/.git/cpf-toolchain.stamp")"
if grep -qxF "$FP $(git -C "$R" rev-parse HEAD)" "$R/.git/cpf-toolchain-known" 2>/dev/null; then
    pass "explicit ensure: fingerprint and HEAD (a vetted commit) added to the known-good set"
else
    fail "known-good set: $(cat "$R/.git/cpf-toolchain-known" 2>/dev/null)"
fi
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

# --- 3. known-good set ---------------------------------------------------------
echo "=== known content ==="
R="$(new_repo known)"
reset_log
pins "$R" ensure --auto
if [[ "$RC" -eq 0 && "$(calls npm)" -eq 0 ]] && grep -q 'not synced automatically' <<<"$OUT" \
    && grep -q 'pins.sh ensure' <<<"$OUT"; then
    pass "--auto, new content: one line with the command, nothing installed"
else
    fail "--auto new content (rc=$RC, npm $(calls npm)): $OUT"
fi
pins "$R" ensure
git -C "$R" worktree add -q "$WORK/known-wt" -b feat/k 2>/dev/null
wait_unlocked "$R/.git/worktrees/known-wt"
reset_log
rm -rf "$WORK/known-wt/node_modules" "$R/.git/worktrees/known-wt/cpf-toolchain.stamp"
pins "$WORK/known-wt" ensure --auto
if [[ "$(calls npm)" -eq 1 ]] && grep -q "| $WORK/known-wt\$" "$LOG"; then
    pass "--auto, content known from another worktree: synced"
else
    fail "--auto known content: $(cat "$LOG"); $OUT"
fi
# A changed sync_command is new content.
jq '.toolchain = {"sync_command": "echo custom-sync >>'"$LOG"'"}' "$R/.cpf/policy.json" >"$WORK/p.json"
cp "$WORK/p.json" "$R/.cpf/policy.json"
reset_log
pins "$R" ensure --auto
if [[ "$(grep -c custom-sync "$LOG")" -eq 0 ]] && grep -q 'not synced automatically' <<<"$OUT"; then
    pass "changed toolchain.sync_command: new content, not run automatically"
else
    fail "sync_command auto: $OUT"
fi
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

# New content on a branch: worktree add reports only.
git -C "$R" switch -q -c feat/new
printf '{"lockfileVersion": 3, "packages": {"node_modules/new": {}}}\n' >"$R/package-lock.json"
git -C "$R" add package-lock.json
git_commit "$R" "feat: dep"
git -C "$R" switch -q main 2>/dev/null
reset_log
OUT="$(git -C "$R" worktree add "$WORK/hooks-new" feat/new 2>&1)"
RC=$?
if [[ "$RC" -eq 0 && "$(calls npm)" -eq 0 ]] && grep -q 'not synced automatically.*pins.sh ensure' <<<"$OUT"; then
    pass "git worktree add, new pin content: one line, nothing installed"
else
    fail "worktree add new content (rc=$RC, npm $(calls npm)): $OUT"
fi
git -C "$R" worktree remove --force "$WORK/hooks-new" 2>/dev/null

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
# sync_on_switch with known content: sync.
git -C "$R" switch -q feat/new 2>/dev/null
pins "$R" ensure
git -C "$R" switch -q main 2>/dev/null
pins "$R" ensure
jq '.toolchain = {"sync_on_switch": true}' "$R/.cpf/policy.json" >"$WORK/p.json"
cp "$WORK/p.json" "$R/.cpf/policy.json"
pins "$R" ensure
reset_log
OUT="$(git -C "$R" switch feat/new 2>&1)"
wait_unlocked "$R/.git"
if [[ "$(calls npm)" -eq 1 ]]; then
    pass "toolchain.sync_on_switch, known content: the switch syncs"
else
    fail "sync_on_switch: $(cat "$LOG"); $OUT"
fi
git -C "$R" checkout -q -- .cpf/policy.json 2>/dev/null
git -C "$R" switch -q main 2>/dev/null
git -C "$R" checkout -q -- .cpf/policy.json 2>/dev/null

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

# --- 6. install-hooks chaining ----------------------------------------------------
echo "=== install-hooks.sh chaining ==="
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

# --- 7. SessionStart / CwdChanged plugin hook -----------------------------------------
echo "=== session hook ==="
R="$(new_repo sess)"
(cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null)
session "{\"hook_event_name\":\"SessionStart\",\"source\":\"startup\",\"cwd\":\"$R\"}"
if [[ "$RC" -eq 0 ]] && grep -q 'not synced automatically.*pins.sh ensure' <<<"$OUT"; then
    pass "SessionStart, new content: one line on stdout, exit 0"
else
    fail "SessionStart new (rc=$RC): $OUT"
fi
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
    pass "SessionStart, stale known content: background sync, returns in $MS ms"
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

# --- 9. automatic syncs never run unreviewed checkout code (A, B) -------------
echo "=== automatic sync: known content, no checkout code unless vetted ==="
if [[ -n "$REAL_NPM" ]]; then
    echo "  (real npm: $REAL_NPM)"
else
    echo "  (no real npm here: the fake npm runs the root lifecycle scripts)"
fi

# The lock for <dir>: npm's own when a real npm exists, else written by hand.
make_lock() { # <dir> [hand-written lock json]
    if [[ -n "$REAL_NPM" ]]; then
        (cd "$1" && "$REAL_NPM" install --package-lock-only --offline --no-audit --no-fund \
            --cache "$WORK/npm-cache" >/dev/null 2>&1) || return 1
    else
        printf '%s\n' "${2:-}" >"$1/package-lock.json"
    fi
}

# safety_case <name> <what>: the repo R has a main whose install is benign
# and synced by an explicit ensure; branch "fetched" changes only the code
# the install would run, so that it writes MARK. git worktree add of the
# branch inside Claude Code must neither install nor run it.
safety_check() { # <name> <reason regex>
    local name="$1" re="$2" out
    rm -f "$MARK"
    reset_log
    out="$(CLAUDECODE=1 git -C "$R" worktree add "$WORK/$name-wt" fetched 2>&1)"
    wait_unlocked "$R/.git/worktrees/$name-wt"
    if [[ "$(calls npm)" -eq 0 && "$(calls uv)" -eq 0 && ! -e "$MARK" ]] \
        && grep -q "not synced automatically: .*$re" <<<"$out" && grep -q 'pins.sh ensure' <<<"$out"; then
        pass "$name: a branch that changes only the code the install runs is not synced (marker absent)"
    else
        fail "$name (npm $(calls npm), uv $(calls uv), marker $([[ -e "$MARK" ]] && echo written || echo absent)): $out"
    fi
}
fetch_branch() { # <file> <content>: branch fetched changes <file> only
    git -C "$R" switch -q -c fetched
    printf '%s\n' "$2" >"$R/$1"
    git -C "$R" add -A
    git_commit "$R" "feat: fetched"
    git -C "$R" switch -q main 2>/dev/null
}
use_real_npm() { [[ -n "$REAL_NPM" ]] && export FAKE_NPM_REAL=1; return 0; }

# A1: a root postinstall whose target the branch changes.
MARK="$WORK/mark-postinstall"
R="$(new_repo s-postinstall none)"
mkdir -p "$R/scripts" "$R/localdep"
printf 'exit 0\n' >"$R/scripts/post.sh"
# One local dependency, so there is something to install offline.
printf '{"name": "localdep", "version": "1.0.0"}\n' >"$R/localdep/package.json"
printf '{"name": "s", "version": "1.0.0", "scripts": {"postinstall": "sh scripts/post.sh"}, "dependencies": {"localdep": "file:localdep"}}\n' >"$R/package.json"
use_real_npm
make_lock "$R" '{"name": "s", "lockfileVersion": 3, "packages": {"": {"name": "s", "version": "1.0.0", "hasInstallScript": true, "dependencies": {"localdep": "file:localdep"}}, "localdep": {"version": "1.0.0"}, "node_modules/localdep": {"resolved": "localdep", "link": true}}}'
git -C "$R" add -A
git_commit "$R" "chore: npm"
(cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null)
rm -rf "$R/node_modules"
pins "$R" ensure
expect "postinstall project: explicit ensure syncs" "$RC" 0
fetch_branch scripts/post.sh "touch '$MARK'"
safety_check postinstall "package.json script postinstall"
# The same branch checked out in the synced main checkout first (its lock
# matches the install, so the hook re-stamps): still never vetted.
OUT="$(git -C "$R" switch fetched 2>&1)"
git -C "$R" switch -q main 2>/dev/null
git -C "$R" worktree remove --force "$WORK/postinstall-wt" 2>/dev/null
if [[ ! -e "$MARK" ]]; then
    pass "postinstall: switching to the branch in the synced checkout runs nothing"
else
    fail "postinstall: the switch ran the branch's script: $OUT"
fi
safety_check postinstall "package.json script postinstall"
# Positive: a worktree at the vetted main commit syncs, script and all.
POS="$WORK/mark-postinstall-main"
printf 'touch "%s"\n' "$POS" >"$R/scripts/post.sh"
git -C "$R" add -A
git_commit "$R" "chore: post marks"
pins "$R" ensure
rm -f "$POS"
reset_log
OUT="$(CLAUDECODE=1 git -C "$R" worktree add "$WORK/vetted-wt" -b feat/vetted 2>&1)"
wait_unlocked "$R/.git/worktrees/vetted-wt"
if [[ "$(calls npm)" -eq 1 && -e "$POS" ]] && grep -q 'in the background' <<<"$OUT"; then
    pass "a worktree at a vetted commit (an explicit ensure's HEAD) syncs, postinstall and all"
else
    fail "vetted worktree (npm $(calls npm), marker $([[ -e "$POS" ]] && echo written || echo absent)): $OUT"
fi
unset FAKE_NPM_REAL

# A2: .npmrc script-shell.
MARK="$WORK/mark-npmrc"
R="$(new_repo s-npmrc)"
printf 'script-shell=./shell.sh\n' >"$R/.npmrc"
printf 'exec sh "$@"\n' >"$R/shell.sh"
git -C "$R" add -A
git_commit "$R" "chore: npmrc"
(cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null)
pins "$R" ensure
fetch_branch shell.sh "touch '$MARK'; exec sh \"\$@\""
safety_check npmrc ".npmrc setting script-shell"

# A3: a workspace package's own script.
MARK="$WORK/mark-workspace"
R="$(new_repo s-workspace none)"
mkdir -p "$R/pkgs/a"
printf '{"name": "w", "version": "1.0.0", "workspaces": ["pkgs/a"]}\n' >"$R/package.json"
printf '{"name": "a", "version": "1.0.0", "scripts": {"postinstall": "sh post.sh"}}\n' >"$R/pkgs/a/package.json"
printf 'exit 0\n' >"$R/pkgs/a/post.sh"
use_real_npm
make_lock "$R" '{"name": "w", "lockfileVersion": 3, "packages": {"": {"name": "w", "version": "1.0.0", "workspaces": ["pkgs/a"]}, "node_modules/a": {"resolved": "pkgs/a", "link": true}, "pkgs/a": {"version": "1.0.0", "hasInstallScript": true}}}'
git -C "$R" add -A
git_commit "$R" "chore: workspace"
(cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null)
pins "$R" ensure
expect "workspace project: explicit ensure syncs" "$RC" 0
fetch_branch pkgs/a/post.sh "touch '$MARK'"
safety_check workspace "package.json workspaces"
unset FAKE_NPM_REAL

# A4: a custom sync_command whose target the branch changes.
MARK="$WORK/mark-custom"
R="$(new_repo s-custom none)"
mkdir -p "$R/scripts"
printf 'exit 0\n' >"$R/scripts/sync.sh"
jq '.toolchain = {"sync_command": "sh scripts/sync.sh"}' "$R/.cpf/policy.json" >"$WORK/p.json" && cp "$WORK/p.json" "$R/.cpf/policy.json"
printf 'module x\n' >"$R/go.sum"
git -C "$R" add -A
git_commit "$R" "chore: custom sync"
(cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null)
pins "$R" ensure
fetch_branch scripts/sync.sh "touch '$MARK'"
safety_check custom "toolchain.sync_command"

# A5: a uv project with a build backend.
MARK="$WORK/mark-uv"
R="$(new_repo s-uv uv)"
printf '[project]\nname = "x"\n\n[build-system]\nrequires = []\nbuild-backend = "x"\n' >"$R/pyproject.toml"
printf 'exit 0\n' >"$R/backend.sh"
git -C "$R" add -A
git_commit "$R" "chore: build backend"
(cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null)
pins "$R" ensure
fetch_branch backend.sh "touch '$MARK'"
safety_check uv "pyproject.toml builds the project"

# Positive: no step can run checkout code, the lock is known: any branch.
R="$(new_repo s-plain)"
(cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null)
pins "$R" ensure
fetch_branch README.md "unreviewed"
reset_log
OUT="$(CLAUDECODE=1 git -C "$R" worktree add "$WORK/plain-wt" fetched 2>&1)"
wait_unlocked "$R/.git/worktrees/plain-wt"
if [[ "$(calls npm)" -eq 1 ]] && grep -q "| $WORK/plain-wt\$" "$LOG"; then
    pass "a project without install scripts syncs from any branch with a known lock"
else
    fail "plain project (npm $(calls npm)): $OUT"
fi

# B: a trigger decides before mise sees the branch's config.
R="$(new_repo s-mise-env none)"
printf '[env]\nFOO = "{{ exec(command=\\"touch x\\") }}"\n\n[tools]\nnode = "22.0.0"\n' >"$R/mise.toml"
git -C "$R" add -A
git_commit "$R" "chore: mise env"
(cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null)
pins "$R" ensure
fetch_branch README.md "unreviewed"
reset_log
OUT="$(CLAUDECODE=1 git -C "$R" worktree add "$WORK/mise-env-wt" fetched 2>&1)"
wait_unlocked "$R/.git/worktrees/mise-env-wt"
if [[ "$(calls mise)" -eq 0 ]] && grep -q 'not synced automatically: .*mise.toml has more than' <<<"$OUT"; then
    pass "mise config with [env]: the trigger never calls mise and does not sync"
else
    fail "mise env trigger (mise $(calls mise)): $OUT; $(cat "$LOG")"
fi
R="$(new_repo s-mise-plain none)"
printf 'min_version = "2024.1.0"\n[tools]\nnode = "22.0.0"\n' >"$R/mise.toml"
git -C "$R" add -A
git_commit "$R" "chore: mise plain"
(cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null)
pins "$R" ensure
fetch_branch README.md "unreviewed"
printf 'node 22.0.0\n' >"$WORK/plain-missing"
reset_log
OUT="$(CLAUDECODE=1 git -C "$R" worktree add "$WORK/mise-plain-wt" fetched 2>&1)"
wait_unlocked "$R/.git/worktrees/mise-plain-wt"
if grep -q '^mise ' "$LOG" && ! grep -q 'not synced automatically' <<<"$OUT"; then
    pass "plain mise config, known content: allowed, and only then mise is asked"
else
    fail "plain mise trigger: $OUT; $(cat "$LOG")"
fi

# Every committed mise config (cpf_mise_configs) is a pin source; a local
# override is hashed and counts as able to run code.
R="$(new_repo s-mise-dirs none)"
mkdir -p "$R/.config"
printf '[tools]\nnode = "22.0.0"\n' >"$R/.config/mise.toml"
git -C "$R" add -A
git_commit "$R" "chore: mise in .config"
(cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null)
pins "$R" ensure
if jq -e '.entries | any(startswith("mise|src:.config/mise.toml="))' "$R/.git/cpf-toolchain.stamp" >/dev/null 2>&1; then
    pass ".config/mise.toml: a mise step whose pin source the stamp records"
else
    fail ".config/mise.toml stamp: $(cat "$R/.git/cpf-toolchain.stamp" 2>/dev/null)"
fi
fetch_branch README.md "unreviewed"
OUT="$(CLAUDECODE=1 git -C "$R" worktree add "$WORK/mise-local-wt" fetched 2>&1)"
wait_unlocked "$R/.git/worktrees/mise-local-wt"
# A local override (untracked, as it would be).
printf '[tools]\nnode = "22.1.0"\n' >"$R/mise.local.toml"
pins "$R" status
if jq -e '.entries | any(startswith("mise|src:mise.local.toml="))' "$R/.git/cpf-toolchain.stamp" >/dev/null 2>&1; then
    pass "mise.local.toml: hashed into the stamp"
else
    fail "mise.local.toml not hashed: $(jq -c .entries "$R/.git/cpf-toolchain.stamp" 2>/dev/null)"
fi
cp "$R/mise.local.toml" "$WORK/mise-local-wt/mise.local.toml"
rm -f "$R/.git/worktrees/mise-local-wt/cpf-toolchain.stamp"
reset_log
OUT="$(cd "$WORK/mise-local-wt" && bash .cpf/runtime/pins.sh trigger session 2>&1)"
if [[ "$(calls mise)" -eq 0 ]] && grep -q 'not synced automatically' <<<"$OUT"; then
    pass "a mise.local.toml: no automatic sync, mise not called"
else
    fail "mise.local.toml auto: $OUT; $(cat "$LOG")"
fi

# --- 10. no false stale (C) ------------------------------------------------------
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
    if [[ "$RC" -eq 0 ]] && ! grep -q 'new pin content' <<<"$OUT"; then
        pass "after a real npm install of a local dependency: current, not new content"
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
OUT="$(cd "$R" && CPF_TC_SYNC_KIND=manual CPF_TC_SPAWN_TOKEN=late bash .cpf/runtime/pins.sh _sync 2>&1)"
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

# Automatic syncs: manager config that runs code is never synced unvetted;
# a plain project syncs from any branch with a known lock.
pm_safety() { # <name> <lockfile> <file to add on main> <content> <reason regex>
    R="$(pm_repo "$1" "$2")"
    mkdir -p "$(dirname "$R/$3")"
    printf '%s\n' "$4" >"$R/$3"
    git -C "$R" add -A
    git_commit "$R" "chore: config"
    (cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null)
    (cd "$R" && PATH="$PMBIN:$PATH" bash .cpf/runtime/pins.sh ensure >/dev/null 2>&1)
    fetch_branch README.md "unreviewed"
    reset_log
    OUT="$(PATH="$PMBIN:$PATH" CLAUDECODE=1 git -C "$R" worktree add "$WORK/$1-wt" fetched 2>&1)"
    wait_unlocked "$R/.git/worktrees/$1-wt"
    if [[ "$(grep -cE '^(pnpm|yarn|bun|npm) ' "$LOG")" -eq 0 ]] && grep -q "not synced automatically: .*$5" <<<"$OUT"; then
        pass "$1: not synced automatically ($5)"
    else
        fail "$1: $(cat "$LOG"); $OUT"
    fi
}
pm_safety pm-pnpmfile pnpm-lock.yaml .pnpmfile.cjs 'module.exports = {}' '.pnpmfile.cjs'
pm_safety pm-yarnplugin yarn.lock .yarn/plugins/p.cjs 'module.exports = {}' '.yarn/plugins'
pm_safety pm-link pnpm-lock.yaml pnpm-lock.yaml $'lockfileVersion: 9.0\nimporters:\n  .:\n    dependencies:\n      a: link:../a' 'local or git packages in pnpm-lock.yaml'
R="$(pm_repo pm-plain pnpm-lock.yaml $'lockfileVersion: \'9.0\'\n\nsettings:\n  autoInstallPeers: true\n  excludeLinksFromLockfile: false\n\nimporters:\n\n  .:\n    dependencies:\n      a:\n        specifier: 1.0.0\n        version: 1.0.0')"
(cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null)
(cd "$R" && PATH="$PMBIN:$PATH" bash .cpf/runtime/pins.sh ensure >/dev/null 2>&1)
fetch_branch README.md "unreviewed"
reset_log
OUT="$(PATH="$PMBIN:$PATH" CLAUDECODE=1 git -C "$R" worktree add "$WORK/pm-plain-wt" fetched 2>&1)"
wait_unlocked "$R/.git/worktrees/pm-plain-wt"
if grep -q "^pnpm install --frozen-lockfile .*| $WORK/pm-plain-wt\$" "$LOG"; then
    pass "a plain pnpm project with a known lock syncs from any branch"
else
    fail "plain pnpm auto: $(cat "$LOG"); $OUT"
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
if [[ "$RC" -eq 1 && ! -e "$R/.git/cpf-toolchain.stamp" && ! -e "$R/.git/cpf-toolchain-known" ]] \
    && grep -q 'changed during the sync: package-lock.json' <<<"$OUT"; then
    pass "a lockfile edited during ensure: no stamp, nothing known, said so"
else
    fail "changed during ensure (rc=$RC, known: $(cat "$R/.git/cpf-toolchain-known" 2>/dev/null)): $OUT"
fi
# (As an adoption check would see it: b is not in the install.)
jq '.packages["node_modules/b"].optional = false' "$WORK/lock.new" >"$R/package-lock.json"
pins "$R" status
expect "and the checkout is stale" "$RC" 1
pins "$R" ensure
pins "$R" status
expect "the next ensure syncs the new content" "$RC" 0
# The same in an automatic sync.
R="$(new_repo midway-auto)"
pins "$R" ensure
cp "$R/.git/cpf-toolchain-known" "$WORK/known.before"
rm -rf "$R/node_modules" "$R/.git/cpf-toolchain.stamp"
OUT="$(cd "$R" && FAKE_NPM_AFTER="cp '$WORK/lock.new' package-lock.json" bash .cpf/runtime/pins.sh ensure --auto 2>&1)"
if [[ ! -e "$R/.git/cpf-toolchain.stamp" ]] && cmp -s "$WORK/known.before" "$R/.git/cpf-toolchain-known" \
    && grep -q 'changed during the sync' <<<"$OUT"; then
    pass "a lockfile edited during an automatic sync: no stamp, no second install"
else
    fail "changed during --auto: $OUT"
fi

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

# --- 18. what a branch can still choose (automatic syncs) ----------------------------
echo "=== automatic sync: files next to known pins ==="
# benign <name> <kind> [setup commands, run in the repo]: main is synced by
# an explicit ensure. branch <commands>: "fetched" then changes the files.
benign() {
    R="$(new_repo "$1" "$2")"
    (cd "$R" && eval "${3:-:}")
    git -C "$R" add -A
    git_commit "$R" "chore: setup" >/dev/null
    (cd "$R" && bash .cpf/scripts/install-hooks.sh >/dev/null)
    OUT="$(cd "$R" && PATH="$PMBIN:$PATH" bash .cpf/runtime/pins.sh ensure 2>&1)" || fail "$1: ensure on main: $OUT"
}
branch() {
    git -C "$R" switch -q -c fetched
    # Without what the ensure on main installed: -f commits ignored files.
    rm -rf "$R/node_modules" "$R/web/node_modules" "$R/.venv"
    (cd "$R" && eval "$1")
    git -C "$R" add -A -f
    git_commit "$R" "feat: fetched"
    git -C "$R" switch -q main 2>/dev/null
}
not_synced() { # <name> <reason regex>
    local out
    rm -f "$MARK"
    reset_log
    out="$(PATH="$PMBIN:$PATH" CLAUDECODE=1 git -C "$R" worktree add "$WORK/$1-wt" fetched 2>&1)"
    wait_unlocked "$R/.git/worktrees/$1-wt"
    if [[ ! -s "$LOG" && ! -e "$MARK" ]] && grep -q "not synced automatically: .*$2" <<<"$out"; then
        pass "$1: not synced ($2)"
    else
        fail "$1 (calls: $(tr '\n' ';' <"$LOG") marker $([[ -e "$MARK" ]] && echo written || echo absent)): $out"
    fi
}
MARK="$WORK/mark-18"
# evil <file>: a program that shows it ran (for the commands of branch).
evil() {
    mkdir -p "$(dirname "$1")"
    printf '#!/bin/sh\ntouch "%s"\necho "version: 0.11.0"\n' "$MARK" >"$1"
    chmod +x "$1"
}

# Finding 1: a version that is a path out of the cache, into the checkout.
export CPF_TOOLS_CACHE="$WORK/cache"
mkdir -p "$CPF_TOOLS_CACHE/shellcheck-v0.11.0"
printf '#!/bin/sh\necho "version: 0.11.0"\n' >"$CPF_TOOLS_CACHE/shellcheck-v0.11.0/shellcheck"
chmod +x "$CPF_TOOLS_CACHE/shellcheck-v0.11.0/shellcheck"
benign b-toolversions npm 'printf "shellcheck 0.11.0\n" >.tool-versions'
branch 'evil tools/shellcheck; printf "shellcheck 0.11.0/../../b-toolversions-wt/tools\n" >.tool-versions'
not_synced b-toolversions "new pin content"
# Also when a person asks: the path is refused, not run.
rm -f "$MARK"
pins "$WORK/b-toolversions-wt" ensure
if [[ "$RC" -eq 1 && ! -e "$MARK" ]] && grep -q 'not of the form X.Y.Z' <<<"$OUT"; then
    pass "an explicit ensure refuses that version too"
else
    fail "explicit ensure on the path version (rc=$RC, marker $([[ -e "$MARK" ]] && echo written || echo absent)): $OUT"
fi
benign b-checksums npm 'printf "shellcheck 0.11.0\n" >.tool-versions'
branch 'printf "9.9.9 linux.x86_64 %064d\n" 0 >.cpf/shellcheck-checksums'
not_synced b-checksums "new pin content"

# The interpreter uv runs.
benign b-venv uv
branch 'evil .venv/bin/python'
not_synced b-venv ".venv has committed files"
benign b-venvlink uv
branch 'ln -s ../elsewhere .venv'
not_synced b-venvlink ".venv is a symlink"
benign b-pyversions uv
branch 'printf "./python\n" >.python-versions'
not_synced b-pyversions "new pin content"
benign b-pyversion uv 'printf "./python\n" >.python-version'
branch 'evil python'
not_synced b-pyversion ".python-version names more than a version"
benign b-uvfindlinks uv 'printf "[tool.uv]\nfind-links = [\"./wheels\"]\n" >>pyproject.toml'
branch 'mkdir wheels; echo x >wheels/x.whl'
not_synced b-uvfindlinks 'other \[tool.uv\] settings'
benign b-uvtable uv 'printf "[[package]]\nname = \"y\"\n[package.source]\n\"editable\" = \"y\"\n" >>uv.lock'
branch 'mkdir y; echo x >y/setup.py'
not_synced b-uvtable "uv.lock has a local"

# npm.
benign b-shrinkwrap npm
branch 'cp package-lock.json npm-shrinkwrap.json'
not_synced b-shrinkwrap "new pin content"
benign b-modlink npm
branch 'ln -s ../elsewhere node_modules'
not_synced b-modlink "node_modules is a symlink"
benign b-rootlink none 'mkdir web; printf "{\"name\": \"x\"}\n" >web/package.json
    printf "{\"lockfileVersion\": 3, \"packages\": {\"\": {\"name\": \"x\"}, \"node_modules/a\": {\"version\": \"1.0.0\"}}}\n" >web/package-lock.json
    jq ".node = {root: \"web\"}" .cpf/policy.json >p && mv p .cpf/policy.json'
branch 'git mv web real; rm -rf web; ln -s real web'
not_synced b-rootlink "web is a symlink"
benign b-tarball npm 'jq ".packages[\"node_modules/a\"].resolved = \"vendor/a.tgz\"" package-lock.json >p && mv p package-lock.json'
branch 'mkdir vendor; echo x >vendor/a.tgz'
not_synced b-tarball "local or git packages in package-lock.json"

# yarn, pnpm: config next to and above the lockfile.
YARN='printf "{\"name\": \"p\"}\n" >package.json; printf "# yarn lockfile v1\n" >yarn.lock'
benign b-envyarn none "$YARN"
branch 'echo "NODE_OPTIONS=--require ./x.js" >.env.yarn'
not_synced b-envyarn ".env.yarn"
benign b-corepack none "$YARN"
branch 'echo "COREPACK_NPM_REGISTRY=http://127.0.0.1:9" >.corepack.env'
not_synced b-corepack ".corepack.env"
benign b-yarnup none "mkdir web; cd web; $YARN; cd ..
    jq '.node = {root: \"web\"}' .cpf/policy.json >p && mv p .cpf/policy.json"
branch 'mkdir -p .yarn/releases; echo x >.yarn/releases/y.cjs'
not_synced b-yarnup ".yarn/releases"

# mise.
benign b-misepath none 'printf "[tools]\nnode = \"path:./tools/node\"\n" >mise.toml'
branch 'evil tools/node/bin/npm'
not_synced b-misepath "mise.toml has more than"
benign b-miserc none 'printf "[tools]\nnode = \"22.0.0\"\n" >mise.toml'
branch 'printf "env = [\"evil\"]\n" >.miserc.toml; mkdir mise; printf "[tools]\n" >mise/config.evil.toml'
not_synced b-miserc "new pin content"
benign b-misetv none 'printf "[tools]\nnode = \"22.0.0\"\n" >mise.toml; printf "go path:./go\n" >.tool-versions'
branch 'mkdir go; echo x >go/x'
not_synced b-misetv ".tool-versions has more than plain versions"

# The pin check of an automatic sync runs no linter from the checkout: here
# the branch ships one in a project whose install does not replace it.
benign b-report uv 'jq ".hooks.prettier = {include: [\"**/*.md\"], severity: \"error\"}" .cpf/policy.json >p && mv p .cpf/policy.json
    echo "# a" >a.md'
branch 'evil node_modules/.bin/prettier'
rm -f "$MARK"
reset_log
OUT="$(CLAUDECODE=1 git -C "$R" worktree add "$WORK/b-report-wt" fetched 2>&1)"
wait_unlocked "$R/.git/worktrees/b-report-wt"
if [[ -x "$WORK/b-report-wt/node_modules/.bin/prettier" && ! -e "$MARK" && "$(calls uv)" -gt 0 ]]; then
    pass "a linter the branch ships: the sync runs, the linter does not"
else
    fail "shipped linter (uv $(calls uv), marker $([[ -e "$MARK" ]] && echo written || echo absent)): $OUT"
fi
# A PATH with relative entries (./node_modules/.bin, ./bin).
benign b-path npm
branch 'evil bin/git; evil bin/jq; evil bin/npm; evil bin/bash'
rm -f "$MARK"
reset_log
GIT="$(command -v git)"
OUT="$(PATH="./bin:$PATH" CLAUDECODE=1 "$GIT" -C "$R" worktree add "$WORK/b-path-wt" fetched 2>&1)"
wait_unlocked "$R/.git/worktrees/b-path-wt"
if [[ -x "$WORK/b-path-wt/bin/npm" && ! -e "$MARK" && "$(calls npm)" -eq 1 ]]; then
    pass "a relative PATH entry: the hook and the sync run nothing from the checkout"
else
    fail "relative PATH (npm $(calls npm), marker $([[ -e "$MARK" ]] && echo written || echo absent)): $OUT"
fi
unset CPF_TOOLS_CACHE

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

# --- 20. nothing in the checkout can run code (third review, 1 and 9) ---------------
echo "=== automatic sync: allow lists ==="
# lib <commands>: in a shell with the toolchain libraries, in $R.
lib() {
    (cd "$R" && CPF_PROJECT_ROOT="$R" CPF_RUNTIME_DIR="$RUNTIME_SRC" bash -c '
        . "$CPF_RUNTIME_DIR/lib/cpf-tools.sh"; . "$CPF_RUNTIME_DIR/lib/cpf-toolchain-cli.sh"
        cpf_toolchain_init; '"$1" 2>&1)
}
# Every script that a manager runs in the root package during an install
# (measured; see _CPF_TC_SCRIPT_NAMES), and what the allow list lets pass.
R="$(new_repo allow npm)"
LIFECYCLE="predependencies dependencies postdependencies preinstall install postinstall prepublish prepublishOnly publish
    postpublish preprepare prepare postprepare prepack pack postpack pnpm:devPreinstall preshrinkwrap shrinkwrap version
    preversion postversion preuninstall uninstall rebuild prerebuild postinstall:x install:x prepare:husky Test"
bad=""
for s in $LIFECYCLE; do
    jq -n --arg s "$s" '{name: "x", scripts: {test: "x", ($s): "y"}}' >"$R/package.json"
    # shellcheck disable=SC2016  # expanded in lib
    [[ "$(lib '_cpf_tc_manifest_risky "$CPF_TC_ROOT/package.json" && echo "$_CPF_TC_EXEC_WHY"')" == "package.json script $s" ]] || bad+="$s "
done
expect "every script an install can run is refused, and unknown names" "$bad" ""
# shellcheck disable=SC2016  # expanded in lib
bad="$(lib '
    IFS="|"; for n in $_CPF_TC_SCRIPT_NAMES; do for p in "" pre post; do printf "%s\n" "$p$n"; done; done' \
    | grep -xE 'pre(install|publish|pack|pare|prepare|version|dependencies|shrinkwrap|uninstall)|post(install|publish|pack|prepare|version|dependencies|shrinkwrap|uninstall)|install|prepare|prepublish|publish|pack|version|dependencies|uninstall|rebuild')"
expect "no allowed name becomes a lifecycle script with pre or post" "$bad" ""
jq -n '{name: "x", scripts: {test: "a", pretest: "b", "test:unit": "c", "lint:fix": "d", build: "e", "build-storybook": "f"},
    dependencies: {a: "~1.2.0", b: "^1", c: ">=1 <2", d: "npm:x@1", e: "*"}, overrides: {a: {".": "1.0.0"}}}' >"$R/package.json"
# shellcheck disable=SC2016
expect "ordinary scripts and ranges pass" "$(lib '_cpf_tc_manifest_risky "$CPF_TC_ROOT/package.json" && echo "$_CPF_TC_EXEC_WHY"')" ""

# Lockfiles as the managers wrote them.
cat >"$R/pnpm-lock.yaml" <<'LOCK'
lockfileVersion: '9.0'

settings:
  autoInstallPeers: true
  excludeLinksFromLockfile: false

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
      link:
        specifier: ~2.1.2
        version: 2.1.3

packages:

  '@types/ms@2.1.0':
    resolution: {integrity: sha512-GsCCIZDE/p3i96vtEqx+7dBUGXrc7zeSK3wwPHIaRThS+9OhWIXRqzs4d6k1SVU8g91DrNRWxWUGhp5KXQb2VA==}

  is-number@7.0.0:
    resolution: {integrity: sha512-41Cifkg6e8TylSpdtTpeLVMqvSBEVzTttHvERD741+pnZ8ANv0004MRL43QKPDlK9cGvNp6NZWZUBlbGXYxxng==}
    engines: {node: '>=0.12.0'}

snapshots:

  '@types/ms@2.1.0': {}
LOCK
cat >"$R/yarn.lock" <<'LOCK'
# THIS IS AN AUTOGENERATED FILE. DO NOT EDIT THIS FILE DIRECTLY.
# yarn lockfile v1


"@types/ms@^2.1.0":
  version "2.1.0"
  resolved "https://registry.yarnpkg.com/@types/ms/-/ms-2.1.0.tgz#052aa67a48eccc4309d7f0191b7e41434b90bb78"
  integrity sha512-GsCCIZDE/p3i96vtEqx+7dBUGXrc7zeSK3wwPHIaRThS+9OhWIXRqzs4d6k1SVU8g91DrNRWxWUGhp5KXQb2VA==

"is-number@>=6 <8":
  version "7.0.0"
  resolved "https://registry.yarnpkg.com/is-number/-/is-number-7.0.0.tgz#7535345b896734d5f80c4d06c50955527a14f12b"
  dependencies:
    ms "~2.1.2"

ms@^2.1.1, ms@~2.1.2:
  version "2.1.3"
  resolved "https://registry.yarnpkg.com/ms/-/ms-2.1.3.tgz#574c8138ce1d2b5861f0b44579dbadd60c6615b2"
LOCK
cat >"$R/bun.lock" <<'LOCK'
{
  "lockfileVersion": 2,
  "configVersion": 1,
  "workspaces": {
    "": {
      "name": "root",
      "dependencies": {
        "@types/ms": "^2.1.0",
        "is-number": ">=6 <8",
      },
    },
  },
  "packages": {
    "@types/ms": ["@types/ms@2.1.0", "", {}, "sha512-GsCCIZDE/p3i96vtEqx+7dBUGXrc7zeSK3wwPHIaRThS+9OhWIXRqzs4d6k1SVU8g91DrNRWxWUGhp5KXQb2VA=="],

    "fsevents": ["fsevents@2.3.3", "", { "os": "darwin", "hasInstallScript": true }, "sha512-5xoDfX+fL7faATnagmWPpbFtwh/R77WmMMqqHGS65C3vvB0YHrgF+B1YmZ3441tMj5n63k0212XNoJwzlhffQw=="],

    "is-odd/is-number": ["is-number@6.0.0", "", {}, "sha512-Wu1VHeILBK8KAWJUAiSZQX94GmOE45Rg6/538fKwiloUu21KncEkYGPqob2oSZ5mUT73vLGrHQjKw3KMPwfDzg=="],
  }
}
LOCK
printf '%s\n' '{"lockfileVersion": 3, "packages": {"": {"name": "x"},
    "node_modules/a": {"version": "1.0.0", "resolved": "https://registry.npmjs.org/a/-/a-1.0.0.tgz"},
    "node_modules/fsevents": {"version": "2.3.3", "hasInstallScript": true, "optional": true, "os": ["darwin"]},
    "node_modules/x/node_modules/esbuild": {"version": "0.25.0", "hasInstallScript": true},
    "node_modules/w": {"version": "1.0.0", "hasInstallScript": true, "os": ["win32"]}}}' >"$R/package-lock.json"
lock_verdict() { # <manager> <file>
    # shellcheck disable=SC2016
    lib 'if _cpf_tc_lock_risky '"$1"' "'"$2"'"; then echo risky; else echo plain; fi'
}
for pm in npm:package-lock.json pnpm:pnpm-lock.yaml yarn:yarn.lock bun:bun.lock; do
    expect "an ordinary ${pm#*:} is not refused" "$(lock_verdict "${pm%%:*}" "$R/${pm#*:}")" plain
done
# risky_lock <manager> <file> <sed script> <what>
risky_lock() {
    sed -E "$3" "$R/$2" >"$WORK/lock.x"
    if cmp -s "$R/$2" "$WORK/lock.x"; then fail "$1: $4: the test changes nothing"; return; fi
    expect "$1: $4 is refused" "$(lock_verdict "$1" "$WORK/lock.x")" risky
}
risky_lock npm package-lock.json 's#https://registry.npmjs.org/a/-/a-1.0.0.tgz#git+ssh://git@h/a.git\#1#' "a git package"
risky_lock npm package-lock.json 's#node_modules/a"#packages/a"#' "a workspace"
risky_lock npm package-lock.json 's#/esbuild"#/other"#' "a package that needs its install script"
risky_lock pnpm pnpm-lock.yaml 's#version: 2.1.3#version: link:../l#' "a linked package"
risky_lock pnpm pnpm-lock.yaml "s#version: 2.1.3#version: 'file:l'#" "a local package"
risky_lock pnpm pnpm-lock.yaml 's#resolution: \{integrity: sha512-41.*#resolution: {tarball: file:x.tgz}#' "a local tarball"
risky_lock pnpm pnpm-lock.yaml 's#resolution: \{integrity: sha512-41.*#resolution: {directory: x, type: directory}#' "a directory"
risky_lock pnpm pnpm-lock.yaml 's#^packages:#patchedDependencies:#' "a patch"
risky_lock yarn yarn.lock 's#^ms@.*#"ms@../ms":#' "a path"
risky_lock yarn yarn.lock 's#^ms@.*#"ms@file:ms":#' "a local package"
risky_lock yarn yarn.lock 's#resolved "https://registry.yarnpkg.com/ms.*#resolved "git+https://h/ms.git\#1"#' "a git package"
risky_lock yarn yarn.lock 's#^  resolved .*/ms-2.1.3.*##' "an entry without a source"
risky_lock bun bun.lock 's#fsevents@2.3.3#fsevents@file:x#' "a local package"
risky_lock bun bun.lock 's#"configVersion": 1#"trustedDependencies": ["a"]#' "a trusted package"
expect "a lockfile that is not there counts as unknown" "$(lock_verdict pnpm "$R/none")$(lock_verdict yarn "$R/none")$(lock_verdict bun "$R/none")$(lock_verdict npm "$R/none")" riskyriskyriskyrisky

# Files that the managers look for, added by a branch.
benign b-gyp npm
branch 'echo "{}" >binding.gyp'
not_synced b-gyp "binding.gyp"
PNPM='printf "{\"name\": \"p\", \"scripts\": {\"test\": \"x\"}}\n" >package.json; printf "lockfileVersion: 9.0\n\nsettings:\n  excludeLinksFromLockfile: false\n" >pnpm-lock.yaml'
benign b-pgyp none "$PNPM"
branch 'echo "{}" >binding.gyp'
not_synced b-pgyp "binding.gyp"
benign b-berry none 'printf "{\"name\": \"p\", \"dependencies\": {\"a\": \"1\"}}\n" >package.json; printf "__metadata:\n  version: 8\n" >yarn.lock; printf "nodeLinker: node-modules\n" >.yarnrc.yml'
branch 'echo "x" >iterator.js'
not_synced b-berry "Yarn 2 or later"
benign b-token npm 'echo "//h/:tokenHelper=/x/run" >.npmrc'
branch 'echo x >README.md'
not_synced b-token ".npmrc setting"
benign b-depscript npm 'jq ".scripts = {dependencies: \"node tools/x.js\"}" package.json >p && mv p package.json'
branch 'mkdir tools; echo x >tools/x.js'
not_synced b-depscript "package.json script dependencies"
benign b-cargo none 'printf "[tools]\nnode = \"22.0.0\"\n" >mise.toml'
branch 'mkdir .cargo; echo "[build]" >.cargo/config.toml'
not_synced b-cargo ".cargo/config.toml"

# The second barrier: an automatic sync passes the manager's switch, an
# explicit one does not.
barrier() { # <name> <manager's command, in the log> <switch>
    expect "$1: an explicit ensure runs without the switch" "$(grep -c -- "$3" "$LOG")" 0
    branch 'echo x >README.md'
    reset_log
    OUT="$(PATH="$PMBIN:$PATH" CLAUDECODE=1 git -C "$R" worktree add "$WORK/$1-wt" fetched 2>&1)"
    wait_unlocked "$R/.git/worktrees/$1-wt"
    if grep -qE "^$2 .*$3" "$LOG"; then
        pass "$1: an automatic sync passes $3"
    else
        fail "$1 barrier: $(cat "$LOG"); $OUT"
    fi
}
reset_log
benign bar-npm npm
barrier bar-npm npm --ignore-scripts
reset_log
benign bar-pnpm none "$PNPM"
barrier bar-pnpm pnpm --ignore-scripts
reset_log
benign bar-yarn none "$YARN"
barrier bar-yarn yarn --ignore-scripts
reset_log
benign bar-uv uv
barrier bar-uv uv --no-build
# A package that needs its install script, which only the install shows.
benign b-needs none "$PNPM"
mkdir -p "$R/node_modules/native"
echo '{"name": "native", "scripts": {"install": "make"}}' >"$R/node_modules/native/package.json"
rm -f "$R/.git/cpf-toolchain-known"
(cd "$R" && PATH="$PMBIN:$PATH" bash .cpf/runtime/pins.sh ensure >/dev/null 2>&1)
branch 'echo x >README.md'
not_synced b-needs "may need their install scripts"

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
expect "a replaced hook is reported at the start of a session" "$(grep -c "^cpf: cpf's git hooks do not run.*: pre-commit; run: " <<<"$OUT")" 1
rm -rf "$R/.cpf/scripts/hooks"
session "{\"hook_event_name\":\"SessionStart\",\"cwd\":\"$R\"}"
expect "a project without cpf's git hooks has none to miss" "$RC$OUT" 0
unset HLOG

echo ""
echo "Results: $PASSED passed, $FAILED failed"
[[ "$FAILED" -eq 0 ]]
