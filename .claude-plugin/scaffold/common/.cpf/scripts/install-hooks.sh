#!/bin/bash
set -euo pipefail
unset CDPATH

# Install git hooks and make Claude Code hooks executable.
# This script resolves hook sources relative to its own location,
# so it works correctly when projected into any host project.
#
# Hooks: pre-commit, commit-msg (the checks runtime), post-checkout,
# post-merge, post-rewrite (the pinned toolchain, .cpf/runtime/pins.sh).
#
# A hook at the destination that another tool installed (git-lfs installs
# post-checkout and post-merge) is not overwritten: it is moved to
# <hook>.cpf-chained, and the cpf hook runs it first with the same
# arguments and stdin; its exit status stays the hook's. A cpf hook (the
# "cpf-managed-hook" marker, or an older cpf pre-commit/commit-msg) is
# replaced, also when it is a symlink to .cpf/scripts/hooks/: git then runs
# a copy, not what the checked-out branch has. Re-running is idempotent.
#
# It also records the checkout's .cpf/runtime/ as trusted (in the shared
# git dir, cpf-runtime-trusted): the automatic toolchain triggers run the
# runtime only when the checked-out copy matches. --trust-runtime-only
# records it without touching the hooks.

TRUST_ONLY=0
case "${1:-}" in
    --trust-runtime-only) TRUST_ONLY=1 ;;
    "") ;;
    *)
        echo "usage: install-hooks.sh [--trust-runtime-only]" >&2
        exit 2
        ;;
esac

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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOKS_DIR="$SCRIPT_DIR/hooks"

PROJECT_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || { echo "Not in a git repository." >&2; exit 1; })

# Record this checkout's .cpf/runtime/ as trusted: the post-checkout,
# post-merge and post-rewrite hooks and the session hook run the runtime
# automatically only when the checked-out copy matches it. Running this
# script is the explicit act (after init, upgrade, or a clone).
trust_runtime() {
    local common record
    common="$(cd "$PROJECT_ROOT" && git rev-parse --path-format=absolute --git-common-dir)"
    if ! record="$(_cpf_runtime_record "$PROJECT_ROOT")"; then
        echo "  Runtime trust: no .cpf/runtime/ here; nothing recorded."
        return 0
    fi
    printf '%s' "$record" >"$common/cpf-runtime-trusted.tmp"
    mv -f "$common/cpf-runtime-trusted.tmp" "$common/cpf-runtime-trusted"
    echo "  Runtime trust: recorded .cpf/runtime/ ($(grep -c . <<<"$record") files) as trusted."
}

if [[ "$TRUST_ONLY" -eq 1 ]]; then
    trust_runtime
    exit 0
fi

echo "Installing hooks for: $PROJECT_ROOT"

# Copy git hooks. `git rev-parse --git-path hooks` honors worktrees
# (where .git is a file) and core.hooksPath.
GIT_HOOKS_DIR="$(cd "$PROJECT_ROOT" && git rev-parse --path-format=absolute --git-path hooks)"
mkdir -p "$GIT_HOOKS_DIR"

# Return 0 when <file> is a cpf hook: the marker, or the opening comment
# of the pre-commit and commit-msg hooks cpf shipped before the marker.
is_cpf_hook() {
    local file="$1" head
    head="$(sed -n '1,8p' "$file" 2>/dev/null || true)"
    grep -q '^# cpf-managed-hook' <<<"$head" && return 0
    grep -q '^# Checks staged files for forbidden files, secrets, and lint issues' <<<"$head" && return 0
    grep -q '^# Git commit-msg hook' <<<"$head" && return 0
    return 1
}

for hook in pre-commit commit-msg post-checkout post-merge post-rewrite; do
    src="$HOOKS_DIR/$hook"
    dst="$GIT_HOOKS_DIR/$hook"
    chained="$dst.cpf-chained"
    if [[ ! -f "$src" ]]; then
        echo "  Skipped (not found): $src"
        continue
    fi
    note=""
    if [[ -e "$dst" || -L "$dst" ]] && ! is_cpf_hook "$dst"; then
        if [[ -e "$chained" ]] && ! cmp -s "$dst" "$chained"; then
            mv -f "$chained" "$chained.old"
            note=" (the previous $hook.cpf-chained is now $hook.cpf-chained.old)"
        fi
        mv -f "$dst" "$chained"
        chmod +x "$chained" 2>/dev/null || true
        note=" and chained the existing $hook (kept as $hook.cpf-chained, runs first)$note"
    elif [[ -e "$chained" ]]; then
        note=" (chains $hook.cpf-chained)"
    fi
    if [[ "$HOOKS_DIR" -ef "$GIT_HOOKS_DIR" ]]; then
        # core.hooksPath names the source directory itself.
        note=" (in place)"
    else
        # A link (or hard link) to the source: cp refuses to copy a file
        # onto itself, and through another link it would change the target.
        # Renamed into place: a hook that is running keeps its own file.
        rm -f "$dst.cpf-new"
        [[ ! -L "$dst" ]] || rm -f "$dst"
        cp "$src" "$dst.cpf-new"
        mv -f "$dst.cpf-new" "$dst"
    fi
    chmod +x "$dst"
    echo "  Installed: $hook$note"
done

trust_runtime

# Make Claude Code hooks executable
if [[ -d "$PROJECT_ROOT/.claude/hooks" ]]; then
    chmod +x "$PROJECT_ROOT"/.claude/hooks/*.sh 2>/dev/null || true
    echo "  Claude Code hooks made executable."
fi

echo "Done."
