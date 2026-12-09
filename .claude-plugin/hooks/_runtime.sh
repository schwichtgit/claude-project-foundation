#!/bin/bash
# shellcheck shell=bash
# Sourced by the plugin hooks. Resolves which cpf checks runtime to run:
# the project's projected .cpf/runtime/ (the version the project committed),
# else the copy bundled with the plugin (projects set up before alpha.14).
#
#   cpf_runtime_dir <project_root>   prints the runtime directory
#   cpf_runtime_version_note <project_root>
#                                    one stderr line when the project's
#                                    runtime differs from the plugin's
#   cpf_hook_project_root [dir]      prints the checkout a hook works on

_CPF_HOOK_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
CPF_BUNDLED_RUNTIME="$_CPF_HOOK_DIR/../scaffold/common/.cpf/runtime"

# The checkout a hook works on: the git toplevel of <dir> (default: the
# hook's working directory, which is the session's shell directory).
# CLAUDE_PROJECT_DIR names the checkout the session started in; when the
# shell is in another worktree of the same repository, that worktree is
# the one with the changes, so it wins. A directory in an unrelated
# repository, or outside any repository, falls back to CLAUDE_PROJECT_DIR.
# Callers export the result as CLAUDE_PROJECT_DIR so the policy loader,
# formatter dispatch and runtime all resolve the same checkout.
cpf_hook_project_root() {
    local dir="${1:-$PWD}" top project common_top common_project
    top="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null || true)"
    project="${CLAUDE_PROJECT_DIR:-}"
    if [[ -z "$project" ]]; then
        printf '%s\n' "${top:-$dir}"
        return 0
    fi
    if [[ -n "$top" ]]; then
        # Same checkout: keep CLAUDE_PROJECT_DIR's spelling. git prints the
        # physical path; a project reached through a symlink must keep
        # matching edited file paths and root-relative exclude globs.
        if [[ "$(cd -P "$project" 2>/dev/null && pwd -P)" == "$(cd -P "$top" && pwd -P)" ]]; then
            printf '%s\n' "$project"
            return 0
        fi
        common_top="$(cd "$top" && cd -P "$(git rev-parse --git-common-dir)" 2>/dev/null && pwd -P || true)"
        common_project="$(cd "$project" 2>/dev/null && cd -P "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null && pwd -P || true)"
        if [[ -n "$common_top" && "$common_top" == "$common_project" ]]; then
            printf '%s\n' "$top"
            return 0
        fi
    fi
    printf '%s\n' "$project"
}

cpf_runtime_dir() {
    local project_root="$1"
    if [[ -f "$project_root/.cpf/runtime/verify.sh" ]]; then
        printf '%s\n' "$project_root/.cpf/runtime"
    else
        printf '%s\n' "$CPF_BUNDLED_RUNTIME"
    fi
}

cpf_runtime_version_note() {
    local project_root="$1" project_version bundled_version
    [[ -f "$project_root/.cpf/runtime/verify.sh" ]] || return 0
    project_version="$(cat "$project_root/.cpf/runtime/VERSION" 2>/dev/null || echo unknown)"
    bundled_version="$(cat "$CPF_BUNDLED_RUNTIME/VERSION" 2>/dev/null || echo unknown)"
    if [[ "$project_version" != "$bundled_version" ]]; then
        echo "cpf: project checks runtime is $project_version; plugin ships" \
            "$bundled_version (run /cpf:specforge upgrade to adopt it)" >&2
    fi
}
