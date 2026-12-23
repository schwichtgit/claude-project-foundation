#!/bin/bash
# shellcheck shell=bash
# pins.sh -- pin compliance for the linters the cpf checks runtime runs.
#
#   pins.sh report [--json]   how each tool is pinned, and what is not;
#                             always exits 0
#   pins.sh check             the same report; exits 1 on any broken pin,
#                             and on unpinned findings when .cpf/policy.json
#                             sets "pins": {"severity": "error"}. The
#                             default, "warn", reports those and exits 0.
#
# Findings have a kind:
#   broken    the project declares a pin that is not honored: the pinned
#             version cannot be installed or does not run, the lockfile and
#             package.json disagree, a locked package is not installed, or
#             two pins disagree. The project chose a pin, so this always
#             fails check (verify.sh fails on it at the ci boundary too).
#   unpinned  no pin is declared, or the declaration is not a pin (a range,
#             the npm shellcheck downloader), or the project's CI installs
#             a linter around the pins. Governed by pins.severity.
#
# cpf does not pin tools for a project. It reports what is and is not
# pinned, and how to pin it; each project chooses its pins. verify.sh
# resolves tools by location only, to stay cheap on every hook run. This
# script runs the tools and reads the lockfiles, so it runs once per CI
# pipeline, from doctor, and at the end of an upgrade.
#
# Tools: shellcheck (verify.sh checks **/*.sh by default), and prettier and
# markdownlint-cli2 when the policy has a section for them.
#
# Pins:
#   ShellCheck         `shellcheck X.Y.Z` in .tool-versions with a checksum
#                      (lib/cpf-shellcheck.sh), or shellcheck-py in uv.lock
#                      (its wheel bundles the binary)
#   prettier,          an exact version in package.json (dev)dependencies,
#   markdownlint-cli2  the same version in package-lock.json, installed in
#                      node_modules, all under the node root (policy
#                      "node": {"root": "<dir>"}, default the project root)
#   any of them        an exact version in mise.toml [tools] (`shellcheck`,
#   (optional mise)    `"aqua:koalaman/shellcheck"`, `"npm:prettier"`), or the
#                      version mise.lock locks, run through `mise which`
# Not pins: the npm `shellcheck` package (it downloads the latest release
# at install time), version ranges, mise "latest" or "22", $PATH,
# apt/brew/npm -g installs. Two pin sources that disagree are broken.
#
# mise is optional (lib/cpf-mise.sh): without a mise config nothing here
# calls mise. With a config but no mise on PATH, or a config mise does not
# trust, the tools mise would pin are reported as unpinned. With mise,
# every tool the config declares is reported (linters and the toolchain:
# go, node, rust, task, python, ...) with its pin and the version mise
# resolves (`mise ls --local --json`); a declared tool that is not
# installed, or that resolves to another version, is a broken pin.
#
# The project's CI files are scanned for linter installs that bypass the
# pins. Lines marked `cpf: unpinned fallback` (cpf's own CI templates,
# which fall back only when a project has no pins) are skipped.
#
# Requires bash, jq, and awk. Never writes to the project.

set -euo pipefail

MODE="${1:-}"
JSON=0
case "$MODE" in
    report | check) ;;
    *)
        echo "usage: pins.sh report [--json] | pins.sh check" >&2
        exit 2
        ;;
esac
[[ "${2:-}" == "--json" ]] && JSON=1

if ! command -v jq >/dev/null 2>&1; then
    echo "pins.sh: jq not found" >&2
    exit 2
fi

PROJECT_ROOT="${CLAUDE_PROJECT_DIR:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
export CPF_PROJECT_ROOT="$PROJECT_ROOT"
CPF_RUNTIME_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=lib/cpf-tools.sh
# shellcheck disable=SC1091
source "$CPF_RUNTIME_DIR/lib/cpf-tools.sh"
POLICY_FILE="${CPF_POLICY_FILE:-$PROJECT_ROOT/.cpf/policy.json}"

SEVERITY="warn"
if [[ -f "$POLICY_FILE" ]]; then
    SEVERITY="$(jq -r '.pins.severity // "warn"' "$POLICY_FILE" 2>/dev/null || echo warn)"
fi
[[ "$SEVERITY" == error ]] || SEVERITY=warn

# Rows use the ASCII unit separator: read with a whitespace IFS would
# merge empty fields.
SEP=$'\x1f'
# tool SEP status SEP source SEP pinned SEP running
TOOLS=""
# kind SEP subject SEP message SEP fix
FINDINGS=""

add_tool() {
    TOOLS+="$1$SEP$2$SEP$3$SEP$4$SEP$5"$'\n'
}

add_finding() { # <kind> <subject> <message> <fix>
    FINDINGS+="$1$SEP$2$SEP$3$SEP$4"$'\n'
}

# First X.Y.Z in a command's --version output.
run_version() {
    "$@" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true
}

policy_has() {
    [[ -f "$POLICY_FILE" ]] \
        && jq -e --arg t "$1" '.hooks | has($t)' "$POLICY_FILE" >/dev/null 2>&1
}

# Sets the run's mise state and prints its one warning, in this shell.
cpf_mise_active || true
MISE_CONFIG_NAME=""
MISE_CONFIG_PATH=""
if MISE_CONFIG_PATH="$(cpf_mise_config)"; then
    MISE_CONFIG_NAME="${MISE_CONFIG_PATH#"$PROJECT_ROOT"/}"
fi
# tool SEP version, for mise pins that are not installed.
MISE_PENDING=""

# Why the mise pins are not in use, for unpinned findings: empty when
# mise is active. Reads the state (call it directly, not in $(...)).
mise_unused_reason() {
    case "$_CPF_MISE_STATE" in
        missing) MISE_WHY="mise is not installed" ; MISE_FIX="install mise (https://mise.jdx.dev) and run mise install" ;;
        untrusted) MISE_WHY="mise does not trust $MISE_CONFIG_NAME" ; MISE_FIX="mise trust $MISE_CONFIG_PATH" ;;
        *) MISE_WHY="" ; MISE_FIX="" ;;
    esac
}

# mise.toml and mise.lock must agree on <tool>. Args: tool declared locked.
check_mise_lock() {
    local tool="$1" declared="$2" locked="$3" lock_name
    [[ -n "$declared" && -n "$locked" ]] || return 0
    lock_name="$(basename "$(cpf_mise_lock_file)")"
    if [[ "$declared" == latest || "$locked" == "$declared" || "$locked" == "$declared".* ]]; then
        return 0
    fi
    add_finding broken "$tool" "$MISE_CONFIG_NAME asks for $declared but $lock_name locks $locked" \
        "run mise install (it updates $lock_name), or set the same version in both"
}

# The mise pin of <tool> agrees with another pin source. Args: tool
# other-version other-label mise-pin mise-source.
check_mise_agrees() {
    local tool="$1" other="$2" label="$3" pin="$4" src="$5"
    [[ -n "$other" && -n "$pin" && "$other" != "$pin" ]] || return 0
    add_finding broken "$tool" "$label pins $other but $src pins $pin" \
        "keep one pin, or make both name the same version"
}

NODE_ROOT="$(cpf_node_root)"
NODE_DIR="$PROJECT_ROOT/$NODE_ROOT"
# Display prefix for files under the node root ("" for the project root).
NODE_PREFIX="${NODE_ROOT#.}"
NODE_PREFIX="${NODE_PREFIX:+${NODE_PREFIX#/}/}"

# --- shellcheck ---------------------------------------------------------------

check_shellcheck() {
    local tv="" py="" pyv="" wrap expected running
    if [[ -f "$PROJECT_ROOT/.tool-versions" ]]; then
        tv="$(awk '$1 == "shellcheck" { print $2; exit }' "$PROJECT_ROOT/.tool-versions")"
    fi
    py="$(cpf_uv_lock_version shellcheck-py)"
    # The shellcheck-py version 0.11.0.1 ships ShellCheck 0.11.0.
    [[ -n "$py" ]] && pyv="$(awk -F. '{ print $1 "." $2 "." $3 }' <<<"$py")"

    wrap="$(cpf_node_declared shellcheck)"
    if [[ -n "$wrap" ]]; then
        add_finding unpinned shellcheck \
            "${NODE_PREFIX}package.json depends on the npm shellcheck package ($wrap), which downloads the latest shellcheck release at install time; it pins nothing" \
            "remove it and pin shellcheck in .tool-versions or with shellcheck-py"
    fi
    if [[ -n "$tv" && -n "$pyv" && "$tv" != "$pyv" ]]; then
        add_finding broken shellcheck \
            ".tool-versions pins $tv but uv.lock has shellcheck-py $py" \
            "keep one pin, or make both name the same shellcheck version"
    fi
    local m_decl="" m_pin="" m_src=""
    if cpf_mise_pin shellcheck; then
        m_decl="$CPF_MISE_DECLARED"
        m_pin="$CPF_MISE_PIN"
        m_src="$CPF_MISE_PIN_SOURCE"
        check_mise_lock shellcheck "$m_decl" "$CPF_MISE_LOCKED"
        check_mise_agrees shellcheck "$tv" .tool-versions "$m_pin" "$m_src"
        check_mise_agrees shellcheck "$pyv" "uv.lock (shellcheck-py $py)" "$m_pin" "$m_src"
    fi

    if ! cpf_shellcheck_tool; then
        CPF_TOOL_SOURCE=none
    fi
    if [[ "$CPF_TOOL_SOURCE" == mise && "$CPF_TOOL_PINNED" -ne 1 ]]; then
        running="$(run_version "${CPF_TOOL_CMD[@]}")"
        add_tool shellcheck unpinned mise "" "${running:-unknown}"
        add_finding unpinned shellcheck "$MISE_CONFIG_NAME asks for \"$m_decl\", not one version" \
            "set shellcheck = \"<X.Y.Z>\" in $MISE_CONFIG_NAME [tools] and run mise install"
        return 0
    fi
    if [[ "$CPF_TOOL_PINNED" -eq 1 ]]; then
        running="$(run_version "${CPF_TOOL_CMD[@]}")"
        if [[ "$CPF_TOOL_SOURCE" == mise ]]; then
            expected="$m_pin"
            CPF_TOOL_SOURCE="mise ($m_src)"
        elif [[ "$CPF_TOOL_SOURCE" == .tool-versions ]]; then
            expected="$tv"
        else
            expected="$pyv"
        fi
        if [[ "$running" == "$expected" ]]; then
            add_tool shellcheck pinned "$CPF_TOOL_SOURCE" "$expected" "$running"
        else
            add_tool shellcheck broken "$CPF_TOOL_SOURCE" "$expected" "${running:-unknown}"
            add_finding broken shellcheck "pinned $expected ($CPF_TOOL_SOURCE) but ${running:-an unknown version} runs" \
                "reinstall the pinned version (mise install, uv sync, or clear the cpf-dev-tools cache)"
        fi
        return 0
    fi

    running=""
    [[ "$CPF_TOOL_SOURCE" == PATH ]] && running="$(run_version shellcheck)"
    if [[ -n "$CPF_TOOL_PIN_ERROR" ]]; then
        if [[ "$CPF_TOOL_PIN_ERROR" == *"mise has no install"* ]]; then
            add_tool shellcheck broken "mise ($m_src)" "$m_pin" "${running:-none}"
            add_finding broken shellcheck "$CPF_TOOL_PIN_ERROR" "mise install"
            return 0
        fi
        add_tool shellcheck broken "$CPF_TOOL_SOURCE" "${tv:-$pyv}" "${running:-none}"
        if [[ -n "$tv" ]]; then
            add_finding broken shellcheck "$CPF_TOOL_PIN_ERROR" \
                "make the pinned version installable: add its release checksums to .cpf/shellcheck-checksums (<version> <os>.<arch> <sha256>), or check that the release download works from here"
        else
            add_finding broken shellcheck "$CPF_TOOL_PIN_ERROR" \
                "create the environment (uv sync) or set up uv in this job"
        fi
        return 0
    fi
    add_tool shellcheck unpinned "$CPF_TOOL_SOURCE" "" "${running:-none}"
    mise_unused_reason
    if [[ -n "$m_decl" && -n "$MISE_WHY" ]]; then
        add_finding unpinned shellcheck "$MISE_CONFIG_NAME declares shellcheck $m_decl but $MISE_WHY; runs from $CPF_TOOL_SOURCE" \
            "$MISE_FIX"
        return 0
    fi
    add_finding unpinned shellcheck "not pinned; runs from $CPF_TOOL_SOURCE" \
        "add \"shellcheck 0.11.0\" to .tool-versions (installed from the upstream release, checksum-verified), or add shellcheck-py==0.11.0.1 to the project's uv dependencies"
}

# --- node linters -------------------------------------------------------------

check_node() {
    local pkg="$1" declared locked="" installed="" running
    local pj="${NODE_PREFIX}package.json" pl="${NODE_PREFIX}package-lock.json"
    declared="$(cpf_node_declared "$pkg")"
    if [[ -f "$NODE_DIR/package-lock.json" ]]; then
        locked="$(jq -r --arg p "node_modules/$pkg" '.packages[$p].version // empty' \
            "$NODE_DIR/package-lock.json" 2>/dev/null || true)"
    fi
    if [[ -f "$NODE_DIR/node_modules/$pkg/package.json" ]]; then
        installed="$(jq -r '.version // empty' "$NODE_DIR/node_modules/$pkg/package.json" 2>/dev/null || true)"
    fi
    local fix_add="add \"$pkg\": \"<X.Y.Z>\" (exact) to devDependencies in $pj, run npm install, commit $pl; for a monorepo whose tooling lives in a subdirectory, set \"node\": {\"root\": \"<dir>\"} in .cpf/policy.json"

    local m_decl="" m_pin="" m_src=""
    if cpf_mise_pin "$pkg"; then
        m_decl="$CPF_MISE_DECLARED"
        m_pin="$CPF_MISE_PIN"
        m_src="$CPF_MISE_PIN_SOURCE"
        check_mise_lock "$pkg" "$m_decl" "$CPF_MISE_LOCKED"
        if [[ "$declared" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            check_mise_agrees "$pkg" "$declared" "$pj" "$m_pin" "$m_src"
        fi
    fi

    if [[ -z "$declared" ]]; then
        running=""
        cpf_node_tool "$pkg" && running="$(run_version "${CPF_TOOL_CMD[@]}")"
        if [[ "$CPF_TOOL_SOURCE" == mise ]]; then
            if [[ "$CPF_TOOL_PINNED" -ne 1 ]]; then
                add_tool "$pkg" unpinned mise "" "${running:-unknown}"
                add_finding unpinned "$pkg" "$MISE_CONFIG_NAME asks for \"${m_decl:-?}\", not one version" \
                    "set an exact version for $pkg in $MISE_CONFIG_NAME [tools] and run mise install, or $fix_add"
            elif [[ "$running" == "$m_pin" ]]; then
                add_tool "$pkg" pinned "mise ($m_src)" "$m_pin" "$running"
            else
                add_tool "$pkg" broken "mise ($m_src)" "$m_pin" "${running:-unknown}"
                add_finding broken "$pkg" "pinned $m_pin (mise, $m_src) but ${running:-an unknown version} runs" "mise install"
            fi
            return 0
        fi
        if [[ "$CPF_TOOL_PIN_ERROR" == *"mise has no install"* ]]; then
            add_tool "$pkg" broken "mise ($m_src)" "$m_pin" "${installed:-${running:-none}}"
            add_finding broken "$pkg" "$CPF_TOOL_PIN_ERROR" "mise install"
            return 0
        fi
        add_tool "$pkg" unpinned "${CPF_TOOL_SOURCE:-none}" "" "${installed:-${running:-none}}"
        mise_unused_reason
        if [[ -n "$m_decl" && -n "$MISE_WHY" ]]; then
            add_finding unpinned "$pkg" "$MISE_CONFIG_NAME declares $pkg $m_decl but $MISE_WHY; runs from ${CPF_TOOL_SOURCE:-nowhere}" \
                "$MISE_FIX"
        else
            add_finding unpinned "$pkg" "not declared in $pj" "$fix_add"
        fi
        return 0
    fi
    if [[ ! "$declared" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        add_tool "$pkg" unpinned "$pj" "$declared" "${installed:-none}"
        add_finding unpinned "$pkg" "$pj allows a range (\"$declared\"), not one version" "$fix_add"
        return 0
    fi
    if [[ -z "$locked" ]]; then
        add_tool "$pkg" broken "$pj" "$declared" "${installed:-none}"
        add_finding broken "$pkg" "$pj pins $declared but $pl does not lock it" \
            "run npm install and commit $pl"
        return 0
    fi
    if [[ "$locked" != "$declared" ]]; then
        add_tool "$pkg" broken "$pl" "$declared" "${installed:-none}"
        add_finding broken "$pkg" "$pj pins $declared, $pl has $locked" "run npm install"
        return 0
    fi
    if [[ "$installed" == "$declared" ]]; then
        add_tool "$pkg" pinned "$pl" "$declared" "$installed"
    elif [[ -z "$installed" ]]; then
        add_tool "$pkg" broken "$pl" "$declared" none
        add_finding broken "$pkg" "pinned $declared but not installed" "npm ci --prefix $NODE_ROOT"
    else
        add_tool "$pkg" broken "$pl" "$declared" "$installed"
        add_finding broken "$pkg" "pinned $declared but $installed is installed" "npm ci --prefix $NODE_ROOT"
    fi
}

# --- CI files -----------------------------------------------------------------

scan_ci() {
    local files=() f
    for f in "$PROJECT_ROOT"/.gitlab-ci.yml "$PROJECT_ROOT"/.gitlab-ci/*.yml \
        "$PROJECT_ROOT"/.github/workflows/*.yml "$PROJECT_ROOT"/.github/workflows/*.yaml \
        "$PROJECT_ROOT"/ci/gitlab/*.yml "$PROJECT_ROOT"/Jenkinsfile; do
        [[ -f "$f" ]] && files+=("$f")
    done
    [[ "${#files[@]}" -gt 0 ]] || return 0
    local rel line_no text why
    while IFS=$'\t' read -r f line_no text; do
        rel="${f#"$PROJECT_ROOT"/}"
        why=""
        if grep -qE '(apt-get|apt|apk|yum|dnf|brew|choco|snap|zypper)[[:space:]].*(install|add)' <<<"$text"; then
            why="installs a linter with a system package manager"
        elif grep -qE '(-g|--global)([[:space:]]|$)' <<<"$text"; then
            why="installs a linter globally"
        elif grep -qE '(prettier|markdownlint-cli2|shellcheck)@' <<<"$text" \
            && grep -vqE '@[0-9]+\.[0-9]+\.[0-9]+$' \
                <<<"$(grep -oE '(prettier|markdownlint-cli2|shellcheck)@[^[:space:]]*' <<<"$text")"; then
            why="installs a linter by version range"
        elif grep -qE 'shellcheck-py([[:space:]]|$|[<>~!])' <<<"$text"; then
            why="installs shellcheck-py without an exact version"
        elif grep -qE 'koalaman/shellcheck[^[:space:]]*(:latest|:stable)|koalaman/shellcheck(-alpine)?([[:space:]]|$)' <<<"$text"; then
            why="uses a shellcheck image without a version tag"
        fi
        if [[ -n "$why" ]]; then
            add_finding unpinned "$rel:$line_no" "$why: $(sed -E 's/^[[:space:]]+//' <<<"$text" | cut -c1-120)" \
                "remove it: the cpf runtime runs the pinned tools"
        fi
    done < <(awk '
        /cpf: unpinned fallback/ { next }
        /^[[:space:]]*(#|\/\/)/ { next }
        /shellcheck|prettier|markdownlint/ { printf "%s\t%d\t%s\n", FILENAME, FNR, $0 }
    ' "${files[@]}")
}

# --- report -------------------------------------------------------------------

# --- mise toolchain --------------------------------------------------------------

# Every tool the mise config declares beyond the linters above (go, node,
# rust, task, python, uv, shfmt, ...): verify.sh puts the mise copies first
# on PATH at every boundary, so each is reported with its pin and the
# version mise resolves (`mise ls --local --json`; no install). A declared
# tool that is not installed, or that resolves to another version than its
# pin, is broken. A listing that fails is reported, never read as "nothing
# missing". Without mise (or untrusted) the tools are unpinned.
check_mise_toolchain() {
    [[ -n "$MISE_CONFIG_PATH" ]] || return 0
    local keys out="" rc=0 errf line listed=0 rows="" cfg_p
    keys="$(cpf_mise_toml_tools)"
    if cpf_mise_active; then
        errf="$(mktemp)"
        out="$(_cpf_mise_run ls --local --json 2>"$errf")" || rc=$?
        if [[ "$rc" -ne 0 ]]; then
            if ! _cpf_mise_check_trust "$errf"; then
                line="$(grep -v '^[[:space:]]*$' "$errf" | head -n 1 | cut -c1-200 || true)"
                add_finding broken mise "mise ls --local failed (rc=$rc): ${line:-no output}; installs unknown" \
                    "run mise ls --local in the project root to see why"
            fi
        else
            [[ -n "$out" ]] || out='{}'
            # Only the project's mise config: mise also reads the root
            # .tool-versions, whose shellcheck pin cpf installs itself.
            cfg_p="$(_cpf_mise_config_physical)"
            if rows="$(jq -r --arg sep "$SEP" --arg cfg "$cfg_p" '
                if type == "object" then
                  to_entries[] | .key as $t | (.value // [])[]
                  | select((.source.path // $cfg) == $cfg)
                  | "\($t)\($sep)\(.version // .requested_version // "?")\($sep)\(.installed == true)"
                else error("not an object") end' <<<"$out" 2>/dev/null)"; then
                listed=1
            else
                rows=""
                add_finding broken mise "mise ls --local --json gave output cpf cannot read; installs unknown" \
                    "run mise ls --local in the project root to see why"
            fi
        fi
        rm -f "$errf"
    fi
    local tool version inst short
    MISE_PENDING=""
    while IFS="$SEP" read -r tool version inst; do
        [[ -n "$tool" && "$inst" != true ]] || continue
        MISE_PENDING+="$tool$SEP$version"$'\n'
    done <<<"$rows"

    mise_unused_reason
    local key decl pin src found
    while IFS= read -r key; do
        [[ -n "$key" ]] || continue
        short="${key##*:}"
        short="${short##*/}"
        # The linters have their own rows above.
        case "$short" in
            shellcheck) continue ;;
            prettier) policy_has prettier && continue ;;
            markdownlint-cli2) policy_has markdownlint && continue ;;
        esac
        decl="" pin="" src=""
        if cpf_mise_pin "$short"; then
            decl="$CPF_MISE_DECLARED"
            pin="$CPF_MISE_PIN"
            src="$CPF_MISE_PIN_SOURCE"
            check_mise_lock "$key" "$decl" "$CPF_MISE_LOCKED"
        fi
        if [[ -n "$MISE_WHY" ]]; then
            add_tool "$key" unpinned PATH "$pin" unknown
            add_finding unpinned "$key" "$MISE_CONFIG_NAME declares $key $decl but $MISE_WHY; runs from PATH" "$MISE_FIX"
            continue
        fi
        [[ "$listed" -eq 1 ]] || {
            add_tool "$key" broken "mise (${src:-$MISE_CONFIG_NAME})" "$pin" unknown
            continue
        }
        found=0
        while IFS="$SEP" read -r tool version inst; do
            [[ -n "$tool" ]] || continue
            tool="${tool##*:}"
            [[ "${tool##*/}" == "$short" ]] || continue
            found=1
            break
        done <<<"$rows"
        if [[ "$found" -eq 0 ]]; then
            add_tool "$key" broken "mise (${src:-$MISE_CONFIG_NAME})" "$pin" none
            add_finding broken "mise:$key" "$MISE_CONFIG_NAME declares $key but mise ls --local does not list it" \
                "run mise ls --local in the project root to see why"
        elif [[ "$inst" != true ]]; then
            add_tool "$key" broken "mise (${src:-$MISE_CONFIG_NAME})" "${pin:-$decl}" none
            add_finding broken "mise:$key" "$MISE_CONFIG_NAME pins $key $version but it is not installed" "mise install"
        elif [[ -z "$pin" ]]; then
            add_tool "$key" unpinned mise "" "$version"
            add_finding unpinned "$key" "$MISE_CONFIG_NAME asks for \"$decl\", not one version" \
                "set an exact version for $key in $MISE_CONFIG_NAME [tools] (or commit mise.lock) and run mise install"
        elif [[ "$version" != "$pin" ]]; then
            add_tool "$key" broken "mise ($src)" "$pin" "$version"
            add_finding broken "$key" "pinned $pin ($src) but mise resolves $version" "mise install"
        else
            add_tool "$key" pinned "mise ($src)" "$pin" "$version"
        fi
    done <<<"$keys"

    # Linters the mise config pins that are not installed, unless their
    # own check above already said so.
    while IFS="$SEP" read -r tool version; do
        [[ -n "$tool" ]] || continue
        short="${tool##*:}"
        short="${short##*/}"
        case "$short" in
            shellcheck) ;;
            prettier) policy_has prettier || continue ;;
            markdownlint-cli2) policy_has markdownlint || continue ;;
            *) continue ;;
        esac
        if grep -qF "${SEP}${short}${SEP}" <<<"$(grep -F 'mise has no install' <<<"$FINDINGS" || true)"; then
            continue
        fi
        add_finding broken "mise:$tool" "$MISE_CONFIG_NAME pins $tool $version but it is not installed" "mise install"
    done <<<"$MISE_PENDING"
}

check_shellcheck
policy_has prettier && check_node prettier
policy_has markdownlint && check_node markdownlint-cli2
check_mise_toolchain
scan_ci
MISE_STATUS="$_CPF_MISE_STATE"

COUNT=0
BROKEN=0
if [[ -n "$FINDINGS" ]]; then
    COUNT="$(printf '%s' "$FINDINGS" | grep -c .)"
    BROKEN="$(printf '%s' "$FINDINGS" | grep -c "^broken$SEP" || true)"
fi

if [[ "$JSON" -eq 1 ]]; then
    jq -n --arg sev "$SEVERITY" --arg sep "$SEP" --arg root "$NODE_ROOT" \
        --arg tools "$TOOLS" --arg findings "$FINDINGS" \
        --arg mcfg "$MISE_CONFIG_NAME" --arg mstatus "$MISE_STATUS" --arg mpending "$MISE_PENDING" '
        def rows($s): $s | split("\n") | map(select(length > 0) | split($sep));
        {
          severity: $sev,
          node_root: $root,
          tools: [rows($tools)[] | {tool: .[0], status: .[1], source: .[2], pinned: .[3], running: .[4]}],
          findings: [rows($findings)[] | {kind: .[0], subject: .[1], message: .[2], fix: .[3]}],
          mise: {
            config: (if $mcfg == "" then null else $mcfg end),
            status: $mstatus,
            pending: [rows($mpending)[] | {tool: .[0], version: .[1]}]
          }
        }'
else
    echo "Pins (pins.severity: $SEVERITY; node root: $NODE_ROOT)"
    case "$MISE_STATUS" in
        on) echo "  mise: $MISE_CONFIG_NAME" ;;
        missing) echo "  mise: $MISE_CONFIG_NAME present, mise not installed" ;;
        untrusted) echo "  mise: $MISE_CONFIG_NAME not trusted (mise trust $MISE_CONFIG_PATH)" ;;
    esac
    while IFS="$SEP" read -r tool status source pinned running; do
        [[ -n "$tool" ]] || continue
        printf '  %-18s %-9s %-26s pinned %-8s running %s\n' "$tool" "$status" \
            "$source" "${pinned:--}" "$running"
    done <<<"$TOOLS"
    if [[ "$COUNT" -gt 0 ]]; then
        echo ""
        echo "Findings ($COUNT; $BROKEN broken):"
        while IFS="$SEP" read -r kind subject message fix; do
            [[ -n "$subject" ]] || continue
            echo "  - [$kind] $subject: $message"
            echo "    fix: $fix"
        done <<<"$FINDINGS"
    fi
fi

if [[ "$MODE" == check && "$COUNT" -gt 0 ]]; then
    if [[ "$BROKEN" -gt 0 ]]; then
        echo "" >&2
        echo "pins: $BROKEN broken pin(s): a declared pin is not honored" >&2
        exit 1
    fi
    if [[ "$SEVERITY" == error ]]; then
        echo "" >&2
        echo "pins: $COUNT unpinned finding(s); pins.severity is error" >&2
        exit 1
    fi
    [[ "$JSON" -eq 1 ]] || echo "" >&2
    echo "WARN: $COUNT unpinned finding(s); set \"pins\": {\"severity\": \"error\"} in .cpf/policy.json to enforce" >&2
fi
exit 0
