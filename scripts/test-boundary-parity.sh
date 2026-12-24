#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# Boundary parity: the cpf checks runtime gives the same verdict at every
# boundary. A downstream-style fixture (a copied .cpf/runtime, no plugin
# tree, pinned tools) is checked with
#   verify.sh --boundary agent            (Claude Code Stop hook)
#   verify.sh --boundary git --staged     (git pre-commit)
#   verify.sh --boundary ci               (CI templates)
# A clean tree must pass everywhere; each seeded violation must fail
# everywhere; a violation in a policy-excluded path must pass everywhere.
# The matrix at the end does this for every tool, severity and exclude.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# CPF_TEST_PLUGIN=<dir>: another copy of .claude-plugin (to see a test fail
# on an older runtime).
PLUGIN="${CPF_TEST_PLUGIN:-$REPO_ROOT/.claude-plugin}"
RUNTIME_SRC="$PLUGIN/scaffold/common/.cpf/runtime"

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

if [[ ! -x "$REPO_ROOT/node_modules/.bin/prettier" ]]; then
    cpf_test_skip "node_modules missing (run npm ci)"
fi

WORKDIR=""
trap '[[ -n "$WORKDIR" && -d "$WORKDIR" ]] && rm -rf "$WORKDIR"' EXIT
WORKDIR="$(mktemp -d 2>/dev/null || mktemp -d -t 'cpf-parity')"

# A downstream project: runtime copied in, pinned tools, a policy.
new_project() {
    local dir="$WORKDIR/$1"
    mkdir -p "$dir/.cpf" "$dir/vendor" "$dir/docs" "$dir/scripts"
    cp -R "$RUNTIME_SRC" "$dir/.cpf/runtime"
    ln -s "$REPO_ROOT/node_modules" "$dir/node_modules"
    cp "$REPO_ROOT/.tool-versions" "$dir/.tool-versions"
    printf 'node_modules\n' >"$dir/.gitignore"
    cat >"$dir/.cpf/policy.json" <<'JSON'
{
  "hooks": {
    "prettier": { "include": ["**/*.md", "**/*.json"], "exclude": ["vendor/**"], "severity": "error" },
    "markdownlint": { "include": ["**/*.md"], "exclude": ["vendor/**"], "severity": "error" },
    "shellcheck": { "include": ["**/*.sh"], "exclude": ["vendor/**"], "severity": "error" },
    "verify-quality": { "orchestrator": "custom", "custom_command": "true", "severity": "error" }
  }
}
JSON
    "$REPO_ROOT/node_modules/.bin/prettier" --write "$dir/.cpf/policy.json" >/dev/null
    printf '# Docs\n\nSome text.\n' >"$dir/docs/guide.md"
    printf '#!/bin/bash\necho "ok"\n' >"$dir/scripts/run.sh"
    (
        cd "$dir" || exit 1
        git init -q
        git config user.email t@e
        git config user.name t
        git checkout -q -b feat/test
        git add -A
    )
    printf '%s\n' "$dir"
}

# Run all three boundaries; print "agent git ci" exit codes.
verdicts() {
    local dir="$1" a g c
    a=0
    g=0
    c=0
    (cd "$dir" && CLAUDE_PROJECT_DIR="$dir" bash .cpf/runtime/verify.sh --boundary agent) >"$WORKDIR/agent.log" 2>&1 || a=$?
    (cd "$dir" && CLAUDE_PROJECT_DIR="$dir" bash .cpf/runtime/verify.sh --boundary git --staged) >"$WORKDIR/git.log" 2>&1 || g=$?
    (cd "$dir" && CLAUDE_PROJECT_DIR="$dir" bash .cpf/runtime/verify.sh --boundary ci) >"$WORKDIR/ci.log" 2>&1 || c=$?
    printf '%s %s %s\n' "$a" "$g" "$c"
}

expect() {
    local label="$1" want="$2" got="$3"
    if [[ "$got" == "$want" ]]; then
        pass "$label: agent/git/ci = $got"
    else
        fail "$label: agent/git/ci expected $want, got $got"
        sed 's/^/    ci| /' "$WORKDIR/ci.log" | tail -8
    fi
}

echo "=== clean project passes at every boundary ==="
P="$(new_project clean)"
expect "clean tree" "0 0 0" "$(verdicts "$P")"

echo ""
echo "=== each seeded violation fails at every boundary ==="
P="$(new_project unformatted)"
printf '#   Docs\n\nSome   text.\n\n\n\n' >"$P/docs/guide.md"
printf '{"a":1,\n"b":2}\n' >"$P/docs/data.json"
(cd "$P" && git add -A)
expect "unformatted JSON/markdown (prettier)" "2 2 2" "$(verdicts "$P")"

P="$(new_project mdlint)"
printf '# Title\n\n### Skipped level\n\nText.\n' >"$P/docs/guide.md"
(cd "$P" && git add -A)
expect "heading level skip (markdownlint MD001)" "2 2 2" "$(verdicts "$P")"

P="$(new_project shlint)"
cat >"$P/scripts/run.sh" <<'SH'
#!/bin/bash
x=$1
echo $x
SH
(cd "$P" && git add -A)
expect "unquoted variable (shellcheck SC2086)" "2 2 2" "$(verdicts "$P")"

echo ""
echo "=== a violation in a policy-excluded path passes at every boundary ==="
P="$(new_project excluded)"
printf '#   Bad\n### skip\n' >"$P/vendor/notes.md"
cat >"$P/vendor/tool.sh" <<'SH'
#!/bin/bash
echo $1
SH
(cd "$P" && git add -A)
expect "violations only under vendor/" "0 0 0" "$(verdicts "$P")"

echo ""
echo "=== git checks staged content, not the working tree ==="
P="$(new_project staged)"
printf '#   Docs\n\nSome   text.\n' >"$P/docs/guide.md"
# Staged copy is clean; the unstaged edit is not.
expect "clean staged, dirty working tree" "2 0 2" "$(verdicts "$P")"

echo ""
echo "=== an untracked file is checked by agent only ==="
P="$(new_project untracked)"
(cd "$P" && git commit -q -m "chore: base" --no-verify)
printf '#   Scratch\n\n\n' >"$P/docs/scratch.md"
expect "unformatted untracked scratch file" "2 0 0" "$(verdicts "$P")"

echo ""
echo "=== missing linters fail at every boundary ==="
P="$(new_project nolinters)"
rm "$P/node_modules"
# Keep PATH free of any globally installed prettier/markdownlint.
verdicts_no_global() {
    PATH="/usr/bin:/bin" verdicts "$1"
}
expect "node linters not installed" "2 2 2" "$(verdicts_no_global "$P")"
for b in agent git ci; do
    if grep -q 'FAIL: prettier not installed; [0-9]* file(s) not checked' "$WORKDIR/$b.log" \
        && grep -q 'install and pin it: npm install --save-dev --save-exact prettier' "$WORKDIR/$b.log" \
        && grep -q 'or turn it off: remove hooks.prettier' "$WORKDIR/$b.log"; then
        pass "$b: the missing linter is named, with the ways out"
    else
        fail "$b: missing-linter message not found"
    fi
done

echo ""
echo "=== every tool, severity and exclude: one verdict at every boundary ==="
# One project with a finding for each tool. The language tools are stubs that
# fail on a marker in a file, given by name or in a directory they walk; the
# built-in walk is on, since it is the path that once linted differently.
MBIN="$WORKDIR/matrix-bin"
mkdir -p "$MBIN"
# marker_stub <path> <marker expression>: BAD_<marker> in a file is a finding.
# The marker is split in the stub, which may be in a directory it walks.
marker_stub() {
    mkdir -p "$(dirname "$1")"
    cat >"$1" <<EOF
#!/bin/bash
m="$2"
rc=0
for a in "\$@"; do
    [[ "\$a" == ./... ]] && a=.
    if [[ -e "\$a" ]] && grep -rl "BAD""_\$m" "\$a"; then rc=1; fi
done
exit \$rc
EOF
    chmod +x "$1"
}
# shellcheck disable=SC2016  # expanded in the stub
marker_stub "$MBIN/.ruff" '$([[ "$1" == check ]] && echo LINT || echo FORMAT)'
marker_stub "$MBIN/.black" BLACK
marker_stub "$MBIN/.eslint" ESLINT
marker_stub "$MBIN/.vet" VET
marker_stub "$MBIN/golangci-lint" GOLANGCI
marker_stub "$MBIN/.yaml" YAML
cat >"$MBIN/go" <<EOF
#!/bin/bash
case "\$1" in
    list) echo "\$PWD/bad" ;;
    vet) exec "$MBIN/.vet" "\$@" ;;
esac
EOF
# shellcheck disable=SC2016  # the body of the stub
printf '#!/bin/bash\nshift\ngrep -l "BAD"_GOFMT "$@"\nexit 0\n' >"$MBIN/gofmt"
# shellcheck disable=SC2016  # the body of the stub
printf '#!/bin/bash\n[[ "$2" == "import yaml" ]] && exit 0\nshift 2\nexec "%s" "$@"\n' "$MBIN/.yaml" >"$MBIN/python3"
chmod +x "$MBIN"/go "$MBIN"/gofmt "$MBIN"/python3

# seed <dir>: a finding for every tool, each in <project>/<dir>.
seed() {
    local d="$1"
    mkdir -p py/"$d" bl/"$d" js/"$d" go/"$d" gc/"$d" other/"$d"
    printf 'BAD_LINT\nBAD_FORMAT\n' >"py/$d/a.py"
    echo BAD_BLACK >"bl/$d/a.py"
    echo BAD_ESLINT >"js/$d/a.js"
    printf 'package x\n// BAD_VET BAD_GOFMT\n' >"go/$d/a.go"
    printf 'package x\n// BAD_GOLANGCI\n' >"gc/$d/a.go"
    echo 'a: BAD_YAML' >"other/$d/a.yml"
    printf '{"a":1,\n"b":2}\n' >"other/$d/a.json"
    printf '# Title\n\n### Skipped level\n\nText.\n' >"other/$d/a.md"
    # shellcheck disable=SC2016  # text of the fixture
    printf '#!/bin/bash\necho $1\n' >"other/$d/a.sh"
}
# matrix_project <name> <hooks JSON> <dir of the findings>
matrix_project() {
    P="$(new_project "$1")"
    rm "$P/node_modules"
    mkdir -p "$P/node_modules/.bin"
    ln -s "$REPO_ROOT/node_modules/.bin/prettier" "$REPO_ROOT/node_modules/.bin/markdownlint-cli2" "$P/node_modules/.bin/"
    cp "$MBIN/.eslint" "$P/node_modules/.bin/eslint"
    printf 'node_modules\n.venv\n' >"$P/.gitignore"
    jq -n --argjson h "$2" '{hooks: $h}' >"$P/.cpf/policy.json"
    (
        cd "$P" || exit 1
        git add -A
        git commit -q -m "chore: base" --no-verify
        mkdir py bl js go gc
        printf '[tool.ruff]\n' >py/pyproject.toml
        printf '[tool.black]\n' >bl/pyproject.toml
        for d in py bl; do
            mkdir -p "$d/.venv/bin"
            cp "$MBIN/.ruff" "$d/.venv/bin/ruff"
            cp "$MBIN/.black" "$d/.venv/bin/black"
        done
        echo '{}' >js/package.json
        echo '[]' >js/eslint.config.js
        printf 'module go\n' | tee go/go.mod >gc/go.mod
        touch gc/.golangci.toml
        seed "$3"
        # protoc writes these: never linted.
        printf 'BAD_LINT\nBAD_FORMAT\n' >py/x_pb2.py
        git add -A
    )
}
# The verdict of each tool: "FAIL: Ruff lint (py)", one per line. Not the
# warnings about unpinned copies.
tool_verdicts() {
    grep -oE '(FAIL|WARN|INFO): .*' "$1" | grep -v 'not pinned' | sort
}
MATRIX_TOOLS=("shellcheck:shellcheck reported issues" "prettier:prettier: files not formatted"
    "markdownlint:markdownlint reported issues" "eslint:ESLint (js)" "ruff:Ruff lint (py)"
    "ruff:Ruff format (py)" "black:Black (bl)" "go:gofmt (fix with gofmt -w)" "go:go vet (go)"
    "go:golangci-lint (gc)" "yaml:YAML syntax")
# expected <hooks JSON>: the verdicts when every tool has its finding.
expected() {
    local entry sev
    for entry in "${MATRIX_TOOLS[@]}"; do
        sev="$(jq -r --arg t "${entry%%:*}" '.[$t].severity // ."verify-quality".severity' <<<"$1")"
        case "$sev" in
            error) printf 'FAIL: ' ;;
            warning) printf 'WARN: ' ;;
            info) printf 'INFO: ' ;;
        esac
        printf '%s\n' "${entry#*:}"
    done | sort
}
# matrix <label> <hooks JSON> <dir of the findings> <"" when they are excluded>
MATRIX_N=0
matrix() {
    local label="$1" want="" b got rc=0
    MATRIX_N=$((MATRIX_N + 1))
    matrix_project "matrix$MATRIX_N" "$2" "$3"
    [[ -z "$4" ]] || want="$(expected "$2")"
    [[ "$want" != *FAIL:* ]] || rc=2
    expect "$label" "$rc $rc $rc" "$(PATH="$MBIN:$PATH" verdicts "$P")"
    for b in agent git ci; do
        got="$(tool_verdicts "$WORKDIR/$b.log")"
        if [[ "$got" == "$want" ]]; then
            pass "$label: $b: every tool has the expected verdict"
        else
            fail "$label: $b: verdicts differ (< expected, > found)"
            diff <(echo "$want") <(echo "$got") | sed 's/^/    /'
        fi
    done
}
SCOPES='{"prettier": {"include": ["other/**/*.json"]}, "markdownlint": {"include": ["other/**/*.md"]}, "shellcheck": {}, "eslint": {}, "ruff": {}, "black": {}, "go": {}, "yaml": {}}'
# hooks <verify-quality severity> <jq filter on the sections>
hooks() {
    jq -c --arg q "$1" "$2"' | . + {"verify-quality": {orchestrator: "none", severity: $q}}' <<<"$SCOPES"
}
matrix "every section error" "$(hooks warning 'map_values(.severity = "error")')" bad 1
matrix "every section warning" "$(hooks error 'map_values(.severity = "warning")')" bad 1
matrix "every section info" "$(hooks error 'map_values(.severity = "info")')" bad 1
matrix "sections without a severity: that of verify-quality" "$(hooks warning '.')" bad 1
matrix "no language sections: verify-quality is the default" "$(hooks warning '{prettier, markdownlint}')" bad 1
matrix "no language sections: error" "$(hooks error '{prettier, markdownlint}')" bad 1
matrix "a severity of its own for each tool" "$(hooks error '
    .shellcheck.severity = "warning" | .prettier.severity = "info" | .markdownlint.severity = "error"
    | .eslint.severity = "warning" | .ruff.severity = "error" | .black.severity = "info"
    | .go.severity = "warning" | .yaml.severity = "error"')" bad 1
matrix "findings only in excluded files" "$(hooks error 'map_values(. + {severity: "error", exclude: ["*/gen/**"]})')" gen ""
# In a variable: bash 3.2 expands braces inside "$(...)" of an argument.
BRACES="$(hooks error 'map_values(. + {severity: "error", exclude: ["{py,bl,js,go,gc,other}/{gen,out}/**"]})')"
matrix "excludes with braces" "$BRACES" gen ""

# The findings are committed; then only the configs change.
config_change() {
    matrix_project "$1" "$2" "$3"
    (
        cd "$P" || exit 1
        git commit -q -m "chore: findings" --no-verify
        echo 'line-length = 80' >>py/pyproject.toml
        echo 'line-length = 80' >>bl/pyproject.toml
        echo '[1]' >js/eslint.config.js
        printf '\ngo 1.21\n' >>go/go.mod
        echo 'x = 1' >gc/.golangci.toml
        echo '{}' >.prettierrc.json
        echo '{}' >.markdownlint.json
        echo 'external-sources=true' >.shellcheckrc
        jq '.hooks.yaml.include = ["**/*.yml"]' .cpf/policy.json >p && mv p .cpf/policy.json
        git add -A
    )
}
for sev in error warning; do
    CONF="$(hooks error "map_values(.severity = \"$sev\")")"
    config_change "config-$sev" "$CONF" bad
    WANT="$(expected "$CONF")"
    if [[ "$sev" == error ]]; then N=2; else N=0; fi
    expect "only configs change, $sev" "$N $N $N" "$(PATH="$MBIN:$PATH" verdicts "$P")"
    for b in agent git ci; do
        if [[ "$(tool_verdicts "$WORKDIR/$b.log")" == "$WANT" ]]; then
            pass "only configs change, $sev: $b: every tool has the expected verdict"
        else
            fail "only configs change, $sev: $b: verdicts differ (< expected, > found)"
            diff <(echo "$WANT") <(tool_verdicts "$WORKDIR/$b.log") | sed 's/^/    /'
        fi
    done
done

echo ""
echo "=== the runtime never references the plugin tree ==="
if ! grep -rnE 'claude-plugin|CLAUDE_PLUGIN_ROOT' "$RUNTIME_SRC" >/dev/null; then
    pass "runtime contains no plugin paths"
else
    fail "runtime references the plugin tree: $(grep -rnE 'claude-plugin|CLAUDE_PLUGIN_ROOT' "$RUNTIME_SRC" | head -3)"
fi

echo ""
echo "$PASSED of $TOTAL tests passed"
if [[ "$FAILED" -eq 0 ]]; then
    exit 0
else
    exit 1
fi
