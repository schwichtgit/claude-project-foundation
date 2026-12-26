#!/bin/bash
# shellcheck shell=bash
set -uo pipefail
# Intentionally NOT using set -e or trap ERR: the dispatch lib propagates
# the formatter rc so the severity contract can map it to a hook exit code.

# PostToolUse hook for Write/Edit. Auto-formats the edited file using the
# shared formatter dispatch, if it is a file of the project that the checks
# cover: see _formatter-dispatch.sh. Without a .cpf/ in the file's project it
# does nothing.
#
# INFRA-019:
#   - Sources cpf-policy.sh so the dispatch consults per-tool exclude lists
#     (and silently skips when the path is on an exclude).
#   - Reads its own severity field. severity=error -> tool failure exits 2;
#     severity=warning (default) -> failure logs a WARNING line and exits 0.
#   - ADR-006 fallback: missing or unloadable policy emits a one-line stderr
#     deprecation notice naming v0.2.0 and runs in legacy alpha.11 mode
#     (no exclude filter, errors swallowed). All fallback branches carry
#     `# REMOVE AT v0.2.0`.

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=_runtime.sh
# shellcheck disable=SC1091
source "$SCRIPT_DIR/_runtime.sh"

INPUT_FILE="$(mktemp)" || exit 0
trap 'rm -f "$INPUT_FILE"' EXIT
cat >"$INPUT_FILE"
RC=0
FILE_PATH="$(cpf_hook_fields "$INPUT_FILE" file_path)" || RC=$?
if [[ "$RC" -eq 3 ]]; then
    cpf_hook_set_up "$(cpf_hook_project_root "$PWD" session)" || exit 0
    cpf_hook_user_note "no working jq or python3; the edited file was not formatted (run /cpf:specforge doctor)"
    exit 0
fi

if [[ -z "$FILE_PATH" ]] || [[ ! -f "$FILE_PATH" ]]; then
    exit 0
fi

CPF_HOOK_LIB_DIR="$(cd "$SCRIPT_DIR/../lib" && pwd)"
POLICY_LIB="$CPF_HOOK_LIB_DIR/cpf-policy.sh"

# Policy, excludes and tool pins come from the checkout that holds the
# edited file, which in a git worktree is not CLAUDE_PROJECT_DIR.
CLAUDE_PROJECT_DIR="$(cpf_hook_project_root "$(dirname -- "$FILE_PATH")")"
export CLAUDE_PROJECT_DIR
cpf_hook_set_up "$CLAUDE_PROJECT_DIR" || exit 0

# REMOVE AT v0.2.0
LEGACY_MODE=0
SEVERITY="warning"

if [[ ! -f "$POLICY_LIB" ]]; then
    # REMOVE AT v0.2.0
    echo "cpf: policy loader not found," \
        "post-edit running in legacy mode (REMOVE AT v0.2.0)" >&2
    LEGACY_MODE=1
elif
    # shellcheck source=../lib/cpf-policy.sh
    # shellcheck disable=SC1091
    ! source "$POLICY_LIB" 2>/dev/null
then
    # REMOVE AT v0.2.0
    echo "cpf: failed to source policy loader," \
        "post-edit running in legacy mode (REMOVE AT v0.2.0)" >&2
    LEGACY_MODE=1
else
    POLICY_FILE="$(cpf_policy_file)"
    if [[ ! -f "$POLICY_FILE" ]]; then
        # REMOVE AT v0.2.0
        echo "cpf: .cpf/policy.json missing," \
            "post-edit running in legacy mode (REMOVE AT v0.2.0)" >&2
        LEGACY_MODE=1
    else
        FOUND_SEV="$(cpf_policy_get post-edit severity)"
        [[ -n "$FOUND_SEV" ]] && SEVERITY="$FOUND_SEV"
    fi
fi

# shellcheck disable=SC1091
source "$SCRIPT_DIR/_formatter-dispatch.sh"

RC=0
if [[ "$LEGACY_MODE" -eq 1 ]]; then
    # REMOVE AT v0.2.0
    format_file "$FILE_PATH" >/dev/null 2>&1 || true
    exit 0
fi

format_file "$FILE_PATH" || RC=$?

if [[ "$RC" -eq 0 ]]; then
    exit 0
fi

case "$SEVERITY" in
    error)
        echo "cpf: post-edit: tool failure on $FILE_PATH (severity=error)" >&2
        exit 2
        ;;
    warning)
        echo "cpf: post-edit: WARNING tool failure on $FILE_PATH" >&2
        exit 0
        ;;
    info | *)
        exit 0
        ;;
esac
