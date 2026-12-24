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
#   - format_file formats what the checks check: files of the project, and
#     for each tool those its include and exclude lists select. Others are
#     left alone without a word: files outside the project (notes, /tmp,
#     another repository), symlinks, node_modules/, cpf's own files in .cpf/,
#     and what git ignores.
#   - Formatters run from the project root, as in verify.sh: prettier reads
#     .prettierignore and .gitignore from its working directory.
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
    # The nearest installed copy, as in the checks: a workspace package has
    # none of its own.
    local up="$dir"
    while [[ -n "$up" ]]; do
        if [[ -f "$up/package.json" && -x "$up/node_modules/.bin/prettier" ]]; then
            echo "$up"
            return 0
        fi
        [[ -n "$git_root" && "$up" != "$git_root" ]] || break
        up="${up%/*}"
    done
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

# _cpf_matches_policy_list <tool> <include|exclude> <project-relative path>
# Returns 0 on a match, 1 without one, 2 when the list is empty or the
# policy loader is unavailable (the caller's fallback path). A path is
# matched as `<rel>` and as `./<rel>` (the find-style form shellcheck
# excludes use, e.g. `./.git/*`), never as its absolute path: that also
# contains the project's ancestors, so a project living under
# `.claude/worktrees/` would match an exclude like `*/.claude/*` for every
# file.
_cpf_matches_policy_list() {
    local glob rc=2
    command -v cpf_policy_list >/dev/null 2>&1 || return 2
    while IFS= read -r glob; do
        [[ -z "$glob" ]] && continue
        rc=1
        if cpf_glob_match "$3" "$glob" || cpf_glob_match "./$3" "$glob"; then
            return 0
        fi
    done < <(cpf_policy_list "$1" "$2" 2>/dev/null || true)
    return "$rc"
}

# Return 0 if the policy selects <project-relative path> for <tool>. Without
# an include list every file is in scope.
_cpf_in_scope() {
    local rc=0
    _cpf_matches_policy_list "$1" include "$2" || rc=$?
    [[ "$rc" -ne 1 ]] || return 1
    ! _cpf_matches_policy_list "$1" exclude "$2"
}

# The project the file is in and its path there, as _CPF_ROOT and _CPF_REL,
# both physical: a project under a symlink (/tmp on macOS) contains its
# files under either spelling. Returns 1 for a file that is not the
# project's: see the header.
_cpf_project_file() {
    local dir
    [[ ! -L "$1" ]] || return 1
    _CPF_ROOT="$(CDPATH='' cd -P "$(_cpf_dispatch_project_root)" 2>/dev/null && pwd -P)" || return 1
    dir="$(CDPATH='' cd -P "${1%/*}/" 2>/dev/null && pwd -P)" || return 1
    [[ "$dir/" == "${_CPF_ROOT%/}"/* ]] || return 1
    _CPF_REL="${dir%/}/${1##*/}"
    _CPF_REL="${_CPF_REL#"${_CPF_ROOT%/}"/}"
    case "/$_CPF_REL" in */node_modules/* | */.git/* | /.cpf/runtime/*) return 1 ;; esac
    # cpf's own files in a project; an older runtime does not have the rule.
    ! declare -F cpf_own_file >/dev/null || ! CPF_PROJECT_ROOT="$_CPF_ROOT" cpf_own_file "$_CPF_REL" || return 1
    ! git -C "$_CPF_ROOT" check-ignore -q -- "./$_CPF_REL" 2>/dev/null
}

# Run a formatter command from the project root and return its exit code. Stderr is swallowed when
# CPF_FORMAT_VERBOSE is unset to keep hook output quiet under normal runs.
_cpf_run_tool() (
    CDPATH='' cd "$_CPF_ROOT" || exit 1
    if [[ -n "${CPF_FORMAT_VERBOSE:-}" ]]; then
        "$@"
    else
        "$@" 2>/dev/null
    fi
)

# Which files a formatter may touch is in the policy: without a jq that runs
# (a mise or asdf shim can exist and fail), nothing is formatted. Another copy
# on PATH that runs is used instead.
_CPF_JQ_CHECKED=""
_cpf_policy_readable() {
    local bin
    [[ -f "$_CPF_ROOT/.cpf/policy.json" || -f "$_CPF_ROOT/package.json" ]] || return 0
    if [[ -z "$_CPF_JQ_CHECKED" ]]; then
        _CPF_JQ_CHECKED=yes
        if [[ "$(jq -n 1 2>/dev/null)" != 1 ]]; then
            if bin="$(cpf_working_tool jq)"; then
                _CPF_JQ_BIN="$bin"
                jq() { "$_CPF_JQ_BIN" "$@"; }
            else
                _CPF_JQ_CHECKED=no
            fi
        fi
    fi
    [[ "$_CPF_JQ_CHECKED" == yes ]]
}

# _cpf_neutral <tool> <file>: CPF_NEUTRAL for it; empty with an older project
# runtime, which does not have the rule.
_cpf_neutral() {
    CPF_NEUTRAL=()
    ! declare -F cpf_neutral_config >/dev/null || cpf_neutral_config "$1" "$2" "$_CPF_ROOT"
}

# format_file <abs_path>
# Returns 0 on success, for a file that is not in scope, or when no formatter is installed
# for the extension. Returns nonzero only when a present formatter actually
# fails on the path. Callers that care about severity (format-changed,
# post-edit) check this rc; legacy callers can ignore it.
format_file() {
    local file_path="$1"
    [[ -z "$file_path" ]] && return 0
    [[ ! -f "$file_path" ]] && return 0
    # A name that starts with "-" must not reach a formatter as an option.
    [[ "$file_path" == /* ]] || file_path="$PWD/${file_path#./}"
    local _CPF_ROOT="" _CPF_REL=""
    _cpf_project_file "$file_path" || return 0
    file_path="${_CPF_ROOT%/}/$_CPF_REL"
    if ! _cpf_policy_readable; then
        echo "cpf: no working jq to read .cpf/policy.json; $_CPF_REL not formatted" >&2
        return 0
    fi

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
            # A policy without an include for prettier has it turned off.
            if [[ -f "$_CPF_ROOT/.cpf/policy.json" ]]; then
                _cpf_matches_policy_list prettier include "$_CPF_REL" || return 0
            fi
            _cpf_in_scope prettier "$_CPF_REL" || return 0
            if [[ "$ext" == "md" ]] \
                && _cpf_matches_policy_list markdownlint exclude "$_CPF_REL"; then
                return 0
            fi
            _cpf_neutral prettier "$file_path"
            # The installed copy pinned by the nearest package.json, never
            # npx: npx can download whatever version is newest.
            if PRETTIER_ROOT=$(find_prettier_root "$file_path") \
                && [[ -x "$PRETTIER_ROOT/node_modules/.bin/prettier" ]]; then
                _cpf_run_tool "$PRETTIER_ROOT/node_modules/.bin/prettier" \
                    ${CPF_NEUTRAL[@]+"${CPF_NEUTRAL[@]}"} --write "$file_path" || rc=$?
            elif [[ -n "${PRETTIER_ROOT:-}" ]] \
                && jq -e '(.devDependencies // {}) + (.dependencies // {}) | has("prettier")' \
                    "$PRETTIER_ROOT/package.json" >/dev/null 2>&1; then
                # Declared but not installed: another version would format
                # differently from the gate, so leave the file alone.
                echo "cpf: prettier is pinned in $PRETTIER_ROOT/package.json but not installed (npm ci); $file_path not formatted" >&2
            elif _cpf_path_formatter prettier; then
                _cpf_run_tool prettier ${CPF_NEUTRAL[@]+"${CPF_NEUTRAL[@]}"} --write "$file_path" || rc=$?
            fi
            ;;
        py)
            # Pinned tools only (the service's .venv, else `uv run
            # --frozen`), never a bare binary from $PATH whose version can
            # differ from the lock, the Stop hook, pre-commit, and CI.
            local py_cmd=()
            if _cpf_resolve_python_tool "$file_path" ruff; then
                _cpf_in_scope ruff "$_CPF_REL" || return 0
                py_cmd=("${_CPF_PY_TOOL[@]}")
                _cpf_neutral ruff "$file_path"
                # --force-exclude: the project's own excludes count for a
                # file named on the command line too.
                # Fixes first: they can leave blank lines that the format removes.
                _cpf_run_tool "${py_cmd[@]}" check --fix ${CPF_NEUTRAL[@]+"${CPF_NEUTRAL[@]}"} --force-exclude "$file_path" || rc=$?
                _cpf_run_tool "${py_cmd[@]}" format ${CPF_NEUTRAL[@]+"${CPF_NEUTRAL[@]}"} --force-exclude "$file_path" || rc=$?
            elif _cpf_resolve_python_tool "$file_path" black; then
                _cpf_in_scope black "$_CPF_REL" || return 0
                py_cmd=("${_CPF_PY_TOOL[@]}")
                _cpf_neutral black "$file_path"
                _cpf_run_tool "${py_cmd[@]}" ${CPF_NEUTRAL[@]+"${CPF_NEUTRAL[@]}"} "$file_path" || rc=$?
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
            # The shellcheck section also gates the .sh formatter pass: it is
            # the single source of truth for shell scope.
            _cpf_in_scope shellcheck "$_CPF_REL" || return 0
            if _cpf_path_formatter shfmt; then
                _cpf_run_tool shfmt -w "$file_path" || rc=$?
            fi
            ;;
        go)
            _cpf_in_scope go "$_CPF_REL" || return 0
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
