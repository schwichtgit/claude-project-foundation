#!/usr/bin/env bash
# shellcheck shell=bash
# cpf-toolchain-cli.sh -- the toolchain commands of pins.sh. Sourced by
# pins.sh after cpf-tools.sh; never executed directly. The stamp, the
# known-good set and the sync steps are described in cpf-toolchain.sh.
#
#   pins.sh status [--json]     0 current (or nothing to sync), 1 stale
#                               (prints what changed and the command),
#                               3 a sync is running
#   pins.sh ensure [--background] [--auto]
#                               sync when stale: take the per-worktree
#                               lock, run the sync steps, then the full pin
#                               check, then write the stamp and add the
#                               fingerprint to the known-good set.
#                               --background detaches and returns at once
#                               (log: <git dir>/cpf-toolchain.log).
#                               --auto (git and session hooks) syncs only
#                               when cpf_toolchain_auto_allowed: known
#                               content, and either nothing in the checkout
#                               is known to be able to run code (an allow
#                               list per manager, _cpf_tc_noexec) or HEAD is
#                               vetted (equal to or an ancestor of
#                               origin/HEAD or of a HEAD an explicit ensure
#                               synced). In the first case it also runs
#                               without install scripts, builds and hooks,
#                               and is refused when a package may need them.
#                               Otherwise it prints
#                               the command. mise and uv are not called
#                               before that decision, and the pin check of
#                               such a sync runs no program that is in the
#                               checkout. Always exits 0.
#                               Inside Claude Code (CLAUDECODE=1) a sync
#                               never runs inline: it runs in the
#                               background and ensure waits for it at most
#                               CPF_TOOLCHAIN_ENSURE_WAIT seconds (100).
#                               A sync that is stopped (TERM, INT, HUP)
#                               stops its install, then gives up the lock.
#                               When a pin file changes while it runs, it
#                               writes no stamp and exits 1.
#   pins.sh wait [--max <s>]    wait for a running sync (default 600 s);
#                               then 0 current, 1 stale, 3 still running
#   pins.sh trigger <event> ... what the git and session hooks call:
#                               post-checkout <prev> <new> <flag>,
#                               post-merge <squash>, post-rewrite <type>,
#                               session. Never fails (exit 0).

# shellcheck source=cpf-toolchain.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/cpf-toolchain.sh"

_cpf_tc_say() { printf 'cpf: %s\n' "$*"; }
# "<pid> <start>" of the sync's worker (_cpf_tc_run).
_CPF_TC_WORKER=""

# Remove git's per-repository variables (a git hook sets GIT_DIR and
# friends, possibly relative) once the checkout root is known: every git
# and sync command below then works on CPF_TC_ROOT itself.
_cpf_tc_clear_git_env() {
    local v
    while IFS= read -r v; do
        [[ -n "$v" ]] && unset "$v"
    done < <(git rev-parse --local-env-vars 2>/dev/null || true)
    return 0
}

# The per-worktree lock (its files: see cpf-toolchain.sh). Taken with mkdir
# (atomic). A lock whose holder and installs are dead (or that has no pid
# after a minute) is taken over in place: the caller that creates
# "takeover.<dead pid>" inside it wins, re-reads the pid and token it saw,
# and only then writes its own; every other caller backs off. Sets
# CPF_TC_LOCK_TOKEN. Returns 1 when a live sync holds it.
_cpf_tc_write_owner() {
    local lock="$1" f
    CPF_TC_LOCK_TOKEN="$$.$RANDOM.$RANDOM"
    printf '%s\n' "$CPF_TC_LOCK_TOKEN" >"$lock/token.$$" && mv -f "$lock/token.$$" "$lock/token" || return 1
    # The start time before the pid: a reader looks up start.<pid>.
    _cpf_tc_proc "$$" || true
    printf '%s\n' "$CPF_TC_PROC" >"$lock/start.$$" || return 1
    printf '%s\n' "$$" >"$lock/pid.$$" && mv -f "$lock/pid.$$" "$lock/pid" || return 1
    rm -f "$lock/work"
    for f in "$lock"/start.*; do
        [[ "$f" == "$lock/start.$$" ]] || rm -f "$f"
    done
    return 0
}

_cpf_tc_lock() {
    local lock seen="" seen_tok="" now="" now_tok="" claim
    lock="$(cpf_toolchain_lock_dir)"
    CPF_TC_LOCK_TOKEN=""
    if mkdir "$lock" 2>/dev/null; then
        _cpf_tc_write_owner "$lock" || { rm -rf "$lock"; return 1; }
        return 0
    fi
    cpf_toolchain_locked && return 1
    { IFS= read -r seen <"$lock/pid"; } 2>/dev/null || true
    { IFS= read -r seen_tok <"$lock/token"; } 2>/dev/null || true
    claim="$lock/takeover.${seen:-none}"
    # A claim left by a takeover that died before it finished.
    if [[ -d "$claim" && -n "$(find "$claim" -maxdepth 0 -mmin +1 2>/dev/null)" ]]; then
        rmdir "$claim" 2>/dev/null || true
    fi
    mkdir "$claim" 2>/dev/null || return 1
    # Still the lock that was found dead? (Not asked again: the claim made
    # the directory look new, which counts for a holder without start time.)
    { IFS= read -r now <"$lock/pid"; } 2>/dev/null || true
    { IFS= read -r now_tok <"$lock/token"; } 2>/dev/null || true
    if [[ "$now" != "$seen" || "$now_tok" != "$seen_tok" ]]; then
        rmdir "$claim" 2>/dev/null || true
        return 1
    fi
    _cpf_tc_write_owner "$lock" || return 1
    rm -rf "$lock"/takeover.* 2>/dev/null || true
    return 0
}

# Does this process still own the lock?
_cpf_tc_owns_lock() {
    local lock tok=""
    lock="$(cpf_toolchain_lock_dir)"
    [[ -n "${CPF_TC_LOCK_TOKEN:-}" && -f "$lock/token" ]] || return 1
    tok="$(<"$lock/token")"
    [[ "$tok" == "$CPF_TC_LOCK_TOKEN" ]]
}

# Renamed first: nobody sees a lock with half its files.
_cpf_tc_unlock() {
    local lock
    _cpf_tc_owns_lock || return 0
    lock="$(cpf_toolchain_lock_dir)"
    mv "$lock" "$lock.$CPF_TC_LOCK_TOKEN" 2>/dev/null || true
    rm -rf "$lock.$CPF_TC_LOCK_TOKEN"
    return 0
}

# --- the processes of a sync --------------------------------------------------

# Note a process that installs in the lock ("work").
_cpf_tc_note_work() { # <pid>
    local lock
    lock="$(cpf_toolchain_lock_dir)"
    _cpf_tc_owns_lock || return 1
    _cpf_tc_proc "$1" || return 0
    printf '%s %s\n' "$1" "$CPF_TC_PROC" >>"$lock/work"
}

# End the sync's worker and everything it started: TERM, and KILL for what
# is left after five seconds. A process is collected before its parent
# dies, and is checked to be the same one before the KILL.
_cpf_tc_stop_worker() {
    local lock roots="" seen=" " procs="" pid start i alive work=""
    lock="$(cpf_toolchain_lock_dir)"
    { IFS= read -r -d '' work <"$lock/work"; } 2>/dev/null || true
    work+=$'\n'"$_CPF_TC_WORKER"
    while read -r pid start; do
        [[ -n "$pid" ]] && _cpf_tc_holder_live "$lock" "$pid" "$start" && roots+=" $pid"
    done <<<"$work"
    for ((i = 0; i < 50; i++)); do
        # shellcheck disable=SC2086  # a list of pids
        for pid in $roots $(_cpf_descendants $roots); do
            [[ "$seen" == *" $pid "* ]] && continue
            seen+="$pid "
            _cpf_tc_proc "$pid" || continue
            procs+="$pid $CPF_TC_PROC"$'\n'
            kill -TERM "$pid" 2>/dev/null || true
        done
        alive=0
        while read -r pid start; do
            [[ -n "$pid" ]] || continue
            kill -0 "$pid" 2>/dev/null || continue
            # The worker is a zombie until it is waited for.
            _cpf_tc_proc "$pid" && [[ "$CPF_TC_PROC" == "$start" ]] && alive=1 && break
        done <<<"$procs"
        [[ "$alive" -eq 1 ]] || return 0
        sleep 0.1 2>/dev/null || sleep 1 2>/dev/null || break
    done
    while read -r pid start; do
        [[ -n "$pid" ]] && _cpf_tc_proc "$pid" && [[ "$CPF_TC_PROC" == "$start" ]] \
            && { kill -KILL "$pid" 2>/dev/null || true; }
    done <<<"$procs"
    return 0
}

_cpf_tc_interrupted() { # <signal> <exit status>
    trap '' TERM INT HUP
    echo "cpf: SIG$1: stopping the toolchain sync" >&2
    _cpf_tc_stop_worker
    _cpf_tc_unlock
    { printf 'done\n' >&9; } 2>/dev/null || true
    trap - "$1" EXIT
    kill -s "$1" "$$" 2>/dev/null || true
    exit "$2"
}

# Run the sync; the caller holds the lock, which is free afterwards. The
# work is done by a worker subshell while this process waits, because bash
# runs a trap only between commands, not during one. Three things keep an
# install from being left behind, or two from running at once:
#   TERM, INT, HUP   this process stops the worker and what it started
#   KILL             nothing can run here; the watcher, which reads a pipe
#                    only this process holds open, sees it close and stops
#                    the worker
#   both killed      the installs are noted in the lock, so it stays held
#                    until they end
_cpf_tc_run() { # <kind> [signals to handle]
    local kind="$1" sig rc=0
    shift
    for sig in "$@"; do
        case "$sig" in
            TERM) trap '_cpf_tc_interrupted TERM 143' TERM ;;
            INT) trap '_cpf_tc_interrupted INT 130' INT ;;
            HUP) trap '_cpf_tc_interrupted HUP 129' HUP ;;
        esac
    done
    (
        # Not killed by a signal to the whole group: it waits for its step
        # to end and starts no other.
        _CPF_TC_STOP=0
        trap '_CPF_TC_STOP=1' "$@"
        rc=0
        _cpf_tc_sync "$kind" || rc=$?
        exit "$rc"
    ) &
    _CPF_TC_WORKER=$!
    _cpf_tc_proc "$_CPF_TC_WORKER" || true
    _CPF_TC_WORKER+=" $CPF_TC_PROC"
    exec 9> >(
        trap '' TERM INT HUP
        exec >/dev/null 2>&1
        IFS= read -r _ && exit 0
        # The lock stays as it is: with its processes dead it is free, and
        # another sync may already be taking it over.
        _cpf_tc_stop_worker
    )
    wait "${_CPF_TC_WORKER%% *}" || rc=$?
    # A worker that was itself killed leaves its step.
    [[ "$rc" -le 128 ]] || _cpf_tc_stop_worker
    _cpf_tc_unlock
    { printf 'done\n' >&9; } 2>/dev/null || true
    exec 9>&-
    trap - "$@"
    return "$rc"
}

# Run one command of a step in <dir>, stdin closed, and wait for it, also
# when a signal interrupts the wait. exec: the process is the program
# itself, not a shell that a signal ends while the program goes on.
_cpf_tc_exec() { # <dir> <command...>
    local dir="$1"
    shift
    (cd "$dir" && exec "$@") </dev/null &
    _cpf_tc_wait_step "$!"
}

# Wait for a step's process, noted in the lock.
_cpf_tc_wait_step() { # <pid>
    local pid="$1" rc=0
    _cpf_tc_note_work "$pid" || true
    while :; do
        rc=0
        wait "$pid" || rc=$?
        [[ "$rc" -gt 128 ]] || break
        kill -0 "$pid" 2>/dev/null || break
    done
    return "$rc"
}

# Run one sync step from the checkout root, stdin closed. With CPF_TC_BARRIER
# (an automatic sync of a commit nobody vetted) with the manager's own switch
# against scripts, hooks and builds: the second barrier behind
# _cpf_tc_noexec.
_cpf_tc_run_step() {
    local step="$1" rc=0 errf bar=()
    if [[ "$CPF_TC_BARRIER" -eq 1 ]]; then
        case "$step" in
            npm | yarn | bun) bar=(--ignore-scripts) ;;
            pnpm) bar=(--ignore-scripts --ignore-pnpmfile) ;;
            uv) bar=(--no-build) ;;
            mise) export MISE_NO_HOOKS=1 ;;
        esac
    fi
    echo "+ $(cpf_toolchain_step_cmd "$step")${bar[*]:+ ${bar[*]}}"
    case "$step" in
        mise)
            if ! command -v mise >/dev/null 2>&1; then
                echo "cpf: skipped: mise is not installed (the mise config's tools come from PATH)" >&2
                return 0
            fi
            errf="$(mktemp "${TMPDIR:-/tmp}/cpf-tc.XXXXXX")" || return 1
            if [[ -n "$(cpf_mise_lock_file)" ]]; then
                _cpf_mise_run install --locked 2>"$errf" &
            else
                _cpf_mise_run install 2>"$errf" &
            fi
            _cpf_tc_wait_step "$!" || rc=$?
            cat "$errf" >&2
            if [[ "$rc" -ne 0 ]] && grep -qi 'not trusted' "$errf"; then
                echo "cpf: mise does not trust $(cpf_mise_config); run: mise trust $(cpf_mise_config)" >&2
            fi
            rm -f "$errf"
            # Later steps (npm ci) run under the pinned node.
            _CPF_MISE_PATH_DONE=0
            cpf_mise_path_prefix
            ;;
        npm) _cpf_tc_exec "$CPF_TC_ROOT" npm ci --prefix "$CPF_TC_NODE_ROOT" ${bar[@]+"${bar[@]}"} || rc=$? ;;
        pnpm | yarn | bun)
            # The project's own manager, never npm in its place.
            if ! command -v "$step" >/dev/null 2>&1; then
                echo "cpf: $step is not installed (${CPF_TC_NODE_PM_SPEC:-$CPF_TC_NODE_LOCK}); install it (for example: corepack enable $step), then run the sync again" >&2
                return 1
            fi
            local args=(install --frozen-lockfile)
            if [[ "$step" == yarn ]] && _cpf_tc_yarn_berry; then
                args=(install --immutable)
                bar=()
            fi
            args+=(${bar[@]+"${bar[@]}"})
            _cpf_tc_exec "$CPF_TC_ROOT/$CPF_TC_NODE_LOCKDIR" "$step" "${args[@]}" || rc=$?
            ;;
        uv)
            _cpf_tc_uv_flags
            _cpf_tc_exec "$CPF_TC_ROOT" uv sync --frozen --inexact ${bar[@]+"${bar[@]}"} \
                ${CPF_TC_UV_FLAGS[@]+"${CPF_TC_UV_FLAGS[@]}"} || rc=$?
            ;;
        custom) _cpf_tc_exec "$CPF_TC_ROOT" sh -c "$CPF_TC_SYNC_CMD" || rc=$? ;;
    esac
    if [[ "$rc" -ne 0 ]]; then
        echo "cpf: sync step failed (rc=$rc): $(cpf_toolchain_step_cmd "$step")${bar[*]:+ ${bar[*]}}" >&2
        [[ "${#bar[@]}" -eq 0 ]] || echo "cpf: an automatic sync runs no builds or install scripts; run: $(cpf_toolchain_command ensure)" >&2
    fi
    return "$rc"
}

# The pin files as they are now (CPF_TC_FP_TEXT), read anew.
_cpf_tc_reread() {
    _CPF_TC_INIT=0
    cpf_toolchain_init && _cpf_tc_state
}

# May the worker start another step? Not after a signal, without the lock,
# or when the process that waits for it is gone.
_cpf_tc_go_on() {
    [[ "${_CPF_TC_STOP:-0}" -eq 0 ]] || { echo "cpf: stopped" >&2; return 1; }
    _cpf_tc_owns_lock || { echo "cpf: lost the sync lock; stopping" >&2; return 1; }
    _cpf_tc_proc "$$" || { echo "cpf: pins.sh was killed; stopping" >&2; return 1; }
}

# The sync itself, in the worker of _cpf_tc_run; pins.sh holds the lock.
# <kind> is manual (an explicit ensure: its HEAD becomes a vetted commit) or
# auto (a trigger: records nothing in the known set). Returns 0 when the
# stamp was written.
_cpf_tc_sync() {
    local kind="${1:-manual}" step out broken head="" before me
    # bash 3.2 has no BASHPID.
    me="$(exec sh -c 'echo $PPID')"
    _cpf_tc_note_work "$me" || { echo "cpf: the sync lock is not ours; nothing done" >&2; return 1; }
    echo "cpf: toolchain sync ($kind) in $CPF_TC_ROOT ($(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true))"
    head="$(git -C "$CPF_TC_ROOT" rev-parse -q --verify HEAD 2>/dev/null || true)"
    # What the steps are about to install. The stamp is about this content,
    # not about what an editor or a branch switch makes of it meanwhile.
    before="$CPF_TC_FP_TEXT"
    _cpf_tc_reread || return 1
    if [[ "$kind" == auto && "$before" != "$CPF_TC_FP_TEXT" ]]; then
        echo "cpf: the pin files changed since the automatic sync was allowed; nothing done" >&2
        return 1
    fi
    before="$CPF_TC_FP_TEXT"
    # Shims resolve versions from the caller's directory and configs; the
    # sync must run the real binaries (spec-gates #373).
    local p newpath="" IFS=:
    for p in $PATH; do
        [[ "$p" == */mise/shims ]] && continue
        newpath="${newpath:+$newpath:}$p"
    done
    unset IFS
    PATH="$newpath"
    export PATH
    export CLAUDE_PROJECT_DIR="$CPF_TC_ROOT"
    # A mise config without mise: the one warning, and no mise step.
    cpf_mise_active || true
    for step in "${CPF_TC_STEPS[@]:-}"; do
        [[ -n "$step" ]] || continue
        _cpf_tc_go_on || return 1
        _cpf_tc_run_step "$step" || return 1
    done
    _cpf_tc_go_on || return 1
    echo "+ pins.sh report (full pin check)"
    [[ "$kind" == auto ]] && export CPF_PINS_AUTO=1
    out="$(bash "$CPF_RUNTIME_DIR/pins.sh" report --json 2>/dev/null)" || out=""
    if [[ -z "$out" ]]; then
        echo "cpf: the full pin check gave no report" >&2
        return 1
    fi
    # A linter with no pin and no copy anywhere (source "none") is broken
    # for the gate, but no sync step installs it. Counting it would leave
    # the checkout stale for good, with a command that cannot help: note
    # it and go on; the gate itself still fails on it and names the fix.
    out="$(jq '([.tools[] | select(.source == "none") | .tool]) as $absent
        | .absent = [.findings[] | select(.kind == "broken" and (.subject | IN($absent[])))]
        | .findings -= .absent' <<<"$out" 2>/dev/null)" || out=""
    jq -r '.absent[]? | "cpf: note: \(.subject): \(.message) (not something a sync installs)"' <<<"$out" 2>/dev/null || true
    broken="$(jq '[.findings[] | select(.kind == "broken")] | length' <<<"$out" 2>/dev/null || echo 1)"
    [[ "$broken" =~ ^[0-9]+$ ]] || broken=1
    if [[ "$broken" != 0 ]]; then
        echo "cpf: the full pin check found $broken broken pin(s):" >&2
        jq -r '.findings[] | select(.kind == "broken") | "  - \(.subject): \(.message) (fix: \(.fix))"' <<<"$out" >&2 2>/dev/null || true
        return 1
    fi
    # The installed state after the sync is what the stamp records, when it
    # is a sync of the pin files as they are.
    unset CPF_MISE_MISSING
    _cpf_tc_reread || return 1
    if [[ "$before" != "$CPF_TC_FP_TEXT" ]]; then
        out="$(_cpf_tc_changed_names "$before" "$CPF_TC_FP_TEXT" | awk 'NF && !seen[$0]++ { printf "%s%s", (n++ ? ", " : ""), $0 }')"
        echo "cpf: changed during the sync: $out; the old content was installed: no stamp written, run the sync again" >&2
        return 1
    fi
    if cpf_mise_config >/dev/null && command -v mise >/dev/null 2>&1; then
        _cpf_tc_mise_missing
        if [[ -n "$_CPF_TC_MISE_MISSING_LIST" ]]; then
            echo "cpf: mise tools are still not installed after the sync: $_CPF_TC_MISE_MISSING_LIST" >&2
            return 1
        fi
    fi
    _cpf_tc_go_on || return 1
    cpf_toolchain_write_stamp false || return 1
    if [[ "$kind" == manual ]]; then
        cpf_toolchain_add_known "$head" || true
        _cpf_tc_note_noscripts || true
    fi
    echo "cpf: toolchain synced; stamp written"
    return 0
}

# Start the sync detached. The child takes the lock itself (a second
# child finds it held and exits) and answers in a per-spawn handshake file.
# Returns 0 started, 3 a sync already runs, 1 no child answered (a sandbox
# that refuses to detach).
_cpf_tc_spawn() {
    local kind="$1" log i token hs got=""
    log="$(cpf_toolchain_log_file)"
    token="$$.$RANDOM.$RANDOM"
    hs="$CPF_TC_GIT_DIR/cpf-toolchain.spawn.$token"
    rm -f "$hs"
    : >>"$log" 2>/dev/null || return 1
    if command -v setsid >/dev/null 2>&1; then
        CPF_TC_SPAWN_TOKEN="$token" CPF_TC_SYNC_KIND="$kind" CLAUDE_PROJECT_DIR="$CPF_TC_ROOT" \
            setsid bash "$CPF_RUNTIME_DIR/pins.sh" _sync </dev/null >>"$log" 2>&1 &
    else
        # A job of its own process group (set -m), so the end of the hook
        # or tool call that started it does not end it.
        (
            set -m
            CPF_TC_SPAWN_TOKEN="$token" CPF_TC_SYNC_KIND="$kind" CLAUDE_PROJECT_DIR="$CPF_TC_ROOT" \
                bash "$CPF_RUNTIME_DIR/pins.sh" _sync </dev/null >>"$log" 2>&1 &
        ) </dev/null >/dev/null 2>&1
    fi
    for ((i = 0; i < 50; i++)); do
        [[ -f "$hs" ]] && got="$(<"$hs")"
        [[ -n "$got" ]] && break
        sleep 0.1 2>/dev/null || sleep 1 2>/dev/null || break
    done
    rm -f "$hs"
    case "$got" in
        started) return 0 ;;
        busy) return 3 ;;
    esac
    return 1
}

# The detached child (pins.sh _sync).
_cpf_tc_child() {
    local kind="${CPF_TC_SYNC_KIND:-auto}" token="${CPF_TC_SPAWN_TOKEN:-}" hs="" rc=0
    trap '' HUP
    cpf_toolchain_init || exit 1
    [[ -n "$token" ]] && hs="$CPF_TC_GIT_DIR/cpf-toolchain.spawn.$token"
    if ! _cpf_tc_lock; then
        [[ -n "$hs" ]] && printf 'busy\n' >"$hs"
        echo "cpf: a toolchain sync already runs; nothing done"
        return 0
    fi
    trap '_cpf_tc_unlock' EXIT
    [[ -n "$hs" ]] && printf 'started\n' >"$hs"
    echo "cpf: ---- toolchain sync ($kind), pid $$ ----"
    if [[ "$kind" == auto ]]; then
        # Decide again in the child: the checkout may have changed.
        cpf_toolchain_status trigger || rc=$?
        [[ "$rc" -eq 1 ]] || { echo "cpf: toolchain current; nothing done"; return 0; }
        if ! cpf_toolchain_auto_allowed; then
            echo "cpf: not synced automatically: $CPF_TC_DENY"
            return 0
        fi
        rc=0
        cpf_toolchain_status auto || rc=$?
        [[ "$rc" -eq 1 ]] || { echo "cpf: toolchain current; nothing done"; return 0; }
    fi
    _cpf_tc_run "$kind" TERM INT
}

# --- may a trigger sync on its own? ----------------------------------------------

# Is <path> (project-relative) not a plain directory of this checkout that
# an install may write: a symlink on the way (the install would land in, or
# delete from, another tree), or files the branch ships in it (uv runs
# .venv/bin/python, npm run-scripts find node_modules/.bin)? Sets
# _CPF_TC_EXEC_WHY and returns 0 then.
_cpf_tc_shipped() {
    local rest="$1/" part="" out
    while [[ -n "$rest" ]]; do
        part+="${rest%%/*}"
        rest="${rest#*/}"
        if [[ -L "$CPF_TC_ROOT/$part" ]]; then
            _CPF_TC_EXEC_WHY="$part is a symlink"
            return 0
        fi
        part+=/
    done
    if ! out="$(git -C "$CPF_TC_ROOT" ls-files -- ":(literal)$1" 2>/dev/null | head -n 1)" || [[ -n "$out" ]]; then
        _CPF_TC_EXEC_WHY="$1 has committed files"
        return 0
    fi
    return 1
}

# The directories from <prefix> (checkout-relative, with its slash) up to the
# top of the repository, each with its slash: the project can be below the
# top, and what the package managers read above it comes from the branch too.
_cpf_tc_dirs_up() { # <prefix>
    local dir top="$CPF_TC_ROOT"
    [[ -z "$CPF_TC_SUB" ]] || top="$CPF_GIT_TOP"
    dir="$(cd -P "$CPF_TC_ROOT/$1" 2>/dev/null && pwd -P)" || dir="$CPF_TC_ROOT/${1%/}"
    top="$(cd -P "$top" && pwd -P)"
    while :; do
        printf '%s/\n' "$dir"
        [[ "$dir" == "$top"/* ]] || return 0
        dir="${dir%/*}"
    done
}

# Is one of <names> in <directory>? Sets _CPF_TC_EXEC_WHY then.
_cpf_tc_has() { # <directory with its slash> <name...>
    local dir="$1" f
    shift
    for f in "$@"; do
        if [[ -e "$dir$f" || -L "$dir$f" ]]; then
            _CPF_TC_EXEC_WHY="${dir#"$CPF_TC_ROOT/"}$f"
            return 0
        fi
    done
    return 1
}

# An .npmrc with settings beyond registries, credentials and these few
# (script-shell, node-options, git, a tokenHelper program, ... choose what
# runs)?
_cpf_tc_npmrc_risky() { # <file>
    local line
    [[ -f "$1" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line#"${line%%[![:space:]]*}"}"
        [[ -z "$line" || "$line" == \#* || "$line" == \;* ]] && continue
        if [[ "$line" =~ ^(@[^:=]+:)?registry[[:space:]]*= ]] \
            || [[ "$line" =~ ^//[^=]*:(_authToken|_auth|_password|username|email|always-auth|certfile|keyfile)[[:space:]]*= ]] \
            || [[ "$line" =~ ^(always-auth|strict-ssl|save-exact|save-prefix|engine-strict|fund|audit|progress|loglevel|legacy-peer-deps|package-lock|update-notifier|ignore-scripts|auto-install-peers|strict-peer-dependencies|shamefully-hoist)[[:space:]]*= ]]; then
            continue
        fi
        _CPF_TC_EXEC_WHY=".npmrc setting ${line%%=*}"
        return 0
    done <"$1"
    return 1
}

# Script names that no package manager runs by itself. What each runs in the
# root package during an install, read in their sources and measured with one
# script per name:
#   npm 11       predependencies, dependencies, postdependencies, preinstall,
#                install, postinstall, prepublish, preprepare, prepare,
#                postprepare
#   pnpm 7-11    pnpm:devPreinstall, preinstall, install, postinstall,
#                preprepare, prepare, postprepare
#   yarn 1       preinstall, install, postinstall, prepublish, prepare
#   yarn 2+      preinstall, install, postinstall
#   bun          preinstall, install, postinstall, preprepare, prepare,
#                postprepare
# The rule is the other way round, since the next version can run another: a
# name passes only when it is one of these, alone, with pre or post, or with
# ":<more>". None of them may be install, publish, pack, prepare, version,
# dependencies, or one that becomes such with pre or post.
_CPF_TC_SCRIPT_NAMES='test|tests|start|serve|server|dev|develop|watch|preview|build|compile|bundle|clean|lint|lints|format|fmt|style|check|checks|typecheck|type-check|types|tsc|eslint|prettier|stylelint|markdownlint|spell|spellcheck|coverage|cov|e2e|unit|integration|bench|benchmark|storybook|build-storybook|test-storybook|docs|ci|validate|verify|generate|codegen|gen|i18n|migrate|seed|deploy|release|changeset|analyze|analyse|size|fix|example|examples|demo|playground|debug|jest|vitest|cypress|playwright|mocha|ava|knip|depcheck|commitlint|semantic-release|lint-staged|update-snapshots|snapshot|snapshots'

# Packages that work without their install script: fsevents ships its binary;
# those of esbuild and @swc/core only replace a wrapper, or repair an install
# that lacks the binary package; core-js prints a banner.
_CPF_TC_SCRIPTS_UNNEEDED='["fsevents", "esbuild", "@swc/core", "core-js", "core-js-pure", "core-js-bundle"]'

# Can a package.json make an install run code from the checkout, or install a
# package from it? Script names: see above. Local dependencies: every value
# that is a path or a protocol that names one.
_cpf_tc_manifest_risky() { # <file>
    local out
    [[ -f "$1" ]] || return 1
    out="$(jq -r --arg names "$_CPF_TC_SCRIPT_NAMES" '
        ([(.scripts // {}) | keys[] | select(test("^(pre|post)?(" + $names + ")(:[A-Za-z0-9_.:-]+)?$") | not)
            | "package.json script " + .]
         + [("workspaces", "pnpm", "patchedDependencies", "trustedDependencies", "allowScripts", "gypfile") as $k
            | select(.[$k] != null) | "package.json " + $k]
         + [(.dependencies, .devDependencies, .optionalDependencies, .peerDependencies, .overrides, .resolutions)
            | .. | strings | select(test("^(file|link|portal|workspace|patch|exec):|^[.~/]|^[A-Za-z]:"))
            | select(test("^(npm|catalog):") | not) | select(test("^~[0-9]") | not)
            | "package.json local dependency " + .])
        | .[0] // "none"' "$1" 2>/dev/null)" || out=""
    [[ "$out" != none ]] || return 1
    _CPF_TC_EXEC_WHY="${out:-unreadable package.json}"
}

# Does a lockfile hold anything but packages from a registry (or a tarball on
# the network)? Local packages are part of the checkout, git dependencies are
# built by their scripts. Known forms only: a line in another one counts.
_cpf_tc_lock_risky() { # <npm|pnpm|yarn|bun> <file>
    local out=""
    _CPF_TC_EXEC_WHY="local or git packages in $CPF_TC_NODE_LOCK"
    case "$1" in
        npm)
            out="$(jq -r --arg os "$(uname -s | tr '[:upper:]' '[:lower:]')" --argjson ok "$_CPF_TC_SCRIPTS_UNNEEDED" '
                def name: .key | sub("^.*node_modules/"; "");
                def here: (.value.os // []) as $o
                    | ($o | index("!" + $os) | not)
                      and (($o | map(select(startswith("!") | not))) as $only | ($only | length) == 0 or ($only | index($os)) != null);
                if (.packages | type) != "object" then "package-lock.json without packages"
                else [.packages | to_entries[] | select(.key != "")] as $p
                | if any($p[]; (.key | test("(^|/)node_modules/") | not) or .value.link == true
                          or ((.value.version // "0") | tostring | test("^[0-9]") | not)
                          or ((.value.resolved // "https://") | tostring | test("^https?://") | not))
                  then "local or git packages in package-lock.json"
                  else ([$p[] | select(.value.hasInstallScript == true and here) | .value.name // name
                         | select(. as $n | $ok | index($n) | not)] | unique) as $s
                  | if ($s | length) > 0
                    then "packages that need their install scripts: " + ($s[:3] | join(" ")) else "none" end
                  end
                end' "$2" 2>/dev/null)" || out=""
            [[ "$out" != none ]] || return 1
            _CPF_TC_EXEC_WHY="${out:-unreadable package-lock.json}"
            return 0
            ;;
        pnpm)
            ! LC_ALL=C awk -v sq="'" '
                { sub(/\r$/, "") }
                /^(patchedDependencies|pnpmfileChecksum|configDependencies):/ { bad = 1; exit }
                /resolution:/ && !/resolution: \{(integrity: [A-Za-z0-9+\/=-]+(, tarball: https?:\/\/[^ ,}]+)?|tarball: https?:\/\/[^ ,}]+, integrity: [A-Za-z0-9+\/=-]+)\}$/ { bad = 1; exit }
                /codeload\.github\.com/ { bad = 1; exit }
                {
                    # The value, after ": " and a quote; or a name@protocol key.
                    s = $0
                    gsub("[\"" sq "]", "", s)
                    if (s ~ /: *(file|link|portal|workspace|patch|exec|git|github|gitlab|bitbucket)(\+[a-z]+)?:/ || s ~ /@(file|link|portal|workspace|patch|exec|git)(\+[a-z]+)?:/) { bad = 1; exit }
                }
                END { exit bad }' "$2" 2>/dev/null
            ;;
        yarn)
            ! LC_ALL=C awk '
                { sub(/\r$/, "") }
                /^#/ || /^$/ { next }
                /^[^ ]/ {
                    if (open) { bad = 1; exit }
                    open = 1
                    if ($0 ~ /@(file|link|portal|workspace|patch|exec):|@"?(\.\.?|~)?\//) { bad = 1; exit }
                    next
                }
                /^  resolved / {
                    open = 0
                    if ($0 !~ /^  resolved "https?:\/\// || $0 ~ /\.git(#|")/) { bad = 1; exit }
                }
                END { exit (bad || open) }' "$2" 2>/dev/null
            ;;
        bun)
            if [[ "$2" == *.lockb ]]; then
                _CPF_TC_EXEC_WHY="bun.lockb (binary, cannot be read)"
                return 0
            fi
            ! _cpf_tc_bun_json "$2" 2>/dev/null | jq -e -s '
                length == 1 and (.[0] | .trustedDependencies == null and .patchedDependencies == null
                and ((.workspaces // {} | keys) - [""] == [])
                and ([(.packages // {})[] | (type == "array") and (.[0] | test("^(@[^/@]+/)?[^/@]+@[0-9][^:/]*$"))
                      and ((.[1] // "" | tostring) | . == "" or test("^https?://"))] | all))' >/dev/null 2>&1
            ;;
    esac
}

# Names of installed npm packages that have an install script (or a
# binding.gyp, for which an install runs node-gyp) and may not work without
# it, one per line. Fails when that cannot be told.
_cpf_tc_script_packages() { # <node_modules>
    local f list=() out gyp=""
    [[ -d "$1" ]] || return 0
    while IFS= read -r f; do
        [[ "$f" =~ /node_modules/(@[^/]+/)?[^/]+/package\.json$ ]] || continue
        list+=("$f")
        [[ ! -f "${f%package.json}binding.gyp" ]] || gyp+="$f"$'\n'
    done < <(find "$1" -name package.json -type f 2>/dev/null)
    [[ "${#list[@]}" -gt 0 ]] || return 0
    # shellcheck disable=SC2016  # jq variables
    out="$(printf '%s\0' "${list[@]}" | xargs -0 jq -r --arg gyp "$gyp" --argjson ok "$_CPF_TC_SCRIPTS_UNNEEDED" '
        input_filename as $f
        | select((.scripts // {} | .preinstall != null or .install != null or .postinstall != null)
                 or (.gypfile != false and ($gyp | contains($f + "\n"))))
        | .name // $f | select(. as $n | $ok | index($n) | not)' 2>/dev/null)" || return 1
    [[ -z "$out" ]] || LC_ALL=C sort -u <<<"$out"
}

# Did an explicit ensure find, for this content, that no package needs its
# install script?
_cpf_tc_noscripts_known() {
    [[ -n "$CPF_TC_FINGERPRINT" ]] || cpf_toolchain_fingerprint || return 1
    grep -qxF -- "$CPF_TC_FINGERPRINT +noscripts" "$(cpf_toolchain_known_file)" 2>/dev/null
}

# After an explicit ensure: note that (see "Known content").
_cpf_tc_note_noscripts() {
    local known out
    case " ${CPF_TC_STEPS[*]:-} " in
        *" pnpm "* | *" yarn "* | *" bun "*) ;;
        *) return 0 ;;
    esac
    known="$(cpf_toolchain_known_file)"
    cpf_toolchain_fingerprint || return 0
    grep -qxF -- "$CPF_TC_FINGERPRINT +noscripts" "$known" 2>/dev/null && return 0
    out="$(_cpf_tc_script_packages "$CPF_TC_ROOT/$(_cpf_tc_lp)node_modules")" && [[ -z "$out" ]] || return 0
    printf '%s\n' "$CPF_TC_FINGERPRINT +noscripts" >>"$known"
}

# Return 0 when <step>, run without install scripts and hooks
# (CPF_TC_BARRIER in _cpf_tc_run_step), cannot run code from the checkout and
# still installs what it should; else 1 with _CPF_TC_EXEC_WHY. What is not
# known to be harmless counts as "can". The content of the pin files is known
# here, but they can name other files of the checkout, which the branch may
# have changed; and the managers look for files the branch may have added.
# The files looked for are those that each manager opened, traced with strace
# during an install (npm 11, pnpm 9 to 11, yarn 1 and 4, bun 1.5, uv, mise).
_cpf_tc_noexec() {
    local step="$1" np d f up
    np="$(_cpf_tc_np)"
    d="$CPF_TC_ROOT/${np}"
    _CPF_TC_EXEC_WHY=""
    case "$step" in
        custom)
            _CPF_TC_EXEC_WHY="toolchain.sync_command"
            return 1
            ;;
        npm)
            # binding.gyp: npm runs node-gyp for it, which runs its commands.
            _cpf_tc_has "$d" binding.gyp npm-shrinkwrap.json .corepack.env && return 1
            for f in "${d}.npmrc" "$CPF_TC_ROOT/.npmrc"; do
                _cpf_tc_npmrc_risky "$f" && return 1
            done
            _cpf_tc_manifest_risky "${d}package.json" && return 1
            _cpf_tc_lock_risky npm "${d}package-lock.json" && return 1
            _cpf_tc_shipped "${np}node_modules" && return 1
            return 0
            ;;
        pnpm | yarn | bun)
            local lp
            lp="$(_cpf_tc_lp)"
            if [[ "$step" == yarn ]] && _cpf_tc_yarn_berry; then
                # Yarn 4 loads iterator.js from the working directory while
                # it unpacks a package: what it can load is not known.
                _CPF_TC_EXEC_WHY="Yarn 2 or later loads JavaScript files from the checkout"
                return 1
            fi
            for f in "$CPF_TC_ROOT/$lp" "$d"; do
                _cpf_tc_has "$f" binding.gyp package.yaml package.json5 .yarnclean yarn.json && return 1
            done
            while IFS= read -r up; do
                _cpf_tc_has "$up" .pnpmfile.cjs .pnpmfile.mjs pnpm-workspace.yaml pnpm-workspace.yml \
                    .pnpm-workspace.yaml .pnp.cjs .pnp.js .pnp.loader.mjs .yarn/plugins .yarn/releases .yarn/cache \
                    .yarn/patches .yarnrc.yml .env.yarn .corepack.env bunfig.toml && return 1
                if [[ -f "$up.yarnrc" ]] && grep -qvE '^[[:space:]]*(#.*)?$|^(registry|"registry")[[:space:]]' "$up.yarnrc"; then
                    _CPF_TC_EXEC_WHY=".yarnrc (yarn-path or another setting)"
                    return 1
                fi
                _cpf_tc_npmrc_risky "$up.npmrc" && return 1
                # A workspace root, or corepack's choice of the manager.
                if [[ ! "$up" -ef "$CPF_TC_ROOT/$lp" && -f "${up}package.json" ]] \
                    && grep -qE '"(workspaces|packageManager|devEngines)"' "${up}package.json"; then
                    _CPF_TC_EXEC_WHY="package.json above the lockfile with workspaces or packageManager"
                    return 1
                fi
            done < <(_cpf_tc_dirs_up "$lp")
            if [[ "$step" == bun ]]; then
                # bun loads .env files.
                for f in "$CPF_TC_ROOT/$lp".env*; do
                    if [[ -e "$f" ]]; then
                        _CPF_TC_EXEC_WHY="${f#"$CPF_TC_ROOT"/}"
                        return 1
                    fi
                done
            fi
            for f in "${d}package.json" "$CPF_TC_ROOT/${lp}package.json"; do
                _cpf_tc_manifest_risky "$f" && return 1
            done
            _cpf_tc_lock_risky "$step" "$CPF_TC_ROOT/$CPF_TC_NODE_LOCK" && return 1
            _cpf_tc_shipped "${lp}node_modules" && return 1
            [[ "$np" == "$lp" ]] || ! _cpf_tc_shipped "${np}node_modules" || return 1
            if ! _cpf_tc_noscripts_known; then
                _CPF_TC_EXEC_WHY="installed packages may need their install scripts"
                return 1
            fi
            _CPF_TC_EXEC_WHY=""
            return 0
            ;;
        uv)
            # uv also looks for its settings and a workspace above.
            while IFS= read -r up; do
                _cpf_tc_has "$up" uv.toml && return 1
                [[ ! "$up" -ef "$CPF_TC_ROOT" && -f "${up}pyproject.toml" ]] || continue
                if grep -qE '(^|[^A-Za-z0-9_-])uv([^A-Za-z0-9_-]|$)' "${up}pyproject.toml"; then
                    _CPF_TC_EXEC_WHY="pyproject.toml above the project with uv settings"
                    return 1
                fi
            done < <(_cpf_tc_dirs_up "")
            # A version, not the path of an interpreter.
            for f in .python-version .python-versions; do
                [[ -f "$CPF_TC_ROOT/$f" ]] || continue
                if grep -qvE '^[[:space:]]*(#.*)?$|^[A-Za-z0-9@.+-]+[[:space:]]*$' "$CPF_TC_ROOT/$f"; then
                    _CPF_TC_EXEC_WHY="$f names more than a version"
                    return 1
                fi
            done
            if [[ -f "$CPF_TC_ROOT/pyproject.toml" ]] && ! _cpf_tc_pyproject_plain "$CPF_TC_ROOT/pyproject.toml"; then
                _CPF_TC_EXEC_WHY="pyproject.toml builds the project or a local source, or has other [tool.uv] settings"
                return 1
            fi
            # Every source is a registry or a commit on the network, or the
            # project itself, not built.
            if grep -qE '(^|[^A-Za-z0-9_-])(editable|directory|path)([^A-Za-z0-9_-]|$)|\\|file:' \
                "$CPF_TC_ROOT/uv.lock" 2>/dev/null \
                || grep -qE '(^|[^A-Za-z0-9_-])(registry|url|git)["'\'']?[[:space:]]*=' \
                    <<<"$(sed -E 's#(registry|url|git) = "(https?|ssh)://[^"]*"##g' "$CPF_TC_ROOT/uv.lock" 2>/dev/null)"; then
                _CPF_TC_EXEC_WHY="uv.lock has a local (editable, directory or path) source"
                return 1
            fi
            _cpf_tc_shipped .venv && return 1
            return 0
            ;;
        mise)
            f="$(_cpf_tc_mise_overrides | head -n 1)"
            if [[ -n "$f" ]]; then
                _CPF_TC_EXEC_WHY="mise config $f"
                return 1
            fi
            while IFS= read -r f; do
                [[ -n "$f" && -f "$CPF_TC_ROOT/$f" ]] || continue
                # Only min_version and plain [tools] versions: no path:,
                # ref: or template, no tool named by a path.
                if ! awk '
                    /^[ \t]*(#|$)/ { next }
                    /^[ \t]*\[/ { s = $0; gsub(/[ \t]/, "", s); if (s == "[tools]") { sect = "tools"; next } bad = 1; exit }
                    sect == "" && /^[ \t]*min_version[ \t]*=[ \t]*"[0-9.]*"[ \t]*(#.*)?$/ { next }
                    sect == "tools" && !/\.\./ && /^[ \t]*("[A-Za-z0-9_-]+(:[A-Za-z0-9_@][A-Za-z0-9_@.\/-]*)?"|[A-Za-z0-9_-]+)[ \t]*=[ \t]*"[A-Za-z0-9][A-Za-z0-9._+-]*"[ \t]*(#.*)?$/ { next }
                    { bad = 1; exit }
                    END { exit bad }' "$CPF_TC_ROOT/$f"; then
                    _CPF_TC_EXEC_WHY="$f has more than min_version and plain [tools] versions"
                    return 1
                fi
            done < <(cpf_mise_configs)
            # mise reads these too.
            if [[ -f "$CPF_TC_ROOT/.tool-versions" ]] && grep -qvE \
                '^[[:space:]]*(#.*)?$|^[A-Za-z0-9_-]+([[:space:]]+[A-Za-z0-9][A-Za-z0-9._+-]*)+[[:space:]]*(#.*)?$' \
                "$CPF_TC_ROOT/.tool-versions"; then
                _CPF_TC_EXEC_WHY=".tool-versions has more than plain versions"
                return 1
            fi
            for f in .nvmrc .node-version .python-version .python-versions .ruby-version .java-version \
                .go-version .bun-version .deno-version .swift-version .zig-version .terraform-version .sdkmanrc \
                rust-toolchain rust-toolchain.toml Gemfile; do
                if [[ -f "$CPF_TC_ROOT/$f" ]] && grep -qE '(path|ref|sub):|^[[:space:]]*path[[:space:]]*=' "$CPF_TC_ROOT/$f"; then
                    _CPF_TC_EXEC_WHY="$f names more than a version"
                    return 1
                fi
            done
            # cargo, which mise builds some tools with, reads its config from
            # the working directory up: it can name programs to run.
            while IFS= read -r up; do
                _cpf_tc_has "$up" .cargo/config.toml .cargo/config && return 1
            done < <(_cpf_tc_dirs_up "")
            while IFS= read -r f; do
                f="$(_cpf_mise_lock_for "$f")"
                if [[ -n "$f" ]] && grep -qE 'file:|"path:' "$CPF_TC_ROOT/$f"; then
                    _CPF_TC_EXEC_WHY="$f names local files"
                    return 1
                fi
            done < <(cpf_mise_configs)
            return 0
            ;;
    esac
    _CPF_TC_EXEC_WHY="unknown step $step"
    return 1
}

# Does pyproject.toml neither build the project nor name files of the
# checkout for uv? No [build-system], no `package = true`, no sources or
# workspace, and in [tool.uv] only settings from the list below.
_cpf_tc_pyproject_plain() {
    awk '
        { line = $0; sub(/\r$/, "", line) }
        line ~ /^[ \t]*(#|$)/ { next }
        line ~ /^[ \t]*\[/ && line !~ /^[ \t]*\[.*\][ \t]*[^ \t#\]]/ {
            s = line
            sub(/[ \t]#.*$/, "", s)
            gsub(/[ \t"\047]/, "", s)
            if (s ~ /\\/ || (sect == "tool.uv" && inlist)) { bad = 1; exit }
            sub(/^\[+/, "", s)
            sub(/\]+$/, "", s)
            sect = s; inlist = 0
            if (s ~ /^build-system/ || (s ~ /^tool\.uv(\.|$)/ && s != "tool.uv" && s != "tool.uv.index")) { bad = 1; exit }
            next
        }
        {
            k = line
            gsub(/[ \t"\047]/, "", k)
        }
        sect == "" && k ~ /^(build-system|tool)[.=]/ { bad = 1; exit }
        sect == "tool" && k ~ /^uv[.=]/ { bad = 1; exit }
        (sect == "" || sect == "tool") && k ~ /^[^=]*\\/ { bad = 1; exit }
        sect == "tool.uv.index" && k !~ /^(name|explicit|default)=/ && k !~ /^url=https?:/ { bad = 1; exit }
        sect == "tool.uv" {
            if (line ~ /"""|\047\047\047|\\/) { bad = 1; exit }
            if (inlist) {
                # Items only: a line that could be a setting is not one.
                if (line ~ /^[ \t]*(["\047][^"\047]*["\047][ \t]*[=.]|[A-Za-z])/) { bad = 1; exit }
                if (k ~ /^\]+(#.*)?$/) inlist = 0
                next
            }
            if (k ~ /^(package=false|managed=|required-version=|resolution=|prerelease=|index-strategy=|exclude-newer=)/) next
            if (k ~ /^(default-groups|dev-dependencies|environments|required-environments|conflicts|constraint-dependencies|override-dependencies)=/) {
                if (k ~ /=\[/ && k !~ /\](#.*)?$/) inlist = 1
                next
            }
            bad = 1; exit
        }
        END { exit bad }' "$1"
}

# Is HEAD a commit already vetted: equal to or an ancestor of the remote
# default branch (origin/HEAD) or of a HEAD an explicit sync recorded?
_cpf_tc_head_vetted() {
    local head c cands=""
    head="$(git -C "$CPF_TC_ROOT" rev-parse -q --verify HEAD 2>/dev/null)" || return 1
    c="$(git -C "$CPF_TC_ROOT" rev-parse -q --verify refs/remotes/origin/HEAD 2>/dev/null || true)"
    [[ -n "$c" ]] && cands+="$c"$'\n'
    if [[ -f "$(cpf_toolchain_known_file)" ]]; then
        cands+="$(awk 'NF == 2 && $2 ~ /^[0-9a-f]+$/ { print $2 }' "$(cpf_toolchain_known_file)" | tail -n 50)"$'\n'
    fi
    while IFS= read -r c; do
        [[ -n "$c" ]] || continue
        [[ "$c" == "$head" ]] && return 0
        git -C "$CPF_TC_ROOT" merge-base --is-ancestor "$head" "$c" 2>/dev/null && return 0
    done <<<"$cands"
    return 1
}

# After a stale status: may a trigger sync on its own? Known content, and
# either no step can run code from the checkout (CPF_TC_BARRIER=1: the steps
# then also run without scripts) or HEAD is vetted. Decided from file reads
# and git only; mise and uv are not called. Sets CPF_TC_DENY.
CPF_TC_BARRIER=0
cpf_toolchain_auto_allowed() {
    local s why=""
    CPF_TC_DENY=""
    CPF_TC_BARRIER=0
    if [[ "$CPF_TC_KNOWN" -ne 1 ]]; then
        CPF_TC_DENY="new pin content"
        return 1
    fi
    for s in "${CPF_TC_STEPS[@]:-}"; do
        [[ -n "$s" ]] || continue
        _cpf_tc_noexec "$s" || why+="${why:+, }$_CPF_TC_EXEC_WHY"
    done
    if [[ -z "$why" ]]; then
        CPF_TC_BARRIER=1
        return 0
    fi
    _cpf_tc_head_vetted && return 0
    CPF_TC_DENY="the install can run code from this checkout, or needs scripts to be complete ($why), and HEAD is not a vetted commit"
    return 1
}

_cpf_tc_log_tail() {
    local log
    log="$(cpf_toolchain_log_file)"
    [[ -s "$log" ]] || return 0
    echo "last lines of $log:"
    tail -n 15 "$log" | sed 's/^/  | /'
}

_cpf_tc_cmd_status() {
    local json=0 rc=0
    [[ "${1:-}" == --json ]] && json=1
    cpf_toolchain_status || rc=$?
    if [[ "$json" -eq 1 ]]; then
        local state=current
        [[ "$rc" -eq 1 ]] && state=stale
        [[ "$rc" -eq 3 ]] && state=syncing
        [[ "$rc" -eq 0 && "${#CPF_TC_STEPS[@]}" -eq 0 ]] && state=none
        [[ "$rc" -eq 1 ]] && cpf_toolchain_fingerprint || true
        jq -n --arg state "$state" --arg reason "$CPF_TC_REASON" --arg changed "$CPF_TC_CHANGED" \
            --argjson known "$([[ "$CPF_TC_KNOWN" -eq 1 ]] && echo true || echo false)" \
            --arg fp "$CPF_TC_FINGERPRINT" --arg steps "${CPF_TC_STEPS[*]:-}" \
            --arg command "$(cpf_toolchain_command ensure)" \
            --arg stamp "$(cpf_toolchain_stamp_file)" --arg log "$(cpf_toolchain_log_file)" \
            '{state: $state, reason: (if $reason == "" then null else $reason end),
              changed: ($changed | split(", ") | map(select(length > 0))),
              known: $known, fingerprint: (if $fp == "" then null else $fp end),
              steps: ($steps | split(" ") | map(select(length > 0))),
              command: $command, stamp: $stamp, log: $log}'
        return "$rc"
    fi
    case "$rc" in
        0)
            if [[ "${#CPF_TC_STEPS[@]}" -eq 0 ]]; then
                echo "toolchain: nothing to sync"
            else
                echo "toolchain: current"
            fi
            ;;
        1)
            echo "toolchain: stale ($CPF_TC_REASON)"
            [[ "$CPF_TC_KNOWN" -eq 1 ]] || echo "  new pin content: review it before syncing"
            echo "  run: $(cpf_toolchain_command ensure)"
            ;;
        3)
            echo "toolchain: $CPF_TC_REASON; log: $(cpf_toolchain_log_file); lock: $(cpf_toolchain_lock_dir)"
            echo "  wait: $(cpf_toolchain_command wait)"
            ;;
    esac
    return "$rc"
}

# ensure [--background] [--auto]
_cpf_tc_cmd_ensure() {
    local bg=0 auto=0 explicit_bg=0 rc=0 a kind=manual
    for a in "$@"; do
        case "$a" in
            --background) bg=1 ; explicit_bg=1 ;;
            --auto) auto=1 ; kind=auto ;;
            *) echo "pins.sh ensure: unknown argument: $a" >&2 ; return 2 ;;
        esac
    done
    # Never install inline inside a Claude Code tool call: a timeout would
    # cut the install off halfway.
    [[ "${CLAUDECODE:-}" == 1 ]] && bg=1
    if [[ "$auto" -eq 1 ]]; then
        # Decide from files before any tool sees the checkout's config.
        cpf_toolchain_status trigger || rc=$?
    else
        cpf_toolchain_status || rc=$?
    fi
    case "$rc" in
        0)
            if [[ "$auto" -eq 0 ]]; then
                # An explicit ensure vouches for this checkout: its HEAD
                # becomes a vetted commit for the known content.
                # The content is the one the status just checked.
                if [[ "${#CPF_TC_STEPS[@]}" -gt 0 && -n "$CPF_TC_FP_TEXT" ]]; then
                    cpf_toolchain_add_known "$(git -C "$CPF_TC_ROOT" rev-parse -q --verify HEAD 2>/dev/null || true)" || true
                    _cpf_tc_note_noscripts || true
                fi
                echo "cpf: toolchain current"
            fi
            return 0
            ;;
        3)
            _cpf_tc_say "toolchain $CPF_TC_REASON; log: $(cpf_toolchain_log_file); wait: $(cpf_toolchain_command wait)"
            [[ "$auto" -eq 1 ]] && return 0
            return 3
            ;;
    esac
    if [[ "$auto" -eq 1 ]]; then
        if ! cpf_toolchain_auto_allowed; then
            _cpf_tc_say "toolchain stale ($CPF_TC_REASON); not synced automatically: $CPF_TC_DENY; review it, then run: $(cpf_toolchain_command ensure)"
            return 0
        fi
        # Allowed: now the checks that ask uv and mise may run.
        rc=0
        cpf_toolchain_status auto || rc=$?
        [[ "$rc" -eq 1 ]] || return 0
    fi
    if [[ "$bg" -eq 0 ]]; then
        if ! _cpf_tc_lock; then
            _cpf_tc_say "toolchain sync already running; wait: $(cpf_toolchain_command wait)"
            [[ "$auto" -eq 1 ]] && return 0
            return 3
        fi
        rc=0
        _cpf_tc_run "$kind" TERM INT HUP || rc=$?
        if [[ "$rc" -ne 0 ]]; then
            _cpf_tc_say "toolchain sync failed; fix the step above, then run: $(cpf_toolchain_command ensure)"
            [[ "$auto" -eq 1 ]] && return 0
            return 1
        fi
        return 0
    fi
    rc=0
    _cpf_tc_spawn "$kind" || rc=$?
    if [[ "$rc" -eq 3 ]]; then
        _cpf_tc_say "toolchain sync already running; wait: $(cpf_toolchain_command wait)"
        [[ "$auto" -eq 1 ]] && return 0
        return 3
    elif [[ "$rc" -ne 0 ]]; then
        _cpf_tc_say "toolchain stale ($CPF_TC_REASON); a background sync cannot start here; run in a terminal: $(cpf_toolchain_command ensure)"
        [[ "$auto" -eq 1 ]] && return 0
        return 1
    fi
    _cpf_tc_say "syncing the toolchain in the background ($CPF_TC_REASON); log: $(cpf_toolchain_log_file)"
    if [[ "$auto" -eq 1 || "$explicit_bg" -eq 1 ]]; then
        return 0
    fi
    # A manual ensure inside Claude Code: wait for the background sync.
    rc=0
    cpf_toolchain_wait "${CPF_TOOLCHAIN_ENSURE_WAIT:-100}" || rc=$?
    if [[ "$rc" -eq 3 ]]; then
        _cpf_tc_say "still syncing; wait: $(cpf_toolchain_command wait)"
        return 3
    fi
    rc=0
    cpf_toolchain_status || rc=$?
    if [[ "$rc" -eq 0 ]]; then
        _cpf_tc_say "toolchain synced"
        return 0
    fi
    _cpf_tc_say "toolchain sync failed ($CPF_TC_REASON)"
    _cpf_tc_log_tail
    return 1
}

_cpf_tc_cmd_wait() {
    local max=600 rc=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --max) max="${2:-600}" ; shift 2 ;;
            --max=*) max="${1#--max=}" ; shift ;;
            *) echo "pins.sh wait: unknown argument: $1" >&2 ; return 2 ;;
        esac
    done
    [[ "$max" =~ ^[0-9]+$ ]] || max=600
    cpf_toolchain_wait "$max" || rc=$?
    if [[ "$rc" -eq 3 ]]; then
        CPF_TC_REASON="sync in progress${CPF_TC_LOCK_PID:+ (pid $CPF_TC_LOCK_PID)}"
        echo "toolchain: $CPF_TC_REASON, still running after ${max}s; log: $(cpf_toolchain_log_file); lock: $(cpf_toolchain_lock_dir)"
        return 3
    fi
    rc=0
    cpf_toolchain_status || rc=$?
    if [[ "$rc" -eq 0 ]]; then
        echo "toolchain: current"
        return 0
    fi
    echo "toolchain: stale ($CPF_TC_REASON); run: $(cpf_toolchain_command ensure)"
    _cpf_tc_log_tail
    return 1
}

# --- triggers -------------------------------------------------------------------

# A rebase or bisect step is no place to sync (bisect runs post-checkout
# at every step).
_cpf_tc_git_busy() {
    [[ -d "$CPF_TC_GIT_DIR/rebase-merge" || -d "$CPF_TC_GIT_DIR/rebase-apply" \
        || -f "$CPF_TC_GIT_DIR/BISECT_LOG" ]] && return 0
    [[ "${GIT_REFLOG_ACTION:-}" == *rebase* ]] && return 0
    return 1
}

# Did the pin sources (or the policy, which holds sync_command) change
# between <a> and <b>? An error counts as changed.
_cpf_tc_pins_changed() {
    local a="$1" b="$2" paths=() rc=0
    while IFS= read -r p; do
        [[ -n "$p" ]] && paths+=("$p")
    done < <(cpf_toolchain_sources)
    paths+=(.cpf/policy.json)
    git -C "$CPF_TC_ROOT" diff --quiet "$a" "$b" -- "${paths[@]}" 2>/dev/null || rc=$?
    [[ "$rc" -ne 0 ]]
}

# Inline in a terminal (progress shown), else in the background.
_cpf_tc_trigger_sync() {
    if [[ -t 1 && -z "${CLAUDECODE:-}" ]]; then
        _cpf_tc_cmd_ensure --auto
    else
        _cpf_tc_cmd_ensure --auto --background
    fi
}

# Branch switch, pull, finished rebase: report; sync only with
# toolchain.sync_on_switch and known content.
_cpf_tc_trigger_switch() {
    local rc=0
    cpf_toolchain_status trigger || rc=$?
    [[ "$rc" -eq 1 ]] || return 0
    if [[ "$CPF_TC_ON_SWITCH" == true ]]; then
        # ensure --auto applies the known-and-allowed rule.
        _cpf_tc_trigger_sync
        return 0
    fi
    local extra=""
    [[ "$CPF_TC_KNOWN" -eq 1 ]] || extra="; new pin content: review it first"
    _cpf_tc_say "pin sources changed; toolchain stale ($CPF_TC_REASON)$extra; run: $(cpf_toolchain_command ensure)"
}

_cpf_tc_cmd_trigger() {
    local event="${1:-}"
    shift || true
    cpf_toolchain_init || return 0
    case "$event" in
        post-checkout)
            local prev="${1:-}" new="${2:-}" flag="${3:-}"
            [[ "$flag" == 1 ]] || return 0
            _cpf_tc_git_busy && return 0
            if [[ "$prev" =~ ^0+$ ]]; then
                # A new worktree (or clone): sync known content.
                _cpf_tc_trigger_sync
                return 0
            fi
            [[ -n "$prev" && -n "$new" ]] || return 0
            _cpf_tc_pins_changed "$prev" "$new" || return 0
            _cpf_tc_trigger_switch
            ;;
        post-merge | post-rewrite)
            if [[ "$event" == post-rewrite ]]; then
                # The rebase is over (its state files may still exist).
                [[ "${1:-}" == rebase ]] || return 0
            else
                _cpf_tc_git_busy && return 0
            fi
            if git -C "$CPF_TC_ROOT" rev-parse -q --verify ORIG_HEAD >/dev/null 2>&1; then
                _cpf_tc_pins_changed ORIG_HEAD HEAD || return 0
            fi
            _cpf_tc_trigger_switch
            ;;
        session)
            local rc=0
            cpf_toolchain_status trigger || rc=$?
            case "$rc" in
                1) _cpf_tc_cmd_ensure --auto --background ;;
                3) _cpf_tc_say "toolchain sync running in the background; log: $(cpf_toolchain_log_file)" ;;
            esac
            ;;
    esac
    return 0
}

cpf_toolchain_cli() {
    local mode="$1"
    shift
    _cpf_tc_clear_git_env
    case "$mode" in
        status) _cpf_tc_cmd_status "$@" ;;
        ensure) _cpf_tc_cmd_ensure "$@" ;;
        wait) _cpf_tc_cmd_wait "$@" ;;
        trigger) _cpf_tc_cmd_trigger "$@" || true ; return 0 ;;
        _sync) _cpf_tc_child ;;
    esac
}
