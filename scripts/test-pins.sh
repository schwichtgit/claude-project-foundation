#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# Tests for .cpf/runtime/pins.sh and the pin-aware tool resolution in
# lib/cpf-tools.sh: every real pin route is recognized, fake pins and
# unpinned CI installs are named, and pins.sh check fails only under
# "pins": {"severity": "error"}. Offline: fake tools stand in for the
# ShellCheck, prettier, and markdownlint-cli2 binaries.

REPO_ROOT="$(cd -P "$(dirname "$0")/.." && pwd)"
# Pinned shellcheck (.tool-versions); never the OS binary.
SHELLCHECK="$REPO_ROOT/scripts/shellcheck.sh"
SCAFFOLD="$REPO_ROOT/.claude-plugin/scaffold"
RUNTIME_SRC="$SCAFFOLD/common/.cpf/runtime"

PASSED=0
FAILED=0
TOTAL=0

pass() {
    echo "PASS: $1"
    PASSED=$((PASSED + 1))
    TOTAL=$((TOTAL + 1))
}

fail() {
    echo "FAIL: $1"
    FAILED=$((FAILED + 1))
    TOTAL=$((TOTAL + 1))
}

WORKDIR=""
trap '[[ -n "$WORKDIR" && -d "$WORKDIR" ]] && rm -rf "$WORKDIR"' EXIT
WORKDIR="$(mktemp -d)"

# A PATH with only the tools the runtime needs, plus a fake PATH
# ShellCheck (0.9.0) so "unpinned" is deterministic on every runner.
BIN="$WORKDIR/bin"
mkdir -p "$BIN"
for t in bash jq git awk sed grep cut head tail mktemp rm cat dirname basename \
    find sort tr wc env uname xargs printf ls mkdir cp mv chmod readlink ln diff; do
    p="$(command -v "$t" 2>/dev/null)" && [[ "$p" == /* ]] && ln -sf "$p" "$BIN/$t"
done
fake_tool() { # <path> <version line>
    mkdir -p "$(dirname "$1")"
    printf '#!/bin/sh\necho "%s"\nexit 0\n' "$2" >"$1"
    chmod +x "$1"
}
fake_tool "$BIN/shellcheck" "version: 0.9.0"
# Records each run, to prove the ci boundary never runs the fallback.
printf '#!/bin/sh\necho ran >>"%s"\necho "version: 0.9.0"\nexit 0\n' "$WORKDIR/path-shellcheck.log" >"$BIN/shellcheck"
export PATH="$BIN"
export CPF_TOOLS_CACHE="$WORKDIR/cache"
fake_tool "$CPF_TOOLS_CACHE/shellcheck-v0.11.0/shellcheck" "version: 0.11.0"

# new_host <name>: a git project with the runtime and a policy that
# enables prettier and markdownlint.
new_host() {
    local h="$WORKDIR/$1"
    mkdir -p "$h/.cpf"
    cp -R "$RUNTIME_SRC" "$h/.cpf/runtime"
    cp "$SCAFFOLD/common/.cpf/policy.json" "$h/.cpf/policy.json"
    git -C "$h" init -q
    echo "$h"
}

pins() { # <host> <args...>
    local h="$1"
    shift
    CLAUDE_PROJECT_DIR="$h" bash "$h/.cpf/runtime/pins.sh" "$@"
}

field() { # <host> <jq filter>
    pins "$1" report --json 2>/dev/null | jq -r "$2"
}

has_finding() { # <host> <regex>
    pins "$1" report --json 2>/dev/null \
        | jq -e --arg r "$2" '[.findings[] | "\(.subject): \(.message)"] | any(test($r))' >/dev/null
}

set_policy_severity() { # <host> <severity>
    local tmp
    tmp="$(mktemp)"
    jq --arg s "$2" '. + {pins: {severity: $s}}' "$1/.cpf/policy.json" >"$tmp"
    mv "$tmp" "$1/.cpf/policy.json"
}

node_pkg() { # <dir> <pkg> <declared> <locked> <installed>
    local h="$1" pkg="$2"
    mkdir -p "$h"
    [[ -f "$h/package.json" ]] || echo '{"private": true, "devDependencies": {}}' >"$h/package.json"
    [[ -f "$h/package-lock.json" ]] || echo '{"lockfileVersion": 3, "packages": {}}' >"$h/package-lock.json"
    local tmp
    tmp="$(mktemp)"
    jq --arg p "$pkg" --arg v "$3" '.devDependencies[$p] = $v' "$h/package.json" >"$tmp" && mv "$tmp" "$h/package.json"
    jq --arg p "node_modules/$pkg" --arg v "$4" --arg n "$pkg" --arg d "$3" \
        '.packages[$p] = {version: $v} | .packages[""].devDependencies[$n] = $d' \
        "$h/package-lock.json" >"$tmp" && mv "$tmp" "$h/package-lock.json"
    mkdir -p "$h/node_modules/$pkg"
    echo "{\"version\": \"$5\"}" >"$h/node_modules/$pkg/package.json"
    fake_tool "$h/node_modules/.bin/$pkg" "$5"
    # As npm ci leaves it: its hidden lockfile, so the toolchain-stamp gate
    # finds a current install.
    cp "$h/package-lock.json" "$h/node_modules/.package-lock.json"
}

# --- 1. The new runtime files are shellcheck-clean.
if PATH="/usr/bin:/bin:$PATH" "$SHELLCHECK" -x "$RUNTIME_SRC/pins.sh" "$RUNTIME_SRC/lib/cpf-tools.sh" \
    "$RUNTIME_SRC/lib/cpf-shellcheck.sh" >/dev/null 2>&1; then
    pass "pins.sh, cpf-tools.sh, cpf-shellcheck.sh pass shellcheck"
else
    fail "shellcheck findings in the pin code"
fi

# --- 2. No pins, but copies: every tool unpinned; check warns and exits 0.
H="$(new_host none)"
fake_tool "$BIN/prettier" 3.0.0
fake_tool "$BIN/markdownlint-cli2" 0.1.0
if [[ "$(field "$H" '[.tools[] | "\(.tool)=\(.status)"] | join(" ")')" \
    == "shellcheck=unpinned prettier=unpinned markdownlint-cli2=unpinned" ]]; then
    pass "no pins: all three tools unpinned"
else
    fail "no pins: $(field "$H" '[.tools[] | "\(.tool)=\(.status)"] | join(" ")')"
fi
if [[ "$(field "$H" '.tools[0] | "\(.source) \(.running)"')" == "PATH 0.9.0" ]]; then
    pass "unpinned shellcheck reports the PATH version that runs"
else
    fail "unpinned shellcheck: $(field "$H" '.tools[0] | "\(.source) \(.running)"')"
fi
OUT="$(pins "$H" check 2>&1)"
RC=$?
if [[ "$RC" -eq 0 ]] && grep -q 'WARN: 3 unpinned finding' <<<"$OUT"; then
    pass "check under the default severity warns and exits 0"
else
    fail "default check: rc=$RC"
fi

# --- 3. severity error: check fails.
set_policy_severity "$H" error
pins "$H" check >/dev/null 2>&1
RC=$?
if [[ "$RC" -eq 1 ]]; then
    pass "check under pins.severity error exits 1"
else
    fail "severity error: rc=$RC"
fi
if pins "$H" report >/dev/null 2>&1; then
    pass "report exits 0 even under severity error"
else
    fail "report failed under severity error"
fi

rm -f "${BIN:?}/prettier" "${BIN:?}/markdownlint-cli2"

# --- 4. .tool-versions pin with a cached, verified binary.
H="$(new_host tv)"
echo "shellcheck 0.11.0" >"$H/.tool-versions"
if [[ "$(field "$H" '.tools[0] | "\(.status) \(.source) \(.pinned) \(.running)"')" \
    == "pinned .tool-versions 0.11.0 0.11.0" ]]; then
    pass ".tool-versions pin recognized, running version matches"
else
    fail ".tool-versions: $(field "$H" '.tools[0]')"
fi

# --- 5. A .tool-versions version cpf has no checksum for is not a pin.
H="$(new_host nosum)"
# A version cpf has no built-in checksum for (0.12.0 now has one).
echo "shellcheck 0.99.0" >"$H/.tool-versions"
if [[ "$(field "$H" '.tools[0].status')" == broken ]] \
    && has_finding "$H" 'pinned in .tool-versions but unavailable' \
    && grep -q 'shellcheck-checksums' <<<"$(pins "$H" report 2>/dev/null)"; then
    pass "version without a checksum: broken pin, points at .cpf/shellcheck-checksums"
else
    fail "no-checksum version: $(field "$H" '.tools[0]')"
fi
pins "$H" check >/dev/null 2>&1
RC=$?
if [[ "$RC" -eq 1 && "$(field "$H" '.severity')" == warn ]]; then
    pass "a broken pin fails check even under severity warn"
else
    fail "broken pin under warn: rc=$RC"
fi

# --- 6. shellcheck-py in uv.lock with a .venv binary.
H="$(new_host py)"
printf '[[package]]\nname = "shellcheck-py"\nversion = "0.11.0.1"\n' >"$H/uv.lock"
fake_tool "$H/.venv/bin/shellcheck" "version: 0.11.0"
if [[ "$(field "$H" '.tools[0] | "\(.status)|\(.source)|\(.pinned)"')" \
    == "pinned|shellcheck-py (uv.lock)|0.11.0" ]]; then
    pass "shellcheck-py in uv.lock recognized as a pin"
else
    fail "shellcheck-py: $(field "$H" '.tools[0]')"
fi

# --- 7. shellcheck-py locked but neither .venv nor uv here.
rm -rf "$H/.venv"
if has_finding "$H" 'neither .venv/bin/shellcheck nor uv'; then
    pass "locked shellcheck-py without .venv or uv is a named finding"
else
    fail "missing venv not reported"
fi

# --- 8. Two pins that disagree.
H="$(new_host conflict)"
echo "shellcheck 0.11.0" >"$H/.tool-versions"
printf '[[package]]\nname = "shellcheck-py"\nversion = "0.10.0.1"\n' >"$H/uv.lock"
if has_finding "$H" '.tool-versions pins 0.11.0 but uv.lock has shellcheck-py 0.10.0.1'; then
    pass "conflicting shellcheck pins are both named"
else
    fail "conflict not reported"
fi

# --- 9. The npm shellcheck wrapper is a fake pin.
H="$(new_host wrapper)"
echo '{"private": true, "devDependencies": {"shellcheck": "4.1.0"}}' >"$H/package.json"
if has_finding "$H" 'npm shellcheck package .*pins nothing'; then
    pass "npm shellcheck wrapper reported as a fake pin"
else
    fail "npm wrapper not reported"
fi

# --- 10. Node linters: exact + locked + installed is pinned.
H="$(new_host node)"
node_pkg "$H" prettier 3.9.9 3.9.9 3.9.9
node_pkg "$H" markdownlint-cli2 0.23.3 0.23.3 0.23.3
if [[ "$(field "$H" '[.tools[1,2] | .status] | join(" ")')" == "pinned pinned" ]] \
    && ! has_finding "$H" '^(prettier|markdownlint-cli2):'; then
    pass "exact, locked, installed node linters are pinned"
else
    fail "node pinned: $(field "$H" '.tools')"
fi
node_pkg "$H" prettier 3.9.9 3.9.9 3.8.0
if has_finding "$H" '^prettier: pinned 3.9.9 but 3.8.0 is installed'; then
    pass "installed version drift is named"
else
    fail "installed drift not reported"
fi
node_pkg "$H" markdownlint-cli2 '^0.23.3' 0.23.3 0.23.3
if has_finding "$H" '^markdownlint-cli2: package.json allows a range'; then
    pass "version range is not a pin"
else
    fail "range not reported"
fi

# --- 11. Project CI files: unpinned installs found, cpf fallbacks and
# comments skipped.
H="$(new_host ci)"
cat >"$H/.gitlab-ci.yml" <<'EOF'
lint:
  script:
    # apt-get install shellcheck (comment, ignored)
    - apt-get install -y shellcheck
    - npm install -g prettier
    - apt-get install -y shellcheck # cpf: unpinned fallback
    - npm install --no-save prettier@3.9.9
EOF
CI_HITS="$(field "$H" '[.findings[] | select(.subject | startswith(".gitlab-ci.yml:")) | .subject] | join(" ")')"
if [[ "$CI_HITS" == ".gitlab-ci.yml:4 .gitlab-ci.yml:5 .gitlab-ci.yml:6" ]]; then
    pass "CI scan: apt and global npm installs and an unpinned fallback named; comment, exact pin skipped"
else
    fail "CI scan hits: '$CI_HITS'"
fi

# --- 12. cpf's own CI templates produce no CI findings for a project that
# pins its linters.
H="$(new_host templates)"
cp -R "$SCAFFOLD/github/." "$SCAFFOLD/gitlab/." "$H/"
cp "$SCAFFOLD/jenkins/Jenkinsfile" "$H/"
echo "shellcheck 0.11.0" >"$H/.tool-versions"
node_pkg "$H" prettier 3.9.9 3.9.9 3.9.9
node_pkg "$H" markdownlint-cli2 0.23.3 0.23.3 0.23.3
if [[ "$(field "$H" '[.findings[] | select(.subject | test(":[0-9]+$"))] | length')" == 0 ]]; then
    pass "scaffold CI templates pass their own scan"
else
    fail "scaffold templates flagged: $(field "$H" '[.findings[] | select(.subject | test(":[0-9]+$")) | .subject]')"
fi

# --- 13. verify.sh warns (never fails) on an unpinned linter. Only
# ShellCheck is in scope here: node linters are not installed.
H="$(new_host verify)"
TMP_POL="$(mktemp)"
jq 'del(.hooks.prettier, .hooks.markdownlint)' "$H/.cpf/policy.json" >"$TMP_POL"
mv "$TMP_POL" "$H/.cpf/policy.json"
printf '#!/bin/sh\necho hi\n' >"$H/run.sh"
git -C "$H" add -A >/dev/null
OUT="$(CLAUDE_PROJECT_DIR="$H" bash "$H/.cpf/runtime/verify.sh" --boundary ci 2>&1)"
RC=$?
if grep -q 'WARN: shellcheck is not pinned (using PATH)' <<<"$OUT" && [[ "$RC" -eq 0 ]]; then
    pass "verify.sh warns on unpinned shellcheck without failing"
else
    fail "verify.sh unpinned: rc=$RC; $(grep -i shellcheck <<<"$OUT" | head -3)"
fi
echo "shellcheck 0.11.0" >"$H/.tool-versions"
OUT="$(CLAUDE_PROJECT_DIR="$H" bash "$H/.cpf/runtime/verify.sh" --boundary ci 2>&1)"
if ! grep -q 'shellcheck is not pinned' <<<"$OUT"; then
    pass "verify.sh is quiet when shellcheck is pinned"
else
    fail "verify.sh warned on a pinned shellcheck"
fi

# --- 13b. A broken pin fails verify.sh at the ci boundary without
# running the PATH fallback; locally it warns and runs the fallback.
H="$(new_host broken-verify)"
TMP_POL="$(mktemp)"
jq 'del(.hooks.prettier, .hooks.markdownlint)' "$H/.cpf/policy.json" >"$TMP_POL"
mv "$TMP_POL" "$H/.cpf/policy.json"
printf '#!/bin/sh\necho hi\n' >"$H/run.sh"
# A version cpf has no built-in checksum for (0.12.0 now has one).
echo "shellcheck 0.99.0" >"$H/.tool-versions"
git -C "$H" add -A >/dev/null
: >"$WORKDIR/path-shellcheck.log"
OUT="$(CLAUDE_PROJECT_DIR="$H" bash "$H/.cpf/runtime/verify.sh" --boundary ci 2>&1)"
RC=$?
if [[ "$RC" -eq 2 ]] && grep -q 'FAIL: shellcheck pinned in .tool-versions but unavailable' <<<"$OUT" \
    && [[ ! -s "$WORKDIR/path-shellcheck.log" ]]; then
    pass "ci boundary: broken shellcheck pin fails, fallback not run"
else
    fail "ci broken pin: rc=$RC; $(grep -i shellcheck <<<"$OUT" | head -2)"
fi
: >"$WORKDIR/path-shellcheck.log"
OUT="$(CLAUDE_PROJECT_DIR="$H" bash "$H/.cpf/runtime/verify.sh" --boundary agent 2>&1)"
RC=$?
if [[ "$RC" -eq 2 ]] && grep -q 'FAIL: shellcheck pinned in .tool-versions but unavailable' <<<"$OUT" \
    && [[ ! -s "$WORKDIR/path-shellcheck.log" ]]; then
    pass "agent boundary: broken shellcheck pin fails too, fallback not run"
else
    fail "agent broken pin: rc=$RC; $(grep -i shellcheck <<<"$OUT" | head -2)"
fi

# --- 13c. A locked node linter that is not installed fails ci.
H="$(new_host node-missing)"
printf '# t\n' >"$H/README.md"
node_pkg "$H" prettier 3.9.9 3.9.9 3.9.9
rm -rf "$H/node_modules"
git -C "$H" add -A >/dev/null
OUT="$(CLAUDE_PROJECT_DIR="$H" bash "$H/.cpf/runtime/verify.sh" --boundary ci 2>&1)"
if grep -q 'FAIL: prettier ./package.json pins prettier 3.9.9 but it is not installed' <<<"$OUT"; then
    pass "ci boundary: declared but uninstalled prettier fails"
else
    fail "uninstalled prettier: $(grep -i prettier <<<"$OUT" | head -3)"
fi
# The fresh-worktree case: the agent and git boundaries fail as well,
# instead of passing with "files not checked". The toolchain-stamp gate
# stops them first (the checkout never synced) and names the command.
for b in agent git; do
    RC=0
    OUT="$(CLAUDE_PROJECT_DIR="$H" bash "$H/.cpf/runtime/verify.sh" --boundary "$b" 2>&1)" || RC=$?
    if [[ "$RC" -eq 2 ]] && grep -q 'FAIL: toolchain is stale (never synced in this checkout); run: .*bash .cpf/runtime/pins.sh ensure' <<<"$OUT"; then
        pass "$b boundary: declared but uninstalled prettier fails (stale toolchain) and names pins.sh ensure"
    else
        fail "$b uninstalled prettier: rc=$RC; $(grep -iE 'prettier|toolchain' <<<"$OUT" | head -2)"
    fi
done

# --- 13d. Installed in node_modules but not declared is not a pin.
H="$(new_host node-undeclared)"
printf '# t\n' >"$H/README.md"
fake_tool "$H/node_modules/.bin/prettier" "3.9.9"
git -C "$H" add README.md >/dev/null
OUT="$(CLAUDE_PROJECT_DIR="$H" bash "$H/.cpf/runtime/verify.sh" --boundary agent 2>&1)"
if grep -q 'WARN: prettier is not pinned (using node_modules, not in package.json)' <<<"$OUT"; then
    pass "undeclared node_modules install is reported as unpinned"
else
    fail "undeclared install: $(grep -i prettier <<<"$OUT" | head -3)"
fi

# --- 13e. Node root: tooling in frontend/ is found and checked there.
H="$(new_host noderoot)"
TMP_POL="$(mktemp)"
jq '. + {node: {root: "frontend"}}' "$H/.cpf/policy.json" >"$TMP_POL"
mv "$TMP_POL" "$H/.cpf/policy.json"
node_pkg "$H/frontend" prettier 3.9.9 3.9.9 3.9.9
node_pkg "$H/frontend" markdownlint-cli2 0.23.3 0.23.3 0.23.3
if [[ "$(field "$H" '[.node_root, (.tools[1,2] | .status)] | join(" ")')" == "frontend pinned pinned" ]] \
    && ! has_finding "$H" '^(prettier|markdownlint-cli2):'; then
    pass "node root frontend/: linters pinned from frontend/package-lock.json"
else
    fail "node root: $(field "$H" '{node_root, tools}')"
fi
printf '# t\n' >"$H/README.md"
git -C "$H" add README.md >/dev/null
OUT="$(CLAUDE_PROJECT_DIR="$H" bash "$H/.cpf/runtime/verify.sh" --boundary agent 2>&1)"
if ! grep -q 'prettier is not pinned\|prettier not installed' <<<"$OUT"; then
    pass "verify.sh resolves prettier from frontend/node_modules"
else
    fail "verify.sh node root: $(grep -i prettier <<<"$OUT" | head -3)"
fi

# --- 14. The policy validator accepts pins and rejects bad values.
H="$(new_host validate)"
set_policy_severity "$H" error
V="$H/.cpf/runtime/lib/cpf-policy.sh"
if bash "$V" validate "$H/.cpf/policy.json" >/dev/null 2>&1; then
    pass "policy with pins.severity error validates"
else
    fail "valid pins section rejected"
fi
set_policy_severity "$H" strict
if ! bash "$V" validate "$H/.cpf/policy.json" >/dev/null 2>&1; then
    pass "invalid pins.severity rejected"
else
    fail "invalid pins.severity accepted"
fi
set_policy_severity "$H" warn
TMP_POL="$(mktemp)"
jq '. + {node: {root: "../outside"}}' "$H/.cpf/policy.json" >"$TMP_POL"
if ! bash "$V" validate "$TMP_POL" >/dev/null 2>&1; then
    pass "node.root outside the project rejected"
else
    fail "node.root ../outside accepted"
fi
rm -f "$TMP_POL"

# --- 15. pnpm, yarn and bun: exact version, a lockfile that has it, and the
# same version installed is a pin. Each hint names the right command.
lock_line() { # <lockfile> <pkg> <version>
    case "$1" in
        pnpm-lock.yaml) printf "lockfileVersion: '9.0'\npackages:\n  %s@%s:\n    resolution: {}\n" "$2" "$3" ;;
        yarn.lock) printf '# yarn lockfile v1\n\n%s@%s:\n  version "%s"\n' "$2" "$3" "$3" ;;
        yarn-berry) printf '__metadata:\n  version: 8\n\n"%s@npm:%s":\n  version: %s\n' "$2" "$3" "$3" ;;
        bun.lock) printf '{\n  "packages": {\n    "%s": ["%s@%s", "", {}, "sha512-x"],\n  }\n}\n' "$2" "$2" "$3" ;;
    esac
}
only_prettier() { # <host>
    local tmp
    tmp="$(mktemp)"
    jq 'del(.hooks.markdownlint, .hooks.shellcheck)' "$1/.cpf/policy.json" >"$tmp" && mv "$tmp" "$1/.cpf/policy.json"
    printf '# t\n' >"$1/README.md"
}
# pm_host <name> <lock kind> <dir of package.json> <dir of lock>: prettier
# 3.9.9 pinned, locked and installed.
pm_host() {
    H="$(new_host "$1")"
    only_prettier "$H"
    LOCK="$2"
    [[ "$2" == yarn-berry ]] && LOCK=yarn.lock
    mkdir -p "$H/$3/node_modules/prettier" "$H/$4"
    echo '{"private": true, "devDependencies": {"prettier": "3.9.9"}}' >"$H/$3/package.json"
    lock_line "$2" prettier 3.9.9 >"$H/$4/$LOCK"
    echo '{"version": "3.9.9"}' >"$H/$3/node_modules/prettier/package.json"
    fake_tool "$H/$3/node_modules/.bin/prettier" 3.9.9
    if [[ "$3" != . ]]; then
        local tmp
        tmp="$(mktemp)"
        jq --arg r "$3" '. + {node: {root: $r}}' "$H/.cpf/policy.json" >"$tmp" && mv "$tmp" "$H/.cpf/policy.json"
    fi
    git -C "$H" add README.md .cpf/policy.json >/dev/null
}
row() { field "$1" '.tools[] | select(.tool == "prettier") | "\(.status)|\(.source)|\(.pinned)|\(.running)"'; }
fix_of() { field "$1" '[.findings[] | select(.subject == "prettier") | .fix] | join(";")'; }
ci_verify() { # <host>
    RC=0
    OUT="$(CLAUDE_PROJECT_DIR="$1" bash "$1/.cpf/runtime/verify.sh" --boundary ci 2>&1)" || RC=$?
}
for spec in "pnpm-lock.yaml|pnpm install --frozen-lockfile|pnpm" "yarn.lock|yarn install --frozen-lockfile|yarn" \
    "yarn-berry|yarn install --immutable|yarn" "bun.lock|bun install --frozen-lockfile|bun"; do
    IFS='|' read -r kind cmd pm <<<"$spec"
    pm_host "pm-$kind" "$kind" . .
    if [[ "$(row "$H")" == "pinned|$LOCK|3.9.9|3.9.9" ]] && pins "$H" check >/dev/null 2>&1; then
        pass "$kind: exact, locked and installed is a pin"
    else
        fail "$kind: $(row "$H"); $(field "$H" '.findings')"
    fi
    # Installed drift: verify.sh compares too, and names the command.
    echo '{"version": "3.8.0"}' >"$H/node_modules/prettier/package.json"
    ci_verify "$H"
    if [[ "$(fix_of "$H")" == "$cmd" && "$RC" -eq 2 ]] \
        && grep -qF "FAIL: prettier ./package.json pins prettier 3.9.9 but 3.8.0 is installed ($cmd)" <<<"$OUT"; then
        pass "$kind: installed drift is broken in pins.sh and verify.sh, fix: $cmd"
    else
        fail "$kind drift: rc=$RC fix=$(fix_of "$H"); $OUT"
    fi
    lock_line "$kind" prettier 3.9.90 >"$H/$LOCK"
    if has_finding "$H" "^prettier: package.json pins 3.9.9 but $LOCK does not lock it" \
        && [[ "$(fix_of "$H")" == "run $pm install and commit $LOCK" ]]; then
        pass "$kind: a lockfile without that version is broken"
    else
        fail "$kind stale lock: $(field "$H" '.findings')"
    fi
done
# A workspace package: its lockfile is at the checkout root.
for spec in "pnpm-lock.yaml|pnpm install --frozen-lockfile" "yarn.lock|yarn install --frozen-lockfile" "bun.lock|bun install --frozen-lockfile"; do
    IFS='|' read -r kind cmd <<<"$spec"
    pm_host "ws-$kind" "$kind" frontend .
    if [[ "$(row "$H")" == "pinned|$LOCK|3.9.9|3.9.9" ]]; then
        pass "$kind at the checkout root pins a workspace package's linter"
    else
        fail "$kind workspace: $(row "$H"); $(field "$H" '.findings')"
    fi
done
pm_host own-lock pnpm-lock.yaml frontend frontend
echo '{"version": "3.8.0"}' >"$H/frontend/node_modules/prettier/package.json"
if [[ "$(fix_of "$H")" == "pnpm install --frozen-lockfile --dir frontend" ]]; then
    pass "a lockfile in the node root: the command names the directory"
else
    fail "node root lock: $(fix_of "$H")"
fi
# npm workspaces hoist the install to the checkout root.
H="$(new_host npm-ws)"
only_prettier "$H"
node_pkg "$H" prettier 3.9.9 3.9.9 3.9.9
mkdir -p "$H/frontend"
mv "$H/package.json" "$H/frontend/package.json"
TMP_POL="$(mktemp)"
jq '. + {node: {root: "frontend"}}' "$H/.cpf/policy.json" >"$TMP_POL" && mv "$TMP_POL" "$H/.cpf/policy.json"
git -C "$H" add README.md >/dev/null
ci_verify "$H"
if [[ "$(row "$H")" == "pinned|package-lock.json|3.9.9|3.9.9" && "$RC" -eq 0 ]]; then
    pass "npm workspace: lockfile and hoisted install at the checkout root"
else
    fail "npm workspace: $(row "$H"); rc=$RC; $OUT"
fi

# --- 16. Installed drift with npm: verify.sh no longer uses the other
# version without a word.
H="$(new_host npm-drift)"
only_prettier "$H"
node_pkg "$H" prettier 3.9.9 3.9.9 3.8.0
git -C "$H" add README.md >/dev/null
ci_verify "$H"
if [[ "$RC" -eq 2 ]] && grep -qF 'pins prettier 3.9.9 but 3.8.0 is installed (npm ci --prefix .)' <<<"$OUT"; then
    pass "npm: installed drift fails verify.sh"
else
    fail "npm drift: rc=$RC; $OUT"
fi
printf 'not json' >"$H/node_modules/prettier/package.json"
ci_verify "$H"
if [[ "$RC" -eq 2 ]] && grep -q 'but an unknown version is installed' <<<"$OUT"; then
    pass "an unreadable installed package.json is not a match"
else
    fail "unknown installed version: rc=$RC; $OUT"
fi
printf '<<<<<<< HEAD\n{}\n' >"$H/package.json"
ci_verify "$H"
if [[ "$RC" -eq 2 ]] && grep -q 'package.json is not readable JSON' <<<"$OUT" \
    && has_finding "$H" '^prettier: package.json is not readable JSON'; then
    pass "a package.json with a merge conflict is broken, not \"not declared\""
else
    fail "unreadable package.json: rc=$RC; $OUT; $(field "$H" '.findings')"
fi

# --- 17. A linter the policy turns on, with files to check, and no copy
# anywhere is broken: the gate fails on it.
H="$(new_host nocopy)"
printf '# t\n' >"$H/README.md"
if [[ "$(field "$H" '[.tools[] | select(.tool != "shellcheck") | "\(.tool)=\(.status)"] | join(" ")')" == "prettier=broken markdownlint-cli2=broken" ]] \
    && has_finding "$H" '^prettier: no copy found, and the policy turns it on \(hooks.prettier\)' \
    && [[ "$(fix_of "$H")" == *"npm install"*"mise (optional)"*"remove hooks.prettier from .cpf/policy.json"* ]]; then
    pass "no copy of prettier and markdownlint-cli2: broken, the fix names the ways out"
else
    fail "no copy: $(field "$H" '[.tools, .findings]')"
fi
if ! pins "$H" check >/dev/null 2>&1; then
    pass "no copy fails check under severity warn"
else
    fail "no copy passed check"
fi
NOSC="$WORKDIR/bin-nosc"
mkdir -p "$NOSC"
for t in "$BIN"/*; do
    [[ "$(basename "$t")" == shellcheck ]] || ln -sf "$t" "$NOSC/$(basename "$t")"
done
printf '#!/bin/sh\necho hi\n' >"$H/run.sh"
if PATH="$NOSC" has_finding "$H" '^shellcheck: no copy found, and it has files to check'; then
    pass "no copy of shellcheck: broken"
else
    fail "no shellcheck: $(PATH="$NOSC" field "$H" '.findings')"
fi

# --- 18. An unreadable policy or a bad severity is a finding, not the
# defaults.
H="$(new_host badpolicy)"
printf '{"hooks": {' >"$H/.cpf/policy.json"
if has_finding "$H" '^.cpf/policy.json: not a JSON object' && ! pins "$H" check >/dev/null 2>&1; then
    pass "unreadable policy: broken"
else
    fail "unreadable policy: $(field "$H" '.findings')"
fi
H="$(new_host badseverity)"
set_policy_severity "$H" strict
if has_finding "$H" 'pins.severity must be warn or error \(got "strict"\)'; then
    pass "invalid pins.severity: broken, not read as warn"
else
    fail "invalid severity: $(field "$H" '.findings')"
fi

# --- 19. CI scan: bundled-linter actions, setup actions without a version,
# unversioned installs, and the templates' own fallback.
H="$(new_host ciscan)"
mkdir -p "$H/.github/workflows"
cat >"$H/.github/workflows/lint.yml" <<'EOF'
jobs:
  lint:
    steps:
      - uses: DavidAnson/markdownlint-cli2-action@v19
      - uses: actions/setup-node@v6
      - uses: actions/setup-node@v6
        with:
          node-version: 22.11.0
      - uses: actions/setup-node@v6
        with: { node-version-file: .nvmrc }
      - name: uv
        with:
          version: "0.5.0"
        uses: astral-sh/setup-uv@v7
      - uses: astral-sh/setup-uv@v7
        with:
          enable-cache: true
      - uses: opentofu/setup-opentofu@v1
        with:
          # tofu_version: 1.9.0
          tofu_wrapper: false
      - uses: 'google-github-actions/setup-gcloud@v3'
        with:
          version: latest
      - run: npm install prettier
      # - uses: actions/setup-node@v6
      - run: echo done
EOF
GOT="$(field "$H" '[.findings[] | select(.subject | startswith(".github/")) | "\(.subject | sub(".*:"; "")) \(.kind) \(.message | split(" ")[0:3] | join(" "))"] | join("; ")')"
WANT="4 unpinned runs the action's; 25 unpinned installs a linter; 5 unpinned actions/setup-node without a; 15 unpinned astral-sh/setup-uv without a; 18 unpinned opentofu/setup-opentofu without a; 22 unpinned google-github-actions/setup-gcloud without a"
if [[ "$GOT" == "$WANT" ]]; then
    pass "CI scan: linter actions, setup actions without a version, unversioned npm install"
else
    fail "CI scan: $GOT"
fi
printf '[tool.uv]\nrequired-version = "==0.5.0"\n' >"$H/pyproject.toml"
if ! has_finding "$H" 'setup-uv without a version'; then
    pass "CI scan: setup-uv with required-version in pyproject.toml is versioned"
else
    fail "CI scan: required-version ignored"
fi
# The templates' fallback line installs the newest linter only for a
# project without a pin: reported then, and only then.
H="$(new_host fallback)"
cp -R "$SCAFFOLD/github/.github" "$H/"
node_pkg "$H" prettier 3.9.9 3.9.9 3.9.9
node_pkg "$H" markdownlint-cli2 0.23.3 0.23.3 0.23.3
if [[ "$(field "$H" '[.findings[] | select(.subject | startswith(".github/"))] | length')" == 0 ]]; then
    pass "template fallback: not reported for a project that pins its linters"
else
    fail "template fallback flagged on a pinned project: $(field "$H" '.findings')"
fi
echo '{"private": true}' >"$H/package.json"
if has_finding "$H" "^.github/workflows/ci-base.yml:[0-9]+: the template's fallback installs an unpinned prettier, markdownlint-cli2"; then
    pass "template fallback: reported (unpinned) while a linter has no pin"
else
    fail "template fallback not reported: $(field "$H" '.findings')"
fi

# --- A version is digits and dots. Anything else could lead out of the cache
# (to a program the checkout brings), so it is refused, never run.
MARK="$WORKDIR/version-ran"
H="$(new_host tvpath)"
mkdir -p "$H/tools"
printf '#!/bin/sh\necho ran >>"%s"\necho "version: 0.11.0"\n' "$MARK" >"$H/tools/shellcheck"
chmod +x "$H/tools/shellcheck"
bad=""
for v in "0.11.0/../../../tvpath/tools" "0.11.0/../shellcheck-v0.11.0" "../x" "0.11" "0.11.0-rc1" "v0.11.0" "latest"; do
    echo "shellcheck $v" >"$H/.tool-versions"
    rm -f "$MARK"
    [[ "$(field "$H" '.tools[0] | "\(.status) \(.pinned)"')" == "broken " ]] \
        && has_finding "$H" 'shellcheck version is not of the form X.Y.Z' && [[ ! -e "$MARK" ]] || bad+=" $v"
done
if [[ -z "$bad" ]]; then
    pass "a .tool-versions version that is not X.Y.Z: broken pin, nothing runs"
else
    fail "accepted versions:$bad: $(field "$H" '.tools[0]')"
fi
RC=0
OUT="$(CPF_PROJECT_ROOT="$H" bash "$RUNTIME_SRC/lib/cpf-shellcheck.sh" --print-path 2>&1)" || RC=$?
if [[ "$RC" -eq 1 && "$OUT" == *"not of the form X.Y.Z"* ]]; then
    pass "cpf-shellcheck.sh refuses it by itself"
else
    fail "cpf-shellcheck.sh (rc=$RC): $OUT"
fi
printf 'shellcheck 0.11.0\r\n' >"$H/.tool-versions"
if [[ "$(field "$H" '.tools[0] | "\(.status) \(.pinned)"')" == "pinned 0.11.0" ]]; then
    pass "a version line with CRLF is still a pin"
else
    fail "CRLF .tool-versions: $(field "$H" '.tools[0]')"
fi

# --- node linters pinned below the root, and no node root in the policy.
H="$(new_host pinnedbelow)"
node_pkg "$H/web app" prettier 3.9.9 3.9.9 3.9.9
node_pkg "$H/web app" markdownlint-cli2 0.13.0 0.13.0 0.13.0
node_pkg "$H/docs" prettier 3.9.9 3.9.9 3.9.9
mkdir -p "$H/tests/fixtures/x"
cp "$H/web app/package.json" "$H/tests/fixtures/x/"
printf 'node_modules\n' >"$H/.gitignore"
echo '# x' >"$H/a.md"
echo '{}' >"$H/package.json"
fixes() { field "$1" '.findings[] | select(.subject == "prettier" or .subject == "markdownlint-cli2") | .fix'; }
if [[ "$(fixes "$H" | grep -c '^set "node": {"root":"web app"} in .cpf/policy.json (web app/package.json declares')" -eq 2 ]]; then
    pass "linters pinned in one directory below the root: the fix names it"
else
    fail "node root fix: $(fixes "$H")"
fi
jq '.node = {root: "web app"}' "$H/.cpf/policy.json" >"$WORKDIR/pj" && cp "$WORKDIR/pj" "$H/.cpf/policy.json"
if [[ "$(field "$H" '[.tools[] | select(.tool != "shellcheck") | .status] | join(" ")')" == "pinned pinned" ]]; then
    pass "and with it both are pinned"
else
    fail "with node.root: $(field "$H" .tools)"
fi
jq 'del(.node)' "$H/.cpf/policy.json" >"$WORKDIR/pj" && cp "$WORKDIR/pj" "$H/.cpf/policy.json"
node_pkg "$H/docs" markdownlint-cli2 0.13.0 0.13.0 0.13.0
if ! grep -q '^set ' <<<"$(fixes "$H")" && [[ "$(fixes "$H" | grep -c 'declared in: docs, web app)')" -eq 2 ]]; then
    pass "two such directories: both named, none chosen"
else
    fail "two node roots: $(fixes "$H")"
fi

# --- CI files of a platform the project does not use.
H="$(new_host platform)"
mkdir -p "$H/.github/workflows" "$H/ci/gitlab"
echo '      - run: npm install -g prettier' >"$H/.github/workflows/ci.yml"
echo '    - npm install -g prettier' >"$H/ci/gitlab/x.yml"
printf '    - npm install -g prettier\ninclude:\n  - local: /ci/gitlab/x.yml\n' >"$H/.gitlab-ci.yml"
echo '  sh "npm install -g prettier"' >"$H/Jenkinsfile"
ci_files() { field "$H" '[.findings[].subject | select(test(":1$"))] | sort | join(" ")'; }
for want in "github=.github/workflows/ci.yml:1" "gitlab=.gitlab-ci.yml:1 ci/gitlab/x.yml:1" "jenkins=Jenkinsfile:1" \
    "other=.github/workflows/ci.yml:1 .gitlab-ci.yml:1 Jenkinsfile:1 ci/gitlab/x.yml:1" \
    "=.github/workflows/ci.yml:1 .gitlab-ci.yml:1 Jenkinsfile:1 ci/gitlab/x.yml:1"; do
    rm -f "$H/.specforge-ci-platform"
    [[ -z "${want%%=*}" ]] || printf '%s\r\n' "${want%%=*}" >"$H/.specforge-ci-platform"
    if [[ "$(ci_files)" == "${want#*=}" ]]; then
        pass "CI files scanned, platform '${want%%=*}'"
    else
        fail "CI files, platform '${want%%=*}': $(ci_files)"
    fi
done

# A base in ci/gitlab/ that the pipeline does not include runs nowhere.
echo gitlab >"$H/.specforge-ci-platform"
ci_case() { # <label> <expected> <.gitlab-ci.yml text>
    printf '%s\n' "$3" >"$H/.gitlab-ci.yml"
    if [[ "$(ci_files)" == "$2" ]]; then pass "$1"; else fail "$1: $(ci_files)"; fi
}
ci_case "a GitLab file that is not included any more is not reported" "" $'include:\n  - local: ci/gitlab/y.yml\n  # - local: ci/gitlab/x.yml'
ci_case "one included by a pattern is" "ci/gitlab/x.yml:1" $'include:\n  - local: "/ci/gitlab/*.yml"'
printf 'include: {local: ci/gitlab/x.yml}\n' >"$H/ci/gitlab/y.yml"
ci_case "and one included by an included file" "ci/gitlab/x.yml:1" $'include:\n  - local: ci/gitlab/y.yml'
rm "$H/.gitlab-ci.yml" "$H/ci/gitlab/y.yml"
if [[ "$(ci_files)" == "ci/gitlab/x.yml:1" ]]; then pass "without a .gitlab-ci.yml every file counts"; else fail "no .gitlab-ci.yml: $(ci_files)"; fi

# --- CDPATH: cd then prints the directory into $(cd ... && pwd).
H="$(new_host cdpath)"
echo "shellcheck 0.11.0" >"$H/.tool-versions"
RC=0
OUT="$(cd "$H" && CDPATH=. bash .cpf/runtime/pins.sh report --json 2>&1)" || RC=$?
if [[ "$RC" -eq 0 && "$(jq -r '.tools[0].status' <<<"$OUT" 2>/dev/null)" == pinned ]]; then
    pass "pins.sh works with CDPATH set"
else
    fail "CDPATH (rc=$RC): $OUT"
fi

echo
echo "Results: $PASSED passed, $FAILED failed, $TOTAL total"
[[ "$FAILED" -eq 0 ]]
