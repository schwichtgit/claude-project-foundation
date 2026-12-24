#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2034  # CPF_TC_* are outputs read by the sourcing script
# cpf-toolchain.sh -- is this checkout's installed toolchain the one its pins
# ask for? Sourced by pins.sh (status, ensure, wait, trigger) and verify.sh
# (the toolchain-stamp gate at the agent and git boundaries). Requires
# cpf-tools.sh (and so cpf-mise.sh) to be sourced first. Never executed
# directly.
#
# The installed state is the truth; the stamp is a cache over it.
#
# Sync steps (pins.sh ensure). Policy toolchain.sync_command (run with
# `sh -c` at the checkout root) replaces the defaults, which are those that
# apply:
#   mise    a mise.toml/.mise.toml: `mise install [--locked]` (--locked with
#           a mise.lock; skipped with a warning when mise is not on PATH)
#   npm     <node root>/package-lock.json: `npm ci --prefix <node root>`
#   pnpm    pnpm-lock.yaml: `pnpm install --frozen-lockfile`
#   yarn    yarn.lock: `yarn install --frozen-lockfile` (yarn 1) or
#           `yarn install --immutable` (yarn 2+)
#   bun     bun.lock or bun.lockb: `bun install --frozen-lockfile`
#           (package.json's packageManager field names the manager; the
#           lockfile at the node root, else at the checkout root for a
#           workspace. A missing manager fails the sync with its name;
#           there is no fallback to npm. Corepack may download it: that is
#           an install like any other, never run by a gate.)
#   uv      uv.lock: `uv sync --frozen --inexact`, with --extra/--group for
#           each extra or group that holds a linter or test tool cpf runs, or
#           that is installed already (_cpf_tc_uv_flags). --inexact: nothing
#           the project installed another way is removed
# A checkout with no step has nothing to sync and is always current.
#
# Each step depends only on its own inputs (go.sum and Cargo.lock belong to
# no default step; a custom command depends on all of them):
#   mise    every committed project config (cpf_mise_configs in
#           lib/cpf-mise.sh) with its mise.lock, .tool-versions, and the
#           local overrides mise applies (mise.local.toml, mise.<env>.toml,
#           config.local.toml)
#   npm     package.json, package-lock.json, npm-shrinkwrap.json, .npmrc
#           (node root and checkout root); marker
#           node_modules/.package-lock.json (content hash)
#   pnpm    package.json, pnpm-lock.yaml, pnpm-workspace.yaml, .pnpmfile.cjs,
#           .npmrc; markers node_modules/.modules.yaml and .pnpm/lock.yaml
#   yarn    package.json, yarn.lock, .yarnrc, .yarnrc.yml; marker
#           node_modules/.yarn-integrity (1) or .yarn/install-state.gz (2+)
#   bun     package.json, bun.lock(b), bunfig.toml, .npmrc; marker the
#           node_modules directory's mtime
#   uv      uv.lock, pyproject.toml, .python-version(s), uv.toml; marker
#           .venv/pyvenv.cfg (content hash plus mtime and size)
# The pin files no step installs but the pin check acts on (.tool-versions,
# .cpf/shellcheck-checksums) are in every stamp and fingerprint with a step
# ("pins|src:..."): a change alone re-stamps, but it is new content for an
# automatic sync.
#
# Stamp: $(git rev-parse --git-dir)/cpf-toolchain.stamp, per worktree, JSON:
#   {"schema": 2, "key": "<entries on one line>", "runtime_version": "...",
#    "written_at": "<UTC>", "adopted": false, "fingerprint": "<hash>",
#    "steps": ["npm", ...], "entries": ["npm|src:package-lock.json=<hash>",
#    "npm|mark:node_modules/.package-lock.json=<hash>", "steps=npm", ...]}
# status: the cheap key (one `git hash-object` over the inputs and markers,
# a bash compare; no jq, no tool) equal to the stamp's means current. When
# a step's entries differ, an accurate check of that step decides:
#   npm     node_modules/.package-lock.json against package-lock.json (every
#           installed entry matches version and integrity, every
#           non-optional lock entry under node_modules/, links included, is
#           installed) and package.json's dependency fields against the
#           lock's root entry (jq, files only)
#   pnpm    node_modules/.pnpm/lock.yaml (what pnpm installed) equals
#           pnpm-lock.yaml
#   yarn,   no cheap accurate check: the marker rule (the install record
#   bun     exists and is newer than the lockfile and package.json)
#   uv      the sync command with --check and a .venv (an older uv without
#           --check: the marker exists and is newer than uv.lock and
#           pyproject.toml)
#   mise    nothing the config declares is missing (`mise ls --missing`;
#           an untrusted config or a failed listing is no verdict, as in
#           the mise gate)
#   custom  none: a changed input is stale
# Passing re-stamps. With no stamp yet the same checks adopt an install
# made another way ("adopted": true). In trigger mode (git hooks, session
# hooks) the uv and mise checks, which run those tools on the checkout's
# config, are deferred: the caller decides first whether an automatic sync
# is allowed at all (cpf-toolchain-cli.sh), and only then calls them.
#
# Known content: $(git rev-parse --git-common-dir)/cpf-toolchain-known,
# shared by every worktree: "<fingerprint>" or "<fingerprint> <commit>"
# lines. The fingerprint hashes the step inputs, the steps, node.root and
# sync_command (not the markers or the runtime version). An explicit
# `pins.sh ensure` that synced adds "<fingerprint> <HEAD>": the commit is
# vetted, its install ran because the user asked. An adoption or re-stamp
# from an explicit run (verify.sh, pins.sh status) adds the fingerprint
# alone: that content is installed here, but at no known commit. Nothing a
# trigger runs writes this file.
#
# Lock: $(git rev-parse --git-dir)/cpf-toolchain.lock, a directory:
#   pid          the pins.sh process that holds it
#   start.<pid>  when that process started: a pid the system has reused is
#                not the holder
#   work         "<pid> <start>" lines of the processes that install; while
#                one of them lives the lock is held, also when the holder
#                was killed (kill -9)
#   token        the holder's proof of ownership

_CPF_TC_INIT=0
CPF_TC_ROOT=""
CPF_TC_GIT_DIR=""
CPF_TC_COMMON_DIR=""
CPF_TC_NODE_ROOT="."
CPF_TC_SYNC_CMD=""
CPF_TC_ON_SWITCH=false
CPF_TC_STEPS=()
CPF_TC_ENTRIES=""
CPF_TC_FP_TEXT=""
CPF_TC_FINGERPRINT=""
CPF_TC_CHANGED=""
CPF_TC_REASON=""
CPF_TC_KNOWN=0
CPF_TC_LOCK_PID=""
CPF_TC_STALE_STEPS=""
CPF_TC_DEFERRED=0

# Resolve the checkout, its git dirs, and the policy's toolchain settings.
# Returns 1 outside a git checkout.
cpf_toolchain_init() {
    [[ "$_CPF_TC_INIT" -eq 0 ]] || return 0
    local file out nr="" sw="" cmd="" text
    CPF_TC_ROOT="$CPF_PROJECT_ROOT"
    _cpf_tc_git_dirs || return 1
    file="${CPF_POLICY_FILE:-$CPF_TC_ROOT/.cpf/policy.json}"
    text=""
    [[ -f "$file" ]] && text="$(<"$file")"
    # jq only when the policy has a key this reads (hot path: no process).
    if [[ "$text" == *'"toolchain"'* || "$text" == *'"node"'* ]]; then
        out="$(jq -j '[(.node.root // "" | tostring),
                      (.toolchain.sync_on_switch // false | tostring),
                      (.toolchain.sync_command // "" | tostring)] | join("\u001f")' \
            "$file" 2>/dev/null)" || out=""
        IFS=$'\x1f' read -r -d '' nr sw cmd <<<"$out" || true
        cmd="${cmd%$'\n'}"
    fi
    # Same rule as cpf_node_root (lib/cpf-tools.sh).
    nr="${nr%/}"
    if [[ -z "$nr" || "$nr" == /* || "$nr" == *..* ]]; then
        nr="."
    fi
    CPF_TC_NODE_ROOT="$nr"
    [[ "$sw" == true ]] && CPF_TC_ON_SWITCH=true
    CPF_TC_SYNC_CMD="$cmd"
    _cpf_tc_steps
    _CPF_TC_INIT=1
    return 0
}

# The checkout's git dir and common dir. Read from the .git entry (a
# directory, or a "gitdir:" file in a linked worktree) without running git
# on the hot path; anything unusual asks git.
_cpf_tc_git_dirs() {
    local dotgit="$CPF_TC_ROOT/.git" line gd common=""
    CPF_TC_GIT_DIR=""
    CPF_TC_COMMON_DIR=""
    if [[ -d "$dotgit" && -f "$dotgit/HEAD" ]]; then
        CPF_TC_GIT_DIR="$dotgit"
        CPF_TC_COMMON_DIR="$dotgit"
        return 0
    fi
    if [[ -f "$dotgit" ]]; then
        IFS= read -r line <"$dotgit" || true
        gd="${line#gitdir: }"
        if [[ "$line" == "gitdir: "* && -n "$gd" ]]; then
            [[ "$gd" == /* ]] || gd="$CPF_TC_ROOT/$gd"
            if [[ -f "$gd/HEAD" ]]; then
                if [[ -f "$gd/commondir" ]]; then
                    IFS= read -r common <"$gd/commondir" || true
                    [[ -z "$common" || "$common" == /* ]] || common="$gd/$common"
                fi
                if [[ -n "$common" && -d "$common" ]]; then
                    CPF_TC_GIT_DIR="$gd"
                    CPF_TC_COMMON_DIR="$(cd -P "$common" && pwd -P)" || return 1
                    return 0
                elif [[ ! -f "$gd/commondir" ]]; then
                    CPF_TC_GIT_DIR="$gd"
                    CPF_TC_COMMON_DIR="$gd"
                    return 0
                fi
            fi
        fi
    fi
    local dirs
    dirs="$(git -C "$CPF_TC_ROOT" rev-parse --path-format=absolute --git-dir --git-common-dir 2>/dev/null)" || return 1
    CPF_TC_GIT_DIR="${dirs%%$'\n'*}"
    CPF_TC_COMMON_DIR="${dirs#*$'\n'}"
    [[ -n "$CPF_TC_GIT_DIR" && -n "$CPF_TC_COMMON_DIR" ]]
}

# <node root>/ as a path prefix ("" for the checkout root).
_cpf_tc_np() {
    if [[ "$CPF_TC_NODE_ROOT" == "." ]]; then
        printf ''
    else
        printf '%s/' "$CPF_TC_NODE_ROOT"
    fi
}

_cpf_tc_steps() {
    CPF_TC_STEPS=()
    if [[ -n "$CPF_TC_SYNC_CMD" ]]; then
        CPF_TC_STEPS=(custom)
        return 0
    fi
    # mise stays optional: no config, no step. The step follows the
    # config alone, so the stamp and the fingerprint do not depend on
    # whether this PATH has mise; without mise the step is skipped at
    # sync time with one warning.
    if cpf_mise_config >/dev/null; then
        CPF_TC_STEPS+=(mise)
    fi
    _cpf_tc_node_manager
    [[ -n "$CPF_TC_NODE_PM" ]] && CPF_TC_STEPS+=("$CPF_TC_NODE_PM")
    [[ -f "$CPF_TC_ROOT/uv.lock" ]] && CPF_TC_STEPS+=(uv)
    return 0
}

# The node package manager step, if any. Sets CPF_TC_NODE_PM (npm, pnpm,
# yarn, bun, or empty), CPF_TC_NODE_LOCK (its lockfile, checkout-relative)
# and CPF_TC_NODE_LOCKDIR (the directory it installs in: the node root, or
# the checkout root for a workspace whose lockfile lives there).
# package.json's packageManager field names the manager; without it the
# lockfile does (package-lock.json, pnpm-lock.yaml, yarn.lock, bun.lock,
# bun.lockb). The step exists only when that manager's lockfile exists;
# a project with none of them has no node step. File reads only.
CPF_TC_NODE_PM=""
CPF_TC_NODE_LOCK=""
CPF_TC_NODE_LOCKDIR="."
CPF_TC_NODE_PM_SPEC=""
_cpf_tc_lockfiles_of() {
    case "$1" in
        npm) printf '%s\n' package-lock.json ;;
        pnpm) printf '%s\n' pnpm-lock.yaml ;;
        yarn) printf '%s\n' yarn.lock ;;
        bun) printf '%s\n' bun.lock bun.lockb ;;
    esac
}
_cpf_tc_node_manager() {
    local np dir pj text pm="" f cand
    CPF_TC_NODE_PM=""
    CPF_TC_NODE_LOCK=""
    CPF_TC_NODE_LOCKDIR="."
    CPF_TC_NODE_PM_SPEC=""
    np="$(_cpf_tc_np)"
    for dir in "$np" ""; do
        pj="$CPF_TC_ROOT/${dir}package.json"
        if [[ -z "$pm" && -f "$pj" ]]; then
            text="$(<"$pj")"
            if [[ "$text" =~ \"packageManager\"[[:space:]]*:[[:space:]]*\"(npm|pnpm|yarn|bun)@([^\"]*)\" ]]; then
                pm="${BASH_REMATCH[1]}"
                CPF_TC_NODE_PM_SPEC="${BASH_REMATCH[1]}@${BASH_REMATCH[2]}"
            fi
        fi
        [[ -z "$np" ]] && break
    done
    for dir in "$np" ""; do
        for cand in npm pnpm yarn bun; do
            [[ -z "$pm" || "$pm" == "$cand" ]] || continue
            # npm keeps its historic rule: package-lock.json at the node
            # root only.
            [[ "$cand" == npm && "$dir" != "$np" ]] && continue
            while IFS= read -r f; do
                if [[ -f "$CPF_TC_ROOT/${dir}$f" ]]; then
                    CPF_TC_NODE_PM="$cand"
                    CPF_TC_NODE_LOCK="${dir}$f"
                    CPF_TC_NODE_LOCKDIR="${dir%/}"
                    CPF_TC_NODE_LOCKDIR="${CPF_TC_NODE_LOCKDIR:-.}"
                    return 0
                fi
            done < <(_cpf_tc_lockfiles_of "$cand")
        done
        [[ -z "$np" ]] && break
    done
    return 0
}

# <lockdir>/ as a path prefix.
_cpf_tc_lp() {
    if [[ "$CPF_TC_NODE_LOCKDIR" == "." ]]; then
        printf ''
    else
        printf '%s/' "$CPF_TC_NODE_LOCKDIR"
    fi
}

# yarn 2+ (berry): packageManager yarn@2+, a .yarnrc.yml, or a berry
# lockfile (__metadata).
_cpf_tc_yarn_berry() {
    local lp
    lp="$(_cpf_tc_lp)"
    [[ "$CPF_TC_NODE_PM_SPEC" =~ ^yarn@([2-9]|[1-9][0-9]) ]] && return 0
    [[ -f "$CPF_TC_ROOT/${lp}.yarnrc.yml" ]] && return 0
    grep -q '^__metadata:' "$CPF_TC_ROOT/${lp}yarn.lock" 2>/dev/null
}

# The command line of one step, for messages and the log.
cpf_toolchain_step_cmd() {
    case "$1" in
        mise)
            if [[ -n "$(cpf_mise_lock_file)" ]]; then
                printf 'mise install --locked\n'
            else
                printf 'mise install\n'
            fi
            ;;
        npm) printf 'npm ci --prefix %s\n' "$CPF_TC_NODE_ROOT" ;;
        pnpm) printf 'pnpm install --frozen-lockfile (in %s)\n' "$CPF_TC_NODE_LOCKDIR" ;;
        yarn)
            if _cpf_tc_yarn_berry; then
                printf 'yarn install --immutable (in %s)\n' "$CPF_TC_NODE_LOCKDIR"
            else
                printf 'yarn install --frozen-lockfile (in %s)\n' "$CPF_TC_NODE_LOCKDIR"
            fi
            ;;
        bun) printf 'bun install --frozen-lockfile (in %s)\n' "$CPF_TC_NODE_LOCKDIR" ;;
        uv)
            _cpf_tc_uv_flags
            printf 'uv sync --frozen --inexact%s\n' "${CPF_TC_UV_FLAGS[*]:+ ${CPF_TC_UV_FLAGS[*]}}"
            ;;
        custom) printf '%s\n' "$CPF_TC_SYNC_CMD" ;;
    esac
}

# Project mise configs beyond mise.toml/.mise.toml that exist (mise reads
# them all; measured with mise 2026.12 `mise config ls`).
# Local and per-environment mise configs that exist (mise.local.toml,
# mise.<env>.toml, config.local.toml, conf.d/*.local.toml), and .miserc.toml,
# which selects the environments. Not pin sources (lib/cpf-mise.sh), but
# mise applies them: hashed so a change is noticed, and counted as able to
# run code for automatic syncs.
_cpf_tc_mise_overrides() {
    local f r="$CPF_TC_ROOT"
    for f in "$r"/mise.*.toml "$r"/.mise.*.toml "$r"/.config/mise.*.toml \
        "$r"/mise/config.*.toml "$r"/.mise/config.*.toml "$r"/.config/mise/config.*.toml \
        "$r"/mise/mise.*.toml "$r"/.config/mise/mise.*.toml \
        "$r"/mise/conf.d/*.local.toml "$r"/.mise/conf.d/*.local.toml \
        "$r"/.config/mise/conf.d/*.local.toml \
        "$r"/.miserc.toml "$r"/.config/miserc.toml "$r"/.config/mise/miserc.toml "$r"/mise/miserc.toml; do
        [[ -f "$f" ]] && printf '%s\n' "${f#"$r"/}"
    done
    return 0
}

# Inputs of one step, relative to the checkout root (candidates; callers
# keep those that exist).
_cpf_tc_step_sources() {
    local np
    np="$(_cpf_tc_np)"
    case "$1" in
        mise)
            # Every committed project config (lib/cpf-mise.sh lists them)
            # and the mise.lock mise uses for it, then .tool-versions and
            # the local overrides.
            local cfg
            while IFS= read -r cfg; do
                [[ -n "$cfg" ]] || continue
                printf '%s\n' "$cfg"
                _cpf_mise_lock_for "$cfg"
            done < <(cpf_mise_configs)
            printf '%s\n' .tool-versions
            _cpf_tc_mise_overrides
            ;;
        npm)
            # npm reads an npm-shrinkwrap.json before package-lock.json.
            printf '%s\n' "${np}package.json" "${np}package-lock.json" "${np}npm-shrinkwrap.json" "${np}.npmrc"
            [[ -z "$np" ]] || printf '%s\n' .npmrc
            ;;
        pnpm | yarn | bun)
            local lp
            lp="$(_cpf_tc_lp)"
            printf '%s\n' "${np}package.json" "${lp}package.json" "$CPF_TC_NODE_LOCK" \
                "${np}.npmrc" "${lp}.npmrc" .npmrc
            case "$1" in
                pnpm) printf '%s\n' "${lp}pnpm-workspace.yaml" "${lp}.pnpmfile.cjs" ;;
                yarn) printf '%s\n' "${lp}.yarnrc" "${lp}.yarnrc.yml" .yarnrc .yarnrc.yml ;;
                bun) printf '%s\n' "${lp}bunfig.toml" ;;
            esac
            ;;
        uv) printf '%s\n' uv.lock pyproject.toml .python-version .python-versions uv.toml ;;
        pins) printf '%s\n' .tool-versions .cpf/shellcheck-checksums ;;
        custom)
            _cpf_tc_step_sources mise
            _cpf_tc_step_sources npm
            local cpm
            for cpm in pnpm yarn bun; do
                [[ "$CPF_TC_NODE_PM" == "$cpm" ]] && _cpf_tc_step_sources "$cpm"
            done
            _cpf_tc_step_sources uv
            printf '%s\n' go.sum Cargo.lock
            ;;
    esac
}

# Every input of the steps that apply (the git hooks diff these).
cpf_toolchain_sources() {
    local s
    for s in "${CPF_TC_STEPS[@]:-}"; do
        [[ -n "$s" ]] && _cpf_tc_step_sources "$s"
    done
    return 0
}

_cpf_tc_step_markers() {
    local lp
    lp="$(_cpf_tc_lp)"
    case "$1" in
        npm) printf '%snode_modules/.package-lock.json\n' "$(_cpf_tc_np)" ;;
        pnpm) printf '%s\n' "${lp}node_modules/.modules.yaml" "${lp}node_modules/.pnpm/lock.yaml" ;;
        yarn)
            if _cpf_tc_yarn_berry; then
                printf '%s\n' "${lp}.yarn/install-state.gz"
            else
                printf '%s\n' "${lp}node_modules/.yarn-integrity"
            fi
            ;;
        # bun writes no install record cpf knows of: the node_modules
        # directory itself (its mtime) is the marker.
        bun) printf '%s\n' "${lp}node_modules/" ;;
        uv) printf '.venv/pyvenv.cfg\n' ;;
    esac
}

# Compute CPF_TC_ENTRIES (the stamp key) and CPF_TC_FP_TEXT (what the
# fingerprint hashes). One git hash-object over every file that exists.
_cpf_tc_state() {
    local files=() tags=() f s hashes="" h i=0 version steps missing="" seen
    for s in "${CPF_TC_STEPS[@]:-}" pins; do
        [[ -n "$s" ]] || continue
        seen=$'\n'
        while IFS= read -r f; do
            [[ -n "$f" && -f "$CPF_TC_ROOT/$f" ]] || continue
            [[ "$seen" == *$'\n'"$f"$'\n'* ]] && continue
            seen+="$f"$'\n'
            files+=("$f")
            tags+=("$s|src")
        done < <(_cpf_tc_step_sources "$s")
        while IFS= read -r f; do
            [[ -n "$f" ]] || continue
            if [[ "$f" == */ ]]; then
                # A directory marker: its mtime (GNU stat, else BSD stat).
                if [[ -d "$CPF_TC_ROOT/$f" ]]; then
                    h="$(stat -c '%Y' "$CPF_TC_ROOT/$f" 2>/dev/null || stat -f '%m' "$CPF_TC_ROOT/$f" 2>/dev/null || echo present)"
                    missing+="$s|mark:$f=dir:$h"$'\n'
                else
                    missing+="$s|mark:$f=-"$'\n'
                fi
            elif [[ -f "$CPF_TC_ROOT/$f" ]]; then
                files+=("$f")
                tags+=("$s|mark")
            else
                missing+="$s|mark:$f=-"$'\n'
            fi
        done < <(_cpf_tc_step_markers "$s")
    done
    if [[ "${#files[@]}" -gt 0 ]]; then
        hashes="$(cd "$CPF_TC_ROOT" && git hash-object --no-filters -- "${files[@]}" 2>/dev/null)" || return 1
    fi
    CPF_TC_ENTRIES=""
    CPF_TC_FP_TEXT=""
    while IFS= read -r h; do
        [[ -n "$h" ]] || continue
        f="${files[$i]}"
        if [[ "${tags[$i]}" == *"|src" ]]; then
            CPF_TC_ENTRIES+="${tags[$i]}:$f=$h"$'\n'
            CPF_TC_FP_TEXT+="${tags[$i]}:$f=$h"$'\n'
        else
            # A recreated venv can have the same pyvenv.cfg: add mtime and
            # size (GNU stat, else BSD stat; content only without stat).
            if [[ "$f" == .venv/pyvenv.cfg ]]; then
                h+=":$(stat -c '%Y.%s' "$CPF_TC_ROOT/$f" 2>/dev/null \
                    || stat -f '%m.%z' "$CPF_TC_ROOT/$f" 2>/dev/null || true)"
            fi
            CPF_TC_ENTRIES+="${tags[$i]}:$f=$h"$'\n'
        fi
        i=$((i + 1))
    done <<<"$hashes"
    CPF_TC_ENTRIES+="$missing"
    steps="${CPF_TC_STEPS[*]:-}"
    version=unknown
    [[ -f "$CPF_RUNTIME_DIR/VERSION" ]] && version="$(<"$CPF_RUNTIME_DIR/VERSION")"
    CPF_TC_ENTRIES+="steps=$steps"$'\n'"node-root=$CPF_TC_NODE_ROOT"$'\n'"runtime=$version"$'\n'
    CPF_TC_FP_TEXT+="steps=$steps"$'\n'"node-root=$CPF_TC_NODE_ROOT"$'\n'
    # sync_command can be several lines; hash it, never list it raw.
    if [[ -n "$CPF_TC_SYNC_CMD" ]]; then
        h="$(git hash-object --stdin <<<"$CPF_TC_SYNC_CMD" 2>/dev/null)" || return 1
        CPF_TC_ENTRIES+="sync-command=$h"$'\n'
        CPF_TC_FP_TEXT+="sync-command=$h"$'\n'
    fi
    return 0
}

# Fingerprint of the content a sync would run on (computed on demand).
cpf_toolchain_fingerprint() {
    CPF_TC_FINGERPRINT="$(git hash-object --stdin <<<"$CPF_TC_FP_TEXT" 2>/dev/null)" || CPF_TC_FINGERPRINT=""
    [[ -n "$CPF_TC_FINGERPRINT" ]]
}

cpf_toolchain_known_file() { printf '%s/cpf-toolchain-known\n' "$CPF_TC_COMMON_DIR"; }
cpf_toolchain_stamp_file() { printf '%s/cpf-toolchain.stamp\n' "$CPF_TC_GIT_DIR"; }
cpf_toolchain_lock_dir() { printf '%s/cpf-toolchain.lock\n' "$CPF_TC_GIT_DIR"; }
cpf_toolchain_log_file() { printf '%s/cpf-toolchain.log\n' "$CPF_TC_GIT_DIR"; }

# The command a user or Claude runs to sync: the project's runtime path
# when it is the one running, else this runtime's absolute path.
cpf_toolchain_command() {
    local p="$CPF_RUNTIME_DIR/pins.sh"
    if [[ -f "$CPF_TC_ROOT/.cpf/runtime/pins.sh" && "$CPF_TC_ROOT/.cpf/runtime/pins.sh" -ef "$p" ]]; then
        p=".cpf/runtime/pins.sh"
    fi
    printf 'bash %s %s\n' "$p" "${1:-ensure}"
}

# Is process <pid> alive (a zombie is not)? Sets CPF_TC_PROC to what tells
# it from a later process with the same pid: its start time. Linux (any
# userland; busybox ps has no lstart): /proc, no process started. Elsewhere
# ps, in a fixed locale and zone. Empty when it cannot be read (no ps, a
# sandbox that forbids it).
CPF_TC_PROC=""
_cpf_tc_proc() {
    local pid="$1" stat="" boot="" state a b c d e f
    CPF_TC_PROC=""
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    if [[ -r /proc/self/stat ]]; then
        { IFS= read -r -d '' stat <"/proc/$pid/stat"; } 2>/dev/null || true
        if [[ -n "$stat" ]]; then
            # "<pid> (<name>) <state> ..."; the name can hold anything.
            # The start time, in ticks since boot, is field 22.
            read -r state a a a a a a a a a a a a a a a a a a b c <<<"${stat##*) }" || true
            [[ "$state" != [ZXx] ]] || return 1
            { IFS= read -r boot </proc/sys/kernel/random/boot_id; } 2>/dev/null || true
            [[ "$b" =~ ^[0-9]+$ ]] && CPF_TC_PROC="$boot.$b"
            return 0
        fi
    else
        stat="$(LC_ALL=C TZ=UTC0 ps -o stat= -o lstart= -p "$pid" 2>/dev/null)" || stat=""
        read -r state b c d e f <<<"$stat" || true
        if [[ -n "$state" ]]; then
            [[ "$state" != Z* ]] || return 1
            [[ -n "$f" ]] && CPF_TC_PROC="${b}_${c}_${d}_${e}_${f}"
            return 0
        fi
    fi
    kill -0 "$pid" 2>/dev/null
}

# Is <pid>, recorded in <lock> with start time <start>, still that process?
# Without both start times (an older cpf's lock, no ps) a live pid counts
# for an hour after the lock last changed, no longer: it may be reused.
_cpf_tc_holder_live() { # <lock> <pid> <start>
    _cpf_tc_proc "$2" || return 1
    if [[ -n "$3" && -n "$CPF_TC_PROC" ]]; then
        # Not a bare return: called from a trap, bash 5 would then return
        # the status from before the trap.
        [[ "$3" == "$CPF_TC_PROC" ]] || return 1
        return 0
    fi
    [[ -z "$(find "$1" -maxdepth 0 -mmin +60 2>/dev/null)" ]]
}

# Return 0 when a live sync holds the lock (sets CPF_TC_LOCK_PID): the
# process that took it, or an install it left behind. A lock without a pid
# younger than a minute is being taken: held.
cpf_toolchain_locked() {
    local lock pid="" start="" work=""
    lock="$(cpf_toolchain_lock_dir)"
    CPF_TC_LOCK_PID=""
    [[ -d "$lock" ]] || return 1
    # The files can go away between a test and a read.
    { IFS= read -r pid <"$lock/pid"; } 2>/dev/null || true
    if [[ -z "$pid" ]]; then
        if [[ -n "$(find "$lock" -maxdepth 0 -mmin +1 2>/dev/null)" ]]; then
            return 1
        fi
        return 0
    fi
    { IFS= read -r start <"$lock/start.$pid"; } 2>/dev/null || true
    if _cpf_tc_holder_live "$lock" "$pid" "$start"; then
        CPF_TC_LOCK_PID="$pid"
        return 0
    fi
    { IFS= read -r -d '' work <"$lock/work"; } 2>/dev/null || true
    while read -r pid start; do
        [[ -n "$pid" ]] || continue
        if _cpf_tc_holder_live "$lock" "$pid" "$start"; then
            CPF_TC_LOCK_PID="$pid"
            return 0
        fi
    done <<<"$work"
    return 1
}

# Is this fingerprint in the known-good set?
_cpf_tc_is_known() {
    local known
    known="$(cpf_toolchain_known_file)"
    CPF_TC_KNOWN=0
    cpf_toolchain_fingerprint || return 0
    if [[ -f "$known" ]] && grep -qE "^$CPF_TC_FINGERPRINT( |\$)" "$known"; then
        CPF_TC_KNOWN=1
    fi
    return 0
}

# Add the fingerprint to the known-good set: "<fp> <commit>" for an
# explicit sync at <commit>, "<fp>" otherwise.
cpf_toolchain_add_known() {
    local commit="${1:-}" known line
    known="$(cpf_toolchain_known_file)"
    cpf_toolchain_fingerprint || return 0
    line="$CPF_TC_FINGERPRINT${commit:+ $commit}"
    if [[ -f "$known" ]]; then
        grep -qxF -- "$line" "$known" && return 0
        if [[ -z "$commit" ]] && grep -qE "^$CPF_TC_FINGERPRINT( |\$)" "$known"; then
            return 0
        fi
    fi
    printf '%s\n' "$line" >>"$known"
}

# Mise tools the config declares but has not installed, comma-joined.
# verify.sh has already asked (its mise gate set CPF_MISE_MISSING). Sets
# _CPF_TC_MISE_UNKNOWN when the answer is unknown (listing failed, config
# not trusted). Only on explicit paths: a trigger never asks mise first.
_cpf_tc_mise_missing() {
    _CPF_TC_MISE_UNKNOWN=""
    command -v mise >/dev/null 2>&1 || return 0
    if [[ "${CPF_MISE_MISSING+set}" != set ]]; then
        cpf_mise_missing_installs 2>/dev/null || true
    fi
    if [[ "$_CPF_MISE_STATE" == untrusted ]]; then
        _CPF_TC_MISE_UNKNOWN="mise does not trust $(cpf_mise_config); run: mise trust $(cpf_mise_config)"
    elif [[ -n "${CPF_MISE_LIST_ERROR:-}" ]]; then
        _CPF_TC_MISE_UNKNOWN="$CPF_MISE_LIST_ERROR"
    fi
    _CPF_TC_MISE_MISSING_LIST=""
    if [[ -n "${CPF_MISE_MISSING:-}" ]]; then
        _CPF_TC_MISE_MISSING_LIST="$(printf '%s\n' "$CPF_MISE_MISSING" | awk 'NF { printf "%s%s", (n++ ? ", " : ""), $1 } END { print "" }')"
    fi
    return 0
}

# The entries on one line, as the stamp's "key" holds them: compared with
# a bash pattern, no jq on the hot path.
_cpf_tc_key() {
    local k="${CPF_TC_ENTRIES%$'\n'}"
    printf '%s\n' "${k//$'\n'/|}"
}

# Write the stamp for the current state. Args: adopted (true|false).
cpf_toolchain_write_stamp() {
    local adopted="${1:-false}" stamp version
    stamp="$(cpf_toolchain_stamp_file)"
    version="$(cat "$CPF_RUNTIME_DIR/VERSION" 2>/dev/null || echo unknown)"
    cpf_toolchain_fingerprint || true
    jq -n --arg version "$version" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo unknown)" \
        --argjson adopted "$adopted" --arg fp "$CPF_TC_FINGERPRINT" \
        --arg steps "${CPF_TC_STEPS[*]:-}" --arg entries "$CPF_TC_ENTRIES" \
        --arg key "$(_cpf_tc_key)" \
        '{schema: 2, key: $key, runtime_version: $version, written_at: $at, adopted: $adopted,
          fingerprint: $fp,
          steps: ($steps | split(" ") | map(select(length > 0))),
          entries: ($entries | split("\n") | map(select(length > 0)))}' \
        >"$stamp.tmp" 2>/dev/null && mv -f "$stamp.tmp" "$stamp"
}

# --- accurate checks of the installed state -----------------------------------

# npm: the hidden lockfile npm writes into node_modules against the lock,
# and package.json's dependency fields against the lock's root entry.
_cpf_tc_npm_installed() {
    local np d hid
    np="$(_cpf_tc_np)"
    d="$CPF_TC_ROOT/${np}"
    [[ -f "${d}package-lock.json" && -f "${d}package.json" ]] || return 1
    hid="${d}node_modules/.package-lock.json"
    # npm writes no node_modules (and no hidden lockfile) for a lock with
    # nothing to install: compare against an empty install then.
    if [[ ! -f "$hid" ]]; then
        hid="$(mktemp "${TMPDIR:-/tmp}/cpf-tc.XXXXXX")" || return 1
        printf '{"packages": {}}\n' >"$hid"
    fi
    local rc=0
    jq -e -n --slurpfile lock "${d}package-lock.json" --slurpfile hid "$hid" \
        --slurpfile pj "${d}package.json" '
        def deps(o): {d: (o.dependencies // {}), dd: (o.devDependencies // {}),
                      od: (o.optionalDependencies // {}), pd: (o.peerDependencies // {})};
        def same(a; b; f): (a[f] == null or b[f] == null or a[f] == b[f]);
        ($lock[0].packages // {}) as $L | ($hid[0].packages // {}) as $H |
        (deps($pj[0]) == deps($L[""] // {}))
        and ([$H | to_entries[] | select(.key != "") | . as $e | $L[$e.key] as $l
              | $l != null and same($l; $e.value; "version") and same($l; $e.value; "integrity")
                and (($l.link == true) == ($e.value.link == true))] | all)
        and ([$L | to_entries[]
              | select(.key != "" and (.key | test("(^|/)node_modules/"))
                       and .value.optional != true
                       and .value.inBundle != true and .value.devOptional != true)
              | $H[.key] != null] | all)' >/dev/null 2>&1 || rc=$?
    [[ "$hid" == "${d}node_modules/.package-lock.json" ]] || rm -f "$hid"
    return "$rc"
}

# The extras and dependency groups a sync keeps, as CPF_TC_UV_FLAGS
# (--extra <e>, --group <g>): plain `uv sync` installs the default groups
# only. Those that hold a tool cpf runs, and those whose requirements are all
# installed already. Read from uv.lock and the .venv's *.dist-info names; uv
# is not run. None when the lock declares conflicts between them: which ones
# go together is the project's to say (toolchain.sync_command).
CPF_TC_UV_FLAGS=()
_cpf_tc_uv_flags() {
    local d have="" flag
    CPF_TC_UV_FLAGS=()
    [[ -f "$CPF_TC_ROOT/uv.lock" ]] || return 0
    for d in "$CPF_TC_ROOT"/.venv/lib/python*/site-packages/*.dist-info; do
        [[ -d "$d" ]] || continue
        d="${d##*/}"
        have+="${d%%-*} "
    done
    while IFS= read -r flag; do
        [[ "$flag" =~ ^(extra|group)\ ([A-Za-z0-9][A-Za-z0-9._-]*)$ ]] || continue
        CPF_TC_UV_FLAGS+=("--${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}")
    done < <(awk -v have="$have" '
        BEGIN {
            n = split(tolower(have), h, " ")
            for (i = 1; i <= n; i++) { gsub(/[_.]+/, "-", h[i]); inst[h[i]] = 1 }
            n = split("ruff black mypy pytest shellcheck-py", h, " ")
            for (i = 1; i <= n; i++) tool[h[i]] = 1
        }
        function finish() {
            if (key != "" && (linter || (all && some))) out = out kind " " key "\n"
            key = ""
        }
        # The requirements on one line; one with a marker may not apply here.
        function reqs(s,   name, rest) {
            while (match(s, /\{ *name *= *"[^"]*"/)) {
                name = substr(s, RSTART, RLENGTH)
                rest = substr(s, RSTART + RLENGTH)
                sub(/^[^"]*"/, "", name)
                sub(/"$/, "", name)
                if (name in tool) linter = 1
                if (name in inst) some = 1
                else if (rest !~ /^[^}]*marker *=/) all = 0
                s = rest
            }
        }
        { sub(/\r$/, "") }
        /^conflicts *=/ { conflict = 1; exit }
        /^\[/ {
            finish(); kind = ""
            if ($0 == "[[package]]") root = 0
            else if ($0 == "[package.optional-dependencies]" && root) kind = "extra"
            else if ($0 == "[package.dev-dependencies]" && root) kind = "group"
            else if ($0 == "[manifest.dependency-groups]") kind = "group"
            next
        }
        kind == "" && /^source *= *\{ *(virtual|editable) *= *"\." *\}/ { root = 1; next }
        kind == "" { next }
        /^[^ \t].*= *\[/ {
            finish()
            key = $1; gsub(/"/, "", key)
            linter = 0; some = 0; all = 1
            reqs(substr($0, index($0, "[") + 1))
            next
        }
        key != "" { reqs($0) }
        END { finish(); if (!conflict) printf "%s", out }' "$CPF_TC_ROOT/uv.lock" 2>/dev/null)
    return 0
}

# cpf_toolchain_uv_flags <dir>: the same flags for the uv.lock in <dir>, on
# one line; nothing when there are none. The CI templates call this.
cpf_toolchain_uv_flags() {
    local CPF_TC_ROOT="$1"
    _cpf_tc_uv_flags || return 0
    [[ "${#CPF_TC_UV_FLAGS[@]}" -eq 0 ]] || printf '%s\n' "${CPF_TC_UV_FLAGS[*]}"
}

# uv: the sync command with --check (no changes made) and a .venv; without
# uv, or an older uv without --check (usage error), the marker rule. Extras
# and groups cpf does not know about are not a reason to call the
# environment stale (--inexact), and never removed by the sync.
_cpf_tc_uv_installed() {
    local v="$CPF_TC_ROOT/.venv/pyvenv.cfg" out rc=0
    [[ -f "$v" ]] || return 1
    if command -v uv >/dev/null 2>&1; then
        _cpf_tc_uv_flags
        out="$(cd "$CPF_TC_ROOT" && uv sync --frozen --inexact ${CPF_TC_UV_FLAGS[@]+"${CPF_TC_UV_FLAGS[@]}"} \
            --check </dev/null 2>&1)" || rc=$?
        if [[ "$rc" -eq 0 ]]; then
            grep -qi 'would create' <<<"$out" && return 1
            return 0
        fi
        [[ "$rc" -eq 2 ]] || return 1
    fi
    [[ "$v" -nt "$CPF_TC_ROOT/uv.lock" ]] || return 1
    if [[ -f "$CPF_TC_ROOT/pyproject.toml" ]]; then
        [[ "$v" -nt "$CPF_TC_ROOT/pyproject.toml" ]] || return 1
    fi
    return 0
}

# pnpm: the lockfile pnpm keeps of what it installed
# (node_modules/.pnpm/lock.yaml) equals pnpm-lock.yaml, and the
# .modules.yaml marker exists.
_cpf_tc_pnpm_installed() {
    local lp cur h
    lp="$(_cpf_tc_lp)"
    cur="$CPF_TC_ROOT/${lp}node_modules/.pnpm/lock.yaml"
    [[ -f "$CPF_TC_ROOT/${lp}node_modules/.modules.yaml" && -f "$cur" ]] || return 1
    h="$(git hash-object --no-filters -- "$cur" "$CPF_TC_ROOT/$CPF_TC_NODE_LOCK" 2>/dev/null)" || return 1
    [[ "${h%%$'\n'*}" == "${h#*$'\n'}" ]]
}

# yarn, bun: no cheap accurate check; the marker rule: the install record
# exists and is newer than the lockfile and package.json.
_cpf_tc_marker_installed() {
    local m lp
    lp="$(_cpf_tc_lp)"
    m="$(_cpf_tc_step_markers "$1" | head -n 1)"
    m="$CPF_TC_ROOT/${m%/}"
    [[ -e "$m" && "$m" -nt "$CPF_TC_ROOT/$CPF_TC_NODE_LOCK" ]] || return 1
    if [[ -f "$CPF_TC_ROOT/${lp}package.json" ]]; then
        [[ "$m" -nt "$CPF_TC_ROOT/${lp}package.json" ]] || return 1
    fi
    return 0
}

# One step's installed state. Returns 0 installed, 1 not, 2 deferred (a
# trigger: the check would run the tool on the checkout's config).
_cpf_tc_step_installed() {
    local step="$1" mode="$2"
    case "$step" in
        npm) _cpf_tc_npm_installed ;;
        pnpm) _cpf_tc_pnpm_installed ;;
        yarn | bun) _cpf_tc_marker_installed "$step" ;;
        uv)
            [[ "$mode" == trigger ]] && return 2
            _cpf_tc_uv_installed
            ;;
        mise)
            [[ "$mode" == trigger ]] && return 2
            # mise is optional: without it there is nothing to check.
            command -v mise >/dev/null 2>&1 || return 0
            _cpf_tc_mise_missing
            # An untrusted config or a failed listing gives no verdict here
            # (the mise gate in verify.sh and pins.sh report those).
            [[ -z "$_CPF_TC_MISE_MISSING_LIST" ]]
            ;;
        *) return 1 ;;
    esac
}

# Entries of one step ("<step>|..."), or the global ones ("=" lines).
_cpf_tc_block() { # <entries> <step|global>
    local line out=""
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        if [[ "$2" == global ]]; then
            [[ "$line" == *"|"* || "$line" == runtime=* ]] && continue
            out+="$line"$'\n'
        elif [[ "$line" == "$2|"* ]]; then
            out+="$line"$'\n'
        fi
    done <<<"$1"
    printf '%s' "$out"
}

# Names of the inputs and markers that differ between two entry blocks.
_cpf_tc_changed_names() { # <old> <new>
    local line name changed=""
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        [[ $'\n'"$1" == *$'\n'"$line"$'\n'* ]] && continue
        name="${line%%=*}"
        changed+="${name#*:}"$'\n'
    done <<<"$2"
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        [[ $'\n'"$2" == *$'\n'"$line"$'\n'* ]] && continue
        name="${line%%=*}"
        changed+="${name#*:}"$'\n'
    done <<<"$1"
    printf '%s' "$changed"
}

# Compare the installed state with the stamp.
#   cpf_toolchain_status [explicit|auto|trigger]
#     explicit  verify.sh, pins.sh status/ensure/wait: every check; a
#               passing re-stamp adds the fingerprint to the known set
#     auto      an automatic sync already allowed: every check, no known-set
#               write
#     trigger   a git or session hook before that decision: checks that run
#               uv or mise are deferred (counted stale), no known-set write
# Returns 0 current (or nothing to sync), 1 stale, 3 sync in progress.
# Sets CPF_TC_REASON (one phrase), CPF_TC_CHANGED (names, ", "-joined),
# CPF_TC_STALE_STEPS, CPF_TC_DEFERRED (1 when a check was deferred), and
# CPF_TC_KNOWN (set when stale). Re-stamps after a passing accurate check.
cpf_toolchain_status() {
    local mode="${1:-explicit}"
    CPF_TC_REASON=""
    CPF_TC_CHANGED=""
    CPF_TC_KNOWN=0
    CPF_TC_STALE_STEPS=""
    CPF_TC_DEFERRED=0
    cpf_toolchain_init || return 0
    # A sync that holds the lock, unless it is this process (the child
    # deciding again under its own lock).
    if cpf_toolchain_locked && [[ "$CPF_TC_LOCK_PID" != "$$" ]]; then
        CPF_TC_REASON="sync in progress${CPF_TC_LOCK_PID:+ (pid $CPF_TC_LOCK_PID)}"
        return 3
    fi
    [[ "${#CPF_TC_STEPS[@]}" -gt 0 ]] || return 0
    _cpf_tc_state || return 0
    local stamp text="" key old="" have_stamp=0 s step_old step_new rc
    local has_mise=0 changed_steps="" stale_steps="" names="" reasons=""
    for s in "${CPF_TC_STEPS[@]}"; do
        [[ "$s" == mise ]] && has_mise=1
    done
    stamp="$(cpf_toolchain_stamp_file)"
    if [[ -f "$stamp" ]]; then
        have_stamp=1
        text="$(<"$stamp")"
        key="$(_cpf_tc_key)"
        if [[ "$text" == *"\"key\": \"$key\""* ]]; then
            # Current by the cheap key. mise installs are not in the key:
            # an explicit run asks mise (verify.sh has the answer already).
            if [[ "$has_mise" -eq 1 && "$mode" != trigger ]] && command -v mise >/dev/null 2>&1; then
                _cpf_tc_mise_missing
                if [[ -n "$_CPF_TC_MISE_MISSING_LIST" ]]; then
                    CPF_TC_REASON="mise tools not installed: $_CPF_TC_MISE_MISSING_LIST"
                    CPF_TC_STALE_STEPS="mise"
                    _cpf_tc_is_known
                    return 1
                fi
            fi
            return 0
        fi
        old="$(jq -r 'if .schema == 2 then .entries[]? else empty end' "$stamp" 2>/dev/null)" || old=""
    fi
    # Which steps changed: their own entries, or all of them when a global
    # entry (steps, node root, sync command) or the stamp format changed.
    if [[ -z "$old" || "$(_cpf_tc_block "$old" global)" != "$(_cpf_tc_block "$CPF_TC_ENTRIES" global)" ]]; then
        changed_steps="${CPF_TC_STEPS[*]}"
    else
        for s in "${CPF_TC_STEPS[@]}"; do
            step_old="$(_cpf_tc_block "$old" "$s")"
            step_new="$(_cpf_tc_block "$CPF_TC_ENTRIES" "$s")"
            if [[ "$step_old" != "$step_new" ]]; then
                changed_steps+="$s "
                names+="$(_cpf_tc_changed_names "$step_old" "$step_new")"$'\n'
            fi
        done
        if [[ "$has_mise" -eq 1 && "$mode" != trigger && " $changed_steps " != *" mise "* ]]; then
            # Unchanged inputs, but mise installs may still be missing
            # (asked on explicit runs only).
            changed_steps+="mise "
        fi
    fi
    for s in $changed_steps; do
        rc=0
        _cpf_tc_step_installed "$s" "$mode" || rc=$?
        case "$rc" in
            0) ;;
            2)
                CPF_TC_DEFERRED=1
                stale_steps+="$s "
                ;;
            *)
                stale_steps+="$s "
                if [[ "$s" == mise && -n "${_CPF_TC_MISE_MISSING_LIST:-}" ]]; then
                    reasons+="${reasons:+; }mise tools not installed: $_CPF_TC_MISE_MISSING_LIST"
                fi
                ;;
        esac
    done
    if [[ -z "$stale_steps" ]]; then
        local adopted=false
        if [[ "$have_stamp" -eq 0 ]]; then
            adopted=true
        elif [[ "$text" == *'"adopted": true'* ]]; then
            adopted=true
        fi
        cpf_toolchain_write_stamp "$adopted" || true
        if [[ "$mode" == explicit ]]; then
            cpf_toolchain_add_known || true
        fi
        return 0
    fi
    CPF_TC_STALE_STEPS="${stale_steps% }"
    CPF_TC_CHANGED="$(printf '%s' "$names" | awk 'NF && !seen[$0]++ { printf "%s%s", (n++ ? ", " : ""), $0 } END { print "" }')"
    if [[ -n "$reasons" ]]; then
        CPF_TC_REASON="$reasons"
    elif [[ "$have_stamp" -eq 0 ]]; then
        CPF_TC_REASON="never synced in this checkout"
    elif [[ -n "$CPF_TC_CHANGED" ]]; then
        CPF_TC_REASON="changed: $CPF_TC_CHANGED"
    else
        CPF_TC_REASON="$CPF_TC_STALE_STEPS not installed as pinned"
    fi
    _cpf_tc_is_known
    return 1
}

# Wait while a sync holds the lock, at most <max> seconds. Returns 0 when
# no sync is running (any more), 3 on timeout.
cpf_toolchain_wait() {
    local max="${1:-600}" start=$SECONDS
    cpf_toolchain_init || return 0
    while cpf_toolchain_locked; do
        if [[ $((SECONDS - start)) -ge "$max" ]]; then
            return 3
        fi
        sleep 1 2>/dev/null || return 3
    done
    return 0
}
