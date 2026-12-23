#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2034  # CPF_MISE_* are outputs read by the sourcing script
# cpf-mise.sh -- optional mise support for the cpf checks runtime. Sourced
# by cpf-tools.sh; never executed directly.
#
# mise is optional. Nothing here calls mise unless the project root has a
# mise.toml or .mise.toml:
#   no mise config          mise is never called; no output
#   config, no mise on PATH one stderr line per run, then tools resolve as
#                           without mise (pins.sh reports the tools that
#                           mise would have pinned as unpinned)
#   config not trusted      one stderr line naming `mise trust <path>`;
#                           every mise lookup is then "no answer"
#
# When the project pins a tool with mise, the mise copy is used everywhere:
# cpf_mise_path_prefix puts the installed mise tool directories first on
# PATH for the whole process (verify.sh at every boundary, the formatter
# hook), and cpf_mise_check_installs fails a run when a tool the config
# declares is not installed, instead of falling back to the PATH copy.
#
# mise is only asked where a tool is (`mise which`, `mise bin-paths`) and
# what is installed (`mise ls --local [--missing] --json`). Nothing here
# runs `mise exec`, `mise install`, or `mise env`, so a gate never installs
# or downloads. Every call runs from the project root with stdin closed (a
# trust prompt cannot hang) and with:
#   MISE_IGNORED_CONFIG_PATHS  the user-wide configs (~/.config/mise,
#                              ~/.tool-versions), which would otherwise add
#                              tools and change versions
#   MISE_CEILING_PATHS         the parent of the project root, so a worktree
#                              nested in another checkout (.claude/worktrees/)
#                              does not read that checkout's mise.toml
# cpf sets no mise settings through mise.toml.

# Run state: "" (not yet looked at), off (no config), missing (config, no
# mise), on, untrusted.
_CPF_MISE_STATE=""
_CPF_MISE_CONFIG=""
_CPF_MISE_PATH_DONE=0

# Path of the project's mise config (mise.toml, else .mise.toml); returns 1
# when there is none. Reads files only.
cpf_mise_config() {
    local f
    for f in mise.toml .mise.toml; do
        if [[ -f "$CPF_PROJECT_ROOT/$f" ]]; then
            printf '%s\n' "$CPF_PROJECT_ROOT/$f"
            return 0
        fi
    done
    return 1
}

# The lockfile beside the config (mise.lock; .mise.lock for .mise.toml),
# empty when there is none.
cpf_mise_lock_file() {
    local cfg dir base
    cfg="$(cpf_mise_config)" || return 0
    dir="$(dirname "$cfg")"
    base="$(basename "$cfg")"
    if [[ "$base" == .mise.toml && -f "$dir/.mise.lock" ]]; then
        printf '%s\n' "$dir/.mise.lock"
    elif [[ -f "$dir/mise.lock" ]]; then
        printf '%s\n' "$dir/mise.lock"
    fi
}

# Return 0 when the project has a mise config and mise is on PATH. The
# first call prints the "mise not found" line when the config exists but
# mise does not. Runs in the calling shell (not in $(...)) so the state
# and the one-line warning are kept for the whole run.
cpf_mise_active() {
    if [[ -z "$_CPF_MISE_STATE" ]]; then
        if ! _CPF_MISE_CONFIG="$(cpf_mise_config)"; then
            _CPF_MISE_STATE=off
        elif command -v mise >/dev/null 2>&1; then
            _CPF_MISE_STATE=on
        else
            _CPF_MISE_STATE=missing
            echo "cpf: $(basename "$_CPF_MISE_CONFIG") present but mise not found; tools from PATH" >&2
        fi
    fi
    [[ "$_CPF_MISE_STATE" == on ]]
}

# Run mise from the project root with the isolation environment. stdout
# and stderr are the caller's; stdin is closed.
_cpf_mise_run() {
    local root parent cfg_home ignored
    root="$(cd -P "$CPF_PROJECT_ROOT" 2>/dev/null && pwd -P)" || return 1
    parent="$(dirname "$root")"
    ignored="$HOME/.config/mise:$HOME/.tool-versions"
    cfg_home="${XDG_CONFIG_HOME:-}"
    if [[ -n "$cfg_home" && "$cfg_home/mise" != "$HOME/.config/mise" ]]; then
        ignored="$cfg_home/mise:$ignored"
    fi
    (
        cd "$root" || exit 1
        MISE_IGNORED_CONFIG_PATHS="$ignored" MISE_CEILING_PATHS="$parent" \
            mise "$@" </dev/null
    )
}

# mise refused the config: say once how to trust it, and stop asking.
_cpf_mise_check_trust() {
    local errfile="$1"
    [[ -s "$errfile" ]] || return 1
    grep -qi 'not trusted' "$errfile" || return 1
    if [[ "$_CPF_MISE_STATE" != untrusted ]]; then
        _CPF_MISE_STATE=untrusted
        echo "cpf: mise does not trust $_CPF_MISE_CONFIG; run: mise trust $_CPF_MISE_CONFIG (tools from other sources)" >&2
    fi
    return 0
}

# Ask mise for the real path of <tool> (`mise which`: no shims, no
# install). Sets CPF_MISE_PATH and returns 0 only for an absolute path to
# an existing executable; any error, other output, or no mise config is
# "no answer" (returns 1). Call it directly, not in $(...).
cpf_mise_which() {
    local tool="$1" out="" errfile
    CPF_MISE_PATH=""
    cpf_mise_active || return 1
    errfile="$(mktemp "${TMPDIR:-/tmp}/cpf-mise.XXXXXX")" || return 1
    out="$(_cpf_mise_run which "$tool" 2>"$errfile")" || {
        _cpf_mise_check_trust "$errfile" || true
        rm -f "$errfile"
        return 1
    }
    rm -f "$errfile"
    out="${out%%$'\n'*}"
    [[ "$out" == /* && -f "$out" && -x "$out" ]] || return 1
    # mise which returns the installed binary; a shim is never used.
    [[ "$out" != */shims/* ]] || return 1
    CPF_MISE_PATH="$out"
    return 0
}

# Prepend the directories of the project's installed mise tools
# (`mise bin-paths`: no install) to PATH for the current process, once per
# run: every check then runs the mise copy of go, gofmt, cargo, node, npm,
# task, shfmt, ... Entry point for verify.sh and the formatter hook. No-op
# without a mise config (mise is not called) or without mise; never fails.
cpf_mise_path_prefix() {
    [[ "$_CPF_MISE_PATH_DONE" -eq 0 ]] || return 0
    _CPF_MISE_PATH_DONE=1
    cpf_mise_active || return 0
    local errfile out="" dir prefix=""
    errfile="$(mktemp "${TMPDIR:-/tmp}/cpf-mise.XXXXXX")" || return 0
    if ! out="$(_cpf_mise_run bin-paths 2>"$errfile")"; then
        _cpf_mise_check_trust "$errfile" || true
        rm -f "$errfile"
        return 0
    fi
    rm -f "$errfile"
    while IFS= read -r dir; do
        [[ "$dir" == /* && -d "$dir" ]] || continue
        [[ ":$prefix:" == *":$dir:"* ]] && continue
        prefix="${prefix:+$prefix:}$dir"
    done <<<"$out"
    if [[ -n "$prefix" ]]; then
        PATH="$prefix:$PATH"
        export PATH
    fi
    return 0
}

# Physical path of the mise config, as mise reports it in `source.path`.
_cpf_mise_config_physical() {
    local cfg
    cfg="$(cpf_mise_config)" || return 1
    printf '%s/%s\n' "$(cd -P "$(dirname "$cfg")" && pwd -P)" "$(basename "$cfg")"
}

# Tools the project's mise config declares that mise has not installed.
# Sets CPF_MISE_MISSING ("<tool> <version>" lines) and CPF_MISE_LIST_ERROR
# (set when the listing failed: installs unknown, never "none missing").
# Only entries from the project's own config count: mise also reads the
# root .tool-versions, whose shellcheck pin cpf installs itself.
cpf_mise_missing_installs() {
    CPF_MISE_MISSING=""
    CPF_MISE_LIST_ERROR=""
    cpf_mise_active || return 0
    local errfile out="" cfg rc=0
    cfg="$(_cpf_mise_config_physical)" || return 0
    errfile="$(mktemp "${TMPDIR:-/tmp}/cpf-mise.XXXXXX")" || return 0
    out="$(_cpf_mise_run ls --local --missing --json 2>"$errfile")" || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        if ! _cpf_mise_check_trust "$errfile"; then
            CPF_MISE_LIST_ERROR="mise ls --local --missing failed (rc=$rc): $(grep -v '^[[:space:]]*$' "$errfile" | head -n 1 | cut -c1-200 || true)"
        fi
        rm -f "$errfile"
        return 0
    fi
    rm -f "$errfile"
    [[ -n "$out" ]] || out='{}'
    if ! CPF_MISE_MISSING="$(jq -r --arg cfg "$cfg" '
        if type == "object" then
          to_entries[] | .key as $t | (.value // [])[]
          | select(.installed != true)
          | select((.source.path // $cfg) == $cfg)
          | "\($t) \(.version // .requested_version // "?")"
        else error("not an object") end' <<<"$out" 2>/dev/null)"; then
        CPF_MISE_MISSING=""
        CPF_MISE_LIST_ERROR="mise ls --local --missing --json gave output cpf cannot read"
    fi
    return 0
}

# For verify.sh: one FAIL line per declared tool that is not installed (a
# pin that is not honored, like a package.json pin without node_modules),
# one WARN line when the listing failed. Sets CPF_MISE_FAILED and
# CPF_MISE_WARNED (counts) and _CPF_OUT (the lines, for the gate record).
# No output and no mise call without an active mise; never fails.
cpf_mise_check_installs() {
    CPF_MISE_FAILED=0
    CPF_MISE_WARNED=0
    _CPF_OUT=""
    cpf_mise_active || return 0
    cpf_mise_missing_installs
    local name tool version line
    name="$(basename "$_CPF_MISE_CONFIG")"
    while read -r tool version; do
        [[ -n "$tool" ]] || continue
        line="  FAIL: $tool $version is pinned in $name but not installed; run: mise install"
        echo "$line" >&2
        _CPF_OUT+="$line"$'\n'
        CPF_MISE_FAILED=$((CPF_MISE_FAILED + 1))
    done <<<"$CPF_MISE_MISSING"
    if [[ -n "$CPF_MISE_LIST_ERROR" ]]; then
        line="  WARN: cannot tell which mise tools are installed: $CPF_MISE_LIST_ERROR"
        echo "$line" >&2
        _CPF_OUT+="$line"$'\n'
        CPF_MISE_WARNED=1
    fi
    return 0
}

# --- Pins declared in the mise config (file reads only) ------------------------

# Every tool key the mise config declares, as written (quotes removed), one
# per line: `[tools]` keys and `[tools.<key>]` tables.
cpf_mise_toml_tools() {
    local cfg
    cfg="$(cpf_mise_config)" || return 0
    awk -v sq="'" '
        function unq(k) {
            gsub(/^[ \t]+|[ \t]+$/, "", k)
            gsub("^[\"" sq "]|[\"" sq "]$", "", k)
            return k
        }
        /^[ \t]*\[/ {
            sect = $0
            sub(/^[ \t]*\[[ \t]*/, "", sect)
            sub(/[ \t]*\].*$/, "", sect)
            intools = (sect == "tools")
            inarr = 0
            if (sect ~ /^tools\./) {
                k = unq(substr(sect, 7))
                if (!(k in seen)) { seen[k] = 1; print k }
            }
            next
        }
        inarr { if ($0 ~ /\]/) inarr = 0; next }
        intools && /=/ {
            line = $0
            if (line ~ /^[ \t]*#/) next
            eq = index(line, "=")
            k = unq(substr(line, 1, eq - 1))
            val = substr(line, eq + 1)
            if (val ~ /^[ \t]*\[/ && val !~ /\]/) inarr = 1
            if (k != "" && !(k in seen)) { seen[k] = 1; print k }
        }
    ' "$cfg"
}

# A config key names <tool> by its last component: `shellcheck`,
# `"aqua:koalaman/shellcheck"`, `"npm:prettier"`.
#
# Raw version mise.toml asks for: `[tools]` `<tool> = "<v>"`, the first
# string of an array, or `version = "<v>"` of an inline table or a
# `[tools.<tool>]` table. Empty when the config does not declare it.
cpf_mise_toml_version() {
    local tool="$1" cfg
    cfg="$(cpf_mise_config)" || return 0
    awk -v t="$tool" -v sq="'" '
        function keyname(k) {
            gsub(/^[ \t]+|[ \t]+$/, "", k)
            gsub("^[\"" sq "]|[\"" sq "]$", "", k)
            sub(/.*:/, "", k)
            sub(/.*\//, "", k)
            return k
        }
        function firststr(s,   d, dl, q, ql) {
            d = match(s, /"[^"]*"/); dl = RLENGTH
            q = match(s, sq "[^" sq "]*" sq); ql = RLENGTH
            if (d > 0 && (q == 0 || d < q)) return substr(s, d + 1, dl - 2)
            if (q > 0) return substr(s, q + 1, ql - 2)
            return ""
        }
        function versionof(s,   i) {
            i = index(s, "version")
            if (i == 0) return ""
            s = substr(s, i + 7)
            sub(/^[ \t]*=/, "", s)
            return firststr(s)
        }
        /^[ \t]*\[/ {
            sect = $0
            sub(/^[ \t]*\[[ \t]*/, "", sect)
            sub(/[ \t]*\].*$/, "", sect)
            intools = (sect == "tools")
            intable = 0
            if (sect ~ /^tools\./) {
                k = substr(sect, 7)
                intable = (keyname(k) == t)
            }
            inarr = 0
            next
        }
        inarr {
            v = firststr($0)
            if (v != "") { print v; exit }
            if ($0 ~ /\]/) inarr = 0
            next
        }
        intable && /^[ \t]*version[ \t]*=/ {
            print versionof($0); exit
        }
        intools && /=/ {
            line = $0
            sub(/[ \t]+#.*$/, "", line)
            eq = index(line, "=")
            if (keyname(substr(line, 1, eq - 1)) != t) next
            val = substr(line, eq + 1)
            sub(/^[ \t]+/, "", val)
            if (val ~ /^\{/) { print versionof(val); exit }
            if (val ~ /^\[/) {
                v = firststr(val)
                if (v != "") { print v; exit }
                inarr = 1
                next
            }
            print firststr(val); exit
        }
    ' "$cfg"
}

# Version mise.lock locks for <tool> (`[tools.<key>]` or `[[tools.<key>]]`
# with `version = "<v>"`, the first entry wins). Empty when not locked.
cpf_mise_lock_version() {
    local tool="$1" lock
    lock="$(cpf_mise_lock_file)"
    [[ -n "$lock" ]] || return 0
    awk -v t="$tool" -v sq="'" '
        function keyname(k) {
            gsub(/^[ \t]+|[ \t]+$/, "", k)
            gsub("^[\"" sq "]|[\"" sq "]$", "", k)
            sub(/.*:/, "", k)
            sub(/.*\//, "", k)
            return k
        }
        /^[ \t]*\[/ {
            sect = $0
            sub(/^[ \t]*\[+[ \t]*/, "", sect)
            sub(/[ \t]*\]+.*$/, "", sect)
            hit = 0
            if (sect ~ /^tools\./) {
                k = substr(sect, 7)
                if (k ~ /^"/) {
                    k = substr(k, 2)
                    k = substr(k, 1, index(k, "\"") - 1)
                    rest = substr(sect, 7 + length(k) + 2)
                } else {
                    rest = k
                    sub(/^[^.]*/, "", rest)
                    sub(/\..*$/, "", k)
                }
                hit = (keyname(k) == t && rest == "")
            }
            next
        }
        hit && /^[ \t]*version[ \t]*=/ {
            v = $0
            sub(/^[^=]*=[ \t]*/, "", v)
            gsub("[\"" sq "]", "", v)
            sub(/[ \t]+#.*$/, "", v)
            gsub(/[ \t]/, "", v)
            print v
            exit
        }
    ' "$lock"
}

# Return 0 if <v> is one exact version (X.Y.Z). "latest", "22", "3.x",
# and ranges are not pins.
cpf_mise_exact() {
    [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

# The version mise pins <tool> to: mise.lock's locked version when it
# locks one, else mise.toml's when it is exact. Sets CPF_MISE_PIN (empty
# when there is no pin), CPF_MISE_PIN_SOURCE (mise.lock / mise.toml),
# CPF_MISE_DECLARED (mise.toml's raw value), and CPF_MISE_LOCKED.
cpf_mise_pin() {
    local tool="$1" cfg_name lock_name
    CPF_MISE_PIN=""
    CPF_MISE_PIN_SOURCE=""
    CPF_MISE_DECLARED="$(cpf_mise_toml_version "$tool")"
    CPF_MISE_LOCKED=""
    [[ -n "$CPF_MISE_DECLARED" ]] || return 1
    CPF_MISE_LOCKED="$(cpf_mise_lock_version "$tool")"
    cfg_name="$(basename "$(cpf_mise_config)")"
    lock_name="$(basename "$(cpf_mise_lock_file)")"
    if cpf_mise_exact "$CPF_MISE_LOCKED"; then
        CPF_MISE_PIN="$CPF_MISE_LOCKED"
        CPF_MISE_PIN_SOURCE="$lock_name"
    elif cpf_mise_exact "$CPF_MISE_DECLARED"; then
        CPF_MISE_PIN="$CPF_MISE_DECLARED"
        CPF_MISE_PIN_SOURCE="$cfg_name"
    fi
    return 0
}
