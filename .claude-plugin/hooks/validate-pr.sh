#!/bin/bash
set -euo pipefail

# PreToolUse hook for Bash commands that run `gh pr create`, `gh pr new` or
# `gh pr edit`. Applies the commit and PR rules of the checks runtime
# (commit-check.sh, the same rules commit-msg and CI enforce) to the title
# and the body the command passes to gh.
# Exit 0 = allow or not a PR command, Exit 2 = block (Claude Code convention).
#
# _pr-texts.py finds the titles and bodies; its header says how. A command
# that only mentions `gh pr create` is not checked.
#
# Input that names no gh pr command is allowed. An internal error blocks: a
# broken check must not let an unchecked PR through. A missing or failing jq or python3
# is not an internal error: another copy on PATH is tried, then the whole
# text is checked instead of its parts, and the user is told.

WORK=""
_line=0
_rc=0

# LINENO is read on the trap's first line: later lines add their offset.
trap '_line=$LINENO
    echo "cpf: validate-pr internal error; blocking (line $_line)" >&2 || true
    exit 2' ERR

# Also covers exits that bypass the ERR trap: set -u on an unset variable,
# no process left to start.
trap '
    _rc=$?
    if [[ -n "$WORK" ]]; then
        rm -rf "$WORK" || true
    fi
    if [[ "$_rc" -ne 0 && "$_rc" -ne 2 ]]; then
        echo "cpf: validate-pr internal error; blocking (exit $_rc)" >&2 || true
        _rc=2
    fi
    exit "$_rc"' EXIT

# With stdin closed, the pipe of $(cat) would become cat's own stdin, and it
# would wait for itself.
{ : 3<&0; } 2>/dev/null || {
    echo "cpf: validate-pr: the hook input could not be read (stdin is closed); blocking" >&2 || true
    exit 2
}
INPUT="$(cat)" || {
    echo "cpf: validate-pr: the hook input could not be read; blocking" >&2 || true
    exit 2
}
[[ "$INPUT" == *gh* && "$INPUT" == *pr* ]] || exit 0

# has <extended regex> <text>. grep says "no" and "I do not work" with the
# same exit code (a broken one can exit 1), so a "no" counts only when it
# still finds what is there.
has() {
    if LC_ALL=C grep -qE -- "$1" <<<"$2"; then return 0; fi
    if [[ "$(LC_ALL=C grep -E 'b+c$' <<<'abbc' || true)" != abbc ]]; then
        echo "cpf: validate-pr: grep does not work; blocking" >&2 || true
        exit 2
    fi
    return 1
}

# A cheap look at the raw JSON, so that the usual command costs nothing
# more: quotes, backslashes and escaped newlines read as spaces, then gh,
# pr and the verb, each followed by options.
FLAT="$(LC_ALL=C sed -e 's/\\u[0-9a-fA-F]\{4\}/ /g' -e 's/\\[nrt]/ /g' <<<"$INPUT" \
    | LC_ALL=C tr '\n\042\047\134' '    ')"
OPTS='(-[^ ]+ +([^ -][^ ]* +)?)*'
if [[ -z "$FLAT" ]]; then
    echo "cpf: validate-pr: the hook input could not be read; blocking" >&2 || true
    exit 2
fi
has "(^|[^[:alnum:]_-])gh +${OPTS}pr +${OPTS}(create|new|edit)([^[:alnum:]_-]|\$)" "$FLAT" || exit 0

HOOK_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=_runtime.sh
# shellcheck disable=SC1091
source "$HOOK_DIR/_runtime.sh"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/cpf-pr.XXXXXX")"
printf '%s' "$INPUT" >"$WORK/input"
NOTE=""

# Everything goes through files, not argv: Linux caps one argument at
# 128 KB.
RC=0
cpf_hook_fields "$WORK/input" command >"$WORK/command" || RC=$?
# The input names a gh pr command, so no command here means that jq did not
# work, whatever its exit code. cpf_hook_fields always prints a newline:
# look for a character that is not blank.
if [[ "$RC" -eq 0 ]] && ! LC_ALL=C grep -q '[^[:space:]]' "$WORK/command"; then
    RC=1
fi
if [[ "$RC" -eq 1 ]]; then
    echo "cpf: validate-pr: the command in the hook input could not be read; blocking" >&2 || true
    exit 2
elif [[ "$RC" -ne 0 ]]; then
    NOTE="no working jq or python3: the whole input was checked as PR text, and the title format was not checked (run /cpf:specforge doctor)"
    # Enough JSON decoding to keep the words apart.
    printf '%s\n' "$FLAT" >"$WORK/body.0"
elif ! python3 "$HOOK_DIR/_pr-texts.py" "$WORK" 2>"$WORK/notes" || [[ ! -e "$WORK/parsed" ]]; then
    # Failed, or did nothing and reported success.
    rm -f "$WORK"/title.* "$WORK"/body.* "$WORK"/number.*
    if PY="$(cpf_working_tool python3)"; then
        "$PY" "$HOOK_DIR/_pr-texts.py" "$WORK" 2>"$WORK/notes"
        [[ -e "$WORK/parsed" ]]
    else
        NOTE="no working python3: the whole command was checked as PR text, and the title format was not checked (run /cpf:specforge doctor)"
        cp "$WORK/command" "$WORK/body.0"
    fi
fi
if [[ -z "$NOTE" && -s "$WORK/notes" ]]; then
    NOTE="$(LC_ALL=C sed 's/^cpf: //' "$WORK/notes")"
fi

PROJECT_ROOT="$(cpf_hook_project_root "$PWD" session)"
CHECK="$(cpf_runtime_dir "$PROJECT_ROOT")/commit-check.sh"
if [[ ! -f "$CHECK" ]]; then
    echo "cpf: commit-check.sh not found at $CHECK; blocking" \
        "(run /cpf:specforge doctor)" >&2
    exit 2
fi

# GitHub appends " (#N)" to the title of a squash merge, and CI leaves room
# for it. N of a new PR is not known yet: assume one a little above the
# newest PR in the history, and at least three digits.
next_pr_number() {
    local last
    last="$(git -C "$PROJECT_ROOT" log -n 300 --format=%s HEAD --remotes 2>/dev/null \
        | LC_ALL=C sed -n 's/.*(#\([0-9]\{1,9\}\))$/\1/p' | sed -n 1p || true)"
    last=$((10#${last:-0} + 20))
    [[ "$last" -ge 100 ]] || last=100
    printf '%s\n' "$last"
}

RC=0
for FILE in "$WORK"/title.*; do
    [[ -e "$FILE" ]] || continue
    TITLE="$(cat "$FILE")"
    [[ -n "$TITLE" ]] || continue
    if [[ -f "$WORK/number.${FILE##*.}" ]]; then
        NUMBER="$(cat "$WORK/number.${FILE##*.}")"
    else
        NUMBER="$(next_pr_number)"
    fi
    OUT="$(bash "$CHECK" --title "$TITLE" --pr "$NUMBER" 2>&1)" || { RC=1; echo "$OUT" >&2 || true; }
done
for FILE in "$WORK"/body.*; do
    [[ -s "$FILE" ]] || continue
    OUT="$(bash "$CHECK" --text-file "$FILE" 2>&1)" || { RC=1; echo "$OUT" >&2 || true; }
done
if [[ "$RC" -ne 0 ]]; then
    [[ -z "$NOTE" ]] || echo "cpf: $NOTE" >&2 || true
    echo "PR validation failed." >&2 || true
    exit 2
fi
if [[ -n "$NOTE" ]]; then
    cpf_hook_user_note "$NOTE"
fi
exit 0
