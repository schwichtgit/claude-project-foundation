#!/bin/bash
set -euo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# INFRA-018: Platform Config Generation test.
# Exercises every testing_step from feature `platform-config-generation`
# in feature_list.json against mktemp fixtures, with no live init or
# upgrade session required.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Pinned shellcheck (.tool-versions); never the OS binary.
SHELLCHECK="$REPO_ROOT/scripts/shellcheck.sh"
GEN="$REPO_ROOT/.claude-plugin/lib/cpf-generate-configs.sh"
BUNDLED_POLICY="$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/policy.json"
TIERS_FILE="$REPO_ROOT/.claude-plugin/upgrade-tiers.json"

# The helpers run with the system bash: 3.2 on macOS.
bash() { /bin/bash "$@"; }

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

WORKDIR="$(mktemp -d 2>/dev/null || mktemp -d -t 'cpf-cfg')"

make_fixture() {
    local name="$1"
    local dir="$WORKDIR/$name"
    mkdir -p "$dir/.cpf"
    cp "$BUNDLED_POLICY" "$dir/.cpf/policy.json"
    printf '%s\n' "$dir"
}

# --- 1: generator exists and is executable (testing_step 1) ---
echo "=== generator presence ==="

if [[ -f "$GEN" ]]; then
    pass "cpf-generate-configs.sh exists"
else
    fail "cpf-generate-configs.sh missing at $GEN"
fi

if [[ -x "$GEN" ]]; then
    pass "cpf-generate-configs.sh is executable"
else
    fail "cpf-generate-configs.sh not executable"
fi

# --- 2: fresh fixture matches bundled defaults (testing_step 2) ---
echo ""
echo "=== fresh fixture matches bundled defaults ==="

FIX="$(make_fixture case-fresh)"
bash "$GEN" --project-dir "$FIX" >/dev/null

if [[ -f "$FIX/.prettierignore" ]]; then
    pass ".prettierignore generated"
else
    fail ".prettierignore not generated"
fi
if [[ -f "$FIX/.markdownlint-cli2.yaml" ]]; then
    pass ".markdownlint-cli2.yaml generated"
else
    fail ".markdownlint-cli2.yaml not generated"
fi
if [[ -f "$FIX/.cpf/shellcheck-excludes.txt" ]]; then
    pass ".cpf/shellcheck-excludes.txt generated"
else
    fail ".cpf/shellcheck-excludes.txt not generated"
fi

# INFRA-031: bundled scaffold copies of .prettierignore and
# .markdownlint-cli2.yaml were retired (the generator is sole
# writer). Determinism is enforced by check-config-determinism.sh.
# Generated content is sanity-checked here against a stable marker
# from the bundled policy's exclude list.
if grep -qxF 'PLAN.md' "$FIX/.prettierignore"; then
    pass ".prettierignore reflects bundled policy exclude list"
else
    fail ".prettierignore missing bundled-policy marker entry"
fi
if grep -qF 'MD013' "$FIX/.markdownlint-cli2.yaml"; then
    pass ".markdownlint-cli2.yaml contains expected config block"
else
    fail ".markdownlint-cli2.yaml missing MD013 config block"
fi

EXPECTED_SHELL="./.git/*
*/.venv/*
*/node_modules/*
*/target/*
*/dist/*"
ACTUAL_SHELL="$(cat "$FIX/.cpf/shellcheck-excludes.txt")"
if [[ "$ACTUAL_SHELL" == "$EXPECTED_SHELL" ]]; then
    pass "shellcheck-excludes.txt matches bundled policy entries"
else
    fail "shellcheck-excludes.txt mismatch"
    diff <(printf '%s\n' "$EXPECTED_SHELL") <(printf '%s\n' "$ACTUAL_SHELL") || true
fi

# --- 3: modified prettier exclude reflected in output (testing_step 3) ---
echo ""
echo "=== policy edit drives .prettierignore content ==="

FIX="$(make_fixture case-edit)"
# Add a custom entry; keep the existing 6 so groupings stay sensible.
jq '.hooks.prettier.exclude += ["build/snapshot.json"]' \
    "$FIX/.cpf/policy.json" >"$FIX/.cpf/policy.json.new"
mv "$FIX/.cpf/policy.json.new" "$FIX/.cpf/policy.json"

bash "$GEN" --project-dir "$FIX" >/dev/null

if grep -qF 'build/snapshot.json' "$FIX/.prettierignore"; then
    pass "modified prettier exclude appears in regenerated .prettierignore"
else
    fail "modified prettier exclude missing from regenerated .prettierignore"
fi

# --- 4: write-if-different preserves mtimes (testing_step 4) ---
echo ""
echo "=== idempotent re-run preserves mtimes ==="

FIX="$(make_fixture case-mtime)"
bash "$GEN" --project-dir "$FIX" >/dev/null

# Backdate to a fixed past time so the re-run cannot accidentally match.
touch -t 202001010000 "$FIX/.prettierignore" "$FIX/.markdownlint-cli2.yaml" "$FIX/.cpf/shellcheck-excludes.txt"

# Prefer GNU stat -c when available (Linux, brew coreutils); fall back to
# BSD stat -f on macOS without coreutils. Errors are silenced; the chain
# ensures one of the two yields a numeric mtime.
get_mtime() {
    stat -c '%Y' "$1" 2>/dev/null || stat -f '%m' "$1" 2>/dev/null
}

mtime_before_p="$(get_mtime "$FIX/.prettierignore")"
mtime_before_m="$(get_mtime "$FIX/.markdownlint-cli2.yaml")"
mtime_before_s="$(get_mtime "$FIX/.cpf/shellcheck-excludes.txt")"

bash "$GEN" --project-dir "$FIX" >/dev/null

mtime_after_p="$(get_mtime "$FIX/.prettierignore")"
mtime_after_m="$(get_mtime "$FIX/.markdownlint-cli2.yaml")"
mtime_after_s="$(get_mtime "$FIX/.cpf/shellcheck-excludes.txt")"

if [[ "$mtime_before_p" == "$mtime_after_p" ]]; then
    pass ".prettierignore mtime preserved across no-op rerun"
else
    fail ".prettierignore mtime changed: $mtime_before_p -> $mtime_after_p"
fi
if [[ "$mtime_before_m" == "$mtime_after_m" ]]; then
    pass ".markdownlint-cli2.yaml mtime preserved across no-op rerun"
else
    fail ".markdownlint-cli2.yaml mtime changed: $mtime_before_m -> $mtime_after_m"
fi
if [[ "$mtime_before_s" == "$mtime_after_s" ]]; then
    pass "shellcheck-excludes.txt mtime preserved across no-op rerun"
else
    fail "shellcheck-excludes.txt mtime changed: $mtime_before_s -> $mtime_after_s"
fi

# --- 5: malformed policy fails fast, no half-generated state (testing_step 5) ---
echo ""
echo "=== malformed policy fails fast ==="

FIX="$(make_fixture case-bad-json)"
# Inject a trailing comma to break JSON.
sed -i.bak 's/"verify-quality":/,"verify-quality":/' "$FIX/.cpf/policy.json"
rm -f "$FIX/.cpf/policy.json.bak"

set +e
ERR_OUT="$(bash "$GEN" --project-dir "$FIX" 2>&1)"
ERR_RC=$?
set -e

if [[ "$ERR_RC" -ne 0 ]]; then
    pass "malformed policy yields nonzero exit ($ERR_RC)"
else
    fail "malformed policy exited 0"
fi
if grep -qiE 'ERROR|invalid|JSON' <<<"$ERR_OUT"; then
    pass "malformed policy emits readable error"
else
    fail "malformed policy error output not informative: $ERR_OUT"
fi
if [[ ! -f "$FIX/.prettierignore" && ! -f "$FIX/.markdownlint-cli2.yaml" && ! -f "$FIX/.cpf/shellcheck-excludes.txt" ]]; then
    pass "no half-generated outputs after malformed policy"
else
    fail "half-generated outputs present after malformed policy"
fi

# --- 6: tier registry membership (INFRA-031: third-party tool config) ---
echo ""
echo "=== tier registry membership ==="

# INFRA-031 retired the overwrite-tier listings of .prettierignore
# and .markdownlint-cli2.yaml; both files are now produced by the
# generator and recorded in the top-level _third_party_tool_config
# array (covered explicitly in Tests 9 and 10 below).

REVIEW_PRETTIER="$(jq -r '.tiers.review[]? | select(. == ".prettierignore")' "$TIERS_FILE")"
if [[ -z "$REVIEW_PRETTIER" ]]; then
    pass ".prettierignore not under review tier"
else
    fail ".prettierignore still listed under review tier"
fi
OVERWRITE_HITS="$(jq -r '.tiers.overwrite[]? | select(. == ".prettierignore" or . == ".markdownlint-cli2.yaml")' "$TIERS_FILE")"
if [[ -z "$OVERWRITE_HITS" ]]; then
    pass ".prettierignore and .markdownlint-cli2.yaml removed from overwrite tier"
else
    fail "still listed under overwrite tier: $OVERWRITE_HITS"
fi

# --- 7: prettier --check honors generated .prettierignore (testing_step 7) ---
echo ""
echo "=== prettier --check honors generated .prettierignore ==="

FIX="$(make_fixture case-prettier)"
bash "$GEN" --project-dir "$FIX" >/dev/null

# Match what init seeds alongside the generator: copy the bundled
# .prettierrc.json so prettier honors the same singleQuote style the
# generator emits. Without it prettier uses defaults (double quotes)
# and the generated YAML reads as a format violation.
cp "$REPO_ROOT/.claude-plugin/scaffold/common/.prettierrc.json" "$FIX/.prettierrc.json"

# Drop a parser-applicable file matching one of the generated ignores so
# we exercise the file as an ignore-list, not as a parser input. The
# bundled prettier exclude list contains "PLAN.md";
# prettier --check should silently skip it and exit 0.
printf '# placeholder\n' >"$FIX/PLAN.md"

set +e
PRETTIER_OUT="$(cd "$FIX" && "$REPO_ROOT/node_modules/.bin/prettier" --check . 2>&1)"
PRETTIER_RC=$?
set -e

if [[ "$PRETTIER_RC" -eq 0 ]]; then
    pass "prettier --check exits 0 with generated .prettierignore in place"
else
    fail "prettier --check failed (rc=$PRETTIER_RC): $PRETTIER_OUT"
fi

# --- 8: shellcheck the generator (testing_step 8) ---
echo ""
echo "=== shellcheck the generator ==="

if "$SHELLCHECK" "$GEN" >/dev/null 2>&1; then
    pass "shellcheck clean on cpf-generate-configs.sh"
else
    fail "shellcheck reported issues:"
    "$SHELLCHECK" "$GEN" || true
fi

# --- 9: INFRA-031 ADR-002 compliance: third-party tool config registry ---
echo ""
echo "=== INFRA-031: _third_party_tool_config registry ==="

THIRD_PARTY="$(jq -r '._third_party_tool_config[]?' "$TIERS_FILE")"
for expected in .prettierignore .markdownlint-cli2.yaml .prettierrc.json .gitignore; do
    if grep -qx "$expected" <<<"$THIRD_PARTY"; then
        pass "$expected listed in _third_party_tool_config"
    else
        fail "$expected missing from _third_party_tool_config"
    fi
done

# --- 10: INFRA-031 ADR-002 compliance: bundled scaffold copies retired ---
echo ""
echo "=== INFRA-031: bundled lint configs are deleted ==="

if [[ ! -e "$REPO_ROOT/.claude-plugin/scaffold/common/.prettierignore" ]]; then
    pass ".claude-plugin/scaffold/common/.prettierignore is absent"
else
    fail ".claude-plugin/scaffold/common/.prettierignore still present"
fi
if [[ ! -e "$REPO_ROOT/.claude-plugin/scaffold/common/.markdownlint-cli2.yaml" ]]; then
    pass ".claude-plugin/scaffold/common/.markdownlint-cli2.yaml is absent"
else
    fail ".claude-plugin/scaffold/common/.markdownlint-cli2.yaml still present"
fi

# --- 11: policy without a tool section leaves that tool's config alone ---
echo ""
echo "=== absent policy section leaves host config untouched ==="
FIX="$WORKDIR/fix-partial"
mkdir -p "$FIX/.cpf"
cat >"$FIX/.cpf/policy.json" <<'JSON'
{"hooks":{"verify-quality":{"orchestrator":"custom","custom_command":"scripts/lint.sh","severity":"error"},
 "shellcheck":{"include":["**/*.sh"],"exclude":["*/.venv/*"],"orchestrator":"none","severity":"error"}}}
JSON
printf '# host ignores\nbuild/\n' >"$FIX/.prettierignore"
printf 'config:\n  MD013:\n    line_length: 120\n\nignores:\n  - "docs/generated/**"\n' >"$FIX/.markdownlint-cli2.yaml"
cp "$FIX/.prettierignore" "$FIX/p.orig"
cp "$FIX/.markdownlint-cli2.yaml" "$FIX/m.orig"
if CPF_POLICY_FILE="$FIX/.cpf/policy.json" bash "$GEN" --project-dir "$FIX" >/dev/null 2>&1 \
    && cmp -s "$FIX/p.orig" "$FIX/.prettierignore" \
    && cmp -s "$FIX/m.orig" "$FIX/.markdownlint-cli2.yaml"; then
    pass "no prettier/markdownlint section: host files byte-identical"
else
    fail "host config changed although the policy has no section for it"
fi
if [[ "$(cat "$FIX/.cpf/shellcheck-excludes.txt" 2>/dev/null)" == "*/.venv/*" ]]; then
    pass "section that is present (shellcheck) is still generated"
else
    fail "shellcheck-excludes.txt not generated from the present section"
fi

# --- 12: existing markdownlint config keeps its rules; only ignores change ---
echo ""
echo "=== markdownlint: host rules preserved, ignores replaced ==="
FIX="$(make_fixture md-preserve)"
jq '.hooks.markdownlint.exclude = ["docs/generated/**", "vendor/**"]' \
    "$BUNDLED_POLICY" >"$FIX/.cpf/policy.json"
cat >"$FIX/.markdownlint-cli2.yaml" <<'YAML'
# Project markdownlint settings
config:
  MD013:
    line_length: 120
  MD046: false

ignores:
- "old/**"
  # stale comment inside the list
- 'older/**'

globs:
  - "**/*.md"
YAML
cp "$FIX/.markdownlint-cli2.yaml" "$FIX/m.host"
GEN_RC=0
GEN_OUT="$(bash "$GEN" --project-dir "$FIX" 2>&1)" || GEN_RC=$?
if [[ "$GEN_RC" -eq 6 ]] && cmp -s "$FIX/m.host" "$FIX/.markdownlint-cli2.yaml" \
    && [[ ! -e "$FIX/.prettierignore" ]] \
    && grep -qF 'old/** (hooks.markdownlint.exclude)' <<<"$GEN_OUT" && grep -qF 'older/**' <<<"$GEN_OUT"; then
    pass "ignores the policy lacks: exit 6, each one named, no file written"
else
    fail "ignores the policy lacks: rc $GEN_RC, $GEN_OUT"
fi
DIFF_OUT="$(bash "$GEN" --project-dir "$FIX" --diff 2>/dev/null)" || true
if cmp -s "$FIX/m.host" "$FIX/.markdownlint-cli2.yaml" && [[ ! -e "$FIX/.prettierignore" ]] \
    && grep -qxF -- '-- "old/**"' <<<"$DIFF_OUT" && grep -qxF "+  - 'vendor/**'" <<<"$DIFF_OUT"; then
    pass "--diff shows the change and writes nothing"
else
    fail "--diff: $DIFF_OUT"
fi
bash "$GEN" --project-dir "$FIX" --drop-ignores >/dev/null 2>&1
EXPECTED="$(cat <<'YAML'
# Project markdownlint settings
config:
  MD013:
    line_length: 120
  MD046: false

ignores:
  - 'docs/generated/**'
  - 'vendor/**'

globs:
  - "**/*.md"
YAML
)"
if [[ "$(cat "$FIX/.markdownlint-cli2.yaml")" == "$EXPECTED" ]]; then
    pass "rules, comments, and other keys preserved; ignores replaced"
else
    fail "markdownlint config not preserved as expected"
    diff <(printf '%s\n' "$EXPECTED") "$FIX/.markdownlint-cli2.yaml" || true
fi
cp "$FIX/.markdownlint-cli2.yaml" "$FIX/m.first"
CPF_POLICY_FILE="$FIX/.cpf/policy.json" bash "$GEN" --project-dir "$FIX" >/dev/null 2>&1
if cmp -s "$FIX/m.first" "$FIX/.markdownlint-cli2.yaml"; then
    pass "second run is byte-identical (idempotent)"
else
    fail "second run changed .markdownlint-cli2.yaml"
fi

# --- 13: flow-form ignores and missing ignores key ---
echo ""
echo "=== markdownlint: flow-form and absent ignores ==="
FIX="$(make_fixture md-flow)"
jq '.hooks.markdownlint.exclude = ["a/**"]' "$BUNDLED_POLICY" >"$FIX/.cpf/policy.json"
printf 'config:\n  MD013: false\nignores: ["x/**", "y/**"]\n' >"$FIX/.markdownlint-cli2.yaml"
CPF_POLICY_FILE="$FIX/.cpf/policy.json" bash "$GEN" --project-dir "$FIX" --drop-ignores >/dev/null 2>&1
if [[ "$(cat "$FIX/.markdownlint-cli2.yaml")" == "$(printf "config:\n  MD013: false\nignores:\n  - 'a/**'")" ]]; then
    pass "flow-form ignores replaced with block form"
else
    fail "flow-form ignores not replaced"
    cat "$FIX/.markdownlint-cli2.yaml"
fi
FIX="$(make_fixture md-noignores)"
jq '.hooks.markdownlint.exclude = ["a/**"]' "$BUNDLED_POLICY" >"$FIX/.cpf/policy.json"
printf 'config:\n  MD013: false\n' >"$FIX/.markdownlint-cli2.yaml"
CPF_POLICY_FILE="$FIX/.cpf/policy.json" bash "$GEN" --project-dir "$FIX" >/dev/null 2>&1
if [[ "$(cat "$FIX/.markdownlint-cli2.yaml")" == "$(printf "config:\n  MD013: false\n\nignores:\n  - 'a/**'")" ]]; then
    pass "missing ignores key is appended; rules kept"
else
    fail "missing ignores key not appended correctly"
    cat "$FIX/.markdownlint-cli2.yaml"
fi

# --- 14: every layout of ignores: is read, or the file is refused ---
echo ""
echo "=== markdownlint: layouts of ignores: ==="
JSYAML="$REPO_ROOT/node_modules/js-yaml"
[[ -d "$JSYAML" ]] || cpf_test_skip "node_modules/js-yaml not found (run npm ci)"
# What a YAML parser reads; a duplicate key is an error there.
yaml_json() { node -e 'const d = require(process.argv[1]).load(require("fs").readFileSync(process.argv[2], "utf8")); process.stdout.write(JSON.stringify(eval(process.argv[3])))' "$JSYAML" "$1" "$2"; }
n=0
# layout <label> <file content>: with a policy that adds one entry, the
# result has the old entries and the new one, and the rest is unchanged.
layout() {
    local f want got rest_before rest_after
    n=$((n + 1))
    FIX="$(make_fixture "layout-$n")"
    f="$FIX/.markdownlint-cli2.yaml"
    printf '%s\n' "$2" >"$f"
    want="$(yaml_json "$f" '[...(d.ignores || []), "new/**"]')"
    rest_before="$(yaml_json "$f" '({ ...d, ignores: 0 })')"
    jq --argjson e "$want" '.hooks.markdownlint.exclude = $e' "$BUNDLED_POLICY" >"$FIX/.cpf/policy.json"
    if ! bash "$GEN" --project-dir "$FIX" >/dev/null 2>"$FIX/err"; then
        fail "$1: $(cat "$FIX/err")"
        return
    fi
    got="$(yaml_json "$f" 'd.ignores' 2>&1)" || true
    rest_after="$(yaml_json "$f" '({ ...d, ignores: 0 })' 2>&1)" || true
    if [[ "$got" == "$want" && "$rest_after" == "$rest_before" ]]; then
        pass "$1"
    else
        fail "$1: got $(head -c 300 <<<"$got")"
    fi
}
layout "quoted key" $'config:\n  MD013: false\n"ignores":\n  - "x/**"\nglobs: ["*.md"]'
layout "single-quoted key, flow" $'\'ignores\': [x, y]\nconfig: { MD013: false }'
layout "anchor on the list" $'ignores: &i\n  - x/**\nother: 1'
FIX="$(make_fixture anchor-used)"
printf 'ignores: &i\n  - x/**\nother: *i\n' >"$FIX/.markdownlint-cli2.yaml"
cp "$FIX/.markdownlint-cli2.yaml" "$FIX/m.orig"
rc=0
bash "$GEN" --project-dir "$FIX" --drop-ignores >/dev/null 2>"$FIX/err" || rc=$?
if [[ "$rc" -eq 5 ]] && grep -q 'use the ignores: list' "$FIX/err" && cmp -s "$FIX/m.orig" "$FIX/.markdownlint-cli2.yaml"; then
    pass "a list other keys refer to is refused"
else
    fail "a list other keys refer to: rc $rc, $(cat "$FIX/err")"
fi
layout "anchor on a flow list" $'ignores: &i [x/**]\nconfig: {}'
layout "flow list over several lines" $'ignores: [\n  "x/**", # one\n  y/**,\n  ]\nconfig:\n  MD013: false'
layout "braces and commas inside a quoted glob" $'ignores: ["**/*.{md,txt}", \'it\'\'s\']'
layout "a bracket inside a quoted glob" $'ignores: ["[ab]*.md",\n  "c"]\nconfig: {}'
layout "space before the colon, unindented list, comments" $'ignores :\n# one\n- x # two\n\n- "y"\n\n# about globs\nglobs: ["*.md"]'
layout "an empty list" $'ignores: []\nconfig: {}'
layout "no list" $'config:\n  ignores: [not-this]'
for bad in 'ignores: *shared' 'ignores: some/**' $'ignores:\n  - x\n  - *y' $'ignores: [x]\nignores: [y]' \
    '{ ignores: [x] }' $'ignores: [x,\n'; do
    FIX="$(make_fixture refused)"
    printf '%s\n' "$bad" >"$FIX/.markdownlint-cli2.yaml"
    rc=0
    bash "$GEN" --project-dir "$FIX" --drop-ignores >/dev/null 2>"$FIX/err" || rc=$?
    if [[ "$rc" -eq 5 && "$(cat "$FIX/.markdownlint-cli2.yaml")" == "$(printf '%s' "$bad")" && ! -e "$FIX/.prettierignore" ]] \
        && grep -q 'cannot read ignores:' "$FIX/err"; then
        pass "refused, nothing written: $(tr '\n' '|' <<<"$bad")"
    else
        fail "$(tr '\n' '|' <<<"$bad"): rc $rc, $(cat "$FIX/err")"
    fi
    rm -rf "$FIX"
done

# --- 15: the project's own files ---
echo ""
echo "=== hand-made ignore files ==="
FIX="$(make_fixture hand-edited)"
bash "$GEN" --project-dir "$FIX" >/dev/null
printf '# ours\nvendor/\n' >>"$FIX/.prettierignore"
cp "$FIX/.prettierignore" "$FIX/p.orig"
rc=0
OUT="$(bash "$GEN" --project-dir "$FIX" 2>&1)" || rc=$?
if [[ "$rc" -eq 6 ]] && cmp -s "$FIX/p.orig" "$FIX/.prettierignore" && grep -qF 'vendor/ (hooks.prettier.exclude)' <<<"$OUT"; then
    pass "a line added by hand to .prettierignore is reported, not dropped"
else
    fail "a line added by hand: rc $rc, $OUT"
fi
jq '.hooks.prettier.exclude += ["vendor/", "last.json"]' "$BUNDLED_POLICY" >"$FIX/.cpf/policy.json"
bash "$GEN" --project-dir "$FIX" >/dev/null
if [[ "$(cat "$FIX/.prettierignore")" == "$(cat "$FIX/p.orig"; echo last.json)" ]]; then
    pass "with the entry in the policy the file keeps its comments and gets what is new"
else
    fail "comments lost: $(diff "$FIX/p.orig" "$FIX/.prettierignore")"
fi
FIX="$(make_fixture braces)"
jq '.hooks.prettier.exclude = ["gen/**/*.{json,yml}", "a", "b", "c", "x{1,2{a,b}}.md"]
    | .hooks.markdownlint.exclude = ["docs/*.{md,markdown}"]
    | .hooks.shellcheck.exclude = ["*/{dist,build}/*"]' "$BUNDLED_POLICY" >"$FIX/.cpf/policy.json"
bash "$GEN" --project-dir "$FIX" >/dev/null
if [[ "$(grep -v '^#' "$FIX/.prettierignore" | grep . | LC_ALL=C sort -u | tr '\n' ' ')" == "a b c gen/**/*.json gen/**/*.yml x1.md x2a.md x2b.md " ]] \
    && [[ "$(tr '\n' ' ' <"$FIX/.cpf/shellcheck-excludes.txt")" == "*/dist/* */build/* " ]]; then
    pass "brace alternatives are expanded for .prettierignore and shellcheck"
else
    fail "braces: $(tr '\n' ' ' <"$FIX/.prettierignore")"
fi
if grep -qxF "  - 'docs/*.{md,markdown}'" "$FIX/.markdownlint-cli2.yaml"; then
    pass "markdownlint-cli2 knows braces: the entry stays as written"
else
    fail "markdownlint entry: $(tail -n 2 "$FIX/.markdownlint-cli2.yaml")"
fi
mkdir -p "$FIX/gen/x"
printf '{"a":\n1}\n' >"$FIX/gen/x/bad.json"
if (cd "$FIX" && "$REPO_ROOT/node_modules/.bin/prettier" --check gen/x/bad.json >/dev/null 2>&1); then
    pass "prettier ignores a file that only a brace pattern excludes"
else
    fail "prettier checks a file the policy excludes with braces"
fi
OUT="$(bash "$GEN" --project-dir "$FIX")"
if [[ -z "$OUT" ]]; then pass "braces: a second run changes nothing"; else fail "braces: a second run: $OUT"; fi
for other in .markdownlint-cli2.jsonc .markdownlint-cli2.cjs .markdownlint-cli2.mjs; do
    FIX="$(make_fixture "other$other")"
    echo '{}' >"$FIX/$other"
    OUT="$(bash "$GEN" --project-dir "$FIX" 2>&1)" || true
    if grep -qF "the project has $other" <<<"$OUT" \
        && [[ ! -e "$FIX/.markdownlint-cli2.yaml" && -f "$FIX/.prettierignore" ]]; then
        pass "no .markdownlint-cli2.yaml next to $other"
    else
        fail "$other: a second markdownlint-cli2 config was written"
    fi
done
FIX="$(make_fixture linked)"
echo keep >"$WORKDIR/outside.txt"
ln -s "$WORKDIR/outside.txt" "$FIX/.prettierignore"
rc=0
bash "$GEN" --project-dir "$FIX" --drop-ignores >/dev/null 2>&1 || rc=$?
if [[ "$rc" -eq 5 && "$(cat "$WORKDIR/outside.txt")" == keep && -L "$FIX/.prettierignore" ]]; then
    pass "a symlinked .prettierignore is refused; its target is untouched"
else
    fail "a symlinked .prettierignore: rc $rc, $(head -n 1 "$WORKDIR/outside.txt")"
fi
FIX="$(make_fixture cwd)"
rc=0
(cd "$FIX" && /bin/bash "$GEN" --project-dir "" >/dev/null 2>&1) || rc=$?
if [[ "$rc" -eq 2 && ! -e "$FIX/.prettierignore" ]]; then
    pass "an empty --project-dir is an error, not the current directory"
else
    fail "an empty --project-dir: rc $rc"
fi

echo ""
echo "$PASSED of $TOTAL tests passed"
if [[ "$FAILED" -eq 0 ]]; then
    exit 0
else
    exit 1
fi
