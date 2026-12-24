#!/usr/bin/env bash
# shellcheck shell=bash
# cpf-python-tools.sh -- Python linters the project uses and CI cannot find.
#
# The CI templates create Python environments from a uv.lock, and take tools
# from the mise config. Nothing else: requirements files, extras, dependency
# groups, Poetry, PDM and Pipenv are not installed. A project that names
# ruff or black only there passes on a machine with a .venv and fails in CI
# (or is not checked there, with "on_missing_runner": "warn").
#
# Usage:
#   cpf-python-tools.sh <project_dir>
#
# Prints the tools, where each is named, and the ways out. Writes nothing.
# Only ruff and black: CI runs no other Python tool by itself (mypy and
# pytest run in the Stop hook).
#
# Exit codes: 0 none; 1 there are some; 2 usage error.

set -euo pipefail

CPF_PT_LIB_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=cpf-project-dir.sh
# shellcheck disable=SC1091
source "$CPF_PT_LIB_DIR/cpf-project-dir.sh"

if [[ $# -ne 1 ]]; then
    echo "usage: cpf-python-tools.sh <project_dir>" >&2
    exit 2
fi
cpf_require_project_dir cpf-python-tools.sh "$1" || exit 2
DIR="$(cd -P -- "$1" && pwd -P)"
unset CPF_POLICY_FILE CLAUDE_PROJECT_DIR
export CPF_PROJECT_ROOT="$DIR"
# The runtime's own view of uv.lock and the mise config.
# shellcheck source=../scaffold/common/.cpf/runtime/lib/cpf-tools.sh
# shellcheck disable=SC1091
source "$CPF_PT_LIB_DIR/../scaffold/common/.cpf/runtime/lib/cpf-tools.sh"

files() { git -C "$DIR" ls-files -z --cached --others --exclude-standard -- "$@" 2>/dev/null || true; }

if [[ -z "$(files '*.py' '*.pyi' | tr -d '\0' | head -c 1)" ]]; then
    echo "Python linters: no Python files."
    exit 0
fi

# names <file> <tool>: does the file name the tool? Comments do not count,
# and a longer name (ruff-lsp) is another package.
names() {
    grep -qE "(^|[^A-Za-z0-9_.-]|tool\\.)$2([^A-Za-z0-9_-]|\$)" \
        <<<"$(sed -E -e 's/(^|[[:space:]])#.*$//' -e '/^[[:space:]]*(name|description)[[:space:]]*=/d' "$1")"
}

found=""
while IFS= read -r -d '' f; do
    [[ -f "$DIR/$f" ]] || continue
    sub="$(dirname "$f")"
    # requirements/dev.txt belongs to the directory above.
    [[ "$f" == */requirements/*.txt || "$f" == requirements/*.txt ]] && sub="$(dirname "$sub")"
    lock="$(cpf_uv_lock_dir "$DIR/$sub")"
    for tool in ruff black; do
        case "$f" in
            *ruff.toml) [[ "$tool" == ruff ]] || continue ;;
            *) names "$DIR/$f" "$tool" || continue ;;
        esac
        if [[ -n "$lock" && -n "$(cpf_uv_lock_version "$tool" "$lock/uv.lock")" ]]; then continue; fi
        if cpf_mise_declares "$tool"; then continue; fi
        found+="  - $tool ($f)"$'\n'
    done
done < <(files pyproject.toml '*/pyproject.toml' 'requirements*.txt' '*/requirements*.txt' \
    'requirements/*.txt' '*/requirements/*.txt' Pipfile '*/Pipfile' \
    ruff.toml '*/ruff.toml' .ruff.toml '*/.ruff.toml')

if [[ -z "$found" ]]; then
    echo "Python linters: none that CI cannot find."
    exit 0
fi
cat <<TEXT
CI cannot find these Python linters. It installs them only from a uv.lock or the mise config, and a .venv on this machine does not help it:
$(LC_ALL=C sort -u <<<"${found%$'\n'}")
With "on_missing_runner": "fail" the checks fail in CI for that. Ways out:
  - commit a uv.lock that lists them (uv add --dev <tool>), or pin them in the mise config;
  - on GitLab and Jenkins, a step of your own that creates .venv before the checks run (cpf's CI guide has it). On GitHub there is no place for one: the job is in cpf's own workflow file;
  - "on_missing_runner": "warn" in .cpf/policy.json: CI then passes with a warning, without checking those files.
TEXT
exit 1
