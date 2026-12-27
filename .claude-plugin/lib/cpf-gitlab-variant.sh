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
#   cpf-gitlab-variant.sh image
#       the pinned jdxcode/mise image
#   cpf-gitlab-variant.sh host-ci <source_file>
#       print <source_file> (a host .gitlab-ci.yml, or the scaffold
#       template) switched to the mise base: the include names
#       gitlab-ci-base.mise.yml, and the jobs get a pinned jdxcode/mise
#       `default: image:`: the one its jobs name already, so that a project
#       has one mise version, or else cpf's. When the file sets a default
#       image itself (`image:` or `default: image:`; GitLab rejects both
#       together) it is kept, with a note on stderr unless it is a pinned
#       mise image. A file that cannot be switched safely
#       is refused: exit 1, the reason on stderr, nothing on stdout. Never
#       writes a file.
#   cpf-gitlab-variant.sh diff <host_file>
#       the change host-ci would make to a host .gitlab-ci.yml, as a
#       unified diff; refuses like host-ci. A project's .gitlab-ci.yml that
#       does not include a cpf base gets the change of
#       `cpf-gitlab-host.sh diff <project_dir> mise`, include and all.
#   cpf-gitlab-variant.sh switch <host_file>
#       write that change to the file; a refused file is not touched
#   cpf-gitlab-variant.sh tools <project_dir>
#       does the project's mise config provide what the mise base needs?
#       Nothing and exit 0 when it does; else the lines to add, on stdout,
#       and exit 1. diff and switch print them on stderr. Reads files only.

set -euo pipefail

CPF_GV_LIB_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=cpf-project-dir.sh
# shellcheck disable=SC1091
source "$CPF_GV_LIB_DIR/cpf-project-dir.sh"
# shellcheck source=cpf-gitlab-yaml.sh
# shellcheck disable=SC1091
source "$CPF_GV_LIB_DIR/cpf-gitlab-yaml.sh"

DEFAULT_BASE="ci/gitlab/gitlab-ci-base.yml"
MISE_BASE="ci/gitlab/gitlab-ci-base.mise.yml"
# jdxcode/mise 2026.12.11-debian, multi-arch index digest (Docker Hub).
# The plain tag holds only the mise binary; the -debian tag adds bash, git,
# and curl, which the jobs need.
MISE_IMAGE="jdxcode/mise:2026.12.11-debian@sha256:9ff8707494aa2a3d718488d7a61f6329a2d21d6aad9681d5a16b43ed719e190e"

# For a mise config that lacks a tool the mise base needs. node and uv are
# the versions of the default base; test-gitlab-variant.sh compares them.
NODE_PIN=22.24.0
JQ_PIN=1.8.2
SHELLCHECK_PIN=0.12.0
UV_PIN=0.14.0

usage() {
    echo "usage: cpf-gitlab-variant.sh detect|active|tools <project_dir> | base|other <default|mise> | image | host-ci|diff|switch <file>" >&2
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

# Do the project's mise configs, or its .tool-versions (which mise reads as
# well), provide a tool? A declaration for some systems only (os = [...])
# counts: cpf does not judge the list. Args: <project_dir> <name>...
provides() {
    local dir="$1" name
    shift
    for name in "$@"; do
        cpf_mise_declares "$name" && return 0
        grep -qsE "^[[:space:]]*${name}[[:space:]]+[^#[:space:]]" "$dir/.tool-versions" && return 0
    done
    return 1
}

# The node version of .nvmrc or .node-version, when it is an exact one.
node_file_version() {
    local f v
    for f in "$1/.node-version" "$1/.nvmrc"; do
        [[ -f "$f" ]] || continue
        v="$(awk 'NF { sub(/\r$/, ""); print $1; exit }' "$f")"
        v="${v#v}"
        if [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo "$v"
            return 0
        fi
    done
    return 1
}

# mise reads .nvmrc and .node-version only when a setting says so.
node_file_enabled() {
    local cfg
    [[ -f "$1/.nvmrc" || -f "$1/.node-version" ]] || return 1
    while IFS= read -r cfg; do
        [[ -n "$cfg" ]] || continue
        grep -qE '^[^#]*idiomatic_version_file_enable_tools.*["'\'']node["'\'']' "$1/$cfg" && return 0
    done <<<"$(cpf_mise_configs)"
    return 1
}

tools() {
    local dir="$1" locks lines="" names="" cfg table=""
    # shellcheck disable=SC2034  # read by cpf-mise.sh
    CPF_PROJECT_ROOT="$dir"
    # shellcheck source=../scaffold/common/.cpf/runtime/lib/cpf-mise.sh
    # shellcheck disable=SC1091
    source "$CPF_GV_LIB_DIR/../scaffold/common/.cpf/runtime/lib/cpf-mise.sh"
    locks="$(git -C "$dir" -c core.quotePath=false ls-files --cached --others --exclude-standard uv.lock '*/uv.lock' 2>/dev/null || true)"
    if [[ -z "$locks" && -f "$dir/uv.lock" ]]; then locks=uv.lock; fi

    add() {
        names+="${names:+, }$1"
        lines+="$1 = \"$2\""$'\n'
    }
    provides "$dir" node nodejs || node_file_enabled "$dir" \
        || add node "$(node_file_version "$dir" || echo "$NODE_PIN")"
    provides "$dir" jq || add jq "$JQ_PIN"
    # The linter can also come from the project's uv environment as well.
    provides "$dir" shellcheck shellcheck-py || grep -qsE '^name = "shellcheck-py"' "$dir/uv.lock" \
        || add shellcheck "$SHELLCHECK_PIN"
    if [[ -n "$locks" ]]; then provides "$dir" uv || add uv "$UV_PIN"; fi
    [[ -n "$lines" ]] || return 0

    cfg="$(cpf_mise_configs)"
    cfg="${cfg%%$'\n'*}"
    cfg="${cfg:-mise.toml}"
    if grep -qsE '^[[:space:]]*\[[[:space:]]*tools[[:space:]]*\]' "$dir/$cfg"; then
        table="below the [tools] line of $cfg"
    else
        table="at the end of $cfg"
        lines="[tools]"$'\n'"$lines"
    fi
    echo "The mise config does not provide $names. The GitLab jobs of cpf take every tool from it (a copy on this machine does not count) and fail without it. Add $table:"
    echo ""
    printf '%s' "$lines"
    echo ""
    echo "Then run: mise install (and commit mise.lock, if the project has one)."
    return 1
}

host_ci() {
    local src="$1" out rc=0 status note
    [[ -f "$src" ]] || {
        echo "cpf-gitlab-variant.sh: $src not found" >&2
        exit 1
    }
    note="${MISE_IMAGE%@*}"
    note="${note/:/ }"
    # Plain awk: the plugin needs no YAML parser. The first output line is
    # the status, or the reason of a refusal (exit 3).
    out="$(awk -v img="$MISE_IMAGE" -v note="$note" "$CPF_GITLAB_AWK"'
        function refuse(why) { print why; exit 3 }
        { L[++n] = $0 }
        END {
            for (i = 1; i <= n; i++) {
                if (is_key(L[i], "include")) { ninc++; inc = i }
                if (is_key(L[i], "default")) { ndef++; def = i }
                if (is_key(L[i], "image")) image = i
            }
            own = job_mise_image()
            if (own != "") {
                img = own
                note = "The one that a job of this file names already"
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

            if (status != "added") {
                own = default_image()
                if (is_mise_debian(own) && image_value(own) ~ /@sha256:/) status = "ok"
            }
            print status
            for (i = 1; i <= n; i++) {
                print L[i]
                if (status != "added") continue
                if (def && i == def) print ind "image: " img eol
                if (!def && i == inc_end) {
                    print eol
                    print "# The mise base names no image: its jobs run in this image." eol
                    print "# " note (own == "" ? ", pinned by tag and digest." : ".") eol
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
    if [[ "$status" != added && "$status" != ok ]]; then
        echo "cpf-gitlab-variant.sh: $src already sets $status, which cpf leaves alone: jobs of the project may need it. The jobs of the mise base run in it too and need a jdxcode/mise *-debian image. By hand: give the project's own jobs that image as their image:, then set default: image: $MISE_IMAGE" >&2
    fi
}

# A project's .gitlab-ci.yml that includes no cpf base: the include has to
# come with everything cpf-gitlab-host.sh looks at.
without_include() {
    [[ -f "$1" && "${1##*/}" == .gitlab-ci.yml ]] || return 1
    ! grep -qE '(^|[^A-Za-z0-9_.-])ci/gitlab/gitlab-ci-base(\.mise)?\.yml' <<<"$(code "$1")"
}
host_helper() { # <diff|write> <host_file>
    local dir=.
    [[ "$2" != */* ]] || dir="${2%/*}/"
    "${BASH:-bash}" "$CPF_GV_LIB_DIR/cpf-gitlab-host.sh" "$1" "$dir" mise
}

# What the mise config lacks, on stderr: the switch is made all the same.
note_tools() {
    local dir=.
    [[ "${1##*/}" == .gitlab-ci.yml ]] || return 0
    [[ "$1" != */* ]] || dir="${1%/*}/"
    (tools "$dir") >&2 || true
}

# The new text first, then the file: a redirect into the file that host-ci
# reads would empty it before it is read.
switch_host() {
    local text
    if without_include "$1"; then
        host_helper write "$1"
        return
    fi
    text="$(host_ci "$1" && echo x)" || exit 1
    if [[ -L "$1" ]]; then
        echo "cpf-gitlab-variant.sh: $1 is a symlink; not written" >&2
        exit 1
    fi
    printf '%s' "${text%x}" >"$1"
    note_tools "$1"
}

diff_host() {
    local text
    if without_include "$1"; then
        host_helper diff "$1"
        return
    fi
    text="$(host_ci "$1" && echo x)" || exit 1
    printf '%s' "${text%x}" | diff -u "$1" - || [[ $? -eq 1 ]]
    note_tools "$1"
}

if [[ $# -eq 1 && "$1" == image ]]; then
    echo "$MISE_IMAGE"
    exit 0
fi
[[ $# -eq 2 ]] || usage
case "$1" in
    detect | active | tools) cpf_require_project_dir cpf-gitlab-variant.sh "$2" || exit 2 ;;
esac
case "$1" in
    detect) detect "$2" ;;
    active) active "$2" ;;
    tools) tools "$(cd -P -- "$2" && pwd -P)" ;;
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
