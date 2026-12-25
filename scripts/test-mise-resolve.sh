#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# Optional mise support in the cpf checks runtime (.cpf/runtime/lib/
# cpf-mise.sh, its callers in cpf-tools.sh, verify.sh, and pins.sh).
# mise stays optional: without a mise config mise is never called; with a
# config but no mise there is one warning and today's resolution. A POSIX
# sh fake mise stands in for the real one (CI has none): it logs
# "<cwd>|<args>|<MISE_IGNORED_CONFIG_PATHS>|<MISE_CEILING_PATHS>" and
# answers from a fixture directory. Its messages, exit codes and JSON are
# copied from mise 2026.12.15; when a real mise is installed, the last
# section runs the main cases against it in throwaway directories.

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SHELLCHECK="$REPO_ROOT/scripts/shellcheck.sh"
RUNTIME_SRC="$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/runtime"

PASSED=0
FAILED=0
pass() {
    echo "PASS: $1"
    PASSED=$((PASSED + 1))
}
fail() {
    echo "FAIL: $1"
    FAILED=$((FAILED + 1))
}

WORK=""
trap '[[ -n "$WORK" && -d "$WORK" ]] && rm -rf "$WORK"' EXIT
WORK="$(cd -P "$(mktemp -d)" && pwd -P)"

# --- 0. The new runtime file is shellcheck-clean.
if PATH="/usr/bin:/bin:$PATH" "$SHELLCHECK" -x "$RUNTIME_SRC/lib/cpf-mise.sh" \
    "$RUNTIME_SRC/lib/cpf-tools.sh" "$RUNTIME_SRC/pins.sh" >/dev/null 2>&1; then
    pass "cpf-mise.sh, cpf-tools.sh, pins.sh pass shellcheck"
else
    fail "shellcheck findings in the mise code"
fi

# For the last section, before PATH is replaced.
REAL_MISE="$(_cpf_test_real_bin mise || true)"

# A PATH with only what the runtime needs: no real mise, shellcheck,
# node, curl, or task.
BIN="$WORK/bin"
mkdir -p "$BIN"
for t in bash sh jq git awk sed grep cut head tail mktemp rm cat dirname basename \
    find sort tr wc env uname xargs printf ls mkdir cp mv chmod readlink date tee; do
    p="$(_cpf_test_real_bin "$t" 2>/dev/null || command -v "$t" 2>/dev/null)" \
        && [[ "$p" == /* ]] && ln -sf "$p" "$BIN/$t"
done
FAKEHOME="$WORK/home"
mkdir -p "$FAKEHOME"
export HOME="$FAKEHOME"
unset XDG_CONFIG_HOME CLAUDE_PROJECT_DIR GITHUB_ACTIONS GITLAB_CI
export CPF_TOOLS_CACHE="$WORK/cache"
export PATH="$BIN"

# Logs every run, so "never ran" is checkable.
logging_tool() { # <path> <log> <version line>
    mkdir -p "$(dirname "$1")"
    cat >"$1" <<SH
#!/bin/sh
printf '%s\n' "\$PATH" >>"$2"
case "\$1" in --version) echo "$3" ;; esac
case " \$* " in *" --stdin-filepath "*) cat >/dev/null ;; esac
exit 0
SH
    chmod +x "$1"
}
# A PATH shellcheck (0.9.0) and a curl that only logs: a download attempt
# shows in curl.log.
logging_tool "$BIN/shellcheck" "$WORK/path-shellcheck.log" "version: 0.9.0"
cat >"$BIN/curl" <<SH
#!/bin/sh
echo "\$*" >>"$WORK/curl.log"
exit 1
SH
chmod +x "$BIN/curl"

# The fake mise, installed in its own directory (added to PATH per test).
MISEBIN="$WORK/misebin"
mkdir -p "$MISEBIN"
cat >"$MISEBIN/mise" <<'SH'
#!/bin/sh
printf '%s|%s|%s|%s\n' "$(pwd -P)" "$*" "${MISE_IGNORED_CONFIG_PATHS:-}" "${MISE_CEILING_PATHS:-}" >>"$FAKE_MISE_LOG"
fix="$FAKE_MISE_DIR"
version() { echo "mise ERROR Version: 2026.12.15 linux-x64 (2026-12-21)" >&2; }
# untrusted: the config mise names (default ./mise.toml).
if [ -f "$fix/untrusted" ]; then
    cfg="$(cat "$fix/untrusted")"
    [ -n "$cfg" ] || cfg="$(pwd -P)/mise.toml"
    echo "mise ERROR error parsing config file: $cfg" >&2
    echo "mise ERROR Config files in $cfg are not trusted." >&2
    echo "Trust them with \`mise trust\`. See https://mise.jdx.dev/cli/trust.html for more information." >&2
    version
    exit 1
fi
# <command>-fail: that command fails with the file's text on stderr.
if [ -f "$fix/$1-fail" ]; then
    cat "$fix/$1-fail" >&2
    exit 1
fi
case "$1" in
    which)
        if [ -f "$fix/which/$2" ]; then
            cat "$fix/which/$2"
            exit 0
        fi
        echo "mise ERROR $2 is not a mise bin. Perhaps you need to install it first." >&2
        version
        exit 1
        ;;
    bin-paths)
        [ -f "$fix/unresolved" ] && echo "mise WARN  Failed to resolve tool version list for $(cat "$fix/unresolved")" >&2
        [ -f "$fix/bin-paths" ] && cat "$fix/bin-paths"
        exit 0
        ;;
    ls)
        if [ "$*" != "ls --current --json" ]; then
            echo "fake mise: unexpected ls flags: $*" >&2
            exit 3
        fi
        if [ -f "$fix/ls.json" ]; then
            cat "$fix/ls.json"
            exit 0
        fi
        # Every plain `tool = "version"` of the root configs, installed.
        set --
        for f in .mise.toml mise.toml; do [ -f "$f" ] && set -- "$@" "$f"; done
        [ $# -gt 0 ] || { echo '{}'; exit 0; }
        awk -v root="$(pwd -P)" '
            FNR == 1 { t = 0 }
            /^\[/ { t = ($0 ~ /^\[tools\]/); next }
            t && /=/ {
                i = index($0, "=")
                k = substr($0, 1, i - 1); gsub(/[ "]/, "", k)
                v = substr($0, i + 1); gsub(/[ "]/, "", v)
                if (k in seen) next
                seen[k] = 1
                printf "%s\"%s\": [{\"version\": \"%s\", \"requested_version\": \"%s\", \"installed\": true, \"active\": true, \"source\": {\"type\": \"mise.toml\", \"path\": \"%s/%s\"}}]", (n++ ? "," : "{"), k, v, v, root, FILENAME
            }
            END { print (n ? "}" : "{}") }' "$@"
        exit 0
        ;;
esac
echo "fake mise: unexpected command: $*" >&2
exit 3
SH
chmod +x "$MISEBIN/mise"

N=0
# new_host: a git project with the runtime, a policy (prettier,
# markdownlint, shellcheck; custom orchestrator), node_modules fakes, one
# .md and one .sh file, and a fresh fake-mise fixture. Sets H, MLOG, MDIR.
new_host() {
    N=$((N + 1))
    H="$WORK/p$N/project"
    MDIR="$WORK/p$N/mise-fixture"
    MLOG="$WORK/p$N/mise.log"
    mkdir -p "$H/.cpf" "$H/docs" "$H/scripts" "$MDIR/which"
    : >"$MLOG"
    cp -R "$RUNTIME_SRC" "$H/.cpf/runtime"
    cat >"$H/.cpf/policy.json" <<'JSON'
{
  "hooks": {
    "prettier": { "include": ["**/*.md"], "severity": "error" },
    "markdownlint": { "include": ["**/*.md"], "severity": "error" },
    "shellcheck": { "include": ["**/*.sh"], "severity": "error" },
    "verify-quality": { "orchestrator": "custom", "custom_command": "true", "severity": "error" }
  }
}
JSON
    printf '# Docs\n' >"$H/docs/guide.md"
    printf '#!/bin/bash\necho ok\n' >"$H/scripts/run.sh"
    printf 'node_modules\n' >"$H/.gitignore"
    git -C "$H" init -q
    git -C "$H" add -A
}

# node_pkg <pkg> <version>: declared, locked, and installed in node_modules;
# the .bin entry logs the PATH it runs with to $WORK/p$N/<pkg>.log.
node_pkg() {
    local pkg="$1" v="$2" tmp
    [[ -f "$H/package.json" ]] || echo '{"private": true, "devDependencies": {}}' >"$H/package.json"
    [[ -f "$H/package-lock.json" ]] || echo '{"lockfileVersion": 3, "packages": {}}' >"$H/package-lock.json"
    tmp="$(mktemp)"
    jq --arg p "$pkg" --arg v "$v" '.devDependencies[$p] = $v' "$H/package.json" >"$tmp" && mv "$tmp" "$H/package.json"
    jq --arg p "node_modules/$pkg" --arg v "$v" --arg n "$pkg" \
        '.packages[$p] = {version: $v} | .packages[""].devDependencies[$n] = $v' \
        "$H/package-lock.json" >"$tmp" && mv "$tmp" "$H/package-lock.json"
    mkdir -p "$H/node_modules/$pkg"
    echo "{\"version\": \"$v\"}" >"$H/node_modules/$pkg/package.json"
    logging_tool "$H/node_modules/.bin/$pkg" "$WORK/p$N/$pkg.log" "$v"
    # As npm ci leaves it: its hidden lockfile, so the toolchain-stamp gate
    # finds a current install.
    cp "$H/package-lock.json" "$H/node_modules/.package-lock.json"
}

# drop_policy <hook>...: remove linters the case does not install.
drop_policy() {
    local tmp h
    tmp="$(mktemp)"
    for h in "$@"; do
        jq --arg h "$h" 'del(.hooks[$h])' "$H/.cpf/policy.json" >"$tmp" && mv "$tmp" "$H/.cpf/policy.json"
    done
}

# mise_answers <tool> <path>: the fake's `mise which <tool>` answer.
mise_answers() {
    printf '%s\n' "$2" >"$MDIR/which/$1"
}

# Run with or without the fake mise on PATH.
with_mise() {
    FAKE_MISE_LOG="$MLOG" FAKE_MISE_DIR="$MDIR" PATH="$MISEBIN:$BIN" "$@"
}
without_mise() {
    FAKE_MISE_LOG="$MLOG" FAKE_MISE_DIR="$MDIR" PATH="$BIN" "$@"
}
verify() { # <boundary> -> stdout+stderr in $OUT, rc in $RC
    RC=0
    OUT="$(cd "$H" && CLAUDE_PROJECT_DIR="$H" bash .cpf/runtime/verify.sh --boundary "$1" 2>&1)" || RC=$?
}
verify_err() { # <boundary> -> stderr only in $ERR
    RC=0
    ERR="$(cd "$H" && CLAUDE_PROJECT_DIR="$H" bash .cpf/runtime/verify.sh --boundary "$1" 2>&1 >/dev/null)" || RC=$?
}
pins_json() {
    (cd "$H" && CLAUDE_PROJECT_DIR="$H" bash .cpf/runtime/pins.sh report --json 2>/dev/null)
}
pins_check() {
    RC=0
    OUT="$(cd "$H" && CLAUDE_PROJECT_DIR="$H" bash .cpf/runtime/pins.sh check 2>&1)" || RC=$?
}
tool_row() { # <json> <tool>
    jq -r --arg t "$2" '.tools[] | select(.tool == $t) | "\(.status)|\(.source)|\(.pinned)|\(.running)"' <<<"$1"
}
has_finding() { # <json> <kind> <regex>
    jq -e --arg k "$2" --arg r "$3" '[.findings[] | select(.kind == $k) | "\(.subject): \(.message)"] | any(test($r))' <<<"$1" >/dev/null
}
count_lines() { # <text> <fixed string>
    grep -cF -- "$2" <<<"$1" || true
}

# --- 1. No mise config: mise is never called, nothing new is printed.
new_host
node_pkg prettier 3.3.3
node_pkg markdownlint-cli2 0.14.0
echo "shellcheck 0.11.0" >"$H/.tool-versions"
mkdir -p "$CPF_TOOLS_CACHE/shellcheck-v0.11.0"
logging_tool "$CPF_TOOLS_CACHE/shellcheck-v0.11.0/shellcheck" "$WORK/cached-shellcheck.log" "version: 0.11.0"
with_mise verify agent
A_OUT="$OUT" A_RC="$RC"
with_mise verify ci
with_mise verify git
with_mise pins_json >/dev/null
with_mise pins_check
if [[ ! -s "$MLOG" ]]; then
    pass "no mise config: mise never invoked (agent, ci, git, pins report, pins check)"
else
    fail "no mise config: mise was called: $(head -n 3 "$MLOG")"
fi
if [[ "$A_RC" -eq 0 ]] && ! grep -qi 'mise' <<<"$A_OUT"; then
    pass "no mise config: verify passes and prints nothing about mise"
else
    fail "no mise config: rc=$A_RC, output: $(grep -i mise <<<"$A_OUT" | head -n 2)"
fi
without_mise verify agent
if [[ "$OUT" == "$A_OUT" ]]; then
    pass "no mise config: output identical with and without mise on PATH"
else
    fail "no mise config: output differs with mise on PATH"
fi
if ! grep -q 'mise' <<<"$(with_mise pins_json | jq -c '.findings')"; then
    pass "no mise config: pins.sh has no mise findings"
else
    fail "no mise config: pins.sh mentions mise"
fi
if [[ "$(with_mise pins_json | jq -c '.mise')" == '{"config":null,"status":"off","pending":[]}' ]]; then
    pass "no mise config: pins.sh --json mise block is off"
else
    fail "no mise config: $(with_mise pins_json | jq -c '.mise')"
fi

# --- 2. mise.toml present, no mise binary: one warning, PATH fallback,
#        unpinned in pins.sh, never a failure because mise is missing.
new_host
node_pkg markdownlint-cli2 0.14.0
logging_tool "$BIN/prettier" "$WORK/path-prettier.log" "3.0.0"
printf '[tools]\nshellcheck = "0.11.0"\n"npm:prettier" = "3.3.3"\ngo = "1.23.4"\n' >"$H/mise.toml"
git -C "$H" add -A
: >"$WORK/path-shellcheck.log"
without_mise verify_err agent
WARN_LINE="mise.toml present but mise not found; tools from PATH"
if [[ "$(count_lines "$ERR" "$WARN_LINE")" -eq 1 ]]; then
    pass "mise missing: exactly one warning line per verify run"
else
    fail "mise missing: warning count $(count_lines "$ERR" "$WARN_LINE"): $ERR"
fi
if [[ "$RC" -eq 0 && -s "$WORK/path-shellcheck.log" && -s "$WORK/path-prettier.log" ]]; then
    pass "mise missing: gate passes, shellcheck and prettier run from PATH"
else
    fail "mise missing: rc=$RC; stderr: $ERR"
fi
without_mise verify_err ci
if [[ "$RC" -eq 0 && "$(count_lines "$ERR" "$WARN_LINE")" -eq 1 ]]; then
    pass "mise missing: ci boundary passes too (one warning)"
else
    fail "mise missing at ci: rc=$RC; $ERR"
fi
J="$(without_mise pins_json)"
if [[ "$(tool_row "$J" shellcheck)" == "unpinned|PATH||0.9.0" ]] \
    && [[ "$(tool_row "$J" prettier)" == unpinned\|PATH* ]] \
    && has_finding "$J" unpinned 'shellcheck: mise.toml declares shellcheck 0.11.0 but mise is not installed' \
    && has_finding "$J" unpinned 'prettier: mise.toml declares prettier 3.3.3 but mise is not installed' \
    && has_finding "$J" unpinned '^go: mise.toml declares go 1.23.4 but mise is not installed; runs from PATH' \
    && [[ "$(tool_row "$J" go)" == "unpinned|PATH|1.23.4|none" ]] \
    && [[ "$(jq -r '.mise.status' <<<"$J")" == missing ]]; then
    pass "mise missing: pins.sh reports the mise-pinned tools as unpinned"
else
    fail "mise missing: pins: $(jq -c '[.tools, .findings]' <<<"$J")"
fi
without_mise pins_check
if [[ "$RC" -eq 0 && "$(count_lines "$OUT" "$WARN_LINE")" -eq 1 ]]; then
    pass "mise missing: pins check warns (default severity), one mise line"
else
    fail "mise missing: pins check rc=$RC"
fi
tmp="$(mktemp)"
jq '. + {pins: {severity: "error"}}' "$H/.cpf/policy.json" >"$tmp" && mv "$tmp" "$H/.cpf/policy.json"
without_mise pins_check
if [[ "$RC" -eq 1 ]]; then
    pass "mise missing: pins check fails under pins.severity error"
else
    fail "mise missing under severity error: rc=$RC"
fi
if [[ ! -s "$MLOG" ]]; then
    pass "mise missing: nothing tried to call mise"
else
    fail "mise missing: mise log not empty"
fi
rm -f "$BIN/prettier"

# --- 3. mise answers shellcheck: used, the cpf download is not attempted;
#        calls run from the project root with the isolation env.
new_host
drop_policy prettier markdownlint
rm -rf "$CPF_TOOLS_CACHE"
: >"$WORK/curl.log"
: >"$WORK/path-shellcheck.log"
echo "shellcheck 0.11.0" >"$H/.tool-versions"
printf '[tools]\n"aqua:koalaman/shellcheck" = "0.11.0"\n' >"$H/mise.toml"
logging_tool "$WORK/p$N/installs/shellcheck/bin/shellcheck" "$WORK/p$N/mise-sc.log" "version: 0.11.0"
mise_answers shellcheck "$WORK/p$N/installs/shellcheck/bin/shellcheck"
mkdir -p "$H/sub"
RC=0
OUT="$(cd "$H/sub" && CLAUDE_PROJECT_DIR="$H" with_mise bash "$H/.cpf/runtime/verify.sh" --boundary agent 2>&1)" || RC=$?
if [[ "$(jq -r '.gates[] | select(.id == "shellcheck") | .tool_source' "$H/.git/cpf-verify-report.json")" == "mise (mise.toml)" ]]; then
    pass "the record names the mise config, as pins.sh does"
else
    fail "tool_source: $(jq -c '.gates' "$H/.git/cpf-verify-report.json")"
fi
if [[ "$RC" -eq 0 && -s "$WORK/p$N/mise-sc.log" && ! -s "$WORK/path-shellcheck.log" ]]; then
    pass "mise shellcheck: the mise-resolved binary runs"
else
    fail "mise shellcheck: rc=$RC; $OUT"
fi
if [[ ! -s "$WORK/curl.log" && ! -d "$CPF_TOOLS_CACHE/shellcheck-v0.11.0" ]]; then
    pass "mise shellcheck: no download attempted"
else
    fail "mise shellcheck: download attempted: $(cat "$WORK/curl.log" 2>/dev/null)"
fi
ROOT_P="$(cd -P "$H" && pwd -P)"
EXPECT_ENV="$FAKEHOME/.config/mise:$FAKEHOME/.tool-versions|$(dirname "$ROOT_P")"
if [[ -s "$MLOG" ]] && ! grep -vqF "$ROOT_P|" "$MLOG" \
    && ! grep -vqF "|$EXPECT_ENV" "$MLOG"; then
    pass "mise calls run from the project root (even from a subdirectory) with ignore/ceiling env"
else
    fail "mise call context: $(head -n 3 "$MLOG")"
fi
if ! grep -qE '\|(exec|install|env|x|use)( |\|)' "$MLOG"; then
    pass "mise is only asked which/bin-paths (no exec, install, env)"
else
    fail "mise ran an installing command: $(cat "$MLOG")"
fi
J="$(with_mise pins_json)"
if [[ "$(tool_row "$J" shellcheck)" == "pinned|mise (mise.toml)|0.11.0|0.11.0" ]]; then
    pass "pins.sh: an exact mise.toml version is a pin; version from the binary that ran"
else
    fail "pins.sh mise pin: $(tool_row "$J" shellcheck)"
fi

# --- 3b. .mise.toml counts as a mise config too.
new_host
drop_policy prettier markdownlint
printf '[tools]\nshellcheck = "0.11.0"\n' >"$H/.mise.toml"
git -C "$H" add -A
logging_tool "$WORK/p$N/sc" "$WORK/p$N/sc.log" "version: 0.11.0"
mise_answers shellcheck "$WORK/p$N/sc"
with_mise verify ci
J="$(with_mise pins_json)"
if [[ "$RC" -eq 0 && -s "$WORK/p$N/sc.log" ]] \
    && [[ "$(tool_row "$J" shellcheck)" == "pinned|mise (.mise.toml)|0.11.0|0.11.0" ]]; then
    pass ".mise.toml: read as the mise config"
else
    fail ".mise.toml: rc=$RC $(tool_row "$J" shellcheck); $OUT"
fi
without_mise verify_err ci
if [[ "$(count_lines "$ERR" ".mise.toml present but mise not found; tools from PATH")" -eq 1 ]]; then
    pass ".mise.toml without mise: the one warning names .mise.toml"
else
    fail ".mise.toml without mise: $ERR"
fi

# --- 3c. mise ls lists the root .tool-versions too; only the mise
#         config's tools are pending, and a linter's missing install is
#         reported once.
printf '[tools]\nshellcheck = "0.11.0"\ngo = "1.23.4"\n' >"$H/.mise.toml"
rm -f "$MDIR/which/shellcheck"
ROOT_P="$(cd -P "$H" && pwd -P)"
cat >"$MDIR/ls.json" <<JSON
{"shellcheck": [{"version": "0.11.0", "installed": false, "source": {"type": ".mise.toml", "path": "$ROOT_P/.mise.toml"}}],
 "go": [{"version": "1.23.4", "installed": false, "source": {"type": ".mise.toml", "path": "$ROOT_P/.mise.toml"}}],
 "node": [{"version": "9.9.9", "installed": false, "source": {"type": ".tool-versions", "path": "$ROOT_P/.tool-versions"}}]}
JSON
J="$(with_mise pins_json)"
if [[ "$(jq -c '[.mise.pending[].tool]' <<<"$J")" == '["shellcheck","go"]' ]] \
    && [[ "$(jq '[.findings[] | select(.subject | test("shellcheck"))] | length' <<<"$J")" -eq 1 ]] \
    && has_finding "$J" broken '^mise:go:' && ! has_finding "$J" broken 'node'; then
    pass "pending: only the mise config's tools; a missing linter is one finding"
else
    fail "pending filter: $(jq -c '.mise, .findings' <<<"$J")"
fi
rm -f "$MDIR/ls.json"

# --- 4. Nested worktree: ceiling is the worktree's parent.
WT="$H/.claude/worktrees/wt"
mkdir -p "$WT"
cp -R "$H/.cpf" "$WT/.cpf"
printf '[tools]\nshellcheck = "0.11.0"\n' >"$WT/mise.toml"
printf '#!/bin/bash\necho ok\n' >"$WT/run.sh"
git -C "$WT" init -q
git -C "$WT" add -A
: >"$MLOG"
(cd "$WT" && CLAUDE_PROJECT_DIR="$WT" with_mise bash .cpf/runtime/verify.sh --boundary git >/dev/null 2>&1) || true
WT_P="$(cd -P "$WT" && pwd -P)"
if [[ -s "$MLOG" ]] && ! grep -vqF "$WT_P|" "$MLOG" && ! grep -vqF "|$(dirname "$WT_P")" "$MLOG"; then
    pass "nested worktree: mise runs in the worktree, ceiling at its parent"
else
    fail "nested worktree: $(head -n 2 "$MLOG")"
fi

# --- 5. node_modules prettier runs under mise's node.
new_host
node_pkg prettier 3.3.3
node_pkg markdownlint-cli2 0.14.0
printf '[tools]\nnode = "22.11.0"\n' >"$H/mise.toml"
NODE_DIR="$WORK/p$N/installs/node/22.11.0/bin"
mkdir -p "$NODE_DIR"
printf '#!/bin/sh\nexit 0\n' >"$NODE_DIR/node"
chmod +x "$NODE_DIR/node"
mise_answers node "$NODE_DIR/node"
with_mise verify ci
FIRST="$(head -n 1 "$WORK/p$N/prettier.log" 2>/dev/null || true)"
REPORT_TOOL="$(jq -r '.gates[] | select(.id == "prettier") | .tool' "$(git -C "$H" rev-parse --absolute-git-dir)/cpf-verify-report.json" 2>/dev/null || true)"
if [[ "$REPORT_TOOL" == */node_modules/.bin/prettier ]]; then
    pass "gate record names the tool, not the env wrapper"
else
    fail "gate record tool: $REPORT_TOOL"
fi
if [[ "$RC" -eq 0 && "$FIRST" == "$NODE_DIR:"* ]]; then
    pass "node_modules prettier runs with mise's node first on PATH"
else
    fail "prettier PATH: rc=$RC first=$FIRST; $OUT"
fi
if [[ "$(head -n 1 "$WORK/p$N/markdownlint-cli2.log" 2>/dev/null)" == "$NODE_DIR:"* ]]; then
    pass "node_modules markdownlint-cli2 runs with mise's node first on PATH"
else
    fail "markdownlint PATH: $(head -n 1 "$WORK/p$N/markdownlint-cli2.log" 2>/dev/null)"
fi
if [[ "$(grep -c '|which node|' "$MLOG")" -eq 1 ]]; then
    pass "mise is asked for node once per run"
else
    fail "which node calls: $(grep -c '|which node|' "$MLOG")"
fi
J="$(with_mise pins_json)"
if [[ "$(tool_row "$J" prettier)" == "pinned|package-lock.json|3.3.3|3.3.3" ]]; then
    pass "pins.sh: node_modules pin unchanged under mise"
else
    fail "pins node_modules under mise: $(tool_row "$J" prettier)"
fi
rm -f "$MDIR/which/node"
: >"$WORK/p$N/prettier.log"
with_mise verify ci
if [[ "$(head -n 1 "$WORK/p$N/prettier.log")" != "$NODE_DIR:"* && "$RC" -eq 0 ]]; then
    pass "no mise node answer: node_modules prettier runs with the plain PATH"
else
    fail "no mise node: $(head -n 1 "$WORK/p$N/prettier.log")"
fi

# --- 5b. ESLint and TypeScript honour a mise pin as prettier does.
new_host
drop_policy prettier markdownlint shellcheck
echo '{"private": true}' >"$H/package.json"
echo 'export default []' >"$H/eslint.config.js"
echo '{}' >"$H/tsconfig.json"
printf '[tools]\n"npm:eslint" = "9.39.1"\n"npm:typescript" = "5.9.3"\nnode = "22.0.0"\n' >"$H/mise.toml"
logging_tool "$WORK/p$N/m/eslint" "$WORK/p$N/eslint.log" 9.39.1
logging_tool "$WORK/p$N/m/tsc" "$WORK/p$N/tsc.log" 5.9.3
logging_tool "$WORK/p$N/node22/bin/node" "$WORK/p$N/node.log" v22.0.0
mise_answers eslint "$WORK/p$N/m/eslint"
mise_answers tsc "$WORK/p$N/m/tsc"
mise_answers node "$WORK/p$N/node22/bin/node"
jq '.hooks["verify-quality"].orchestrator = "none"' "$H/.cpf/policy.json" >"$WORK/pol" && cp "$WORK/pol" "$H/.cpf/policy.json"
git -C "$H" add -A
with_mise verify ci
if [[ "$RC" -eq 0 && -s "$WORK/p$N/eslint.log" ]] && grep -q "^$WORK/p$N/node22/bin:" "$WORK/p$N/eslint.log"; then
    pass "ESLint pinned with mise runs from there, under mise's node"
else
    fail "mise ESLint (rc=$RC): $OUT"
fi
with_mise verify agent
if [[ -s "$WORK/p$N/tsc.log" ]] && ! grep -q 'TypeScript.*not installed' <<<"$OUT"; then
    pass "tsc comes from the mise pin of typescript"
else
    fail "mise tsc (rc=$RC): $OUT"
fi
# Declared in package.json as well: that copy, if the versions agree.
echo '{"private": true, "devDependencies": {"eslint": "9.0.0"}}' >"$H/package.json"
logging_tool "$H/node_modules/.bin/eslint" "$WORK/p$N/eslint-npm.log" 9.0.0
with_mise verify ci
if [[ "$RC" -eq 2 && ! -s "$WORK/p$N/eslint-npm.log" ]] && grep -q 'package.json pins eslint 9.0.0 but mise.toml pins 9.39.1' <<<"$OUT"; then
    pass "two pins of ESLint that disagree fail"
else
    fail "ESLint pins (rc=$RC): $OUT"
fi
echo '{"private": true, "devDependencies": {"eslint": "9.39.1"}}' >"$H/package.json"
with_mise verify ci
if [[ "$RC" -eq 0 && -s "$WORK/p$N/eslint-npm.log" ]]; then
    pass "ESLint that package.json declares runs from node_modules"
else
    fail "declared ESLint (rc=$RC): $OUT"
fi

# --- 6. A mise answer must be an absolute path to an executable.
new_host
drop_policy prettier markdownlint
printf '[tools]\nshellcheck = "0.11.0"\n' >"$H/mise.toml"
git -C "$H" add -A
: >"$WORK/path-shellcheck.log"
logging_tool "$WORK/p$N/mise/shims/shellcheck" "$WORK/p$N/shim.log" "version: 0.11.0"
for answer in "relative/shellcheck" "$WORK/p$N/not-there" "$WORK/p$N/noexec" "$WORK/p$N/mise/shims/shellcheck"; do
    printf 'x\n' >"$WORK/p$N/noexec"
    mise_answers shellcheck "$answer"
    with_mise verify ci
    if [[ "$RC" -eq 2 ]] && grep -q 'mise has no install' <<<"$OUT" \
        && [[ ! -s "$WORK/path-shellcheck.log" && ! -s "$WORK/p$N/shim.log" ]]; then
        pass "mise answer '${answer#"$WORK"/}' ignored; exact mise pin without install is a broken pin, no fallback run"
    else
        fail "mise answer '$answer': rc=$RC; $OUT"
    fi
done
J="$(with_mise pins_json)"
if [[ "$(tool_row "$J" shellcheck)" == broken\|* ]] && has_finding "$J" broken 'mise has no install'; then
    pass "pins.sh: exact mise pin without an install is broken (fix: mise install)"
else
    fail "pins.sh no install: $(jq -c '.tools, .findings' <<<"$J")"
fi
# Two lines of output: only the first counts.
logging_tool "$WORK/p$N/sc" "$WORK/p$N/sc.log" "version: 0.11.0"
printf '%s\nsecond line\n' "$WORK/p$N/sc" >"$MDIR/which/shellcheck"
with_mise verify ci
if [[ "$RC" -eq 0 && -s "$WORK/p$N/sc.log" ]]; then
    pass "mise which: first line of the answer is used"
else
    fail "mise which first line: rc=$RC; $OUT"
fi

# --- 7. mise refuses: the pins are unknown, so every boundary fails with one
#        line, the record has it, and no PATH tool runs. Before, an
#        untrusted config or a failed bin-paths passed with the PATH go.
gate_line() { # <report>: the toolchain gate's verdict and detail
    jq -r '.verdict + "|" + (.gates[] | select(.id == "toolchain") | .verdict + "|" + .detail)' "$1" 2>/dev/null
}
# refused <label> <text the one FAIL line must have>
refused() {
    local label="$1" want="$2" b args rec="$WORK/p$N/refused.json"
    for b in agent git ci; do
        args=(--boundary "$b" --report "$rec")
        [[ "$b" == git ]] && args+=(--staged)
        : >"$WORK/path-shellcheck.log"
        : >"$rec"
        RC=0
        OUT="$(cd "$H" && CLAUDE_PROJECT_DIR="$H" with_mise bash .cpf/runtime/verify.sh "${args[@]}" 2>&1)" || RC=$?
        if [[ "$RC" -eq 2 && "$(count_lines "$OUT" "FAIL: ")" -eq 1 && "$(count_lines "$OUT" "$want")" -eq 1 ]] \
            && [[ ! -s "$WORK/path-shellcheck.log" && ! -s "$WORK/p$N/go.log" ]] \
            && [[ "$(gate_line "$rec")" == "fail|fail|"*"$want"* ]]; then
            pass "$label: $b boundary fails with one line, in the record, no PATH tool run"
        else
            fail "$label at $b: rc=$RC; record $(gate_line "$rec"); $OUT"
        fi
    done
}
new_host
drop_policy prettier markdownlint
tmp="$(mktemp)"
jq '.hooks["verify-quality"].orchestrator = "none"' "$H/.cpf/policy.json" >"$tmp" && mv "$tmp" "$H/.cpf/policy.json"
printf '[tools]\ngo = "1.23.4"\n' >"$H/mise.toml"
printf 'module example.com/m\n\ngo 1.23\n' >"$H/go.mod"
printf 'package main\n\nfunc main() {}\n' >"$H/main.go"
git -C "$H" add -A
# The other go, on PATH. go_stub <path> <log>
go_stub() {
    mkdir -p "$(dirname "$1")"
    cat >"$1" <<SH
#!/bin/sh
echo "go \$*" >>"$2"
[ "\$1" = list ] && echo example.com/m
exit 0
SH
    chmod +x "$1"
}
go_stub "$BIN/go" "$WORK/p$N/go.log"
go_stub "$BIN/gofmt" "$WORK/p$N/go.log"

: >"$MDIR/untrusted"
refused "untrusted config" "run: mise trust $H/mise.toml"
: >"$MLOG"
with_mise verify agent
if [[ "$(wc -l <"$MLOG" | tr -d ' ')" -eq 1 ]]; then
    pass "untrusted: mise is not asked again after it refused"
else
    fail "untrusted: $(wc -l <"$MLOG") mise calls"
fi
J="$(with_mise pins_json)"
if [[ "$(tool_row "$J" go)" == "broken|mise (mise.toml)|1.23.4|unknown" ]] \
    && has_finding "$J" broken '^mise: mise does not trust' \
    && [[ "$(jq -r '.mise.status' <<<"$J")" == untrusted ]] \
    && jq -e --arg f "mise trust $H/mise.toml" '[.findings[] | select(.subject == "mise") | .fix] == [$f]' <<<"$J" >/dev/null; then
    pass "pins.sh: an untrusted config is broken, fix mise trust <path>"
else
    fail "pins.sh untrusted: $(jq -c '.tools, .findings' <<<"$J")"
fi
with_mise pins_check
if [[ "$RC" -eq 1 ]]; then
    pass "pins.sh check fails on an untrusted config"
else
    fail "pins check untrusted: rc=$RC"
fi
# mise names the file: with two configs it need not be the first one.
printf '%s\n' "$H/.config/mise.toml" >"$MDIR/untrusted"
refused "untrusted second config" "run: mise trust $H/.config/mise.toml"
rm -f "${MDIR:?}/untrusted"

printf 'mise WARN  something else\nmise ERROR mise version 2099.1.1 is required\n' >"$MDIR/bin-paths-fail"
refused "mise bin-paths fails" "mise bin-paths failed (rc=1): mise ERROR mise version 2099.1.1 is required"
J="$(with_mise pins_json)"
if has_finding "$J" broken '^mise: mise bin-paths failed' && [[ "$(jq -r '.mise.status' <<<"$J")" == failed ]]; then
    pass "pins.sh: a failed bin-paths is broken"
else
    fail "pins.sh bin-paths: $(jq -c '.mise, .findings' <<<"$J")"
fi
echo "mise ERROR cannot list" >"$MDIR/ls-fail"
refused "bin-paths and ls both fail" "mise bin-paths failed"
rm -f "${MDIR:?}/bin-paths-fail"
refused "mise ls fails" "mise ls --current --json failed (rc=1): mise ERROR cannot list"
rm -f "${MDIR:?}/ls-fail"
printf 'not json\n' >"$MDIR/ls.json"
refused "mise ls output unreadable" "gave output cpf cannot read"
: >"$MDIR/ls.json"
refused "mise ls prints nothing" "gave output cpf cannot read"
rm -f "${MDIR:?}/ls.json"
# Control: the same project passes when mise answers, with mise's go.
go_stub "$WORK/p$N/installs/go/bin/go" "$WORK/p$N/mise-go.log"
logging_tool "$WORK/p$N/installs/go/bin/gofmt" "$WORK/p$N/mise-gofmt.log" "x"
printf '%s\n' "$WORK/p$N/installs/go/bin" >"$MDIR/bin-paths"
with_mise verify agent
if [[ "$RC" -eq 0 && ! -s "$WORK/p$N/go.log" ]] && grep -q '^go test' "$WORK/p$N/mise-go.log"; then
    pass "control: with mise answering, the walk runs mise's go and passes"
else
    fail "control: rc=$RC; $OUT"
fi

# --- 7b. Overrides that are not committed: mise applies them, so the pin is
#         not what runs. One line naming the override.
drift_case() { # <label> <ls.json entry for go> <regex>
    printf '{"go": [%s]}\n' "$2" >"$MDIR/ls.json"
    with_mise verify ci
    if [[ "$RC" -eq 2 && "$(count_lines "$OUT" "FAIL: go")" -eq 1 ]] && grep -qE "$3" <<<"$OUT"; then
        pass "$1: fails, naming the override"
    else
        fail "$1: rc=$RC; $OUT"
    fi
    J="$(with_mise pins_json)"
    if jq -e --arg r "$3" '[.findings[] | select(.kind == "broken") | "FAIL: \(.subject): \(.message)"] | any(test($r))' <<<"$J" >/dev/null; then
        pass "$1: broken in pins.sh"
    else
        fail "$1 in pins.sh: $(jq -c '.findings' <<<"$J")"
    fi
}
ROOT_P="$(cd -P "$H" && pwd -P)"
drift_case "mise.local.toml" \
    "{\"version\": \"1.22.0\", \"installed\": true, \"source\": {\"type\": \"mise.toml\", \"path\": \"$ROOT_P/mise.local.toml\"}}" \
    'FAIL: go: mise.toml pins 1.23.4 but mise resolves 1.22.0 \(from mise.local.toml\)'
drift_case "mise.ci.toml (MISE_ENV)" \
    "{\"version\": \"1.22.0\", \"installed\": true, \"source\": {\"type\": \"mise.toml\", \"path\": \"$ROOT_P/mise.ci.toml\"}}" \
    'FAIL: go: mise.toml pins 1.23.4 but mise resolves 1.22.0 \(from mise.ci.toml\)'
drift_case "MISE_GO_VERSION" \
    '{"version": "1.22.0", "installed": false, "source": {"type": "environment", "key": "MISE_GO_VERSION", "value": "1.22.0"}}' \
    "FAIL: go: mise.toml pins 1.23.4 but mise resolves 1.22.0 \\(from [$]MISE_GO_VERSION\\)"
# A partial version accepts any match of the project itself, not an override
# to another line.
printf '[tools]\ngo = "1.23"\n' >"$H/mise.toml"
drift_case "partial version, overridden" \
    "{\"version\": \"1.22.0\", \"installed\": true, \"source\": {\"type\": \"mise.toml\", \"path\": \"$ROOT_P/mise.local.toml\"}}" \
    'FAIL: go: mise.toml pins 1.23 but mise resolves 1.22.0 \(from mise.local.toml\)'
printf '{"go": [{"version": "1.23.9", "installed": true, "source": {"path": "%s"}}], "ripgrep": [{"version": "14.0.0", "installed": false, "source": {"path": "%s"}}]}\n' \
    "$ROOT_P/mise.local.toml" "$ROOT_P/mise.local.toml" >"$MDIR/ls.json"
with_mise verify ci
if [[ "$RC" -eq 0 ]]; then
    pass "override within the partial version, and a missing tool only mise.local.toml declares: not a failure"
else
    fail "harmless mise.local.toml: rc=$RC; $OUT"
fi
printf '[tools]\ngo = "1.23.4"\n' >"$H/mise.toml"
# mise lists nothing for the tool: disabled, or not in its registry.
echo '{}' >"$MDIR/ls.json"
with_mise verify ci
if [[ "$RC" -eq 2 ]] && grep -q 'FAIL: go: mise.toml declares it but mise does not resolve it here (check disable_tools' <<<"$OUT"; then
    pass "a declared tool mise does not list fails"
else
    fail "unlisted tool: rc=$RC; $OUT"
fi
echo "go: [$ROOT_P/mise.toml] go@1.23.4: go not found in mise tool registry" >"$MDIR/unresolved"
with_mise verify ci
if [[ "$RC" -eq 2 ]] && grep -q 'FAIL: go: mise.toml declares it but mise cannot resolve it: .*not found in mise tool registry' <<<"$OUT"; then
    pass "a tool mise cannot resolve fails with mise's reason"
else
    fail "unresolved tool: rc=$RC; $OUT"
fi
rm -f "${MDIR:?}/unresolved"
printf '[tools]\ngo = { version = "1.23.4", os = ["plan9"] }\n' >"$H/mise.toml"
with_mise verify ci
J="$(with_mise pins_json)"
if [[ "$RC" -eq 0 && "$(tool_row "$J" go)" == "excluded|mise (mise.toml)|1.23.4|none" ]] \
    && ! has_finding "$J" broken '^go'; then
    pass "a tool its own os list excludes here is not a failure"
else
    fail "os-restricted tool: rc=$RC; $(tool_row "$J" go); $OUT"
fi
rm -f "${MDIR:?}/ls.json" "${BIN:?}/go" "${BIN:?}/gofmt"

# --- 7c. Every project config mise reads, in mise's order. Each case is its
#         own directory, so nothing has to be removed in between.
cfg_host() { # <config>...: a project with only these configs
    N=$((N + 1))
    H="$WORK/p$N/project"
    MDIR="$WORK/p$N/mise-fixture"
    MLOG="$WORK/p$N/mise.log"
    mkdir -p "$H/.cpf" "$MDIR/which"
    : >"$MLOG"
    cp -R "$RUNTIME_SRC" "$H/.cpf/runtime"
    echo '{"hooks": {}}' >"$H/.cpf/policy.json"
    git -C "$H" init -q
    ROOT_P="$(cd -P "$H" && pwd -P)"
    local f
    for f in "$@"; do
        mkdir -p "$(dirname "$H/$f")"
        printf '[tools]\nzig = "0.13.0"\n' >"$H/$f"
    done
}
ALL=".mise.toml mise.toml mise/config.toml mise/conf.d/z/mise.toml mise/conf.d/b.toml mise/conf.d/a.toml .mise/config.toml .mise/conf.d/x.toml .config/mise.toml .config/mise/mise.toml .config/mise/config.toml .config/mise/conf.d/x.toml"
for f in $ALL; do
    cfg_host "$f"
    printf '{"zig": [{"version": "0.13.0", "installed": false, "source": {"type": "mise.toml", "path": "%s"}}]}\n' "$ROOT_P/$f" >"$MDIR/ls.json"
    without_mise verify_err ci
    W_RC="$RC"
    with_mise verify ci
    if [[ "$W_RC" -eq 0 && "$(count_lines "$ERR" "$f present but mise not found; tools from PATH")" -eq 1 ]] \
        && [[ "$RC" -eq 2 ]] && grep -qF "FAIL: zig 0.13.0 is pinned in $f but not installed; run: mise install" <<<"$OUT"; then
        pass "$f: detected; a missing tool in it fails"
    else
        fail "$f: rc=$W_RC/$RC; $ERR; $OUT"
    fi
done
cfg_host mise.local.toml .mise.local.toml mise.ci.toml .config/mise.local.toml mise/mise.toml \
    .mise/mise.toml mise/conf.d/.hidden.toml mise/conf.d/x.local.toml
with_mise verify ci
if [[ "$RC" -eq 0 && ! -s "$MLOG" ]]; then
    pass "only local, per-environment, hidden or unread files: no mise config, mise not called"
else
    fail "local-only configs: rc=$RC; $(cat "$MLOG")"
fi
# shellcheck disable=SC2086  # one word per config
cfg_host $ALL
GOT="$(CPF_PROJECT_ROOT="$H" bash -c 'source "$1/lib/cpf-mise.sh"; cpf_mise_configs | tr "\n" " "' _ "$RUNTIME_SRC")"
if [[ "$GOT" == "$ALL " ]]; then
    pass "cpf_mise_configs: mise's precedence, highest first"
else
    fail "precedence: $GOT"
fi
# Both root files: a missing tool declared only in the second one.
cfg_host
printf '[tools]\ngo = "1.23.4"\n' >"$H/.mise.toml"
printf '[tools]\ngo = "1.22.0"\nzig = "0.13.0"\n' >"$H/mise.toml"
printf '{"go": [{"version": "1.23.4", "installed": true, "source": {"path": "%s/.mise.toml"}}], "zig": [{"version": "0.13.0", "installed": false, "source": {"path": "%s/mise.toml"}}]}\n' "$ROOT_P" "$ROOT_P" >"$MDIR/ls.json"
with_mise verify ci
J="$(with_mise pins_json)"
if [[ "$RC" -eq 2 && "$(count_lines "$OUT" "FAIL:")" -eq 1 ]] \
    && grep -q 'FAIL: zig 0.13.0 is pinned in mise.toml but not installed' <<<"$OUT" \
    && [[ "$(tool_row "$J" go)" == "pinned|mise (.mise.toml)|1.23.4|1.23.4" && "$(tool_row "$J" zig)" == broken\|* ]]; then
    pass "mise.toml and .mise.toml: both count, .mise.toml wins, the missing tool of the other fails"
else
    fail "two configs: rc=$RC; $(jq -c .tools <<<"$J"); $OUT"
fi
# The lockfile belongs to the config that declares the tool.
GOT=""
for pair in ".mise.toml mise.lock" "mise/config.toml mise/mise.lock" ".mise/config.toml .mise/mise.lock" \
    ".config/mise.toml .config/mise.lock" ".config/mise/mise.toml .config/mise/mise.lock" \
    ".config/mise/config.toml .config/mise/mise.lock" ".config/mise/conf.d/a.toml .config/mise/mise.lock"; do
    f="${pair% *}" l="${pair#* }"
    cfg_host "$f"
    printf '[tools]\ngo = "1.23"\n' >"$H/$f"
    printf '[[tools.go]]\nversion = "1.23.4"\n' >"$H/$l"
    # Never read by mise 2026.12.
    printf '[[tools.go]]\nversion = "9.9.9"\n' >"$H/.mise.lock"
    GOT+="$(CPF_PROJECT_ROOT="$H" bash -c 'source "$1/lib/cpf-mise.sh"; cpf_mise_pin go; printf "%s=%s " "$CPF_MISE_PIN_SOURCE" "$CPF_MISE_PIN"; [[ "$(cpf_mise_lock_file)" == "$CPF_PROJECT_ROOT/$2" ]] || echo "lock_file differs "' _ "$RUNTIME_SRC" "$l")"
done
if [[ "$GOT" == "mise.lock=1.23.4 mise/mise.lock=1.23.4 .mise/mise.lock=1.23.4 .config/mise.lock=1.23.4 .config/mise/mise.lock=1.23.4 .config/mise/mise.lock=1.23.4 .config/mise/mise.lock=1.23.4 " ]]; then
    pass "each config's lockfile: beside it, above conf.d; .mise.lock is not read"
else
    fail "lockfiles: $GOT"
fi

# --- 7d. Python tools the mise config pins: mise's copy, at every boundary.
new_host
drop_policy prettier markdownlint
printf '[tools]\n"pipx:ruff" = "0.6.0"\n' >"$H/mise.toml"
printf '[project]\nname = "x"\n' >"$H/pyproject.toml"
printf 'x=1\n' >"$H/app.py"
git -C "$H" add -A
cat >"$WORK/p$N/ruff" <<SH
#!/bin/sh
echo "\$*" >>"$WORK/p$N/ruff.log"
echo "app.py: bad"
exit 1
SH
chmod +x "$WORK/p$N/ruff"
mise_answers ruff "$WORK/p$N/ruff"
verify_staged() {
    RC=0
    OUT="$(cd "$H" && CLAUDE_PROJECT_DIR="$H" bash .cpf/runtime/verify.sh --boundary git --staged 2>&1)" || RC=$?
}
: >"$MLOG"
with_mise verify_staged
if [[ "$RC" -eq 2 ]] && grep -q 'app.py: bad' <<<"$OUT" && grep -q '^check .*app.py' "$WORK/p$N/ruff.log" \
    && [[ "$(grep -c '|which ruff|' "$MLOG")" -eq 1 ]]; then
    pass "git boundary: a staged .py file is linted with mise's ruff (mise asked once)"
else
    fail "mise ruff at git: rc=$RC; $OUT"
fi
# mise wins over a .venv copy; without mise .venv is used.
logging_tool "$H/.venv/bin/ruff" "$WORK/p$N/venv-ruff.log" "0.1.0"
with_mise verify_staged
if [[ "$RC" -eq 2 && ! -s "$WORK/p$N/venv-ruff.log" ]]; then
    pass "mise's ruff wins over .venv/bin/ruff when the project pins it with mise"
else
    fail "ruff precedence: rc=$RC; $OUT"
fi
rm -f "${MDIR:?}/which/ruff"
GOT="$(CPF_PROJECT_ROOT="$H" FAKE_MISE_LOG="$MLOG" FAKE_MISE_DIR="$MDIR" PATH="$MISEBIN:$BIN" bash -c '
    source "$1/lib/cpf-tools.sh"
    cpf_python_tool "$CPF_PROJECT_ROOT" ruff && echo "found ${CPF_TOOL_CMD[*]}"
    echo "$CPF_TOOL_PIN_ERROR"' _ "$RUNTIME_SRC")"
if [[ "$GOT" == "mise.toml pins ruff 0.6.0 but mise has no install of it (mise install)" ]]; then
    pass "mise's ruff not installed: a broken pin, .venv is not a stand-in"
else
    fail "ruff not installed: $GOT"
fi
without_mise verify_staged
if [[ "$RC" -eq 0 && -s "$WORK/p$N/venv-ruff.log" ]]; then
    pass "no mise on this machine: ruff comes from .venv"
else
    fail "ruff without mise: rc=$RC; $OUT"
fi

cfg_host
printf '[tools]\nruff = "0.6.0"\n"pipx:black[jupyter]" = "24.1.0"\n"pipx:mypy" = "1.11.0"\npytest = "8.3.0"\n' >"$H/mise.toml"
for t in ruff black mypy pytest; do
    logging_tool "$WORK/p$N/installs/$t" "$WORK/p$N/$t.log" "x"
    mise_answers "$t" "$WORK/p$N/installs/$t"
done
GOT="$(CPF_PROJECT_ROOT="$H" FAKE_MISE_LOG="$MLOG" FAKE_MISE_DIR="$MDIR" PATH="$MISEBIN:$BIN" bash -c '
    source "$1/lib/cpf-tools.sh"
    for t in ruff black mypy pytest; do cpf_python_tool "$CPF_PROJECT_ROOT" "$t" && printf "%s " "${CPF_TOOL_CMD[*]##*/}"; done' _ "$RUNTIME_SRC")"
if [[ "$GOT" == "ruff black mypy pytest " ]]; then
    pass "ruff, black, mypy and pytest resolve through mise when declared there"
else
    fail "python tools through mise: '$GOT'"
fi

# --- 7e. The formatter hook never formats with a PATH copy of a tool the
#         project pins with mise.
new_host
for t in gofmt shfmt; do logging_tool "$WORK/p$N/pathbin/$t" "$WORK/p$N/$t.log" "x"; done
printf '[tools]\ngo = "1.23.4"\n' >"$H/mise.toml"
printf 'package main\n' >"$H/main.go"
fmt_file() { # <mise dir> <file>
    ERR="$(cd "$H" && CLAUDE_PROJECT_DIR="$H" FAKE_MISE_LOG="$MLOG" FAKE_MISE_DIR="$MDIR" PATH="$1:$WORK/p$N/pathbin:$BIN" \
        bash -c 'source "$1/_formatter-dispatch.sh"; format_file "$2"' _ "$REPO_ROOT/.claude-plugin/hooks" "$H/$2" 2>&1)" || true
}
fmt_file "$MISEBIN" main.go
if [[ ! -s "$WORK/p$N/gofmt.log" ]] && grep -q 'go is pinned with mise but its copy is not available' <<<"$ERR"; then
    pass "formatter: gofmt from PATH is not used for a mise-pinned go that is not installed"
else
    fail "formatter not installed: $ERR"
fi
: >"$MDIR/untrusted"
fmt_file "$MISEBIN" main.go
if [[ ! -s "$WORK/p$N/gofmt.log" ]] && grep -q "run: mise trust " <<<"$ERR"; then
    pass "formatter: a pinned tool is not taken from PATH while the config is not trusted"
else
    fail "formatter untrusted: $ERR"
fi
rm -f "${MDIR:?}/untrusted"
fmt_file "$MISEBIN" scripts/run.sh
fmt_file "$WORK/none" main.go
if [[ -s "$WORK/p$N/shfmt.log" && -s "$WORK/p$N/gofmt.log" ]]; then
    pass "formatter: a tool mise does not pin, and a machine without mise, still format from PATH"
else
    fail "formatter PATH: $ERR"
fi
logging_tool "$WORK/p$N/installs/go/bin/gofmt" "$WORK/p$N/mise-gofmt.log" "x"
printf '%s\n' "$WORK/p$N/installs/go/bin" >"$MDIR/bin-paths"
fmt_file "$MISEBIN" main.go
if [[ -s "$WORK/p$N/mise-gofmt.log" ]]; then
    pass "formatter: mise's gofmt formats"
else
    fail "formatter mise gofmt: $ERR"
fi

# --- 8. pins.sh pin sources.
# 8a. mise.toml pins prettier (npm: backend), no package.json.
new_host
drop_policy markdownlint
printf '[tools]\n"npm:prettier" = "3.3.3"\n' >"$H/mise.toml"
logging_tool "$WORK/p$N/installs/prettier/bin/prettier" "$WORK/p$N/mise-prettier.log" "3.3.3"
mise_answers prettier "$WORK/p$N/installs/prettier/bin/prettier"
J="$(with_mise pins_json)"
if [[ "$(tool_row "$J" prettier)" == "pinned|mise (mise.toml)|3.3.3|3.3.3" ]]; then
    pass "pins.sh: \"npm:prettier\" in mise.toml is a prettier pin"
else
    fail "npm:prettier: $(tool_row "$J" prettier)"
fi
with_mise verify ci
if [[ "$RC" -eq 0 && -s "$WORK/p$N/mise-prettier.log" ]] && ! grep -q 'prettier is not pinned' <<<"$OUT"; then
    pass "verify: mise-resolved prettier runs as pinned"
else
    fail "verify mise prettier: rc=$RC; $OUT"
fi
# mise's npm backend installs into <data dir>/installs/npm-prettier/<v>/
# node_modules/.bin: mise's copy, unlike the project's own node_modules.
logging_tool "$WORK/p$N/data/installs/npm-prettier/3.3.3/node_modules/.bin/prettier" "$WORK/p$N/npm-prettier.log" "3.3.3"
mise_answers prettier "$WORK/p$N/data/installs/npm-prettier/3.3.3/node_modules/.bin/prettier"
with_mise verify ci
J="$(with_mise pins_json)"
if [[ "$RC" -eq 0 && -s "$WORK/p$N/npm-prettier.log" && "$(tool_row "$J" prettier)" == "pinned|mise (mise.toml)|3.3.3|3.3.3" ]]; then
    pass "a real npm backend path (.../node_modules/.bin/prettier) is mise's copy"
else
    fail "npm backend path: rc=$RC; $(tool_row "$J" prettier); $OUT"
fi
logging_tool "$H/node_modules/.bin/prettier" "$WORK/p$N/stray-prettier.log" "3.0.0"
with_mise verify ci
if [[ "$RC" -eq 0 && ! -s "$WORK/p$N/stray-prettier.log" ]]; then
    pass "a stray node_modules copy package.json does not declare loses to the mise pin"
else
    fail "stray node_modules: rc=$RC; $OUT"
fi
rm -f "${H:?}/node_modules/.bin/prettier"
mise_answers prettier "$WORK/p$N/installs/prettier/bin/prettier"
# 8b. mise.lock's version wins over a fuzzy mise.toml value.
printf '[tools]\n"npm:prettier" = "3"\n' >"$H/mise.toml"
printf '[[tools."npm:prettier"]]\nversion = "3.3.3"\nbackend = "npm:prettier"\n' >"$H/mise.lock"
J="$(with_mise pins_json)"
if [[ "$(tool_row "$J" prettier)" == "pinned|mise (mise.lock)|3.3.3|3.3.3" ]]; then
    pass "pins.sh: mise.lock's locked version overrides mise.toml"
else
    fail "mise.lock: $(tool_row "$J" prettier)"
fi
# 8c. mise.toml and mise.lock disagree.
printf '[tools]\n"npm:prettier" = "3.2.0"\n' >"$H/mise.toml"
J="$(with_mise pins_json)"
if has_finding "$J" broken 'prettier: mise.toml asks for 3.2.0 but mise.lock locks 3.3.3'; then
    pass "pins.sh: mise.toml vs mise.lock mismatch is broken"
else
    fail "toml/lock mismatch: $(jq -c '.findings' <<<"$J")"
fi
rm -f "$H/mise.lock"
# 8d. "latest" is not a pin.
printf '[tools]\n"npm:prettier" = "latest"\n' >"$H/mise.toml"
J="$(with_mise pins_json)"
if [[ "$(tool_row "$J" prettier)" == "unpinned|mise||3.3.3" ]] \
    && has_finding "$J" unpinned 'prettier: mise.toml asks for "latest", not one version'; then
    pass "pins.sh: mise \"latest\" is not a pin"
else
    fail "latest: $(tool_row "$J" prettier) $(jq -c '.findings' <<<"$J")"
fi
# 8e. A major-only version is not a pin either.
printf '[tools]\nshellcheck = "0"\n' >"$H/mise.toml"
logging_tool "$WORK/p$N/installs/sc/shellcheck" "$WORK/p$N/sc.log" "version: 0.11.0"
mise_answers shellcheck "$WORK/p$N/installs/sc/shellcheck"
J="$(with_mise pins_json)"
if [[ "$(tool_row "$J" shellcheck)" == "unpinned|mise||0.11.0" ]]; then
    pass "pins.sh: mise version \"0\" is not a pin"
else
    fail "major-only: $(tool_row "$J" shellcheck)"
fi
# 8f. .tool-versions and mise.toml disagree on shellcheck.
printf '[tools]\nshellcheck = "0.12.0"\n' >"$H/mise.toml"
echo "shellcheck 0.11.0" >"$H/.tool-versions"
J="$(with_mise pins_json)"
if has_finding "$J" broken 'shellcheck: .tool-versions pins 0.11.0 but mise.toml pins 0.12.0'; then
    pass "pins.sh: .tool-versions vs mise.toml conflict is broken, naming both"
else
    fail "tv/mise conflict: $(jq -c '.findings' <<<"$J")"
fi
pins_check_rc() { with_mise pins_check; }
pins_check_rc
if [[ "$RC" -eq 1 ]]; then
    pass "pins.sh check fails on the conflict"
else
    fail "pins check conflict rc=$RC"
fi
rm -f "$H/.tool-versions"
# 8g. package.json and mise disagree on prettier.
node_pkg prettier 3.3.3
printf '[tools]\n"npm:prettier" = "3.4.0"\n' >"$H/mise.toml"
J="$(with_mise pins_json)"
if has_finding "$J" broken 'prettier: package.json pins 3.3.3 but mise.toml pins 3.4.0'; then
    pass "pins.sh: package.json vs mise conflict is broken, naming both"
else
    fail "package.json/mise conflict: $(jq -c '.findings' <<<"$J")"
fi
# 8h. Pending installs.
printf '[tools]\ngo = "1.23.4"\n' >"$H/mise.toml"
cat >"$MDIR/ls.json" <<'JSON'
{"go": [{"version": "1.23.4", "requested_version": "1.23.4", "installed": false}],
 "jq": [{"version": "1.7.1", "installed": true}]}
JSON
J="$(with_mise pins_json)"
if has_finding "$J" broken '^mise:go: mise.toml pins go 1.23.4 but it is not installed' \
    && [[ "$(jq -c '.mise.pending' <<<"$J")" == '[{"tool":"go","version":"1.23.4"}]' ]] \
    && jq -e '[.findings[] | select(.subject == "mise:go") | .fix] == ["mise install"]' <<<"$J" >/dev/null \
    && grep -q '|ls --current --json|' "$MLOG"; then
    pass "pins.sh: pending mise installs are reported with the fix mise install"
else
    fail "pending: $(jq -c '.mise, .findings' <<<"$J")"
fi
# 8i. A failed listing is reported, never "nothing pending".
rm -f "$MDIR/ls.json"
echo "mise ERROR cannot list" >"$MDIR/ls-fail"
J="$(with_mise pins_json)"
if has_finding "$J" broken '^mise: mise ls --current --json failed.*cannot list'; then
    pass "pins.sh: a failed mise listing is reported as such"
else
    fail "failed listing: $(jq -c '.findings' <<<"$J")"
fi
rm -f "$MDIR/ls-fail"
printf 'not json\n' >"$MDIR/ls.json"
J="$(with_mise pins_json)"
if has_finding "$J" broken 'cannot read; installs unknown'; then
    pass "pins.sh: unreadable mise listing is reported"
else
    fail "unreadable listing: $(jq -c '.findings' <<<"$J")"
fi
rm -f "$MDIR/ls.json"
J="$(with_mise pins_json)"
if [[ "$(jq -c '.mise' <<<"$J")" == '{"config":"mise.toml","status":"on","pending":[]}' ]] \
    && jq -e '.severity and .node_root and (.tools | type == "array") and (.findings | type == "array")' <<<"$J" >/dev/null; then
    pass "pins.sh --json keeps its fields and adds a mise block"
else
    fail "json shape: $(jq -c 'keys, .mise' <<<"$J")"
fi

# --- 9. Project checks get mise bin-paths first on PATH (task orchestrator).
new_host
drop_policy prettier markdownlint
tmp="$(mktemp)"
jq '.hooks["verify-quality"] = {orchestrator: "task", severity: "error"}' "$H/.cpf/policy.json" >"$tmp" \
    && mv "$tmp" "$H/.cpf/policy.json"
printf '[tools]\ntask = "3.40.1"\n' >"$H/mise.toml"
git -C "$H" add -A
TASKDIR="$WORK/p$N/installs/task/3.40.1/bin"
mkdir -p "$TASKDIR"
cat >"$TASKDIR/task" <<SH
#!/bin/sh
echo "\$*" >>"$WORK/p$N/task.log"
exit 0
SH
chmod +x "$TASKDIR/task"
printf '%s\nrelative/dir\n%s\n' "$TASKDIR" "$WORK/p$N/missing-dir" >"$MDIR/bin-paths"
without_mise verify agent
if grep -q 'task binary not on PATH' <<<"$OUT" && [[ ! -s "$WORK/p$N/task.log" ]]; then
    pass "no mise: task orchestrator does not find task (as before)"
else
    fail "no mise task: $OUT"
fi
with_mise verify agent
if [[ "$RC" -eq 0 ]] && grep -qx 'lint' "$WORK/p$N/task.log" && grep -qx 'test' "$WORK/p$N/task.log"; then
    pass "mise bin-paths: the task orchestrator runs mise's task"
else
    fail "mise task: rc=$RC; $OUT"
fi
if [[ "$(grep -c '|bin-paths|' "$MLOG")" -eq 1 ]]; then
    pass "mise bin-paths asked once per run"
else
    fail "bin-paths calls: $(grep -c '|bin-paths|' "$MLOG")"
fi
: >"$MLOG"
with_mise verify ci
if [[ "$(grep -c '|bin-paths|' "$MLOG")" -eq 1 ]]; then
    pass "bin-paths applied at the ci boundary too"
else
    fail "bin-paths at ci: $(grep -c '|bin-paths|' "$MLOG")"
fi
# The custom orchestrator sees the same PATH.
jq '.hooks["verify-quality"] = {orchestrator: "custom", custom_command: "task lint", severity: "error"}' \
    "$H/.cpf/policy.json" >"$tmp" && mv "$tmp" "$H/.cpf/policy.json"
: >"$WORK/p$N/task.log"
with_mise verify agent
if [[ "$RC" -eq 0 ]] && grep -qx 'lint' "$WORK/p$N/task.log"; then
    pass "mise bin-paths: the custom command finds mise's tools"
else
    fail "custom with mise: rc=$RC; $OUT"
fi

# --- 11. A mise-pinned toolchain is used at every boundary.
# 11a. git boundary: staged Go file checked with mise's gofmt and go.
new_host
drop_policy prettier markdownlint
GODIR="$WORK/p$N/installs/go/1.23.4/bin"
mkdir -p "$GODIR"
cat >"$GODIR/gofmt" <<SH
#!/bin/sh
echo "gofmt \$*" >>"$WORK/p$N/go.log"
printf '%s\n' "\$PATH" >>"$WORK/p$N/go-path.log"
echo "\$2"
SH
cat >"$GODIR/go" <<SH
#!/bin/sh
echo "go \$*" >>"$WORK/p$N/go.log"
exit 0
SH
chmod +x "$GODIR/gofmt" "$GODIR/go"
printf '%s\n' "$GODIR" >"$MDIR/bin-paths"
printf '[tools]\ngo = "1.23.4"\n' >"$H/mise.toml"
printf 'module example.com/m\n\ngo 1.23\n' >"$H/go.mod"
printf 'package main\n\nfunc main() {}\n' >"$H/main.go"
printf '{"go": [{"version": "1.23.4", "installed": true}]}\n' >"$MDIR/ls.json"
git -C "$H" add -A
RC=0
OUT="$(cd "$H" && CLAUDE_PROJECT_DIR="$H" with_mise bash .cpf/runtime/verify.sh --boundary git --staged 2>&1)" || RC=$?
if [[ "$RC" -eq 2 ]] && grep -q 'FAIL: gofmt' <<<"$OUT" \
    && grep -q '^gofmt .*main.go' "$WORK/p$N/go.log"; then
    pass "git boundary: staged Go file checked with mise's gofmt (from bin-paths)"
else
    fail "git gofmt via mise: rc=$RC; $OUT"
fi
if [[ "$(head -n 1 "$WORK/p$N/go-path.log")" == "$GODIR:"* ]]; then
    pass "git boundary: staged-file lint runs with the mise dirs first on PATH"
else
    fail "staged PATH: $(head -n 1 "$WORK/p$N/go-path.log")"
fi
# Without a mise config the same project never reaches mise's gofmt (this
# machine has no go; that is not what the case is about).
rm -f "${H:?}/mise.toml"
tmp="$(mktemp)"
jq '.hooks["verify-quality"].on_missing_runner = "skip"' "$H/.cpf/policy.json" >"$tmp" && mv "$tmp" "$H/.cpf/policy.json"
: >"$WORK/p$N/go.log"
: >"$MLOG"
git -C "$H" add -A
RC=0
OUT="$(cd "$H" && CLAUDE_PROJECT_DIR="$H" with_mise bash .cpf/runtime/verify.sh --boundary git --staged 2>&1)" || RC=$?
if [[ "$RC" -eq 0 && ! -s "$WORK/p$N/go.log" && ! -s "$MLOG" ]]; then
    pass "no mise config: git boundary unchanged (no mise call, no mise gofmt)"
else
    fail "no mise config git: rc=$RC; $OUT"
fi
# 11b. Static passes see the mise PATH too.
new_host
drop_policy markdownlint
node_pkg prettier 3.3.3
TOOLDIR="$WORK/p$N/installs/shfmt/3.10.0/bin"
mkdir -p "$TOOLDIR"
printf '%s\n' "$TOOLDIR" >"$MDIR/bin-paths"
printf '[tools]\nshfmt = "3.10.0"\n' >"$H/mise.toml"
printf '{"shfmt": [{"version": "3.10.0", "installed": true}]}\n' >"$MDIR/ls.json"
git -C "$H" add -A
for b in agent git ci; do
    : >"$WORK/p$N/prettier.log"
    RC=0
    if [[ "$b" == git ]]; then
        OUT="$(cd "$H" && CLAUDE_PROJECT_DIR="$H" with_mise bash .cpf/runtime/verify.sh --boundary git --staged 2>&1)" || RC=$?
    else
        with_mise verify "$b"
    fi
    if [[ "$RC" -eq 0 && "$(head -n 1 "$WORK/p$N/prettier.log")" == "$TOOLDIR:"* ]]; then
        pass "$b boundary: the prettier pass runs with the mise dirs first on PATH"
    else
        fail "$b static PATH: rc=$RC $(head -n 1 "$WORK/p$N/prettier.log"); $OUT"
    fi
done
J="$(with_mise pins_json)"
if [[ "$(tool_row "$J" shfmt)" == "pinned|mise (mise.toml)|3.10.0|3.10.0" ]]; then
    pass "pins.sh: a mise toolchain tool is reported with its pin and resolved version"
else
    fail "toolchain row: $(tool_row "$J" shfmt)"
fi
# 11c. A declared tool that is not installed fails every boundary.
printf '[tools]\nshfmt = "3.10.0"\ngo = "1.23.4"\n' >"$H/mise.toml"
printf '{"shfmt": [{"version": "3.10.0", "installed": true}], "go": [{"version": "1.23.4", "installed": false}]}\n' >"$MDIR/ls.json"
git -C "$H" add -A
MISSING_LINE="go 1.23.4 is pinned in mise.toml but not installed; run: mise install"
for b in agent git ci; do
    RC=0
    if [[ "$b" == git ]]; then
        OUT="$(cd "$H" && CLAUDE_PROJECT_DIR="$H" with_mise bash .cpf/runtime/verify.sh --boundary git --staged --report "$WORK/p$N/r-$b.json" 2>&1)" || RC=$?
    else
        OUT="$(cd "$H" && CLAUDE_PROJECT_DIR="$H" with_mise bash .cpf/runtime/verify.sh --boundary "$b" --report "$WORK/p$N/r-$b.json" 2>&1)" || RC=$?
    fi
    # One line per cause: at agent and git the toolchain gate's.
    want_line="toolchain is stale (mise tools not installed: go); run: bash .cpf/runtime/pins.sh ensure" gate=toolchain-stamp
    [[ "$b" != ci ]] || want_line="$MISSING_LINE" gate=toolchain
    if [[ "$RC" -eq 2 && "$(count_lines "$OUT" "$want_line")" -eq 1 && "$(count_lines "$OUT" "FAIL: ")" -eq 1 ]] \
        && jq -e --arg g "$gate" '[.gates[] | select(.verdict == "fail") | .id] == [$g]' "$WORK/p$N/r-$b.json" >/dev/null; then
        pass "$b boundary: a declared, uninstalled mise tool fails with one line naming the command"
    else
        fail "$b missing install: rc=$RC; $OUT"
    fi
done
# A custom sync does not install it: then the gate itself says so.
cp "$H/.cpf/policy.json" "$WORK/p$N/policy.bak"
jq '.toolchain.sync_command = "true"' "$WORK/p$N/policy.bak" >"$H/.cpf/policy.json"
(cd "$H" && with_mise env -u CLAUDECODE bash .cpf/runtime/pins.sh ensure >/dev/null 2>&1)
with_mise verify agent
if [[ "$RC" -eq 2 && "$(count_lines "$OUT" "$MISSING_LINE")" -eq 1 ]]; then
    pass "a missing tool that the sync does not cover has its own line"
else
    fail "custom sync, missing tool: rc=$RC; $OUT"
fi
cp "$WORK/p$N/policy.bak" "$H/.cpf/policy.json"
rm -f "$H/.git/cpf-toolchain.stamp"
J="$(with_mise pins_json)"
if [[ "$(tool_row "$J" go)" == "broken|mise (mise.toml)|1.23.4|none" ]] \
    && has_finding "$J" broken '^mise:go: mise.toml pins go 1.23.4 but it is not installed'; then
    pass "pins.sh: a declared, uninstalled toolchain tool is broken"
else
    fail "pins missing toolchain: $(tool_row "$J" go)"
fi
# Same project, no mise binary: one warning, PATH fallback, no failure.
without_mise verify_err ci
if [[ "$RC" -eq 0 && "$(count_lines "$ERR" "mise.toml present but mise not found")" -eq 1 ]] \
    && ! grep -q 'not installed; run: mise install' <<<"$ERR"; then
    pass "no mise binary: a declared toolchain does not fail the gate"
else
    fail "no mise binary toolchain: rc=$RC; $ERR"
fi
if jq -e '.warnings > 0 and ([.gates[] | select(.id == "toolchain") | .verdict] == ["warn"])' "$H/.git/cpf-verify-report.json" >/dev/null; then
    pass "and counts as a warning"
else
    fail "no mise binary, record: $(cat "$H/.git/cpf-verify-report.json")"
fi
logging_tool "$WORK/gobin/go" "$WORK/go.log" ""
# shellcheck disable=SC2016  # the text of a script
printf '#!/bin/sh\n[ "$1" = version ] && echo "go version go1.24.1 linux/arm64"\n' >"$WORK/gobin/go"
J="$(cd "$H" && CLAUDE_PROJECT_DIR="$H" PATH="$WORK/gobin:$BIN" bash .cpf/runtime/pins.sh report --json 2>/dev/null)"
if [[ "$(tool_row "$J" go)" == "unpinned|PATH|1.23.4|1.24.1" && "$(tool_row "$J" shfmt)" == "unpinned|PATH|3.10.0|none" ]]; then
    pass "pins.sh without mise: the version on PATH, or none"
else
    fail "versions on PATH: $(jq -c .tools <<<"$J")"
fi
# 11d. Drift and "latest" for toolchain tools.
printf '[tools]\nshfmt = "3.10.0"\ntask = "latest"\n' >"$H/mise.toml"
printf '{"shfmt": [{"version": "3.9.0", "installed": true}], "task": [{"version": "3.40.1", "installed": true}]}\n' >"$MDIR/ls.json"
J="$(with_mise pins_json)"
if [[ "$(tool_row "$J" shfmt)" == "broken|mise (mise.toml)|3.10.0|3.9.0" ]] \
    && has_finding "$J" broken '^shfmt: mise.toml pins 3.10.0 but mise resolves 3.9.0' \
    && [[ "$(tool_row "$J" task)" == "unpinned|mise||3.40.1" ]]; then
    pass "pins.sh: toolchain drift is broken; \"latest\" is unpinned with the resolved version"
else
    fail "toolchain drift: $(jq -c '.tools, .findings' <<<"$J")"
fi
# 11e. The formatter-hook entry point: one call prepends the dirs to the
#      current process's PATH, and is a no-op without a mise config.
GOT="$(CPF_PROJECT_ROOT="$H" FAKE_MISE_LOG="$MLOG" FAKE_MISE_DIR="$MDIR" PATH="$MISEBIN:$BIN" bash -c '
    source "$1/lib/cpf-tools.sh"
    cpf_mise_path_prefix
    cpf_mise_path_prefix
    printf "%s\n" "${PATH%%:*}"' _ "$RUNTIME_SRC")"
if [[ "$GOT" == "$TOOLDIR" ]]; then
    pass "cpf_mise_path_prefix (sourced via cpf-tools.sh) prepends the mise dirs"
else
    fail "cpf_mise_path_prefix: $GOT"
fi
rm -f "$H/mise.toml"
: >"$MLOG"
GOT="$(CPF_PROJECT_ROOT="$H" FAKE_MISE_LOG="$MLOG" FAKE_MISE_DIR="$MDIR" PATH="$MISEBIN:$BIN" bash -c '
    source "$1/lib/cpf-tools.sh"
    before="$PATH"
    cpf_mise_path_prefix 2>&1
    [[ "$PATH" == "$before" ]] && echo same' _ "$RUNTIME_SRC")"
if [[ "$GOT" == same && ! -s "$MLOG" ]]; then
    pass "cpf_mise_path_prefix without a mise config: PATH unchanged, no mise call, no output"
else
    fail "cpf_mise_path_prefix no config: '$GOT'"
fi

# --- 10. The mise.toml / mise.lock reader (TOML subset).
new_host
cat >"$H/mise.toml" <<'TOML'
min_version = "2026.1.0"
[env]
shellcheck = "not-a-tool"
[tools]
node = ["22.11.0", "20"]
"npm:prettier" = "3.3.3" # comment
"aqua:koalaman/shellcheck" = { version = '0.11.0', os = ["linux"] }
go = [
  "1.23.4",
]
task = "latest"
[tools."npm:markdownlint-cli2"]
version = "0.14.0"
[settings]
python = "3.12.0"
TOML
cat >"$H/mise.lock" <<'TOML'
[[tools.node]]
version = "22.11.0"
backend = "core:node"

[tools."aqua:koalaman/shellcheck"]
version = "0.10.0"

[tools."aqua:koalaman/shellcheck".platforms.linux-x64]
version = "9.9.9"
checksum = "sha256:x"

[tools.task]
version = "3.40.1"
TOML
GOT="$(CPF_PROJECT_ROOT="$H" bash -c '
    source "$1/lib/cpf-mise.sh"
    for t in node prettier shellcheck go task markdownlint-cli2 python; do
        printf "%s=%s/%s " "$t" "$(cpf_mise_toml_version "$t")" "$(cpf_mise_lock_version "$t")"
    done' _ "$RUNTIME_SRC")"
WANT="node=22.11.0/22.11.0 prettier=3.3.3/ shellcheck=0.11.0/0.10.0 go=1.23.4/ task=latest/3.40.1 markdownlint-cli2=0.14.0/ python=/ "
KEYS="$(CPF_PROJECT_ROOT="$H" bash -c 'source "$1/lib/cpf-mise.sh"; cpf_mise_toml_tools | tr "\n" " "' _ "$RUNTIME_SRC")"
if [[ "$KEYS" == "node npm:prettier aqua:koalaman/shellcheck go task npm:markdownlint-cli2 " ]]; then
    pass "TOML subset: lists every declared tool key once"
else
    fail "tool keys: '$KEYS'"
fi
if [[ "$GOT" == "$WANT" ]]; then
    pass "TOML subset: strings, arrays, inline and sub-tables, backend keys, lock entries"
else
    fail "TOML subset: got '$GOT'"
fi
# More TOML: dotted keys, sub-tables of a tool, extras, multi-line values
# that look like sections, CRLF.
cat >"$H/mise.toml" <<'TOML'
tools.zig = "0.13.0"
[tasks.x]
run = """
[tools]
fake1 = "1.0.0"
"""
deps = [
  "a=b",
]
[tools] # comment
node.version = "22.11.0"
"pipx:black[jupyter]" = "24.1.0"
deno = [ { version = "2.0.0", os = ["linux"] } ]
"ubi:x/shfmt" = { os = ["linux"], version = "3.10.0" }
# commented = "1.0.0"
[tools.rust]
version = "1.83.0"
components = "clippy"
[tools.rust.install_env]
fake2 = "1.0.0"
[tools.bun]
os = [
  "linux",
]
version = "1.1.0"
TOML
GOT="$(CPF_PROJECT_ROOT="$H" bash -c '
    source "$1/lib/cpf-mise.sh"; _cpf_mise_decls
    while IFS="$_CPF_MISE_SEP" read -r f k v o; do printf "%s=%s/%s " "$k" "$v" "$o"; done <<<"$_CPF_MISE_DECLS"
    cpf_mise_toml_version black' _ "$RUNTIME_SRC")"
WANT="zig=0.13.0/0 node=22.11.0/0 pipx:black[jupyter]=24.1.0/0 deno=2.0.0/1 ubi:x/shfmt=3.10.0/1 rust=1.83.0/0 bun=1.1.0/1 24.1.0"
if [[ "$GOT" == "$WANT" ]]; then
    pass "TOML subset: dotted keys, extras, os lists, multi-line strings and arrays"
else
    fail "TOML subset 2: '$GOT'"
fi
printf '[tools]\r\ngo = "1.23.4"\r\n' >"$H/mise.toml"
if [[ "$(CPF_PROJECT_ROOT="$H" bash -c 'source "$1/lib/cpf-mise.sh"; cpf_mise_toml_version go' _ "$RUNTIME_SRC")" == 1.23.4 ]]; then
    pass "TOML subset: CRLF file"
else
    fail "TOML subset: CRLF"
fi

if [[ ! -s "$MLOG" ]]; then
    pass "reading the mise config never calls mise"
else
    fail "parser called mise"
fi

# --- 12. Paths outside the checks: cargo order and the formatter hook.
# 12a. A mise-pinned rust is not shadowed by rustup's ~/.cargo/bin.
new_host
drop_policy prettier markdownlint shellcheck
tmp="$(mktemp)"
jq '.hooks["verify-quality"] = {"orchestrator": "none", "severity": "error"}' "$H/.cpf/policy.json" >"$tmp" && mv "$tmp" "$H/.cpf/policy.json"
RUSTDIR="$WORK/p$N/installs/rust/1.83.0/bin"
FAKEHOME="$WORK/p$N/home"
mkdir -p "$RUSTDIR" "$FAKEHOME/.cargo/bin"
for d in "$RUSTDIR" "$FAKEHOME/.cargo/bin"; do
    printf '#!/bin/sh\necho "%s $*" >>"%s"\nexit 0\n' "$d" "$WORK/p$N/cargo.log" >"$d/cargo"
    chmod +x "$d/cargo"
done
printf '%s\n' "$RUSTDIR" >"$MDIR/bin-paths"
printf '[tools]\nrust = "1.83.0"\n' >"$H/mise.toml"
printf '{"rust": [{"version": "1.83.0", "installed": true}]}\n' >"$MDIR/ls.json"
printf '[package]\nname = "x"\nversion = "0.1.0"\n' >"$H/Cargo.toml"
git -C "$H" add -A
RC=0
OUT="$(cd "$H" && CLAUDE_PROJECT_DIR="$H" HOME="$FAKEHOME" with_mise bash .cpf/runtime/verify.sh --boundary agent 2>&1)" || RC=$?
if grep -q "^$RUSTDIR " "$WORK/p$N/cargo.log" && ! grep -q "^$FAKEHOME/.cargo/bin " "$WORK/p$N/cargo.log"; then
    pass "mise-pinned cargo wins over ~/.cargo/bin"
else
    fail "cargo order: $(sort -u "$WORK/p$N/cargo.log" | head -3); rc=$RC"
fi

# 12b. The post-edit formatter hook runs mise's gofmt.
new_host
GODIR="$WORK/p$N/installs/go/1.23.4/bin"
mkdir -p "$GODIR"
printf '#!/bin/sh\necho "mise-gofmt $*" >>"%s"\nexit 0\n' "$WORK/p$N/gofmt.log" >"$GODIR/gofmt"
chmod +x "$GODIR/gofmt"
printf '%s\n' "$GODIR" >"$MDIR/bin-paths"
printf '[tools]\ngo = "1.23.4"\n' >"$H/mise.toml"
printf 'package main\n' >"$H/main.go"
git -C "$H" add -A
jq -n --arg f "$H/main.go" '{tool_name: "Edit", tool_input: {file_path: $f}}' >"$WORK/p$N/edit.json"
(cd "$H" && CLAUDE_PROJECT_DIR="$H" with_mise bash "$REPO_ROOT/.claude-plugin/hooks/post-edit.sh" <"$WORK/p$N/edit.json") >/dev/null 2>&1 || true
if grep -q "^mise-gofmt .*main.go" "$WORK/p$N/gofmt.log" 2>/dev/null; then
    pass "post-edit formats with mise's gofmt"
else
    fail "post-edit gofmt: $(cat "$WORK/p$N/gofmt.log" 2>/dev/null)"
fi

# --- 13. The real mise, when this machine has one: the messages, exit codes
#         and JSON the fake above imitates. Offline (tools are linked, not
#         installed); its data, state, config and cache are throwaway
#         directories, so no user trust or config changes.
if [[ -n "$REAL_MISE" ]]; then
    REAL="$WORK/real"
    mkdir -p "$REAL/bin" "$REAL/tool/bin" "$REAL/none"
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$REAL_MISE" >"$REAL/bin/mise"
    chmod +x "$REAL/bin/mise"
    logging_tool "$REAL/tool/bin/shfmt" "$REAL/shfmt.log" "v3.10.0"
    # shellcheck disable=SC2120  # used through with_real
    with_real() {
        env -u MISE_ENV -u MISE_TRUSTED_CONFIG_PATHS -u MISE_YES -u CI \
            MISE_DATA_DIR="$REAL/data" MISE_STATE_DIR="$REAL/state" \
            MISE_CONFIG_DIR="$REAL/config" MISE_CACHE_DIR="$REAL/cache" MISE_OFFLINE=1 \
            PATH="$REAL/bin:$BIN" "$@"
    }
    # real_verify <dir> [env assignment...] -> $OUT, $RC
    real_verify() {
        local d="$1"
        shift
        RC=0
        OUT="$(cd "$d" && with_real env CLAUDE_PROJECT_DIR="$d" "$@" bash .cpf/runtime/verify.sh --boundary ci 2>&1)" || RC=$?
    }
    real_expect() { # <label> <rc> <fixed text, or "-">
        if [[ "$RC" -eq "$2" ]] && { [[ "$3" == - ]] || grep -qF -- "$3" <<<"$OUT"; }; then
            pass "real mise: $1"
        else
            fail "real mise: $1: rc=$RC; $OUT"
        fi
    }
    with_real mise link shfmt@3.10.0 "$REAL/tool" >/dev/null 2>&1 || true

    cfg_host
    printf '[tools]\nshfmt = "3.10.0"\n' >"$H/mise.toml"
    real_verify "$H"
    real_expect "plain config, tool installed: passes (no trust needed)" 0 -
    GOT="$(CPF_PROJECT_ROOT="$H" with_real bash -c 'source "$1/lib/cpf-tools.sh"; cpf_mise_path_prefix; cpf_mise_which shfmt; [[ "$(command -v shfmt)" == "$CPF_MISE_PATH" ]] && echo "${CPF_MISE_PATH#"$MISE_DATA_DIR"/}"' _ "$RUNTIME_SRC")"
    if [[ "$GOT" == installs/shfmt/3.10.0/bin/shfmt ]]; then
        pass "real mise: bin-paths and which agree on the installed copy"
    else
        fail "real mise: resolution: $GOT"
    fi
    printf '[tools]\nshfmt = "3.9.0"\n' >"$H/mise.toml"
    real_verify "$H"
    real_expect "missing tool fails" 2 "FAIL: shfmt 3.9.0 is pinned in mise.toml but not installed; run: mise install"
    printf '[tools]\nnonesuch-tool = "1.0.0"\n' >"$H/mise.toml"
    real_verify "$H"
    real_expect "a tool that is not in the registry fails" 2 "FAIL: nonesuch-tool: mise.toml declares it but mise cannot resolve it"

    printf '[tools]\nshfmt = "3.10.0"\n' >"$H/mise.toml"
    real_verify "$H" MISE_SHFMT_VERSION=3.8.0
    # shellcheck disable=SC2016  # a literal $NAME in the message
    real_expect "MISE_SHFMT_VERSION override fails" 2 'FAIL: shfmt: mise.toml pins 3.10.0 but mise resolves 3.8.0 (from $MISE_SHFMT_VERSION)'
    real_verify "$H" MISE_DISABLE_TOOLS=shfmt
    real_expect "a disabled tool fails" 2 "FAIL: shfmt: mise.toml declares it but mise does not resolve it here"
    printf '[tools]\nshfmt = "3.8.0"\n' >"$H/mise.local.toml"
    real_verify "$H"
    real_expect "mise.local.toml override fails" 2 "but mise resolves 3.8.0 (from mise.local.toml)"

    # Both root files; the missing tool is in the second one.
    cfg_host
    printf '[tools]\nshfmt = "3.10.0"\n' >"$H/.mise.toml"
    printf '[tools]\nshfmt = "3.8.0"\njq = "1.7.1"\n' >"$H/mise.toml"
    real_verify "$H"
    real_expect "both root files: only the second one's missing tool fails" 2 "FAIL: jq 1.7.1 is pinned in mise.toml but not installed"
    if [[ "$(count_lines "$OUT" "FAIL: ")" -eq 1 ]]; then
        pass "real mise: .mise.toml wins over mise.toml"
    else
        fail "real mise: two configs: $OUT"
    fi

    # A config with [env] needs trust.
    cfg_host
    printf '[env]\nA = "{{ cwd }}"\n\n[tools]\nshfmt = "3.10.0"\n' >"$H/mise.toml"
    real_verify "$H"
    real_expect "untrusted config fails, naming mise trust <path>" 2 "FAIL: mise does not trust $ROOT_P/mise.toml; run: mise trust $ROOT_P/mise.toml"
    with_real mise trust "$H/mise.toml" >/dev/null 2>&1 || true
    real_verify "$H"
    real_expect "the named command fixes it" 0 -
    # A worktree nested in that checkout, with another config of its own.
    git -C "$H" add -A
    git -C "$H" -c commit.gpgsign=false commit -qm "chore: fixture"
    git -C "$H" worktree add -q "$H/.claude/worktrees/wt" -b wt >/dev/null 2>&1
    WT="$H/.claude/worktrees/wt"
    real_verify "$WT"
    real_expect "nested worktree of a trusted checkout: trusted" 0 -
    printf '[tools]\nshfmt = "3.9.0"\n' >"$WT/mise.toml"
    real_verify "$WT"
    real_expect "nested worktree: its own config counts, not the checkout's" 2 "FAIL: shfmt 3.9.0 is pinned in mise.toml but not installed"
    if [[ "$(count_lines "$OUT" "FAIL: ")" -eq 1 ]]; then
        pass "real mise: nested worktree: nothing from the outer checkout"
    else
        fail "real mise: nested worktree: $OUT"
    fi

    cfg_host
    printf 'min_version = "2099.1.1"\n[tools]\nshfmt = "3.10.0"\n' >"$H/mise.toml"
    real_verify "$H"
    real_expect "a config mise refuses fails with mise's message" 2 "FAIL: mise bin-paths failed (rc=1): mise ERROR mise version 2099.1.1 is required"

    # The config names and their order.
    # shellcheck disable=SC2086  # one word per config
    cfg_host $ALL
    GOT="$(cd "$H" && MISE_CEILING_PATHS="$(dirname "$ROOT_P")" with_real mise config ls --json </dev/null 2>/dev/null \
        | jq -r --arg r "$ROOT_P/" '.[].path | ltrimstr($r)' | tr '\n' ' ')"
    if [[ "$GOT" == "$ALL " ]]; then
        pass "real mise: reads exactly cpf's config list, in the same order"
    else
        fail "real mise: config list: $GOT"
    fi
else
    echo "SKIP: no real mise on this machine; the fake covers the same cases"
fi

echo ""
echo "Results: $PASSED passed, $FAILED failed"
[[ "$FAILED" -eq 0 ]]
