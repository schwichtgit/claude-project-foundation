# shellcheck shell=bash
# cpf-resolve-asset.sh -- resolve a plugin-cache asset path.
#
# Usage (sourced):
#   source .claude-plugin/lib/cpf-resolve-asset.sh
#   cpf_resolve_asset <plugin-relative-path> [<project_dir>]
#
# Behavior:
#   1. If <project_dir>/.cpf/overrides/<relpath> is a regular file, print
#      its absolute path and return 0. Without the argument the project is
#      $CLAUDE_PROJECT_DIR, else the git root of the current directory.
#   2. Else if $CLAUDE_PLUGIN_ROOT/<relpath> is a regular file, print
#      its absolute path and return 0. (Future-layout lookup.)
#   3. Else if $CLAUDE_PLUGIN_ROOT/scaffold/common/<relpath> is a
#      regular file, print its absolute path and return 0. (Current
#      bundled layout for plugin-cache assets.)
#   4. Else emit an error on stderr and return 3.
#
#   Empty relpath, or a <project_dir> that is empty or no directory, returns
#   2 with a stderr error.
#
# CLI form:
#   cpf-resolve-asset.sh <plugin-relative-path> [<project_dir>]
#
# See ADR-003 in .specify/specs/plan-hook-policy-orchestrator-scaffold.md.

cpf_resolve_asset() {
    local relpath="${1:-}"
    if [[ -z "$relpath" ]]; then
        echo "ERROR: cpf_resolve_asset: missing relative path argument" >&2
        return 2
    fi

    local project_dir
    if [[ $# -ge 2 && ( -z "$2" || ! -d "$2" ) ]]; then
        echo "ERROR: cpf_resolve_asset: project directory not found: '$2'" >&2
        return 2
    fi
    project_dir="${2:-${CLAUDE_PROJECT_DIR:-}}"
    if [[ -z "$project_dir" ]]; then
        project_dir="$(git rev-parse --show-toplevel 2>/dev/null || echo "$PWD")"
    fi

    # Claude Code sets CLAUDE_PLUGIN_ROOT to the plugin's install root (the
    # repo root, which holds .claude-plugin/), as hooks.json assumes. The
    # assets live under .claude-plugin/, so normalize to that directory.
    # Without the env var, this file's own lib/.. is already that base.
    local plugin_root
    plugin_root="${CLAUDE_PLUGIN_ROOT:-}"
    if [[ -z "$plugin_root" ]]; then
        plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    elif [[ -d "$plugin_root/.claude-plugin" ]]; then
        plugin_root="$plugin_root/.claude-plugin"
    fi

    local override="$project_dir/.cpf/overrides/$relpath"
    if [[ -f "$override" ]]; then
        printf '%s\n' "$override"
        return 0
    fi

    local bundled="$plugin_root/$relpath"
    if [[ -f "$bundled" ]]; then
        printf '%s\n' "$bundled"
        return 0
    fi

    local bundled_scaffold="$plugin_root/scaffold/common/$relpath"
    if [[ -f "$bundled_scaffold" ]]; then
        printf '%s\n' "$bundled_scaffold"
        return 0
    fi

    echo "ERROR: cpf_resolve_asset: no asset found at '$relpath' (checked .cpf/overrides/$relpath and \$CLAUDE_PLUGIN_ROOT/$relpath)" >&2
    return 3
}

if [[ "${BASH_SOURCE[0]:-}" == "${0}" ]]; then
    if [[ $# -lt 1 || $# -gt 2 ]]; then
        cat >&2 <<'USAGE'
Usage: cpf-resolve-asset.sh <plugin-relative-path> [<project_dir>]

Resolves a plugin-cache asset, preferring .cpf/overrides/<path>
over $CLAUDE_PLUGIN_ROOT/<path>.
USAGE
        exit 2
    fi
    cpf_resolve_asset "$@"
fi
