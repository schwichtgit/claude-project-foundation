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
#                               content, and either no step can run code
#                               from the checkout (lifecycle scripts, local
#                               packages, .npmrc settings, a built uv
#                               project, mise hooks/env/templates, a custom
#                               sync_command) or HEAD is vetted (equal to or
#                               an ancestor of origin/HEAD or of a HEAD an
#                               explicit ensure synced). Otherwise it prints
#                               the command. mise and uv are not called
#                               before that decision. Always exits 0.
#                               Inside Claude Code (CLAUDECODE=1) a sync
#                               never runs inline: it runs in the
#                               background and ensure waits for it at most
#                               CPF_TOOLCHAIN_ENSURE_WAIT seconds (100).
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

# The per-worktree lock: a directory with "pid" and "token". Taken with
# mkdir (atomic). A lock whose pid is dead (or that has no pid after a
# minute) is taken over in place: the caller that creates
# "takeover.<dead pid>" inside it wins, re-reads the pid it saw, and only
# then writes its own; every other caller backs off. Sets
# CPF_TC_LOCK_TOKEN. Returns 1 when a live sync holds it.
_cpf_tc_write_owner() {
    local lock="$1"
    CPF_TC_LOCK_TOKEN="$$.$RANDOM.$RANDOM"
    printf '%s\n' "$CPF_TC_LOCK_TOKEN" >"$lock/token.$$" && mv -f "$lock/token.$$" "$lock/token" || return 1
    printf '%s\n' "$$" >"$lock/pid.$$" && mv -f "$lock/pid.$$" "$lock/pid" || return 1
    return 0
}

_cpf_tc_lock() {
    local lock seen="" now="" claim
    lock="$(cpf_toolchain_lock_dir)"
    CPF_TC_LOCK_TOKEN=""
    if mkdir "$lock" 2>/dev/null; then
        _cpf_tc_write_owner "$lock" || { rm -rf "$lock"; return 1; }
        return 0
    fi
    cpf_toolchain_locked && return 1
    [[ -f "$lock/pid" ]] && seen="$(<"$lock/pid")"
    claim="$lock/takeover.${seen:-none}"
    # A claim left by a takeover that died before it finished.
    if [[ -d "$claim" && -n "$(find "$claim" -maxdepth 0 -mmin +1 2>/dev/null)" ]]; then
        rmdir "$claim" 2>/dev/null || true
    fi
    mkdir "$claim" 2>/dev/null || return 1
    [[ -f "$lock/pid" ]] && now="$(<"$lock/pid")"
    if [[ "$now" != "$seen" ]] || cpf_toolchain_locked; then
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

_cpf_tc_unlock() {
    _cpf_tc_owns_lock && rm -rf "$(cpf_toolchain_lock_dir)"
    return 0
}

# Run one sync step from the checkout root, stdin closed.
_cpf_tc_run_step() {
    local step="$1" rc=0 errf
    echo "+ $(cpf_toolchain_step_cmd "$step")"
    case "$step" in
        mise)
            if ! command -v mise >/dev/null 2>&1; then
                echo "cpf: skipped: mise is not installed (the mise config's tools come from PATH)" >&2
                return 0
            fi
            errf="$(mktemp "${TMPDIR:-/tmp}/cpf-tc.XXXXXX")" || return 1
            if [[ -n "$(cpf_mise_lock_file)" ]]; then
                _cpf_mise_run install --locked 2>"$errf" || rc=$?
            else
                _cpf_mise_run install 2>"$errf" || rc=$?
            fi
            cat "$errf" >&2
            if [[ "$rc" -ne 0 ]] && grep -qi 'not trusted' "$errf"; then
                echo "cpf: mise does not trust $(cpf_mise_config); run: mise trust $(cpf_mise_config)" >&2
            fi
            rm -f "$errf"
            # Later steps (npm ci) run under the pinned node.
            _CPF_MISE_PATH_DONE=0
            cpf_mise_path_prefix
            ;;
        npm) (cd "$CPF_TC_ROOT" && npm ci --prefix "$CPF_TC_NODE_ROOT" </dev/null) || rc=$? ;;
        pnpm | yarn | bun)
            # The project's own manager, never npm in its place.
            if ! command -v "$step" >/dev/null 2>&1; then
                echo "cpf: $step is not installed (${CPF_TC_NODE_PM_SPEC:-$CPF_TC_NODE_LOCK}); install it (for example: corepack enable $step), then run the sync again" >&2
                return 1
            fi
            local args=(install --frozen-lockfile)
            if [[ "$step" == yarn ]] && _cpf_tc_yarn_berry; then
                args=(install --immutable)
            fi
            (cd "$CPF_TC_ROOT/$CPF_TC_NODE_LOCKDIR" && "$step" "${args[@]}" </dev/null) || rc=$?
            ;;
        uv) (cd "$CPF_TC_ROOT" && uv sync --frozen </dev/null) || rc=$? ;;
        custom) (cd "$CPF_TC_ROOT" && sh -c "$CPF_TC_SYNC_CMD" </dev/null) || rc=$? ;;
    esac
    [[ "$rc" -eq 0 ]] || echo "cpf: sync step failed (rc=$rc): $(cpf_toolchain_step_cmd "$step")" >&2
    return "$rc"
}

# The sync itself; the caller holds the lock. <kind> is manual (an explicit
# ensure: its HEAD becomes a vetted commit) or auto (a trigger: records
# nothing in the known set). Returns 0 when the stamp was written.
_cpf_tc_sync() {
    local kind="${1:-manual}" step out broken head=""
    _cpf_tc_owns_lock || { echo "cpf: the sync lock is not ours; nothing done" >&2; return 1; }
    echo "cpf: toolchain sync ($kind) in $CPF_TC_ROOT ($(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true))"
    head="$(git -C "$CPF_TC_ROOT" rev-parse -q --verify HEAD 2>/dev/null || true)"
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
        _cpf_tc_owns_lock || { echo "cpf: lost the sync lock; stopping" >&2; return 1; }
        _cpf_tc_run_step "$step" || return 1
    done
    echo "+ pins.sh report (full pin check)"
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
    # The installed state after the sync is what the stamp records.
    _CPF_TC_INIT=0
    unset CPF_MISE_MISSING
    cpf_toolchain_init || return 1
    _cpf_tc_state || return 1
    if cpf_mise_config >/dev/null && command -v mise >/dev/null 2>&1; then
        _cpf_tc_mise_missing
        if [[ -n "$_CPF_TC_MISE_MISSING_LIST" ]]; then
            echo "cpf: mise tools are still not installed after the sync: $_CPF_TC_MISE_MISSING_LIST" >&2
            return 1
        fi
    fi
    _cpf_tc_owns_lock || { echo "cpf: lost the sync lock; no stamp written" >&2; return 1; }
    cpf_toolchain_write_stamp false || return 1
    if [[ "$kind" == manual ]]; then
        cpf_toolchain_add_known "$head" || true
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
    _cpf_tc_sync "$kind"
}

# --- may a trigger sync on its own? ----------------------------------------------

# Return 0 when <step> cannot run code from the checkout; else 1 with
# _CPF_TC_EXEC_WHY. Anything that cannot be established counts as "can".
_cpf_tc_noexec() {
    local step="$1" np d f line out
    np="$(_cpf_tc_np)"
    d="$CPF_TC_ROOT/${np}"
    _CPF_TC_EXEC_WHY=""
    case "$step" in
        custom)
            _CPF_TC_EXEC_WHY="toolchain.sync_command"
            return 1
            ;;
        npm)
            if [[ -f "${d}binding.gyp" ]]; then
                _CPF_TC_EXEC_WHY="${np}binding.gyp (node-gyp rebuild)"
                return 1
            fi
            for f in "${d}.npmrc" "$CPF_TC_ROOT/.npmrc"; do
                [[ -f "$f" ]] || continue
                while IFS= read -r line || [[ -n "$line" ]]; do
                    line="${line#"${line%%[![:space:]]*}"}"
                    [[ -z "$line" || "$line" == \#* || "$line" == \;* ]] && continue
                    if [[ "$line" =~ ^(@[^:=]+:)?registry[[:space:]]*= || "$line" == //* ]] \
                        || [[ "$line" =~ ^(always-auth|strict-ssl|save-exact|save-prefix|engine-strict|fund|audit|progress|loglevel|legacy-peer-deps|package-lock|update-notifier)[[:space:]]*= ]]; then
                        continue
                    fi
                    _CPF_TC_EXEC_WHY=".npmrc setting ${line%%=*}"
                    return 1
                done <"$f"
            done
            out="$(jq -r -n --slurpfile pj "${d}package.json" --slurpfile lock "${d}package-lock.json" '
                ($pj[0].scripts // {}) as $s
                | ([["preinstall","install","postinstall","prepublish","preprepare","prepare","postprepare"][]
                    | select($s[.] != null) | "package.json script " + .]
                   + (if $pj[0].workspaces != null then ["package.json workspaces"] else [] end)
                   + ([($lock[0].packages // {}) | to_entries[]
                       | select(.key != "" and ((.key | test("(^|/)node_modules/") | not)
                                or .value.link == true
                                or ((.value.resolved // "") | startswith("file:"))))]
                      | if length > 0 then ["local packages in package-lock.json"] else [] end))
                | .[0] // "none"' 2>/dev/null)" || out=""
            if [[ "$out" != none ]]; then
                _CPF_TC_EXEC_WHY="${out:-unreadable package.json or package-lock.json}"
                return 1
            fi
            return 0
            ;;
        pnpm | yarn | bun)
            local lp
            lp="$(_cpf_tc_lp)"
            for f in "${lp}.pnpmfile.cjs" "${lp}pnpm-workspace.yaml" "${lp}.yarn/plugins" \
                "${lp}.yarn/releases" "${lp}bunfig.toml"; do
                if [[ -e "$CPF_TC_ROOT/$f" ]]; then
                    _CPF_TC_EXEC_WHY="$f"
                    return 1
                fi
            done
            for f in "${lp}.yarnrc" "${lp}.yarnrc.yml"; do
                [[ -f "$CPF_TC_ROOT/$f" ]] || continue
                if grep -qE '(^|[[:space:]])(yarnPath|yarn-path|plugins)[[:space:]]*[:=]?' "$CPF_TC_ROOT/$f"; then
                    _CPF_TC_EXEC_WHY="$f (yarnPath or plugins)"
                    return 1
                fi
            done
            # .npmrc: the same allowlist as npm.
            for f in "${d}.npmrc" "$CPF_TC_ROOT/${lp}.npmrc" "$CPF_TC_ROOT/.npmrc"; do
                [[ -f "$f" ]] || continue
                while IFS= read -r line || [[ -n "$line" ]]; do
                    line="${line#"${line%%[![:space:]]*}"}"
                    [[ -z "$line" || "$line" == \#* || "$line" == \;* ]] && continue
                    if [[ "$line" =~ ^(@[^:=]+:)?registry[[:space:]]*= || "$line" == //* ]] \
                        || [[ "$line" =~ ^(always-auth|strict-ssl|save-exact|save-prefix|engine-strict|fund|audit|progress|loglevel|legacy-peer-deps|package-lock|update-notifier)[[:space:]]*= ]]; then
                        continue
                    fi
                    _CPF_TC_EXEC_WHY=".npmrc setting ${line%%=*}"
                    return 1
                done <"$f"
            done
            for f in "${d}package.json" "$CPF_TC_ROOT/${lp}package.json"; do
                [[ -f "$f" ]] || continue
                out="$(jq -r '(.scripts // {}) as $s
                    | ([["preinstall","install","postinstall","prepublish","preprepare","prepare","postprepare"][]
                        | select($s[.] != null) | "package.json script " + .]
                       + (if .workspaces != null then ["package.json workspaces"] else [] end))
                    | .[0] // "none"' "$f" 2>/dev/null)" || out=""
                if [[ "$out" != none ]]; then
                    _CPF_TC_EXEC_WHY="${out:-unreadable package.json}"
                    return 1
                fi
            done
            # Local packages in the lockfile run their own scripts.
            if [[ "$CPF_TC_NODE_LOCK" == *.lockb ]]; then
                _CPF_TC_EXEC_WHY="bun.lockb (binary, cannot be read)"
                return 1
            fi
            if grep -qE '(file:|link:|portal:|workspace:)' "$CPF_TC_ROOT/$CPF_TC_NODE_LOCK" 2>/dev/null; then
                _CPF_TC_EXEC_WHY="local packages in $CPF_TC_NODE_LOCK"
                return 1
            fi
            return 0
            ;;
        uv)
            if [[ -f "$CPF_TC_ROOT/uv.toml" ]]; then
                _CPF_TC_EXEC_WHY="uv.toml"
                return 1
            fi
            if [[ -f "$CPF_TC_ROOT/pyproject.toml" ]] && grep -qE \
                '^[[:space:]]*\[(build-system|tool\.uv\.workspace|tool\.uv\.sources)|^[[:space:]]*package[[:space:]]*=[[:space:]]*true|(^|[^A-Za-z0-9_-])(path|workspace|editable)[[:space:]]*=' \
                "$CPF_TC_ROOT/pyproject.toml"; then
                _CPF_TC_EXEC_WHY="pyproject.toml builds the project or a local source"
                return 1
            fi
            if grep -qE 'source[[:space:]]*=[[:space:]]*\{[[:space:]]*(editable|directory|path)[[:space:]]*=' \
                "$CPF_TC_ROOT/uv.lock" 2>/dev/null; then
                _CPF_TC_EXEC_WHY="uv.lock has a local (editable, directory or path) source"
                return 1
            fi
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
                # Only min_version and plain [tools] version strings.
                if ! awk '
                    /^[ \t]*(#|$)/ { next }
                    /^[ \t]*\[/ { s = $0; gsub(/[ \t]/, "", s); if (s == "[tools]") { sect = "tools"; next } bad = 1; exit }
                    sect == "" && /^[ \t]*min_version[ \t]*=[ \t]*"[^"{}]*"[ \t]*(#.*)?$/ { next }
                    sect == "tools" && /^[ \t]*("[^"{}]+"|[A-Za-z0-9_.:\/@-]+)[ \t]*=[ \t]*"[^"{}]*"[ \t]*(#.*)?$/ { next }
                    { bad = 1; exit }
                    END { exit bad }' "$CPF_TC_ROOT/$f"; then
                    _CPF_TC_EXEC_WHY="$f has more than min_version and plain [tools] versions"
                    return 1
                fi
            done < <(cpf_mise_configs)
            return 0
            ;;
    esac
    _CPF_TC_EXEC_WHY="unknown step $step"
    return 1
}

# Is HEAD a commit already vetted: equal to or an ancestor of the remote
# default branch (origin/HEAD) or of a HEAD an explicit sync recorded?
_cpf_tc_head_vetted() {
    local head c cands=""
    head="$(git -C "$CPF_TC_ROOT" rev-parse -q --verify HEAD 2>/dev/null)" || return 1
    c="$(git -C "$CPF_TC_ROOT" rev-parse -q --verify refs/remotes/origin/HEAD 2>/dev/null || true)"
    [[ -n "$c" ]] && cands+="$c"$'\n'
    if [[ -f "$(cpf_toolchain_known_file)" ]]; then
        cands+="$(awk 'NF == 2 { print $2 }' "$(cpf_toolchain_known_file)" | tail -n 50)"$'\n'
    fi
    while IFS= read -r c; do
        [[ -n "$c" ]] || continue
        [[ "$c" == "$head" ]] && return 0
        git -C "$CPF_TC_ROOT" merge-base --is-ancestor "$head" "$c" 2>/dev/null && return 0
    done <<<"$cands"
    return 1
}

# After a stale status: may a trigger sync on its own? Known content, and
# either no step can run code from the checkout or HEAD is vetted. Decided
# from file reads and git only; mise and uv are not called. Sets CPF_TC_DENY.
cpf_toolchain_auto_allowed() {
    local s why=""
    CPF_TC_DENY=""
    if [[ "$CPF_TC_KNOWN" -ne 1 ]]; then
        CPF_TC_DENY="new pin content"
        return 1
    fi
    for s in "${CPF_TC_STEPS[@]:-}"; do
        [[ -n "$s" ]] || continue
        _cpf_tc_noexec "$s" || why+="${why:+, }$_CPF_TC_EXEC_WHY"
    done
    [[ -z "$why" ]] && return 0
    _cpf_tc_head_vetted && return 0
    CPF_TC_DENY="the install can run code from this checkout ($why), and HEAD is not a vetted commit"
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
            echo "toolchain: $CPF_TC_REASON; log: $(cpf_toolchain_log_file)"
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
                if [[ "${#CPF_TC_STEPS[@]}" -gt 0 ]] && _cpf_tc_state; then
                    cpf_toolchain_add_known "$(git -C "$CPF_TC_ROOT" rev-parse -q --verify HEAD 2>/dev/null || true)" || true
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
        (_cpf_tc_sync "$kind") || rc=$?
        _cpf_tc_unlock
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
        echo "toolchain: sync still running after ${max}s; log: $(cpf_toolchain_log_file)"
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

# The checkout to work on: the current directory's, when CLAUDE_PROJECT_DIR
# names another worktree of the same repository (a session that entered a
# worktree runs the printed command there). Same rule as the plugin hooks'
# cpf_hook_project_root.
_cpf_tc_pick_root() {
    local top common_top common_project
    [[ -n "${CLAUDE_PROJECT_DIR:-}" ]] || return 0
    top="$(git rev-parse --show-toplevel 2>/dev/null)" || return 0
    [[ -n "$top" ]] || return 0
    [[ "$(cd -P "$CPF_PROJECT_ROOT" 2>/dev/null && pwd -P)" != "$(cd -P "$top" && pwd -P)" ]] || return 0
    common_top="$(cd "$top" && cd -P "$(git rev-parse --git-common-dir)" 2>/dev/null && pwd -P || true)"
    common_project="$(cd "$CPF_PROJECT_ROOT" 2>/dev/null && cd -P "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null && pwd -P || true)"
    if [[ -n "$common_top" && "$common_top" == "$common_project" ]]; then
        CPF_PROJECT_ROOT="$top"
        export CPF_PROJECT_ROOT CLAUDE_PROJECT_DIR="$top"
    fi
    return 0
}

cpf_toolchain_cli() {
    local mode="$1"
    shift
    _cpf_tc_pick_root
    _cpf_tc_clear_git_env
    case "$mode" in
        status) _cpf_tc_cmd_status "$@" ;;
        ensure) _cpf_tc_cmd_ensure "$@" ;;
        wait) _cpf_tc_cmd_wait "$@" ;;
        trigger) _cpf_tc_cmd_trigger "$@" || true ; return 0 ;;
        _sync) _cpf_tc_child ;;
    esac
}
