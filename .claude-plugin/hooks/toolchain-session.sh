#!/bin/bash
# shellcheck shell=bash
# SessionStart (every source), SubagentStart and CwdChanged hook: keep the
# checkout a session or subagent works in on its pinned toolchain. Thin
# shim over the checks runtime (`pins.sh trigger session`):
#   current            nothing
#   stale, known pins  `pins.sh ensure --background`: the sync runs
#                      detached and this hook returns at once
#   stale, new pins    one line naming the command (never installed
#                      automatically)
# Where the line goes:
#   SessionStart   plain stdout (Claude Code adds it to the context)
#   SubagentStart  JSON hookSpecificOutput.additionalContext (the
#                  subagent's context; the docs list no plain-stdout form)
#   CwdChanged     JSON systemMessage (stdout is not context; shown to
#                  the user); the Stop gate tells Claude
# The checkout comes from the hook input's cwd (a worktree session or a
# subagent with isolation: worktree), not CLAUDE_PROJECT_DIR.
#   SubagentStart  acts only when the subagent's checkout is not the
#                  session's own (CLAUDE_PROJECT_DIR), so an ordinary
#                  subagent costs one jq call
#   CwdChanged     best effort (it does not fire for every directory
#                  change); acts only when the new directory is in another
#                  checkout than the old one. Nothing depends on it: the
#                  Stop and commit gates check the stamp themselves.
#
# The project's .cpf/runtime/ runs only when it matches the trusted
# record install-hooks.sh wrote; otherwise one line and nothing runs.
# SessionStart also says so when git no longer runs cpf's hooks
# (install-hooks.sh --check).
# Never blocks or fails the session: always exits 0. A runtime without
# toolchain support (an older projected .cpf/runtime) does nothing.

set -uo pipefail
unset CDPATH

# The trusted-runtime record: "<git hash-object> <path>" per file under
# .cpf/runtime/, sorted by path. Inline here on purpose: this file is a
# copy in the hooks dir (or the plugin's own file), never the checked-out
# branch's, so the check runs no code the branch ships.
_cpf_runtime_record() { # <checkout root>
    local root="$1" f h i=0 out="" hashes files=()
    [[ -d "$root/.cpf/runtime" ]] || return 1
    while IFS= read -r f; do
        [[ -n "$f" ]] && files+=("$f")
    done < <(cd "$root" && find -H .cpf/runtime -type f 2>/dev/null | LC_ALL=C sort)
    [[ "${#files[@]}" -gt 0 ]] || return 1
    hashes="$(cd "$root" && git hash-object --no-filters -- "${files[@]}" 2>/dev/null)" || return 1
    while IFS= read -r h; do
        [[ -n "$h" ]] || continue
        out+="$h ${files[$i]}"$'\n'
        i=$((i + 1))
    done <<<"$hashes"
    printf '%s' "$out"
}

# Return 0 when <root>'s .cpf/runtime/ matches the record install-hooks.sh
# wrote ($(git rev-parse --git-common-dir)/cpf-runtime-trusted, with "@<path>"
# for a project below the top of the repository). Otherwise print the one line
# and return 1: an automatic trigger never runs runtime code that a checkout
# (a fetched branch) brought in unvetted.
_cpf_runtime_trusted() { # <project root>
    local root="$1" common record="" now=""
    common="$(_cpf_git_common "$root")"
    cpf_project_suffix "$root"
    if [[ -n "$common" && -f "$common/cpf-runtime-trusted$CPF_PROJECT_SUFFIX" ]]; then
        record="$(<"$common/cpf-runtime-trusted$CPF_PROJECT_SUFFIX")"
        now="$(_cpf_runtime_record "$root")" || now=""
    fi
    if [[ -n "$record" && "$record" == "${now%$'\n'}" ]]; then
        return 0
    fi
    echo "cpf: .cpf/runtime differs from the trusted copy; toolchain check skipped. Run: bash .cpf/runtime/pins.sh status (to trust this runtime: bash .cpf/scripts/install-hooks.sh)"
    return 1
}

# Drop the PATH entries that are relative or inside the checkout: a branch
# must not supply the programs an automatic trigger runs.
_cpf_safe_path() { # <checkout root>
    local p out="" IFS=:
    for p in $PATH; do
        [[ "$p" == /* && "$p/" != "$1"/* ]] || continue
        out="${out:+$out:}$p"
    done
    PATH="$out"
}

# The checkout is not known yet: the relative entries only.
_cpf_safe_path /dev/null

# With stdin closed, the pipe of $(cat) would become cat's own stdin, and it
# would wait for itself.
{ : 3<&0; } 2>/dev/null || exec </dev/null
INPUT="$(cat 2>/dev/null || echo "{}")"
command -v jq >/dev/null 2>&1 || exit 0

FIELDS="$(jq -j '[.hook_event_name // "", .cwd // "", .old_cwd // "", .new_cwd // ""]
    | map(tostring) | join("\u001f")' <<<"$INPUT" 2>/dev/null)" || exit 0
IFS=$'\x1f' read -r -d '' EVENT CWD OLD NEW <<<"$FIELDS" || true
NEW="${NEW%$'\n'}"

# One line out, in the form the event reads.
emit() {
    [[ -n "$1" ]] || return 0
    case "$EVENT" in
        CwdChanged) jq -nc --arg m "$1" '{systemMessage: $m}' 2>/dev/null || true ;;
        SubagentStart)
            jq -nc --arg m "$1" '{hookSpecificOutput: {hookEventName: "SubagentStart", additionalContext: $m}}' \
                2>/dev/null || true
            ;;
        *) printf '%s\n' "$1" ;;
    esac
}

case "$EVENT" in
    SubagentStart)
        # An ordinary subagent shares the session's checkout: nothing.
        [[ -n "$CWD" && -d "$CWD" ]] || exit 0
        [[ "$CWD" != "${CLAUDE_PROJECT_DIR:-}" ]] || exit 0
        sub_top="$(git -C "$CWD" rev-parse --show-toplevel 2>/dev/null || true)"
        [[ -n "$sub_top" ]] || exit 0
        if [[ -n "${CLAUDE_PROJECT_DIR:-}" ]]; then
            prim_top="$(git -C "$CLAUDE_PROJECT_DIR" rev-parse --show-toplevel 2>/dev/null || true)"
            if [[ -n "$prim_top" && "$(cd -P "$prim_top" && pwd -P)" == "$(cd -P "$sub_top" && pwd -P)" ]]; then
                exit 0
            fi
        fi
        CWD="$sub_top"
        ;;
    CwdChanged)
        [[ -n "$NEW" ]] && CWD="$NEW"
        new_top="$(git -C "${CWD:-.}" rev-parse --show-toplevel 2>/dev/null || true)"
        [[ -n "$new_top" ]] || exit 0
        if [[ -n "$OLD" ]]; then
            old_top="$(git -C "$OLD" rev-parse --show-toplevel 2>/dev/null || true)"
            [[ "$old_top" != "$new_top" ]] || exit 0
        fi
        ;;
esac

# shellcheck source=_runtime.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/_runtime.sh"

# The plugin's own copy: nothing of the checkout runs before it is trusted.
# shellcheck source=../scaffold/common/.cpf/runtime/lib/cpf-tools.sh
# shellcheck disable=SC1091
source "$CPF_BUNDLED_RUNTIME/lib/cpf-tools.sh"
PROJECT_ROOT="$(cpf_find_project "${CWD:-$PWD}" session)"
[[ -n "$PROJECT_ROOT" && -d "$PROJECT_ROOT" ]] || exit 0
_cpf_safe_path "$PROJECT_ROOT"
_cpf_git_top "$(cd -P "$PROJECT_ROOT" && pwd -P)"
[[ -z "$CPF_GIT_TOP" ]] || _cpf_safe_path "$CPF_GIT_TOP"

# Does git still run cpf's hooks? A hook manager may have replaced them.
HOOKS_NOTE=""
if [[ "$EVENT" == SessionStart ]]; then
    HOOKS_NOTE="$(cd "$PROJECT_ROOT" && CLAUDE_PROJECT_DIR="$PROJECT_ROOT" \
        bash "$CPF_BUNDLED_RUNTIME/../scripts/install-hooks.sh" --check </dev/null 2>/dev/null | sed 's/^/cpf: /')" || true
fi
RUNTIME="$(cpf_runtime_dir "$PROJECT_ROOT")"
if [[ ! -f "$RUNTIME/lib/cpf-toolchain.sh" || ! -f "$RUNTIME/pins.sh" ]]; then
    emit "$HOOKS_NOTE"
    exit 0
fi
# The project's own runtime runs only when it matches the trusted record;
# the plugin's bundled copy is the plugin's code and needs no record.
if [[ -f "$PROJECT_ROOT/.cpf/runtime/verify.sh" ]]; then
    if ! NOTE="$(_cpf_runtime_trusted "$PROJECT_ROOT")"; then
        emit "$NOTE${HOOKS_NOTE:+$'\n'$HOOKS_NOTE}"
        exit 0
    fi
fi

OUT="$(cd "$PROJECT_ROOT" && CLAUDE_PROJECT_DIR="$PROJECT_ROOT" \
    bash "$RUNTIME/pins.sh" trigger session </dev/null 2>/dev/null)" || true
emit "$OUT${HOOKS_NOTE:+${OUT:+$'\n'}$HOOKS_NOTE}"
exit 0
