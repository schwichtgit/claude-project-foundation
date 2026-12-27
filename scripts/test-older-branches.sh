#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# .git/hooks is shared by every worktree and branch, so the installed hooks
# also run on branches of an older cpf release. There they run that branch's
# own hook. With the files of each release, from its tag.

unset CLAUDECODE CLAUDE_PROJECT_DIR CLAUDE_PLUGIN_ROOT CPF_OLDER_HOOK
REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SCAFFOLD="$REPO_ROOT/.claude-plugin/scaffold/common"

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

TAGS=(v0.1.0-alpha.10 v0.1.0-alpha.12 v0.1.0-alpha.13 v0.1.0-alpha.14)
for tag in "${TAGS[@]}"; do
    git -C "$REPO_ROOT" rev-parse -q --verify "refs/tags/$tag" >/dev/null 2>&1 \
        || cpf_test_skip "no tag $tag (git fetch --tags)"
done
SHELLCHECK="$(cpf_test_pinned_shellcheck)" || cpf_test_skip "pinned shellcheck not available"

WORK="$(mktemp -d)"
[[ -n "$WORK" ]] || exit 1
WORK="$(cd -P "$WORK" && pwd -P)"
trap 'rm -rf "${WORK:?}"' EXIT
cd "$WORK" || exit 1
# The older hooks take shellcheck from PATH.
mkdir "$WORK/bin"
ln -s "$SHELLCHECK" "$WORK/bin/shellcheck"
export PATH="$WORK/bin:$PATH"

# try <dir> <message> [git arguments]: a real commit; sets RC and OUT.
try() {
    local dir="$1" message="$2"
    shift 2
    RC=0
    OUT="$(cd "$dir" && git commit -m "$message" "$@" 2>&1 </dev/null)" || RC=$?
}
want() { # <label> <0|1> <text in the output>
    if [[ "$RC" -eq "$2" && "$OUT" == *"$3"* ]]; then pass "$1"; else fail "$1 (rc=$RC, wanted \"$3\"): $OUT"; fi
}

for tag in "${TAGS[@]}"; do
    v="${tag#v0.1.0-}"
    R="$WORK/$v"
    mkdir "$R"
    git -C "$R" init -q -b old
    # As the release projects it; before alpha.12 in scripts/.
    git -C "$REPO_ROOT" archive "$tag" .claude-plugin/scaffold/common | tar -x -C "$R" -f - || fail "$v: no files"
    at=.cpf
    [[ -d "$R/.claude-plugin/scaffold/common/.cpf" ]] || at=scripts
    mv "$R/.claude-plugin/scaffold/common/$at" "$R/$at"
    rm -rf "${R:?}/.claude-plugin"
    mkdir -p "$R/.cpf"
    printf '{"hooks": {"verify-quality": {"orchestrator": "none", "severity": "error"}}}\n' >"$R/.cpf/policy.json"
    # A project file, so that alpha.10 to 13 lint the shell files.
    printf '{"name": "x"}\n' >"$R/package.json"
    git -C "$R" add -A
    git -C "$R" commit -q --no-verify -m "chore: $v"
    git -C "$R" switch -q -c new
    rm -rf "$R/.cpf/runtime" "$R/.cpf/scripts" "$R/scripts"
    cp -R "$SCAFFOLD/.cpf/runtime" "$SCAFFOLD/.cpf/scripts" "$R/.cpf/"
    git -C "$R" add -A
    git -C "$R" commit -q --no-verify -m "chore: upgrade"
    # A hook of the project's own, which cpf's runs first.
    printf '#!/bin/sh\necho "own pre-commit" >>"%s/own.log"\n' "$R" >"$R/.git/hooks/pre-commit"
    chmod +x "$R/.git/hooks/pre-commit"
    printf 'own.log\n' >"$R/.git/info/exclude"
    (cd "$R" && bash .cpf/scripts/install-hooks.sh) >/dev/null 2>&1
    git -C "$R" worktree add -q "$WORK/$v-old" old >/dev/null 2>&1
    O="$WORK/$v-old"

    rm -f "$R/own.log"
    echo x >"$O/a.txt"
    git -C "$O" add a.txt
    try "$O" "feat: a"
    want "$v: a commit in a worktree on the old branch passes" 0 "Pre-commit: checking staged files"
    if [[ "$(cat "$R/own.log" 2>/dev/null)" == "own pre-commit" ]]; then
        pass "$v: the project's own hook ran once"
    else
        fail "$v: own hook: $(cat "$R/own.log" 2>&1)"
    fi
    if [[ "$OUT" != *"older cpf"* && "$OUT" != *predates* ]]; then pass "$v: without a complaint"; else fail "$v: $OUT"; fi
    # shellcheck disable=SC2016  # the text of a script
    printf '#!/bin/bash\necho $1\n' >"$O/b.sh"
    git -C "$O" add b.sh
    try "$O" "feat: b"
    want "$v: its own checks still run (shellcheck)" 1 "Pre-commit failed"
    git -C "$O" rm -q --cached b.sh
    printf 'key: AKIA%s\n' ABCDEFGHIJKLMNOP >"$O/c.txt"
    git -C "$O" add c.txt
    try "$O" "feat: c"
    want "$v: also the secret scan" 1 "SECRET"
    git -C "$O" rm -q --cached c.txt
    echo y >"$O/d.txt"
    git -C "$O" add d.txt
    try "$O" "Added some things"
    want "$v: its commit-msg rules apply" 1 "ERROR"
    git -C "$O" switch -q --detach
    try "$R" "feat: empty" --allow-empty
    want "$v: next to it, the new branch commits" 0 ""
    # shellcheck disable=SC2016  # the text of a script
    printf '#!/bin/bash\necho $1\n' >"$R/b.sh"
    git -C "$R" add b.sh
    try "$R" "feat: b"
    want "$v: and is checked by its own runtime" 1 "=== Quality Gate (git) ==="
    git -C "$R" rm -qf b.sh

    # In the same checkout; then the older installer runs, which knows only
    # pre-commit and commit-msg and leaves the others.
    OUT="$(git -C "$R" switch old 2>&1)"
    if ! grep -q 'cpf' <<<"$OUT"; then pass "$v: switching to the old branch says nothing"; else fail "$v: switch: $OUT"; fi
    try "$R" "feat: empty" --allow-empty
    want "$v: an empty commit after the switch" 0 ""
    (cd "$R" && bash "$([[ "$at" == .cpf ]] && echo .cpf/scripts || echo scripts)/install-hooks.sh") >/dev/null 2>&1
    RC=0
    OUT="$(cd "$R" && {
        git switch -q -c old2 && git commit -q --allow-empty -m "feat: two" && git switch -q old \
            && git merge -q old2 && git commit -q --allow-empty -m "feat: three" && git switch -q old2 \
            && git commit -q --allow-empty -m "feat: four" && git rebase -q old && git worktree add -q "$WORK/$v-wt" -b wt
    } 2>&1)" || RC=$?
    if [[ "$RC" -eq 0 && "$OUT" != *cpf* && ! -e "$R/.git/cpf-toolchain.stamp" ]]; then
        pass "$v: after its install-hooks.sh the hooks left behind are silent"
    else
        fail "$v: hooks left behind (rc=$RC): $OUT"
    fi
done

echo "=== files that are not an older cpf hook ==="
R="$WORK/foreign"
mkdir "$R"
git -C "$R" init -q -b feat
mkdir -p "$R/.cpf" "$R/scripts/hooks"
cp -R "$SCAFFOLD/.cpf/scripts" "$R/.cpf/scripts"
# shellcheck disable=SC2016  # the text of a script
for h in pre-commit commit-msg; do
    printf '#!/bin/sh\ntouch ran\nexec "$(git rev-parse --git-dir)/hooks/%s" "$@"\n' "$h" >"$R/scripts/hooks/$h"
done
(cd "$R" && bash .cpf/scripts/install-hooks.sh) >/dev/null 2>&1
echo x >"$R/a.txt"
git -C "$R" add a.txt
try "$R" "feat: a"
want "the project's own scripts/hooks/ is not run, nor this hook again" 1 "predates the cpf checks runtime"
if [[ ! -e "$R/ran" ]]; then pass "(it left no mark)"; else fail "scripts/hooks ran"; fi
# An older hook that an edit made call git's: it must end.
# shellcheck disable=SC2016  # the text of a script
printf '#!/bin/bash\n# Git commit-msg hook.\n# Checks staged files for forbidden files, secrets, and lint issues.\nexec bash "$(git rev-parse --git-dir)/hooks/pre-commit" "$@"\n' >"$R/scripts/hooks/pre-commit"
try "$R" "feat: a"
want "an older hook that calls this one: once" 1 "predates the cpf checks runtime"
# Arguments, stdin and exit status.
# shellcheck disable=SC2016  # the text of a script
printf '#!/bin/bash\n# Git commit-msg hook.\necho "args:$*:stdin:$(cat)"\nexit 7\n' >"$R/scripts/hooks/commit-msg"
RC=0
OUT="$(cd "$R" && echo in | bash .git/hooks/commit-msg "a b" c)" || RC=$?
if [[ "$RC $OUT" == "7 args:a b c:stdin:in" ]]; then pass "arguments, stdin and exit status are passed on"; else fail "passed on: $RC $OUT"; fi

echo ""
echo "Results: $PASSED passed, $FAILED failed"
[[ "$FAILED" -eq 0 ]]
