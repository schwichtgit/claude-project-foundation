#!/bin/bash
set -euo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# The per-gate record verify.sh writes, its CI renderings (report.sh), the
# collapsible log sections, and the rule that none of it changes a
# verdict.

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
RUNTIME_SRC="$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/runtime"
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
expect() {
    if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (got [$2], expected [$3])"; fi
}

WORK="$(mktemp -d)"
WORK="$(cd -P "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

new_project() {
    local dir="$WORK/$1"
    mkdir -p "$dir/.cpf" "$dir/docs" "$dir/scripts"
    cp -R "$RUNTIME_SRC" "$dir/.cpf/runtime"
    ln -s "$REPO_ROOT/node_modules" "$dir/node_modules"
    cp "$REPO_ROOT/package.json" "$REPO_ROOT/package-lock.json" "$REPO_ROOT/.tool-versions" "$dir/"
    printf 'node_modules\n' >"$dir/.gitignore"
    cat >"$dir/.cpf/policy.json" <<'JSON'
{
  "hooks": {
    "prettier": { "include": ["**/*.md"], "severity": "error" },
    "markdownlint": { "include": ["**/*.md"], "severity": "error" },
    "shellcheck": { "include": ["**/*.sh"], "severity": "error" },
    "verify-quality": { "orchestrator": "custom", "custom_command": "true", "severity": "error" }
  }
}
JSON
    printf '# Docs\n\nSome text.\n' >"$dir/docs/guide.md"
    printf '#!/bin/bash\necho "ok"\n' >"$dir/scripts/run.sh"
    git -C "$dir" init -q -b feat
    git -C "$dir" add -A
    printf '%s\n' "$dir"
}

# run_verify <project> <boundary> [env...]: sets RC and OUT.
run_verify() {
    local p="$1" b="$2"
    shift 2
    RC=0
    OUT="$(cd "$p" && env CLAUDE_PROJECT_DIR="$p" "$@" bash "$p/.cpf/runtime/verify.sh" --boundary "$b" 2>&1)" || RC=$?
}

# --- passing project: default report location, record shape ---
P="$(new_project good)"
run_verify "$P" agent
expect "passing project exits 0" "$RC" 0
R="$(git -C "$P" rev-parse --absolute-git-dir)/cpf-verify-report.json"
if [[ -s "$R" ]]; then
    pass "report written to the git dir by default"
    expect "report verdict" "$(jq -r .verdict "$R")" pass
    expect "report boundary" "$(jq -r .boundary "$R")" agent
    expect "gate ids" "$(jq -r '[.gates[].id] | join(",")' "$R")" "shellcheck,prettier,markdownlint,project"
    expect "prettier file count" "$(jq -r '.gates[] | select(.id == "prettier") | .files' "$R")" 1
    expect "prettier tool source" "$(jq -r '.gates[] | select(.id == "prettier") | .tool_source' "$R")" node_modules
    if jq -e '[.gates[].duration_ms] | all(type == "number" and . >= 0)' "$R" >/dev/null; then
        pass "every gate has a duration"
    else
        fail "gate durations missing"
    fi
else
    fail "no report at $R"
fi

# --- failing project: verdict, detail, explicit --report path ---
P="$(new_project bad)"
printf '#   Bad heading\n\n\n' >"$P/docs/bad.md"
git -C "$P" add -A
RC=0
OUT="$(cd "$P" && CLAUDE_PROJECT_DIR="$P" bash "$P/.cpf/runtime/verify.sh" --boundary ci --report "$WORK/bad.json" 2>&1)" || RC=$?
expect "failing project exits 2" "$RC" 2
expect "report verdict on failure" "$(jq -r .verdict "$WORK/bad.json")" fail
expect "markdownlint gate failed" "$(jq -r '.gates[] | select(.id == "markdownlint") | .verdict' "$WORK/bad.json")" fail
if [[ "$(jq -r '.gates[] | select(.id == "markdownlint") | .detail' "$WORK/bad.json")" == *bad.md* ]]; then
    pass "failure detail names the file"
else
    fail "failure detail does not name docs/bad.md"
fi

# --- renderers ---
GH="$(bash "$RUNTIME_SRC/report.sh" github "$WORK/bad.json")"
if grep -q '^| Gate | Result | Time | Files | Tool source |$' <<<"$GH" \
    && grep -q '^| Markdownlint | \*\*FAIL\*\* |' <<<"$GH"; then
    pass "github renders the gate table with the failure"
else
    fail "github rendering: $(head -8 <<<"$GH")"
fi
bash "$RUNTIME_SRC/report.sh" junit "$WORK/bad.json" >"$WORK/junit.xml"
if python3 -c 'import sys, xml.dom.minidom as m; d = m.parse(sys.argv[1]); s = d.getElementsByTagName("testsuite")[0]; sys.exit(0 if int(s.getAttribute("failures")) >= 1 and d.getElementsByTagName("failure") else 1)' "$WORK/junit.xml"; then
    pass "junit is valid XML with the failure"
else
    fail "junit rendering invalid or missing the failure"
    python3 -c 'import sys, xml.dom.minidom as m; m.parse(sys.argv[1])' "$WORK/junit.xml" 2>&1 | tail -2 || true
    head -c 1500 "$WORK/junit.xml" | cat -v
fi
expect "missing report renders a notice and exits 0" \
    "$(bash "$RUNTIME_SRC/report.sh" github "$WORK/none.json" >/dev/null 2>&1; echo $?)" 0

# --- CI log sections ---
P="$(new_project sections)"
run_verify "$P" ci GITHUB_ACTIONS=true
if grep -q '^::group::Shellcheck$' <<<"$OUT" && grep -q '^::endgroup::$' <<<"$OUT"; then
    pass "GitHub Actions: each gate is a log group"
else
    fail "no ::group:: markers"
fi
run_verify "$P" ci GITLAB_CI=true GITHUB_ACTIONS=
if grep -q 'section_start:[0-9]*:cpf_prettier' <<<"$OUT" && grep -q 'section_end:[0-9]*:cpf_prettier' <<<"$OUT"; then
    pass "GitLab CI: each gate is a collapsible section"
else
    fail "no GitLab section markers"
fi
run_verify "$P" ci GITHUB_ACTIONS= GITLAB_CI=
if grep -q '::group::\|section_start' <<<"$OUT"; then
    fail "section markers printed outside CI"
else
    pass "no section markers outside CI"
fi

# --- recording never changes a verdict ---
P="$(new_project unwritable)"
for b in agent git ci; do
    run_verify "$P" "$b" CPF_VERIFY_REPORT=/nonexistent/dir/report.json
    expect "$b: unwritable report keeps the passing verdict" "$RC" 0
done
P2="$(new_project unwritable-bad)"
printf '#   Bad heading\n\n\n' >"$P2/docs/bad.md"
git -C "$P2" add -A
for b in agent git ci; do
    run_verify "$P2" "$b" CPF_VERIFY_REPORT=/nonexistent/dir/report.json
    expect "$b: unwritable report keeps the failing verdict" "$RC" 2
done

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
