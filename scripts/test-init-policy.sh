#!/bin/bash
set -euo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# cpf-set-orchestrator.sh keeps policy.json in the layout prettier wants,
# and a project set up after a migration's version is not shown its guide.

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CPF="$REPO_ROOT/.claude-plugin"
SET="$CPF/lib/cpf-set-orchestrator.sh"
MIGRATE="$CPF/lib/cpf-migrate-alpha12.sh"
PRETTIER="$REPO_ROOT/node_modules/.bin/prettier"
# The helpers run with the system bash: 3.2 on macOS.
bash() { /bin/bash "$@"; }
INFER="$CPF/lib/cpf-policy-infer.sh"
GEN="$CPF/lib/cpf-generate-configs.sh"
PCONF="$CPF/lib/cpf-prettier-config.sh"
PASSED=0
FAILED=0
ok() { # <label> <rc of the check>
    if [[ "$2" -eq 0 ]]; then
        echo "PASS: $1"
        PASSED=$((PASSED + 1))
    else
        echo "FAIL: $1"
        FAILED=$((FAILED + 1))
    fi
}
rc_of() {
    local rc=0
    "$@" >/dev/null 2>&1 || rc=$?
    echo "$rc"
}

[[ -x "$PRETTIER" ]] || cpf_test_skip "node_modules missing; run npm ci"
W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT
get() { jq -r ".hooks[\"verify-quality\"].$1 // \"-\"" "$W/policy.json"; }
fresh() { cp "$CPF/scaffold/common/.cpf/policy.json" "$W/policy.json"; }
# Not above the projects: a config there would count for the plain prettier
# calls below, but not for cpf.
mkdir "$W/cfg"
cp "$CPF"/scaffold/common/.prettierrc.json "$W/cfg/.prettierrc.json"

# A command with quotes, a backslash, a pipe and && must survive as is.
CMD='npm test && grep -E "a\.b|c" out.txt'
for v in none task custom; do
    fresh
    args=("$W/policy.json" "$v")
    [[ "$v" == custom ]] && args+=("$CMD")
    ok "$v: helper exits 0" "$(rc_of bash "$SET" "${args[@]}")"
    ok "$v: value set" "$(rc_of test "$(get orchestrator)" = "$v")"
    ok "$v: file stays prettier-clean" "$(rc_of "$PRETTIER" --config "$W/cfg/.prettierrc.json" --check "$W/policy.json")"
    want="-"
    [[ "$v" == custom ]] && want="$CMD"
    ok "$v: custom_command is right" "$(rc_of test "$(get custom_command)" = "$want")"
done
bash "$SET" "$W/policy.json" none
ok "custom -> none drops the command" "$(rc_of test "$(get custom_command)" = "-")"
ok "back to none equals a fresh none" "$(fresh2="$W/f.json"; cp "$CPF/scaffold/common/.cpf/policy.json" "$fresh2"; bash "$SET" "$fresh2" none; rc_of cmp "$fresh2" "$W/policy.json")"
printf '{"hooks":{"prettier":{"severity":"error"}}}\n' >"$W/policy.json"
bash "$SET" "$W/policy.json" task 2>/dev/null
ok "a policy without the key is still prettier-clean" "$(rc_of "$PRETTIER" --config "$W/cfg/.prettierrc.json" --check "$W/policy.json")"
ok "a policy without the key still gets the value" "$(rc_of test "$(get orchestrator)/$(jq -r .hooks.prettier.severity "$W/policy.json")" = "task/error")"
ok "an unknown value is refused" "$(rc_of test "$(rc_of bash "$SET" "$W/policy.json" bogus)" -eq 2)"

host() { # <version> <with policy: 1|0>
    H="$W/host.$1.$2"
    mkdir -p "$H/.cpf"
    printf '%s\n' "$1" >"$H/.specforge-version"
    [[ "$2" -eq 0 ]] || cp "$CPF/scaffold/common/.cpf/policy.json" "$H/.cpf/policy.json"
    OUT="$(bash "$MIGRATE" --project-dir "$H" </dev/null 2>&1)" || true
}
applied() { grep -qxF 0.1.0-alpha.12 "$H/.specforge-migrations-applied" 2>/dev/null; }
for v in 0.1.0-alpha.12 0.1.0-alpha.14 0.1.0-alpha.15.rc.1; do
    host "$v" 1
    ok "set up at $v: no guide" "$(rc_of grep -q 'no migration needed' <<<"$OUT")"
    ok "set up at $v: recorded" "$(rc_of applied)"
done
host 0.1.0-alpha.10 1
ok "set up at alpha.10: the guide runs" "$(rc_of grep -q 'running guide' <<<"$OUT")"
host 0.1.0-alpha.14 0
ok "no policy: the question is still asked" "$(rc_of grep -q 'defaults/infer/skip' <<<"$OUT")"

echo ""
echo "=== init keeps what the project has decided ==="
# init <dir>: the deterministic part of SKILL.md init steps 6 to 12 for the
# GitHub scaffold. Files that exist are never overwritten.
TIERS="$CPF/upgrade-tiers.json"
init() {
    local d rel own rest=()
    [[ -f "$1/.cpf/policy.json" ]] || bash "$INFER" "$1" "$1/.cpf/policy.json" >"$1.infer" 2>&1 || return 1
    own="$(bash "$PCONF" find "$1")"
    for d in common github; do
        while IFS= read -r rel; do
            rel="${rel#./}"
            jq -e --arg p "$rel" 'any(.tiers["plugin-cache"][]; . as $c | $p | startswith($c))' "$TIERS" >/dev/null && continue
            [[ "$rel" == .prettierrc.json && "$own" != none ]] && continue
            [[ -e "$1/$rel" ]] && continue
            # The overwrite tier through the helper: it also writes the
            # baseline copies, which the project commits.
            if jq -e --arg p "$rel" '.tiers.overwrite | index($p)' "$TIERS" >/dev/null; then
                bash "$CPF/lib/cpf-managed-file.sh" apply "$1" "$rel" "$CPF/scaffold/$d/$rel" >/dev/null || return 1
                continue
            fi
            mkdir -p "$1/$(dirname "$rel")"
            cp "$CPF/scaffold/$d/$rel" "$1/$rel"
            rest+=("$rel")
        done < <(cd "$CPF/scaffold/$d" && find . -type f)
    done
    [[ -e "$1/.markdownlint-cli2.yaml" ]] || rest+=(.markdownlint-cli2.yaml)
    bash "$GEN" --project-dir "$1" >"$1.gen" 2>&1 || return 1
    if [[ "$own" != none ]]; then
        ln -s "$REPO_ROOT/node_modules" "$1/node_modules"
        bash "$PCONF" format "$1" .cpf/policy.json "${rest[@]}" >/dev/null || return 1
        rm "$1/node_modules"
    fi
}
# The project's own prettier gate, over everything init wrote.
gate() { (cd "$1" && "$PRETTIER" --check "**/*.{md,yml,yaml,json}" >"$1.gate" 2>&1); }

I="$W/vendored"
mkdir -p "$I/third_party" "$I/.cpf"
printf '# vendored, never format\nthird_party/\n\nfixtures/broken.json\n' >"$I/.prettierignore"
printf 'config:\n  MD013: false\nignores: [third_party/**] # vendored\n' >"$I/.markdownlint-cli2.yaml"
printf '*/third_party/*\n' >"$I/.cpf/shellcheck-excludes.txt"
cp "$CPF/scaffold/common/.prettierrc.json" "$I/.prettierrc.json"
cp -R "$I" "$W/vendored.before"
ok "own ignore lists: init succeeds" "$(rc_of init "$I")"
same=0
for f in .prettierignore .markdownlint-cli2.yaml .cpf/shellcheck-excludes.txt; do
    cmp -s "$I/$f" "$W/vendored.before/$f" || same=1
done
ok "own ignore lists: all three files stay as they were, comments included" "$same"
ok "own ignore lists: the policy has their entries" "$(rc_of test "$(jq -c '[.hooks[("prettier","markdownlint","shellcheck")].exclude]' "$I/.cpf/policy.json")" = \
    '[["third_party/","fixtures/broken.json"],["third_party/**"],["*/third_party/*"]]')"
ok "own ignore lists: the user is told where they came from" "$(rc_of grep -q 'prettier.exclude  *<- .prettierignore' "$I.infer")"

I="$W/md-ignore"
mkdir -p "$I"
printf 'vendor/\n/docs/old\n*.txt.md\n' >"$I/.markdownlintignore"
bash "$INFER" "$I" "$I/.cpf/policy.json" 2>/dev/null
ok "a .markdownlintignore is taken over as globs" "$(rc_of test "$(jq -c .hooks.markdownlint.exclude "$I/.cpf/policy.json")" = \
    '["**/vendor/**","docs/old","docs/old/**","**/*.txt.md"]')"
I="$W/unreadable"
mkdir -p "$I"
printf 'ignores: *shared\n' >"$I/.markdownlint-cli2.yaml"
ok "a list it cannot read stops init instead of being dropped" "$(rc_of test "$(rc_of bash "$INFER" "$I" "$I/.cpf/policy.json")" -eq 5 -a ! -e "$I/.cpf/policy.json")"
I="$W/has-policy"
mkdir -p "$I/.cpf"
echo '{"hooks":{}}' >"$I/.cpf/policy.json"
ok "an existing policy is never replaced" "$(rc_of test "$(rc_of bash "$INFER" "$I" "$I/.cpf/policy.json")" -eq 5 -a "$(cat "$I/.cpf/policy.json")" = '{"hooks":{}}')"
ok "an empty project directory is refused" "$(rc_of test "$(rc_of bash "$INFER" "" "$W/x.json")" -eq 2 -a ! -e "$W/x.json")"

echo ""
echo "=== the project's own prettier config stays in effect ==="
# style <name> <config file> <content>: a project whose style is not cpf's.
style() {
    I="$W/style-$1"
    mkdir -p "$I/$(dirname "$2")"
    printf '%s\n' "$3" >"$I/$2"
    ok "$1: init succeeds" "$(rc_of init "$I")"
    ok "$1: no .prettierrc.json next to it" "$(rc_of test ! -e "$I/.prettierrc.json" -o "$2" = .prettierrc.json)"
    ok "$1: the config is unchanged" "$(rc_of test "$(cat "$I/$2")" = "$3")"
    ok "$1: every file init wrote passes the project's prettier" "$(rc_of gate "$I")"
    rc=0
    ci_gate "$I" || rc=$?
    ok "$1: verify.sh --boundary ci passes" "$rc"
    ok "$1: cpf's own CI file is not reformatted" \
        "$(rc_of cmp "$I/.github/workflows/ci-base.yml" "$CPF/scaffold/github/.github/workflows/ci-base.yml")"
    cp "$I/.markdownlint-cli2.yaml" "$W/md.once"
    bash "$GEN" --project-dir "$I" >/dev/null 2>&1
    ok "$1: the next run of the generator keeps the project's layout" "$(rc_of cmp "$W/md.once" "$I/.markdownlint-cli2.yaml")"
}
# The same through the project's own CI entry point, with every file init
# wrote committed.
PINNED_SC="$(cpf_test_pinned_shellcheck)"
ci_gate() {
    ln -s "$REPO_ROOT/node_modules" "$1/node_modules"
    mkdir -p "$W/sc"
    ln -sf "$PINNED_SC" "$W/sc/shellcheck"
    (cd "$1" && git init -q && echo node_modules >>.git/info/exclude && git add -A \
        && env -u CLAUDE_PROJECT_DIR PATH="$W/sc:$PATH" /bin/bash .cpf/runtime/verify.sh --boundary ci) >"$1.ci" 2>&1
    local rc=$?
    rm "$1/node_modules"
    [[ "$rc" -eq 0 ]] || grep -A6 FAIL "$1.ci" | sed 's/^/    /'
    return "$rc"
}
style prettier.config.mjs prettier.config.mjs 'export default { tabWidth: 4 };'
style yaml .prettierrc.yaml 'tabWidth: 4'
style package.json package.json $'{\n  "name": "x",\n  "prettier": {\n    "printWidth": 100\n  }\n}'
style own-json .prettierrc.json '{ "printWidth": 100, "singleQuote": false }'
style defaults package.json "$(printf '{\n  "name": "x",\n  "devDependencies": {\n    "prettier": "%s"\n  }\n}' "$("$PRETTIER" --version)")"
I="$W/plain"
mkdir -p "$I"
ok "no prettier in the project: init succeeds" "$(rc_of init "$I")"
ok "no prettier in the project: the bundled config is added" "$(rc_of cmp "$I/.prettierrc.json" "$CPF/scaffold/common/.prettierrc.json")"
ok "no prettier in the project: every file init wrote passes" "$(rc_of gate "$I")"
ok "no prettier in the project: the bundled excludes" "$(rc_of test "$(jq -c .hooks.prettier.exclude "$I/.cpf/policy.json")" = "$(jq -c .hooks.prettier.exclude "$CPF/scaffold/common/.cpf/policy.json")")"
# The names come from the installed prettier, so a new one is not missed.
bad=""
n=0
while IFS= read -r f; do
    n=$((n + 1))
    mkdir -p "$W/names/$n"
    printf 'prettier: {}\n' >"$W/names/$n/$f"
    [[ "$f" == package.json ]] && echo '{"prettier": {}}' >"$W/names/$n/$f"
    [[ "$(bash "$PCONF" find "$W/names/$n")" == "own $f" ]] || bad+=" $f"
done < <(grep -ohE '"(\.prettierrc[a-z0-9.]*|prettier\.config\.[a-z]+|package\.yaml)"' "$REPO_ROOT/node_modules/prettier/index.mjs" \
    | tr -d '"' | sort -u; echo package.json)
ok "every config name prettier knows is found ($n)" "$(rc_of test -z "$bad" -a "$n" -ge 18)"
[[ -z "$bad" ]] || echo "  not found:$bad"

echo ""
echo "Passed: $PASSED  Failed: $FAILED"
[[ "$FAILED" -eq 0 ]]
