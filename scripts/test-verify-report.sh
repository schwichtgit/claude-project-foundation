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
    expect "gate ids" "$(jq -r '[.gates[].id] | join(",")' "$R")" "toolchain-stamp,shellcheck,prettier,markdownlint,project,language"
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

# --- renderers: hostile content ---
# Tool output and titles are data: they must not end the code fence, add
# table columns or HTML, or make the XML invalid.
FENCE='```'
jq -n --arg fence "$FENCE" '
  {runtime_version: "0", boundary: "ci", verdict: "fail", failed: 1, warnings: 0, duration_ms: 10,
   gates: [
     {id: "a", title: "a|b <i>*x*</i>\nnext `c`", verdict: "fail", failed: 1, duration_ms: 1,
      files: 1, tool_source: "p|q", detail: ("before\n" + $fence + "\n## injected\n" + $fence + "``\nafter")},
     {id: "b", title: "plain", verdict: "warn", failed: 0, duration_ms: 1,
      files: null, tool_source: null, detail: "bad \ufffe\uffff\u0007\u001b[31m <&>\" end"}]}
' >"$WORK/hostile.json"
GH="$(bash "$RUNTIME_SRC/report.sh" github "$WORK/hostile.json")"
if [[ "$(grep -c '^``````text$' <<<"$GH")" -eq 1 && "$(grep -c '^``````$' <<<"$GH")" -eq 1 ]]; then
    pass "github: the fence is longer than any backtick run in the detail"
else
    fail "github: fence can be closed by the detail: $GH"
fi
if [[ "$(grep -c '^```text$' <<<"$GH")" -eq 1 ]]; then
    pass "github: a detail without backticks keeps the three-backtick fence"
else
    fail "github: plain detail fence changed"
fi
expect "github: a title stays in one escaped table cell" \
    "$(grep '^| a' <<<"$GH")" \
    "| a\\|b &lt;i&gt;\\*x\\*&lt;/i&gt; next \\\`c\\\` | **FAIL** | 0 s | 1 | p\\|q |"
expect "github: the details title is escaped" "$(grep '<summary>a' <<<"$GH")" \
    "<details><summary>a|b &lt;i&gt;*x*&lt;/i&gt; next \`c\`: fail</summary>"
bash "$RUNTIME_SRC/report.sh" junit "$WORK/hostile.json" >"$WORK/hostile.xml"
if python3 -c '
import sys, xml.dom.minidom as m
d = m.parse(sys.argv[1])
t = d.getElementsByTagName("system-out")[0].firstChild.data
sys.exit(0 if t == "bad  <&>\" end" else 1)' "$WORK/hostile.xml" 2>/dev/null; then
    pass "junit: characters XML forbids (U+FFFE, U+FFFF, controls) and colour codes are dropped"
else
    fail "junit: hostile detail gives invalid or changed XML"
fi

# Colours, a cursor move, a link (OSC 8) and a sequence cut off at the end:
# nothing of them is left in any format, and the text around them is.
jq -n '"\u001b" as $e | ($e + "[1;31mred" + $e + "[0m " + $e + "[2K" + $e + "]8;;http://x.invalid" + $e + "\\link" + $e + "]8;;\u0007 [1] a[0m " + $e + "(Bend" + $e + "[3") as $t |
  {runtime_version: "0", boundary: "ci", verdict: "fail", failed: 1, warnings: 0, duration_ms: 10,
   gates: [{id: "a", title: ("T " + $t), verdict: "fail", failed: 1, duration_ms: 1, files: 1, tool_source: $t, detail: $t}]}
' >"$WORK/ansi.json"
for f in github junit text; do
    OUT="$(bash "$RUNTIME_SRC/report.sh" "$f" "$WORK/ansi.json")"
    if grep -qF 'redlink' <<<"${OUT//red link/redlink}" && grep -qE 'a(\\)?\[0m end' <<<"$OUT" \
        && ! grep -qE $'\033|31m|2K|8;;|\\(B' <<<"$OUT"; then
        pass "$f: no terminal escape sequence, all of the text"
    else
        fail "$f: escape sequences: $(cat -v <<<"$OUT")"
    fi
done

# --- renderers: a report that cannot be used ---
# one_failure <file>: valid XML with one test case, which fails and says why.
one_failure() {
    python3 -c '
import sys, xml.dom.minidom as m
d = m.parse(sys.argv[1])
s = d.getElementsByTagName("testsuite")[0]
f = d.getElementsByTagName("failure")
ok = (s.getAttribute("tests"), s.getAttribute("failures")) == ("1", "1") and len(d.getElementsByTagName("testcase")) == 1
sys.exit(0 if ok and len(f) == 1 and sys.argv[2] in f[0].getAttribute("message") and sys.argv[2] in f[0].firstChild.data else 1)' "$1" "$2" 2>/dev/null
}
# report.sh runs under if: always(); a broken record must not fail the job.
head -c 200 "$WORK/bad.json" >"$WORK/truncated.json"
echo 'not json' >"$WORK/text.json"
echo '[]' >"$WORK/array.json"
echo '{"verdict": "pass"}' >"$WORK/partial.json"
echo '{"boundary": "ci", "verdict": "pass", "duration_ms": 1, "gates": ["x"]}' >"$WORK/badgate.json"
cat "$WORK/bad.json" "$WORK/bad.json" >"$WORK/double.json"
printf ' \n' >"$WORK/blank.json"
mkdir -p "$WORK/dir.json"
for f in truncated text array partial badgate double blank dir; do
    RC=0
    GH="$(bash "$RUNTIME_SRC/report.sh" github "$WORK/$f.json" 2>/dev/null)" || RC=$?
    if [[ "$RC" -eq 0 && "$(grep -c . <<<"$GH")" -eq 2 ]] && grep -q '^No usable report' <<<"$GH"; then
        pass "github: $f report gives a notice and exit 0"
    else
        fail "github: $f report: rc $RC, $(head -4 <<<"$GH")"
    fi
    RC=0
    bash "$RUNTIME_SRC/report.sh" junit "$WORK/$f.json" >"$WORK/$f.xml" 2>/dev/null || RC=$?
    if [[ "$RC" -eq 0 ]] && one_failure "$WORK/$f.xml" "No usable report"; then
        pass "junit: $f report gives one failing test case that says so, and exit 0"
    else
        fail "junit: $f report: rc $RC"
    fi
    RC=0
    OUT="$(bash "$RUNTIME_SRC/report.sh" text "$WORK/$f.json" 2>/dev/null)" || RC=$?
    if [[ "$RC" -eq 0 ]] && grep -q 'No usable report' <<<"$OUT"; then
        pass "text: $f report gives a notice and exit 0"
    else
        fail "text: $f report: rc $RC, $OUT"
    fi
done
# Without jq, and without a report: the reason is in the output of each format.
mkdir -p "$WORK/nojq"
for d in /bin /usr/bin; do
    for t in "$d"/*; do
        [[ "${t##*/}" == jq || -e "$WORK/nojq/${t##*/}" ]] || ln -sf "$t" "$WORK/nojq/${t##*/}"
    done
done
# unread <label> <PATH> <file> <text>
unread() {
    local label="$1" path="$2" file="$3" want="$4" f rc
    for f in github text junit; do
        rc=0
        PATH="$path" "$BASH" "$RUNTIME_SRC/report.sh" "$f" "$file" >"$WORK/unread" 2>"$WORK/unread.err" || rc=$?
        if [[ "$rc" -ne 0 ]] || ! grep -qF "$want" "$WORK/unread"; then
            fail "$f: $label: rc $rc, $(head -4 "$WORK/unread")"
        elif [[ "$f" == junit ]] && ! { one_failure "$WORK/unread" "$want" && grep -qF "$want" "$WORK/unread.err"; }; then
            fail "junit: $label: not one failing test case, or nothing in the log: $(cat "$WORK/unread" "$WORK/unread.err")"
        else
            pass "$f: $label: says why, exit 0"
        fi
    done
}
unread "no jq" "$WORK/nojq" "$WORK/bad.json" "this job has no jq"
unread "no report" "$PATH" "$WORK/none.json" "No report found"
echo '[]' >"$WORK/a <b> & \"c\".json"
RC=0
bash "$RUNTIME_SRC/report.sh" junit "$WORK/a <b> & \"c\".json" >"$WORK/unread" 2>/dev/null || RC=$?
if [[ "$RC" -eq 0 ]] && one_failure "$WORK/unread" 'a <b> & "c".json'; then
    pass "junit: a file name with XML characters in the reason"
else
    fail "junit: a file name with XML characters: rc $RC, $(cat "$WORK/unread")"
fi
expect "an unknown format is a usage error, report or not" \
    "$(bash "$RUNTIME_SRC/report.sh" html "$WORK/none.json" >/dev/null 2>&1; echo $?)" 2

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
