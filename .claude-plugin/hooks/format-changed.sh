#!/bin/bash
# shellcheck shell=bash
set -uo pipefail
# Intentionally NOT using set -e or trap ERR: the dispatch lib propagates
# non-zero exit codes from formatters that ran but failed, and we want to
# count them rather than abort on the first one. severity=error then maps
# the count to exit 2 explicitly at the bottom of this hook.

# Stop hook: batch-format all changed files. Runs before verify-quality.sh.
# Checks stop_hook_active for recursion guard.
#
# Only the working tree is formatted, never the index: what is staged stays as
# the user staged it, also in a file that is staged in part. A file that was
# staged as a whole then has an unformatted version staged, and the commit
# would contain (or fail on) that one, so one line names it and the git add to
# run.
#
# INFRA-019:
#   - Sources cpf-policy.sh so the formatter dispatch can consult per-tool
#     exclude lists; without the loader, dispatch falls through unchanged.
#   - Reads the hook's own severity field. severity=error -> tool failure
#     blocks the stop with exit 2; severity=warning (default for this hook)
#     -> failure logs WARNING and exits 0.
#   - ADR-006 fallback: missing or unloadable policy emits a one-line stderr
#     deprecation notice naming v0.2.0 and runs in legacy alpha.11 mode
#     (no exclude filter, errors swallowed). Every fallback branch carries
#     the `# REMOVE AT v0.2.0` marker so the v0.2.0 cut is mechanical.

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=_runtime.sh
# shellcheck disable=SC1091
source "$SCRIPT_DIR/_runtime.sh"

# The changed-file list and the paths formatted must come from the same
# checkout. In a git worktree the session's shell can sit in a different
# checkout than CLAUDE_PROJECT_DIR; mixing the two rewrites files in a
# checkout the session never touched.
PROJECT_ROOT="$(cpf_hook_project_root "$PWD" session)"
# verify-quality.sh tells the user.
cpf_hook_set_up "$PROJECT_ROOT" || exit 0

INPUT_FILE="$(mktemp)" || exit 0
trap 'rm -f "$INPUT_FILE"' EXIT
cat >"$INPUT_FILE" 2>/dev/null || true
RC=0
STOP_ACTIVE="$(cpf_hook_fields "$INPUT_FILE" stop_hook_active)" || RC=$?
if [[ "$RC" -eq 3 ]]; then
    cpf_hook_user_note "no working jq or python3; changed files were not formatted (run /cpf:specforge doctor)"
    exit 0
fi
if [[ "$STOP_ACTIVE" == "true" ]]; then
    exit 0
fi

CPF_HOOK_LIB_DIR="$(cd "$SCRIPT_DIR/../lib" && pwd)"
POLICY_LIB="$CPF_HOOK_LIB_DIR/cpf-policy.sh"

export CLAUDE_PROJECT_DIR="$PROJECT_ROOT"

# ADR-006 fallback decisions.
# REMOVE AT v0.2.0
LEGACY_MODE=0
SEVERITY="warning"

if [[ ! -f "$POLICY_LIB" ]]; then
    # REMOVE AT v0.2.0
    echo "cpf: policy loader not found," \
        "format-changed running in legacy mode (REMOVE AT v0.2.0)" >&2
    LEGACY_MODE=1
elif
    # shellcheck source=../lib/cpf-policy.sh
    # shellcheck disable=SC1091
    ! source "$POLICY_LIB" 2>/dev/null
then
    # REMOVE AT v0.2.0
    echo "cpf: failed to source policy loader," \
        "format-changed running in legacy mode (REMOVE AT v0.2.0)" >&2
    LEGACY_MODE=1
else
    POLICY_FILE="$(cpf_policy_file)"
    if [[ ! -f "$POLICY_FILE" ]]; then
        # REMOVE AT v0.2.0
        echo "cpf: .cpf/policy.json missing," \
            "format-changed running in legacy mode (REMOVE AT v0.2.0)" >&2
        LEGACY_MODE=1
    else
        FOUND_SEV="$(cpf_policy_get format-changed severity)"
        [[ -n "$FOUND_SEV" ]] && SEVERITY="$FOUND_SEV"
    fi
fi

# shellcheck disable=SC1091
source "$SCRIPT_DIR/_formatter-dispatch.sh"

# Changed files, without deleted ones. -z: git quotes a name with
# non-ASCII characters, tabs or quotes otherwise, and the quoted name is no
# file. --relative: the project can be a directory below the toplevel;
# names are relative to it, and files outside it are not its own.
changed_files=()
while IFS= read -r -d '' file; do
    changed_files+=("$file")
done < <(git -C "$PROJECT_ROOT" diff -z --relative --name-only --diff-filter=d HEAD 2>/dev/null)
if [[ "${#changed_files[@]}" -eq 0 ]]; then
    # No HEAD yet, or nothing changed against it: the unstaged changes.
    while IFS= read -r -d '' file; do
        changed_files+=("$file")
    done < <(git -C "$PROJECT_ROOT" diff -z --relative --name-only --diff-filter=d 2>/dev/null)
fi

if [[ "${#changed_files[@]}" -eq 0 ]]; then
    exit 0
fi

# The changed files that are staged as a whole: git's staged ones without
# those that differ from the index. NUL cannot be in a string: \001 ends each.
unstaged() {
    git -C "$PROJECT_ROOT" diff -z --relative --name-only 2>/dev/null | LC_ALL=C tr '\000' '\001'
}
BEFORE=$'\001'"$(unstaged)"
staged=()
while IFS= read -r -d '' file; do
    [[ "$BEFORE" == *$'\001'"$file"$'\001'* ]] || staged+=("$file")
done < <(git -C "$PROJECT_ROOT" diff --cached -z --relative --name-only --diff-filter=d 2>/dev/null)

FAILED=0
for file in "${changed_files[@]}"; do
    full_path="$PROJECT_ROOT/$file"
    [[ -f "$full_path" ]] || continue
    if [[ "$LEGACY_MODE" -eq 1 ]]; then
        # REMOVE AT v0.2.0
        format_file "$full_path" >/dev/null 2>&1 || true
    else
        format_file "$full_path" || FAILED=$((FAILED + 1))
    fi
done

if [[ "${#staged[@]}" -gt 0 ]]; then
    AFTER=$'\001'"$(unstaged)"
    names="" command="git add --" plain='^[A-Za-z0-9_./@%+=:,-]+$'
    for file in "${staged[@]}"; do
        [[ "$AFTER" == *$'\001'"$file"$'\001'* ]] || continue
        names+="${names:+, }$file"
        # In single quotes: the note has no double quotes or backslashes.
        [[ "$file" =~ $plain ]] || file="'$file'"
        command+=" $file"
    done
    [[ "$PROJECT_ROOT" =~ $plain ]] && dir="$PROJECT_ROOT" || dir="'$PROJECT_ROOT'"
    if [[ -n "$names" ]]; then
        [[ "$PWD" -ef "$PROJECT_ROOT" ]] || command="(cd $dir && $command)"
        cpf_hook_user_note "formatted after it was staged, so the staged version is the unformatted one: $names. To stage the formatted version: $command"
    fi
fi

if [[ "$LEGACY_MODE" -eq 1 ]] || [[ "$FAILED" -eq 0 ]]; then
    exit 0
fi

case "$SEVERITY" in
    error)
        echo "cpf: format-changed: $FAILED tool failure(s) (severity=error)" >&2
        exit 2
        ;;
    warning)
        echo "cpf: format-changed: WARNING $FAILED tool failure(s)" >&2
        exit 0
        ;;
    info | *)
        exit 0
        ;;
esac
