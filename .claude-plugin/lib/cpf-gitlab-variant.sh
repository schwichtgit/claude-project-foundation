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
# mise is optional: a project without mise.toml or .mise.toml always gets
# the default base.
#
# Usage:
#   cpf-gitlab-variant.sh detect <project_dir>
#       default or mise, from the project's files (mise.toml/.mise.toml)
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
#       gitlab-ci-base.mise.yml, and, when the file has no top-level
#       `default:` key, a pinned jdxcode/mise `default: image:` follows
#       the include list. Never writes a file.

set -euo pipefail

DEFAULT_BASE="ci/gitlab/gitlab-ci-base.yml"
MISE_BASE="ci/gitlab/gitlab-ci-base.mise.yml"
# jdxcode/mise 2026.12.16-debian, multi-arch index digest (Docker Hub).
# The plain tag holds only the mise binary; the -debian tag adds bash, git,
# and curl, which the jobs need.
MISE_IMAGE="jdxcode/mise:2026.12.16-debian@sha256:dec4e9f65533b5d5c5ade66799c8fdb88cc338e781d28cef3322f345b6925e9a"

usage() {
    echo "usage: cpf-gitlab-variant.sh detect|active <project_dir> | base|other <default|mise> | host-ci <file>" >&2
    exit 2
}

detect() {
    local dir="$1"
    if [[ -f "$dir/mise.toml" || -f "$dir/.mise.toml" ]]; then
        echo mise
    else
        echo default
    fi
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
    local src="$1" has_default=0
    [[ -f "$src" ]] || {
        echo "cpf-gitlab-variant.sh: $src not found" >&2
        exit 1
    }
    grep -q '^default:' "$src" && has_default=1
    # The default block goes where the include list ends (the first blank
    # line or top-level key after `include:`), else at the end of the file.
    awk -v img="$MISE_IMAGE" -v has_default="$has_default" '
        function put_default() {
            if (has_default == 0 && !put) {
                print ""
                print "# The mise base names no image: its jobs run in this image."
                print "# jdxcode/mise 2026.12.16-debian, pinned by tag and digest."
                print "default:"
                print "  image: " img
            }
            put = 1
        }
        in_inc && /^$/ { put_default(); in_inc = 0 }
        in_inc && /^[^[:space:]#]/ { put_default(); print ""; in_inc = 0 }
        /^include:/ { in_inc = 1 }
        !/^[[:space:]]*#/ && /gitlab-ci-base\.yml/ {
            sub(/gitlab-ci-base\.yml/, "gitlab-ci-base.mise.yml")
        }
        { print }
        END { put_default() }
    ' "$src"
    if [[ "$has_default" -eq 1 ]]; then
        echo "cpf-gitlab-variant.sh: $src already sets default:; its image must be a jdxcode/mise *-debian image" >&2
    fi
}

[[ $# -eq 2 ]] || usage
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
    *) usage ;;
esac
