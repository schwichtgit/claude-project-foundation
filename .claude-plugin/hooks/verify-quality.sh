#!/bin/bash
# shellcheck shell=bash
# Stop hook (agent boundary). Thin shim: every check lives in the cpf
# checks runtime, which the git hooks and CI templates call too.
#
# Runs the project's projected runtime, .cpf/runtime/verify.sh, so the
# version that runs is the one the project committed. A plugin update
# changes nothing until the project runs `/cpf:specforge upgrade`. Projects
# without a projected runtime (set up before alpha.14) use the copy bundled
# with the plugin.
#
# Exit 0 = allow stop, exit 2 = block stop. A runtime that ends in any other
# way did not finish its checks, so the stop is blocked: once, because the
# next stop comes with stop_hook_active. Only an environment that cannot run
# any check (no jq, no runtime) allows the stop.

set -uo pipefail
# With CDPATH set, cd prints the directory it goes to.
unset CDPATH

# With stdin closed, the pipe of $(cat) would become cat's own stdin, and it
# would wait for itself.
{ : 3<&0; } 2>/dev/null || exec </dev/null
INPUT="$(cat 2>/dev/null || echo "{}")"

# Prevent infinite loops: a Stop hook that already blocked once lets the
# session end.
if command -v jq >/dev/null 2>&1; then
    STOP_ACTIVE="$(printf '%s' "$INPUT" | jq -r '.stop_hook_active // "false"' 2>/dev/null || echo "false")"
    if [[ "$STOP_ACTIVE" == "true" ]]; then
        exit 0
    fi
elif [[ "$INPUT" =~ \"stop_hook_active\"[[:space:]]*:[[:space:]]*true ]]; then
    exit 0
fi

# shellcheck source=_runtime.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/_runtime.sh"
# shellcheck source=../scaffold/common/.cpf/runtime/lib/cpf-tools.sh
# shellcheck disable=SC1091
source "$CPF_BUNDLED_RUNTIME/lib/cpf-tools.sh"
# The session's project, in the checkout the session's shell is in (a
# worktree, if it is in one), else the project the shell is in.
PROJECT_ROOT="$(cpf_find_project "$PWD" session)"
RUNTIME="$(cpf_runtime_dir "$PROJECT_ROOT")"
cpf_runtime_version_note "$PROJECT_ROOT"

if [[ ! -f "$RUNTIME/verify.sh" ]]; then
    echo "cpf: checks runtime not found at $RUNTIME; skipping" >&2
    exit 0
fi

# In the background, so that a signal to this hook ends the checks too.
CLAUDE_PROJECT_DIR="$PROJECT_ROOT" bash "$RUNTIME/verify.sh" --boundary agent <&0 &
CHECKS=$!
trap 'kill -TERM "$CHECKS" 2>/dev/null; wait "$CHECKS"; exit 2' TERM INT HUP
wait "$CHECKS"
rc=$?
case "$rc" in
    0) exit 0 ;;
    2) exit 2 ;;
esac
echo "cpf: internal error: $RUNTIME/verify.sh ended with status $rc before its checks finished" >&2
exit 2
