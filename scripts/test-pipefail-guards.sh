#!/bin/bash
set -euo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# Regression test: guard checks must catch a match near the start of a
# large input. Under `set -o pipefail`, `echo "$x" | grep -q PAT` exits on
# the first match; echo then dies of SIGPIPE writing the rest, and the
# pipeline reads as "no match" (shellcheck SC2337). The secret scan in the
# scaffold pre-commit missed a key on line 1 of a 400 KB file 50 times out
# of 50. Each check here gets a match on line 1 followed by ~400 KB.

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
HOOKS="$REPO_ROOT/.claude-plugin/hooks"
RUNTIME="$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/runtime"
PRE_COMMIT="$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/scripts/hooks/pre-commit"
PASS=0
FAIL=0
RUNS=5

pass() {
    echo "PASS: $1"
    PASS=$((PASS + 1))
}
fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
}

WORK="$(mktemp -d)"
WORK="$(cd -P "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

# ~400 KB of filler, 4000 lines of 100 characters.
FILLER="$(head -c 400000 /dev/zero | tr '\0' 'x' | fold -w 100)"

# expect_every <label> <want_rc> <command...>: the command must exit
# <want_rc> on every one of $RUNS runs (the race is intermittent on small
# inputs and near-certain on large ones).
expect_every() {
    local label="$1" want="$2" i rc misses=0
    shift 2
    for ((i = 0; i < RUNS; i++)); do
        rc=0
        "$@" >/dev/null 2>&1 || rc=$?
        [[ "$rc" -eq "$want" ]] || misses=$((misses + 1))
    done
    if [[ "$misses" -eq 0 ]]; then
        pass "$label"
    else
        fail "$label ($misses of $RUNS runs did not exit $want)"
    fi
}

# --- validate-bash.sh: a dangerous command followed by a large heredoc ---
# The inputs go through files: Linux caps one argument at 128 KB, so
# `jq --arg` with 400 KB fails there (macOS allows it).
CMD_JSON="$WORK/cmd.json"
printf 'rm -rf /\n%s\n' "$FILLER" >"$WORK/cmd.txt"
jq -n --rawfile c "$WORK/cmd.txt" '{tool_name: "Bash", tool_input: {command: $c}}' >"$CMD_JSON"
run_validate_bash() { bash "$HOOKS/validate-bash.sh" <"$CMD_JSON"; }
expect_every "validate-bash blocks rm -rf / before 400 KB of text" 2 run_validate_bash

# --- validate-pr.sh: `gh pr create` must be recognised in a long command ---
PR_JSON="$WORK/pr.json"
printf '%s\n%s\n' 'gh pr create --title "feat: add the thing 🚀" --body "x"' "$FILLER" >"$WORK/pr.txt"
jq -n --rawfile c "$WORK/pr.txt" '{tool_name: "Bash", tool_input: {command: $c}}' >"$PR_JSON"
run_validate_pr() { bash "$HOOKS/validate-pr.sh" <"$PR_JSON"; }
expect_every "validate-pr checks a PR title in a long command" 2 run_validate_pr

# --- commit-check.sh: standalone 'Claude' on line 1 of a long text ---
TEXT="$WORK/body.md"
{
    echo "Claude wrote this."
    printf '%s\n' "$FILLER"
} >"$TEXT"
run_commit_check() { bash "$RUNTIME/commit-check.sh" --text-file "$TEXT"; }
if run_commit_check >/dev/null 2>&1; then
    fail "commit-check: standalone 'Claude' in a long text was not reported"
else
    expect_every "commit-check reports standalone 'Claude' in a long text" 1 run_commit_check
fi

# --- pre-commit secret scan: AWS key on line 1 of a 400 KB staged file ---
REPO="$WORK/repo"
git init -q -b feat "$REPO"
# The secret rules are in the projected runtime.
mkdir -p "$REPO/.cpf"
cp -R "$RUNTIME" "$REPO/.cpf/runtime"
{
    # Built from two parts so this file itself holds no key pattern.
    echo "aws_access_key_id = AKIA""ABCDEFGHIJKLMNOP"
    printf '%s\n' "$FILLER"
} >"$REPO/big.txt"
git -C "$REPO" add big.txt
run_pre_commit() { (cd "$REPO" && bash "$PRE_COMMIT") 2>&1; }
misses=0
for ((i = 0; i < RUNS; i++)); do
    grep -q 'SECRET: AWS key pattern in big.txt' <<<"$(run_pre_commit || true)" \
        || misses=$((misses + 1))
done
if [[ "$misses" -eq 0 ]]; then
    pass "pre-commit finds an AWS key on line 1 of a 400 KB file"
else
    fail "pre-commit missed the AWS key in $misses of $RUNS runs"
fi

# --- static: no echo/printf piped into grep -q in pipefail code ---
offenders="$(cd "$REPO_ROOT" && git grep -n -E '(^|[^|])\|[[:space:]]*grep[[:space:]]+(-[a-zA-Z]*q|--quiet)' -- .claude-plugin || true)"
if [[ -z "$offenders" ]]; then
    pass "no pipe into grep -q under .claude-plugin"
else
    fail "pipe into grep -q found (use grep -q PAT <<<\"\$x\"):"
    echo "$offenders"
fi

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
