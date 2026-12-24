#!/bin/bash
# shellcheck shell=bash
# cpf checks runtime: the single implementation of cpf's quality checks.
# Every boundary calls this script; none re-implements a check.
#
#   verify.sh --boundary agent          Claude Code Stop hook (plugin shim)
#   verify.sh --boundary git [--staged] git pre-commit hook
#   verify.sh --boundary ci             CI templates (GitHub, GitLab, Jenkins)
#   ... [--report <file>]               also write the per-gate JSON record
#                                       there (default: the git dir's
#                                       cpf-verify-report.json; env
#                                       CPF_VERIFY_REPORT)
#
# What runs where:
#   static linters   prettier, markdownlint, shellcheck over the file sets
#                    in .cpf/policy.json (all boundaries; staged files only
#                    with --staged)
#   language lint    eslint, ruff check + format --check (or black),
#                    gofmt, go vet, YAML syntax: over the files that differ
#                    from HEAD (agent), the staged files (git), or every
#                    tracked file (ci)
#   project checks   verify-quality orchestrator: built-in walk, `task`, or
#                    `custom` (agent)
#
# With --staged every linter reads what the commit contains, not the
# working tree (_cpf_prepare_lint_root).
#
# Exit codes: 0 pass (possibly with warnings), 2 at least one check failed.
# A check that has files in scope but cannot run fails. So does a run that
# stops before it is finished (an internal error): at every boundary,
# nothing that was not checked may pass. Only an environment that cannot run
# any check, one without jq, lets the agent boundary through.
#
# Paths: the project root is $CLAUDE_PROJECT_DIR, else the git top level,
# else $PWD. It is never derived from this script's location, which may be
# a symlink or a copy. Runtime files are found relative to this script.
#
# REMOVE AT v0.2.0 markers tag the legacy fallback (no .cpf/policy.json).

set -euo pipefail

BOUNDARY="agent"
STAGED_MODE="all"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --boundary)
            BOUNDARY="${2:-}"
            shift 2
            ;;
        --boundary=*)
            BOUNDARY="${1#--boundary=}"
            shift
            ;;
        --staged)
            STAGED_MODE="--staged"
            shift
            ;;
        --report)
            CPF_VERIFY_REPORT="${2:-}"
            shift 2
            ;;
        --report=*)
            CPF_VERIFY_REPORT="${1#--report=}"
            shift
            ;;
        *)
            echo "verify.sh: unknown argument: $1" >&2
            exit 2
            ;;
    esac
done
case "$BOUNDARY" in
    agent | git | ci) ;;
    *)
        echo "verify.sh: --boundary must be agent, git, or ci (got \"$BOUNDARY\")" >&2
        exit 2
        ;;
esac
# Which files the static linters see: staged (git --staged), committed
# only (ci), or tracked plus untracked-not-ignored (agent).
FILE_MODE="$STAGED_MODE"
if [[ "$BOUNDARY" == "ci" && "$STAGED_MODE" == "all" ]]; then
    FILE_MODE="--tracked"
fi

# jq must run, not only exist: a version manager's shim without a version
# fails on every call, and an unread policy turns the linters off.
if ! jq -n . >/dev/null 2>&1; then
    if command -v jq >/dev/null 2>&1; then
        echo "cpf: jq does not run ($(command -v jq)); checks cannot run (run /cpf:specforge doctor)" >&2
    else
        echo "cpf: jq not found; checks cannot run (run /cpf:specforge doctor)" >&2
    fi
    [[ "$BOUNDARY" == "agent" ]] && exit 0
    exit 2
fi

# From here on the run must reach _cpf_write_report, which marks it as
# finished. Any other way out (set -e, set -u, a signal) is an internal
# error and fails. The status the shell reports is not used: bash 3.2 gives
# 0 to an EXIT trap after an unbound variable.
_CPF_TMP=""
_CPF_FINISHED=0
_CPF_SIGNAL=""
_cpf_on_exit() {
    set +eu
    local rc=0 why
    if [[ "$_CPF_FINISHED" -ne 1 ]]; then
        rc=2
        why="internal error"
        if [[ -n "$_CPF_SIGNAL" ]]; then
            why="interrupted (SIG$_CPF_SIGNAL)"
        fi
        why="$why${_CPF_GATE_TITLE:+ in the gate \"$_CPF_GATE_TITLE\"}: the checks did not finish, so the run fails"
        echo "cpf: $why" >&2
        FAILED=$((${FAILED:-0} + 1))
        if declare -F _cpf_write_report >/dev/null; then
            _CPF_GATE_LOG=""
            _CPF_OUT="$why"
            _cpf_gate_end
            _cpf_write_report
        fi
    elif [[ "$FAILED" -gt 0 ]]; then
        rc=2
    fi
    if [[ -n "$_CPF_TMP" ]]; then
        rm -rf "${_CPF_TMP:?}"
    fi
    exit "$rc"
}
trap '_cpf_on_exit' EXIT
trap '_CPF_SIGNAL=HUP; exit 2' HUP
trap '_CPF_SIGNAL=INT; exit 2' INT
trap '_CPF_SIGNAL=TERM; exit 2' TERM

PROJECT_ROOT="${CLAUDE_PROJECT_DIR:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
# Checks run from other directories: both paths must be absolute.
if [[ "$PROJECT_ROOT" != /* ]]; then
    PROJECT_ROOT="$(cd "$PROJECT_ROOT" && pwd)"
fi
if [[ -n "${GIT_INDEX_FILE:-}" && "$GIT_INDEX_FILE" != /* ]]; then
    GIT_INDEX_FILE="$PWD/$GIT_INDEX_FILE"
    export GIT_INDEX_FILE
fi
export CPF_PROJECT_ROOT="$PROJECT_ROOT"
CPF_RUNTIME_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

# ---------------------------------------------------------------------------
# Per-gate record (observability). Each top-level gate runs through
# _cpf_gate, which notes its verdict, duration, and the tool it resolved.
# The record is written as JSON at the end of the run; report.sh renders
# it for CI. In GitHub Actions and GitLab CI each gate's log is also a
# collapsible group. None of this may change the verdict: every step is
# guarded.
# ---------------------------------------------------------------------------
_CPF_GATES_JSONL=""
_CPF_RUN_START_MS=""

_cpf_now_ms() {
    if [[ -n "${EPOCHREALTIME:-}" ]]; then
        local t="${EPOCHREALTIME/[.,]/}"
        printf '%s\n' "${t:0:13}"
    else
        printf '%s000\n' "$(date +%s)"
    fi
}

_cpf_section_start() {
    local id="$1" title="$2"
    if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
        echo "::group::$title"
    elif [[ "${GITLAB_CI:-}" == "true" ]]; then
        printf '\033[0Ksection_start:%s:cpf_%s[collapsed=false]\r\033[0K%s\n' "$(date +%s)" "$id" "$title"
    fi
    return 0
}

_cpf_section_end() {
    local id="$1"
    if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
        echo "::endgroup::"
    elif [[ "${GITLAB_CI:-}" == "true" ]]; then
        printf '\033[0Ksection_end:%s:cpf_%s\r\033[0K\n' "$(date +%s)" "$id"
    fi
    return 0
}

# _cpf_gate_begin <id> <title> ... run the gate ... _cpf_gate_end
# The gate function is called directly between the two (not passed as an
# argument), so it runs in this shell and shellcheck can follow it.
_CPF_GATE_ID=""
_CPF_GATE_TITLE=""
_CPF_GATE_F0=0
_CPF_GATE_W0=0
_CPF_GATE_C0=0
_CPF_GATE_T0=0
_cpf_gate_begin() {
    _CPF_GATE_ID="$1"
    _CPF_GATE_TITLE="$2"
    _CPF_GATE_F0="$FAILED"
    _CPF_GATE_W0="$WARNINGS"
    _CPF_GATE_C0="$CHECKS_RUN"
    _CPF_GATE_T0="$(_cpf_now_ms)"
    CPF_TOOL_SOURCE=""
    CPF_TOOL_CMD=()
    CPF_GATE_FILES=""
    _CPF_OUT=""
    _CPF_GATE_LOG=""
    _cpf_section_start "$_CPF_GATE_ID" "$_CPF_GATE_TITLE"
}

# The tool a gate ran: CPF_TOOL_CMD[0], or for `env VAR=x ... <tool>` (the
# mise node wrapper) the first word after the assignments.
_cpf_gate_tool() {
    local w seen_env=0
    for w in "${CPF_TOOL_CMD[@]:-}"; do
        if [[ "$seen_env" -eq 0 && "$w" == "env" ]]; then
            seen_env=1
            continue
        fi
        [[ "$seen_env" -eq 1 && "$w" == *=* ]] && continue
        printf '%s\n' "$w"
        return 0
    done
}

_cpf_gate_end() {
    local t1 verdict detail=""
    [[ -n "$_CPF_GATE_ID" ]] || return 0
    _cpf_section_end "$_CPF_GATE_ID"
    t1="$(_cpf_now_ms)"
    if [[ "$FAILED" -gt "$_CPF_GATE_F0" ]]; then
        verdict="fail"
    elif [[ "$WARNINGS" -gt "$_CPF_GATE_W0" ]]; then
        verdict="warn"
    elif [[ "$CHECKS_RUN" -eq "$_CPF_GATE_C0" && -z "$CPF_GATE_FILES" ]]; then
        verdict="skipped"
    else
        verdict="pass"
    fi
    if [[ "$verdict" == "fail" || "$verdict" == "warn" ]]; then
        # What the gate's failing checks printed; the last output otherwise.
        detail="$(_cpf_tail 40 300 <<<"${_CPF_GATE_LOG:-${_CPF_OUT:-}}")" || detail=""
    fi
    jq -nc --arg id "$_CPF_GATE_ID" --arg title "$_CPF_GATE_TITLE" --arg verdict "$verdict" \
        --argjson ms "$((t1 - _CPF_GATE_T0))" \
        --argjson failed "$((FAILED - _CPF_GATE_F0))" \
        --argjson warnings "$((WARNINGS - _CPF_GATE_W0))" \
        --argjson checks "$((CHECKS_RUN - _CPF_GATE_C0))" --arg files "${CPF_GATE_FILES:-}" \
        --arg tool "$(_cpf_gate_tool)" --arg source "${CPF_TOOL_SOURCE:-}" \
        --arg detail "$detail" \
        '{id: $id, title: $title, verdict: $verdict, duration_ms: $ms,
          failed: $failed, warnings: $warnings, checks: $checks,
          files: (if $files == "" then null else ($files | tonumber) end),
          tool: (if $tool == "" then null else $tool end),
          tool_source: (if $source == "" then null else $source end),
          detail: (if $detail == "" then null else $detail end)}' \
        >>"$_CPF_GATES_JSONL" 2>/dev/null || true
    _CPF_GATE_ID=""
    _CPF_GATE_TITLE=""
    return 0
}

_cpf_report_path() {
    if [[ -n "${CPF_VERIFY_REPORT:-}" ]]; then
        printf '%s\n' "$CPF_VERIFY_REPORT"
        return 0
    fi
    local gd
    gd="$(git -C "$PROJECT_ROOT" rev-parse --absolute-git-dir 2>/dev/null)" || return 1
    printf '%s/cpf-verify-report.json\n' "$gd"
}

# Every run ends with this: it also marks the run as finished.
_cpf_write_report() {
    _CPF_FINISHED=1
    [[ -n "$_CPF_GATES_JSONL" && -f "$_CPF_GATES_JSONL" ]] || return 0
    local out end verdict="pass"
    out="$(_cpf_report_path)" || { rm -f "$_CPF_GATES_JSONL"; return 0; }
    end="$(_cpf_now_ms)"
    [[ "$WARNINGS" -gt 0 ]] && verdict="warn"
    [[ "$FAILED" -gt 0 ]] && verdict="fail"
    jq -s --arg boundary "$BOUNDARY" --arg verdict "$verdict" \
        --arg version "$(cat "$CPF_RUNTIME_DIR/VERSION" 2>/dev/null || echo unknown)" \
        --argjson ms "$((end - _CPF_RUN_START_MS))" \
        --argjson failed "$FAILED" --argjson warnings "$WARNINGS" \
        --argjson checks "$CHECKS_RUN" \
        '{schema: 1, boundary: $boundary, runtime_version: $version,
          verdict: $verdict, duration_ms: $ms, failed: $failed,
          warnings: $warnings, checks: $checks, gates: .}' \
        "$_CPF_GATES_JSONL" >"$out.tmp" 2>/dev/null || true
    if [[ -s "$out.tmp" ]]; then
        mv -f "$out.tmp" "$out" 2>/dev/null || true
    fi
    rm -f "$out.tmp" 2>/dev/null || true
    rm -f "$_CPF_GATES_JSONL"
    return 0
}

_CPF_RUN_START_MS="$(_cpf_now_ms)"
# Everything the run writes for itself: file lists, the staged tree, the
# gate records. Physical path: tools print it, and output maps it back.
if ! _CPF_TMP="$(mktemp -d "${TMPDIR:-/tmp}/cpf-verify.XXXXXX")"; then
    _CPF_TMP=""
    echo "cpf: cannot create a temporary directory in ${TMPDIR:-/tmp}" >&2
    exit 2
fi
_CPF_TMP="$(cd -P "$_CPF_TMP" && pwd -P)"
_CPF_GATES_JSONL="$_CPF_TMP/gates.jsonl"
: >"$_CPF_GATES_JSONL"
POLICY_LIB="$CPF_RUNTIME_DIR/lib/cpf-policy.sh"
# shellcheck source=lib/cpf-tools.sh
# shellcheck disable=SC1091
source "$CPF_RUNTIME_DIR/lib/cpf-tools.sh"

# Per-run state shared between dispatchers and the legacy walker.
FAILED=0
WARNINGS=0
CHECKS_RUN=0


# Lines of tool output shown under a FAIL/WARN/INTERNAL line, and the
# per-line character cap. Overridable for tests and noisy tools.
CPF_OUTPUT_TAIL_LINES="${CPF_OUTPUT_TAIL_LINES:-20}"
CPF_OUTPUT_LINE_CHARS="${CPF_OUTPUT_LINE_CHARS:-240}"

# Run "$@" with stdout+stderr captured. Sets _CPF_RC and _CPF_OUT. The
# `|| _CPF_RC=$?` form keeps a failing tool from tripping the ERR trap
# (which would exit 0 and silently pass the gate).
_cpf_capture() {
    _CPF_RC=0
    _CPF_OUT="$("$@" 2>&1)" || _CPF_RC=$?
}

# _cpf_tail <lines> <chars>: the last lines of stdin, each cut to <chars>
# bytes, with paths in the staged tree shown as project paths. A carriage
# return becomes a space: GitHub Actions reads it as a line end, so a file
# name holding one could start a line with a workflow command. LC_ALL=C:
# tool output may be invalid UTF-8, on which the BSD tools stop.
_cpf_tail() {
    LC_ALL=C tail -n "$1" | LC_ALL=C tr '\r' ' ' \
        | CPF_MAP_FROM="$_CPF_TMP/index" CPF_MAP_TO="$PROJECT_ROOT" LC_ALL=C awk '
            BEGIN { from = ENVIRON["CPF_MAP_FROM"]; to = ENVIRON["CPF_MAP_TO"]; n = length(from) }
            {
                line = $0
                out = ""
                while ((i = index(line, from)) > 0) {
                    out = out substr(line, 1, i - 1) to
                    line = substr(line, i + n)
                }
                print out line
            }' \
        | LC_ALL=C cut -c "1-$2"
}

# Same as _cpf_capture, but runs "$@" from $PROJECT_ROOT. The cd happens
# inside the command substitution's subshell, so it does not leak.
_cpf_capture_in_root() {
    _CPF_RC=0
    _CPF_OUT="$(cd "$PROJECT_ROOT" && "$@" 2>&1)" || _CPF_RC=$?
}

# Same as _cpf_capture, but runs "$@" from <dir>. Callers pass the
# directory instead of wrapping the check in `(cd dir && run_check ...)`:
# that subshell would drop the FAILED and WARNINGS counts, so a failing
# check printed FAIL and the run still passed.
_cpf_capture_in_dir() {
    local dir="$1"
    shift
    _CPF_RC=0
    _CPF_OUT="$(cd "$dir" && "$@" 2>&1)" || _CPF_RC=$?
}

# Print a line of cpf's own that holds a file or directory name. The name
# may hold a newline or carriage return, and the text after it would start a
# line of the log: in GitHub Actions a workflow command.
_cpf_say() {
    printf '%s\n' "${1//[[:cntrl:]]/?}"
}

# Print the tail of the last captured output to stderr so the agent can see
# which file/rule/test failed, and keep it for the gate's record. No-op when
# the tool printed nothing. Never fails: callers count the result first and
# print second, so output that cannot be printed cannot lose a failure.
_cpf_emit_tail() {
    [[ -n "${_CPF_OUT:-}" ]] || return 0
    local text="" line
    text="$(_cpf_tail "$CPF_OUTPUT_TAIL_LINES" "$CPF_OUTPUT_LINE_CHARS" <<<"$_CPF_OUT")" || true
    [[ -n "$text" ]] || return 0
    _CPF_GATE_LOG+="$text"$'\n'
    while IFS= read -r line; do
        printf '      | %s\n' "$line"
    done <<<"$text" >&2 || true
    return 0
}

# Stop the run: nothing after this point can be checked. Args: one line,
# then the message of the tool that failed.
_cpf_abort() {
    FAILED=$((FAILED + 1))
    _cpf_say "  FAIL: $1" >&2
    _CPF_GATE_LOG="FAIL: $1"$'\n'
    _CPF_OUT="${2:-}"
    _cpf_emit_tail
    _cpf_gate_end
    _cpf_write_report
    echo "" >&2
    echo "Quality gate FAILED: the remaining checks did not run." >&2
    exit 2
}

# ---------------------------------------------------------------------------
# File sets and the tree the linters read.
# ---------------------------------------------------------------------------

# _cpf_load_files <tool> [default-include...]: the tool's files, as a
# NUL-separated list in the file _CPF_LIST. Sets _CPF_COUNT.
_cpf_load_files() {
    local tool="$1"
    shift
    _CPF_LIST="$_CPF_TMP/files.$tool"
    cpf_tool_files "$tool" "$FILE_MODE" "$@" >"$_CPF_LIST"
    _cpf_count_files "$_CPF_LIST"
}

_cpf_count_files() {
    local f
    _CPF_COUNT=0
    while IFS= read -r -d '' f; do
        _CPF_COUNT=$((_CPF_COUNT + 1))
    done <"$1"
}

# The directory the linters run in. Without --staged: the project root.
#
# With --staged: a tree with the content of the commit. That is the project
# root itself when nothing on disk differs from the index (`git add -A`,
# `git commit -a`), else a copy of the whole index in the temp directory:
# `shellcheck -x`, go vet, and eslint read files besides the staged ones, so
# a copy of only those would give another verdict than CI. Ignored files
# (node_modules, .venv, generated code) are linked into the copy.
# Untracked files are not: a commit that needs one is broken without it.
#
# Call it in this shell, not in $(...): it sets CPF_LINT_ROOT once.
CPF_LINT_ROOT=""
_cpf_prepare_lint_root() {
    [[ -z "$CPF_LINT_ROOT" ]] || return 0
    if [[ "$STAGED_MODE" != "--staged" ]] || _cpf_index_is_on_disk; then
        CPF_LINT_ROOT="$PROJECT_ROOT"
        return 0
    fi
    local err="$_CPF_TMP/index.err" prefix
    if ! prefix="$(cd "$PROJECT_ROOT" && git rev-parse --show-prefix 2>"$err")" \
        || ! _cpf_export_index "$_CPF_TMP/index" "${prefix%/}" 2>"$err"; then
        _cpf_abort "cannot read the staged files from the git index" "$(cat "$err")"
    fi
    CPF_LINT_ROOT="$_CPF_TMP/index${prefix:+/${prefix%/}}"
}

# Return 0 when linting the working tree is linting the commit: every staged
# file is there, no tracked file differs from the index, and there is no
# untracked file.
_cpf_index_is_on_disk() {
    local f list="$_CPF_TMP/not-in-index"
    (
        cd "$PROJECT_ROOT" || exit 1
        export GIT_OPTIONAL_LOCKS=0
        git diff --name-only -z --no-renames --no-ext-diff --ignore-submodules=all --relative \
            && git ls-files -z --others --exclude-standard --directory --no-empty-directory
    ) >"$list" 2>/dev/null || return 1
    [[ ! -s "$list" ]] || return 1
    # git calls a path outside a sparse checkout unchanged: look for it.
    while IFS= read -r -d '' f; do
        [[ -f "$PROJECT_ROOT/$f" && ! -L "$PROJECT_ROOT/$f" ]] || return 1
    done <"$CPF_CANDIDATES_FILE"
    return 0
}

# _cpf_export_index <tree> <prefix>: write the index to <tree>. <prefix> is
# the project's directory in the repository (empty at its top level).
_cpf_export_index() {
    local tree="$1" dest="$1${2:+/$2}" f parent last="" batch=() missing="$_CPF_TMP/index.missing"
    mkdir -p "$dest" || return 1
    (cd "$PROJECT_ROOT" && git checkout-index -a -q --prefix="$tree/") || return 1
    # `checkout-index -a` leaves out sparse-checkout paths; a staged one is
    # part of the commit all the same.
    while IFS= read -r -d '' f; do
        [[ -e "$dest/$f" ]] || printf '%s\0' "$f"
    done <"$CPF_CANDIDATES_FILE" >"$missing"
    if [[ -s "$missing" ]]; then
        # Newer git asks for the option; older git does not know it.
        (cd "$PROJECT_ROOT" && git checkout-index -q -z --stdin --ignore-skip-worktree-bits \
            --prefix="$tree/" <"$missing") 2>/dev/null \
            || (cd "$PROJECT_ROOT" && git checkout-index -z --stdin --prefix="$tree/" <"$missing") || return 1
    fi
    # `git add -N` entries are in the index, not in the commit.
    while IFS= read -r -d '' f; do
        rm -f "${dest:?}/${f:?}"
    done < <(cd "$PROJECT_ROOT" && git diff --name-only -z --no-ext-diff \
        --ignore-submodules=all --relative --diff-filter=A)
    # Submodules are not exported: use the checked-out ones.
    if [[ -f "$PROJECT_ROOT/.gitmodules" ]]; then
        while IFS= read -r f; do
            f="${f#* }"
            [[ -d "$PROJECT_ROOT/$f" ]] || continue
            rmdir "${dest:?}/${f:?}" 2>/dev/null || true
            if [[ ! -e "$dest/$f" ]]; then
                mkdir -p "$(dirname "$dest/$f")"
                ln -s "$PROJECT_ROOT/$f" "$dest/$f"
            fi
        done < <(git config -f "$PROJECT_ROOT/.gitmodules" --get-regexp '^submodule\..*\.path$' || true)
    fi
    # Ignored files, one ln per directory. A directory the commit does not
    # have (an untracked one holding node_modules) is left out.
    while IFS= read -r -d '' f; do
        f="${f%/}"
        parent="$dest"
        [[ "$f" == */* ]] && parent="$dest/${f%/*}"
        if [[ "$parent" != "$last" && "${#batch[@]}" -gt 0 ]]; then
            ln -s "${batch[@]}" "$last/" 2>/dev/null || true
            batch=()
        fi
        last="$parent"
        [[ -d "$parent" ]] && batch+=("$PROJECT_ROOT/$f")
    done < <(cd "$PROJECT_ROOT" && git ls-files -z --others --ignored --exclude-standard --directory)
    if [[ "${#batch[@]}" -gt 0 ]]; then
        ln -s "${batch[@]}" "$last/" 2>/dev/null || true
    fi
    return 0
}

# _cpf_capture_files [--prefix <p>] <dir> <list> <command...>: run the
# command from <dir> (relative to CPF_LINT_ROOT) with the listed files as
# arguments, relative to <dir>. Sets _CPF_RC and _CPF_OUT. xargs splits a
# list that does not fit on one command line; any failing call fails.
_cpf_capture_files() {
    local prefix="" dir list f args="$_CPF_TMP/args"
    if [[ "$1" == "--prefix" ]]; then
        prefix="$2"
        shift 2
    fi
    dir="$1"
    list="$2"
    shift 2
    while IFS= read -r -d '' f; do
        [[ "$dir" == "." ]] || f="${f#"$dir"/}"
        # Not an option, not a negated pattern.
        [[ -z "$prefix" && "$f" == [-!]* ]] && f="./$f"
        printf '%s%s\0' "$prefix" "$f"
    done <"$list" >"$args"
    _CPF_RC=0
    _CPF_OUT="$(cd "$CPF_LINT_ROOT/$dir" && _cpf_tree_env && xargs -0 "$@" <"$args" 2>&1)" || _CPF_RC=$?
}

# Environment for a tool that runs in the exported tree. git's variables
# (set in a hook) point at the real checkout. A mise shim refuses a config
# at a path it does not trust; the copy is as trusted as the original.
_cpf_tree_env() {
    [[ "$CPF_LINT_ROOT" != "$PROJECT_ROOT" ]] || return 0
    unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE GIT_PREFIX
    if cpf_mise_active; then
        export MISE_TRUSTED_CONFIG_PATHS="$CPF_LINT_ROOT${MISE_TRUSTED_CONFIG_PATHS:+:$MISE_TRUSTED_CONFIG_PATHS}"
    fi
    return 0
}

# run_check [--in <dir>] <name> <command...>
run_check() {
    local dir=""
    if [[ "$1" == "--in" ]]; then
        dir="$2"
        shift 2
    fi
    local name="$1"
    shift
    _cpf_say "  [check] $name"
    if [[ -n "$dir" ]]; then
        _cpf_capture_in_dir "$dir" "$@"
    else
        _cpf_capture "$@"
    fi
    CHECKS_RUN=$((CHECKS_RUN + 1))
    if [[ "$_CPF_RC" -eq 0 ]]; then
        echo "    PASS"
    else
        FAILED=$((FAILED + 1))
        _cpf_say "    FAIL: $name" >&2
        _cpf_emit_tail
    fi
}

# run_optional_check [--in <dir>] <name> <command...>
run_optional_check() {
    local dir=""
    if [[ "$1" == "--in" ]]; then
        dir="$2"
        shift 2
    fi
    local name="$1"
    shift
    _cpf_say "  [optional] $name"
    if [[ -n "$dir" ]]; then
        _cpf_capture_in_dir "$dir" "$@"
    else
        _cpf_capture "$@"
    fi
    CHECKS_RUN=$((CHECKS_RUN + 1))
    if [[ "$_CPF_RC" -eq 0 ]]; then
        echo "    PASS"
    else
        WARNINGS=$((WARNINGS + 1))
        _cpf_say "    WARN: $name" >&2
        _cpf_emit_tail
    fi
}

# run_lint_check <tool> [--in <dir>] <name> <command...>: a linter or
# formatter of the built-in walk. Its severity is hooks.<tool>.severity in
# the policy, error without one: the same as at the git and ci boundaries.
run_lint_check() {
    local tool="$1"
    shift
    if [[ "$(_cpf_tool_severity "$tool")" == "error" ]]; then
        run_check "$@"
    else
        run_optional_check "$@"
    fi
}

# run_test_check [--in <dir>] <name> <command...>: a test run. Required
# (fails the gate) unless the policy opts in to test_failures = "warn".
CPF_TEST_FAILURES="fail"
run_test_check() {
    if [[ "$CPF_TEST_FAILURES" == "warn" ]]; then
        run_optional_check "$@"
    else
        run_check "$@"
    fi
}

# A language tool the project uses cannot be found, so a check cannot run.
# hooks.verify-quality.on_missing_runner decides: fail (the default), warn,
# or skip; every choice prints a line. --tests: the tool runs the tests, so
# test_failures = "warn" applies too. --fix <text>: how to run the check,
# when it is not by installing the tool.
CPF_ON_MISSING_RUNNER="fail"
_cpf_runner_missing() {
    local mode="$CPF_ON_MISSING_RUNNER" fix="install it"
    [[ "$BOUNDARY" == "ci" ]] && fix="in CI the job's image needs the tool: install it in the job, or pin it with mise"
    if [[ "$1" == "--tests" ]]; then
        shift
        [[ "$mode" == "fail" && "$CPF_TEST_FAILURES" == "warn" ]] && mode="warn"
    fi
    if [[ "$1" == "--fix" ]]; then
        fix="$2"
        shift 2
    fi
    case "$mode" in
        skip)
            _cpf_say "  SKIP: $1" >&2
            ;;
        warn)
            WARNINGS=$((WARNINGS + 1))
            _CPF_GATE_LOG+="WARN: $1"$'\n'
            _cpf_say "  WARN: $1" >&2
            ;;
        *)
            FAILED=$((FAILED + 1))
            _CPF_GATE_LOG+="FAIL: $1"$'\n'
            _cpf_say "  FAIL: $1" >&2
            echo "    $fix, or set hooks.verify-quality.on_missing_runner in .cpf/policy.json to \"warn\" or \"skip\"" >&2
            ;;
    esac
}

# ---------------------------------------------------------------------------
# INFRA-025 helpers for the Python branch of the legacy walker.
#
# These two helpers are scoped to this script (single call site) rather than
# promoted to lib/. They do NOT carry
# the `# REMOVE AT v0.2.0` marker because the per-service runner contract is
# permanent; only the surrounding walker scaffolding is slated for removal.
# ---------------------------------------------------------------------------

# Read the per-service opt-out list from `[tool.cpf.hooks] skip = [...]` in
# the given service's pyproject.toml. Pure-bash parsing -- no Python or jq
# dependency. Returns one tool name per line on stdout. Missing file or
# missing section => empty output.
cpf_pyproject_skip_list() {
    local svc_dir="$1"
    local pyproject="$svc_dir/pyproject.toml"
    [[ -f "$pyproject" ]] || return 0

    awk '
        /^\[tool\.cpf\.hooks\]/ { in_section = 1; next }
        /^\[/ { in_section = 0 }
        in_section && /^[[:space:]]*skip[[:space:]]*=/ {
            line = $0
            sub(/^[^=]*=/, "", line)
            # Strip everything outside the bracket pair, then split on commas.
            sub(/^[[:space:]]*\[/, "", line)
            sub(/\][[:space:]]*$/, "", line)
            n = split(line, parts, ",")
            for (i = 1; i <= n; i++) {
                tool = parts[i]
                gsub(/[[:space:]"'"'"']/, "", tool)
                if (length(tool) > 0) {
                    print tool
                }
            }
        }
    ' "$pyproject"
}

# Return 0 if the given pyproject.toml has the `[tool.<name>]` section.
cpf_pyproject_has_section() {
    local svc_dir="$1" section="$2"
    local pyproject="$svc_dir/pyproject.toml"
    [[ -f "$pyproject" ]] || return 1
    grep -qE "^\[tool\.${section}(\..*)?\]" "$pyproject"
}

# Resolve the runner for <tool> in <svc_dir>. Sets the global
# `_CPF_RUNNER_CMD` array to the argv prefix that should be invoked. Returns
# 0 if a runner was resolved, 1 if neither `.venv/bin/<tool>` exists nor
# `uv` plus a lockfile is available. NEVER falls back to bare `<tool>` from
# $PATH -- that is the central contract of INFRA-025.
#
# The uv fallback passes `--frozen` so the hook never re-locks: `uv.lock` is
# read, never written. `--frozen` errors without a lockfile, so the fallback
# is only taken when `uv.lock` exists in the service dir or at the project
# root (uv workspace); otherwise the tool counts as unresolved.
resolve_python_runner() {
    local svc_dir="$1" tool="$2"
    _CPF_RUNNER_CMD=()
    if cpf_python_tool "$svc_dir" "$tool"; then
        _CPF_RUNNER_CMD=("${CPF_TOOL_CMD[@]}")
        return 0
    fi
    return 1
}

# INFRA-026: classify pytest exit codes in the Python branch of the legacy
# walker. Cannot reuse run_check because run_check collapses every nonzero
# exit into a FAIL increment, which collides with exit-code-5 SKIP/WARN
# semantics.
#
#   0         -> PASS        (CHECKS_RUN++)
#   1         -> FAIL        (stderr: "FAIL: Pytest (<rel_dir>)", FAILED++)
#   2|3|4|*   -> INTERNAL    (stderr: "INTERNAL: Pytest (<rel_dir>) rc=<N>",
#                            FAILED++; "any other" exit code also funnels
#                            here)
#   5         -> depends on $on_missing_tests:
#                 skip -> stderr "SKIP: no tests (<rel_dir>)", no counters
#                         other than CHECKS_RUN
#                 warn -> stderr "WARN: no tests (<rel_dir>)", WARNINGS++
#
# Usage:
#   run_pytest_classified <rel_dir> <on_missing_tests> <cmd...>
# where <cmd...> is the full argv (resolver prefix + svc_dir + --tb=no -q).
run_pytest_classified() {
    local rel_dir="$1" on_missing_tests="$2"
    shift 2
    _cpf_say "  [check] Pytest ($rel_dir)"
    _cpf_capture "$@"
    local rc="$_CPF_RC"
    CHECKS_RUN=$((CHECKS_RUN + 1))
    case "$rc" in
        0)
            echo "    PASS"
            ;;
        1)
            if [[ "$CPF_TEST_FAILURES" == "warn" ]]; then
                WARNINGS=$((WARNINGS + 1))
                _cpf_say "    WARN: Pytest ($rel_dir) (test_failures = warn)" >&2
                _cpf_emit_tail
            else
                FAILED=$((FAILED + 1))
                _cpf_say "    FAIL: Pytest ($rel_dir)" >&2
                _cpf_emit_tail
            fi
            ;;
        5)
            case "$on_missing_tests" in
                warn)
                    _cpf_say "    WARN: no tests ($rel_dir)" >&2
                    WARNINGS=$((WARNINGS + 1))
                    ;;
                skip | *)
                    _cpf_say "    SKIP: no tests ($rel_dir)" >&2
                    ;;
            esac
            ;;
        *)
            FAILED=$((FAILED + 1))
            _cpf_say "    INTERNAL: Pytest ($rel_dir) rc=$rc" >&2
            _cpf_emit_tail
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Legacy walker. Preserved from the alpha.11 hook body verbatim except for
# the Python branch, which INFRA-025 refactored in place to use per-service
# runner resolution. The Node, Rust, and Go branches are unchanged. The
# function is wrapped so the dispatcher can call it for `orchestrator = "none"`
# and the ADR-006 missing-policy fallback can route through the same code
# path.
# REMOVE AT v0.2.0
# ---------------------------------------------------------------------------
run_legacy_walk_and_detect() {
    # INFRA-026: resolve on_missing_tests once for the whole walk. The
    # fallback path (no policy loaded) defaults to skip so exit code 5
    # behaves the same as the documented schema default.
    local on_missing_tests="${ON_MISSING_TESTS:-skip}"
    if [[ "$POLICY_LOADED" -eq 1 ]]; then
        local policy_tests
        policy_tests="$(cpf_policy_get verify-quality on_missing_tests)"
        [[ -n "$policy_tests" ]] && on_missing_tests="$policy_tests"
    fi
    case "$on_missing_tests" in
        warn | skip) ;;
        *) on_missing_tests="skip" ;;
    esac

    local search_dirs=("$PROJECT_ROOT")

    # Also one level of subdirectories. Projects further down are not run
    # (a root test command often covers them); _cpf_report_unwalked names
    # the ones nothing covers.
    for dir in "$PROJECT_ROOT"/*/; do
        [[ -d "$dir" ]] && search_dirs+=("$dir")
    done

    local found_project=false

    for dir in "${search_dirs[@]}"; do
        [[ ! -d "$dir" ]] && continue
        local rel_dir="${dir#"$PROJECT_ROOT"/}"
        [[ "$rel_dir" == "$dir" ]] && rel_dir="."
        [[ "$rel_dir" == */ ]] && rel_dir="${rel_dir%/}"

        # Node.js
        if [[ -f "$dir/package.json" ]]; then
            found_project=true
            echo ""
            _cpf_say "Node.js project: $rel_dir"

            if ! jq -e -s 'length == 1 and (.[0] | type == "object")' "$dir/package.json" >/dev/null 2>&1; then
                run_check "package.json ($rel_dir)" jq -e -s 'length == 1 and (.[0] | type == "object")' "$dir/package.json"
                echo "    not valid JSON: no script of this package can run" >&2
            fi

            # Project-local installs only, never npx: npx can download a
            # package (an unrelated one, for `tsc`) when none is installed.
            # A config in a parent directory is linted with that directory.
            if _cpf_eslint_config "$rel_dir" && [[ "$_CPF_ESLINT_DIR" == "$rel_dir" ]]; then
                _cpf_walked_add eslint "$rel_dir"
                # An .eslintrc config looks at .js files only unless told.
                local eslint_ext=()
                [[ "$_CPF_ESLINT_FLAT" -eq 1 ]] || eslint_ext=(--ext ".js,.jsx,.ts,.tsx")
                if _cpf_node_bin "$rel_dir" eslint; then
                    run_lint_check eslint --in "$dir" "ESLint ($rel_dir)" "$_CPF_NODE_BIN" . \
                        --quiet --no-error-on-unmatched-pattern ${eslint_ext[@]+"${eslint_ext[@]}"}
                else
                    _cpf_runner_missing "ESLint ($rel_dir): configured but not installed; not run"
                fi
            fi

            if [[ -f "$dir/tsconfig.json" ]]; then
                if _cpf_node_bin "$rel_dir" tsc; then
                    run_check --in "$dir" "TypeScript ($rel_dir)" "$_CPF_NODE_BIN" --noEmit
                elif jq -e '(.devDependencies // {}) + (.dependencies // {}) | has("typescript")' \
                    "$dir/package.json" >/dev/null 2>&1; then
                    FAILED=$((FAILED + 1))
                    _cpf_say "  FAIL: TypeScript ($rel_dir): typescript is in package.json but not installed (npm ci)" >&2
                else
                    WARNINGS=$((WARNINGS + 1))
                    _cpf_say "  WARN: TypeScript ($rel_dir): tsconfig.json but typescript is not installed" >&2
                fi
            fi

            # `npm init` writes a placeholder test script that always fails
            # ("Error: no test specified"); that is no tests, not a failure.
            local npm_test
            npm_test="$(jq -r '.scripts.test // empty' "$dir/package.json" 2>/dev/null || true)"
            if [[ "$npm_test" == *"no test specified"* ]]; then
                _cpf_say "  SKIP: Tests ($rel_dir): package.json has the npm init placeholder test script"
            elif [[ -n "$npm_test" ]]; then
                run_test_check --in "$dir" "Tests ($rel_dir)" npm test
            fi
        fi

        # Python (INFRA-025: per-service runner resolution; never falls back
        # to bare $PATH binaries). Baseline lint+test pair is always
        # attempted; type-check and formatter are attempted only if the
        # corresponding pyproject section is present. Per-service opt-out via
        # [tool.cpf.hooks] skip in the service's pyproject.toml runs BEFORE
        # resolver attempts.
        if [[ -f "$dir/pyproject.toml" || -f "$dir/requirements.txt" ]]; then
            found_project=true
            echo ""
            _cpf_say "Python project: $rel_dir"

            local svc_dir="${dir%/}"
            local svc_tools=()
            svc_tools+=("ruff")
            svc_tools+=("pytest")
            if cpf_pyproject_has_section "$svc_dir" "mypy"; then
                svc_tools+=("mypy")
            fi
            if cpf_pyproject_has_section "$svc_dir" "black"; then
                svc_tools+=("black")
            fi

            local svc_skip_list
            svc_skip_list="$(cpf_pyproject_skip_list "$svc_dir")"

            local missing=() missing_configured=() resolved_any=0
            local svc_tool
            for svc_tool in "${svc_tools[@]}"; do
                # Per-service opt-out is applied first.
                if [[ -n "$svc_skip_list" ]] \
                    && grep -Fxq "$svc_tool" <<<"$svc_skip_list"; then
                    echo "  SKIP: opted out ($svc_tool)" >&2
                    continue
                fi

                if ! resolve_python_runner "$svc_dir" "$svc_tool"; then
                    missing+=("$svc_tool")
                    if _cpf_python_uses "$rel_dir" "$svc_tool"; then
                        missing_configured+=("$svc_tool")
                        _cpf_walked_add "$svc_tool" "$rel_dir"
                    fi
                    continue
                fi
                resolved_any=1
                _cpf_walked_add "$svc_tool" "$rel_dir"

                case "$svc_tool" in
                    ruff)
                        run_check "Ruff lint ($rel_dir)" \
                            "${_CPF_RUNNER_CMD[@]}" check "$svc_dir"
                        # A project with [tool.black] formats with black.
                        if ! cpf_pyproject_has_section "$svc_dir" black; then
                            run_lint_check ruff "Ruff format ($rel_dir)" \
                                "${_CPF_RUNNER_CMD[@]}" format --check "$svc_dir"
                        fi
                        ;;
                    pytest)
                        # INFRA-026: classifier below maps pytest exit codes
                        # explicitly (0 PASS, 1 FAIL, 2-4 INTERNAL FAIL, 5
                        # SKIP/WARN per on_missing_tests). Preserves the
                        # `--tb=no -q` flags INFRA-025 established.
                        run_pytest_classified "$rel_dir" "$on_missing_tests" \
                            "${_CPF_RUNNER_CMD[@]}" "$svc_dir" --tb=no -q
                        ;;
                    mypy)
                        run_check "Mypy ($rel_dir)" \
                            "${_CPF_RUNNER_CMD[@]}" "$svc_dir"
                        ;;
                    black)
                        run_lint_check black "Black ($rel_dir)" \
                            "${_CPF_RUNNER_CMD[@]}" --check "$svc_dir"
                        ;;
                esac
            done

            # A tool the project uses but that does not resolve is a check
            # that did not run.
            if [[ "${#missing_configured[@]}" -gt 0 ]]; then
                _cpf_python_missing "$rel_dir" "${missing_configured[@]}"
            elif [[ "${#missing[@]}" -gt 0 && "$resolved_any" -eq 0 ]]; then
                _cpf_say "  nothing is configured to check in $rel_dir (no ruff, pytest, mypy or black)"
            fi
        fi

        # Rust
        if [[ -f "$dir/Cargo.toml" ]]; then
            found_project=true
            echo ""
            _cpf_say "Rust project: $rel_dir"

            # Ensure cargo is on PATH (rustup default location)
            # Only when PATH has no cargo: a mise-pinned rust is already
            # first on PATH and must not be shadowed by rustup's copy.
            if [[ -d "$HOME/.cargo/bin" ]] && ! command -v cargo >/dev/null 2>&1; then
                export PATH="$HOME/.cargo/bin:$PATH"
            fi

            if command -v cargo >/dev/null 2>&1; then
                run_check "Cargo check ($rel_dir)" cargo check --manifest-path "$dir/Cargo.toml"
                run_check "Clippy ($rel_dir)" cargo clippy --manifest-path "$dir/Cargo.toml" -- -D warnings
                run_test_check "Cargo test ($rel_dir)" cargo test --manifest-path "$dir/Cargo.toml"
            else
                _cpf_runner_missing --tests "Rust ($rel_dir): cargo not found; cargo check, clippy and cargo test did not run"
            fi
        fi

        # Go
        if [[ -f "$dir/go.mod" ]]; then
            found_project=true
            echo ""
            _cpf_say "Go project: $rel_dir"

            # A module with no packages (one that only pins tools in its
            # go.mod) makes `go vet ./...` fail with "matched no packages".
            # There is nothing to vet or test, so skip it. Only a
            # successful, empty `go list` means that: when go list itself
            # fails (a broken go.mod, a failed download), go vet runs and
            # reports the error.
            local go_pkgs="" go_list_rc=0
            _cpf_walked_add govet "$rel_dir"
            if ! command -v go >/dev/null 2>&1; then
                _cpf_runner_missing --tests "Go ($rel_dir): go not found; go vet and go test did not run"
                continue
            fi
            go_pkgs="$(cd "$dir" && go list ./... 2>/dev/null)" || go_list_rc=$?
            if [[ "$go_list_rc" -eq 0 && -z "$go_pkgs" ]]; then
                _cpf_say "  SKIP: no Go packages in $rel_dir (tools-only module)"
            else
                run_check --in "$dir" "go vet ($rel_dir)" go vet ./...
                run_test_check --in "$dir" "go test ($rel_dir)" go test ./... -count=1
            fi
        fi
    done

    _cpf_report_unwalked
    if [[ "$found_project" == "false" ]]; then
        echo "No recognized project type found. Skipping quality checks."
    fi
}
# END run_legacy_walk_and_detect -- REMOVE AT v0.2.0

# What the walk ran (or reported as missing), as tool:directory. The agent's
# language lint, which comes after it, leaves those files out.
_CPF_WALKED=$'\001'
_cpf_walked_add() {
    _CPF_WALKED+="$1:$2"$'\001'
}
_cpf_walked() {
    [[ "$_CPF_WALKED" == *$'\001'"$1:$2"$'\001'* ]]
}
# The same for a tool that descends: <dir> or a parent of it.
_cpf_walked_above() {
    local dir="$2"
    while ! _cpf_walked "$1" "$dir"; do
        [[ "$dir" == "." ]] && return 1
        if [[ "$dir" == */* ]]; then dir="${dir%/*}"; else dir="."; fi
    done
}

# Name the projects below the walked directories whose tests or type checks
# nothing ran. Left out: dependencies and test fixtures, a manifest with
# nothing to run, and what a walked root covers: npm/pnpm/yarn workspaces
# (the root's test script), Cargo workspace members, and Python tests (pytest
# collects below its directory). Go modules are always separate, also with a
# go.work.
_cpf_report_unwalked() {
    local f base dir seen=$'\001' names="" n=0
    while IFS= read -r -d '' f; do
        base="${f##*/}"
        case "$base" in
            package.json | pyproject.toml | requirements.txt | Cargo.toml | go.mod) ;;
            *) continue ;;
        esac
        [[ "$f" == */* ]] || continue
        case "/$f" in
            */node_modules/* | */vendor/* | */testdata/* | */fixtures/* | */__fixtures__/*) continue ;;
            /.cpf/* | /.claude/*) continue ;;
        esac
        dir="${f%/*}"
        # The walk takes the root's subdirectories, except hidden ones.
        [[ "$dir" == */* || "$dir" == .* ]] || continue
        [[ "$seen" == *$'\001'"$dir"$'\001'* ]] && continue
        _cpf_unwalked_project "$dir" "$base" || continue
        seen+="$dir"$'\001'
        n=$((n + 1))
        if [[ "$n" -le 5 ]]; then
            names+="${names:+, }$dir"
        fi
    done <"$CPF_CANDIDATES_FILE"
    [[ "$n" -gt 0 ]] || return 0
    [[ "$n" -le 5 ]] || names+=" and $((n - 5)) more"
    echo ""
    _cpf_runner_missing --tests \
        --fix "run them from a command of your own: hooks.verify-quality.orchestrator \"task\" or \"custom\"" \
        "$n nested project(s) not checked: $names (the built-in walk covers the root and its direct subdirectories)"
}

# Return 0 when the manifest <base> in <dir> has tests or type checks that
# the walk did not run.
_cpf_unwalked_project() {
    local dir="$1" base="$2" at="$PROJECT_ROOT/$1" f
    case "$base" in
        package.json)
            [[ -f "$at/tsconfig.json" ]] || _cpf_has_test_script "$at/package.json" || return 1
            ! _cpf_in_node_workspace "$dir"
            ;;
        pyproject.toml | requirements.txt)
            _cpf_python_uses "$dir" pytest || cpf_pyproject_has_section "$at" mypy || return 1
            ! _cpf_walked_above pytest "$dir"
            ;;
        Cargo.toml)
            ! _cpf_in_cargo_workspace "$dir"
            ;;
        go.mod)
            # A module without packages only pins tools.
            while IFS= read -r -d '' f; do
                [[ "$f" == "$dir"/*.go ]] || continue
                _cpf_owner "$f" go.mod
                [[ "$_CPF_OWNER" == "$dir" ]] && return 0
            done <"$CPF_CANDIDATES_FILE"
            return 1
            ;;
    esac
}

# Return 0 when package.json has a test script other than npm init's
# placeholder. A file jq cannot read counts: its tests are not known.
_cpf_has_test_script() {
    local script
    script="$(jq -r '.scripts.test // empty' "$1" 2>/dev/null)" || return 0
    [[ -n "$script" && "$script" != *"no test specified"* ]]
}

# Return 0 when a parent with a test script lists <dir> as a workspace:
# package.json "workspaces" (npm, yarn, bun) or pnpm-workspace.yaml.
_cpf_in_node_workspace() {
    local dir="$1" up="$1" at pattern member
    while [[ "$up" != "." ]]; do
        if [[ "$up" == */* ]]; then up="${up%/*}"; else up="."; fi
        at="$PROJECT_ROOT/$up"
        [[ -f "$at/package.json" ]] || continue
        _cpf_has_test_script "$at/package.json" || continue
        member=1
        while IFS= read -r pattern; do
            if [[ "$pattern" == !* ]]; then
                _cpf_workspace_match "$up" "$dir" "${pattern#!}" && member=1
            elif [[ -n "$pattern" ]]; then
                _cpf_workspace_match "$up" "$dir" "$pattern" && member=0
            fi
        done < <(
            jq -r '.workspaces // empty | if type == "object" then .packages // [] else . end | .[]' \
                "$at/package.json" 2>/dev/null
            if [[ -f "$at/pnpm-workspace.yaml" ]]; then
                awk -v sq="'" '
                    /^packages:/ { on = 1; next }
                    /^[^ \t#-]/ { on = 0 }
                    on && /^[ \t]*-/ {
                        sub(/^[ \t]*-[ \t]*/, ""); sub(/[ \t]+#.*$/, ""); gsub("[\"" sq "]", ""); print
                    }' "$at/pnpm-workspace.yaml"
            fi
        )
        [[ "$member" -eq 0 ]] && return 0
    done
    return 1
}

# _cpf_workspace_match <root> <dir> <glob>: a workspace glob, in which `*`
# stays within one path segment and `**` does not.
_cpf_workspace_match() {
    local rel="$2" glob="${3#./}" re="" c
    [[ "$1" == "." ]] || rel="${2#"$1"/}"
    glob="${glob%/}"
    while [[ -n "$glob" ]]; do
        case "$glob" in
            '**/'*) re+='(.*/)?' && glob="${glob#???}" ;;
            '**'*) re+='.*' && glob="${glob#??}" ;;
            '*'*) re+='[^/]*' && glob="${glob#?}" ;;
            '?'*) re+='[^/]' && glob="${glob#?}" ;;
            *)
                c="${glob:0:1}"
                [[ "$c" == [A-Za-z0-9_/@\ -] ]] || c="\\$c"
                re+="$c"
                glob="${glob#?}"
                ;;
        esac
    done
    [[ "$rel" =~ ^$re$ ]]
}

# Return 0 when `cargo test` in a parent workspace runs the package in <dir>
# too. cargo says which members that is: with a package at the workspace
# root, only that one. Without cargo the walk has already reported the root.
_cpf_in_cargo_workspace() {
    local up="$1" at dir
    while [[ "$up" != "." ]]; do
        if [[ "$up" == */* ]]; then up="${up%/*}"; else up="."; fi
        at="$PROJECT_ROOT/$up"
        [[ -f "$at/Cargo.toml" ]] || continue
        grep -qE '^[[:space:]]*\[workspace' "$at/Cargo.toml" || continue
        command -v cargo >/dev/null 2>&1 || return 0
        dir="$(cd -P "$PROJECT_ROOT/$1" && pwd -P)"
        jq -e --arg f "$dir/Cargo.toml" '
            (.workspace_default_members // .workspace_members) as $run
            | any(.packages[]; .manifest_path == $f and (.id as $id | $run | index($id) != null))' \
            <<<"$(cargo metadata --no-deps --offline --format-version 1 \
                --manifest-path "$at/Cargo.toml" 2>/dev/null)" >/dev/null 2>&1
        return
    done
    return 1
}

# ---------------------------------------------------------------------------
# Task orchestrator: `task lint` and `task test`, both always invoked. A
# failing lint fails the gate; so does a failing test run, unless the policy
# sets test_failures = "warn" (CPF_TEST_FAILURES), as in the built-in walk.
# ---------------------------------------------------------------------------
run_task_orchestrator() {
    # Same as the legacy walk: rustup installs cargo in ~/.cargo/bin, which
    # the Claude Code Stop hook's PATH does not include.
    if [[ -d "$HOME/.cargo/bin" && ":$PATH:" != *":$HOME/.cargo/bin:"* ]] \
        && ! command -v cargo >/dev/null 2>&1; then
        export PATH="$HOME/.cargo/bin:$PATH"
    fi
    if ! command -v task >/dev/null 2>&1; then
        FAILED=$((FAILED + 1))
        _CPF_GATE_LOG+="FAIL: task binary not on PATH; task lint and task test did not run"$'\n'
        echo "  FAIL: task binary not on PATH; task lint and task test did not run" >&2
        echo "    install go-task (https://taskfile.dev/installation, or pin it with mise)," \
            "or set hooks.verify-quality.orchestrator in .cpf/policy.json" >&2
        return 0
    fi

    echo ""
    echo "Task orchestrator (cwd: $PROJECT_ROOT)"

    run_check --in "$PROJECT_ROOT" "task lint" task lint
    run_test_check --in "$PROJECT_ROOT" "task test" task test
}

# ---------------------------------------------------------------------------
# Custom orchestrator. Runs the user-supplied command via `sh -c`. Exit code
# is mapped through the hook's severity field per ADR-005:
#   severity=error   -> nonzero exit increments FAILED (blocks stop)
#   severity=warning -> nonzero exit increments WARNINGS
#   severity=info    -> nonzero exit logged but does not affect counters
# ---------------------------------------------------------------------------
run_custom_orchestrator() {
    local custom_command="$1" severity="$2"

    if [[ -z "$custom_command" ]]; then
        FAILED=$((FAILED + 1))
        echo "ERROR: orchestrator=custom but custom_command is empty" >&2
        return 0
    fi

    echo ""
    echo "Custom orchestrator (cwd: $PROJECT_ROOT, severity: $severity)"
    echo "  [check] $custom_command"

    _cpf_capture_in_root sh -c "$custom_command"
    local rc="$_CPF_RC"
    CHECKS_RUN=$((CHECKS_RUN + 1))

    if [[ "$rc" -eq 0 ]]; then
        echo "    PASS"
        return 0
    fi

    case "$severity" in
        error)
            FAILED=$((FAILED + 1))
            echo "    FAIL: custom_command (rc=$rc)" >&2
            _cpf_emit_tail
            ;;
        warning)
            WARNINGS=$((WARNINGS + 1))
            echo "    WARN: custom_command (rc=$rc)" >&2
            _cpf_emit_tail
            ;;
        info)
            echo "    INFO: custom_command (rc=$rc)"
            ;;
        *)
            FAILED=$((FAILED + 1))
            echo "    FAIL: custom_command (rc=$rc, unknown severity \"$severity\")" >&2
            _cpf_emit_tail
            ;;
    esac
}


# ---------------------------------------------------------------------------
# Static linters. File sets come from .cpf/policy.json include/exclude
# (cpf_tool_files). prettier and markdownlint run only when the policy has a
# section for them; shellcheck runs on **/*.sh by default. Each tool's
# policy severity applies (error blocks, warning warns, info reports);
# ShellCheck uses verify-quality.severity. Tools resolve to the project's
# pinned copies (see lib/cpf-tools.sh); an unpinned fallback is a warning
# (never a failure: pins.sh enforces pins in CI when the policy says so).
# No copy at all, with files in scope, is a failure (_cpf_tool_missing).
# ---------------------------------------------------------------------------

# A linter with files in scope has no copy to run: the check could not run,
# so the gate fails, at every boundary. Args: what is missing (tool and file
# count), then the ways out, one per line.
_cpf_tool_missing() {
    local line
    FAILED=$((FAILED + 1))
    _CPF_GATE_LOG+="FAIL: $1"$'\n'
    _cpf_say "  FAIL: $1" >&2
    shift
    for line in "$@"; do
        echo "    $line" >&2
    done
}

# The command that adds an exact dev dependency with the project's package
# manager (its lockfile names it), for messages.
_cpf_node_add_cmd() {
    local cmd="npm install --save-dev --save-exact"
    cpf_node_lock
    case "${CPF_NODE_LOCK##*/}" in
        pnpm-lock.yaml) cmd="pnpm add --save-dev --save-exact" ;;
        yarn.lock) cmd="yarn add --dev --exact" ;;
        bun.lock | bun.lockb) cmd="bun add --dev --exact" ;;
    esac
    if [[ "$CPF_NODE_LOCK_DIR" == "." ]]; then
        printf '%s %s\n' "$cmd" "$1"
    else
        printf '(cd %s && %s %s)\n' "$CPF_NODE_LOCK_DIR" "$cmd" "$1"
    fi
}

# _cpf_node_tool_missing <tool> <policy section> <file count>
_cpf_node_tool_missing() {
    _cpf_tool_missing "$1 not installed; $3 file(s) not checked" \
        "install and pin it: $(_cpf_node_add_cmd "$1") (or pin it with mise)" \
        "or turn it off: remove hooks.$2 from .cpf/policy.json. Pins: bash .cpf/runtime/pins.sh report"
}

# A tool ran from an unpinned source. Warns at every boundary; pins.sh
# does the version comparison and the enforcement.
_cpf_unpinned() {
    local tool="$1" why="$2"
    WARNINGS=$((WARNINGS + 1))
    _CPF_GATE_LOG+="WARN: $tool is not pinned ($why)"$'\n'
    echo "  WARN: $tool is not pinned ($why); see bash .cpf/runtime/pins.sh report" >&2
}

# A pin is declared but its install is missing or unusable (a fresh
# worktree without node_modules, a shellcheck version with no checksum).
# Fails at every boundary: an unpinned fallback could pass with another
# version, and skipping would pass with the files unchecked. Returns 1 so
# the caller stops.
_cpf_pin_broken() {
    local tool="$1" why="$2"
    if [[ -n "${CPF_MISE_REPORTED:-}" ]] && grep -qxF -- "$tool" <<<"$CPF_MISE_REPORTED"; then
        echo "  not checked: $tool failed in the toolchain gate above" >&2
        return 1
    fi
    FAILED=$((FAILED + 1))
    _CPF_GATE_LOG+="FAIL: $tool $why"$'\n'
    echo "  FAIL: $tool $why; files not checked with an unpinned fallback" >&2
    return 1
}

# Map a nonzero tool result through a severity. Args: label severity.
_cpf_report_failure() {
    local label="$1" severity="$2"
    case "$severity" in
        warning)
            WARNINGS=$((WARNINGS + 1))
            _cpf_say "  WARN: $label" >&2
            _cpf_emit_tail
            ;;
        info)
            _cpf_say "  INFO: $label"
            ;;
        error | *)
            FAILED=$((FAILED + 1))
            _cpf_say "  FAIL: $label" >&2
            _cpf_emit_tail
            ;;
    esac
}

_cpf_tool_severity() {
    local tool="$1" sev=""
    if [[ "$POLICY_LOADED" -eq 1 ]]; then
        sev="$(cpf_policy_get "$tool" severity)"
    fi
    printf '%s\n' "${sev:-error}"
}

run_shellcheck_pass() {
    local have=1 sc_cmd=()
    cpf_shellcheck_tool || have=0
    local pin_error="$CPF_TOOL_PIN_ERROR" pinned="$CPF_TOOL_PINNED" source="$CPF_TOOL_SOURCE"
    [[ "$have" -eq 1 ]] && sc_cmd=("${CPF_TOOL_CMD[@]}")

    _cpf_load_files shellcheck '**/*.sh'

    # No shell files staged is normal for a commit; say nothing.
    if [[ "$_CPF_COUNT" -eq 0 && "$STAGED_MODE" == "--staged" ]]; then
        return 0
    fi
    echo ""
    if [[ "$_CPF_COUNT" -eq 0 ]]; then
        # Say so instead of skipping silently: an over-broad exclude
        # would otherwise look exactly like "nothing to check".
        echo "Shellcheck (0 files; check the shellcheck excludes in .cpf/policy.json if unexpected)"
        return 0
    fi

    echo "Shellcheck ($_CPF_COUNT file(s))"
    CPF_GATE_FILES="$_CPF_COUNT"
    if [[ -n "$pin_error" ]]; then
        _cpf_pin_broken shellcheck "$pin_error" || return 0
        [[ "$have" -eq 1 ]] || return 0
    elif [[ "$have" -eq 0 ]]; then
        _cpf_tool_missing "shellcheck not installed; $_CPF_COUNT file(s) not checked" \
            "install and pin it: a \"shellcheck <version>\" line in .tool-versions (cpf downloads it), shellcheck-py in uv.lock, or mise" \
            "or turn it off: exclude the files in hooks.shellcheck of .cpf/policy.json. Pins: bash .cpf/runtime/pins.sh report"
        return 0
    elif [[ "$pinned" -ne 1 ]]; then
        _cpf_unpinned shellcheck "using $source"
    fi
    CHECKS_RUN=$((CHECKS_RUN + 1))
    _cpf_prepare_lint_root
    _cpf_capture_files . "$_CPF_LIST" "${sc_cmd[@]}" -x -f gcc
    if [[ "$_CPF_RC" -eq 0 ]]; then
        echo "  PASS"
        return 0
    fi
    _cpf_report_failure "shellcheck reported issues" "${SEVERITY:-error}"
}

_CPF_PRETTIER_RAN=0
run_prettier_pass() {
    _cpf_load_files prettier
    [[ "$_CPF_COUNT" -eq 0 ]] && return 0
    echo ""
    local have=1
    cpf_node_tool prettier || have=0
    echo "Prettier ($_CPF_COUNT file(s))"
    CPF_GATE_FILES="$_CPF_COUNT"
    if [[ -n "$CPF_TOOL_PIN_ERROR" ]]; then
        _cpf_pin_broken prettier "$CPF_TOOL_PIN_ERROR" || return 0
        [[ "$have" -eq 1 ]] || return 0
    elif [[ "$have" -eq 0 ]]; then
        _cpf_node_tool_missing prettier prettier "$_CPF_COUNT"
        return 0
    elif [[ "$CPF_TOOL_PINNED" -ne 1 ]]; then
        _cpf_unpinned prettier "using $CPF_TOOL_SOURCE"
    fi
    CHECKS_RUN=$((CHECKS_RUN + 1))
    _cpf_prepare_lint_root
    _cpf_capture_files . "$_CPF_LIST" "${CPF_TOOL_CMD[@]}" --check
    _CPF_PRETTIER_RAN=1
    if [[ "$_CPF_RC" -eq 0 ]]; then
        echo "  PASS"
        return 0
    fi
    _cpf_report_failure "prettier: files not formatted" "$(_cpf_tool_severity prettier)"
}

run_markdownlint_pass() {
    _cpf_load_files markdownlint
    [[ "$_CPF_COUNT" -eq 0 ]] && return 0
    echo ""
    local have=1
    cpf_node_tool markdownlint-cli2 || have=0
    echo "Markdownlint ($_CPF_COUNT file(s))"
    CPF_GATE_FILES="$_CPF_COUNT"
    if [[ -n "$CPF_TOOL_PIN_ERROR" ]]; then
        _cpf_pin_broken markdownlint-cli2 "$CPF_TOOL_PIN_ERROR" || return 0
        [[ "$have" -eq 1 ]] || return 0
    elif [[ "$have" -eq 0 ]]; then
        _cpf_node_tool_missing markdownlint-cli2 markdownlint "$_CPF_COUNT"
        return 0
    elif [[ "$CPF_TOOL_PINNED" -ne 1 ]]; then
        _cpf_unpinned markdownlint-cli2 "using $CPF_TOOL_SOURCE"
    fi
    CHECKS_RUN=$((CHECKS_RUN + 1))
    _cpf_prepare_lint_root
    # A leading ':' makes markdownlint-cli2 treat each argument as a literal
    # path rather than a glob. --no-globs: the policy names the files, not a
    # "globs" list in the project's markdownlint config.
    _cpf_capture_files --prefix : . "$_CPF_LIST" "${CPF_TOOL_CMD[@]}" --no-globs
    if [[ "$_CPF_RC" -eq 0 ]]; then
        echo "  PASS"
        return 0
    fi
    _cpf_report_failure "markdownlint reported issues" "$(_cpf_tool_severity markdownlint)"
}

# ---------------------------------------------------------------------------
# Language lint (agent: the files that differ from HEAD, whatever the
# orchestrator; git: the staged files; ci: every tracked file), the same
# code for all. Each tool runs in the directory that owns the files: the
# nearest package.json (eslint), pyproject.toml (ruff, black), or go.mod
# (go vet). File sets and severities can be narrowed in .cpf/policy.json
# with a section named eslint, ruff, black, go, or yaml; without one every
# file of the language is in scope and a finding is an error. A tool the
# project does not use is not required (no ESLint config, no ruff); one it
# uses but that is not installed follows on_missing_runner.
# ---------------------------------------------------------------------------

# _cpf_owner <file> <marker...>: the nearest directory, from the file's up
# to the project root, that holds one of the markers. Sets _CPF_OWNER
# (relative, "." for the root; empty when there is none).
_CPF_OWNER=""
_CPF_OWNER_KEY=""
_cpf_owner() {
    local dir="${1%/*}" marker
    [[ "$dir" == "$1" ]] && dir="."
    shift
    [[ "$dir|$*" == "$_CPF_OWNER_KEY" ]] && return 0
    _CPF_OWNER_KEY="$dir|$*"
    while :; do
        for marker in "$@"; do
            if [[ -f "${CPF_LINT_ROOT:-$PROJECT_ROOT}/$dir/$marker" ]]; then
                _CPF_OWNER="$dir"
                return 0
            fi
        done
        if [[ "$dir" == "." ]]; then
            _CPF_OWNER=""
            return 0
        elif [[ "$dir" == */* ]]; then
            dir="${dir%/*}"
        else
            dir="."
        fi
    done
}

# _cpf_group_files <list> <marker...>: split the list by owner. Sets
# _CPF_GROUPS (the owners); the files of _CPF_GROUPS[i] are in the
# NUL-separated file $_CPF_TMP/group.<i>.
_CPF_GROUPS=()
_cpf_group_files() {
    local list="$1" f i n=0 at=0 last=""
    shift
    _CPF_GROUPS=()
    while IFS= read -r -d '' f; do
        _cpf_owner "$f" "$@"
        if [[ "$n" -eq 0 || "$_CPF_OWNER" != "$last" ]]; then
            last="$_CPF_OWNER"
            for ((at = 0; at < n; at++)); do
                [[ "${_CPF_GROUPS[at]}" == "$last" ]] && break
            done
            if [[ "$at" -eq "$n" ]]; then
                _CPF_GROUPS+=("$last")
                : >"$_CPF_TMP/group.$at"
                n=$((n + 1))
            fi
        fi
        printf '%s\0' "$f" >>"$_CPF_TMP/group.$at"
    done <"$list"
    return 0
}

# _cpf_node_bin <dir> <bin>: the nearest installed node CLI, from <dir> up to
# the project root (workspaces hoist to the root). Sets _CPF_NODE_BIN.
_cpf_node_bin() {
    local dir="$1" bin="$2"
    _CPF_NODE_BIN=""
    while :; do
        if [[ -x "$PROJECT_ROOT/$dir/node_modules/.bin/$bin" ]]; then
            _CPF_NODE_BIN="$PROJECT_ROOT/$dir/node_modules/.bin/$bin"
            return 0
        fi
        [[ "$dir" == "." ]] && return 1
        if [[ "$dir" == */* ]]; then dir="${dir%/*}"; else dir="."; fi
    done
}

# _cpf_eslint_config <dir>: find the ESLint config that applies in <dir>,
# there or in a parent up to the project root. Sets _CPF_ESLINT_DIR and
# _CPF_ESLINT_FLAT. Returns 1 when there is none: an eslint that is only
# installed as a dependency of something else is not used by the project.
_cpf_eslint_config() {
    local dir="$1" at f
    while :; do
        at="${CPF_LINT_ROOT:-$PROJECT_ROOT}/$dir"
        _CPF_ESLINT_DIR="$dir"
        for f in "$at"/eslint.config.{js,mjs,cjs,ts,mts,cts}; do
            _CPF_ESLINT_FLAT=1
            [[ -f "$f" ]] && return 0
        done
        _CPF_ESLINT_FLAT=0
        for f in "$at"/.eslintrc{,.js,.cjs,.yaml,.yml,.json}; do
            [[ -f "$f" ]] && return 0
        done
        if [[ -f "$at/package.json" ]] && grep -q '"eslintConfig"' "$at/package.json"; then
            return 0
        fi
        [[ "$dir" == "." ]] && return 1
        if [[ "$dir" == */* ]]; then dir="${dir%/*}"; else dir="."; fi
    done
}

# Verdict of one language linter run. Args: label, policy section.
_cpf_lint_result() {
    CHECKS_RUN=$((CHECKS_RUN + 1))
    if [[ "$_CPF_RC" -eq 0 ]]; then
        _cpf_say "  PASS: $1"
    else
        _cpf_report_failure "$1" "$(_cpf_tool_severity "$2")"
    fi
}

_cpf_lint_eslint() {
    local i d f list
    _cpf_load_files eslint '**/*.js' '**/*.jsx' '**/*.ts' '**/*.tsx' \
        '**/*.mjs' '**/*.cjs' '**/*.mts' '**/*.cts'
    [[ "$_CPF_COUNT" -gt 0 ]] || return 0
    _cpf_prepare_lint_root
    _cpf_group_files "$_CPF_LIST" package.json
    for ((i = 0; i < ${#_CPF_GROUPS[@]}; i++)); do
        d="${_CPF_GROUPS[i]:-.}"
        list="$_CPF_TMP/group.$i"
        _cpf_eslint_config "$d" || continue
        _cpf_walked eslint "$_CPF_ESLINT_DIR" && continue
        if [[ "$_CPF_ESLINT_FLAT" -eq 0 ]]; then
            # An .eslintrc config describes .js files unless it says more;
            # these four are parsed as scripts and fail on `import`.
            while IFS= read -r -d '' f; do
                case "$f" in *.mjs | *.cjs | *.mts | *.cts) continue ;; esac
                printf '%s\0' "$f"
            done <"$list" >"$list.legacy"
            list="$list.legacy"
        fi
        _cpf_count_files "$list"
        [[ "$_CPF_COUNT" -gt 0 ]] || continue
        if ! _cpf_node_bin "$d" eslint; then
            _cpf_runner_missing "ESLint ($d): configured but not installed; $_CPF_COUNT file(s) not checked"
            continue
        fi
        # From the package's directory: ESLint 9 looks for its config from
        # the working directory up, not from the file.
        _cpf_capture_files "$d" "$list" "$_CPF_NODE_BIN" --quiet
        _cpf_lint_result "ESLint ($d)" eslint
    done
}

# _cpf_python_uses <dir> <tool>: does the project use the tool? Its config,
# its name in the project's dependencies or lock, or (pytest) test files.
_cpf_python_uses() {
    local dir="$1" tool="$2" at="${CPF_LINT_ROOT:-$PROJECT_ROOT}/$1" f
    for f in "$at/pyproject.toml" "$at"/requirements*.txt "$at/uv.lock"; do
        [[ -f "$f" ]] || continue
        # A dependency or a [tool.<name>] table, not a longer name.
        grep -qE "(^|[^A-Za-z0-9_.-]|tool\\.)$tool([^A-Za-z0-9_-]|\$)" "$f" && return 0
    done
    case "$tool" in
        ruff)
            [[ -f "$at/ruff.toml" || -f "$at/.ruff.toml" ]] && return 0
            ;;
        pytest)
            [[ -f "$at/pytest.ini" ]] && return 0
            while IFS= read -r -d '' f; do
                case "/$f" in
                    */__init__.py) continue ;;
                    */test_*.py | *_test.py | */tests/*.py) ;;
                    *) continue ;;
                esac
                _cpf_owner "$f" pyproject.toml requirements.txt
                [[ "$_CPF_OWNER" == "$dir" ]] && return 0
            done <"$CPF_CANDIDATES_FILE"
            ;;
    esac
    return 1
}

# Python tools a service uses that do not resolve. Args: dir, tools.
_cpf_python_missing() {
    local dir="$1" tool message
    shift
    for tool in "$@"; do
        message="no resolver for $dir: $tool not found in .venv or through uv.lock; not run"
        if [[ "$tool" == "pytest" ]]; then
            _cpf_runner_missing --tests "$message"
        else
            _cpf_runner_missing "$message"
        fi
    done
}

# _cpf_lint_python_tool <dir> <list> <count> <label> <tool> <args...>
_cpf_lint_python_tool() {
    local d="$1" list="$2" count="$3" label="$4" tool="$5" svc="$PROJECT_ROOT"
    shift 5
    [[ "$d" == "." ]] || svc="$PROJECT_ROOT/$d"
    _cpf_walked_above "$tool" "$d" && return 0
    if grep -Fxq "$tool" <<<"$(cpf_pyproject_skip_list "$CPF_LINT_ROOT/$d")"; then
        _cpf_say "  SKIP: opted out ($tool, $d)" >&2
        return 0
    fi
    if cpf_python_tool "$svc" "$tool"; then
        _cpf_capture_files . "$list" "${CPF_TOOL_CMD[@]}" "$@"
        # uv resolved, the lock does not have the tool.
        if [[ "$_CPF_RC" -eq 0 ]] || ! grep -qF "Failed to spawn: \`$tool\`" <<<"$_CPF_OUT"; then
            _cpf_lint_result "$label" "$tool"
            return 0
        fi
    elif [[ -n "${CPF_TOOL_PIN_ERROR:-}" ]]; then
        _cpf_pin_broken "$tool" "$CPF_TOOL_PIN_ERROR" || return 0
    fi
    if _cpf_python_uses "$d" "$tool"; then
        _cpf_runner_missing "$label: $tool not found in .venv or through uv.lock; $count file(s) not checked"
    fi
    return 0
}

_cpf_lint_python() {
    local i d f list
    _cpf_load_files ruff '**/*.py' '**/*.pyi'
    # Generated by protoc.
    while IFS= read -r -d '' f; do
        case "$f" in *_pb2.py | *_pb2_grpc.py | *_pb2.pyi) continue ;; esac
        printf '%s\0' "$f"
    done <"$_CPF_LIST" >"$_CPF_TMP/python"
    _cpf_count_files "$_CPF_TMP/python"
    [[ "$_CPF_COUNT" -gt 0 ]] || return 0
    _cpf_prepare_lint_root
    _cpf_group_files "$_CPF_TMP/python" pyproject.toml
    for ((i = 0; i < ${#_CPF_GROUPS[@]}; i++)); do
        d="${_CPF_GROUPS[i]:-.}"
        list="$_CPF_TMP/group.$i"
        _cpf_count_files "$list"
        # --force-exclude: the project's own excludes also hold for files
        # named on the command line, as they do for a directory.
        _cpf_lint_python_tool "$d" "$list" "$_CPF_COUNT" "Ruff lint ($d)" ruff check --force-exclude
        if cpf_pyproject_has_section "$CPF_LINT_ROOT/$d" black; then
            _cpf_lint_python_tool "$d" "$list" "$_CPF_COUNT" "Black ($d)" black --check
        else
            _cpf_lint_python_tool "$d" "$list" "$_CPF_COUNT" "Ruff format ($d)" ruff format --check --force-exclude
        fi
    done
}

# The Go files in scope, without what the go command itself ignores (vendor,
# testdata, names starting with _ or .): $_CPF_TMP/go. Sets _CPF_COUNT.
_cpf_load_go_files() {
    local f
    _cpf_load_files go '**/*.go'
    while IFS= read -r -d '' f; do
        case "/$f" in */vendor/* | */testdata/* | */_* | */.*) continue ;; esac
        printf '%s\0' "$f"
    done <"$_CPF_LIST" >"$_CPF_TMP/go"
    _cpf_count_files "$_CPF_TMP/go"
}

_cpf_lint_gofmt() {
    _cpf_load_go_files
    [[ "$_CPF_COUNT" -gt 0 ]] || return 0
    if ! command -v gofmt >/dev/null 2>&1; then
        _cpf_runner_missing "gofmt not found; $_CPF_COUNT file(s) not checked"
        return 0
    fi
    _cpf_prepare_lint_root
    # -l prints the unformatted files and exits 0.
    _cpf_capture_files . "$_CPF_TMP/go" gofmt -l
    if [[ "$_CPF_RC" -eq 0 && -n "$_CPF_OUT" ]]; then
        _CPF_RC=1
    fi
    _cpf_lint_result "gofmt (fix with gofmt -w)" go
}

# Return 0 when the project uses golangci-lint for the module in <dir>: a
# config there or in a parent, or a pin in the mise config. One that only
# happens to be on PATH would give this machine another verdict than CI.
_cpf_uses_golangci() {
    local dir="$1" f
    while :; do
        for f in "${CPF_LINT_ROOT:-$PROJECT_ROOT}/$dir"/.golangci.{yml,yaml,toml,json}; do
            [[ -f "$f" ]] && return 0
        done
        [[ "$dir" == "." ]] && break
        if [[ "$dir" == */* ]]; then dir="${dir%/*}"; else dir="."; fi
    done
    cpf_mise_active && cpf_mise_declares golangci-lint
}

# go vet, or golangci-lint where the project uses it, on the packages of
# the files in scope, per module.
_cpf_lint_go() {
    local i d f dir last pkgs="$_CPF_TMP/go.pkgs" at physical trim=() golangci
    _cpf_lint_gofmt
    [[ "$_CPF_COUNT" -gt 0 ]] || return 0
    _cpf_prepare_lint_root
    # The staged tree has another path on every run; without its path in the
    # cache key, unchanged packages come from the build cache.
    [[ "$CPF_LINT_ROOT" == "$PROJECT_ROOT" ]] || trim=(-trimpath)
    _cpf_group_files "$_CPF_TMP/go" go.mod
    for ((i = 0; i < ${#_CPF_GROUPS[@]}; i++)); do
        d="${_CPF_GROUPS[i]}"
        # Files outside any module: nothing go vet can load.
        [[ -n "$d" ]] || continue
        _cpf_count_files "$_CPF_TMP/group.$i"
        golangci=0
        if _cpf_uses_golangci "$d"; then
            if command -v golangci-lint >/dev/null 2>&1; then
                golangci=1
            else
                _cpf_runner_missing "golangci-lint ($d): configured but not installed; $_CPF_COUNT file(s) not checked"
            fi
        fi
        if [[ "$golangci" -eq 0 ]] && _cpf_walked govet "$d"; then
            continue
        fi
        if ! command -v go >/dev/null 2>&1; then
            _cpf_runner_missing "go vet ($d): go not found; $_CPF_COUNT file(s) not checked"
            continue
        fi
        # The package directories, relative to the module.
        last=""
        while IFS= read -r -d '' f; do
            [[ "$d" == "." ]] || f="${f#"$d"/}"
            if [[ "$f" == */* ]]; then dir="./${f%/*}"; else dir="."; fi
            [[ "$dir" == "$last" ]] || printf '%s\0' "$dir"
            last="$dir"
        done <"$_CPF_TMP/group.$i" >"$pkgs.dirs"
        # Leave out directories whose files are all excluded by build
        # constraints here: go vet fails on them when they are named. When
        # go list itself fails (a broken go.mod), go vet reports it.
        at="$CPF_LINT_ROOT"
        [[ "$d" == "." ]] || at="$at/$d"
        physical="$(cd -P "$at" && pwd -P)"
        _cpf_capture_files "$d" "$pkgs.dirs" go list -e -f \
            '{{if or .GoFiles .CgoFiles .TestGoFiles .XTestGoFiles .InvalidGoFiles}}{{.Dir}}{{end}}'
        if [[ "$_CPF_RC" -eq 0 ]]; then
            while IFS= read -r f; do
                case "$f" in
                    "$at" | "$physical") f="." ;;
                    "$at"/*) f="./${f#"$at"/}" ;;
                    "$physical"/*) f="./${f#"$physical"/}" ;;
                    *) continue ;;
                esac
                printf '%s\0' "$f"
            done <<<"$_CPF_OUT" >"$pkgs"
        else
            cp "$pkgs.dirs" "$pkgs"
        fi
        [[ -s "$pkgs" ]] || continue
        if [[ "$golangci" -eq 1 ]]; then
            _cpf_capture_files "$d" "$pkgs" golangci-lint run
            _cpf_lint_result "golangci-lint ($d)" go
        else
            _cpf_capture_files "$d" "$pkgs" go vet ${trim[@]+"${trim[@]}"}
            _cpf_lint_result "go vet ($d)" go
        fi
    done
}

# A python with PyYAML: the project's .venv, that of a service with YAML
# files, else python3. Prints its command.
_cpf_yaml_python() {
    local py dirs=("$PROJECT_ROOT") d
    _cpf_group_files "$1" pyproject.toml
    for d in ${_CPF_GROUPS[@]+"${_CPF_GROUPS[@]}"}; do
        dirs+=("$PROJECT_ROOT/${d:-.}")
    done
    for d in "${dirs[@]}"; do
        py="$d/.venv/bin/python"
        if [[ -x "$py" ]] && "$py" -c "import yaml" >/dev/null 2>&1; then
            printf '%s\n' "$py"
            return 0
        fi
    done
    if command -v python3 >/dev/null 2>&1 && python3 -c "import yaml" >/dev/null 2>&1; then
        printf 'python3\n'
        return 0
    fi
    return 1
}

# Return 0 for a file in the templates/ directory of a Helm chart: it is a
# Go template, not YAML.
_cpf_is_helm_template() {
    local f="$1" chart="" rest="$1"
    while [[ "/$rest" == */templates/* ]]; do
        if [[ "$rest" == templates/* ]]; then
            chart="${f%"$rest"}"
            rest="${rest#templates/}"
        else
            chart="${f%"$rest"}${rest%%/templates/*}/"
            rest="${rest#*/templates/}"
        fi
        [[ -f "$CPF_LINT_ROOT/${chart}Chart.yaml" ]] && return 0
    done
    return 1
}

# YAML syntax, in every project. The events are read, not loaded: several
# documents in one file and application tags (GitLab's !reference) are valid.
_cpf_lint_yaml() {
    local f py covered=$'\001' list="$_CPF_TMP/yaml"
    _cpf_load_files yaml '**/*.yml' '**/*.yaml'
    [[ "$_CPF_COUNT" -gt 0 ]] || return 0
    _cpf_prepare_lint_root
    while IFS= read -r -d '' f; do
        _cpf_is_helm_template "$f" || printf '%s\0' "$f"
    done <"$_CPF_LIST" >"$list"
    _cpf_count_files "$list"
    [[ "$_CPF_COUNT" -gt 0 ]] || return 0
    if py="$(_cpf_yaml_python "$list")"; then
        _cpf_capture_files . "$list" "$py" -c '
import sys, yaml
loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(errors="backslashreplace")
bad = 0
for name in sys.argv[1:]:
    try:
        with open(name, "rb") as stream:
            for _ in yaml.parse(stream, Loader=loader):
                pass
    except (yaml.YAMLError, OSError) as e:
        bad = 1
        print("%s: %s" % (name, " ".join(str(e).split())))
sys.exit(bad)
'
        _cpf_lint_result "YAML syntax" yaml
        return 0
    fi
    # No python with PyYAML. prettier parses the files it checks, so only
    # the ones it did not see are unchecked.
    if [[ "$_CPF_PRETTIER_RAN" -eq 1 ]]; then
        while IFS= read -r -d '' f; do
            case "$f" in *.yml | *.yaml) covered+="$f"$'\001' ;; esac
        done <"$_CPF_TMP/files.prettier"
    fi
    _CPF_COUNT=0
    while IFS= read -r -d '' f; do
        [[ "$covered" == *$'\001'"$f"$'\001'* ]] || _CPF_COUNT=$((_CPF_COUNT + 1))
    done <"$list"
    [[ "$_CPF_COUNT" -gt 0 ]] || return 0
    _cpf_tool_missing "YAML syntax: no python with PyYAML; $_CPF_COUNT YAML file(s) not checked" \
        "install it: pyyaml in the project's .venv (uv add --dev pyyaml), or python3 with PyYAML on PATH" \
        "or let prettier check them (hooks.prettier.include), or exclude them in a hooks.yaml section of .cpf/policy.json"
}

run_language_lint() {
    _cpf_count_files "$CPF_CANDIDATES_FILE"
    [[ "$_CPF_COUNT" -gt 0 ]] || return 0
    CPF_GATE_FILES="$_CPF_COUNT"
    echo ""
    if [[ "$STAGED_MODE" == "--staged" ]]; then
        echo "Staged files ($_CPF_COUNT)"
    elif [[ "$FILE_MODE" == "--changed" ]]; then
        echo "Language lint ($_CPF_COUNT changed file(s))"
    else
        echo "Language lint ($_CPF_COUNT file(s))"
    fi
    _cpf_lint_eslint
    _cpf_lint_python
    _cpf_lint_go
    _cpf_lint_yaml
}

# ---------------------------------------------------------------------------
# Run setup
# ---------------------------------------------------------------------------

# Stop when .cpf/policy.json exists but cannot be used. Checks the shape
# the runtime reads; pins.sh and init validate the values.
_cpf_check_policy_file() {
    local file="${CPF_POLICY_FILE:-$PROJECT_ROOT/.cpf/policy.json}" problem
    [[ -e "$file" || -L "$file" ]] || return 0
    if ! problem="$(jq -r -s '
        if length != 1 then "not one JSON document"
        elif (.[0] | type) != "object" then "not a JSON object"
        elif (.[0].hooks | type) != "object" then "no \"hooks\" object at the top level"
        else
          .[0].hooks | to_entries[] | .key as $k | select($k | startswith("_") | not) | .value
          | if type != "object" then "hooks.\($k) is not an object"
            else
              ("include", "exclude") as $f | select(has($f))
              | select((.[$f] | type) != "array" or any(.[$f][]; type != "string"))
              | "hooks.\($k).\($f) is not a list of strings"
            end
        end' "$file" 2>&1)" || [[ -n "$problem" ]]; then
        _cpf_gate_begin policy "Policy file"
        CHECKS_RUN=$((CHECKS_RUN + 1))
        _cpf_abort "$file cannot be used; fix it, no linter can be read from it" "$problem"
    fi
}

# Settings of the verify-quality section that hold at every boundary.
#   test_failures      a failing test run fails the gate; "warn" counts it as
#                      a warning. Lint and type checks are not affected.
#   on_missing_runner  see _cpf_runner_missing
_cpf_load_run_settings() {
    local value
    [[ "$POLICY_LOADED" -eq 1 ]] || return 0
    value="$(cpf_policy_get verify-quality test_failures)"
    [[ "$value" == "warn" ]] && CPF_TEST_FAILURES="warn"
    value="$(cpf_policy_get verify-quality on_missing_runner)"
    case "$value" in warn | skip) CPF_ON_MISSING_RUNNER="$value" ;; esac
    return 0
}

# List the files once for the run. When git cannot say, stop: every linter
# would see "no files" and pass.
_cpf_load_candidates() {
    local list="$_CPF_TMP/candidates$FILE_MODE"
    if ! cpf_candidate_files "$FILE_MODE" >"$list" 2>"$list.err"; then
        _cpf_gate_begin files "File list"
        CHECKS_RUN=$((CHECKS_RUN + 1))
        _cpf_abort "git cannot list the files of $PROJECT_ROOT" "$(cat "$list.err")"
    fi
    cpf_use_candidates "$list" "$FILE_MODE"
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------
echo "=== Quality Gate ($BOUNDARY) ==="

# Before anything reads the policy: a broken file reads as "no linter is
# turned on", which would pass with nothing checked.
_cpf_check_policy_file

# Tools the project pins with mise run as the mise copy in every check at
# every boundary: their directories go first on PATH, and a declared tool
# that is not installed, or that mise resolves to another version, fails the
# run (no PATH fallback). When mise refuses (config not trusted, a mise
# command fails) the pinned tools are unknown: the run stops here with one
# line, as it does on a stale toolchain. Without a mise config this calls
# nothing and prints nothing; without mise it warns once (lib/cpf-mise.sh).
CPF_MISE_FATAL=0
CPF_MISE_FAILED_TOOLS=""
if cpf_mise_active; then
    _cpf_gate_begin toolchain "Toolchain (mise)"
    cpf_mise_check_installs
    FAILED=$((FAILED + CPF_MISE_FAILED))
    CHECKS_RUN=$((CHECKS_RUN + 1))
    _cpf_gate_end
fi
if [[ "$CPF_MISE_FATAL" -eq 1 ]]; then
    _cpf_write_report
    echo "" >&2
    echo "Quality gate FAILED: the gates did not run without the tools mise pins." >&2
    exit 2
fi
# Tool names the toolchain gate already failed, so the linter passes report
# them once instead of failing a second time.
CPF_MISE_REPORTED="$CPF_MISE_FAILED_TOOLS"
# Staged files are linted in subshells: ask mise for ruff once, here.
if [[ "$BOUNDARY" == "git" ]] && cpf_mise_active && cpf_mise_declares ruff; then
    cpf_mise_which ruff || true
fi

# Toolchain stamp (lib/cpf-toolchain.sh): is the installed toolchain the
# one the pins ask for? A hash of a few small files, compared with the
# stamp the last sync wrote. Stale stops the run before the gates with one
# line naming the command; a sync running in the background is waited for
# (CPF_TOOLCHAIN_WAIT, default 120 s) and then checked again. The ci
# boundary installs fresh and ignores the stamp.
_cpf_toolchain_gate() {
    local rc=0 max="${CPF_TOOLCHAIN_WAIT:-120}" cmd
    [[ "$max" =~ ^[0-9]+$ ]] || max=120
    cpf_toolchain_status || rc=$?
    if [[ "$rc" -eq 3 ]]; then
        echo "  toolchain sync running; waiting up to ${max}s" >&2
        rc=0
        cpf_toolchain_wait "$max" || rc=$?
        if [[ "$rc" -eq 0 ]]; then
            cpf_toolchain_status || rc=$?
        fi
    fi
    CHECKS_RUN=$((CHECKS_RUN + 1))
    case "$rc" in
        0) return 0 ;;
        3)
            cmd="$(cpf_toolchain_command wait)"
            _CPF_OUT="  FAIL: toolchain sync still running after ${max}s; run: $cmd"
            ;;
        *)
            cmd="$(cpf_toolchain_command ensure)"
            _CPF_OUT="  FAIL: toolchain is stale ($CPF_TC_REASON); run: $cmd"
            ;;
    esac
    echo "$_CPF_OUT" >&2
    FAILED=$((FAILED + 1))
    return 1
}
if [[ "$BOUNDARY" != "ci" && -f "$CPF_RUNTIME_DIR/lib/cpf-toolchain.sh" ]]; then
    # shellcheck source=lib/cpf-toolchain.sh
    # shellcheck disable=SC1091
    source "$CPF_RUNTIME_DIR/lib/cpf-toolchain.sh"
    _cpf_gate_begin toolchain-stamp "Toolchain stamp"
    _cpf_tc_rc=0
    _cpf_toolchain_gate || _cpf_tc_rc=$?
    _cpf_gate_end
    if [[ "$_cpf_tc_rc" -ne 0 ]]; then
        _cpf_write_report
        echo "" >&2
        echo "Quality gate FAILED: the gates did not run on a stale toolchain." >&2
        exit 2
    fi
fi

ORCHESTRATOR=""
SEVERITY=""
CUSTOM_COMMAND=""
POLICY_LOADED=0

# ADR-006 fallback: missing or unloadable policy lib -> legacy walk.
# REMOVE AT v0.2.0 (along with the legacy walker above).
if [[ ! -f "$POLICY_LIB" ]]; then
    # REMOVE AT v0.2.0
    echo "cpf: policy loader not found, falling back to legacy walk" \
        "(REMOVE AT v0.2.0)" >&2
elif
    # shellcheck source=lib/cpf-policy.sh
    # shellcheck disable=SC1091
    ! source "$POLICY_LIB" 2>/dev/null
then
    # REMOVE AT v0.2.0
    echo "cpf: failed to source policy loader, falling back to legacy walk" \
        "(REMOVE AT v0.2.0)" >&2
else
    POLICY_FILE="$(cpf_policy_file)"
    if [[ ! -f "$POLICY_FILE" ]]; then
        # REMOVE AT v0.2.0
        echo "cpf: .cpf/policy.json missing, falling back to legacy walk" \
            "(REMOVE AT v0.2.0)" >&2
    else
        POLICY_LOADED=1
        ORCHESTRATOR="$(cpf_policy_get verify-quality orchestrator)"
        SEVERITY="$(cpf_policy_get verify-quality severity)"
        CUSTOM_COMMAND="$(cpf_policy_get verify-quality custom_command)"
        : "${SEVERITY:=error}"
    fi
fi

_cpf_load_run_settings
_cpf_load_candidates

# Static linters run at every boundary, so a check that passes here passes
# at the next boundary too.
_cpf_gate_begin shellcheck "Shellcheck"
run_shellcheck_pass
_cpf_gate_end
_cpf_gate_begin prettier "Prettier"
run_prettier_pass
_cpf_gate_end
_cpf_gate_begin markdownlint "Markdownlint"
run_markdownlint_pass
_cpf_gate_end

if [[ "$BOUNDARY" == "git" ]]; then
    _cpf_gate_begin staged "Staged-file lint"
    run_language_lint
    _cpf_gate_end
elif [[ "$BOUNDARY" == "ci" ]]; then
    _cpf_gate_begin language "Language lint"
    run_language_lint
    _cpf_gate_end
fi

if [[ "$BOUNDARY" == "agent" ]]; then
    if [[ "$POLICY_LOADED" -eq 0 ]]; then
        # REMOVE AT v0.2.0
        _cpf_gate_begin project "Project checks"
        run_legacy_walk_and_detect
        _cpf_gate_end
    else
        case "${ORCHESTRATOR:-none}" in
            none | "")
                _cpf_gate_begin project "Project checks"
                run_legacy_walk_and_detect
                _cpf_gate_end
                ;;
            task)
                _cpf_gate_begin project "Project checks (task)"
                run_task_orchestrator
                _cpf_gate_end
                ;;
            custom)
                _cpf_gate_begin project "Project checks (custom)"
                run_custom_orchestrator "$CUSTOM_COMMAND" "$SEVERITY"
                _cpf_gate_end
                ;;
            *)
                FAILED=$((FAILED + 1))
                echo "ERROR: unknown verify-quality.orchestrator \"$ORCHESTRATOR\"" >&2
                ;;
        esac
    fi
    # Only what this change touches: the Stop hook runs after every turn,
    # and commit and CI check the same files again.
    if [[ "$STAGED_MODE" != "--staged" ]]; then
        FILE_MODE="--changed"
        _cpf_load_candidates
    fi
    _cpf_gate_begin language "Language lint"
    run_language_lint
    _cpf_gate_end
fi

_cpf_write_report

echo ""
echo "--- Summary ---"
echo "Checks run: $CHECKS_RUN"
echo "Failed: $FAILED"
echo "Warnings: $WARNINGS"

if [[ "$FAILED" -gt 0 ]]; then
    echo "" >&2
    echo "Quality gate FAILED. Fix issues before stopping." >&2
    exit 2
fi

if [[ "$WARNINGS" -gt 0 ]]; then
    echo ""
    echo "Quality gate passed with warnings."
fi
