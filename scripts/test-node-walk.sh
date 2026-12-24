#!/bin/bash
set -euo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# Node branch of the verify-quality walk: project-local tools only (no
# npx), a declared but uninstalled typescript fails, the npm init
# placeholder test script counts as no tests, and a failing npm test
# fails the gate unless the policy sets test_failures = "warn".

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# CPF_TEST_PLUGIN=<dir>: another copy of .claude-plugin (to see a test fail
# on an older runtime).
PLUGIN="${CPF_TEST_PLUGIN:-$REPO_ROOT/.claude-plugin}"
VERIFY="$PLUGIN/scaffold/common/.cpf/runtime/verify.sh"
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

if ! command -v npm >/dev/null 2>&1; then
    cpf_test_skip "npm not installed"
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# A failing npx stub on PATH proves the walk never calls npx.
mkdir -p "$WORK/bin"
printf '#!/bin/sh\necho "npx called" >&2\nexit 99\n' >"$WORK/bin/npx"
chmod +x "$WORK/bin/npx"
export PATH="$WORK/bin:$PATH"

project() {
    local p="$WORK/$1"
    mkdir -p "$p"
    printf '%s\n' "$2" >"$p/package.json"
    git -C "$p" init -q -b feat
    printf '%s\n' "$p"
}
# As on a machine of a developer: in a CI job the messages differ.
run() {
    RC=0
    OUT="$(cd "$1" && env -u GITHUB_ACTIONS -u GITLAB_CI -u JENKINS_URL CLAUDE_PROJECT_DIR="$1" bash "$VERIFY" --boundary agent 2>&1)" || RC=$?
}

P="$(project placeholder '{"name": "x", "scripts": {"test": "echo \"Error: no test specified\" && exit 1"}}')"
git -C "$P" add -A
run "$P"
if [[ "$RC" -eq 0 ]] && grep -q 'SKIP: Tests (.): package.json has the npm init placeholder' <<<"$OUT"; then
    pass "the npm init placeholder test script counts as no tests"
else
    fail "placeholder: exit $RC; $(grep -E 'Tests' <<<"$OUT" | head -2)"
fi

P="$(project ts '{"name": "x", "devDependencies": {"typescript": "5.0.0"}}')"
printf '{}\n' >"$P/tsconfig.json"
git -C "$P" add -A
run "$P"
if [[ "$RC" -eq 2 ]] && grep -q 'typescript is in package.json but not installed' <<<"$OUT" \
    && ! grep -q 'npx called' <<<"$OUT"; then
    pass "declared but uninstalled typescript fails, without npx"
else
    fail "typescript: exit $RC; $(grep -E 'TypeScript|npx' <<<"$OUT" | head -2)"
fi

# The command is that of the package's own lockfile, not of the node root.
P="$(project second '{"name": "x"}')"
mkdir -p "$P/web/src"
echo '{"name": "web", "devDependencies": {"typescript": "5.0.0", "eslint": "9.0.0"}}' >"$P/web/package.json"
echo '{"lockfileVersion": 3, "packages": {}}' >"$P/web/package-lock.json"
echo '{}' >"$P/web/tsconfig.json"
echo 'export default []' >"$P/web/eslint.config.mjs"
echo 'x' >"$P/web/src/a.ts"
git -C "$P" add -A
run "$P"
if [[ "$RC" -eq 2 && "$(grep -A1 -E 'FAIL: (TypeScript|ESLint) \(web\)' <<<"$OUT" | grep -c 'run: npm ci --prefix web, or set')" -eq 2 ]]; then
    pass "a second package with its own lockfile: the message has its command"
else
    fail "second package: exit $RC; $(grep -A1 -E 'TypeScript|ESLint' <<<"$OUT")"
fi

P="$WORK/ts"
# hooks.verify-quality.on_missing_runner decides, as for the other tools.
mkdir -p "$P/.cpf"
for mode in warn skip; do
    printf '{"hooks": {"verify-quality": {"on_missing_runner": "%s"}}}\n' "$mode" >"$P/.cpf/policy.json"
    run "$P"
    if [[ "$RC" -eq 0 ]] && grep -qi "$mode: TypeScript (.): typescript is in package.json" <<<"$OUT"; then
        pass "uninstalled typescript with on_missing_runner = $mode"
    else
        fail "typescript, $mode: exit $RC; $(grep -E 'TypeScript' <<<"$OUT" | head -2)"
    fi
done

P="$(project failing '{"name": "x", "scripts": {"test": "exit 1"}}')"
git -C "$P" add -A
run "$P"
if [[ "$RC" -eq 2 ]] && grep -q 'FAIL: Tests (.)' <<<"$OUT"; then
    pass "a failing npm test fails the gate"
else
    fail "failing npm test: exit $RC"
fi
mkdir -p "$P/.cpf"
printf '{"hooks": {"verify-quality": {"test_failures": "warn"}}}\n' >"$P/.cpf/policy.json"
git -C "$P" add -A
run "$P"
if [[ "$RC" -eq 0 ]] && grep -q 'WARN: Tests (.)' <<<"$OUT"; then
    pass "test_failures = warn counts a failing npm test as a warning"
else
    fail "test_failures = warn: exit $RC"
fi

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
