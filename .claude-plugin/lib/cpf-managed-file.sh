#!/usr/bin/env bash
# shellcheck shell=bash
# cpf-managed-file.sh -- upgrade overwrite-tier files without clobbering
# local edits.
#
# The overwrite tier (git hooks, install-hooks.sh, doctor.sh, ci-base
# workflows) is plugin-owned, but hosts do edit these files (pinned action
# SHAs, extra CI lanes, local hook fixes). Upgrade must never silently
# discard such edits. Each managed file keeps the last version cpf
# projected at .cpf/upstream-cache/<relpath>; comparing the host copy to
# that baseline tells an untouched file from a locally edited one.
#
# Usage (executable CLI):
#   cpf-managed-file.sh status <project_dir> <relpath> <new_file>
#   cpf-managed-file.sh apply  <project_dir> <relpath> <new_file>
#   cpf-managed-file.sh accept <project_dir> <relpath> <new_file>
#   cpf-managed-file.sh keep   <project_dir> <relpath> <new_file>
#   cpf-managed-file.sh adopt  <project_dir> <relpath> <legacy_relpath>
#
# status prints one word on stdout:
#   missing   host file does not exist
#   current   host file already equals the new version
#   clean     host equals the cached baseline (not edited since cpf
#             projected it) and differs from the new version
#   unchanged host edited locally, but upstream has not changed since
#             the cached baseline: nothing new to take, nothing to ask
#   modified  host differs from the cached baseline (edited locally)
#             and upstream has a new version
#   unknown   no baseline cached, host differs from the new version, and
#             host matches no released version (edited locally before
#             this mechanism existed)
#   symlink   host is a symlink whose content differs from the new version
#             (or that leads nowhere): replacing it is the project's call
#   blocked   nothing can be written: a directory is in the way, or the path
#             leaves the project. The reason is on stderr.
#
# Without a cached baseline, a host file whose sha256 matches any version
# cpf has released for that path (lib/cpf-known-upstream.json) was never
# edited, so it reports `clean` and is upgraded without prompting.
#
# apply    missing|current|clean: host := new, cache := new.
#          Restores a lost executable bit. unchanged: no-op. Exits 3 for
#          every other state without touching anything.
# accept   host := new, cache := new, pending removed. Discards local edits
#          and replaces a symlink with a file; only on explicit user choice.
#          Exits 3 for blocked.
# keep     host unchanged; new version written to .cpf/pending/<relpath>
#          for a manual merge; cache := new so the next upgrade compares
#          against the version the user has now seen.
# adopt    the file moved (upgrade-tiers.json relocations). If <relpath>
#          is missing and <legacy_relpath> exists, copy the host's legacy
#          file to <relpath> so local edits move with it; the normal
#          status/apply/keep flow then runs on the new path. The legacy
#          file is left in place (no longer used by cpf) for the user to
#          remove. A legacy file that never was cpf's (no released version,
#          no cpf header) is the project's own and is left alone ("own:").
#
# Exit codes: 0 ok, 1 write failed, 2 usage error, 3 apply or accept refused.

CPF_MF_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CPF_MF_KNOWN="${CPF_MF_KNOWN:-$CPF_MF_LIB_DIR/cpf-known-upstream.json}"
# shellcheck source=cpf-project-dir.sh
# shellcheck disable=SC1091
source "$CPF_MF_LIB_DIR/cpf-project-dir.sh"

_cpf_mf_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d' ' -f1
    else
        shasum -a 256 "$1" | cut -d' ' -f1
    fi
}

# Return 0 if <file> equals a released version of <relpath>.
_cpf_mf_is_known_upstream() {
    local rel="$1" file="$2" sum
    [[ -f "$CPF_MF_KNOWN" ]] || return 1
    sum="$(_cpf_mf_sha256 "$file")"
    jq -e --arg p "$rel" --arg s "$sum" '(.[$p] // []) | index($s) != null' \
        "$CPF_MF_KNOWN" >/dev/null 2>&1
}

_cpf_mf_paths() {
    local project_dir="$1" rel="$2"
    MF_HOST="$project_dir/$rel"
    MF_CACHE="$project_dir/.cpf/upstream-cache/$rel"
    MF_PENDING="$project_dir/.cpf/pending/$rel"
}

# Copy src over dest, creating parents; dest is executable when src is, and
# otherwise has the mode of any new file (src may come from a read-only
# plugin directory). Replaces a symlink, never writes into a directory.
_cpf_mf_install() {
    local src="$1" dest="$2" tmp="$2.cpf-tmp.$$"
    if [[ -d "$dest" ]]; then
        echo "cpf-managed-file.sh: $dest is a directory" >&2
        return 1
    fi
    mkdir -p "$(dirname "$dest")" || return 1
    if cat "$src" >"$tmp" && { [[ ! -x "$src" ]] || chmod +x "$tmp"; } && mv -f "$tmp" "$dest"; then
        return 0
    fi
    rm -f "$tmp"
    echo "cpf-managed-file.sh: cannot write $dest" >&2
    return 1
}

cpf_mf_status() {
    local project_dir="$1" rel="$2" new="$3"
    _cpf_mf_paths "$project_dir" "$rel"
    if ! cpf_path_in_project "$project_dir" "$rel"; then
        echo "$rel: the path leaves the project, or a file is where a directory should be" >&2
        echo blocked
    elif [[ -e "$MF_HOST" && ! -f "$MF_HOST" ]]; then
        echo "$rel: not a regular file; move it away first" >&2
        echo blocked
    elif [[ ! -e "$MF_HOST" && ! -L "$MF_HOST" ]]; then
        echo missing
    elif cmp -s "$MF_HOST" "$new"; then
        echo current
    elif [[ -L "$MF_HOST" ]]; then
        if [[ -f "$MF_CACHE" ]] && cmp -s "$MF_CACHE" "$new"; then
            echo unchanged
        else
            echo symlink
        fi
    elif [[ ! -f "$MF_CACHE" ]]; then
        if _cpf_mf_is_known_upstream "$rel" "$MF_HOST"; then
            echo clean
        else
            echo unknown
        fi
    elif cmp -s "$MF_HOST" "$MF_CACHE" || _cpf_mf_is_known_upstream "$rel" "$MF_HOST"; then
        echo clean
    elif cmp -s "$MF_CACHE" "$new"; then
        echo unchanged
    else
        echo modified
    fi
}

cpf_mf_apply() {
    local project_dir="$1" rel="$2" new="$3" state
    state="$(cpf_mf_status "$project_dir" "$rel" "$new")"
    case "$state" in
        missing | current | clean)
            _cpf_mf_paths "$project_dir" "$rel"
            if ! cmp -s "$MF_HOST" "$new" 2>/dev/null; then
                _cpf_mf_install "$new" "$MF_HOST" || return 1
            elif [[ -x "$new" && ! -x "$MF_HOST" ]]; then
                chmod +x "$MF_HOST" || return 1
                echo "restored the executable bit: $rel"
            fi
            _cpf_mf_install "$new" "$MF_CACHE" || return 1
            rm -f "$MF_PENDING"
            echo "$state: $rel"
            ;;
        unchanged)
            echo "unchanged: $rel (local edits kept; no new upstream version)"
            ;;
        blocked)
            echo "refused: $rel cannot be written (blocked)" >&2
            return 3
            ;;
        *)
            echo "refused: $rel has local changes ($state); choose accept or keep" >&2
            return 3
            ;;
    esac
}

cpf_mf_accept() {
    local project_dir="$1" rel="$2" new="$3" link=""
    if [[ "$(cpf_mf_status "$project_dir" "$rel" "$new")" == blocked ]]; then
        echo "refused: $rel cannot be written (blocked)" >&2
        return 3
    fi
    _cpf_mf_paths "$project_dir" "$rel"
    [[ -L "$MF_HOST" ]] && link="; it was a symlink to $(readlink "$MF_HOST")"
    _cpf_mf_install "$new" "$MF_HOST" || return 1
    _cpf_mf_install "$new" "$MF_CACHE" || return 1
    rm -f "$MF_PENDING"
    echo "replaced: $rel (local changes discarded$link)"
}

cpf_mf_keep() {
    local project_dir="$1" rel="$2" new="$3"
    _cpf_mf_paths "$project_dir" "$rel"
    _cpf_mf_install "$new" "$MF_PENDING" || return 1
    # Merge aids only: keep them out of commits and out of lint scope
    # without touching the project's own .gitignore.
    [[ -f "$project_dir/.cpf/pending/.gitignore" ]] \
        || printf '*\n' >"$project_dir/.cpf/pending/.gitignore"
    _cpf_mf_install "$new" "$MF_CACHE" || return 1
    echo "kept: $rel (upstream version at .cpf/pending/$rel;" \
        "merge with: diff -u $rel .cpf/pending/$rel)"
}

# Return 0 when <file> is, or was edited from, a cpf version of <relpath>.
# Every release has the header line below in that file.
_cpf_mf_is_ours() {
    local rel="$1" file="$2" header=""
    _cpf_mf_is_known_upstream "$rel" "$file" && return 0
    case "$rel" in
        */hooks/pre-commit) header="# Checks staged files for forbidden files, secrets, and lint issues." ;;
        */hooks/commit-msg) header="# Validates commit message format, blocks AI-isms, emoji, and bad patterns." ;;
        */install-hooks.sh) header="# Install git hooks and make Claude Code hooks executable." ;;
        */doctor.sh) header="# specforge doctor -- validate local dev environment against tool requirements" ;;
        *) return 1 ;;
    esac
    grep -qF -- "$header" "$file"
}

cpf_mf_adopt() {
    local project_dir="$1" rel="$2" legacy="$3"
    _cpf_mf_paths "$project_dir" "$rel"
    local legacy_path="$project_dir/$legacy"
    [[ -f "$legacy_path" ]] || return 0
    if ! _cpf_mf_is_ours "$rel" "$legacy_path"; then
        echo "own: $legacy is not a cpf file; left alone"
        return 0
    fi
    if [[ -e "$MF_HOST" || -L "$MF_HOST" ]]; then
        # Adopted by an earlier upgrade. Say it every time: a dead copy
        # keeps failing the project's linters and looks like cpf's own.
        echo "leftover: $legacy (cpf uses $rel; remove $legacy unless" \
            "something of yours still calls it)"
        return 0
    fi
    if ! cpf_path_in_project "$project_dir" "$rel"; then
        echo "refused: $rel is not inside the project" >&2
        return 3
    fi
    _cpf_mf_install "$legacy_path" "$MF_HOST" || return 1
    echo "adopted: $legacy -> $rel (local edits move with the file;" \
        "$legacy is no longer used by cpf and can be removed)"
}

if [[ "${BASH_SOURCE[0]:-}" == "${0}" ]]; then
    set -euo pipefail
    if [[ $# -ne 4 ]]; then
        cat >&2 <<'USAGE'
Usage: cpf-managed-file.sh <status|apply|accept|keep> <project_dir> <relpath> <new_file>
       cpf-managed-file.sh adopt <project_dir> <relpath> <legacy_relpath>
USAGE
        exit 2
    fi
    cmd="$1"
    shift
    cpf_require_project_dir cpf-managed-file.sh "$1" || exit 2
    # "keep" and the cache write below .cpf/, whatever <relpath> is.
    case "/$2/" in
        // | "//"* | *"/../"*)
            echo "cpf-managed-file.sh: not a path inside the project: $2" >&2
            exit 2
            ;;
    esac
    for d in upstream-cache pending; do
        if ! cpf_path_in_project "$1" ".cpf/$d/$2"; then
            echo "cpf-managed-file.sh: .cpf/$d/$2 is not inside the project" >&2
            exit 2
        fi
    done
    if [[ "$cmd" == "adopt" ]]; then
        cpf_mf_adopt "$@"
        exit
    fi
    if [[ ! -f "$3" ]]; then
        echo "cpf-managed-file.sh: new file not found: $3" >&2
        exit 2
    fi
    case "$cmd" in
        status) cpf_mf_status "$@" ;;
        apply) cpf_mf_apply "$@" ;;
        accept) cpf_mf_accept "$@" ;;
        keep) cpf_mf_keep "$@" ;;
        *)
            echo "cpf-managed-file.sh: unknown command: $cmd" >&2
            exit 2
            ;;
    esac
fi
