#!/bin/bash
set -euo pipefail

# PreToolUse hook for Write/Edit.
# Reads JSON from stdin: .tool_input.file_path plus the text being
# written (.tool_input.content for Write, .tool_input.new_string for
# Edit, .tool_input.edits[].new_string for multi-edits).
# Exit 0 = allow, Exit 2 = block (message on stderr).
#
# Two checks, with the same rules as the git pre-commit hook: they are in
# the checks runtime (lib/cpf-secrets.sh), the project's copy or else the
# plugin's.
#  1. Name: files that are secrets by name or directory (.env, SSH keys,
#     *.pem, credentials.json, .aws/ ...) are blocked. Committed templates
#     (.env.example, *.sample) are not, and neither is a name that merely
#     contains "password" or "token". Lock files are blocked here only:
#     tools write them, and they are committed.
#  2. Content: every write, whatever its name, is scanned for provider
#     tokens, private key headers and credential assignments whose value
#     looks like one (not a word such as "required"). Test fixtures
#     with real-looking fake keys are blocked too; build them from
#     concatenated parts.
#
# Input that is not JSON or has no file_path is allowed. Once file_path is
# known, an internal error blocks. Without a working jq, python3 reads the
# input; without both, the raw input is checked.

trap 'exit 0' ERR

WORK=""
# When it cannot start a process, bash exits with 128 or 254 without the ERR
# trap, and Claude Code lets a command pass on any code but 2.
_rc=0
trap '_rc=$?
    [[ -z "$WORK" ]] || rm -rf "$WORK" || true
    [[ "$_rc" -eq 0 || "$_rc" -eq 2 ]] && exit "$_rc"
    echo "cpf: protect-files internal error; blocking (exit $_rc)" >&2 || true
    exit 2' EXIT
# shellcheck source=_runtime.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/_runtime.sh"

unreadable() {
    echo "cpf: protect-files: $1; blocking" >&2 || true
    exit 2
}

# With stdin closed, the pipe of $(cat) would become cat's own stdin, and it
# would wait for itself.
{ : 3<&0; } 2>/dev/null || unreadable "the hook input could not be read (stdin is closed)"
# Starts like a JSON object and does not end like one.
cut_off() (
    LC_ALL=C
    n=${#1}
    [[ "${1:0:100}" =~ ^[[:space:]]*\{ && ! "${1:$((n > 100 ? n - 100 : 0))}" =~ \}[[:space:]]*$ ]]
)
INPUT="$(cat)" || unreadable "the hook input could not be read"
NO_JSON=0
if [[ "$INPUT" != *'"file_path"'* ]]; then
    if cut_off "$INPUT"; then
        unreadable "the hook input is cut off"
    fi
    exit 0
fi
# The input names a file: from here on, fail closed.
trap 'echo "cpf: protect-files internal error; blocking (line $LINENO)" >&2 || true; exit 2' ERR
WORK="$(mktemp -d "${TMPDIR:-/tmp}/cpf-protect.XXXXXX")"
printf '%s' "$INPUT" >"$WORK/input"
RC=0
FILE_PATH="$(cpf_hook_fields "$WORK/input" file_path)" || RC=$?
if [[ "$RC" -eq 3 ]]; then
    # Good enough to block a secret; the message says why it is coarse.
    NO_JSON=1
    cpf_hook_user_note "no working jq or python3; protect-files checks the raw input (run /cpf:specforge doctor)"
    FILE_PATH="$(LC_ALL=C sed -n 's/.*"file_path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$WORK/input" | head -n 1)"
elif [[ "$RC" -ne 0 ]]; then
    unreadable "the hook input is not valid JSON"
fi

if [[ -z "$FILE_PATH" ]]; then
    unreadable "the file path in the hook input could not be read"
fi

block() {
    # || true: with stderr closed, a failing echo would end the hook with 1,
    # which does not block.
    printf 'BLOCKED: %s\nFile: %s\n' "$1" "$FILE_PATH" >&2 || true
    exit 2
}

PROJECT_ROOT="$(cpf_hook_project_root "$(dirname -- "$FILE_PATH")")"
RULES="$(cpf_runtime_file "$PROJECT_ROOT" lib/cpf-secrets.sh)"
# shellcheck source=../scaffold/common/.cpf/runtime/lib/cpf-secrets.sh
# shellcheck disable=SC1091
source "$RULES"

# --- Name ---
if KIND="$(cpf_secret_forbidden_name "$FILE_PATH")"; then
    block "$KIND"
fi
case "$(basename -- "$FILE_PATH")" in
    package-lock.json | yarn.lock | pnpm-lock.yaml | Cargo.lock | poetry.lock)
        block "Lock file (auto-generated)"
        ;;
esac

# --- Content (every write) ---
if [[ "$NO_JSON" -eq 1 ]]; then
    cp "$WORK/input" "$WORK/content"
else
    cpf_hook_fields "$WORK/input" content >"$WORK/content"
fi
RC=0
KIND="$(cpf_secret_scan <"$WORK/content")" || RC=$?
case "$RC" in
    0) block "Content contains a secret: $KIND" ;;
    1) ;;
    *)
        echo "cpf: protect-files internal error; blocking (secret scan exit $RC)" >&2 || true
        exit 2
        ;;
esac

exit 0
