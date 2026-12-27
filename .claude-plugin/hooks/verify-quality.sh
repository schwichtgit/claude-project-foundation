#!/bin/bash
# shellcheck shell=bash
# Stop hook (agent boundary). Thin shim: every check lives in the cpf
# checks runtime, which the git hooks and CI templates call too.
#
# Runs the project's projected runtime, .cpf/runtime/verify.sh, so the
# version that runs is the one the project committed. A plugin update
# changes nothing until the project runs `/cpf:specforge upgrade`. Projects
# without a projected runtime (set up before alpha.14) use the copy bundled
# with the plugin. A project without a .cpf/ is not checked: one message per
# session says so.
#
# Exit 0 = allow stop, exit 2 = block stop. A runtime that ends in any other
# way did not finish its checks, so the stop is blocked: once, because the
# next stop comes with stop_hook_active. So is one where no check can run (no
# working jq, no runtime): the message says what to do.

set -uo pipefail
# With CDPATH set, cd prints the directory it goes to.
unset CDPATH

# With stdin closed, the pipe of $(cat) would become cat's own stdin, and it
# would wait for itself.
{ : 3<&0; } 2>/dev/null || exec </dev/null
INPUT="$(cat 2>/dev/null || echo "{}")"

# shellcheck source=_runtime.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/_runtime.sh" || {
    [[ ! "$INPUT" =~ \"stop_hook_active\"[[:space:]]*:[[:space:]]*true ]] || exit 0
    DIR="${CLAUDE_PROJECT_DIR:-$PWD}"
    while [[ ! -d "$DIR/.cpf" ]]; do
        # Not a project cpf was set up in.
        [[ "$DIR" == */?* ]] || exit 0
        DIR="${DIR%/*}"
    done
    echo "cpf: the plugin is incomplete; checks cannot run (reinstall the cpf plugin)" >&2
    exit 2
}
# The session's project, in the checkout the session's shell is in (a
# worktree, if it is in one), else the project the shell is in.
PROJECT_ROOT="$(cpf_hook_project_root "$PWD" session)"
RUNTIME="$(cpf_runtime_dir "$PROJECT_ROOT")"

# Prevent infinite loops: after a Stop hook (this one or another) has blocked,
# the next stop goes through unchecked. Commits do not run the tests, so the
# user is told. Without jq, which may be what blocked it. (In a string of the
# input the quotes are escaped, so this matches only the field.)
if [[ "$INPUT" =~ \"stop_hook_active\"[[:space:]]*:[[:space:]]*true ]]; then
    if cpf_hook_set_up "$PROJECT_ROOT"; then
        cpf_hook_user_note "this stop was not checked, because a Stop hook had blocked the one before it. The end of the next turn is checked again."
    fi
    exit 0
fi

if ! cpf_hook_set_up "$PROJECT_ROOT"; then
    # Once per session: mkdir fails when the directory is there already.
    if [[ "$INPUT" =~ \"session_id\"[[:space:]]*:[[:space:]]*\"([A-Za-z0-9_-]+)\" ]]; then
        SHOWN="${TMPDIR:-/tmp}/cpf-not-set-up-$(id -u)-${BASH_REMATCH[1]}"
        mkdir "$SHOWN" 2>/dev/null || [[ ! -d "$SHOWN" ]] || exit 0
    fi
    if [[ -f "$PROJECT_ROOT/.specforge-version" ]]; then
        cpf_hook_user_note "this project was set up with an old cpf and has no .cpf/, so cpf checks and formats nothing here; only its guards are active. To get the checks: /cpf:specforge upgrade"
    else
        cpf_hook_user_note "this project has no .cpf/, so cpf checks and formats nothing here; only its guards are active. To set the checks up: /cpf:specforge init"
    fi
    exit 0
fi

cpf_runtime_version_note "$PROJECT_ROOT"

if [[ ! -f "$RUNTIME/verify.sh" ]]; then
    echo "cpf: checks runtime not found at $RUNTIME; checks cannot run (reinstall the cpf plugin)" >&2
    exit 2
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
