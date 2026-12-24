#!/usr/bin/env bash
# shellcheck shell=bash
# cpf-gitlab-variant.sh -- pick the GitLab CI base a host project gets.
#
# cpf ships two GitLab CI bases, and a host gets exactly one:
#   default  ci/gitlab/gitlab-ci-base.yml       pinned node and alpine
#            images; apt and npm fallbacks for projects without pins
#   mise     ci/gitlab/gitlab-ci-base.mise.yml  no images, no installs
#            outside mise; jobs run in the host .gitlab-ci.yml's
#            `default: image:` (a pinned jdxcode/mise image)
# mise is optional: a project without a mise config always gets the default
# base.
#
# Usage:
#   cpf-gitlab-variant.sh detect <project_dir>
#       default or mise, from the project's files: mise when a project
#       config that mise reads exists (mise.toml, .mise.toml, or one under
#       mise/, .mise/, .config/)
#   cpf-gitlab-variant.sh active <project_dir>
#       the base the host uses today: the one its .gitlab-ci.yml includes,
#       else the one it has on disk, else what detect says
#   cpf-gitlab-variant.sh base <default|mise>
#       the project-relative path of that variant's base
#   cpf-gitlab-variant.sh other <default|mise>
#       the path of the other variant's base (the one not to project)
#   cpf-gitlab-variant.sh host-ci <source_file>
#       print <source_file> (a host .gitlab-ci.yml, or the scaffold
#       template) switched to the mise base: the include names
#       gitlab-ci-base.mise.yml, and the jobs get a pinned jdxcode/mise
#       `default: image:`. When the file sets a default image itself
#       (`image:` or `default: image:`; GitLab rejects both together) it is
#       kept, with a note on stderr. A file that cannot be switched safely
#       is refused: exit 1, the reason on stderr, nothing on stdout. Never
#       writes a file.
#   cpf-gitlab-variant.sh diff <host_file>
#       the change host-ci would make to a host .gitlab-ci.yml, as a
#       unified diff; refuses like host-ci
#   cpf-gitlab-variant.sh switch <host_file>
#       write that change to the file; a refused file is not touched

set -euo pipefail

CPF_GV_LIB_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=cpf-project-dir.sh
# shellcheck disable=SC1091
source "$CPF_GV_LIB_DIR/cpf-project-dir.sh"

DEFAULT_BASE="ci/gitlab/gitlab-ci-base.yml"
MISE_BASE="ci/gitlab/gitlab-ci-base.mise.yml"
# jdxcode/mise 2026.12.11-debian, multi-arch index digest (Docker Hub).
# The plain tag holds only the mise binary; the -debian tag adds bash, git,
# and curl, which the jobs need.
MISE_IMAGE="jdxcode/mise:2026.12.11-debian@sha256:9ff8707494aa2a3d718488d7a61f6329a2d21d6aad9681d5a16b43ed719e190e"

usage() {
    echo "usage: cpf-gitlab-variant.sh detect|active <project_dir> | base|other <default|mise> | host-ci|diff|switch <file>" >&2
    exit 2
}

detect() {
    # The list of cpf_mise_configs in the runtime's lib/cpf-mise.sh, kept
    # here because at init the project has no runtime yet
    # (test-gitlab-variant.sh compares the two). Globs skip dot names, as
    # mise does.
    local dir="$1" f
    for f in "$dir"/.mise.toml "$dir"/mise.toml "$dir"/mise/config.toml \
        "$dir"/mise/conf.d/*/mise.toml "$dir"/mise/conf.d/*.toml \
        "$dir"/.mise/config.toml \
        "$dir"/.mise/conf.d/*/mise.toml "$dir"/.mise/conf.d/*.toml \
        "$dir"/.config/mise.toml "$dir"/.config/mise/mise.toml \
        "$dir"/.config/mise/config.toml \
        "$dir"/.config/mise/conf.d/*/mise.toml "$dir"/.config/mise/conf.d/*.toml; do
        # A local or per-environment file alone does not make a mise project.
        [[ "$f" == *.local.toml ]] && continue
        if [[ -f "$f" ]]; then
            echo mise
            return 0
        fi
    done
    echo default
}

# Non-comment lines of a YAML file.
code() { grep -vE '^[[:space:]]*#' "$1" || true; }

active() {
    local dir="$1" host="$1/.gitlab-ci.yml" lines
    if [[ -f "$host" ]]; then
        lines="$(code "$host")"
        if grep -qF 'gitlab-ci-base.mise.yml' <<<"$lines"; then
            echo mise
            return 0
        fi
        if grep -qF 'gitlab-ci-base.yml' <<<"$lines"; then
            echo default
            return 0
        fi
    fi
    if [[ -f "$dir/$MISE_BASE" && ! -f "$dir/$DEFAULT_BASE" ]]; then
        echo mise
    elif [[ -f "$dir/$DEFAULT_BASE" ]]; then
        echo default
    else
        detect "$dir"
    fi
}

base_of() {
    case "$1" in
        default) echo "$DEFAULT_BASE" ;;
        mise) echo "$MISE_BASE" ;;
        *) usage ;;
    esac
}

host_ci() {
    local src="$1" out rc=0 status note
    [[ -f "$src" ]] || {
        echo "cpf-gitlab-variant.sh: $src not found" >&2
        exit 1
    }
    note="${MISE_IMAGE%@*}"
    note="${note/:/ }"
    # Plain awk: the plugin needs no YAML parser. It relies on one YAML
    # rule: a line that starts in column 0 and is not a comment, a list item
    # ("- "), or a closing bracket starts the next top-level key. So a
    # top-level block ends there, whatever its layout, and new keys are safe
    # right after the last content line of the block. The first output line
    # is the status, or the reason of a refusal (exit 3).
    out="$(awk -v img="$MISE_IMAGE" -v note="$note" '
        function is_key(line, key) {
            return line ~ ("^[\"\047]?" key "[\"\047]?[ \t]*:([ \t\r]|$)")
        }
        function is_content(line) { return line !~ /^[ \t\r]*(#|$)/ }
        # Last content line of the top-level block that starts at line i.
        function block_end(i,   j, last) {
            last = i
            for (j = i + 1; j <= n; j++) {
                if (L[j] ~ /^[^] \t\r#}-]/ || L[j] ~ /^-[^ \t\r]/) break
                if (is_content(L[j])) last = j
            }
            return last
        }
        function uncomment(line) {
            if (line ~ /^[ \t]*#/) return ""
            sub(/[ \t]#.*$/, "", line)
            sub(/\r$/, "", line)
            return line
        }
        function refuse(why) { print why; exit 3 }
        { L[++n] = $0 }
        END {
            for (i = 1; i <= n; i++) {
                if (is_key(L[i], "include")) { ninc++; inc = i }
                if (is_key(L[i], "default")) { ndef++; def = i }
                if (is_key(L[i], "image")) image = i
            }
            if (ninc == 0) refuse("it has no top-level include:")
            if (ninc > 1) refuse("it has more than one top-level include:")
            if (ndef > 1) refuse("it has more than one top-level default:")
            eol = (L[1] ~ /\r$/) ? "\r" : ""

            # The include list: exactly one local entry for a cpf base.
            old = "(^|[^A-Za-z0-9_.-])ci/gitlab/gitlab-ci-base[.]yml"
            new = "(^|[^A-Za-z0-9_.-])ci/gitlab/gitlab-ci-base[.]mise[.]yml"
            inc_end = block_end(inc)
            for (i = inc; i <= inc_end; i++) {
                line = uncomment(L[i])
                if (line ~ /project["\047]?[ \t]*:/) project = 1
                if (line ~ old || line ~ new) {
                    found++
                    at = i
                    if (line ~ /file["\047]?[ \t]*:/ || line ~ /:\/\//) foreign = 1
                    else if (line !~ /local["\047]?[ \t]*:/) bare = 1
                }
            }
            if (!found) refuse("its include: does not include ci/gitlab/gitlab-ci-base.yml")
            if (foreign || (bare && project)) refuse("it includes the base from another project")
            if (found > 1) refuse("it includes the base more than once")
            if (uncomment(L[at]) ~ old)
                sub(/gitlab-ci-base[.]yml/, "gitlab-ci-base.mise.yml", L[at])

            # The image: the host file keeps its own, else default: gets one.
            status = "added"
            if (image) {
                status = "image:"
            } else if (def) {
                rest = uncomment(L[def])
                sub(/^[^:]*:[ \t]*/, "", rest)
                sub(/^&[^ \t]+[ \t]*/, "", rest)
                ind = ""
                if (rest != "") {
                    if (rest !~ /image["\047]?[ \t]*:/) refuse("its default: is written on one line and has no image")
                    status = "default: image:"
                } else {
                    def_end = block_end(def)
                    for (i = def + 1; i <= def_end; i++) {
                        if (!is_content(L[i])) continue
                        match(L[i], /^[ \t]*/)
                        child = substr(L[i], RLENGTH + 1)
                        if (ind == "") {
                            # A flow mapping on its own line, or a tag or
                            # an anchor: "image:" cannot go before it.
                            if (child !~ /^["\047]?[A-Za-z_<][^ \t"\047]*["\047]?[ \t]*:([ \t\r]|$)/)
                                refuse("its default: does not have one key per line")
                            ind = substr(L[i], 1, RLENGTH)
                        }
                        if (RLENGTH != length(ind)) continue
                        if (is_key(child, "image")) status = "default: image:"
                        if (child ~ /^<<[ \t]*:/) merged = 1
                    }
                    if (status == "added" && merged) refuse("its default: merges an anchor, which may set the image")
                    if (ind == "") ind = "  "
                }
            }

            print status
            for (i = 1; i <= n; i++) {
                print L[i]
                if (status != "added") continue
                if (def && i == def) print ind "image: " img eol
                if (!def && i == inc_end) {
                    print eol
                    print "# The mise base names no image: its jobs run in this image." eol
                    print "# " note ", pinned by tag and digest." eol
                    print "default:" eol
                    print "  image: " img eol
                    if (i < n && L[i + 1] !~ /^[ \t\r]*$/) print eol
                }
            }
        }
    ' "$src")" || rc=$?
    if [[ "$rc" -eq 3 ]]; then
        echo "cpf-gitlab-variant.sh: cannot switch $src: $out" >&2
        echo "cpf-gitlab-variant.sh: switch it by hand: include /$MISE_BASE instead of /$DEFAULT_BASE, and set \`default: image: $MISE_IMAGE\` (GitLab rejects it together with a top-level image:)" >&2
        exit 1
    elif [[ "$rc" -ne 0 ]]; then
        echo "cpf-gitlab-variant.sh: cannot read $src (awk rc $rc)" >&2
        exit 1
    fi
    status="${out%%$'\n'*}"
    printf '%s\n' "${out#*$'\n'}"
    if [[ "$status" != added ]]; then
        echo "cpf-gitlab-variant.sh: $src already sets $status; it must be a jdxcode/mise *-debian image, e.g. $MISE_IMAGE" >&2
    fi
}

# The new text first, then the file: a redirect into the file that host-ci
# reads would empty it before it is read.
switch_host() {
    local text
    text="$(host_ci "$1" && echo x)" || exit 1
    if [[ -L "$1" ]]; then
        echo "cpf-gitlab-variant.sh: $1 is a symlink; not written" >&2
        exit 1
    fi
    printf '%s' "${text%x}" >"$1"
}

diff_host() {
    local text
    text="$(host_ci "$1" && echo x)" || exit 1
    printf '%s' "${text%x}" | diff -u "$1" - || [[ $? -eq 1 ]]
}

[[ $# -eq 2 ]] || usage
case "$1" in
    detect | active) cpf_require_project_dir cpf-gitlab-variant.sh "$2" || exit 2 ;;
esac
case "$1" in
    detect) detect "$2" ;;
    active) active "$2" ;;
    base) base_of "$2" ;;
    other)
        case "$2" in
            default) echo "$MISE_BASE" ;;
            mise) echo "$DEFAULT_BASE" ;;
            *) usage ;;
        esac
        ;;
    host-ci) host_ci "$2" ;;
    diff) diff_host "$2" ;;
    switch) switch_host "$2" ;;
    *) usage ;;
esac
