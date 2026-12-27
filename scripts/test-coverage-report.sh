#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# Tests for .claude-plugin/lib/cpf-coverage-report.sh: tracked files a
# linter supports but the policy neither includes nor excludes are named,
# deliberate excludes are not.

REPO_ROOT="$(cd -P "$(dirname "$0")/.." && pwd)"
REPORT="$REPO_ROOT/.claude-plugin/lib/cpf-coverage-report.sh"
POLICY_SRC="$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/policy.json"

# The helpers run with the system bash: 3.2 on macOS.
bash() { /bin/bash "$@"; }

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

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
H="$WORKDIR/host"
mkdir -p "$H/.cpf" "$H/src" "$H/dist" "$H/docs"
# Default policy: prettier covers md/yml/yaml/json only.
cp "$POLICY_SRC" "$H/.cpf/policy.json"
TMP="$(mktemp)"
jq '.hooks.prettier.exclude += ["dist/**"]' "$H/.cpf/policy.json" >"$TMP" && mv "$TMP" "$H/.cpf/policy.json"
touch "$H/src/App.tsx" "$H/src/main.tsx" "$H/src/api.ts" "$H/src/app.css" \
    "$H/dist/bundle.js" "$H/docs/guide.md" "$H/run.sh"
git -C "$H" init -q
git -C "$H" add -A

OUT="$(bash "$REPORT" "$H" 2>&1)"
RC=$?
if [[ "$RC" -eq 0 ]] && grep -q 'prettier does not check 4 tracked file(s) it supports: tsx 2, ' <<<"$OUT"; then
    pass "prettier: 4 uncovered files counted, tsx first"
else
    fail "prettier report: $OUT"
fi
if grep -q 'css 1' <<<"$OUT" && grep -q 'ts 1' <<<"$OUT"; then
    pass "per-extension counts for css and ts"
else
    fail "per-extension counts: $OUT"
fi
if ! grep -q 'bundle.js' <<<"$OUT" && ! grep -q 'js [0-9]' <<<"$OUT"; then
    pass "files matched by an exclude glob are not reported"
else
    fail "excluded dist/bundle.js was reported"
fi
if grep -q 'hooks.prettier.include' <<<"$OUT"; then
    pass "report names the policy key to extend"
else
    fail "policy key missing: $OUT"
fi
if grep -q 'coverage: markdownlint covers every tracked file' <<<"$OUT"; then
    pass "markdownlint fully covered: one-line all-clear"
else
    fail "markdownlint line: $OUT"
fi
mkdir -p "$H/größe"
touch "$H/größe/ä b.scss"
git -C "$H" add -A
OUT="$(bash "$REPORT" "$H" 2>&1)"
if grep -q 'scss 1' <<<"$OUT"; then
    pass "a non-ASCII path is counted"
else
    fail "a non-ASCII path is left out: $OUT"
fi
rm -f "$H/.cpf/policy.json"
if [[ "$(bash "$REPORT" "$H")" == "coverage: no .cpf/policy.json; nothing to compare" ]]; then
    pass "no policy: says so and exits 0"
else
    fail "no-policy case"
fi

echo
echo "Results: $PASSED passed, $FAILED failed"
[[ "$FAILED" -eq 0 ]]
