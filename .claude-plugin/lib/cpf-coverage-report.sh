#!/usr/bin/env bash
# shellcheck shell=bash
# cpf-coverage-report.sh -- tracked files a linter can check but the
# project's .cpf/policy.json does not cover.
#
# Usage: cpf-coverage-report.sh <project_dir>
#
# For prettier and markdownlint (when the policy has a section for them),
# lists tracked files with an extension the tool handles that the tool's
# include globs do not select and its exclude globs do not name. Excluded
# files are a decision; files that are neither included nor excluded are
# usually coverage lost when the policy replaced an older CI job (for
# example `prettier --check .`). Prints a count per extension, a few
# example paths, and the policy key to extend. Read-only; always exits 0
# unless the arguments are wrong.

set -euo pipefail

PROJECT_DIR="${1:-}"
if [[ -z "$PROJECT_DIR" || ! -d "$PROJECT_DIR" ]]; then
    echo "usage: cpf-coverage-report.sh <project_dir>" >&2
    exit 2
fi
PROJECT_DIR="$(cd -P "$PROJECT_DIR" && pwd)"
POLICY="$PROJECT_DIR/.cpf/policy.json"
if [[ ! -f "$POLICY" ]]; then
    echo "coverage: no .cpf/policy.json; nothing to compare"
    exit 0
fi
if ! git -C "$PROJECT_DIR" rev-parse --git-dir >/dev/null 2>&1; then
    echo "coverage: not a git repository; tracked files unknown"
    exit 0
fi

LIB_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNTIME_LIB="$LIB_DIR/../scaffold/common/.cpf/runtime/lib"
export CPF_PROJECT_ROOT="$PROJECT_DIR" CPF_POLICY_FILE="$POLICY"
# shellcheck source=../scaffold/common/.cpf/runtime/lib/cpf-policy.sh
# shellcheck disable=SC1091
source "$RUNTIME_LIB/cpf-policy.sh"
# shellcheck source=../scaffold/common/.cpf/runtime/lib/cpf-tools.sh
# shellcheck disable=SC1091
source "$RUNTIME_LIB/cpf-tools.sh"
# shellcheck disable=SC2034  # read by cpf_tool_files (sourced)
POLICY_LOADED=1

# Extensions each tool checks.
PRETTIER_EXTS="js jsx mjs cjs ts tsx mts cts css scss less html htm vue json json5 jsonc yaml yml md mdx markdown graphql gql hbs handlebars"
MARKDOWNLINT_EXTS="md markdown"

report() { # <policy key> <exts>
    local tool="$1" exts="$2" f ext covered="" excludes=() g
    cpf_policy_has_section "$tool" || return 0
    while IFS= read -r -d '' f; do covered+="$f"$'\n'; done \
        < <(cd "$PROJECT_DIR" && cpf_tool_files "$tool" --tracked)
    while IFS= read -r g; do [[ -n "$g" ]] && excludes+=("$g"); done \
        < <(cpf_policy_list "$tool" exclude)

    local missed=""
    while IFS= read -r -d '' f; do
        [[ -n "$f" && -f "$PROJECT_DIR/$f" ]] || continue
        [[ "$f" == .cpf/runtime/* ]] && continue
        ext="${f##*.}"
        [[ "$f" == *.* ]] || continue
        [[ " $exts " == *" $ext "* ]] || continue
        cpf_tool_skips_lockfile "$tool" "$f" && continue
        grep -Fxq -- "$f" <<<"$covered" && continue
        if [[ "${#excludes[@]}" -gt 0 ]] && cpf_path_matches_any "$f" "${excludes[@]}"; then
            continue
        fi
        missed+="$f"$'\n'
    done < <(git -C "$PROJECT_DIR" ls-files -z)

    if [[ -z "$missed" ]]; then
        echo "coverage: $tool covers every tracked file it can check (or excludes it)"
        return 0
    fi
    local count by_ext examples
    count="$(printf '%s' "$missed" | grep -c .)"
    by_ext="$(printf '%s' "$missed" | sed -n 's/.*\.\([^./]*\)$/\1/p' | sort | uniq -c \
        | sort -rn | awk '{ printf "%s%s %d", (NR > 1 ? ", " : ""), $2, $1 }')"
    examples="$(printf '%s' "$missed" | head -n 3 | paste -sd ',' - | sed 's/,/, /g')"
    echo "coverage: $tool does not check $count tracked file(s) it supports: $by_ext"
    echo "  examples: $examples"
    echo "  If an earlier CI job checked them, add globs such as \"**/*.<ext>\" to"
    echo "  hooks.$tool.include in .cpf/policy.json; to leave them out on purpose,"
    echo "  add them to hooks.$tool.exclude."
}

report prettier "$PRETTIER_EXTS"
report markdownlint "$MARKDOWNLINT_EXTS"
exit 0
