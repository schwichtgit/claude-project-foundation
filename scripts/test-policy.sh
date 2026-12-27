#!/bin/bash
set -euo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# INFRA-017 + INFRA-024: cpf-policy.sh loader and validator tests.
# Exercises cpf_policy_get, cpf_policy_list, and cpf_validate_policy
# against fixture policy files in a single mktemp_d workdir.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# CPF_TEST_PLUGIN=<dir>: another copy of .claude-plugin (to see a test fail
# on an older loader).
PLUGIN="${CPF_TEST_PLUGIN:-$REPO_ROOT/.claude-plugin}"
LIB="$PLUGIN/lib/cpf-policy.sh"
BUNDLED_POLICY="$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/policy.json"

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

WORKDIR="$(mktemp -d 2>/dev/null || mktemp -d -t 'cpf-policy')"

# shellcheck source=../.claude-plugin/lib/cpf-policy.sh
# shellcheck disable=SC1091
source "$LIB"

write_policy() {
    local name="$1" body="$2"
    local path="$WORKDIR/$name.json"
    printf '%s' "$body" >"$path"
    printf '%s\n' "$path"
}

# --- 1: bundled default policy validates ---
echo "=== bundled policy validates ==="

if cpf_validate_policy "$BUNDLED_POLICY" >/dev/null 2>&1; then
    pass "bundled default policy passes validation"
else
    fail "bundled default policy failed validation"
    cpf_validate_policy "$BUNDLED_POLICY" || true
fi

# --- 2: missing required fields ---
# INFRA-019 made orchestrator optional (defaults to "none" at the
# dispatcher) so the format-changed and post-edit hook stanzas, which are
# inline rather than orchestrator-dispatched, can omit it. severity is
# still required.
echo ""
echo "=== required fields enforced ==="

NO_ORCH="$(write_policy no-orch '{
  "hooks": { "verify-quality": { "severity": "error" } }
}')"
if cpf_validate_policy "$NO_ORCH" >/dev/null 2>&1; then
    pass "missing orchestrator accepted (defaults to none)"
else
    fail "missing orchestrator should now be accepted"
fi

NO_SEV="$(write_policy no-sev '{
  "hooks": { "verify-quality": { "orchestrator": "none" } }
}')"
ERR_OUT="$(cpf_validate_policy "$NO_SEV" 2>&1 || true)"
if grep -q 'missing required field "severity"' <<<"$ERR_OUT"; then
    pass "missing severity detected"
else
    fail "missing severity not detected: $ERR_OUT"
fi

# --- 3: bogus enum values rejected ---
echo ""
echo "=== enum validation ==="

BOGUS_ORCH="$(write_policy bogus-orch '{
  "hooks": { "verify-quality": { "orchestrator": "bogus", "severity": "error" } }
}')"
ERR_OUT="$(cpf_validate_policy "$BOGUS_ORCH" 2>&1 || true)"
if grep -q 'verify-quality: invalid orchestrator "bogus"' <<<"$ERR_OUT"; then
    pass "bogus orchestrator rejected with hook name + value"
else
    fail "bogus orchestrator not rejected: $ERR_OUT"
fi

BOGUS_SEV="$(write_policy bogus-sev '{
  "hooks": { "verify-quality": { "orchestrator": "none", "severity": "loud" } }
}')"
ERR_OUT="$(cpf_validate_policy "$BOGUS_SEV" 2>&1 || true)"
if grep -q 'invalid severity "loud"' <<<"$ERR_OUT"; then
    pass "bogus severity rejected"
else
    fail "bogus severity not rejected: $ERR_OUT"
fi

# on_missing_runner is ["fail","warn","skip"], default fail
BOGUS_RUN="$(write_policy bogus-runner '{
  "hooks": {
    "verify-quality": {
      "orchestrator": "none",
      "severity": "error",
      "on_missing_runner": "bogus"
    }
  }
}')"
ERR_OUT="$(cpf_validate_policy "$BOGUS_RUN" 2>&1 || true)"
if grep -q 'verify-quality: invalid on_missing_runner "bogus"' <<<"$ERR_OUT"; then
    pass "INFRA-025: bogus on_missing_runner rejected with hook name + value"
else
    fail "INFRA-025: bogus on_missing_runner not rejected: $ERR_OUT"
fi

# "fail" is the default: a configured tool that cannot be found blocks.
FAIL_RUN="$(write_policy fail-runner '{
  "hooks": {
    "verify-quality": {
      "orchestrator": "none",
      "severity": "error",
      "on_missing_runner": "fail"
    }
  }
}')"
if cpf_validate_policy "$FAIL_RUN" >/dev/null 2>&1; then
    pass "on_missing_runner=\"fail\" accepted"
else
    fail "on_missing_runner=\"fail\" rejected"
    cpf_validate_policy "$FAIL_RUN" || true
fi

WARN_RUN="$(write_policy warn-runner '{
  "hooks": {
    "verify-quality": {
      "orchestrator": "none",
      "severity": "error",
      "on_missing_runner": "warn"
    }
  }
}')"
if cpf_validate_policy "$WARN_RUN" >/dev/null 2>&1; then
    pass "INFRA-025: on_missing_runner=\"warn\" accepted"
else
    fail "INFRA-025: on_missing_runner=\"warn\" rejected"
    cpf_validate_policy "$WARN_RUN" || true
fi

SKIP_RUN="$(write_policy skip-runner '{
  "hooks": {
    "verify-quality": {
      "orchestrator": "none",
      "severity": "error",
      "on_missing_runner": "skip"
    }
  }
}')"
if cpf_validate_policy "$SKIP_RUN" >/dev/null 2>&1; then
    pass "INFRA-025: on_missing_runner=\"skip\" accepted"
else
    fail "INFRA-025: on_missing_runner=\"skip\" rejected"
    cpf_validate_policy "$SKIP_RUN" || true
fi

MISSING_RUN="$(write_policy missing-runner '{
  "hooks": {
    "verify-quality": {
      "orchestrator": "none",
      "severity": "error"
    }
  }
}')"
if cpf_validate_policy "$MISSING_RUN" >/dev/null 2>&1; then
    pass "INFRA-025: missing on_missing_runner accepted (default applies)"
else
    fail "INFRA-025: missing on_missing_runner should be accepted"
    cpf_validate_policy "$MISSING_RUN" || true
fi

# INFRA-026: on_missing_tests enum is ["warn","skip"], default skip.
BOGUS_TESTS="$(write_policy bogus-tests '{
  "hooks": {
    "verify-quality": {
      "orchestrator": "none",
      "severity": "error",
      "on_missing_tests": "bogus"
    }
  }
}')"
ERR_OUT="$(cpf_validate_policy "$BOGUS_TESTS" 2>&1 || true)"
if grep -q 'verify-quality: invalid on_missing_tests "bogus"' <<<"$ERR_OUT"; then
    pass "INFRA-026: bogus on_missing_tests rejected with hook name + value"
else
    fail "INFRA-026: bogus on_missing_tests not rejected: $ERR_OUT"
fi

WARN_TESTS="$(write_policy warn-tests '{
  "hooks": {
    "verify-quality": {
      "orchestrator": "none",
      "severity": "error",
      "on_missing_tests": "warn"
    }
  }
}')"
if cpf_validate_policy "$WARN_TESTS" >/dev/null 2>&1; then
    pass "INFRA-026: on_missing_tests=\"warn\" accepted"
else
    fail "INFRA-026: on_missing_tests=\"warn\" rejected"
    cpf_validate_policy "$WARN_TESTS" || true
fi

SKIP_TESTS="$(write_policy skip-tests '{
  "hooks": {
    "verify-quality": {
      "orchestrator": "none",
      "severity": "error",
      "on_missing_tests": "skip"
    }
  }
}')"
if cpf_validate_policy "$SKIP_TESTS" >/dev/null 2>&1; then
    pass "INFRA-026: on_missing_tests=\"skip\" accepted"
else
    fail "INFRA-026: on_missing_tests=\"skip\" rejected"
    cpf_validate_policy "$SKIP_TESTS" || true
fi

MISSING_TESTS="$(write_policy missing-tests '{
  "hooks": {
    "verify-quality": {
      "orchestrator": "none",
      "severity": "error"
    }
  }
}')"
if cpf_validate_policy "$MISSING_TESTS" >/dev/null 2>&1; then
    pass "INFRA-026: missing on_missing_tests accepted (default applies)"
else
    fail "INFRA-026: missing on_missing_tests should be accepted"
    cpf_validate_policy "$MISSING_TESTS" || true
fi

# --- 4: INFRA-024 custom requires custom_command ---
echo ""
echo "=== INFRA-024: custom orchestrator requires custom_command ==="

CUSTOM_OK="$(write_policy custom-ok '{
  "hooks": {
    "verify-quality": {
      "orchestrator": "custom",
      "severity": "error",
      "custom_command": "my-checker --fast"
    }
  }
}')"
if cpf_validate_policy "$CUSTOM_OK" >/dev/null 2>&1; then
    pass "custom + custom_command accepted"
else
    fail "custom + custom_command rejected"
    cpf_validate_policy "$CUSTOM_OK" || true
fi

CUSTOM_NO_CMD="$(write_policy custom-no-cmd '{
  "hooks": {
    "verify-quality": {
      "orchestrator": "custom",
      "severity": "error"
    }
  }
}')"
ERR_OUT="$(cpf_validate_policy "$CUSTOM_NO_CMD" 2>&1 || true)"
if grep -q 'verify-quality: orchestrator "custom" requires non-empty "custom_command"' <<<"$ERR_OUT"; then
    pass "custom without custom_command rejected with hook name"
else
    fail "custom without custom_command not rejected: $ERR_OUT"
fi

CUSTOM_EMPTY="$(write_policy custom-empty '{
  "hooks": {
    "verify-quality": {
      "orchestrator": "custom",
      "severity": "error",
      "custom_command": ""
    }
  }
}')"
ERR_OUT="$(cpf_validate_policy "$CUSTOM_EMPTY" 2>&1 || true)"
if grep -q 'verify-quality: orchestrator "custom" requires non-empty "custom_command"' <<<"$ERR_OUT"; then
    pass "custom with empty custom_command rejected"
else
    fail "custom with empty custom_command not rejected: $ERR_OUT"
fi

# Validator should accept custom_command on a non-custom hook (forward-compat)
NONE_WITH_CMD="$(write_policy none-with-cmd '{
  "hooks": {
    "verify-quality": {
      "orchestrator": "none",
      "severity": "error",
      "custom_command": "ignored"
    }
  }
}')"
if cpf_validate_policy "$NONE_WITH_CMD" >/dev/null 2>&1; then
    pass "non-custom hook with custom_command accepted"
else
    fail "non-custom hook with custom_command rejected"
fi

# --- 5: loader getters ---
echo ""
echo "=== loader getters ==="

LOADER_FIX="$(write_policy loader '{
  "hooks": {
    "verify-quality": {
      "orchestrator": "task",
      "severity": "warning"
    },
    "prettier": {
      "include": ["**/*.md", "**/*.json"],
      "orchestrator": "none",
      "severity": "error"
    }
  }
}')"
export CPF_POLICY_FILE="$LOADER_FIX"

GOT="$(cpf_policy_get verify-quality orchestrator)"
if [[ "$GOT" == "task" ]]; then
    pass "cpf_policy_get scalar"
else
    fail "cpf_policy_get scalar returned: $GOT"
fi

GOT="$(cpf_policy_get verify-quality severity)"
if [[ "$GOT" == "warning" ]]; then
    pass "cpf_policy_get severity"
else
    fail "cpf_policy_get severity returned: $GOT"
fi

LIST_OUT="$(cpf_policy_list prettier include | tr '\n' ',' )"
if [[ "$LIST_OUT" == "**/*.md,**/*.json," ]]; then
    pass "cpf_policy_list array"
else
    fail "cpf_policy_list returned: $LIST_OUT"
fi

# Missing field returns empty
GOT="$(cpf_policy_get verify-quality custom_command)"
if [[ -z "$GOT" ]]; then
    pass "cpf_policy_get missing field returns empty"
else
    fail "cpf_policy_get missing field returned: $GOT"
fi

# Missing hook returns empty
GOT="$(cpf_policy_get nonexistent orchestrator)"
if [[ -z "$GOT" ]]; then
    pass "cpf_policy_get missing hook returns empty"
else
    fail "cpf_policy_get missing hook returned: $GOT"
fi

unset CPF_POLICY_FILE

# --- 6: malformed JSON ---
echo ""
echo "=== malformed JSON rejected ==="

BAD_JSON="$(write_policy bad '{ not valid json')"
ERR_OUT="$(cpf_validate_policy "$BAD_JSON" 2>&1 || true)"
if grep -q 'not valid JSON' <<<"$ERR_OUT"; then
    pass "malformed JSON rejected"
else
    fail "malformed JSON not rejected: $ERR_OUT"
fi

# Top-level non-object rejected
BAD_SHAPE="$(write_policy bad-shape '[]')"
ERR_OUT="$(cpf_validate_policy "$BAD_SHAPE" 2>&1 || true)"
if grep -q 'must be an object' <<<"$ERR_OUT"; then
    pass "non-object root rejected"
else
    fail "non-object root not rejected: $ERR_OUT"
fi

# --- 7: the validator, the schema and the runtime agree. The cases are
# generated from the schema, so a key or value added to one of them only
# fails here.
# Brace alternatives are expanded by the loader; what it cannot expand, the
# validator rejects.
echo ""
echo "=== globs: /**/ is any number of directories, also none ==="
glob_case() { # <yes|no> <path> <glob>
    local got=no
    # shellcheck disable=SC2016  # expanded by the inner shell
    ! bash -c '. "$1/lib/cpf-tools.sh"; cpf_path_matches_any "$2" "$3"' _ \
        "$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/runtime" "$2" "$3" || got=yes
    if [[ "$got" == "$1" ]]; then pass "$3 and $2: $1"; else fail "$3 and $2: $got, not $1"; fi
}
glob_case yes src/a.js 'src/**/*.js'
glob_case yes src/x/y/a.js 'src/**/*.js'
glob_case no lib/src/a.js 'src/**/*.js'
glob_case yes a/b/x/c 'a/**/b/**/c'
glob_case yes a/x/b/c 'a/**/b/**/c'
glob_case no a/c 'a/**/b/**/c'
glob_case yes src/a.js '**/src/**/*.js'
glob_case no ab 'a/**/b'
echo ""
echo "=== braces in globs ==="
braces() { # <glob as JSON string text> <expected list, comma separated, or "invalid">
    local file got
    file="$(write_policy braces "{\"hooks\": {\"prettier\": {\"severity\": \"error\", \"include\": [\"$1\"]}}}")"
    if cpf_validate_policy "$file" >/dev/null 2>&1; then
        got="$(CPF_POLICY_FILE="$file" cpf_policy_list prettier include | tr '\n' ' ')"
        got="${got% }"
    else
        got="invalid"
    fi
    if [[ "$got" == "$2" ]]; then pass "$1 => $2"; else fail "$1 => $got, expected $2"; fi
}
braces '**/*.{json,yml}' '**/*.json **/*.yml'
braces '{a,b}/{c,d}' 'a/c a/d b/c b/d'
braces 'x{,.{y,z}}' 'x x.y x x.z'
braces 'app/{id}/a.{ts,js}' 'app/{id}/a.ts app/{id}/a.js'
braces 'src/[a,b].ts' 'src/[a,b].ts'
braces '\\{a,b\\}' '\{a,b\}'
braces 'v{1..3}/*.md' invalid
braces '**/*.{json,yml' invalid
RANGE="$(write_policy range '{"hooks": {"h": {"severity": "error", "exclude": ["ok/**", "v{1..3}"]}}}')"
ERR_OUT="$(cpf_validate_policy "$RANGE" 2>&1 || true)"
if grep -q 'h: exclude: unsupported braces in "v{1..3}"' <<<"$ERR_OUT"; then
    pass "the validator names the section, the key and the glob"
else
    fail "message for unsupported braces: $ERR_OUT"
fi

echo ""
echo "=== validator, schema and runtime agree ==="

SCHEMA="$REPO_ROOT/.claude-plugin/lib/cpf-policy.schema.json"
RUNTIME="$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/runtime"
CASES="$WORKDIR/cases.ndjson"
jq -c '
    # Good and bad values of one schema property.
    def good($p):
        if $p.enum then $p.enum[] elif $p.type == "boolean" then (true, false)
        elif $p.type == "array" then ([], ["**/*.md"]) else "text" end;
    def bad($p):
        (if $p.enum then "zzz" else empty end),
        (if $p.type == "boolean" then "true" elif $p.type == "array" then ("text", [1]) else (1, null) end),
        (if ($p.minLength // 0) > 0 then "" else empty end);
    def base: {hooks: {h: {severity: "error"}}};
    def case($ok; $name; $doc): {ok: $ok, name: $name, doc: $doc};
    . as $s | $s["$defs"].hook as $hook |
    ( $hook.properties | to_entries[] | .key as $k | .value as $p
      | case(true; "hooks.*.\($k) accepts"; good($p) as $v | base | .hooks.h[$k] = $v
             | if $v == "custom" then .hooks.h.custom_command = "true" else . end),
        case(false; "hooks.*.\($k) rejects"; bad($p) as $v | base | .hooks.h[$k] = $v) ),
    ( $hook.required[] as $k | case(false; "hooks.*.\($k) is required"; base | del(.hooks.h[$k])) ),
    ( $s.properties | to_entries[] | select(.value.properties) | .key as $sec
      | case(true; "\($sec) may be empty"; base + {($sec): {}}),
        case(false; "\($sec) must be an object"; base + {($sec): "text"}),
        case(false; "\($sec) rejects an unknown key"; base + {($sec): {zzz: 1}}),
        ( .value.properties | to_entries[] | .key as $k | .value as $p
          | case(true; "\($sec).\($k) accepts"; good($p) as $v | base + {($sec): {($k): $v}}),
            case(false; "\($sec).\($k) rejects"; bad($p) as $v | base + {($sec): {($k): $v}}) ) ),
    ( $s.properties | to_entries[] | select(.value.type == "string") | .key as $k
      | case(true; "\($k) accepts"; base + {($k): "text"}),
        case(false; "\($k) rejects"; base + {($k): 1}) ),
    ( "/abs", "../up", "a/../b", "a..b" | case(false; "node.root rejects"; . as $v | base + {node: {root: $v}}) ),
    case(true; "node.root accepts"; base + {node: {root: "apps/web.v2"}}),
    case(false; "unknown top-level key"; base + {zzz: {}}),
    case(false; "unknown hook key"; base | .hooks.h.zzz = 1),
    case(false; "hook that is not an object"; {hooks: {h: "text"}}),
    case(true; "note among the hooks"; base | .hooks._comment = "text"),
    case(false; "custom without a command"; base | .hooks.h.orchestrator = "custom")
' "$SCHEMA" >"$CASES"

BAD_CASES=0
N_CASES=0
while IFS= read -r line; do
    N_CASES=$((N_CASES + 1))
    jq -c .doc <<<"$line" >"$WORKDIR/case.json"
    WANT="$(jq -r .ok <<<"$line")"
    GOT=true
    cpf_validate_policy "$WORKDIR/case.json" >/dev/null 2>&1 || GOT=false
    if [[ "$GOT" != "$WANT" ]]; then
        BAD_CASES=$((BAD_CASES + 1))
        echo "  schema says $WANT, validator says $GOT: $(jq -c '[.name, .doc]' <<<"$line")"
    fi
done <"$CASES"
if [[ "$BAD_CASES" -eq 0 && "$N_CASES" -gt 60 ]]; then
    pass "validator and schema agree on $N_CASES generated policies"
else
    fail "validator and schema differ on $BAD_CASES of $N_CASES policies"
fi

# test_failures is the owner's opt-out; the policy that uses it is valid.
OPT_OUT="$(write_policy opt-out '{"hooks": {"verify-quality": {"severity": "error", "test_failures": "warn"}}}')"
if cpf_validate_policy "$OPT_OUT" >/dev/null 2>&1; then
    pass "test_failures \"warn\" validates"
else
    fail "test_failures \"warn\" rejected"
fi
if [[ "$(jq -r '."$defs".hook.properties.on_missing_runner.default' "$SCHEMA")" == fail ]]; then
    pass "on_missing_runner defaults to fail"
else
    fail "on_missing_runner default in the schema"
fi

# Keys the shell code reads: `.pins.x`, `.node.x`, `.toolchain.x` in jq
# programs, and the field argument of cpf_policy_get / cpf_policy_list.
READ_KEYS="$({
    find "$RUNTIME" -name '*.sh' -exec grep -hoE '\.(pins|node|toolchain)\.[a-z_]+' {} + | sed 's/^\.//'
    grep -rhoE 'cpf_policy_(get|list) ("\$[a-z]+"|[a-z-]+) [a-z_]+' "$RUNTIME" "$REPO_ROOT/.claude-plugin/hooks" \
        "$REPO_ROOT/.claude-plugin/lib" | awk '{ print "hooks." $3 }'
} | grep -v 'node\.\(js\|exe\)$' | sort -u)"
SCHEMA_KEYS="$(jq -r '
    (.properties | to_entries[] | select(.value.properties) | .key as $s | .value.properties | keys[] | "\($s).\(.)"),
    (."$defs".hook.properties | keys[] | "hooks.\(.)")' "$SCHEMA" | sort -u)"
if [[ -n "$READ_KEYS" && "$READ_KEYS" == "$SCHEMA_KEYS" ]]; then
    pass "the runtime reads exactly the keys the schema has"
else
    fail "keys differ (< read, > schema): $(diff <(echo "$READ_KEYS") <(echo "$SCHEMA_KEYS") || true)"
fi

# A policy the validator cannot process is an error, not valid.
if cpf_validate_policy "$(write_policy arr '{"hooks": {"prettier": ["**/*.md"]}}')" >/dev/null 2>&1; then
    fail "a hook that is an array validates"
else
    pass "a hook that is an array is rejected"
fi

echo ""
echo "$PASSED of $TOTAL tests passed"
if [[ "$FAILED" -eq 0 ]]; then
    exit 0
else
    exit 1
fi
