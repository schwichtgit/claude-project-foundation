#!/bin/bash
set -euo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# Go at the agent boundary: the walk skips modules that have no packages (a
# go.mod that only pins tools) instead of failing on "matched no packages"
# and tests the others; go vet is the language lint's.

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

if ! command -v go >/dev/null 2>&1; then
    cpf_test_skip "go not installed"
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
    pass "a broken go.mod is not skipped as tools-only; it fails the run"
else
    fail "broken go.mod: exit $rc; $(grep -E 'SKIP|go vet' <<<"$OUT" | head -3)"
fi

# A failing test (vet clean) fails the gate by default; the policy can
# opt in to counting it as a warning. A project without .cpf/ opts in with
# a minimal .cpf/policy.json holding only that key.
P3="$WORK/tests"
mkdir -p "$P3/m"
printf 'module example.com/m\n\ngo 1.21\n' >"$P3/m/go.mod"
printf 'package m\n\nfunc Add(a, b int) int { return a + b }\n' >"$P3/m/m.go"
printf 'package m\n\nimport "testing"\n\nfunc TestAdd(t *testing.T) {\n\tif Add(1, 1) != 3 {\n\t\tt.Fatal("want 3")\n\t}\n}\n' >"$P3/m/m_test.go"
git -C "$P3" init -q -b feat
git -C "$P3" add -A
rc=0
OUT="$(cd "$P3" && CLAUDE_PROJECT_DIR="$P3" bash "$VERIFY" --boundary agent 2>&1)" || rc=$?
if [[ "$rc" -eq 2 ]] && grep -q 'FAIL: go test (m)' <<<"$OUT"; then
    pass "a failing go test fails the gate by default"
else
    fail "failing go test: exit $rc; $(grep -E 'go test' <<<"$OUT" | head -3)"
fi
mkdir -p "$P3/.cpf"
printf '{"hooks": {"verify-quality": {"test_failures": "warn"}}}\n' >"$P3/.cpf/policy.json"
git -C "$P3" add -A
rc=0
OUT="$(cd "$P3" && CLAUDE_PROJECT_DIR="$P3" bash "$VERIFY" --boundary agent 2>&1)" || rc=$?
if [[ "$rc" -eq 0 ]] && grep -q 'WARN: go test (m)' <<<"$OUT"; then
    pass "test_failures = warn (minimal policy) counts it as a warning"
else
    fail "test_failures = warn: exit $rc; $(grep -E 'go test|policy' <<<"$OUT" | head -3)"
fi

# go vet follows the policy's go section at the agent boundary too.
P4="$WORK/severity"
mkdir -p "$P4/.cpf"
printf 'module example.com/s\n\ngo 1.21\n' >"$P4/go.mod"
cp "$P/bad/main.go" "$P4/main.go"
printf '{"hooks": {"verify-quality": {"severity": "error"}, "go": {"severity": "warning"}}}\n' >"$P4/.cpf/policy.json"
git -C "$P4" init -q -b feat
git -C "$P4" add -A
for b in agent ci; do
    rc=0
    OUT="$(cd "$P4" && CLAUDE_PROJECT_DIR="$P4" bash "$VERIFY" --boundary "$b" 2>&1)" || rc=$?
    if [[ "$rc" -eq 0 ]] && grep -q 'WARN: go vet (.)' <<<"$OUT"; then
        pass "$b: go.severity = warning: a go vet finding warns"
    else
        fail "$b: go.severity = warning: exit $rc; $(grep -E 'go vet' <<<"$OUT" | head -3)"
    fi
done

# Deleting a file breaks one that did not change: seen before CI sees it.
P5="$WORK/deleted"
mkdir -p "$P5/lib" "$P5/.cpf"
printf 'module example.com/d\n\ngo 1.21\n' >"$P5/go.mod"
printf 'package main\n\nimport "example.com/d/lib"\n\nfunc main() { lib.F() }\n' >"$P5/main.go"
printf 'package lib\n\nfunc F() { g() }\n' >"$P5/lib/f.go"
printf 'package lib\n\nfunc g() {}\n' >"$P5/lib/g.go"
printf '{"hooks": {"verify-quality": {"severity": "error", "orchestrator": "custom", "custom_command": "true"}}}\n' >"$P5/.cpf/policy.json"
git -C "$P5" init -q -b feat
git -C "$P5" add -A
git -C "$P5" commit -q -m "chore: base"
for gone in lib/g.go lib; do
    git -C "$P5" reset -q --hard
    git -C "$P5" rm -r -q "$gone"
    for b in "agent" "git --staged"; do
        rc=0
        # shellcheck disable=SC2086  # boundary and option
        OUT="$(cd "$P5" && CLAUDE_PROJECT_DIR="$P5" bash "$VERIFY" --boundary $b 2>&1)" || rc=$?
        if [[ "$rc" -eq 2 ]] && grep -q 'FAIL: go vet (.)' <<<"$OUT"; then
            pass "$b: deleting $gone breaks an unchanged file: go vet fails"
        else
            fail "$b: deleting $gone: exit $rc; $(grep -E 'go vet' <<<"$OUT" | head -3)"
        fi
    done
done

# A module that go.work does not list, and a go.work that CI does not have.
P6="$WORK/up/work"
mkdir -p "$P6/a" "$P6/b" "$P6/.cpf"
for m in a b; do printf 'module example.com/%s\n\ngo 1.21\n' "$m" >"$P6/$m/go.mod"; done
printf 'package main\n\nfunc main() {}\n' >"$P6/a/main.go"
printf 'package main\n\nimport "fmt"\n\nfunc main() {\n\tfmt.Printf("%%d\\n", "x")\n}\n' >"$P6/b/main.go"
cp "$P5/.cpf/policy.json" "$P6/.cpf/"
printf 'go 1.21\n\nuse ./a\n' >"$P6/go.work"
git -C "$P6" init -q -b feat
work_case() { # <label>
    local b verdicts=""
    for b in "agent" "git --staged" "ci"; do
        rc=0
        # shellcheck disable=SC2086
        OUT="$(cd "$P6" && CLAUDE_PROJECT_DIR="$P6" bash "$VERIFY" --boundary $b 2>&1)" || rc=$?
        verdicts+="$rc$(grep -c 'PASS: go vet (a)' <<<"$OUT" || true)$(grep -c 'FAIL: go vet (b)' <<<"$OUT" || true) "
    done
    if [[ "$verdicts" == "211 211 211 " ]]; then pass "$1"; else fail "$1: exit, a passed, b failed: $verdicts"; fi
}
git -C "$P6" add -A
work_case "a module that go.work does not list is vetted at every boundary"
git -C "$P6" rm -q --cached go.work
echo go.work >"$P6/.gitignore"
git -C "$P6" add -A
work_case "so it is with a go.work that git ignores"
rm "$P6/go.work"
printf 'go 1.21\n\nuse ./none\n' >"$WORK/up/go.work"
work_case "and with one above the repository"
rm "$WORK/up/go.work"
# Files that no build here includes: said, not passed over.
printf '//go:build neverhere\n\npackage main\n' >"$P6/b/main.go"
rc=0
OUT="$(cd "$P6" && CLAUDE_PROJECT_DIR="$P6" bash "$VERIFY" --boundary ci 2>&1)" || rc=$?
if [[ "$rc" -eq 0 ]] && grep -q 'SKIP: go vet (b): build constraints' <<<"$OUT"; then
    pass "a module with no file for this platform gets a line"
else
    fail "excluded files: exit $rc; $(grep 'go vet' <<<"$OUT")"
fi

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
