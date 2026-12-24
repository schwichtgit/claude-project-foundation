#!/bin/bash
# shellcheck shell=bash
# Shared formatter dispatch library.
# Sourced by post-edit.sh and format-changed.sh.
#
# Defines:
#   format_file <abs_path>         -- run the right formatter for $abs_path
#   find_prettier_root <abs_path>  -- locate nearest package.json
#
# INFRA-019:
#   - The caller must source cpf-policy.sh before sourcing this file if it
#     wants policy-driven exclude filtering. When the loader is unavailable
#     (missing-policy fallback path -- ADR-006), format_file still runs but
#     skips exclude filtering, matching alpha.11 behavior.
#   - format_file consults each tool's exclude list (prettier, markdownlint,
#     and shell scope) before invoking the underlying tool and short-circuits
#     silently if the project-relative path matches any glob.
#   - Globs use bash `[[ == pattern ]]` semantics. The helper normalizes
#     `**/` (leading) and `/**` (trailing) so policy conventions like
#     `**/node_modules/**` match a top-level `node_modules/foo.sh`.

find_prettier_root() {
    local file_path="$1"
    local dir
    # Absolute and physical: dirname never gets from a relative path to /,
    # and git prints the physical toplevel that ends the walk.
    dir=$(cd -P "$(dirname "$file_path")" 2>/dev/null && pwd -P) || return 1
    local git_root
    # The file's own checkout, not the shell's: in a worktree they differ.
    git_root=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null || echo "")
    while [[ "$dir" != "/" ]]; do
        if [[ -f "$dir/package.json" ]]; then
            echo "$dir"
            return 0
        fi
        # Stop at git root -- never walk above the project
        if [[ -n "$git_root" && "$dir" == "$git_root" ]]; then
            break
        fi
        dir=$(dirname "$dir")
    done
    local project_root="$git_root"
    if [[ -n "$project_root" ]]; then
        for subdir in "" "frontend" "web" "client" "app"; do
            local candidate="$project_root"
            [[ -n "$subdir" ]] && candidate="$project_root/$subdir"
            if [[ -f "$candidate/package.json" ]]; then
                echo "$candidate"
                return 0
            fi
        done
    fi
    return 1
}

# Project-root resolution shared by exclude lookups. The hooks that source
# this file export CLAUDE_PROJECT_DIR as the checkout they work on
# (cpf_hook_project_root), so a worktree resolves to itself.
_cpf_dispatch_project_root() {
    if [[ -n "${CLAUDE_PROJECT_DIR:-}" ]]; then
        printf '%s\n' "$CLAUDE_PROJECT_DIR"
        return 0
    fi
    git rev-parse --show-toplevel 2>/dev/null || pwd
}

# Glob matching and pinned Python tool resolution come from the cpf checks
# runtime (the project's .cpf/runtime, else the plugin's bundled copy), so
# the formatter and the checks share one implementation.
# shellcheck source=_runtime.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/_runtime.sh"
# shellcheck source=../scaffold/common/.cpf/runtime/lib/cpf-tools.sh
# shellcheck disable=SC1091
source "$(cpf_runtime_dir "$(_cpf_dispatch_project_root)")/lib/cpf-tools.sh"

# Formatters the project pins with mise (gofmt via go, rustfmt, shfmt, ...)
# run as the mise copy: put the installed mise tool directories first on
# PATH, as the checks runtime does at every boundary. No-op without a mise
# config; older projected runtimes without lib/cpf-mise.sh skip it.
if command -v cpf_mise_path_prefix >/dev/null 2>&1; then
    CPF_PROJECT_ROOT="$(_cpf_dispatch_project_root)" cpf_mise_path_prefix
fi

# Resolve a formatter from PATH: <binary> [<tool the mise config names>].
# Returns 1 when there is none, or when the project pins the tool with mise
# and the copy on PATH is not mise's (not installed, or mise refused the
# config): another version would format differently from the gate.
_cpf_path_formatter() {
    command -v "$1" >/dev/null 2>&1 || return 1
    command -v cpf_mise_path_ok >/dev/null 2>&1 || return 0
    if ! CPF_PROJECT_ROOT="$(_cpf_dispatch_project_root)" cpf_mise_path_ok "$@"; then
        echo "cpf: ${2:-$1} is pinned with mise but its copy is not available (mise install); not formatted with $1 from PATH" >&2
        return 1
    fi
    return 0
}

# Resolve a pinned Python tool for <file>: the nearest directory with
# pyproject.toml (up to the project root) is the service; its .venv, else
# `uv run --frozen` with a uv.lock; the project root's .venv as a last
# resort. Sets _CPF_PY_TOOL; returns 1 when no pinned copy exists.
_cpf_resolve_python_tool() {
    local file_path="$1" tool="$2" root svc dir
    _CPF_PY_TOOL=()
    root="$(_cpf_dispatch_project_root)"
    dir="$(cd "$(dirname "$file_path")" 2>/dev/null && pwd)" || return 1
    svc="$root"
    while [[ -n "$dir" && "$dir" != "/" ]]; do
        if [[ -f "$dir/pyproject.toml" ]]; then
            svc="$dir"
            break
        fi
        [[ "$dir" == "$root" ]] && break
        dir="$(dirname "$dir")"
    done
    if CPF_PROJECT_ROOT="$root" cpf_python_tool "$svc" "$tool" \
        || CPF_PROJECT_ROOT="$root" cpf_python_tool "$root" "$tool"; then
        _CPF_PY_TOOL=("${CPF_TOOL_CMD[@]}")
        return 0
    fi
    return 1
}

# Return 0 (excluded) if $path matches any exclude glob for $tool.
# Globs are root-relative. A file inside the project is matched as
# `<rel>` and as `./<rel>` (the find-style form shellcheck excludes use,
# e.g. `./.git/*`), never as its absolute path: the absolute path also
# contains the project's ancestors, so a project living under
# `.claude/worktrees/` would match an exclude like `*/.claude/*` for
# every file. Files outside the project fall back to the absolute path.
# Returns 1 (not excluded) when the policy loader is unavailable -- the
# caller's fallback path.
_cpf_path_excluded_for_tool() {
    local tool="$1" abs_path="$2"
    if ! command -v cpf_policy_list >/dev/null 2>&1; then
        return 1
    fi
    local project_root candidates=()
    project_root="$(_cpf_dispatch_project_root)"
    if [[ -n "$project_root" && "$abs_path" == "$project_root/"* ]]; then
        local rel_path="${abs_path#"$project_root"/}"
        candidates=("$rel_path" "./$rel_path")
    else
        candidates=("$abs_path")
    fi
    local glob candidate
    while IFS= read -r glob; do
        [[ -z "$glob" ]] && continue
        for candidate in "${candidates[@]}"; do
            if cpf_glob_match "$candidate" "$glob"; then
                return 0
            fi
        done
    done < <(cpf_policy_list "$tool" exclude 2>/dev/null || true)
    return 1
}

# Run a formatter command and return its exit code. Stderr is swallowed when
# CPF_FORMAT_VERBOSE is unset to keep hook output quiet under normal runs.
_cpf_run_tool() {
    if [[ -n "${CPF_FORMAT_VERBOSE:-}" ]]; then
        "$@"
    else
        "$@" 2>/dev/null
    fi
}

# format_file <abs_path>
# Returns 0 on success, on exclude-skip, or when no formatter is installed
# for the extension. Returns nonzero only when a present formatter actually
# fails on the path. Callers that care about severity (format-changed,
# post-edit) check this rc; legacy callers can ignore it.
format_file() {
    local file_path="$1"
    [[ -z "$file_path" ]] && return 0
    [[ ! -f "$file_path" ]] && return 0
    # The exclude globs match against the project root, and a name that
    # starts with "-" must not reach a formatter as an option.
    [[ "$file_path" == /* ]] || file_path="$PWD/${file_path#./}"

    local ext="${file_path##*.}"
    local rc=0

    case "$ext" in
        ts | tsx | js | jsx | json | css | html | md | yaml | yml)
            # Prettier handles all of the above. .md additionally goes
            # through the markdownlint exclude list -- the two overlap.
            # Lockfiles belong to their package manager. An older project
            # runtime does not have this function.
            if declare -F cpf_tool_skips_lockfile >/dev/null \
                && cpf_tool_skips_lockfile prettier "$file_path"; then
                return 0
            fi
            if _cpf_path_excluded_for_tool prettier "$file_path"; then
                return 0
            fi
            if [[ "$ext" == "md" ]] \
                && _cpf_path_excluded_for_tool markdownlint "$file_path"; then
                return 0
            fi
            # The installed copy pinned by the nearest package.json, never
            # npx: npx can download whatever version is newest.
            if PRETTIER_ROOT=$(find_prettier_root "$file_path") \
                && [[ -x "$PRETTIER_ROOT/node_modules/.bin/prettier" ]]; then
                _cpf_run_tool "$PRETTIER_ROOT/node_modules/.bin/prettier" \
                    --write "$file_path" || rc=$?
            elif [[ -n "${PRETTIER_ROOT:-}" ]] \
                && jq -e '(.devDependencies // {}) + (.dependencies // {}) | has("prettier")' \
                    "$PRETTIER_ROOT/package.json" >/dev/null 2>&1; then
                # Declared but not installed: another version would format
                # differently from the gate, so leave the file alone.
                echo "cpf: prettier is pinned in $PRETTIER_ROOT/package.json but not installed (npm ci); $file_path not formatted" >&2
            elif _cpf_path_formatter prettier; then
                _cpf_run_tool prettier --write "$file_path" || rc=$?
            fi
            ;;
        py)
            # Pinned tools only (the service's .venv, else `uv run
            # --frozen`), never a bare binary from $PATH whose version can
            # differ from the lock, the Stop hook, pre-commit, and CI.
            local py_cmd=()
            if _cpf_resolve_python_tool "$file_path" ruff; then
                py_cmd=("${_CPF_PY_TOOL[@]}")
                _cpf_run_tool "${py_cmd[@]}" format "$file_path" || rc=$?
                _cpf_run_tool "${py_cmd[@]}" check --fix "$file_path" || rc=$?
            elif _cpf_resolve_python_tool "$file_path" black; then
                py_cmd=("${_CPF_PY_TOOL[@]}")
                _cpf_run_tool "${py_cmd[@]}" "$file_path" || rc=$?
            elif _cpf_resolve_python_tool "$file_path" autopep8; then
                py_cmd=("${_CPF_PY_TOOL[@]}")
                _cpf_run_tool "${py_cmd[@]}" --in-place "$file_path" || rc=$?
            fi
            ;;
        rs)
            if _cpf_path_formatter rustfmt rust; then
                _cpf_run_tool rustfmt "$file_path" || rc=$?
            fi
            ;;
        sh)
            # Shellcheck excludes also gate the .sh formatter pass: the
            # user's intent on the exclude list is "leave that file alone."
            # shfmt is a formatter rather than a linter, but the exclude
            # list is the single source of truth for shell scope.
            if _cpf_path_excluded_for_tool shellcheck "$file_path"; then
                return 0
            fi
            if _cpf_path_formatter shfmt; then
                _cpf_run_tool shfmt -w "$file_path" || rc=$?
            fi
            ;;
        go)
            if _cpf_path_formatter gofmt go; then
                _cpf_run_tool gofmt -w "$file_path" || rc=$?
            fi
            ;;
        rb)
            if _cpf_path_formatter rubocop; then
                _cpf_run_tool rubocop -a "$file_path" || rc=$?
            fi
            ;;
        java | kt)
            if _cpf_path_formatter google-java-format; then
                _cpf_run_tool google-java-format --replace "$file_path" || rc=$?
            fi
            ;;
    esac

    return "$rc"
}
