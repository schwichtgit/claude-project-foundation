#!/usr/bin/env bash
# shellcheck shell=bash
# cpf-missing-runner.sh -- upgrade's question about
# hooks.verify-quality.on_missing_runner.
#
# Up to alpha.14 cpf wrote "warn" into every new policy: a tool the checks
# need but cannot find (ruff, black, mypy, pytest, npm, go, ...) only
# warns, at Stop and in CI. New projects get "fail". Upgrade never changes
# a project's policy by itself, so it asks once.
#
# Usage:
#   cpf-missing-runner.sh <project_dir>
#
# The answer comes from CPF_MISSING_RUNNER_ANSWER={fail,warn}, else from a
# terminal on stdin. Without one the script prints which tools are missing
# in this project now, the question and the recommendation, changes and
# records nothing, and exits 4; the next upgrade asks again.
#   fail   change only that value; the file keeps its layout
#   warn   keep it
# Either answer is recorded in .specforge-migrations-applied, so a later
# upgrade does not ask again.
#
# Nothing to ask: no policy, no such key (the default is "fail"), "fail",
# and "skip", which cpf never wrote: somebody chose it.
#
# "fail" is recommended, except when the project uses Python linters that
# CI cannot install (cpf-python-tools.sh): then "warn", with the ways out.
#
# The missing tools are what the checks runtime itself says when it runs
# with a copy of the policy that has "fail". That is the plugin's copy of
# the runtime, the version being installed. It runs the project's checks
# once, tests included, as the Stop hook does.
#
# Exit codes: 0 done or nothing to ask, 2 usage error, 3 the policy cannot
# be read or written, 4 answer needed.

set -euo pipefail

CPF_MR_LIB_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=cpf-project-dir.sh
# shellcheck disable=SC1091
source "$CPF_MR_LIB_DIR/cpf-project-dir.sh"
# shellcheck source=cpf-policy-format.sh
# shellcheck disable=SC1091
source "$CPF_MR_LIB_DIR/cpf-policy-format.sh"

RUNTIME="$CPF_MR_LIB_DIR/../scaffold/common/.cpf/runtime"
KEY="hooks.verify-quality.on_missing_runner"
MARK="0.1.0-alpha.15:on_missing_runner"

if [[ $# -ne 1 ]]; then
    echo "usage: cpf-missing-runner.sh <project_dir>" >&2
    exit 2
fi
cpf_require_project_dir cpf-missing-runner.sh "$1" || exit 2
DIR="$(cd -P -- "$1" && pwd -P)"
POLICY="$DIR/.cpf/policy.json"
APPLIED="$DIR/.specforge-migrations-applied"

if [[ ! -f "$POLICY" ]]; then
    echo "$KEY: no .cpf/policy.json; nothing to ask."
    exit 0
fi
if ! VALUE="$(jq -r '.hooks["verify-quality"].on_missing_runner // "absent"' "$POLICY" 2>/dev/null)"; then
    echo "cpf-missing-runner.sh: cannot read $POLICY" >&2
    exit 3
fi
case "$VALUE" in
    warn) ;;
    absent)
        echo "$KEY: not set, which means \"fail\"; nothing to ask."
        exit 0
        ;;
    *)
        echo "$KEY: \"$VALUE\"; nothing to ask."
        exit 0
        ;;
esac
if grep -qsFx -- "$MARK" "$APPLIED"; then
    echo "$KEY: stays \"warn\", as answered before. To change it: set hooks.verify-quality.on_missing_runner to \"fail\" in .cpf/policy.json."
    exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP:?}"' EXIT
jq '.hooks["verify-quality"].on_missing_runner = "fail"' "$POLICY" >"$TMP/want.json"

# A runtime the project has kept from before alpha.15 rejects "fail".
OWN="$DIR/.cpf/runtime/lib/cpf-policy.sh"
if [[ -f "$OWN" ]] && "${BASH:-bash}" "$OWN" validate "$POLICY" >/dev/null 2>&1 \
    && ! "${BASH:-bash}" "$OWN" validate "$TMP/want.json" >/dev/null 2>&1; then
    echo "$KEY: left at \"warn\": this project's own .cpf/runtime/ does not know \"fail\" yet." \
        "Merge the new version from .cpf/pending/, then run upgrade again."
    exit 0
fi

# run_checks <boundary>: what the runtime reports as missing, one per line.
# It names this policy key in the line after each such failure.
run_checks() {
    local out="$TMP/$1.out"
    (
        unset GITHUB_ACTIONS GITLAB_CI
        cd "$DIR" && CLAUDE_PROJECT_DIR="$DIR" CPF_POLICY_FILE="$TMP/want.json" \
            "${BASH:-bash}" "$RUNTIME/verify.sh" --boundary "$1" --report "$TMP/$1.json"
    ) >"$out" 2>&1 </dev/null || true
    awk -v key="$KEY" '
        index($0, key) && last != "" { print last }
        { last = ($0 ~ /^  FAIL: /) ? substr($0, 9) : "" }
    ' "$out" >>"$TMP/missing"
    # A run that stops early (a stale toolchain, for example) has not
    # looked at everything.
    if ! grep -qx -- '--- Summary ---' "$out"; then
        grep -E 'FAIL: |^cpf: ' "$out" | sed 's/^ *//' | sed -n 1p >>"$TMP/stopped"
    fi
}

show_missing() {
    : >"$TMP/missing"
    : >"$TMP/stopped"
    run_checks ci
    # Only the built-in walk looks for test runners and type checkers.
    case "$(jq -r '.hooks["verify-quality"].orchestrator // "none"' "$POLICY")" in
        none) run_checks agent ;;
    esac
    if [[ -s "$TMP/missing" ]]; then
        echo "Missing on this machine now; each would fail instead of warn:"
        LC_ALL=C sort -u "$TMP/missing" | sed 's/^/  - /'
    elif [[ ! -s "$TMP/stopped" ]]; then
        echo "Missing on this machine now: nothing. That says nothing about CI."
    fi
    if [[ -s "$TMP/stopped" ]]; then
        echo "Not everything could be looked at, because the checks stopped early:"
        LC_ALL=C sort -u "$TMP/stopped" | sed 's/^/  /'
    fi
    if [[ "$RECOMMENDED" == warn ]]; then
        cat "$TMP/python"
    else
        echo "The CI image can lack other tools than this machine."
    fi
}

answer_needed() { # <why>
    echo "$KEY: left at \"warn\" ($1)." >&2
    echo "  Change it to \"fail\", as in new projects? [fail/warn] (recommended: $RECOMMENDED)" >&2
    echo "  Rerun with CPF_MISSING_RUNNER_ANSWER=<answer>. Until it is answered" \
        "nothing changes, and the next upgrade asks again." >&2
    exit 4
}

record() {
    grep -qsFx -- "$MARK" "$APPLIED" || printf '%s\n' "$MARK" >>"$APPLIED"
}

# Replace the one "warn" that makes the file mean the same as want.json, so
# nothing else in it moves, whatever its layout is.
set_fail() {
    local want n=1 rc
    if ! cpf_file_in_project "$DIR" .cpf/policy.json; then
        echo "cpf-missing-runner.sh: $POLICY is a symlink or not inside the project; not written" >&2
        exit 3
    fi
    want="$(jq -S . "$TMP/want.json")"
    while :; do
        rc=0
        awk -v n="$n" '
            {
                rest = $0
                line = ""
                while (match(rest, /"on_missing_runner"[ \t]*:[ \t]*"warn"/)) {
                    hit = substr(rest, RSTART, RLENGTH)
                    if (++seen == n) sub(/"warn"$/, "\"fail\"", hit)
                    line = line substr(rest, 1, RSTART - 1) hit
                    rest = substr(rest, RSTART + RLENGTH)
                }
                print line rest
            }
            END { exit (seen < n) ? 1 : 0 }
        ' "$POLICY" >"$TMP/new.json" || rc=$?
        [[ "$rc" -eq 0 ]] || break
        if [[ "$(jq -S . "$TMP/new.json" 2>/dev/null || true)" == "$want" ]]; then
            cat "$TMP/new.json" >"$POLICY"
            return 0
        fi
        n=$((n + 1))
    done
    # The key and its value are on different lines.
    cpf_policy_format <"$TMP/want.json" >"$TMP/new.json"
    cat "$TMP/new.json" >"$POLICY"
    echo "cpf-missing-runner.sh: $POLICY was rewritten; run the project's formatter on it" >&2
}

# "fail" is no help where CI cannot have the tool: it would only be red.
RECOMMENDED=fail
"${BASH:-bash}" "$CPF_MR_LIB_DIR/cpf-python-tools.sh" "$DIR" >"$TMP/python" || RECOMMENDED=warn

# Nor where the project keeps a CI file from before alpha.15, which does not
# install what a uv.lock pins.
# Without the locks of fixtures and dependencies (cpf_foreign_dir).
if [[ "$RECOMMENDED" == fail && -n "$(git -C "$DIR" ls-files -- '*.py' '*.pyi' 2>/dev/null)" ]] \
    && LOCKS="$(git -C "$DIR" grep -lE '^name = "(ruff|black)"' -- uv.lock '*/uv.lock' 2>/dev/null)" \
    && grep -qvE '(^|/)(node_modules|vendor|testdata|fixtures|__fixtures__)/|^\.(cpf|claude)/' <<<"$LOCKS"; then
    OLD_CI=""
    for f in .github/workflows/ci-base.yml ci/gitlab/gitlab-ci-base.yml ci/gitlab/gitlab-ci-base.mise.yml Jenkinsfile; do
        if [[ -f "$DIR/$f" ]] && grep -q '\.cpf/runtime/verify\.sh' "$DIR/$f" \
            && ! grep -qE '^[^#]*(^|[^A-Za-z0-9_-])uv (sync|run|pip)' "$DIR/$f"; then
            OLD_CI+="${OLD_CI:+, }$f"
        fi
    done
    if [[ -n "$OLD_CI" ]]; then
        RECOMMENDED=warn
        echo "$OLD_CI does not install the Python tools of uv.lock, so CI cannot find them and \"fail\" would turn it red. Merge the new version of that file first (.cpf/pending/, or run upgrade again), then change $KEY to \"fail\"." >"$TMP/python"
    fi
fi

ANSWER="${CPF_MISSING_RUNNER_ANSWER:-}"
if [[ -z "$ANSWER" ]]; then
    echo "$KEY is \"warn\": a tool the checks need but cannot find only warns, at Stop and in CI."
    show_missing
    [[ -t 0 ]] || answer_needed "no answer"
    printf 'Change it to "fail", as in new projects? [fail/warn] (recommended: %s) ' "$RECOMMENDED"
    IFS= read -r ANSWER || true
fi
case "$ANSWER" in
    fail)
        set_fail
        record
        echo "$KEY: changed from \"warn\" to \"fail\"."
        ;;
    warn)
        record
        echo "$KEY: stays \"warn\"; upgrade will not ask again."
        ;;
    "") answer_needed "no answer" ;;
    *) answer_needed "unrecognized answer '$ANSWER'" ;;
esac
