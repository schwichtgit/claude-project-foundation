#!/bin/bash
set -euo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# INFRA-029: upgrade migration guide tests for the alpha.12 transition.
# Exercises every testing_steps entry from the
# `upgrade-migration-guide-alpha12` feature without launching the full
# `/cpf:specforge upgrade` skill. The migration script is invoked
# directly with --project-dir overrides, and CPF_MIGRATE_ANSWER drives
# the policy-seed prompt non-interactively.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Pinned shellcheck (.tool-versions); never the OS binary.
SHELLCHECK="$REPO_ROOT/scripts/shellcheck.sh"
LIB_DIR="$REPO_ROOT/.claude-plugin/lib"
MIGRATE="$LIB_DIR/cpf-migrate-alpha12.sh"
INFER="$LIB_DIR/cpf-policy-infer.sh"
GENERATE="$LIB_DIR/cpf-generate-configs.sh"
TIERS_FILE="$REPO_ROOT/.claude-plugin/upgrade-tiers.json"
BUNDLED_POLICY="$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/policy.json"
VERIFY_HOOK="$REPO_ROOT/.claude-plugin/hooks/verify-quality.sh"
SCAFFOLD_PROMPT="$REPO_ROOT/.claude-plugin/scaffold/common/prompts/coding-prompt.md"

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

WORKDIR="$(mktemp -d 2>/dev/null || mktemp -d -t 'cpf-mig-test')"

make_fixture() {
    local name="$1"
    local dir="$WORKDIR/$name"
    mkdir -p "$dir"
    printf '%s\n' "$dir"
}

# Drive the migration script from a single helper. Captures combined
# output to a per-fixture log so individual asserts can grep it.
run_migrate() {
    local fix="$1"
    shift
    (
        cd "$fix"
        env -u CLAUDE_PROJECT_DIR \
            /bin/bash "$MIGRATE" --project-dir "$fix" "$@"
    )
}

# --- testing_step 1 + 2: libs exist and are executable ---
echo "=== libs present and executable ==="

if [[ -f "$MIGRATE" && -x "$MIGRATE" ]]; then
    pass "cpf-migrate-alpha12.sh exists and is executable"
else
    fail "cpf-migrate-alpha12.sh missing or not executable"
fi

if [[ -f "$INFER" && -x "$INFER" ]]; then
    pass "cpf-policy-infer.sh exists and is executable"
else
    fail "cpf-policy-infer.sh missing or not executable"
fi

# --- testing_step 3: migrations entry present ---
echo ""
echo "=== migrations map entry ==="

ENTRY="$(jq -r '.migrations["0.1.0-alpha.12"] // "absent"' "$TIERS_FILE")"
if [[ "$ENTRY" != "absent" ]]; then
    pass "upgrade-tiers.json has migrations[0.1.0-alpha.12]"
else
    fail "migrations[0.1.0-alpha.12] entry missing"
fi

# --- testing_step 4: prompt offers literal [defaults/infer/skip] ---
echo ""
echo "=== policy seed prompt text ==="

FIX_PROMPT="$(make_fixture prompt-text)"
PROMPT_OUT="$(CPF_MIGRATE_ANSWER=skip run_migrate "$FIX_PROMPT" 2>&1)"
if grep -qF '[defaults/infer/skip]' <<<"$PROMPT_OUT"; then
    pass "prompt contains literal [defaults/infer/skip]"
else
    fail "prompt missing [defaults/infer/skip]: $PROMPT_OUT"
fi

# --- testing_step 5: defaults answer writes bundled policy ---
echo ""
echo "=== defaults answer ==="

FIX_DEFAULTS="$(make_fixture defaults-answer)"
CPF_MIGRATE_ANSWER=defaults run_migrate "$FIX_DEFAULTS" >/dev/null 2>&1
DEFAULTS_POLICY="$FIX_DEFAULTS/.cpf/policy.json"
if [[ -f "$DEFAULTS_POLICY" ]]; then
    pass "defaults wrote .cpf/policy.json"
else
    fail "defaults did not write .cpf/policy.json"
fi
# Modulo the orchestrator swap (no Taskfile -> "none"), the rest of the
# policy must equal the bundled scaffold copy. Compare with that field
# normalized on both sides.
NORM_BUNDLED="$(jq '.hooks["verify-quality"].orchestrator = "none"' "$BUNDLED_POLICY")"
NORM_HOST="$(jq '.' "$DEFAULTS_POLICY")"
if [[ "$NORM_BUNDLED" == "$NORM_HOST" ]]; then
    pass "defaults policy byte-equal to bundled (orch normalized)"
else
    fail "defaults policy diverges from bundled scaffold"
fi

# --- testing_step 6: infer round-trips .prettierignore byte-equal ---
echo ""
echo "=== infer round-trip ==="

FIX_INFER="$(make_fixture infer-roundtrip)"
cat >"$FIX_INFER/.prettierignore" <<'EOF'
# Generated/working files
claude-project-foundation-PLAN.md
.claude/PLAN.md
.claude/mind.*

# License (formatting is legally significant)
LICENSE

# Git hooks (no extension -- Prettier cannot determine parser)
scripts/hooks/pre-commit
scripts/hooks/commit-msg
EOF
cp "$FIX_INFER/.prettierignore" "$FIX_INFER/.prettierignore.orig"
# The prettier config cpf projected; without it the project would count as
# one with a style of its own.
cp "$REPO_ROOT/.claude-plugin/scaffold/common/.prettierrc.json" "$FIX_INFER/"
CPF_MIGRATE_ANSWER=infer run_migrate "$FIX_INFER" >/dev/null 2>&1

if [[ -f "$FIX_INFER/.cpf/policy.json" ]]; then
    pass "infer wrote .cpf/policy.json"
else
    fail "infer did not write .cpf/policy.json"
fi

# Regenerate via the canonical config generator and check byte-equality.
bash "$GENERATE" --project-dir "$FIX_INFER" >/dev/null 2>&1
if diff -q "$FIX_INFER/.prettierignore.orig" "$FIX_INFER/.prettierignore" \
    >/dev/null 2>&1; then
    pass "regenerated .prettierignore byte-equal to pre-upgrade copy"
else
    fail "regenerated .prettierignore diverges from pre-upgrade"
    diff -u "$FIX_INFER/.prettierignore.orig" "$FIX_INFER/.prettierignore" || true
fi

# --- testing_step 7: skip + subsequent hook emits INFRA-019 deprecation ---
echo ""
echo "=== skip: no .cpf/, so Stop checks nothing and says so ==="

FIX_SKIP="$(make_fixture skip-answer)"
CPF_MIGRATE_ANSWER=skip run_migrate "$FIX_SKIP" >/dev/null 2>&1
if [[ ! -f "$FIX_SKIP/.cpf/policy.json" ]]; then
    pass "skip did not write a policy file"
else
    fail "skip should not have written .cpf/policy.json"
fi

HOOK_OUT="$(printf '{"stop_hook_active":false}' \
    | env -u CLAUDE_PROJECT_DIR \
        CLAUDE_PROJECT_DIR="$FIX_SKIP" \
        bash "$VERIFY_HOOK" 2>&1 || true)"
if grep -qF 'has no .cpf/' <<<"$HOOK_OUT" && ! grep -qF 'Quality Gate' <<<"$HOOK_OUT"; then
    pass "verify-quality checks nothing without .cpf/, and says so"
else
    fail "verify-quality without .cpf/: $HOOK_OUT"
fi

# --- no answer without a TTY: ask, exit 4, do not mark applied ---
echo ""
echo "=== no answer: exit 4, not marked applied, recommendation ==="

FIX_NOANS="$(make_fixture no-answer)"
NOANS_RC=0
NOANS_OUT="$(cd "$FIX_NOANS" && env -u CLAUDE_PROJECT_DIR -u CPF_MIGRATE_ANSWER /bin/bash "$MIGRATE" --project-dir "$FIX_NOANS" </dev/null 2>&1)" || NOANS_RC=$?
if [[ "$NOANS_RC" -eq 4 ]] && grep -qF 'Rerun with CPF_MIGRATE_ANSWER' <<<"$NOANS_OUT"; then
    pass "no answer and no TTY: exit 4 with rerun instructions"
else
    fail "no answer: rc=$NOANS_RC out=$NOANS_OUT"
fi
if ! grep -qs . "$FIX_NOANS/.specforge-migrations-applied"; then
    pass "unanswered migration is not marked applied"
else
    fail "unanswered migration was marked applied"
fi
if grep -qF '(recommended: defaults)' <<<"$NOANS_OUT"; then
    pass "no lint configs: recommends defaults"
else
    fail "expected defaults recommendation: $NOANS_OUT"
fi
printf 'dist/\n' >"$FIX_NOANS/.prettierignore"
NOANS_OUT="$(cd "$FIX_NOANS" && env -u CLAUDE_PROJECT_DIR -u CPF_MIGRATE_ANSWER /bin/bash "$MIGRATE" --project-dir "$FIX_NOANS" </dev/null 2>&1)" || true
if grep -qF '(recommended: infer)' <<<"$NOANS_OUT"; then
    pass "existing .prettierignore: recommends infer"
else
    fail "expected infer recommendation: $NOANS_OUT"
fi
BAD_RC=0
BAD_OUT="$(CPF_MIGRATE_ANSWER=maybe run_migrate "$FIX_NOANS" </dev/null 2>&1)" || BAD_RC=$?
if [[ "$BAD_RC" -eq 4 ]] && grep -qF "unrecognized answer 'maybe'" <<<"$BAD_OUT" \
    && ! grep -qs . "$FIX_NOANS/.specforge-migrations-applied"; then
    pass "unrecognized answer: exit 4, not marked applied"
else
    fail "unrecognized answer: rc=$BAD_RC out=$BAD_OUT"
fi

# --- testing_step 8: idempotence (no re-prompt on second run) ---
echo ""
echo "=== idempotence ==="

FIX_IDEM="$(make_fixture idempotence)"
CPF_MIGRATE_ANSWER=skip run_migrate "$FIX_IDEM" >/dev/null 2>&1
SECOND_OUT="$(CPF_MIGRATE_ANSWER=defaults run_migrate "$FIX_IDEM" 2>&1)"
if [[ -z "$SECOND_OUT" ]]; then
    pass "second run produces no output (idempotent)"
else
    fail "second run produced output: $SECOND_OUT"
fi
if [[ ! -f "$FIX_IDEM/.cpf/policy.json" ]]; then
    pass "second run did not write a policy (already-applied blocks prompt)"
else
    fail "second run wrote a policy despite already-applied marker"
fi

# --- testing_step 9: --rerun-migration redisplays without mutation ---
echo ""
echo "=== rerun-migration leaves accepted files untouched ==="

FIX_RERUN="$(make_fixture rerun)"
CPF_MIGRATE_ANSWER=defaults run_migrate "$FIX_RERUN" >/dev/null 2>&1
BEFORE="$(git hash-object "$FIX_RERUN/.cpf/policy.json")"
RERUN_OUT="$(run_migrate "$FIX_RERUN" --rerun-migration 0.1.0-alpha.12 2>&1)"
AFTER="$(git hash-object "$FIX_RERUN/.cpf/policy.json")"
if [[ "$BEFORE" == "$AFTER" ]]; then
    pass "rerun-migration left .cpf/policy.json unchanged"
else
    fail "rerun-migration mutated .cpf/policy.json"
fi
if grep -qF 're-running guide' <<<"$RERUN_OUT"; then
    pass "rerun-migration emits re-display message"
else
    fail "rerun-migration missing re-display message: $RERUN_OUT"
fi

# --- testing_step 10: reorg notice enumerates each path exactly once ---
echo ""
echo "=== reorg notice enumeration ==="

FIX_REORG="$(make_fixture reorg-enumeration)"
REORG_OUT="$(CPF_MIGRATE_ANSWER=skip run_migrate "$FIX_REORG" 2>&1)"
# The reorg notice block is bracketed by "Scaffold reorg" and
# "Jenkinsfile review-tier change". Capture only that block so child
# entries from a customized dir do not skew counts.
REORG_BLOCK="$(echo "$REORG_OUT" | awk '
    /^Scaffold reorg/ { in_block = 1; next }
    /^Jenkinsfile review-tier/ { in_block = 0 }
    in_block { print }
')"
for path in 'prompts/' '.specify/templates/' '.specify/WORKFLOW.md' \
    'ci/principles/'; do
    n="$(echo "$REORG_BLOCK" | grep -cE "^  ${path//./\\.}( |$)" || true)"
    if [[ "$n" -eq 1 ]]; then
        pass "reorg notice lists $path exactly once"
    else
        fail "reorg notice lists $path $n time(s) (expected 1)"
    fi
done

# --- testing_step 11: customized prompts/coding-prompt.md ---
echo ""
echo "=== customized child file lists override target ==="

FIX_CUSTOM="$(make_fixture customized-prompt)"
mkdir -p "$FIX_CUSTOM/prompts"
# Take the bundled scaffold and add a HOST-ONLY trailing line so the
# byte-comparison detects customization without depending on a moving
# scaffold copy.
cat "$SCAFFOLD_PROMPT" >"$FIX_CUSTOM/prompts/coding-prompt.md"
printf '\n# host-local override line\n' \
    >>"$FIX_CUSTOM/prompts/coding-prompt.md"

CUSTOM_OUT="$(CPF_MIGRATE_ANSWER=skip run_migrate "$FIX_CUSTOM" 2>&1)"
if grep -qF '.cpf/overrides/prompts/coding-prompt.md' <<<"$CUSTOM_OUT"; then
    pass "customized prompts/coding-prompt.md surfaces full override target"
else
    fail "missing .cpf/overrides/prompts/coding-prompt.md target line"
    echo "$CUSTOM_OUT"
fi

# --- testing_step 12: cpf source repo suppression ---
echo ""
echo "=== cpf source repo suppression ==="

FIX_CPF="$(make_fixture cpf-source-repo)"
mkdir -p "$FIX_CPF/.claude-plugin"
echo '{"name":"cpf"}' >"$FIX_CPF/.claude-plugin/plugin.json"
CPF_OUT="$(CPF_MIGRATE_ANSWER=defaults run_migrate "$FIX_CPF" 2>&1)"
if grep -qF 'plugin source repo detected' <<<"$CPF_OUT"; then
    pass "cpf source repo suppresses migration guide"
else
    fail "cpf source repo did not suppress guide: $CPF_OUT"
fi
if [[ ! -f "$FIX_CPF/.cpf/policy.json" \
    && ! -f "$FIX_CPF/.specforge-migrations-applied" ]]; then
    pass "suppression left the host filesystem untouched"
else
    fail "suppression mutated the host filesystem"
fi

# --- testing_step 13: shellcheck both libs ---
echo ""
echo "=== shellcheck both libs ==="

if "$SHELLCHECK" "$MIGRATE" "$INFER" >/dev/null 2>&1; then
    pass "shellcheck clean on both libs"
else
    fail "shellcheck reported issues:"
    "$SHELLCHECK" "$MIGRATE" "$INFER" || true
fi

# --- bonus: --rerun-migration on never-applied version still works ---
echo ""
echo "=== rerun on never-applied version ==="

FIX_RERUN2="$(make_fixture rerun-fresh)"
RERUN2_OUT="$(run_migrate "$FIX_RERUN2" \
    --rerun-migration 0.1.0-alpha.12 2>&1)"
if grep -qF 're-running guide' <<<"$RERUN2_OUT"; then
    pass "rerun-migration on fresh fixture emits re-display message"
else
    fail "rerun-migration on fresh fixture: $RERUN2_OUT"
fi

# --- infer reads hand-written markdownlint ignores (quoted, plain, flow) ---
echo ""
echo "=== infer parses hand-written markdownlint ignores ==="
FIX_MD="$(make_fixture infer-md-quoting)"
cat >"$FIX_MD/.markdownlint-cli2.yaml" <<'YAML'
config:
  MD013:
    line_length: 120
ignores:
  - 'single/**'
  - "double/**"
- plain/** # trailing comment
  # a comment inside the list
YAML
CPF_MIGRATE_ANSWER=infer run_migrate "$FIX_MD" >/dev/null 2>&1
GOT="$(jq -c '.hooks.markdownlint.exclude' "$FIX_MD/.cpf/policy.json" 2>/dev/null || echo MISSING)"
if [[ "$GOT" == '["single/**","double/**","plain/**"]' ]]; then
    pass "infer keeps single-quoted, double-quoted, and plain ignores"
else
    fail "infer markdownlint.exclude = $GOT"
fi
bash "$GENERATE" --project-dir "$FIX_MD" >/dev/null 2>&1
if grep -q 'line_length: 120' "$FIX_MD/.markdownlint-cli2.yaml"; then
    pass "regenerating after infer keeps the host markdownlint rules"
else
    fail "host markdownlint rules lost after regeneration"
fi
FIX_FLOW="$(make_fixture infer-md-flow)"
printf '%s\n' "ignores: [\"a/**\", 'b/**', c/**]" >"$FIX_FLOW/.markdownlint-cli2.yaml"
CPF_MIGRATE_ANSWER=infer run_migrate "$FIX_FLOW" >/dev/null 2>&1
GOT="$(jq -c '.hooks.markdownlint.exclude' "$FIX_FLOW/.cpf/policy.json" 2>/dev/null || echo MISSING)"
if [[ "$GOT" == '["a/**","b/**","c/**"]' ]]; then
    pass "infer parses flow-form ignores"
else
    fail "infer flow-form markdownlint.exclude = $GOT"
fi

# --- reorg notice: an untouched copy from an older release is not
# "customized" even when the plugin's current version is newer ---
echo ""
echo "=== reorg notice recognizes released versions ==="
if git -C "$REPO_ROOT" rev-parse -q --verify refs/tags/v0.1.0-alpha.10 >/dev/null; then
    FIX_RE="$(make_fixture reorg-released)"
    mkdir -p "$FIX_RE/.specify" "$FIX_RE/prompts"
    git -C "$REPO_ROOT" show v0.1.0-alpha.10:.claude-plugin/scaffold/common/.specify/WORKFLOW.md \
        >"$FIX_RE/.specify/WORKFLOW.md"
    git -C "$REPO_ROOT" show v0.1.0-alpha.10:.claude-plugin/scaffold/common/prompts/coding-prompt.md \
        >"$FIX_RE/prompts/coding-prompt.md"
    printf '# local tweak\n' >>"$FIX_RE/prompts/coding-prompt.md"
    CPF_MIGRATE_ANSWER=skip run_migrate "$FIX_RE" >"$FIX_RE/out.log" 2>&1
    if grep -q '\.specify/WORKFLOW.md (default; no override needed)' "$FIX_RE/out.log"; then
        pass "untouched alpha.10 WORKFLOW.md is reported as default"
    else
        fail "untouched alpha.10 WORKFLOW.md reported as customized"
    fi
    if grep -q 'prompts/coding-prompt.md -> .cpf/overrides/prompts/coding-prompt.md' "$FIX_RE/out.log"; then
        pass "an edited alpha.10 prompt is still reported as customized"
    else
        fail "edited prompt not reported as customized"
    fi
else
    echo "SKIP: tag v0.1.0-alpha.10 not available (git fetch --tags)"
fi

# --- the files the migration writes ---
echo ""
echo "=== the migrated project passes its own gate ==="
HAVE_NODE=1
[[ -x "$REPO_ROOT/node_modules/.bin/prettier" ]] || HAVE_NODE=0
[[ "$HAVE_NODE" -eq 1 || -z "${CI:-}" ]] || cpf_test_skip "node_modules missing; run npm ci"
mode_of() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }
for answer in defaults infer; do
    for tf in none task; do
        FIX_W="$(make_fixture "written-$answer-$tf")"
        cp "$REPO_ROOT/.claude-plugin/scaffold/common/.prettierrc.json" "$FIX_W/"
        # Lists of the length prettier keeps on one line, and one entry over.
        printf 'a/\nb.json\n' >"$FIX_W/.prettierignore"
        printf 'ignores:\n  - "%s"\n  - b\n' "$(printf 'x%.0s' {1..70})" >"$FIX_W/.markdownlint-cli2.yaml"
        [[ "$tf" == none ]] || printf 'tasks:\n  lint:\n    cmds: [x]\n  test:\n    cmds: [x]\n' >"$FIX_W/Taskfile.yml"
        rc=0
        (umask 022 && CPF_MIGRATE_ANSWER="$answer" run_migrate "$FIX_W") >"$FIX_W/out.log" 2>&1 || rc=$?
        label="$answer, orchestrator $tf"
        if [[ "$rc" -eq 0 ]] && grep -qxF 0.1.0-alpha.12 "$FIX_W/.specforge-migrations-applied"; then
            pass "$label: exit 0, recorded"
        else
            fail "$label: rc $rc: $(tail -n 2 "$FIX_W/out.log")"
        fi
        got="$(jq -r '.hooks["verify-quality"].orchestrator' "$FIX_W/.cpf/policy.json")"
        if [[ "$got" == "$tf" ]]; then pass "$label: set"; else fail "$label: got $got"; fi
        if [[ "$(mode_of "$FIX_W/.cpf/policy.json")" == 644 ]]; then
            pass "$label: policy.json has the mode of a new file"
        else
            fail "$label: policy.json has mode $(mode_of "$FIX_W/.cpf/policy.json")"
        fi
        run_migrate "$FIX_W" --rerun-migration 0.1.0-alpha.12 >/dev/null 2>&1
        if [[ "$(mode_of "$FIX_W/.specforge-migrations-applied")" == 6[0-7][04] \
            && "$(mode_of "$FIX_W/.specforge-migrations-applied")" != 600 ]]; then
            pass "$label: a rerun keeps the mode of .specforge-migrations-applied"
        else
            fail "$label: .specforge-migrations-applied has mode $(mode_of "$FIX_W/.specforge-migrations-applied")"
        fi
        [[ "$HAVE_NODE" -eq 1 ]] || continue
        if "$REPO_ROOT/node_modules/.bin/prettier" --config "$FIX_W/.prettierrc.json" \
            --check "$FIX_W/.cpf/policy.json" >/dev/null 2>&1; then
            pass "$label: policy.json is prettier-clean"
        else
            fail "$label: policy.json fails the project's prettier gate"
        fi
    done
done

echo ""
echo "=== skip: no policy, and the rest of the upgrade completes ==="
# SKILL.md upgrade steps 9 to 20 for a project that wants no policy, twice.
FIX_S="$(make_fixture skip-all)"
git init -q -b main "$FIX_S"
printf 'dist/\n' >"$FIX_S/.prettierignore"
printf '0.1.0-alpha.11\n' >"$FIX_S/.specforge-version"
CPFD="$REPO_ROOT/.claude-plugin"
for run in first second; do
    bad=""
    step() { # <label> <command...>
        local label="$1" rc=0
        shift
        (cd "$FIX_S" && env -u CLAUDE_PROJECT_DIR -u CPF_POLICY_FILE "$@") >"$WORKDIR/step.log" 2>&1 </dev/null || rc=$?
        [[ "$rc" -eq 0 ]] || bad+=" $label(rc $rc: $(tail -n 1 "$WORKDIR/step.log"))"
    }
    CPF_MIGRATE_ANSWER=skip run_migrate "$FIX_S" >/dev/null 2>&1 || bad+=" migrate"
    while IFS= read -r path; do
        [[ -f "$CPFD/scaffold/common/$path" ]] || continue
        step "9 $path" /bin/bash "$CPFD/lib/cpf-managed-file.sh" apply "$FIX_S" "$path" "$CPFD/scaffold/common/$path"
    done < <(jq -r '.tiers.overwrite[]' "$CPFD/upgrade-tiers.json")
    step "12 policy" /bin/bash "$CPFD/lib/cpf-policy-infer.sh" "$FIX_S" "$FIX_S/.cpf/policy.json" --upgrade
    step "12 missing tools" /bin/bash "$CPFD/lib/cpf-missing-runner.sh" "$FIX_S"
    step "13 diff" /bin/bash "$CPFD/lib/cpf-generate-configs.sh" --project-dir "$FIX_S" --diff
    step "13 write" /bin/bash "$CPFD/lib/cpf-generate-configs.sh" --project-dir "$FIX_S"
    grep -q 'as the project chose' "$WORKDIR/step.log" || bad+=" 13 says nothing"
    step "13 coverage" /bin/bash "$CPFD/lib/cpf-coverage-report.sh" "$FIX_S"
    step "17 hooks" /bin/bash .cpf/scripts/install-hooks.sh
    step "19 kept" /bin/bash "$CPFD/lib/cpf-managed-file.sh" kept "$FIX_S" "$CPFD/scaffold"
    step "20 pins" /bin/bash .cpf/runtime/pins.sh report
    if [[ -z "$bad" ]]; then pass "skip, $run upgrade: every step ends with 0"; else fail "skip, $run upgrade:$bad"; fi
    if [[ ! -e "$FIX_S/.cpf/policy.json" && ! -e "$FIX_S/.markdownlint-cli2.yaml" && "$(cat "$FIX_S/.prettierignore")" == "dist/" \
        && -x "$FIX_S/.git/hooks/pre-commit" ]]; then
        pass "skip, $run upgrade: no policy, own lint config as it was, hooks installed"
    else
        fail "skip, $run upgrade: $(find "$FIX_S" -maxdepth 2 -name '*.json' -o -maxdepth 2 -name '*.yaml')"
    fi
done
# init is the way back: it does not know the flag.
if (cd "$FIX_S" && /bin/bash "$CPFD/lib/cpf-policy-infer.sh" "$FIX_S" "$FIX_S/.cpf/policy.json") >/dev/null 2>&1 \
    && [[ -f "$FIX_S/.cpf/policy.json" ]]; then
    pass "init still creates one"
else
    fail "init creates none after a skip"
fi
FIX_N="$(make_fixture never-asked)"
if /bin/bash "$CPFD/lib/cpf-policy-infer.sh" "$FIX_N" "$FIX_N/.cpf/policy.json" --upgrade >/dev/null 2>&1 \
    && [[ -f "$FIX_N/.cpf/policy.json" ]]; then
    pass "a project that never answered gets one from upgrade"
else
    fail "a project that never answered gets none"
fi
rc=0
/bin/bash "$CPFD/lib/cpf-generate-configs.sh" --project-dir "$(make_fixture no-policy)" >/dev/null 2>&1 || rc=$?
if [[ "$rc" -eq 3 ]]; then pass "a policy that is missing for no reason is still an error"; else fail "missing policy: rc $rc"; fi

echo ""
echo "=== the plugin root variable, and a missing project directory ==="
FIX_ROOT="$(make_fixture plugin-root)"
for root in "$REPO_ROOT" "$REPO_ROOT/.claude-plugin" "$WORKDIR/none"; do
    rm -f "$FIX_ROOT/.specforge-migrations-applied"
    rc=0
    CLAUDE_PLUGIN_ROOT="$root" CPF_MIGRATE_ANSWER=skip run_migrate "$FIX_ROOT" >/dev/null 2>&1 || rc=$?
    if [[ "$rc" -eq 0 ]]; then
        pass "CLAUDE_PLUGIN_ROOT=${root#"$REPO_ROOT"} does not matter"
    else
        fail "CLAUDE_PLUGIN_ROOT=$root: rc $rc"
    fi
done
FIX_CWD="$(make_fixture cwd-project)"
for d in "" "$WORKDIR/none"; do
    rc=0
    (cd "$FIX_CWD" && CPF_MIGRATE_ANSWER=defaults /bin/bash "$MIGRATE" --project-dir "$d") >/dev/null 2>&1 || rc=$?
    if [[ "$rc" -eq 2 && -z "$(ls -A "$FIX_CWD")" ]]; then
        pass "--project-dir '${d#"$WORKDIR"/}': exit 2, the current directory is not used instead"
    else
        fail "--project-dir '$d': rc $rc, $(ls -A "$FIX_CWD")"
    fi
done

echo ""
echo "$PASSED of $TOTAL tests passed"
if [[ "$FAILED" -eq 0 ]]; then
    exit 0
else
    exit 1
fi
