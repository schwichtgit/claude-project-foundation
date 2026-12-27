#!/usr/bin/env bash
# shellcheck shell=bash
# cpf-generate-configs.sh -- emit lint config files from .cpf/policy.json
#
# Reads .cpf/policy.json and writes three artifacts, each only when its
# entries change (an unchanged file keeps its mtime for CI caches):
#
#   <project>/.prettierignore
#   <project>/.markdownlint-cli2.yaml
#   <project>/.cpf/shellcheck-excludes.txt
#
# Sources from policy:
#   .hooks.prettier.exclude[]     -> body of .prettierignore
#   .hooks.markdownlint.exclude[] -> ignores: block of .markdownlint-cli2.yaml
#   .hooks.shellcheck.exclude[]   -> lines of .cpf/shellcheck-excludes.txt
#
# Usage:
#   cpf-generate-configs.sh [--project-dir <path>] [--diff] [--drop-ignores]
#
#   --diff          print what would change as a unified diff; write nothing
#   --drop-ignores  allow the run to remove ignore entries (see below)
#
# The project's own ignore lists are never lost silently:
#   - A file that already holds exactly the policy's entries is left alone,
#     comments and layout included.
#   - When a file has entries the policy lacks (added by hand, or removed
#     from the policy), nothing is written and the exit code is 6. Either
#     add them to hooks.<tool>.exclude, or rerun with --drop-ignores.
#   - No .markdownlint-cli2.yaml is created next to a markdownlint-cli2
#     config in another format.
#   - A list that cannot be read, a symlink or a directory is refused.
#
# Project dir resolution: --project-dir flag, else $CLAUDE_PROJECT_DIR, else
# git toplevel, else $PWD. Policy file is read via cpf_policy_file from
# cpf-policy.sh (honors $CPF_POLICY_FILE override). All three outputs are
# written into the resolved project dir.
#
# Option A fragility: the .prettierignore preamble comments and three-group
# split (indexes 0..2 = "Generated/working files", index 3 = "License",
# indexes 4..5 = "Git hooks"), and the .markdownlint-cli2.yaml `config:`
# block (MD013/MD033/MD041/MD024 with values matching the bundled scaffold)
# are hardcoded. Drifting the bundled policy.json's prettier exclude list
# from the 6-entry shape will silently misgroup. The alternative would be
# to extend the policy schema with metadata about groups and lint rules;
# that is out of scope for INFRA-018.
#
# A project that answered "skip" to the policy question (upgrade) has none:
# nothing is generated, exit 0. Otherwise exits nonzero on missing policy,
# malformed JSON, or schema violation.
# Each output is computed in a temp directory; the project is written only
# after all three pass generation.

set -euo pipefail

CPF_GEN_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=cpf-policy.sh
# shellcheck disable=SC1091
source "$CPF_GEN_LIB_DIR/cpf-policy.sh"
# shellcheck source=cpf-project-dir.sh
# shellcheck disable=SC1091
source "$CPF_GEN_LIB_DIR/cpf-project-dir.sh"
# shellcheck source=cpf-ignore-lists.sh
# shellcheck disable=SC1091
source "$CPF_GEN_LIB_DIR/cpf-ignore-lists.sh"

cpf_generate_configs() {
    local project_dir="" show_diff=0 drop=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --project-dir)
                project_dir="${2:-}"
                cpf_require_project_dir cpf-generate-configs.sh "$project_dir" || return 2
                shift 2
                ;;
            --project-dir=*)
                project_dir="${1#--project-dir=}"
                cpf_require_project_dir cpf-generate-configs.sh "$project_dir" || return 2
                shift
                ;;
            --diff)
                show_diff=1
                shift
                ;;
            --drop-ignores)
                drop=1
                shift
                ;;
            -h | --help)
                cat <<'USAGE'
Usage: cpf-generate-configs.sh [--project-dir <path>] [--diff] [--drop-ignores]

Reads .cpf/policy.json and writes:
  <project>/.prettierignore
  <project>/.markdownlint-cli2.yaml
  <project>/.cpf/shellcheck-excludes.txt
--diff prints the changes instead; --drop-ignores allows removing entries
that these files have and the policy lacks.
USAGE
                return 0
                ;;
            *)
                echo "ERROR: unknown argument: $1" >&2
                return 2
                ;;
        esac
    done

    if [[ -z "$project_dir" ]]; then
        project_dir="${CLAUDE_PROJECT_DIR:-}"
    fi
    if [[ -z "$project_dir" ]]; then
        project_dir="$(git rev-parse --show-toplevel 2>/dev/null || echo "$PWD")"
    fi
    cpf_require_project_dir cpf-generate-configs.sh "$project_dir" || return 2

    # Resolve policy file. cpf_policy_file honors $CPF_POLICY_FILE first, else
    # $CLAUDE_PROJECT_DIR/.cpf/policy.json, else git-root/.cpf/policy.json.
    # Override $CLAUDE_PROJECT_DIR for this call so a --project-dir caller
    # picks up the project's policy without the env var being set globally.
    local policy_file
    policy_file="$(CLAUDE_PROJECT_DIR="$project_dir" cpf_policy_file)"
    if [[ ! -f "$policy_file" && -z "${CPF_POLICY_FILE:-}" ]] && cpf_policy_declined "$project_dir"; then
        echo "no .cpf/policy.json, as the project chose (skip): nothing to generate; its own lint configs stay as they are"
        return 0
    fi
    if [[ ! -f "$policy_file" ]]; then
        echo "ERROR: policy file not found: $policy_file" >&2
        return 3
    fi

    # Validate JSON + schema before reading any field. Any failure here
    # exits with a readable message and leaves no half-generated outputs.
    if ! cpf_validate_policy "$policy_file"; then
        return 4
    fi

    # Stage all three outputs in a temp dir; move into place only after
    # every generation step succeeds. Atomic from the host's perspective.
    local stage
    stage="$(mktemp -d 2>/dev/null || mktemp -d -t 'cpf-gen')"
    # shellcheck disable=SC2064
    trap "rm -rf '$stage'" RETURN

    # A tool whose section is absent from the policy is not managed by
    # cpf: its config file is left exactly as the host has it. Emptying a
    # host's .prettierignore because the policy only configures
    # verify-quality would silently widen that tool's scope.
    local tool rel dest other lost="" changed=() kept removed
    mkdir -p "$stage/.cpf"
    for tool in prettier markdownlint shellcheck; do
        _cpf_gen_has_section "$policy_file" "$tool" || continue
        case "$tool" in
            prettier) rel=.prettierignore ;;
            markdownlint) rel=.markdownlint-cli2.yaml ;;
            shellcheck) rel=.cpf/shellcheck-excludes.txt ;;
        esac
        dest="$project_dir/$rel"
        if ! cpf_file_in_project "$project_dir" "$rel"; then
            echo "ERROR: $rel is a directory, a symlink, or outside the project; nothing written" >&2
            return 5
        fi
        if [[ "$tool" == markdownlint && ! -e "$dest" ]] \
            && other="$(cpf_other_markdownlint_config "$project_dir")"; then
            echo "note: the project has $other; no $rel written" >&2
            continue
        fi
        # Braces ({a,b}) are expanded for .prettierignore, whose syntax has
        # none, and the shellcheck list. markdownlint-cli2 knows them: its
        # list stays as the project writes it.
        if [[ "$tool" == markdownlint ]]; then
            jq -r '.hooks.markdownlint.exclude // [] | .[]' "$policy_file" >"$stage/want"
        else
            CPF_POLICY_FILE="$policy_file" cpf_policy_list "$tool" exclude >"$stage/want"
        fi
        if ! _cpf_gen_entries "$tool" "$dest" >"$stage/have"; then
            echo "ERROR: cannot read ignores: in $rel; write it as a plain list," \
                "one \"- 'glob'\" per line; nothing written" >&2
            return 5
        fi
        if [[ -f "$dest" ]] && cmp -s "$stage/have" "$stage/want"; then
            continue
        fi
        if ! "_cpf_gen_$tool" "$policy_file" "$dest" "$stage" >"$stage/$rel"; then
            echo "ERROR: failed to generate $rel" >&2
            return 5
        fi
        if [[ -f "$dest" ]] && cmp -s "$stage/$rel" "$dest"; then
            continue
        fi
        changed+=("$rel")
        removed="$(grep -Fxv -f "$stage/want" "$stage/have" || true)"
        # grep -f with an empty pattern file: GNU matches nothing, others
        # differ.
        [[ -s "$stage/want" ]] || removed="$(cat "$stage/have")"
        while IFS= read -r kept; do
            [[ -z "$kept" ]] || lost+="  $rel: $kept (hooks.$tool.exclude)"$'\n'
        done <<<"$removed"
    done

    if [[ -n "$lost" ]]; then
        echo "Entries the project ignores and .cpf/policy.json does not:" >&2
        printf '%s' "$lost" >&2
    fi
    [[ "${#changed[@]}" -gt 0 ]] || return 0
    if [[ "$show_diff" -eq 1 ]]; then
        for rel in "${changed[@]}"; do
            dest="$project_dir/$rel"
            [[ -f "$dest" ]] || dest=/dev/null
            diff -u "$dest" "$stage/$rel" || [[ $? -eq 1 ]]
        done
        return 0
    fi
    if [[ -n "$lost" && "$drop" -eq 0 ]]; then
        echo "ERROR: nothing written. Add the entries to the policy, or rerun with" \
            "--drop-ignores to remove them." >&2
        return 6
    fi
    for rel in "${changed[@]}"; do
        mkdir -p "$(dirname "$project_dir/$rel")"
        # In place, so the file keeps its mode.
        cat "$stage/$rel" >"$project_dir/$rel"
        echo "wrote $rel"
    done
}

# --- internal helpers -------------------------------------------------------

# The entries <file> has now; nothing when it does not exist.
_cpf_gen_entries() {
    case "$1" in
        markdownlint) cpf_ignore_markdownlint "$2" ;;
        *) cpf_ignore_lines "$2" ;;
    esac
}

# Each generator gets <policy file> <existing file> <stage dir>; the stage
# dir holds the entries the policy wants (want) and the file has (have).

# Entries the policy has in addition go to the end of the existing file,
# whose comments stay. Any other change writes the file anew.
# Group split (Option A): for the bundled 6-entry prettier exclude list,
# 0..2 are generated/working files, 3 is LICENSE, 4..5 are git hooks. If
# the list is shorter, missing groups are simply omitted.
_cpf_gen_prettier() {
    local existing="$2" stage="$3" n
    if [[ -s "$existing" ]]; then
        n="$(grep -c '' "$stage/have" || true)"
        # Not head -n 0: BSD head rejects it.
        if [[ "$n" -eq 0 ]] || head -n "$n" "$stage/want" | cmp -s - "$stage/have"; then
            cat "$existing"
            [[ -z "$(tail -c 1 "$existing")" ]] || echo
            tail -n "+$((n + 1))" "$stage/want"
            return 0
        fi
    fi
    local g1 g2 g3
    g1="$(sed -n '1,3p' "$stage/want")"
    g2="$(sed -n '4p' "$stage/want")"
    g3="$(sed -n '5,$p' "$stage/want")"

    if [[ -n "$g1" ]]; then
        printf '# Generated/working files\n'
        printf '%s\n' "$g1"
        printf '\n'
    fi
    if [[ -n "$g2" ]]; then
        printf '# License (formatting is legally significant)\n'
        printf '%s\n' "$g2"
        printf '\n'
    fi
    if [[ -n "$g3" ]]; then
        printf '# Git hooks (no extension -- Prettier cannot determine parser)\n'
        printf '%s\n' "$g3"
    fi
}

# Return 0 if the policy declares a hooks.<tool> section.
_cpf_gen_has_section() {
    local file="$1" tool="$2"
    jq -e --arg t "$tool" '.hooks | has($t)' "$file" >/dev/null 2>&1
}

# Emit .markdownlint-cli2.yaml. The policy owns only the `ignores:` list.
# When the host already has the file, everything else in it (the
# `config:` rule block, other keys, comments) is preserved and only the
# top-level `ignores:` block is replaced. Without a host file, the
# bundled rule block is used as the starting point.
_cpf_gen_markdownlint() {
    local file="$1" existing="$2"
    local entries
    entries="$(jq -r '.hooks.markdownlint.exclude // [] | .[]' "$file" \
        | while IFS= read -r entry; do
            _cpf_yaml_single_quote "$entry"
        done)"

    if [[ -n "$existing" && -f "$existing" ]]; then
        _cpf_gen_replace_ignores "$existing" "$entries"
        return
    fi

    cat <<'HEADER'
config:
  MD013:
    line_length: 80
    tables: false
    code_blocks: false
  MD033: false
  MD041: false
  MD024:
    siblings_only: true

ignores:
HEADER
    [[ -n "$entries" ]] && printf '%s\n' "$entries"
    return 0
}

# Put the pre-rendered entry lines in place of the top-level `ignores:`
# list of an existing YAML file; the key line keeps its quotes and its
# anchor. Where the list starts and ends comes from cpf_ignore_markdownlint,
# which accepts only layouts it can read completely. If the file has no
# top-level `ignores:` key, one is appended.
_cpf_gen_replace_ignores() {
    local existing="$1" entries="$2" range first last anchor
    range="$(cpf_ignore_markdownlint "$existing" lines)" || return 1
    first="${range% *}"
    last="${range#* }"
    if [[ -n "$first" ]]; then
        # An anchor other keys refer to: they would change with the list.
        anchor="$(sed -n "${first}s/^[^:]*:[[:space:]]*&\([^[:space:]]*\).*/\1/p" "$existing" | tr -d '\r')"
        if [[ -n "$anchor" ]] && grep -qF -- "*$anchor" "$existing"; then
            echo "ERROR: other keys of .markdownlint-cli2.yaml use the ignores: list (*$anchor);" \
                "give them a copy first" >&2
            return 1
        fi
    fi
    ENTRIES="$entries" awk -v first="${first:-0}" -v last="${last:-0}" '
        function put(line) { print line eol }
        function put_entries(   n, i, e) {
            n = (ENVIRON["ENTRIES"] == "") ? 0 : split(ENVIRON["ENTRIES"], e, "\n")
            for (i = 1; i <= n; i++) put(e[i])
        }
        NR == 1 && /\r$/ { eol = "\r" }
        NR == first {
            key = $0
            sub(/\r$/, "", key)
            sub(/:.*$/, ":", key)
            rest = substr($0, length(key) + 1)
            sub(/\r$/, "", rest)
            if (match(rest, /^[ \t]*&[^ \t]+/)) {
                rest = substr(rest, 1, RLENGTH)
                sub(/^[ \t]*/, " ", rest)
                key = key rest
            }
            put(key)
            put_entries()
        }
        NR >= first && NR <= last { next }
        { print }
        END {
            if (!first) {
                put("")
                put("ignores:")
                put_entries()
            }
        }
    ' "$existing"
}

_cpf_yaml_single_quote() {
    local s="$1" q="'"
    # YAML 1.2 single-quoted style: literal except '' which encodes '.
    # Not \' in the replacement: bash 3.2 keeps the backslash.
    s="${s//$q/$q$q}"
    printf "  - '%s'\n" "$s"
}

_cpf_gen_shellcheck() {
    cat "$3/want"
}

if [[ "${BASH_SOURCE[0]:-}" == "${0}" ]]; then
    cpf_generate_configs "$@"
fi
