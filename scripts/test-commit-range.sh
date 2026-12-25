#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# commit-check.sh must never pass on input it could not read:
# - --range: a range git cannot resolve, an empty argument or side, no
#   repository, and a shallow clone that ends inside the range all fail;
#   an empty but valid range passes;
# - --text-file: a missing or unreadable file fails.

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CC="$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/runtime/commit-check.sh"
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

WORK="$(mktemp -d)"
WORK="$(cd -P "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

# run <dir> <args...>: sets RC and OUT.
run() {
    local dir="$1"
    shift
    RC=0
    OUT="$(cd "$dir" && bash "$CC" "$@" 2>&1)" || RC=$?
}
# fails_with <label> <text>: the last run failed and said <text>.
fails_with() {
    if [[ "$RC" -ne 0 ]] && grep -qF -- "$2" <<<"$OUT"; then
        pass "$1 (rc $RC)"
    else
        fail "$1: rc $RC, output: $OUT"
    fi
}

R="$WORK/repo"
git init -q -b main "$R"
git -C "$R" commit -q --allow-empty -m "chore: base"
git -C "$R" switch -q -c feat/long
git -C "$R" commit -q --allow-empty -m "Added stuff"
for i in $(seq 2 25); do
    git -C "$R" commit -q --allow-empty -m "feat: step $i"
done
echo x >"$R/tracked.txt"

echo "=== --range: what git cannot resolve fails ==="
run "$R" --range "nope..HEAD"
fails_with "unknown base" "nope..HEAD"
if grep -q '^fatal:' <<<"$OUT"; then
    pass "git's own message is shown"
else
    fail "git's message is missing: $OUT"
fi
run "$R" --range "main..nope"
fails_with "unknown head" "main..nope"
run "$R" --range "0000000000000000000000000000000000000000..HEAD"
fails_with "all-zero base" "0000000000..HEAD"
run "$R" --range "origin/main..HEAD"
fails_with "target branch not fetched" "origin/main..HEAD"
run "$R" --range ""
fails_with "empty range" "--range"
run "$R" --range
fails_with "--range without a value" "--range"
run "$R" --range ".."
fails_with "both sides empty" "--range"
run "$R" --range "..HEAD"
fails_with "empty base" "--range"
run "$R" --range "main.."
fails_with "empty head" "--range"
run "$R" --range "HEAD"
fails_with "a revision, not a range" "--range"
run "$R" --range "tracked.txt"
fails_with "a file name, not a range" "--range"
run "$R" --range "--all..HEAD"
fails_with "an option, not a range" "--all..HEAD"
mkdir "$WORK/plain"
run "$WORK/plain" --range "main..HEAD"
fails_with "outside a repository" "main..HEAD"

echo ""
echo "=== --range: valid ranges ==="
run "$R" --range "HEAD..HEAD"
if [[ "$RC" -eq 0 ]]; then pass "an empty range passes"; else fail "an empty range: rc $RC, $OUT"; fi
run "$R" --range "main..HEAD"
fails_with "the invalid first of 25 commits is found" "does not match conventional commit format"
run "$R" --range "HEAD~5..HEAD"
if [[ "$RC" -eq 0 ]]; then pass "valid commits pass"; else fail "valid commits: rc $RC, $OUT"; fi

git -C "$R" switch -q -c deps
git -C "$R" commit -q --allow-empty -m "chore(deps): bump enhanced-resolve from 5.17.0 to 5.18.0"
git -C "$R" commit -q --allow-empty -m "chore(deps): bump polished from 4.1.0 to 4.2.0"
run "$R" --range "HEAD~2..HEAD"
if [[ "$RC" -eq 0 ]]; then pass "Dependabot subjects pass"; else fail "Dependabot subjects: rc $RC, $OUT"; fi
git -C "$R" commit -q --allow-empty -m "Merge branch 'x' into y"
run "$R" --range "HEAD~1..HEAD"
fails_with "a commit with one parent, titled like a merge" "does not match conventional commit format"
git -C "$R" switch -q feat/long

echo ""
echo "=== --range: a shallow clone cannot hide commits ==="
# What GitLab's default GIT_DEPTH (20) and a shallow Jenkins clone do.
git clone -q --depth 20 --branch feat/long "file://$R" "$WORK/shallow" 2>/dev/null
git -C "$WORK/shallow" fetch -q origin +main:refs/remotes/origin/main 2>/dev/null
run "$WORK/shallow" --range "origin/main..HEAD"
fails_with "depth 20, 25 commits" "shallow"
git -C "$WORK/shallow" fetch -q --unshallow origin
run "$WORK/shallow" --range "origin/main..HEAD"
fails_with "after --unshallow the invalid commit is found" "does not match conventional commit format"
git clone -q --depth 20 --branch feat/long "file://$R" "$WORK/shallow2" 2>/dev/null
run "$WORK/shallow2" --range "HEAD~5..HEAD"
if [[ "$RC" -eq 0 ]]; then
    pass "a shallow clone that holds the whole range passes"
else
    fail "a shallow clone that holds the whole range: rc $RC, $OUT"
fi

echo ""
echo "=== --text-file: input that cannot be read fails ==="
printf 'Adds a login form.\n' >"$WORK/body.md"
run "$WORK" --text-file "$WORK/body.md"
if [[ "$RC" -eq 0 ]]; then pass "a readable file passes"; else fail "a readable file: rc $RC, $OUT"; fi
: >"$WORK/empty.md"
run "$WORK" --text-file "$WORK/empty.md"
if [[ "$RC" -eq 0 ]]; then pass "an empty description passes"; else fail "an empty description: rc $RC, $OUT"; fi
run "$WORK" --text-file "$WORK/none.md"
fails_with "missing file" "none.md"
run "$WORK" --text-file ""
fails_with "empty file name" "--text-file"
run "$WORK" --text-file "$WORK"
fails_with "a directory" "$WORK"
if [[ "$(id -u)" -ne 0 ]]; then
    cp "$WORK/body.md" "$WORK/locked.md"
    chmod 000 "$WORK/locked.md"
    run "$WORK" --text-file "$WORK/locked.md"
    fails_with "unreadable file" "locked.md"
fi

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
