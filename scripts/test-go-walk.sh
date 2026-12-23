#!/bin/bash
set -euo pipefail

# The verify-quality walk skips Go modules that have no packages (a
# go.mod that only pins tools) instead of failing on `go vet ./...`
# "matched no packages", and still vets a module that has packages.

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
VERIFY="$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/runtime/verify.sh"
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

if ! command -v go >/dev/null 2>&1; then
    echo "SKIP: go not installed"
    exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
P="$WORK/project"
mkdir -p "$P/tools" "$P/app"
printf 'module example.com/tools\n\ngo 1.21\n' >"$P/tools/go.mod"
printf 'module example.com/app\n\ngo 1.21\n' >"$P/app/go.mod"
printf 'package main\n\nfunc main() {}\n' >"$P/app/main.go"
git -C "$P" init -q -b feat
git -C "$P" add -A

rc=0
OUT="$(cd "$P" && CLAUDE_PROJECT_DIR="$P" bash "$VERIFY" --boundary agent 2>&1)" || rc=$?
if [[ "$rc" -eq 0 ]]; then
    pass "a tools-only Go module does not fail the agent boundary"
else
    fail "verify exited $rc with a tools-only Go module"
    echo "$OUT" | tail -15
fi
if grep -q 'SKIP: no Go packages in tools' <<<"$OUT"; then
    pass "the tools-only module is reported as skipped"
else
    fail "no skip line for the tools-only module"
fi
if grep -q 'go vet (app)' <<<"$OUT"; then
    pass "a module with packages is still vetted"
else
    fail "go vet did not run for the module with packages"
fi

# A real vet finding must fail the run. The Go checks used to run in a
# subshell, so FAIL was printed but the counter was lost and verify passed.
mkdir -p "$P/bad"
printf 'module example.com/bad\n\ngo 1.21\n' >"$P/bad/go.mod"
printf 'package main\n\nimport "fmt"\n\nfunc main() { fmt.Printf("%%d\\n", "x") }\n' >"$P/bad/main.go"
git -C "$P" add -A
rc=0
OUT="$(cd "$P" && CLAUDE_PROJECT_DIR="$P" bash "$VERIFY" --boundary agent 2>&1)" || rc=$?
if [[ "$rc" -eq 2 ]] && grep -q 'FAIL: go vet (bad)' <<<"$OUT"; then
    pass "a go vet finding fails the run (exit 2)"
else
    fail "a go vet finding did not fail the run (exit $rc)"
    echo "$OUT" | tail -12
fi

# A broken go.mod makes `go list` fail with no output. That is not a
# tools-only module: go vet must run and fail.
P2="$WORK/broken"
mkdir -p "$P2/mod"
printf 'this is not a go.mod\n' >"$P2/mod/go.mod"
git -C "$P2" init -q -b feat
git -C "$P2" add -A
rc=0
OUT="$(cd "$P2" && CLAUDE_PROJECT_DIR="$P2" bash "$VERIFY" --boundary agent 2>&1)" || rc=$?
if [[ "$rc" -eq 2 ]] && ! grep -q 'SKIP: no Go packages' <<<"$OUT"; then
    pass "a broken go.mod is not skipped as tools-only; go vet fails the run"
else
    fail "broken go.mod: exit $rc; $(grep -E 'SKIP|go vet' <<<"$OUT" | head -3)"
fi

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
