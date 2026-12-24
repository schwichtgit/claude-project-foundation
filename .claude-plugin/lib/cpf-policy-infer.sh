#!/usr/bin/env bash
# shellcheck shell=bash
# cpf-policy-infer.sh -- synthesize .cpf/policy.json from host lint configs.
#
# Used by init to seed the policy and by the alpha.12 migration guide
# (INFRA-029). Reads the host's existing `.prettierignore`,
# `.markdownlint-cli2.yaml` (else `.markdownlintignore`), and
# `.cpf/shellcheck-excludes.txt` and emits a policy with the same exclude
# lists, so that cpf-generate-configs.sh drops none of the entries. A list
# that does not exist gets the bundled defaults; one that cannot be read
# stops the helper. A project with its own prettier style also gets the
# YAML files cpf owns excluded: they keep cpf's layout.
#
# The include arrays, orchestrator choices, severities, and the verify-
# quality / format-changed / post-edit stanzas are copied from the bundled
# scaffold default because they are not discoverable from the tool configs.
# Taskfile auto-detection (has_taskfile_lint_test) seeds
# verify-quality.orchestrator: task when the host's Taskfile exposes both
# lint and test targets; else none. A summary per field goes to stderr.
#
# Usage (sourced):
#   source cpf-policy-infer.sh
#   cpf_policy_infer <project_dir> <output_path> [--defaults]
#
# Usage (CLI):
#   cpf-policy-infer.sh <project_dir> <output_path> [--defaults|--upgrade]
#
# --upgrade is upgrade's call for a missing policy: it creates none (exit 0)
# when the project has decided against it, which is an alpha.12 migration
# recorded in .specforge-migrations-applied without a policy.
# --defaults ignores the project's lists and takes the bundled ones. An
# existing <output_path> is never replaced.
#
# Exit codes:
#   0  policy synthesized and validated
#   2  usage error (missing args, bad project dir)
#   3  bundled default template not found
#   4  resulting policy failed schema validation
#   5  <output_path> exists, or an ignore list cannot be read
#
# Dependencies: jq, awk, grep. No Python or Node runtime.

set -euo pipefail

CPF_INFER_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=cpf-policy.sh
# shellcheck disable=SC1091
source "$CPF_INFER_LIB_DIR/cpf-policy.sh"
# shellcheck source=cpf-taskfile-detect.sh
# shellcheck disable=SC1091
source "$CPF_INFER_LIB_DIR/cpf-taskfile-detect.sh"
# shellcheck source=cpf-ignore-lists.sh
# shellcheck disable=SC1091
source "$CPF_INFER_LIB_DIR/cpf-ignore-lists.sh"
# shellcheck source=cpf-policy-format.sh
# shellcheck disable=SC1091
source "$CPF_INFER_LIB_DIR/cpf-policy-format.sh"
# shellcheck source=cpf-prettier-config.sh
# shellcheck disable=SC1091
source "$CPF_INFER_LIB_DIR/cpf-prettier-config.sh"

# --- defaults loader --------------------------------------------------------

# Absolute path to the bundled scaffold policy. The migration guide
# resolves this via cpf_resolve_asset, but the infer path needs raw
# JSON access, so we accept the path as an env var or fall back to the
# on-disk bundled copy.
_cpf_infer_default_policy() {
    if [[ -n "${CPF_INFER_DEFAULT_POLICY:-}" && -f "${CPF_INFER_DEFAULT_POLICY}" ]]; then
        printf '%s' "$CPF_INFER_DEFAULT_POLICY"
        return 0
    fi
    local candidate="$CPF_INFER_LIB_DIR/../scaffold/common/.cpf/policy.json"
    if [[ -f "$candidate" ]]; then
        local abs_dir
        abs_dir="$(cd "$(dirname "$candidate")" && pwd)"
        printf '%s/policy.json' "$abs_dir"
        return 0
    fi
    echo "ERROR: bundled default policy not found" >&2
    return 3
}

# --- inference --------------------------------------------------------------

# Build a JSON array string from one-entry-per-line stdin.
_cpf_infer_lines_to_json_array() {
    jq -R -s 'split("\n") | map(select(length > 0))'
}

cpf_policy_infer() {
    local project_dir="${1:-}"
    local output_path="${2:-}" defaults=0
    if [[ $# -lt 2 || $# -gt 3 || -z "$output_path" ]] \
        || [[ "${3:---defaults}" != --defaults && "$3" != --upgrade ]]; then
        echo "Usage: cpf_policy_infer <project_dir> <output_path> [--defaults|--upgrade]" >&2
        return 2
    fi
    [[ "${3:-}" == --defaults ]] && defaults=1
    cpf_require_project_dir cpf-policy-infer.sh "$project_dir" || return 2
    if [[ "${3:-}" == --upgrade ]] && cpf_policy_declined "$project_dir"; then
        echo "policy: none, as the project chose (skip); not created. To create it: /cpf:specforge init"
        return 0
    fi
    if [[ -e "$output_path" || -L "$output_path" ]]; then
        echo "ERROR: $output_path exists; it is never replaced" >&2
        return 5
    fi

    local default_policy
    default_policy="$(_cpf_infer_default_policy)" || return 3

    # --- the three exclude lists: the project's own, else the bundled ones
    local prettier_source="bundled defaults" markdown_source="bundled defaults"
    local shellcheck_source="bundled defaults"
    local prettier_json markdown_json shellcheck_json lines own other
    prettier_json="$(jq -c '.hooks.prettier.exclude' "$default_policy")"
    markdown_json="$(jq -c '.hooks.markdownlint.exclude' "$default_policy")"
    shellcheck_json="$(jq -c '.hooks.shellcheck.exclude' "$default_policy")"
    if [[ "$defaults" -eq 0 ]]; then
        if [[ -f "$project_dir/.prettierignore" ]]; then
            prettier_source=".prettierignore"
            prettier_json="$(cpf_ignore_lines "$project_dir/.prettierignore" \
                | _cpf_infer_lines_to_json_array)"
        fi
        if [[ -f "$project_dir/.markdownlint-cli2.yaml" ]]; then
            markdown_source=".markdownlint-cli2.yaml"
            if ! lines="$(cpf_ignore_markdownlint "$project_dir/.markdownlint-cli2.yaml")"; then
                echo "ERROR: cannot read ignores: in .markdownlint-cli2.yaml;" \
                    "write it as a plain list, one \"- 'glob'\" per line" >&2
                return 5
            fi
            markdown_json="$(_cpf_infer_lines_to_json_array <<<"$lines")"
        elif other="$(cpf_other_markdownlint_config "$project_dir")"; then
            markdown_source="bundled defaults ($other stays as it is; its own ignores still apply)"
        elif [[ -f "$project_dir/.markdownlintignore" ]]; then
            markdown_source=".markdownlintignore"
            if ! lines="$(cpf_ignore_markdownlintignore "$project_dir/.markdownlintignore")"; then
                echo "ERROR: .markdownlintignore has a negated entry (!), which" \
                    "markdownlint-cli2 cannot express; remove it first" >&2
                return 5
            fi
            markdown_json="$(_cpf_infer_lines_to_json_array <<<"$lines")"
        fi
        if [[ -f "$project_dir/.cpf/shellcheck-excludes.txt" ]]; then
            shellcheck_source=".cpf/shellcheck-excludes.txt"
            shellcheck_json="$(cpf_ignore_lines "$project_dir/.cpf/shellcheck-excludes.txt" \
                | _cpf_infer_lines_to_json_array)"
        fi
    fi
    # cpf's own YAML cannot follow another prettier style: reformatted, it
    # would count as locally edited at the next upgrade. The baseline copies
    # in .cpf/upstream-cache/ are the same files.
    own="$(cpf_prettier_find "$project_dir")"
    if [[ "$own" != none ]] && ! cmp -s "$project_dir/.prettierrc.json" \
        "$CPF_INFER_LIB_DIR/../scaffold/common/.prettierrc.json"; then
        prettier_source="$prettier_source, plus the YAML files cpf owns (the project has its own prettier style)"
        prettier_json="$(jq -c --argjson have "$prettier_json" '
            $have + ([(.tiers.overwrite[] | select(test("[.]ya?ml$"))), ".cpf/upstream-cache/**"] - $have)' \
            "$CPF_INFER_LIB_DIR/../upgrade-tiers.json")"
    fi

    # --- verify-quality.orchestrator
    local orchestrator="none"
    if has_taskfile_lint_test "$project_dir"; then
        orchestrator="task"
    fi

    # --- assemble policy
    # Start from bundled default, override three exclude arrays and the
    # verify-quality orchestrator. Everything else (includes, severities,
    # on_missing_*, formatters) stays at bundled defaults.
    local stage_dir
    stage_dir="$(mktemp -d 2>/dev/null || mktemp -d -t 'cpf-infer')"
    # shellcheck disable=SC2064
    trap "rm -rf '$stage_dir'" RETURN

    local stage_policy="$stage_dir/policy.json"
    jq \
        --argjson prettier "$prettier_json" \
        --argjson markdown "$markdown_json" \
        --argjson shellcheck "$shellcheck_json" \
        --arg orch "$orchestrator" \
        '.hooks.prettier.exclude = $prettier
        | .hooks.markdownlint.exclude = $markdown
        | .hooks.shellcheck.exclude = $shellcheck
        | .hooks["verify-quality"].orchestrator = $orch' \
        "$default_policy" | cpf_policy_format >"$stage_policy"

    # Validate before writing to host.
    if ! cpf_validate_policy "$stage_policy"; then
        return 4
    fi

    # Surface a per-field summary on stderr so the operator can see what
    # was inferred vs. what was left at defaults.
    {
        echo "cpf-policy-infer: synthesized policy at $output_path"
        printf '  prettier.exclude       <- %s\n' "$prettier_source"
        printf '  markdownlint.exclude   <- %s\n' "$markdown_source"
        printf '  shellcheck.exclude     <- %s\n' "$shellcheck_source"
        printf '  verify-quality.orchestrator = %s (taskfile lint+test: %s)\n' \
            "$orchestrator" \
            "$(has_taskfile_lint_test "$project_dir" && echo present || echo absent)"
    } >&2

    mkdir -p "$(dirname "$output_path")"
    cat "$stage_policy" >"$output_path"
    return 0
}

if [[ "${BASH_SOURCE[0]:-}" == "${0}" ]]; then
    cpf_policy_infer "$@"
fi
