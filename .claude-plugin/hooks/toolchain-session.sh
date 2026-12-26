#!/bin/bash
# shellcheck shell=bash
# SessionStart (every source), SubagentStart and CwdChanged hook: keep the
# checkout a session or subagent works in on its pinned toolchain. The rules
# are in .cpf/runtime/lib/cpf-trigger.sh, always the plugin's copy:
#   current              nothing
#   stale, HEAD trusted  the sync runs detached and this hook returns at once
#   stale, not trusted   one line with the reason and the command
# Where the line goes:
#   SessionStart   JSON with both: hookSpecificOutput.additionalContext (the
#                  context, where plain stdout would go too) and systemMessage
#                  (shown to the user, who does not see the context)
#   SubagentStart  JSON hookSpecificOutput.additionalContext (the
#                  subagent's context; the docs list no plain-stdout form)
#   CwdChanged     JSON systemMessage (stdout is not context; shown to
#                  the user); the Stop gate tells Claude
# The checkout comes from the hook input's cwd (a worktree session or a
# subagent with isolation: worktree), not CLAUDE_PROJECT_DIR.
#   SubagentStart  acts only when the subagent's checkout is not the
#                  session's own (CLAUDE_PROJECT_DIR)
#   CwdChanged     best effort (it does not fire for every directory
#                  change); acts only when the new directory is in another
#                  checkout than the old one. Nothing depends on it: the
#                  Stop and commit gates check the stamp themselves.
#
# The hook can start inside a checkout that nobody has reviewed. Until its
# HEAD is found trusted it runs only bash, git and system tools: no jq, which
# can be a mise shim that reads the config of the current directory.
#
# On a trusted HEAD, SessionStart also says when git no longer runs cpf's
# hooks (install-hooks.sh --check).
# Never blocks or fails the session: always exits 0. A runtime without
# toolchain support (an older projected .cpf/runtime) does nothing.

set -uo pipefail
unset CDPATH

HERE="${BASH_SOURCE[0]%/*}"
[[ "$HERE" != "${BASH_SOURCE[0]}" ]] || HERE=.
HERE="$(cd -P "$HERE" && pwd -P)" || exit 0
RUNTIME="$HERE/../scaffold/common/.cpf/runtime"
# shellcheck source=../scaffold/common/.cpf/runtime/lib/cpf-trigger.sh
# shellcheck disable=SC1091
source "$RUNTIME/lib/cpf-trigger.sh" || exit 0
cpf_trigger_env || exit 0

# With stdin closed, the pipe of $(cat) would become cat's own stdin, and it
# would wait for itself.
{ : 3<&0; } 2>/dev/null || exec </dev/null
INPUT="$(cat 2>/dev/null)" || exit 0

# A string field of the input. Inside another string its quotes would be
# escaped, so the first match is the field. A path with \u escapes is left
# alone.
field() { # <name>
    local re="\"$1\"[[:space:]]*:[[:space:]]*\"(([^\"\\\\]|\\\\[^u])*)\"" v
    [[ "$INPUT" =~ $re ]] || return 0
    v="${BASH_REMATCH[1]}"
    v="${v//\\\//\/}"
    v="${v//\\\"/\"}"
    printf '%s\n' "${v//\\\\/\\}"
}
EVENT="$(field hook_event_name)"
CWD="$(field cwd)"
[[ -n "$CWD" ]] || CWD="$PWD"

# One line out, in the form the event reads.
emit() {
    local s="$1"
    [[ -n "$s" ]] || return 0
    if [[ "$EVENT" != CwdChanged && "$EVENT" != SubagentStart && "$EVENT" != SessionStart ]]; then
        printf '%s\n' "$s"
        return 0
    fi
    s="$(printf '%s' "$s" | awk '{ gsub(/\\/, "&&"); gsub(/"/, "\\\""); gsub(/[[:cntrl:]]/, " "); printf "%s%s", (NR > 1 ? "\\n" : ""), $0 }')"
    if [[ "$EVENT" == CwdChanged ]]; then
        printf '{"systemMessage":"%s"}\n' "$s"
    elif [[ "$EVENT" == SessionStart ]]; then
        printf '{"systemMessage":"%s","hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"%s"}}\n' "$s" "$s"
    else
        printf '{"hookSpecificOutput":{"hookEventName":"SubagentStart","additionalContext":"%s"}}\n' "$s"
    fi
}

top_of() { [[ -d "$1" ]] && git -C "$1" rev-parse --show-toplevel 2>/dev/null; }

case "$EVENT" in
    SubagentStart)
        # An ordinary subagent shares the session's checkout: nothing.
        [[ "$CWD" != "${CLAUDE_PROJECT_DIR:-}" ]] || exit 0
        CWD="$(top_of "$CWD")" || exit 0
        [[ "$CWD" != "$(top_of "${CLAUDE_PROJECT_DIR:-}")" ]] || exit 0
        ;;
    CwdChanged)
        NEW="$(field new_cwd)"
        [[ -z "$NEW" ]] || CWD="$NEW"
        [[ "$(top_of "$CWD")" != "$(top_of "$(field old_cwd)")" ]] || exit 0
        ;;
esac
cpf_trigger_checkout "$CWD" || exit 0

# shellcheck source=../scaffold/common/.cpf/runtime/lib/cpf-tools.sh
# shellcheck disable=SC1091
source "$RUNTIME/lib/cpf-tools.sh"
PROJECT_ROOT="$(cpf_find_project "$CWD" session)"
# Another repository's: CLAUDE_PROJECT_DIR, when the shell has left it.
if [[ "$(top_of "$PROJECT_ROOT")" != "$CPF_TR_TOP" ]]; then
    cpf_trigger_checkout "$PROJECT_ROOT" || exit 0
fi
# Not a project cpf was set up in: nothing here needs its tools.
[[ -d "$PROJECT_ROOT/.cpf" ]] || exit 0
cpf_project_suffix "$PROJECT_ROOT"
RECORD=""
if [[ -f "$PROJECT_ROOT/.cpf/runtime/verify.sh" ]]; then
    RUNTIME="$PROJECT_ROOT/.cpf/runtime"
    RECORD="$CPF_TR_COMMON/cpf-runtime-trusted$CPF_PROJECT_SUFFIX"
fi
# shellcheck disable=SC2034  # read by cpf-trigger.sh
CPF_TR_FROM="$CWD"
# Not in a subshell: it says whether HEAD is trusted.
cpf_trigger_decide && CPF_TR_TRUSTED=yes || CPF_TR_TRUSTED=no
OUT="$(cpf_trigger_project session "$PROJECT_ROOT" "$RECORD" "$CPF_PROJECT_SUFFIX" "$RUNTIME" 2>/dev/null)" || true

# Does git still run cpf's hooks? A hook manager may have replaced them.
if [[ "$EVENT" == SessionStart && "$CPF_TR_TRUSTED" == yes ]]; then
    NOTE="$(cd "$PROJECT_ROOT" && CLAUDE_PROJECT_DIR="$PROJECT_ROOT" \
        bash "$HERE/../scaffold/common/.cpf/scripts/install-hooks.sh" --check </dev/null 2>/dev/null | sed 's/^/cpf: /')" || true
    OUT+="${NOTE:+${OUT:+$'\n'}$NOTE}"
fi
emit "$OUT"
exit 0
