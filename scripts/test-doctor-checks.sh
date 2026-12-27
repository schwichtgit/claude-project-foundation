#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# Doctor's project checks: a project Stop hook that also runs
# `task lint`/`task test` while cpf's verify-quality uses the task
# orchestrator is reported (both would run at once on every stop).

REPO_ROOT="$(cd -P "$(dirname "$0")/.." && pwd)"
DOCTOR="$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/scripts/doctor.sh"
REGISTRY="$REPO_ROOT/.claude-plugin/scaffold/common/.specify/doctor-registry.json"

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

# host <name> <orchestrator> <hook script body>
host() {
    local h="$WORKDIR/$1"
    mkdir -p "$h/.cpf" "$h/.claude/hooks"
    jq -n --arg o "$2" '{hooks: {"verify-quality": {orchestrator: $o, severity: "error"}}}' \
        >"$h/.cpf/policy.json"
    printf '#!/bin/bash\n%s\n' "$3" >"$h/.claude/hooks/check.sh"
    # shellcheck disable=SC2016  # literal command, expanded by Claude Code
    jq -n '{hooks: {Stop: [{hooks: [{type: "command", command: "bash \"$CLAUDE_PROJECT_DIR\"/.claude/hooks/check.sh"}]}]}}' \
        >"$h/.claude/settings.json"
    echo "$h"
}

doctor() {
    bash "$DOCTOR" --registry "$REGISTRY" --project-dir "$1" "${@:2}" 2>&1
}

H="$(host shadow none true)"
mkdir -p "$H/.cpf/overrides/.specify"
cp "$REGISTRY" "$H/.cpf/overrides/.specify/doctor-registry.json"
if CLAUDE_PLUGIN_ROOT="$REPO_ROOT" bash "$DOCTOR" --project-dir "$H" 2>&1 | grep 'hides cpf.s own list' >/dev/null; then
    pass "a tool list in .cpf/overrides/ is mentioned"
else
    fail "a tool list in .cpf/overrides/ is not mentioned"
fi
H="$(host dup task 'cd frontend && task lint && task test')"
OUT="$(doctor "$H")"
if grep -q 'WARN: a project Stop hook also runs task lint/test' <<<"$OUT" \
    && grep -q 'orchestrator to none' <<<"$OUT"; then
    pass "project Stop hook script running task lint is reported"
else
    fail "duplicate not reported: $(grep -A3 Checks <<<"$OUT")"
fi
if [[ "$(doctor "$H" --output=json | jq -r '.checks.duplicate_task_stop_hook')" == true ]]; then
    pass "JSON output sets checks.duplicate_task_stop_hook"
else
    fail "JSON flag missing"
fi

H="$(host none-orch none 'task lint')"
if ! grep -q 'also runs task lint/test' <<<"$(doctor "$H")"; then
    pass "orchestrator none: no warning"
else
    fail "warned although cpf does not run task"
fi

H="$(host other task 'echo done; npm run tasks')"
if ! grep -q 'also runs task lint/test' <<<"$(doctor "$H")"; then
    pass "hook without task lint/test: no warning"
else
    fail "false positive on a hook that does not run task"
fi

# Files that upgrade kept, as cpf-managed-file.sh records them.
H="$(host kept none 'true')"
SHA="$(printf '%064d' 0)"
printf '%s  ci/a b.yml\n%s  .cpf/scripts/doctor.sh\n' "$SHA" "$SHA" >"$H/.cpf/kept-files.txt"
OUT="$(doctor "$H")"
if grep -q 'still on an older cpf version' <<<"$OUT" && grep -q '^ *ci/a b.yml$' <<<"$OUT" \
    && grep -q '^ *.cpf/scripts/doctor.sh$' <<<"$OUT" && grep -q '/cpf:specforge upgrade offers' <<<"$OUT"; then
    pass "kept files are listed"
else
    fail "kept files: $(grep -A6 Checks <<<"$OUT")"
fi
if [[ "$(doctor "$H" --output=json | jq -c '.checks.kept_files')" == '["ci/a b.yml",".cpf/scripts/doctor.sh"]' ]]; then
    pass "and are in the JSON output"
else
    fail "kept files in JSON"
fi
printf '%s  review:.github/CODEOWNERS\n' "$SHA" >"$H/.cpf/kept-files.txt"
if ! grep -q 'older cpf version' <<<"$(doctor "$H")"; then pass "a declined change is no kept file"; else fail "a declined change is listed as kept"; fi
rm "$H/.cpf/kept-files.txt"
if ! grep -q 'older cpf version' <<<"$(doctor "$H")"; then pass "no record, no warning"; else fail "kept files without a record"; fi

# Linters the project installs are not on PATH; pins.sh finds them.
H="$(host pins none 'true')"
cp -R "$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/runtime" "$H/.cpf/runtime"
git -C "$H" init -q
jq '.hooks += {prettier: {include: ["**/*.md"]}}' "$H/.cpf/policy.json" >"$H/p" && mv "$H/p" "$H/.cpf/policy.json"
echo '{"devDependencies": {"prettier": "3.3.3"}}' >"$H/package.json"
echo '{"lockfileVersion": 3, "packages": {"node_modules/prettier": {"version": "3.3.3"}}}' >"$H/package-lock.json"
mkdir -p "$H/node_modules/prettier" "$H/node_modules/.bin" "$WORKDIR/sys"
echo '{"version": "3.3.3"}' >"$H/node_modules/prettier/package.json"
printf '#!/bin/sh\necho 3.3.3\n' >"$H/node_modules/.bin/prettier"
chmod +x "$H/node_modules/.bin/prettier"
for d in /usr/sbin /sbin /usr/bin /bin; do ln -s "$d"/* "$WORKDIR/sys/" 2>/dev/null || true; done
rm -f "$WORKDIR"/sys/{prettier,jq,mise}
ln -s "$(_cpf_test_real_bin jq)" "$WORKDIR/sys/jq"
OUT="$(PATH="$WORKDIR/sys" doctor "$H")"
if grep -q 'PASS  prettier 3.3.3 (package-lock.json)' <<<"$OUT"; then
    pass "a linter in node_modules is not missing"
else
    fail "prettier in node_modules: $(grep prettier <<<"$OUT")"
fi
rm -r "$H/node_modules"
OUT="$(PATH="$WORKDIR/sys" doctor "$H")"
if grep -q 'WARN  prettier -- missing' <<<"$OUT"; then pass "without it, it is"; else fail "no node_modules: $OUT"; fi

# Without the plugin there is no list of tools. The rest is checked.
mkdir "$WORKDIR/fake"
bare() { # <what claude lists>: sets RC and OUT
    printf '#!/bin/sh\necho '"'%s'"'\n' "$1" >"$WORKDIR/fake/claude"
    chmod +x "$WORKDIR/fake/claude"
    RC=0
    OUT="$(unset CLAUDE_PLUGIN_ROOT && PATH="$WORKDIR/fake:$PATH" bash "$DOCTOR" --project-dir "$H" "${@:2}" 2>&1)" || RC=$?
}
H="$(host bare task 'task lint')"
bare '[]'
if [[ "$RC" -eq 1 ]] && grep -q 'WARN: tools not checked: the cpf plugin is not enabled for this project' <<<"$OUT" \
    && grep -q 'also runs task lint/test' <<<"$OUT" && grep -q '^Status: UNKNOWN' <<<"$OUT"; then
    pass "cpf not enabled: said, and the project is checked all the same"
else
    fail "cpf not enabled (rc=$RC): $OUT"
fi
bare '[]' --output=json
if jq -e '.ready == false and (.checks.tools_not_checked | test("not enabled")) and .checks.duplicate_task_stop_hook' \
    <<<"$(grep -v '^WARN: ' <<<"$OUT")" >/dev/null 2>&1; then
    pass "and in the JSON output"
else
    fail "JSON without the plugin: $OUT"
fi
bare "[{\"id\": \"cpf@x\", \"enabled\": true, \"scope\": \"user\", \"installPath\": \"$REPO_ROOT\"}]"
if grep -q '^Status: ' <<<"$OUT" && ! grep -q 'not checked' <<<"$OUT"; then
    pass "cpf enabled: its registry is found"
else
    fail "cpf enabled (rc=$RC): $OUT"
fi

echo
echo "Results: $PASSED passed, $FAILED failed"
[[ "$FAILED" -eq 0 ]]
