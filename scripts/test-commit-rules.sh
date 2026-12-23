#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# Commit-rule parity: one table of subjects, checked through every entry
# point that enforces cpf's commit and PR rules:
#   git      the projected commit-msg hook, in a downstream-style repo
#   agent    the Claude Code PR hook (validate-pr.sh) on `gh pr create`
#   ci       commit-check.sh --range over a real commit (CI jobs)
#   title    commit-check.sh --title (CI PR-title check)
# Every entry point must reach the same verdict for every subject.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCAFFOLD="$REPO_ROOT/.claude-plugin/scaffold/common/.cpf"
PR_HOOK="$REPO_ROOT/.claude-plugin/hooks/validate-pr.sh"

PASSED=0
FAILED=0
TOTAL=0

pass() {
    echo "PASS: $1"
    PASSED=$((PASSED + 1))
    TOTAL=$((TOTAL + 1))
}

fail() {
    echo "FAIL: $1"
    FAILED=$((FAILED + 1))
    TOTAL=$((TOTAL + 1))
}

WORKDIR=""
trap '[[ -n "$WORKDIR" && -d "$WORKDIR" ]] && rm -rf "$WORKDIR"' EXIT
WORKDIR="$(mktemp -d 2>/dev/null || mktemp -d -t 'cpf-rules')"

# Downstream-style repo: projected runtime and installed git hooks.
REPO="$WORKDIR/repo"
mkdir -p "$REPO/.cpf"
cp -R "$SCAFFOLD/runtime" "$REPO/.cpf/runtime"
cp -R "$SCAFFOLD/scripts" "$REPO/.cpf/scripts"
(
    cd "$REPO" || exit 1
    git init -q
    git config user.email t@e
    git config user.name t
    git checkout -q -b feat/test
    bash .cpf/scripts/install-hooks.sh >/dev/null
    git commit -q --allow-empty --no-verify -m "chore: base"
)
BASE="$(git -C "$REPO" rev-parse HEAD)"

# verdict: 0 accepted, 1 rejected
v_git() {
    printf 'x\n' >>"$REPO/f.txt"
    git -C "$REPO" add f.txt
    if git -C "$REPO" commit -q -m "$1" >/dev/null 2>&1; then
        git -C "$REPO" reset -q --soft HEAD~1
        echo 0
    else
        echo 1
    fi
}

v_agent() {
    local json rc=0
    json="$(jq -n --arg t "$1" '{tool_input: {command: ("gh pr create --title \"" + $t + "\" --body \"Details.\"")}}')"
    printf '%s' "$json" | CLAUDE_PROJECT_DIR="$REPO" bash "$PR_HOOK" >/dev/null 2>&1 || rc=$?
    [[ "$rc" -eq 0 ]] && echo 0 || echo 1
}

v_ci() {
    local head rc=0
    git -C "$REPO" commit -q --allow-empty --no-verify -m "$1"
    head="$(git -C "$REPO" rev-parse HEAD)"
    (cd "$REPO" && bash .cpf/runtime/commit-check.sh --range "$BASE..$head") >/dev/null 2>&1 || rc=$?
    git -C "$REPO" reset -q --hard "$BASE"
    [[ "$rc" -eq 0 ]] && echo 0 || echo 1
}

v_title() {
    local rc=0
    (cd "$REPO" && bash .cpf/runtime/commit-check.sh --title "$1") >/dev/null 2>&1 || rc=$?
    [[ "$rc" -eq 0 ]] && echo 0 || echo 1
}

check() {
    local want="$1" subject="$2" got
    got="$(v_git "$subject") $(v_agent "$subject") $(v_ci "$subject") $(v_title "$subject")"
    if [[ "$got" == "$want $want $want $want" ]]; then
        pass "[$want] git/agent/ci/title agree: $subject"
    else
        fail "expected $want at every entry point, got git/agent/ci/title = $got: $subject"
    fi
}

echo "=== accepted everywhere ==="
check 0 "feat: add login"
check 0 "fix(auth): resolve token expiry"
check 0 "docs: update Claude Code usage"
check 0 "fix: read CLAUDE_PROJECT_DIR in .claude/settings.json"

echo ""
echo "=== rejected everywhere ==="
check 1 "added login"
check 1 "feat: I have added login"
check 1 "feat: seamless integration"
check 1 "fix: update Claude integration"
check 1 "feat: add rocket 🚀"
check 1 "chore: Certainly, done"
check 1 "feat: switch to OpenAI"
check 1 "fix: beautified the parser"
check 1 "perf: improved efficiency of the parser"
check 1 "fix: apply my changes to the parser"

echo ""
echo "=== PR title length: error by default, warning on request (bot PRs) ==="
LONG_TITLE="chore: bump markdownlint-cli2 from 0.23.10 to 0.23.11 in the js group"
CC="$REPO/.cpf/runtime/commit-check.sh"
if ! bash "$CC" --title "$LONG_TITLE" --pr 62 >/dev/null 2>&1; then
    pass "over-long PR title fails by default"
else
    fail "over-long PR title passed by default"
fi
if OUT="$(bash "$CC" --title "$LONG_TITLE" --pr 62 --title-length warn 2>&1)" \
    && grep -q 'WARN: PR title is' <<<"$OUT"; then
    pass "--title-length warn: over-long title warns and passes"
else
    fail "--title-length warn did not downgrade the length error"
fi
if ! bash "$CC" --title "bump prettier" --title-length warn >/dev/null 2>&1; then
    pass "--title-length warn keeps the conventional format rule"
else
    fail "--title-length warn skipped the format rule"
fi

echo ""
echo "=== PR title: --gitlab-draft strips a GitLab draft prefix before the rules ==="
title_rc() {
    local rc=0
    bash "$CC" --title "$1" --gitlab-draft >/dev/null 2>&1 || rc=$?
    echo "$rc"
}
for t in "Draft: feat: add login" "[Draft] fix: token expiry" \
    "(Draft) docs: usage" "draft:feat: lower case" "DRAFT: ci: upper case" \
    "WIP: chore: old marker" "[WIP] test: old marker" "  Draft:   refactor: spaces"; do
    if [[ "$(title_rc "$t")" -eq 0 ]]; then
        pass "draft title accepted: $t"
    else
        fail "draft title rejected: $t"
    fi
done
for t in "Draft: Draft: feat: two prefixes" "Draft feat: no colon" \
    "Drafty: feat: not a prefix" "(WIP) feat: not a GitLab prefix" \
    "Draft: added login" "Draft: feat: seamless login"; do
    if [[ "$(title_rc "$t")" -ne 0 ]]; then
        pass "title still rejected: $t"
    else
        fail "title accepted: $t"
    fi
done
# 68 characters once "Draft: " (7) is stripped; 75 with it.
DRAFT_LONG="Draft: chore: bump markdownlint-cli2 from 0.23.10 to 0.23.11 in the js deps"
if [[ "$(title_rc "$DRAFT_LONG")" -eq 0 ]]; then
    pass "length is checked on the title without the draft prefix"
else
    fail "draft prefix counted toward the title length"
fi
if ! bash "$CC" --title "Draft: $LONG_TITLE" --pr 62 --gitlab-draft >/dev/null 2>&1; then
    pass "over-long title still fails behind a draft prefix"
else
    fail "draft prefix hid an over-long title"
fi
MSG_FILE="$(mktemp)"
printf 'Draft: feat: add login\n' >"$MSG_FILE"
if ! bash "$CC" --message-file "$MSG_FILE" >/dev/null 2>&1; then
    pass "commit messages keep the prefix (only --title strips it)"
else
    fail "--message-file stripped a draft prefix"
fi
rm -f "$MSG_FILE"
# Without --gitlab-draft (GitHub, the PR hook) a draft prefix is not
# stripped: on GitHub it would become the squash-merge subject.
if ! bash "$CC" --title "Draft: feat: add login" >/dev/null 2>&1; then
    pass "without --gitlab-draft a Draft: title is rejected"
else
    fail "Draft: title accepted without --gitlab-draft"
fi
GL_CALL="commit-check.sh --title \"\$CI_MERGE_REQUEST_TITLE\" --gitlab-draft"
if grep -qF -- "$GL_CALL" "$REPO_ROOT/.claude-plugin/scaffold/gitlab/ci/gitlab/gitlab-ci-base.yml" \
    && grep -qF -- "$GL_CALL" "$REPO_ROOT/.claude-plugin/scaffold/gitlab/ci/gitlab/gitlab-ci-base.mise.yml" \
    && ! grep -rq -- '--gitlab-draft' "$REPO_ROOT/.claude-plugin/scaffold/github"; then
    pass "only the GitLab templates pass --gitlab-draft"
else
    fail "--gitlab-draft wiring in the CI templates is wrong"
fi

echo ""
echo "$PASSED of $TOTAL tests passed"
if [[ "$FAILED" -eq 0 ]]; then
    exit 0
else
    exit 1
fi
