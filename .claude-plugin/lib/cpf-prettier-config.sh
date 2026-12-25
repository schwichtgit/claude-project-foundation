#!/usr/bin/env bash
# shellcheck shell=bash
# cpf-prettier-config.sh -- whose prettier config applies in a project.
#
#   cpf-prettier-config.sh find <project_dir>
#       Prints one line:
#         own <path>   the project configures prettier itself
#         defaults     it uses prettier without a config, or with only an
#                      .editorconfig, which prettier reads too
#         none         no sign of prettier
#       Only in the last case may the bundled .prettierrc.json be added:
#       prettier would prefer it to a config of another name, and it would
#       change the style of a project that has none.
#   cpf-prettier-config.sh format <project_dir> <relpath>...
#       Runs the project's installed prettier on files cpf has just
#       written, so that they pass the project's own check. Without an
#       installed prettier it names the files and changes nothing.
#   cpf-prettier-config.sh print <project_dir> <relpath> <file>
#       Prints <file> as that prettier would format it at <relpath>. Exit 1,
#       without a message, when it cannot.

set -euo pipefail

CPF_PC_LIB_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=cpf-project-dir.sh
# shellcheck disable=SC1091
source "$CPF_PC_LIB_DIR/cpf-project-dir.sh"
# shellcheck source=../scaffold/common/.cpf/runtime/lib/cpf-tools.sh
# shellcheck disable=SC1091
source "$CPF_PC_LIB_DIR/../scaffold/common/.cpf/runtime/lib/cpf-tools.sh"

# The names prettier 3 looks for. Each is reported even where prettier
# would take another one first.
CPF_PRETTIER_CONFIGS=(.prettierrc .prettierrc.json .prettierrc.yaml .prettierrc.yml
    .prettierrc.json5 .prettierrc.js .prettierrc.ts .prettierrc.mjs .prettierrc.mts
    .prettierrc.cjs .prettierrc.cts prettier.config.js prettier.config.ts
    prettier.config.mjs prettier.config.mts prettier.config.cjs prettier.config.cts
    .prettierrc.toml)

cpf_prettier_find() {
    local dir="$1" f
    if [[ -f "$dir/package.json" ]] && jq -e 'has("prettier")' "$dir/package.json" >/dev/null 2>&1; then
        echo "own package.json"
        return 0
    fi
    if grep -qsE '^prettier[[:space:]]*:' "$dir/package.yaml"; then
        echo "own package.yaml"
        return 0
    fi
    for f in "${CPF_PRETTIER_CONFIGS[@]}"; do
        if [[ -e "$dir/$f" || -L "$dir/$f" ]]; then
            echo "own $f"
            return 0
        fi
    done
    if [[ -f "$dir/.prettierignore" ]]; then
        echo defaults
        return 0
    fi
    # A package one level down finds a config in the root, too.
    for f in "$dir"/package.json "$dir"/*/package.json; do
        if [[ -f "$f" && "$f" != "$dir"/node_modules/* ]] \
            && jq -e '(.devDependencies.prettier // .dependencies.prettier) != null' "$f" >/dev/null 2>&1; then
            echo defaults
            return 0
        fi
    done
    echo none
}

# The project's installed prettier, or an empty line.
cpf_prettier_bin() {
    local dir="$1" root f
    root="$(jq -r '.node.root // "."' "$dir/.cpf/policy.json" 2>/dev/null || echo .)"
    for f in "$dir/$root/node_modules/.bin/prettier" "$dir/node_modules/.bin/prettier"; do
        if [[ -x "$f" ]]; then
            printf '%s/prettier\n' "$(cd -P "$(dirname "$f")" && pwd -P)"
            return 0
        fi
    done
    echo
}

cpf_prettier_print() {
    local dir="$1" rel="$2" file="$3" bin
    cpf_path_in_project "$dir" "$rel" || return 1
    bin="$(cpf_prettier_bin "$dir")"
    [[ -n "$bin" ]] || return 1
    file="$(cd -P "$(dirname "$file")" && pwd -P)/$(basename "$file")"
    cpf_neutral_config prettier "$dir/$rel" "$dir"
    (cd "$dir" && "$bin" ${CPF_NEUTRAL[@]+"${CPF_NEUTRAL[@]}"} --stdin-filepath "$rel" <"$file") 2>/dev/null || return 1
}

cpf_prettier_format() {
    local dir="$1" bin f files=()
    shift
    for f in "$@"; do
        if ! cpf_path_in_project "$dir" "$f" || [[ -L "$dir/$f" ]]; then
            echo "cpf-prettier-config.sh: not a file of the project: $f" >&2
            return 2
        fi
        [[ -f "$dir/$f" ]] && files+=("$f")
    done
    [[ "${#files[@]}" -gt 0 ]] || return 0
    bin="$(cpf_prettier_bin "$dir")"
    if [[ -z "$bin" ]]; then
        echo "prettier is not installed in this project. After installing it, format:"
        printf '  %s\n' "${files[@]}"
        return 0
    fi
    # File by file: whether a config of the repository applies can differ.
    for f in "${files[@]}"; do
        cpf_neutral_config prettier "$dir/$f" "$dir"
        (cd "$dir" && "$bin" ${CPF_NEUTRAL[@]+"${CPF_NEUTRAL[@]}"} --write --ignore-unknown -- "$f") || return
    done
}

usage() {
    echo "usage: cpf-prettier-config.sh find <project_dir> | format <project_dir> <relpath>... | print <project_dir> <relpath> <file>" >&2
    exit 2
}

if [[ "${BASH_SOURCE[0]:-}" == "${0}" ]]; then
    [[ $# -ge 2 ]] || usage
    CMD="$1"
    cpf_require_project_dir cpf-prettier-config.sh "$2" || exit 2
    shift
    case "$CMD" in
        find) [[ $# -eq 1 ]] || usage; cpf_prettier_find "$1" ;;
        format) [[ $# -ge 2 ]] || usage; cpf_prettier_format "$@" ;;
        print) [[ $# -eq 3 && -f "$3" ]] || usage; cpf_prettier_print "$@" ;;
        *) usage ;;
    esac
fi
