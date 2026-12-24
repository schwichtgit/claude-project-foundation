#!/usr/bin/env bash
# shellcheck shell=bash
# cpf-gitlab-level.sh -- pick the feature level of the GitLab CI base from
# the GitLab version a project uses.
#
# cpf ships each GitLab CI base (cpf-gitlab-variant.sh) at two levels, both
# for the same path in the project:
#   safe     scaffold/gitlab/          every GitLab from 14.0
#   current  scaffold/gitlab-current/  GitLab 16.10 or later: a newer push
#                                      also cancels running checks of a
#                                      merge request (rules:interruptible)
# An older GitLab rejects the current file, and with it the whole pipeline.
# So the level is "current" only when the version is known to be new
# enough, and "safe" in every other case.
#
# Usage:
#   cpf-gitlab-level.sh detect <project_dir>
#       print safe or current. The reason goes to stderr. A version glab
#       reports is recorded.
#   cpf-gitlab-level.sh check <project_dir>
#       the same without writing anything, and the level of the CI base the
#       project has now (stderr)
#   cpf-gitlab-level.sh record <project_dir> <version>|unknown
#       keep the user's answer; prints the level that follows from it
#
# In this order:
#   1. "level": "safe" or "current" in .cpf/gitlab.json, set by the project
#   2. gitlab.com, which always runs the newest version
#   3. glab, when it is installed and signed in for the host of the
#      project's own remote; no other host is contacted
#   4. the version recorded in .cpf/gitlab.json for this host; "unknown"
#      there means that the user was asked and does not know
#   5. the user: exit 4, with the question on stderr
#
# .cpf/gitlab.json belongs to the project and should be committed: the
# pipeline compares it with the version it runs on.
#   { "version": "14.10.5", "host": "gitlab.example.com" }
#
# Exit codes: 0 the level is known; 2 usage error; 3 .cpf/gitlab.json
# cannot be used or written; 4 the version is not known, ask the user.
# With 3 and 4 the level printed is safe.

set -euo pipefail

CPF_GL_LIB_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=cpf-project-dir.sh
# shellcheck disable=SC1091
source "$CPF_GL_LIB_DIR/cpf-project-dir.sh"

RECORD=".cpf/gitlab.json"
VERSION_RE='^([0-9]{1,4})\.([0-9]{1,4})([.+-][0-9A-Za-z.+-]*)?$'
# Seconds for one glab call (the host may be behind a VPN that is off).
GLAB_WAIT="${CPF_GLAB_WAIT:-20}"
[[ "$GLAB_WAIT" =~ ^[0-9]{1,4}$ ]] || GLAB_WAIT=20
TMP=""
trap '[[ -z "$TMP" ]] || rm -rf "${TMP:?}"' EXIT

usage() {
    echo "usage: cpf-gitlab-level.sh detect|check <project_dir> | record <project_dir> <version>|unknown" >&2
    exit 2
}

say() { echo "cpf-gitlab-level.sh: $*" >&2; }

# A field of .cpf/gitlab.json as text, empty when absent.
field() { jq -r --arg k "$1" '.[$k] // empty | tostring' "$DIR/$RECORD" 2>/dev/null || true; }

record_usable() {
    [[ -e "$DIR/$RECORD" || -L "$DIR/$RECORD" ]] || return 0
    [[ "$(jq -r type "$DIR/$RECORD" 2>/dev/null || true)" == object ]]
}

level_of() { # <version>
    if [[ "$1" =~ $VERSION_RE ]]; then
        local major="$((10#${BASH_REMATCH[1]}))" minor="$((10#${BASH_REMATCH[2]}))" rest="${BASH_REMATCH[3]}"
        if [[ "$major" -gt 16 || ("$major" -eq 16 && "$minor" -gt 10) ]]; then
            echo current
            return 0
        fi
        # A pre-release of 16.10 may not have the feature yet.
        if [[ "$major" -eq 16 && "$minor" -eq 10 && "$rest" != *-pre* && "$rest" != *-rc* ]]; then
            echo current
            return 0
        fi
    fi
    echo safe
}

warn_floor() { # <version>
    if [[ "$1" =~ $VERSION_RE && "$((10#${BASH_REMATCH[1]}))" -lt 14 ]]; then
        say "GitLab $1 is older than 14.0, the oldest version cpf's CI base is made for"
    fi
}

# Host of a git remote URL, with the port for http(s) only: an ssh port
# says nothing about the web address. Empty for a local path.
host_of_url() {
    local url="$1" rest
    case "$url" in
        http://* | https://*)
            rest="${url#*://}"
            rest="${rest%%/*}"
            rest="${rest##*@}"
            ;;
        ssh://* | git+ssh://* | ssh+git://* | git://*)
            rest="${url#*://}"
            rest="${rest%%/*}"
            rest="${rest##*@}"
            rest="${rest%%:*}"
            ;;
        *://* | /* | ./* | ../*) return 0 ;;
        *:*)
            rest="${url%%:*}"
            [[ "$rest" != */* ]] || return 0
            rest="${rest##*@}"
            ;;
        *) return 0 ;;
    esac
    rest="$(tr '[:upper:]' '[:lower:]' <<<"$rest")"
    # Nothing that glab could read as an option.
    if [[ "$rest" =~ ^[a-z0-9]([a-z0-9._-]*[a-z0-9])?(:[0-9]{1,5})?$ ]]; then
        printf '%s\n' "$rest"
    fi
}

# The host of the project's GitLab remote: the recorded one if a remote
# still has it, else origin, else the first other remote. Hosts that are
# not GitLab are skipped.
project_host() {
    local want="$1" r url host first=""
    while IFS= read -r r; do
        [[ -n "$r" ]] || continue
        url="$(git -C "$DIR" remote get-url "$r" 2>/dev/null)" || continue
        host="$(host_of_url "$url")"
        case "$host" in "" | github.com | ssh.github.com | bitbucket.org) continue ;; esac
        if [[ -n "$want" && "$host" == "$want" ]]; then
            printf '%s\n' "$host"
            return 0
        fi
        [[ -n "$first" ]] || first="$host"
    done < <(
        git -C "$DIR" remote 2>/dev/null | grep -x origin || true
        git -C "$DIR" remote 2>/dev/null | grep -vx origin || true
    )
    printf '%s\n' "$first"
}

# glab with a time limit and no other host than the one it is told: no
# update check, no telemetry, no host or token from the environment (a
# token there may belong to another instance). Its messages are dropped.
glab_bounded() { # <output file> <args...>
    local out="$1" pid n=0 rc=0
    shift
    (
        unset GITLAB_TOKEN GITLAB_ACCESS_TOKEN OAUTH_TOKEN CI_JOB_TOKEN \
            GITLAB_HOST GITLAB_URI GL_HOST GITLAB_REPO GITLAB_API_HOST \
            GLAB_ENABLE_CI_AUTOLOGIN GLAB_DEBUG GLAB_DEBUG_HTTP DEBUG
        export GLAB_CHECK_UPDATE=false CHECK_UPDATE=false GLAB_SEND_TELEMETRY=false \
            GLAB_NO_PROMPT=true NO_PROMPT=true
        cd "$DIR" && exec glab "$@"
    ) >"$out" 2>/dev/null </dev/null &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if [[ "$n" -ge $((GLAB_WAIT * 5)) ]]; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            return 124
        fi
        sleep 0.2
        n=$((n + 1))
    done
    wait "$pid" || rc=$?
    return "$rc"
}

# The version glab reports for <host>, or empty.
glab_version() {
    local host="$1" v
    command -v glab >/dev/null 2>&1 || return 0
    TMP="$(mktemp -d)"
    # Fails without a request when glab is not signed in for this host.
    glab_bounded "$TMP/status" auth status --hostname "$host" || return 0
    glab_bounded "$TMP/version" api version --hostname "$host" || return 0
    v="$(jq -r '.version // empty | strings' "$TMP/version" 2>/dev/null || true)"
    if [[ "$v" =~ $VERSION_RE ]]; then printf '%s\n' "$v"; fi
}

write_record() { # <version> <host>
    local text
    if ! cpf_file_in_project "$DIR" "$RECORD" || ! record_usable; then
        say "$RECORD is not a JSON file of the project that can be written; the version was not recorded"
        return 1
    fi
    text="$({ cat "$DIR/$RECORD" 2>/dev/null || echo '{}'; } \
        | jq --arg v "$1" --arg h "$2" '.version = $v | if $h == "" then del(.host) else .host = $h end')" || return 1
    mkdir -p "$DIR/.cpf"
    printf '%s\n' "$text" >"$DIR/$RECORD" || return 1
}

# major.minor: a patch release is no reason to change the file.
series() { sed -E 's/^([0-9]+\.[0-9]+).*/\1/' <<<"$1"; }

# The same host, as far as the names say: an ssh alias has no dot and
# cannot be compared, and a port does not count.
same_host() {
    local a="${1%%:*}" b="${2%%:*}"
    [[ -z "$a" || -z "$b" || "$a" != *.* || "$b" != *.* || "$a" == "$b" ]]
}

# resolve <write: 0|1>: LEVEL, and the exit code.
resolve() {
    local write="$1" level version host known v
    LEVEL=safe
    if ! record_usable; then
        say "$RECORD is not a JSON object; fix or remove it. Using the safe level."
        return 3
    fi
    level="$(field level)"
    version="$(field version)"
    known="$(field host)"
    if [[ -n "$level" ]]; then
        case "$level" in
            safe | current) ;;
            *)
                say "$RECORD: \"level\" must be \"safe\" or \"current\", not \"$level\". Using the safe level."
                return 3
                ;;
        esac
        LEVEL="$level"
        say "$level: set in $RECORD"
        if [[ "$level" == current && "$version" =~ $VERSION_RE && "$(level_of "$version")" == safe ]]; then
            say "but GitLab $version is recorded there, which rejects the current level: 16.10 is needed"
        fi
        return 0
    fi
    host="$(project_host "$known")"
    if [[ "$host" == gitlab.com ]]; then
        LEVEL=current
        say "current: gitlab.com always runs the newest version"
        return 0
    fi
    v=""
    [[ -z "$host" ]] || v="$(glab_version "$host")"
    if [[ -n "$v" ]]; then
        LEVEL="$(level_of "$v")"
        say "$LEVEL: glab reports GitLab $v on $host"
        warn_floor "$v"
        if [[ "$(series "$v")" != "$(series "$version")" || "$known" != "$host" ]]; then
            [[ -z "$version" ]] || say "$RECORD records version $version${known:+ on $known}"
            if [[ "$write" -eq 1 ]]; then
                if write_record "$v" "$host"; then say "recorded in $RECORD"; fi
            fi
        fi
        return 0
    fi
    if [[ -n "$version" ]] && same_host "$known" "$host"; then
        if [[ "$version" == unknown ]]; then
            say "safe: $RECORD says that the version is not known"
            return 0
        elif [[ "$version" =~ $VERSION_RE ]]; then
            LEVEL="$(level_of "$version")"
            say "$LEVEL: GitLab $version, as recorded in $RECORD. glab could not confirm it: if GitLab was upgraded since, record the new version"
            warn_floor "$version"
            return 0
        fi
        say "$RECORD: \"$version\" is not a GitLab version"
    elif [[ -n "$version" ]]; then
        say "$RECORD records GitLab $version on $known, but the project's remote is on $host"
    fi
    say "the GitLab version of this project is not known."
    echo "  Which GitLab version does ${host:-the GitLab instance of this project} run? [X.Y / unknown]" >&2
    echo "  It is on the Help page: https://${host:-<host>}/help (sign in first)." >&2
    echo "  Until this is answered cpf uses the safe level, which works on every GitLab from 14.0." >&2
    return 4
}

# The level of the CI base the project includes now.
installed() {
    local variant rel
    variant="$("${BASH:-bash}" "$CPF_GL_LIB_DIR/cpf-gitlab-variant.sh" active "$DIR")"
    rel="$("${BASH:-bash}" "$CPF_GL_LIB_DIR/cpf-gitlab-variant.sh" base "$variant")"
    if [[ ! -f "$DIR/$rel" ]]; then
        echo "none ($rel is missing)"
    else
        sed -n 's/^# Feature level: \([a-z]*\) .*/\1/p' "$DIR/$rel" | grep . \
            || echo "older ($rel names no level)"
    fi
}

[[ $# -ge 2 ]] || usage
CMD="$1"
case "$CMD" in
    detect | check) [[ $# -eq 2 ]] || usage ;;
    record) [[ $# -eq 3 ]] || usage ;;
    *) usage ;;
esac
cpf_require_project_dir cpf-gitlab-level.sh "$2" || exit 2
DIR="$(cd -P -- "$2" && pwd -P)"
LEVEL=safe
rc=0
case "$CMD" in
    detect)
        resolve 1 || rc=$?
        ;;
    check)
        resolve 0 || rc=$?
        now="$(installed)"
        say "the project's CI base: $now"
        if [[ "$now" == current && "$LEVEL" == safe && "$rc" -eq 0 ]]; then
            say "GitLab older than 16.10 rejects that file, and no pipeline runs"
        fi
        ;;
    record)
        answer="${3#v}"
        if [[ "$answer" != unknown && ! "$answer" =~ $VERSION_RE ]]; then
            say "not a GitLab version: \"$3\" (as in 14.10 or 17.5.2-ee, or unknown)"
            exit 2
        fi
        write_record "$answer" "$(project_host "$(field host)")" || { echo safe; exit 3; }
        LEVEL="$(level_of "$answer")"
        say "$LEVEL: version $answer recorded in $RECORD"
        warn_floor "$answer"
        level="$(field level)"
        if [[ -n "$level" && "$level" != "$LEVEL" ]]; then
            say "\"level\": \"$level\" in $RECORD goes first"
            case "$level" in safe | current) LEVEL="$level" ;; *) LEVEL=safe ;; esac
        fi
        ;;
esac
echo "$LEVEL"
exit "$rc"
