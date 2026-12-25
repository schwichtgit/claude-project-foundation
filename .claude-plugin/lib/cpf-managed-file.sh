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
#   cpf-managed-file.sh status   <project_dir> <relpath> <new_file>
#   cpf-managed-file.sh apply    <project_dir> <relpath> <new_file>
#   cpf-managed-file.sh preview  <project_dir> <relpath> <new_file>
#   cpf-managed-file.sh merge    <project_dir> <relpath> <new_file>
#   cpf-managed-file.sh keep     <project_dir> <relpath> <new_file>
#   cpf-managed-file.sh accept   <project_dir> <relpath> <new_file>
#   cpf-managed-file.sh resolved <project_dir> <relpath> <new_file>
#   cpf-managed-file.sh review   <project_dir> <relpath> <new_file>
#   cpf-managed-file.sh decline  <project_dir> <relpath> <new_file>
#   cpf-managed-file.sh adopt    <project_dir> <relpath> <legacy_relpath>
#   cpf-managed-file.sh kept     <project_dir> <scaffold_dir>
#
# The Jenkinsfile (review tier) goes through the same commands: it is one
# file that cpf ships and the project extends. The other review-tier files
# have no baseline; for them there are review and decline only.
#
# status prints one word on stdout:
#   missing   host file does not exist
#   current   host file already equals the new version
#   clean     host equals the cached baseline (not edited since cpf
#             projected it) and differs from the new version
#   unchanged host edited locally, but upstream has not changed since
#             the cached baseline: nothing new to take, nothing to ask
#   merged    host has every change of the new version, and local edits
#   kept      the user has already chosen to keep the host file instead of
#             this new version (.cpf/kept-files.txt says so), and has not
#             merged it yet: nothing to ask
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
#          Restores a lost executable bit, never takes one away. merged: cache := new.
#          unchanged: only drops a leftover pending copy of another version.
#          Exits 3 for every other state without touching anything.
# preview  what is at stake, as text: the project's own changes, and what
#          merge would do. Writes nothing.
# merge    three-way merge (git merge-file) of the host's edits and the
#          changes from the baseline to the new version. Exits 3 and writes
#          nothing when they conflict, without a baseline, or for a symlink.
# keep     host unchanged; new version written to .cpf/pending/<relpath>
#          for a manual merge, and recorded in .cpf/kept-files.txt. The
#          baseline stays: the host still derives from that version, and a
#          later merge needs it. It is renamed to <relpath>.base. One that
#          alpha.14 may have moved on without a merge is removed.
# accept   host := new, cache := new, pending removed. Discards local edits
#          and replaces a symlink with a file; only on explicit user choice.
#          Exits 3 for blocked.
# resolved the user has merged by hand, or wants no reminder: host
#          unchanged, cache := new, pending and record removed.
# adopt    the file moved (upgrade-tiers.json relocations). If <relpath>
#          is missing and <legacy_relpath> exists, copy the host's legacy
#          file to <relpath> so local edits move with it; the normal
#          status/apply/keep flow then runs on the new path. The legacy
#          file is left in place (no longer used by cpf) for the user to
#          remove. A legacy file that never was cpf's (no released version,
#          no cpf header) is the project's own and is left alone ("own:").
# review   the difference between the host file and <new_file>, as a unified
#          diff. Exit 1: there is one, or "missing:", the project has no such
#          file. Exit 0: nothing to ask. The host file equals the new one, or
#          what the project's prettier makes of it, or ("declined:") the user
#          has already said no to this version. Writes nothing.
# decline  the user says no to <new_file>: review does not ask again until cpf
#          changes it.
# kept     every file that is still kept, one line each. Recreates a missing
#          pending copy (.cpf/pending/ is git-ignored, so a fresh clone has
#          none) and writes nothing else.
#
# .cpf/kept-files.txt is committed with the project: "<sha256>  <relpath>"
# of the new version that was not taken, one line per file. A version that was
# declined has "review:" before its path.
#
# Exit codes: 0 ok, 1 write failed (or see review), 2 usage error, 3 refused.

CPF_MF_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CPF_MF_KNOWN="${CPF_MF_KNOWN:-$CPF_MF_LIB_DIR/cpf-known-upstream.json}"
# shellcheck source=cpf-project-dir.sh
# shellcheck disable=SC1091
source "$CPF_MF_LIB_DIR/cpf-project-dir.sh"
CPF_MF_KEPT=".cpf/kept-files.txt"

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
    MF_CACHE_NEW="$MF_CACHE"
    [[ -f "$MF_CACHE" || ! -f "$MF_CACHE.base" ]] || MF_CACHE="$MF_CACHE.base"
    MF_PENDING="$project_dir/.cpf/pending/$rel"
    MF_SEEN="$(_cpf_mf_kept_sha "$project_dir" "$rel")"
}

# The sha256 recorded for <relpath> in .cpf/kept-files.txt, or empty.
_cpf_mf_kept_sha() {
    [[ -f "$1/$CPF_MF_KEPT" ]] || return 0
    CPF_REL="$2" awk '
        { sub(/\r$/, ""); sha = $1; sub(/^[^ ]+ +/, "") }
        $0 == ENVIRON["CPF_REL"] { hit = sha }
        END { print hit }' "$1/$CPF_MF_KEPT"
}

# Record <sha> for <relpath>; an empty <sha> removes the line.
_cpf_mf_record_kept() {
    local file="$1/$CPF_MF_KEPT" rel="$2" sha="$3" text=""
    [[ "$(_cpf_mf_kept_sha "$1" "$rel")" != "$sha" ]] || return 0
    if ! cpf_file_in_project "$1" "$CPF_MF_KEPT"; then
        echo "cpf-managed-file.sh: $CPF_MF_KEPT is a symlink, a directory, or outside the project; not written" >&2
        return 1
    fi
    if [[ -f "$file" ]]; then
        text="$(CPF_REL="$rel" awk '
            { line = $0; sub(/\r$/, ""); sub(/^[^ ]+ +/, "") }
            $0 != ENVIRON["CPF_REL"] { print line }' "$file")"
    fi
    [[ -z "$sha" ]] || text+="${text:+$'\n'}$sha  $rel"
    if [[ -z "$text" ]]; then
        rm -f "$file"
    else
        mkdir -p "$1/.cpf"
        LC_ALL=C sort -k2 <<<"$text" >"$file"
    fi
}

# Before alpha.15 a kept file moved the baseline on although nothing was
# merged: a pending copy of that version, without a record, shows it. The copy
# can also be left from another branch (.cpf/pending/ is git-ignored), so it
# only means that nobody knows: ask.
_cpf_mf_unmerged_baseline() {
    [[ -f "$MF_PENDING" && -z "$MF_SEEN" && -f "$MF_CACHE" ]] && cmp -s "$MF_PENDING" "$MF_CACHE"
}

# _cpf_mf_merged <out>: the three-way merge of MF_HOST and <new> on the
# baseline. 0 clean, 1 conflicts, 2 no baseline or not a text file.
_cpf_mf_merged() {
    local new="$1" out="$2" rc=0
    [[ -f "$MF_CACHE" && ! -L "$MF_HOST" ]] || return 2
    ! _cpf_mf_unmerged_baseline || return 2
    git merge-file -p "$MF_HOST" "$MF_CACHE" "$new" >"$out" 2>/dev/null || rc=$?
    [[ "$rc" -eq 0 ]] && return 0
    [[ "$rc" -lt 128 ]] && return 1
    return 2
}

# Return 0 when the host has every change of <new> already.
_cpf_mf_has_all() {
    local tmp rc=0
    tmp="$(mktemp)"
    _cpf_mf_merged "$1" "$tmp" && cmp -s "$tmp" "$MF_HOST" || rc=1
    rm -f "$tmp"
    return "$rc"
}

# Copy src over dest, creating parents; dest is executable when src is or
# dest was, and otherwise has the mode of any new file (src may come from a
# read-only plugin directory). Replaces a symlink, never writes into a
# directory.
# dest keeps its executable bit: init up to alpha.15 rc.2 set it on every .sh
# file, and a change of mode is a change in the project's git that nobody
# asked for. status compares content only, so a second run agrees.
_cpf_mf_install() {
    local src="$1" dest="$2" tmp="$2.cpf-tmp.$$" exec_bit=0
    if [[ -d "$dest" ]]; then
        echo "cpf-managed-file.sh: $dest is a directory" >&2
        return 1
    fi
    if [[ -x "$src" || ( -f "$dest" && ! -L "$dest" && -x "$dest" ) ]]; then exec_bit=1; fi
    mkdir -p "$(dirname "$dest")" || return 1
    if cat "$src" >"$tmp" && { [[ "$exec_bit" -eq 0 ]] || chmod +x "$tmp"; } && mv -f "$tmp" "$dest"; then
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
    elif _cpf_mf_unedited "$rel" && ! { [[ "$rel" == Jenkinsfile ]] && _cpf_mf_is_kept "$new"; }; then
        # An unedited Jenkinsfile is asked about too (review tier).
        echo clean
    elif _cpf_mf_has_all "$new" && ! cmp -s "$MF_CACHE" "$new"; then
        echo merged
    elif _cpf_mf_is_kept "$new"; then
        echo kept
    elif [[ -f "$MF_CACHE" ]] && cmp -s "$MF_CACHE" "$new" && ! _cpf_mf_unmerged_baseline; then
        echo unchanged
    elif [[ -L "$MF_HOST" ]]; then
        echo symlink
    elif [[ ! -f "$MF_CACHE" ]]; then
        echo unknown
    else
        echo modified
    fi
}

_cpf_mf_unedited() {
    [[ ! -L "$MF_HOST" ]] || return 1
    [[ -f "$MF_CACHE" ]] && cmp -s "$MF_HOST" "$MF_CACHE" && return 0
    _cpf_mf_is_known_upstream "$1" "$MF_HOST"
}

# The user has seen <new> and kept the host file: only the record tells, which
# belongs to the branch. A pending copy alone may come from another one.
_cpf_mf_is_kept() {
    [[ -n "$MF_SEEN" && "$MF_SEEN" == "$(_cpf_mf_sha256 "$1")" ]]
}

# Host and new version are in step: move the baseline, drop the reminders.
_cpf_mf_settle() {
    _cpf_mf_install "$3" "$MF_CACHE_NEW" || return 1
    rm -f "$MF_PENDING" "$MF_CACHE_NEW.base"
    _cpf_mf_record_kept "$1" "$2" ""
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
            _cpf_mf_settle "$project_dir" "$rel" "$new" || return 1
            echo "$state: $rel"
            ;;
        merged)
            _cpf_mf_paths "$project_dir" "$rel"
            _cpf_mf_settle "$project_dir" "$rel" "$new" || return 1
            echo "merged: $rel (has the new version's changes; local edits kept)"
            ;;
        unchanged)
            _cpf_mf_paths "$project_dir" "$rel"
            if [[ -n "$MF_SEEN" ]]; then
                # Kept against a version that is not offered any more (the
                # other GitLab feature level, for example).
                if [[ -f "$MF_PENDING" && "$(_cpf_mf_sha256 "$MF_PENDING")" == "$MF_SEEN" ]]; then
                    rm -f "$MF_PENDING"
                fi
                _cpf_mf_record_kept "$project_dir" "$rel" "" || return 1
            fi
            [[ "$MF_CACHE" == "$MF_CACHE_NEW" ]] || mv -f "$MF_CACHE" "$MF_CACHE_NEW" || return 1
            echo "unchanged: $rel (local edits kept; no new upstream version)"
            ;;
        blocked)
            echo "refused: $rel cannot be written (blocked)" >&2
            return 3
            ;;
        *)
            echo "refused: $rel has local changes ($state); choose merge, keep or accept" >&2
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
    _cpf_mf_settle "$project_dir" "$rel" "$new" || return 1
    echo "replaced: $rel (local changes discarded$link)"
}

cpf_mf_keep() {
    local project_dir="$1" rel="$2" new="$3"
    _cpf_mf_paths "$project_dir" "$rel"
    # Not the version the file was made from, perhaps: with the record there,
    # nothing would tell any more, and a later merge would lose its changes.
    if _cpf_mf_unmerged_baseline; then rm -f "$MF_CACHE" || return 1; fi
    _cpf_mf_record_kept "$project_dir" "$rel" "$(_cpf_mf_sha256 "$new")" || return 1
    # An old version of a script or a YAML file can fail the linters of today.
    # Under a name they do not look for it stays out of their way.
    if [[ -f "$MF_CACHE_NEW" ]] && ! cmp -s "$MF_CACHE_NEW" "$new"; then
        mv -f "$MF_CACHE_NEW" "$MF_CACHE_NEW.base" || return 1
    fi
    _cpf_mf_pend "$project_dir" "$new" || return 1
    echo "kept: $rel (upstream version at .cpf/pending/$rel;" \
        "merge with: diff -u $rel .cpf/pending/$rel)"
}

_cpf_mf_pend() {
    _cpf_mf_install "$2" "$MF_PENDING" || return 1
    # Merge aids only: keep them out of commits and out of lint scope
    # without touching the project's own .gitignore.
    [[ -f "$1/.cpf/pending/.gitignore" ]] \
        || printf '*\n' >"$1/.cpf/pending/.gitignore"
}

cpf_mf_merge() {
    local project_dir="$1" rel="$2" new="$3" state tmp rc=0
    state="$(cpf_mf_status "$project_dir" "$rel" "$new")"
    case "$state" in
        modified | kept) ;;
        missing | current | clean | merged | unchanged)
            cpf_mf_apply "$@"
            return
            ;;
        *)
            echo "refused: $rel cannot be merged ($state)" >&2
            return 3
            ;;
    esac
    _cpf_mf_paths "$project_dir" "$rel"
    tmp="$(mktemp)"
    _cpf_mf_merged "$new" "$tmp" || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        rm -f "$tmp"
        if [[ "$rc" -eq 1 ]]; then
            echo "refused: $rel has local changes in the lines that the new version changes; merge by hand" >&2
        else
            echo "refused: the version that $rel was made from is not known (no baseline); merge by hand" >&2
        fi
        return 3
    fi
    [[ ! -x "$MF_HOST" && ! -x "$new" ]] || chmod +x "$tmp"
    _cpf_mf_install "$tmp" "$MF_HOST" || rc=1
    rm -f "$tmp"
    [[ "$rc" -eq 0 ]] || return 1
    _cpf_mf_settle "$project_dir" "$rel" "$new" || return 1
    echo "merged: $rel (new version taken, local edits kept)"
}

cpf_mf_preview() {
    local project_dir="$1" rel="$2" new="$3" state tmp rc=0
    state="$(cpf_mf_status "$project_dir" "$rel" "$new")"
    echo "$rel: $state"
    case "$state" in modified | kept | unknown | symlink | clean) ;; *) return 0 ;; esac
    _cpf_mf_paths "$project_dir" "$rel"
    tmp="$(mktemp)"
    if [[ "$state" == clean ]] || { [[ "$state" == kept ]] && _cpf_mf_unedited "$rel"; }; then
        echo "No local changes. The new version changes:"
        diff -u "$MF_HOST" "$new" || true
    elif _cpf_mf_merged "$new" "$tmp" || { rc=$?; [[ "$rc" -eq 1 ]]; }; then
        echo "The project's own changes, which accept would discard:"
        diff -u "$MF_CACHE" "$MF_HOST" || true
        echo ""
        if [[ "$rc" -eq 0 ]]; then
            echo "merge: possible. It keeps them and changes:"
            diff -u "$MF_HOST" "$tmp" || true
            echo ""
            echo "After the merge the file differs from the new version only here. Anything that is not the project's own change was skipped at an earlier upgrade:"
            diff -u "$new" "$tmp" || true
        else
            echo "merge: not possible, both sides changed the same lines. The new version changes:"
            diff -u "$MF_CACHE" "$new" || true
        fi
    else
        echo "merge: not possible, the version this file was made from is not known, or it is a symlink."
        echo "The file and the new version differ; accept would discard every line marked with -:"
        diff -u "$MF_HOST" "$new" || true
    fi
    rm -f "$tmp"
}

cpf_mf_resolved() {
    local project_dir="$1" rel="$2" new="$3"
    case "$(cpf_mf_status "$project_dir" "$rel" "$new")" in
        missing | blocked)
            echo "refused: $rel is not a file of the project" >&2
            return 3
            ;;
    esac
    _cpf_mf_paths "$project_dir" "$rel"
    _cpf_mf_settle "$project_dir" "$rel" "$new" || return 1
    echo "resolved: $rel (file unchanged; no reminder until cpf changes it again)"
}

cpf_mf_review() {
    local project_dir="$1" rel="$2" new="$3" host="$1/$2" tmp rc=0
    ! cmp -s "$host" "$new" || return 0
    if [[ "$(_cpf_mf_kept_sha "$project_dir" "review:$rel")" == "$(_cpf_mf_sha256 "$new")" ]]; then
        echo "declined: $rel"
        return 0
    fi
    if [[ ! -f "$host" ]]; then
        echo "missing: $rel"
        return 1
    fi
    tmp="$(mktemp)"
    "${BASH:-bash}" "$CPF_MF_LIB_DIR/cpf-prettier-config.sh" print "$project_dir" "$rel" "$new" >"$tmp" \
        || cat "$new" >"$tmp"
    diff -u "$host" - <"$tmp" || rc=1
    rm -f "$tmp"
    return "$rc"
}

cpf_mf_decline() {
    _cpf_mf_record_kept "$1" "review:$2" "$(_cpf_mf_sha256 "$3")" || return 1
    echo "declined: $2 (not asked about again until cpf changes it)"
}

# One line for a file that is still kept. <new>: the version it was kept
# against, or empty when the plugin has a newer one.
_cpf_mf_kept_line() {
    local project_dir="$1" rel="$2" new="$3"
    if [[ -z "$new" ]]; then
        echo "kept: $rel is still on an older cpf version, and cpf has a newer one than was offered: run /cpf:specforge upgrade"
        return 0
    fi
    [[ "$(cpf_mf_status "$project_dir" "$rel" "$new" 2>/dev/null)" == kept ]] || return 0
    _cpf_mf_paths "$project_dir" "$rel"
    [[ -e "$MF_PENDING" ]] || _cpf_mf_pend "$project_dir" "$new" || return 1
    echo "kept: $rel does not have cpf's current version, because the project has changed it; merge .cpf/pending/$rel into it"
}

cpf_mf_kept() {
    local project_dir="$1" scaffold="$2" sha rel f new out=""
    if [[ -f "$project_dir/$CPF_MF_KEPT" ]]; then
        while read -r sha rel; do
            rel="${rel%$'\r'}"
            [[ "$rel" != review:* ]] || continue
            cpf_path_in_project "$project_dir" ".cpf/pending/$rel" || continue
            [[ -e "$project_dir/$rel" || -L "$project_dir/$rel" ]] || continue
            new=""
            for f in "$scaffold"/*/"$rel"; do
                if [[ -f "$f" && "$(_cpf_mf_sha256 "$f")" == "$sha" ]]; then new="$f"; fi
            done
            out+="$(_cpf_mf_kept_line "$project_dir" "$rel" "$new")"$'\n'
        done <"$project_dir/$CPF_MF_KEPT"
    fi
    grep . <<<"$out" || echo "No cpf file waits for a merge."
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
    if [[ "${1:-}" == kept && $# -eq 3 ]]; then
        cpf_require_project_dir cpf-managed-file.sh "$2" || exit 2
        if [[ ! -d "$3/common" ]]; then
            echo "cpf-managed-file.sh: not cpf's scaffold directory: $3" >&2
            exit 2
        fi
        cpf_mf_kept "$2" "$3"
        exit
    fi
    if [[ $# -ne 4 ]]; then
        cat >&2 <<'USAGE'
Usage: cpf-managed-file.sh <status|apply|preview|merge|keep|accept|resolved|review|decline> <project_dir> <relpath> <new_file>
       cpf-managed-file.sh adopt <project_dir> <relpath> <legacy_relpath>
       cpf-managed-file.sh kept <project_dir> <scaffold_dir>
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
        preview) cpf_mf_preview "$@" ;;
        merge) cpf_mf_merge "$@" ;;
        resolved) cpf_mf_resolved "$@" ;;
        review) cpf_mf_review "$@" ;;
        decline) cpf_mf_decline "$@" ;;
        *)
            echo "cpf-managed-file.sh: unknown command: $cmd" >&2
            exit 2
            ;;
    esac
fi
