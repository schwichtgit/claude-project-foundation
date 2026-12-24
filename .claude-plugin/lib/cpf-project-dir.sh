# shellcheck shell=bash
# cpf-project-dir.sh -- checks on the project directory and on the paths
# the other helpers write. Sourced, never executed.
#
# The helpers get the project directory as an argument, and an unset
# variable in the calling command makes that argument empty. An empty
# directory must stop the helper: "" + "/.cpf/..." is a path in the file
# system root.

# cpf_require_project_dir <caller> <dir>: 0, or 2 with the reason on stderr.
cpf_require_project_dir() {
    local caller="$1" dir="${2:-}"
    if [[ -z "$dir" ]]; then
        echo "$caller: the project directory is empty; pass its absolute path" >&2
        return 2
    fi
    if [[ ! -d "$dir" ]]; then
        echo "$caller: project directory not found: $dir" >&2
        return 2
    fi
    if [[ "$(cd -P -- "$dir" 2>/dev/null && pwd -P)" == / ]]; then
        echo "$caller: refusing to use / as the project directory" >&2
        return 2
    fi
}

# cpf_path_in_project <project_dir> <relpath>: 0 when a file written at
# <relpath> lands inside the project. Rejects absolute paths, "..", and a
# parent directory that is a symlink out of the project.
cpf_path_in_project() {
    local root dir real
    case "/$2/" in
        *"/../"* | "//"*) return 1 ;;
    esac
    root="$(cd -P -- "$1" && pwd -P)" || return 1
    dir="$1/$2"
    dir="${dir%/*}"
    # The part of the path that exists decides where it leads.
    while [[ ! -d "$dir" ]]; do
        [[ -e "$dir" || -L "$dir" ]] && return 1
        dir="${dir%/*}"
    done
    real="$(cd -P -- "$dir" && pwd -P)" || return 1
    [[ "$real" == "$root" || "$real" == "$root"/* ]]
}

# cpf_file_in_project <project_dir> <relpath>: cpf_path_in_project, and
# <relpath> itself is not a directory or a symlink. The generated configs
# are written in place, which would follow a link.
cpf_file_in_project() {
    cpf_path_in_project "$1" "$2" && [[ ! -L "$1/$2" && ! -d "$1/$2" ]]
}

# cpf_policy_declined <project_dir>: 0 when the project has decided to have no
# .cpf/policy.json: the alpha.12 migration, which asks, is recorded as done
# and there is none (the answer was "skip", or the file was removed since).
cpf_policy_declined() {
    [[ ! -e "$1/.cpf/policy.json" && ! -L "$1/.cpf/policy.json" ]] \
        && grep -qsFx 0.1.0-alpha.12 "$1/.specforge-migrations-applied"
}
