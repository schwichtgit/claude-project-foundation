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
cp "$CPF"/scaffold/common/.prettierrc.json "$W/.prettierrc.json"

# A command with quotes, a backslash, a pipe and && must survive as is.
CMD='npm test && grep -E "a\.b|c" out.txt'
for v in none task custom; do
    fresh
    args=("$W/policy.json" "$v")
    [[ "$v" == custom ]] && args+=("$CMD")
    ok "$v: helper exits 0" "$(rc_of bash "$SET" "${args[@]}")"
    ok "$v: value set" "$(rc_of test "$(get orchestrator)" = "$v")"
    ok "$v: file stays prettier-clean" "$(rc_of "$PRETTIER" --config "$W/.prettierrc.json" --check "$W/policy.json")"
    want="-"
    [[ "$v" == custom ]] && want="$CMD"
    ok "$v: custom_command is right" "$(rc_of test "$(get custom_command)" = "$want")"
done
bash "$SET" "$W/policy.json" none
ok "custom -> none drops the command" "$(rc_of test "$(get custom_command)" = "-")"
ok "back to none equals a fresh none" "$(fresh2="$W/f.json"; cp "$CPF/scaffold/common/.cpf/policy.json" "$fresh2"; bash "$SET" "$fresh2" none; rc_of cmp "$fresh2" "$W/policy.json")"
printf '{"hooks":{"prettier":{"severity":"error"}}}\n' >"$W/policy.json"
bash "$SET" "$W/policy.json" task 2>/dev/null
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
echo "Passed: $PASSED  Failed: $FAILED"
[[ "$FAILED" -eq 0 ]]
