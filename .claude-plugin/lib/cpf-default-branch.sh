#!/usr/bin/env bash
# shellcheck shell=bash
# cpf-default-branch.sh -- the default branch in cpf's GitHub workflows.
#
# The workflow templates say `branches: [main]`. In a repository whose
# default branch has another name neither a push nor a pull request starts
# them, and nothing says so: no CI at all. These files belong to the project
# once they are there (skip and review tier), so the name goes in when they
# are written, and upgrade compares them with the name in place. No
# overwrite-tier file has a branch name in it.
#
# Usage:
#   cpf-default-branch.sh detect <project_dir>
#       print the name; the reason goes to stderr. In this order: origin/HEAD
#       in this clone, if that branch still exists; gh, when it is installed
#       and signed in for github.com and origin is there; the current branch,
#       when it is the only one.
#       Exit 4: not known, ask the user.
#   cpf-default-branch.sh add <project_dir> <branch> <relpath> <template>
#       write the template with that name to <relpath>, unless it exists
#   cpf-default-branch.sh diff <project_dir> <branch> <relpath> <template>
#       what write would change, as a unified diff; the output and exit code
#       of cpf-managed-file.sh review. Exit 1: ask.
#   cpf-default-branch.sh decline <project_dir> <branch> <relpath> <template>
#       the user says no to that: diff does not show it again until the
#       template or the branch changes
#   cpf-default-branch.sh write <project_dir> <branch> <relpath> <template>
#       the same as add, and replaces an existing file
#   cpf-default-branch.sh check <project_dir> <branch>
#       report every workflow that runs cpf's checks or CodeQL and is
#       limited to other branches ("never starts"), or has a filter this
#       script does not read ("cannot tell"). Writes nothing. Exit 1: there
#       is one.
#
# A template without the line `branches: [main]` is used as it is.
#
# Exit codes: 0 ok; 1 see above, or not written; 2 usage error; 4 ask.

set -euo pipefail

CPF_DB_LIB_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=cpf-project-dir.sh
# shellcheck disable=SC1091
source "$CPF_DB_LIB_DIR/cpf-project-dir.sh"

GH_WAIT="${CPF_GH_WAIT:-15}"
[[ "$GH_WAIT" =~ ^[0-9]{1,4}$ ]] || GH_WAIT=15
TMP=""
trap '[[ -z "$TMP" ]] || rm -rf "${TMP:?}"' EXIT

say() { echo "cpf-default-branch.sh: $*" >&2; }
usage() {
    echo "usage: cpf-default-branch.sh detect <project_dir> | check <project_dir> <branch> | add|diff|decline|write <project_dir> <branch> <relpath> <template>" >&2
    exit 2
}

# gh with a time limit, and without a host or token from the environment.
gh_bounded() {
    local pid n=0
    (
        unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN GH_HOST GH_REPO GH_DEBUG DEBUG
        export GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1
        cd "$DIR" && exec gh "$@"
    ) >"$TMP/gh" 2>/dev/null </dev/null &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if [[ "$n" -ge $((GH_WAIT * 5)) ]]; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            return 124
        fi
        sleep 0.2
        n=$((n + 1))
    done
    wait "$pid"
}

gh_default() {
    local url repo
    command -v gh >/dev/null 2>&1 || return 1
    url="$(git -C "$DIR" remote get-url origin 2>/dev/null)" || return 1
    case "$url" in
        *github.com[:/]*) repo="${url##*github.com}" ;;
        *) return 1 ;;
    esac
    repo="${repo#[:/]}"
    repo="${repo#443/}" # ssh.github.com:443
    repo="${repo%/}"
    repo="${repo%.git}"
    [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && "$repo" != -* ]] || return 1
    gh_bounded auth status --hostname github.com || return 1
    gh_bounded repo view "$repo" --json defaultBranchRef --jq .defaultBranchRef.name || return 1
    cat "$TMP/gh"
}

valid() { [[ "$1" != -* ]] && git check-ref-format "refs/heads/$1" 2>/dev/null; }

detect() {
    local b n
    if ! git -C "$DIR" rev-parse --git-dir >/dev/null 2>&1; then
        say "not a git repository"
        exit 2
    fi
    b="$(git -C "$DIR" symbolic-ref -q refs/remotes/origin/HEAD || true)"
    # After a rename on the server the old name stays there.
    [[ -z "$b" ]] || git -C "$DIR" show-ref --verify -q "$b" || b=""
    b="${b#refs/remotes/origin/}"
    # Here, not in gh_default: that runs in a subshell of its own.
    TMP="$(mktemp -d)"
    if [[ -n "$b" ]] && valid "$b"; then
        say "$b: origin/HEAD in this clone"
    elif b="$(gh_default)" && [[ -n "$b" ]] && valid "$b"; then
        say "$b: gh reports it for origin"
    else
        b="$(git -C "$DIR" symbolic-ref -q --short HEAD || true)"
        n="$(git -C "$DIR" for-each-ref --format='%(refname)' refs/heads refs/remotes \
            | sed -e 's#^refs/heads/##' -e 's#^refs/remotes/[^/]*/##' | sort -u | grep -vxF -e "$b" -e HEAD || true)"
        if [[ -z "$b" || -n "$n" ]]; then
            say "the default branch of this repository is not known."
            echo "  Which branch do pull requests go to? cpf's workflows run for that branch only." >&2
            exit 4
        fi
        say "$b: the only branch of this repository"
    fi
    printf '%s\n' "$b"
}

# The name as a YAML value; + and a leading ! have a meaning in a filter.
yaml_name() {
    local v="$1" sq="'"
    if [[ "$v" =~ ^[A-Za-z][A-Za-z0-9_/-]*$ ]] \
        && ! grep -qixE 'y|n|yes|no|on|off|true|false|null' <<<"$v"; then
        printf '%s' "$v"
        return
    fi
    v="$(sed -e 's/+/\\+/g' -e 's/^!/\\!/' -e "s/$sq/$sq$sq/g" <<<"$v")"
    printf "'%s'" "$v"
}

render() { # <branch> <template>
    CPF_BRANCH="$(yaml_name "$1")" awk '
        /^ *branches: \[main\]$/ {
            match($0, /^ */)
            print substr($0, 1, RLENGTH) "branches: [" ENVIRON["CPF_BRANCH"] "]"
            next
        }
        { print }' "$2"
}

write() { # <relpath> <template>
    if ! cpf_file_in_project "$DIR" "$1"; then
        say "$1 is a symlink, a directory, or not inside the project; not written"
        exit 1
    fi
    mkdir -p "$(dirname "$DIR/$1")"
    render "$BRANCH" "$2" >"$DIR/$1"
    echo "written: $1 (default branch: $BRANCH)"
}

# Print "<event> <branches>" for push and pull_request when the workflow
# limits them to branches. It reads `branches:` with a list in brackets on
# that line or with one item per line; for any other filter: "<event> :".
filters() {
    awk '
        function flush() {
            if (inlist && list == "") odd = 1
            if (event != "" && odd) print event " :"
            else if (event != "" && list != "") print event list
            list = ""
            inlist = odd = 0
        }
        function add(v) {
            gsub(/^[ \t]+|[ \t\r]+$/, "", v)
            # An alias, or an escape in double quotes.
            if (v ~ /^[*&]/ || v ~ /^".*\\/) odd = 1
            gsub(/^["\047]|["\047]$/, "", v)
            gsub(/\047\047/, "\047", v)
            if (v != "") list = list " " v
        }
        /^[ \t]*(#|\r?$)/ { next }
        { sub(/[ \t]+#.*$/, "") }
        /^["\047]?on["\047]?:/ {
            on = 1
            if ($0 ~ /branches|: *[*&]/) print "on :"
            next
        }
        /^[^ \t]/ { flush(); on = 0; event = ""; next }
        !on { next }
        { match($0, /^ */); ind = RLENGTH }
        inlist && $0 ~ /^ *- / && ind >= list_ind { v = $0; sub(/^ *- /, "", v); add(v); next }
        inlist { if (list == "") odd = 1; inlist = 0 }
        $0 ~ /^ *[a-z_]+:/ && (event_ind == 0 || ind <= event_ind) {
            flush()
            event = $1
            sub(/:.*$/, "", event)
            if ($0 ~ /branches|: *[*&]/) odd = 1
            if (event != "push" && event != "pull_request" && event != "pull_request_target") event = ""
            event_ind = ind
            next
        }
        /^ *["\047]?branches-ignore/ { odd = 1 }
        /^ *["\047]?branches["\047]?:/ {
            v = $0
            sub(/^ *["\047]?branches["\047]?: */, "", v)
            if (v ~ /^\[.*\] *\r?$/) {
                gsub(/^\[|\] *\r?$/, "", v)
                k = split(v, parts, ",")
                for (i = 1; i <= k; i++) add(parts[i])
            } else if (v ~ /^\r?$/) {
                inlist = 1
                list_ind = ind
            } else odd = 1
        }
        END { flush() }
    ' "$1"
}

# Does a filter pattern of GitHub match the branch? 0 yes, 1 no, 2 not a
# pattern. "**" is anything, "*" anything but a slash; ? + and [] have the
# same meaning as in a regular expression, and so has a backslash.
matches() { # <pattern>
    local re
    re="$(sed -e 's/[.(){}|^$]/\\&/g' -e 's/\*\*/~/g' -e 's#\*#[^/]*#g' -e 's/~/.*/g' <<<"$1")"
    grep -qE -- "^($re)\$" 2>/dev/null <<<"$BRANCH"
}

check() {
    local f rel event list p hit rc found=0
    for f in "$DIR"/.github/workflows/*.yml "$DIR"/.github/workflows/*.yaml; do
        [[ -f "$f" ]] || continue
        grep -vE '^[[:space:]]*#' "$f" | grep -E 'workflows/ci-base\.yml|\.cpf/runtime/|github/codeql-action/' >/dev/null || continue
        rel="${f#"$DIR"/}"
        while read -r event list; do
            # The last pattern that matches decides; "!x" takes away.
            hit=0
            set -f
            for p in $list; do
                rc=0
                case "$p" in
                    :) rc=2 ;;
                    '!'*) matches "${p#!}" || rc=$? ;;
                    '\!'*) matches "${p#?}" || rc=$? ;;
                    *) matches "$p" || rc=$? ;;
                esac
                case "$rc:$p" in
                    0:!*) hit=0 ;;
                    0:*) hit=1 ;;
                    1:*) ;;
                    *) hit=2; break ;;
                esac
            done
            set +f
            [[ "$hit" -ne 1 ]] || continue
            found=1
            if [[ "$hit" -eq 2 ]]; then
                echo "$rel: $event: cannot tell whether it runs for the default branch, $BRANCH. Look at the branch filter in that file"
                continue
            fi
            echo "$rel: $event runs only for: $list. The default branch is $BRANCH: add it, or this workflow never starts for it"
        done < <(filters "$f")
    done
    [[ "$found" -eq 1 ]] || echo "Every workflow that runs cpf's checks covers $BRANCH."
    return "$found"
}

[[ $# -ge 2 ]] || usage
CMD="$1"
case "$CMD:$#" in
    detect:2 | check:3 | add:5 | diff:5 | decline:5 | write:5) ;;
    *) usage ;;
esac
cpf_require_project_dir cpf-default-branch.sh "$2" || exit 2
DIR="$(cd -P -- "$2" && pwd -P)"
if [[ "$CMD" == detect ]]; then
    detect
    exit
fi
BRANCH="$3"
if ! valid "$BRANCH"; then
    say "not a branch name: '$BRANCH'"
    exit 2
fi
if [[ "$CMD" == check ]]; then
    check
    exit
fi
if [[ ! -f "$5" ]]; then
    say "template not found: $5"
    exit 2
fi
case "$CMD" in
    add)
        if [[ -e "$DIR/$4" || -L "$DIR/$4" ]]; then
            echo "exists: $4 (not changed)"
        else
            write "$4" "$5"
        fi
        ;;
    write) write "$4" "$5" ;;
    diff | decline)
        [[ "$CMD" == decline ]] || CMD=review
        TMP="$(mktemp -d)"
        render "$BRANCH" "$5" >"$TMP/new"
        "${BASH:-bash}" "$CPF_DB_LIB_DIR/cpf-managed-file.sh" "$CMD" "$DIR" "$4" "$TMP/new"
        ;;
esac
