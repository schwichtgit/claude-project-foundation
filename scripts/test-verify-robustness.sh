#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# Robustness of the checks runtime (verify.sh) and the git pre-commit hook:
# what was not checked never passes, and a commit is judged by what it
# contains. Tools are stubs, except git and the pinned shellcheck, so the
# suite needs no node, go, python or network; tests with a real tool run
# only where it is installed.
#
# CPF_TEST_PLUGIN=<dir> runs the suite against another copy of
# .claude-plugin (to see a test fail on an older runtime).

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
PLUGIN="${CPF_TEST_PLUGIN:-$REPO_ROOT/.claude-plugin}"
RUNTIME_SRC="$PLUGIN/scaffold/common/.cpf/runtime"
HOOK_SRC="$PLUGIN/scaffold/common/.cpf/scripts/hooks/pre-commit"
STOP_HOOK="$PLUGIN/hooks/verify-quality.sh"

PASS=0
FAIL=0
pass() {
    echo "PASS: $1"
    PASS=$((PASS + 1))
}
fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
    [[ -z "${2:-}" ]] || tail -n 14 <<<"$2" | LC_ALL=C sed 's/^/    /'
}
# want <label> <rc> [<text the output must hold>...]: on RC and OUT.
want() {
    local label="$1" rc="$2" text
    shift 2
    if [[ "$RC" -ne "$rc" ]]; then
        fail "$label (exit $RC, expected $rc)" "$OUT"
        return
    fi
    for text in "$@"; do
        if [[ "$OUT" != *"$text"* ]]; then
            fail "$label (no \"$text\")" "$OUT"
            return
        fi
    done
    pass "$label"
}
not_in_out() {
    if [[ "$OUT" == *"$2"* ]]; then fail "$1 (found \"$2\")" "$OUT"; else pass "$1"; fi
}

WORK="$(mktemp -d)"
WORK="$(cd -P "$WORK" && pwd -P)"
trap 'rm -rf "${WORK:?}"' EXIT
export TMPDIR="$WORK/tmp"
BIN="$WORK/bin"
ORIG_PATH="$PATH"
# Tests with a real tool: skipped on a developer machine without it, a
# failure in CI, where a skip would read as a pass.
skip_part() {
    if [[ -n "${CI:-}" ]]; then fail "cannot run in CI: $1"; else echo "SKIP: $1"; fi
}
mkdir -p "$TMPDIR" "$BIN" "$WORK/home"

# The tools this suite controls must not come from the machine: PATH is the
# stubs, the real git and jq, and links to the system tools without them.
SYS="$WORK/sys"
mkdir "$SYS"
for d in /usr/sbin /sbin /usr/bin /bin; do
    ln -s "$d"/* "$SYS/" 2>/dev/null || true
done
for t in go gofmt golangci-lint cargo task uv shellcheck prettier markdownlint-cli2 \
    node npm python3 ruff pytest mise git jq bash; do
    rm -f "${SYS:?}/$t"
done
for t in git jq; do
    ln -s "$(_cpf_test_real_bin "$t")" "$BIN/$t"
done
# The hook starts the runtime with the first bash on PATH: the one that
# runs this suite.
ln -s "$BASH" "$BIN/bash"
SHELLCHECK="$(cpf_test_pinned_shellcheck)" || cpf_test_skip "pinned shellcheck not available"
ln -s "$SHELLCHECK" "$BIN/shellcheck"
SYS_PATH="$BIN:$SYS"
export HOME="$WORK/home"

stub() { # <path>, body on stdin
    mkdir -p "$(dirname "$1")"
    { echo '#!/bin/bash'; cat; } >"$1"
    chmod +x "$1"
}

# A project with the runtime, the hook installed, and one commit.
# new_project <name> [policy hooks JSON]
new_project() {
    P="$WORK/$1"
    mkdir -p "$P/.cpf"
    cp -R "$RUNTIME_SRC" "$P/.cpf/runtime"
    [[ -z "${2:-}" ]] || printf '{"hooks": %s}\n' "$2" >"$P/.cpf/policy.json"
    printf 'node_modules/\n.venv/\n' >"$P/.gitignore"
    git init -q -b feat "$P"
    git -C "$P" add -A
    git -C "$P" commit -q -m "chore: base"
    cp "$HOOK_SRC" "$P/.git/hooks/pre-commit"
    chmod +x "$P/.git/hooks/pre-commit"
}
# verify <boundary> [arguments]: in $P; sets RC and OUT.
verify() {
    local b="$1"
    shift
    RC=0
    OUT="$(cd "$P" && env PATH="${TEST_PATH:-$SYS_PATH}" CLAUDE_PROJECT_DIR="$P" \
        "$BASH" "$P/.cpf/runtime/verify.sh" --boundary "$b" "$@" 2>&1 | tr -d '\000'; exit "${PIPESTATUS[0]}")" || RC=$?
}
# commit [git arguments]: a real commit in ${C:-$P}, so the hook runs in
# git's environment (GIT_INDEX_FILE, GIT_DIR).
commit() {
    RC=0
    OUT="$(cd "${C:-$P}" && PATH="${TEST_PATH:-$SYS_PATH}" git commit -m "feat: x" "$@" 2>&1)" || RC=$?
}
BAD_SH=$'#!/bin/bash\nx=$1\necho $x\n'
GOOD_SH=$'#!/bin/bash\necho "ok"\n'
OFF='"verify-quality": {"severity": "error", "orchestrator": "custom", "custom_command": "true"}'

# prettier stub: a file holding UNFORMATTED fails. Logs its argument count.
prettier_stub() {
    stub "$P/node_modules/.bin/prettier" <<'EOF'
echo "$#" >>"${CPF_TEST_LOG:-/dev/null}"
files=()
for f in "$@"; do
    case "$f" in
        --check) ;;
        --stdin-filepath) ! grep -q UNFORMATTED; exit ;;
        *) files+=("$f") ;;
    esac
done
! grep -l UNFORMATTED "${files[@]}"
EOF
}

echo "=== 1. empty arrays, 2. output that cannot be printed ==="
new_project one '{"prettier": {"include": ["**/*.md"], "severity": "error"}, '"$OFF"'}'
prettier_stub
echo "fine" >"$P/a.md"
git -C "$P" add a.md
commit
want "a correctly formatted file can be committed" 0
not_in_out "no unbound variable" "unbound variable"

new_project utf8 '{"verify-quality": {"severity": "error", "orchestrator": "custom", "custom_command": "printf '"'"'bad \\377\\376 byte\\na\\r::error::x\\n'"'"'; exit 1"}}'
# In a UTF-8 locale: BSD cut stops on the invalid bytes.
LC_ALL=en_US.UTF-8 verify agent
want "a failing tool that prints invalid UTF-8 fails the gate" 2 "Failed: 1" "::error::x"
new_project cr '{"verify-quality": {"severity": "error", "orchestrator": "custom", "custom_command": "printf '"'"'a\\r::error::x\\n'"'"'; exit 1"}}'
verify agent
if [[ "$OUT" != *"a ::error::x"* ]]; then
    fail "carriage returns are replaced in tool output" "$OUT"
else
    pass "carriage returns are replaced in tool output"
fi
# A directory whose name holds a newline and a workflow command.
new_project inject "{$OFF}"
dir=$'x\n::error::injected'
mkdir -p "$P/$dir"
printf '[tool.ruff]\n' >"$P/$dir/pyproject.toml"
echo 'x = 1' >"$P/$dir/a.py"
printf 'module x\n' >"$P/$dir/go.mod"
printf 'package x\n' >"$P/$dir/x.go"
printf '%s' "$BAD_SH" >"$P/$dir/a.sh"
git -C "$P" add -A
RC=0
OUT="$(cd "$P" && env PATH="$SYS_PATH" GITHUB_ACTIONS=true CLAUDE_PROJECT_DIR="$P" "$BASH" .cpf/runtime/verify.sh --boundary ci 2>&1)" || RC=$?
want "a directory name with a newline: the findings are reported" 2 "::group::" "injected"
if grep -E '^::' <<<"$OUT" | grep -vE '^::(group::|endgroup::$)' >/dev/null; then
    fail "a directory name can start a workflow command line" "$(grep -E '^::' <<<"$OUT")"
else
    pass "a directory name cannot start a workflow command line"
fi

echo ""
echo "=== 2. a run that does not finish fails ==="
# A runtime whose shellcheck pass dies half way, three ways.
# shellcheck disable=SC2016  # the text is code for the broken runtime
for how in 'false' 'echo "$no_such_variable"' 'kill -TERM $$'; do
    new_project "abort-${how%% *}" "{$OFF}"
    awk -v how="$how" '{ print } /^run_shellcheck_pass\(\) \{/ { print "    " how }' \
        "$RUNTIME_SRC/verify.sh" >"$P/.cpf/runtime/verify.sh"
    for b in agent git ci; do
        verify "$b"
        if [[ "$how" == kill* ]]; then
            want "$b: a killed run fails" 2 "did not finish"
        else
            want "$b: an internal error fails ($how)" 2 "internal error" "did not finish"
        fi
    done
    if [[ "$(jq -r .verdict "$P/.git/cpf-verify-report.json" 2>/dev/null)" == fail ]]; then
        pass "the record of the unfinished run says fail"
    else
        fail "the record of the unfinished run does not say fail"
    fi
done
if [[ -z "$(ls -A "$TMPDIR")" ]]; then
    pass "unfinished runs leave no temporary files"
else
    fail "temporary files left: $(ls "$TMPDIR")"
fi

stop_hook() { # <stdin JSON>
    RC=0
    OUT="$(cd "$P" && PATH="${TEST_PATH:-$SYS_PATH}" CLAUDE_PROJECT_DIR="$P" "$BASH" "$STOP_HOOK" <<<"$1" 2>&1)" || RC=$?
}
new_project shim "{$OFF}"
printf 'exit 1\n' >"$P/.cpf/runtime/verify.sh"
stop_hook '{"stop_hook_active": false}'
want "the Stop hook blocks when the runtime ends with another status" 2 "internal error"
stop_hook '{"stop_hook_active": true}'
want "and lets the next stop through" 0
# $(cat) with stdin closed waits for its own pipe: a hook would hang.
for h in protect-files validate-bash validate-pr verify-quality post-edit \
    format-changed check-upgrade toolchain-session; do
    (cd "$P" && PATH="$SYS_PATH" CLAUDE_PROJECT_DIR="$P" exec "$BASH" "$PLUGIN/hooks/$h.sh" <&- >/dev/null 2>&1) &
    pid=$!
    for ((i = 0; i < 150; i++)); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.2
    done
    if kill "$pid" 2>/dev/null; then
        fail "$h hangs with stdin closed"
    else
        pass "$h ends with stdin closed"
    fi
    wait "$pid" 2>/dev/null
done
new_project nojq "{$OFF}"
mkdir -p "$WORK/nojq"
for t in bash git dirname cat; do ln -sf "$(type -P "$t")" "$WORK/nojq/$t"; done
TEST_PATH="$WORK/nojq" verify agent
want "no jq: agent passes with a message, as documented" 0 "jq not found"
TEST_PATH="$WORK/nojq" verify ci
want "no jq: ci fails" 2 "jq not found"
stub "$WORK/nojq/jq" <<<'exit 1'
TEST_PATH="$WORK/nojq" verify ci
want "a jq that does not run (a shim without a version): ci fails and names it" 2 "jq does not run"

echo ""
echo "=== 3. task orchestrator ==="
new_project task '{"verify-quality": {"severity": "error", "orchestrator": "task"}}'
mkdir -p "$WORK/taskbin"
# shellcheck disable=SC2016  # the body of the stub
stub "$WORK/taskbin/task" <<<'[[ "$1" == lint ]]'
TEST_PATH="$WORK/taskbin:$SYS_PATH" verify agent
want "a failing task test fails the gate" 2 "FAIL: task test"
verify agent
want "no task binary: lint and tests did not run, so the gate fails" 2 "task binary not on PATH"
new_project taskwarn '{"verify-quality": {"severity": "error", "orchestrator": "task", "test_failures": "warn"}}'
TEST_PATH="$WORK/taskbin:$SYS_PATH" verify agent
want "test_failures = warn: a failing task test warns" 0 "WARN: task test"

echo ""
echo "=== 4a. a commit is judged by the staged content ==="
new_project staged "{$OFF}"
printf '%s' "$BAD_SH" >"$P/a.sh"
git -C "$P" add a.sh
printf '%s' "$GOOD_SH" >"$P/a.sh"
commit
want "bad staged, good on disk: blocked" 1 "SC2086" "a.sh"
printf '%s' "$GOOD_SH" >"$P/a.sh"
git -C "$P" add a.sh
printf '%s' "$BAD_SH" >"$P/a.sh"
commit
want "good staged, bad on disk: committed" 0
commit -a
want "git commit -a takes the file from disk: blocked" 1 "SC2086"
git -C "$P" checkout -q -- a.sh
printf '%s' "$GOOD_SH" >"$P/other.sh"
printf '%s' "$BAD_SH" >"$P/b.sh"
git -C "$P" add other.sh b.sh
commit other.sh
want "git commit <path>: another staged file is not part of the commit" 0
commit b.sh
want "git commit <path>: the named file is checked" 1 "b.sh"
if git -C "$P" worktree add -q "$WORK/linked" -b linked; then
    printf '%s' "$BAD_SH" >"$WORK/linked/w.sh"
    git -C "$WORK/linked" add w.sh
    printf '%s' "$GOOD_SH" >"$WORK/linked/w.sh"
    C="$WORK/linked" commit
    want "linked worktree: staged content is checked" 1 "w.sh"
    git -C "$WORK/linked" add w.sh
    printf '%s' "$BAD_SH" >"$WORK/linked/w.sh"
    C="$WORK/linked" commit
    want "linked worktree: good staged content is committed" 0
else
    fail "cannot add a worktree"
fi
# A sourced file only the index knows: the whole commit is there to read.
new_project sourced "{$OFF}"
printf '# shellcheck shell=bash\nexport GREETING=hi\n' >"$P/lib.sh"
# shellcheck disable=SC2016  # text of the fixture
printf '#!/bin/bash\nsource ./lib.sh\necho "$GREETING"\n' >"$P/main.sh"
git -C "$P" add -A
echo x >"$P/scratch.sh"
commit
want "shellcheck -x follows a source in the staged tree" 0
# Output names the project's path, not the temporary tree's.
new_project paths "{$OFF}"
# shellcheck disable=SC2016  # the body of the stub
stub "$P/node_modules/.bin/eslint" <<<'echo "$PWD/x.js"; exit 1'
echo '{}' >"$P/package.json"
echo 'export default []' >"$P/eslint.config.js"
git -C "$P" add -A
echo changed >>"$P/package.json"
commit
want "tool output shows project paths, not the temporary tree" 1 "$P/x.js"
if [[ -z "$(ls -A "$TMPDIR")" ]]; then
    pass "commits leave no temporary files"
else
    fail "temporary files left: $(ls "$TMPDIR")"
fi

echo ""
echo "=== 4b. staged, then deleted from disk; a path only in the index ==="
new_project deleted "{$OFF}"
printf '%s' "$BAD_SH" >"$P/gone.sh"
git -C "$P" add gone.sh
rm "${P:?}/gone.sh"
commit
want "a staged file that is gone from disk is checked" 1 "gone.sh"

new_project sparse "{$OFF}"
sha="$(printf '%s' "$BAD_SH" | git -C "$P" hash-object -w --stdin)"
git -C "$P" update-index --add --cacheinfo "100644,$sha,out/a.sh"
git -C "$P" update-index --skip-worktree out/a.sh
verify git --staged
want "a staged path outside a sparse checkout is checked" 2 "SC2086"
new_project intent "{$OFF}"
printf '%s' "$BAD_SH" >"$P/later.sh"
printf '%s' "$GOOD_SH" >"$P/now.sh"
git -C "$P" add -N later.sh
git -C "$P" add now.sh
commit
want "a file added with git add -N is not part of the commit" 0

echo ""
echo "=== 4c. renames, names, and failed reads in pre-commit ==="
KEY="AKIA""ABCDEFGHIJKLMNOP"
new_project renames "{$OFF}"
{
    printf '%s' "$GOOD_SH"
    for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo "echo \"line $i\""; done
} >"$P/old.sh"
git -C "$P" add old.sh
commit
git -C "$P" mv old.sh new.sh
# shellcheck disable=SC2016  # text of the fixture
echo 'echo $1' >>"$P/new.sh"
git -C "$P" add new.sh
commit
want "git mv plus a bad edit is checked" 1 "new.sh" "SC2086"
printf 'k = %s\n' "$KEY" >>"$P/new.sh"
git -C "$P" add new.sh
commit
want "git mv plus a secret is found" 1 "SECRET: AWS key"
new_project names "{$OFF}"
for name in "my notes.txt" "café.txt" $'new\nline.txt' "-dash.txt" "[id].tsx" ":colon.txt"; do
    printf 'k = %s\n' "$KEY" >"$P/$name"
    git -C "$P" add -A
    commit
    want "secret found in $(printf '%q' "$name")" 1 "SECRET: AWS key"
    git -C "$P" rm -q -f --cached -- "./$name"
    rm -f "${P:?}/$name"
done
echo x >"$P/clé.pem"
git -C "$P" add -A
commit
want "a forbidden file with a non-ASCII name is blocked" 1 "BLOCKED: Forbidden file: clé.pem"
git -C "$P" rm -q -f --cached "clé.pem"
rm "${P:?}/clé.pem"
# [id].tsx must be read itself, not matched as a glob against i.tsx.
printf 'k = %s\n' "$KEY" >"$P/i.tsx"
printf 'fine\n' >"$P/[id].tsx"
git --literal-pathspecs -C "$P" add "[id].tsx"
commit
want "a name with glob characters is not expanded" 0
rm "${P:?}/i.tsx"
printf 'content that will be lost\n' >"$P/lost.txt"
git -C "$P" add lost.txt
sha="$(git -C "$P" rev-parse :lost.txt)"
rm -f "$P/.git/objects/${sha:0:2}/${sha:2}"
RC=0
OUT="$(cd "$P" && PATH="$SYS_PATH" "$BASH" .git/hooks/pre-commit 2>&1)" || RC=$?
want "staged content that cannot be read fails the commit" 1 "cannot read the staged content of lost.txt"
new_project onmain "{$OFF}"
echo x >"$P/x.txt"
git -C "$P" add x.txt
git -C "$P" commit -q --no-verify -m "chore: x"
git -C "$P" branch -q -m main
git -C "$P" rm -q x.txt
commit
want "main: a commit with only a deletion is blocked" 1 "Direct commits to 'main'"
git -C "$P" checkout -q HEAD -- x.txt
git -C "$P" mv x.txt y.txt
commit
want "main: a commit with only a rename is blocked" 1 "Direct commits to 'main'"

echo ""
echo "=== 5. a policy file that cannot be used ==="
n=0
for body in '{"hooks": ' '[]' '{"hooks": []}' '{}' '' '{"hooks": {"prettier": "on"}}' \
    '{"hooks": {"prettier": {"include": "**/*.md", "severity": "error"}}}'; do
    n=$((n + 1))
    new_project "policy$n" "{}"
    printf '%s' "$body" >"$P/.cpf/policy.json"
    for b in agent git ci; do
        verify "$b"
        want "$b: policy.json holding ${body:-nothing} fails, named" 2 ".cpf/policy.json cannot be used"
    done
done

echo ""
echo "=== 6. git errors are not \"no files\" ==="
new_project index "{$OFF}"
printf '%s' "$BAD_SH" >"$P/a.sh"
git -C "$P" add a.sh
printf 'garbage garbage garbage garbage' >"$P/.git/index"
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    verify $args
    want "$args: a corrupt index fails with git's message" 2 "git cannot list the files" "index"
done
new_project owner "{$OFF}"
(
    export GIT_TEST_ASSUME_DIFFERENT_OWNER=1
    verify agent
    want "dubious ownership fails with git's message, no fallback to find" 2 "dubious ownership"
    [[ "$FAIL" -eq 0 ]]
) || FAIL=$((FAIL + 1))
P="$WORK/nogit"
mkdir -p "$P/.cpf"
cp -R "$RUNTIME_SRC" "$P/.cpf/runtime"
printf '%s' "$BAD_SH" >"$P/a.sh"
verify agent
want "a project outside git is still checked (find)" 2 "SC2086"

echo ""
echo "=== 8. eslint runs where its package is ==="
new_project mono "{$OFF}"
mkdir -p "$P/packages/a/src" "$P/packages/b"
echo '{"name": "root"}' >"$P/package.json"
echo '{"name": "a"}' >"$P/packages/a/package.json"
echo '{"name": "b"}' >"$P/packages/b/package.json"
echo 'export default []' >"$P/packages/a/eslint.config.js"
echo 'x' >"$P/packages/a/src/x.js"
echo 'y' >"$P/packages/b/y.js"
# Installed at the root (a workspace); only package a has a config.
stub "$P/node_modules/.bin/eslint" <<EOF
echo "\$PWD: \$*" >>"$WORK/eslint.log"
EOF
git -C "$P" add -A
verify ci
if grep -qx "$P/packages/a: --quiet eslint.config.js src/x.js" "$WORK/eslint.log" 2>/dev/null; then
    pass "eslint runs in the package directory with paths relative to it"
else
    fail "eslint call: $(cat "$WORK/eslint.log" 2>&1)" "$OUT"
fi
if [[ "$(wc -l <"$WORK/eslint.log" 2>/dev/null)" -eq 1 ]]; then
    pass "a package without an ESLint config is not linted"
else
    fail "eslint ran elsewhere: $(cat "$WORK/eslint.log" 2>&1)"
fi
stub "$P/node_modules/.bin/eslint" <<<'echo "x.js: error"; exit 1'
for args in "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    verify $args
    want "$args: an eslint error fails" 2 "ESLint (packages/a)"
done
rm "${P:?}/packages/a/eslint.config.js"
echo 'export default []' >"$P/eslint.config.js"
git -C "$P" add -A
verify agent
want "agent (custom orchestrator): an eslint error in a changed file fails" 2 "ESLint (packages/a)"
echo '{"hooks": {"verify-quality": {"severity": "error", "orchestrator": "none"}}}' >"$P/.cpf/policy.json"
verify agent
want "agent: an eslint error fails like at git and ci" 2 "FAIL: ESLint (.)"
rm -rf "${P:?}/node_modules"
verify ci
want "eslint configured but not installed fails, never silent" 2 "configured but not installed"
echo '{"hooks": {"verify-quality": {"severity": "error", "orchestrator": "none", "on_missing_runner": "warn"}}}' >"$P/.cpf/policy.json"
verify ci
want "on_missing_runner = warn: it warns" 0 "WARN: ESLint" "configured but not installed"

echo ""
echo "=== 9. YAML ==="
PY=""
while IFS= read -r t; do
    if [[ "$t" != */shims/* ]] && "$t" -c 'import yaml' >/dev/null 2>&1; then
        PY="$t"
        break
    fi
done < <(PATH="$ORIG_PATH" type -ap python3)
if [[ -n "$PY" ]]; then
    mkdir -p "$WORK/pybin"
    printf '#!/bin/bash\nexec "%s" "$@"\n' "$PY" >"$WORK/pybin/python3"
    chmod +x "$WORK/pybin/python3"
    new_project yaml "{$OFF}"
    printf 'a: 1\n---\nb: 2\n' >"$P/multi.yaml"
    printf 'job:\n  script: !reference [.x, script]\n' >"$P/.gitlab-ci.yml"
    mkdir -p "$P/chart/templates"
    printf 'name: x\n' >"$P/chart/Chart.yaml"
    printf '{{- if .Values.x }}\na: b\n{{- end }}\n' >"$P/chart/templates/t.yaml"
    git -C "$P" add -A
    TEST_PATH="$WORK/pybin:$SYS_PATH" verify ci
    want "several documents, !reference, and Helm templates pass" 0 "PASS: YAML syntax"
    printf 'a: [1\n' >"$P/bad.yml"
    git -C "$P" add -A
    for args in "git --staged" "ci"; do
        # shellcheck disable=SC2086  # boundary and option
        TEST_PATH="$WORK/pybin:$SYS_PATH" verify $args
        want "$args: broken YAML fails in a project without a language marker" 2 "YAML syntax" "bad.yml"
    done
else
    skip_part "no python with PyYAML for the YAML tests"
fi
mkdir -p "$WORK/nopy"
stub "$WORK/nopy/python3" <<<'exit 1'
new_project noyaml "{$OFF}"
echo 'a: 1' >"$P/a.yml"
git -C "$P" add -A
TEST_PATH="$WORK/nopy:$SYS_PATH" verify git --staged
want "YAML that cannot be checked fails with the ways out" 2 "1 YAML file(s) not checked" "hooks.yaml"
echo "{\"hooks\": {\"prettier\": {\"include\": [\"**/*.yml\"], \"severity\": \"error\"}, $OFF}}" >"$P/.cpf/policy.json"
prettier_stub
TEST_PATH="$WORK/nopy:$SYS_PATH" verify git --staged
want "YAML that prettier has parsed is not reported as unchecked" 0

echo ""
echo "=== lockfiles are the package manager's ==="
# In a subdirectory: at the root they are the toolchain's input, and the
# agent and git boundaries would ask for a sync first.
LOCKS=(web/pnpm-lock.yaml web/package-lock.json web/npm-shrinkwrap.json web/yarn.lock web/bun.lock)
new_project locks '{"prettier": {"include": ["**/*.yaml", "**/*.yml", "**/*.json", "**/*.lock"], "exclude": [".cpf/**"], "severity": "error"}, '"$OFF"'}'
prettier_stub
mkdir "$P/web"
for f in "${LOCKS[@]}"; do echo '# UNFORMATTED' >"$P/$f"; done
echo 'a: 1' >"$P/a.yml"
git -C "$P" add -A
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    TEST_PATH="$WORK/nopy:$SYS_PATH" verify $args
    want "$args: prettier does not check lockfiles" 0 "Prettier (1 file(s))"
done
for f in "${LOCKS[@]}"; do cp "$P/$f" "$P/${f#web/}"; done
git -C "$P" add -A
TEST_PATH="$WORK/nopy:$SYS_PATH" verify ci
want "ci: nor at the root" 0 "Prettier (1 file(s))"
new_project locksyaml "{$OFF}"
mkdir "$P/web"
for f in "${LOCKS[@]}"; do echo 'a: 1' >"$P/$f"; done
git -C "$P" add -A
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    TEST_PATH="$WORK/nopy:$SYS_PATH" verify $args
    want "$args: a lockfile is not unchecked YAML" 0
    not_in_out "$args: and not reported" "YAML"
done
new_project locksnamed '{"prettier": {"include": ["**/*.json", "**/pnpm-lock.yaml"], "exclude": [".cpf/**"], "severity": "error"}, '"$OFF"'}'
prettier_stub
mkdir "$P/web"
for f in "${LOCKS[@]}"; do echo '# UNFORMATTED' >"$P/$f"; done
git -C "$P" add -A
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    verify $args
    want "$args: a lockfile the include names is checked" 2 "Prettier (1 file(s))" "web/pnpm-lock.yaml"
done

echo ""
echo "=== 10. symlinks ==="
new_project links '{"prettier": {"include": ["**/*.md"], "severity": "error"}, '"$OFF"'}'
prettier_stub
echo UNFORMATTED >"$P/node_modules/real.md"
ln -s node_modules/real.md "$P/CLAUDE.md"
echo fine >"$P/AGENTS.md"
git -C "$P" add CLAUDE.md AGENTS.md
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    verify $args
    want "$args: a tracked symlink is not linted" 0 "Prettier (1 file(s))"
done

echo ""
echo "=== 11. tests that cannot run are not a pass ==="
NONE='"verify-quality": {"severity": "error", "orchestrator": "none"}'
new_project rust "{$NONE}"
printf '[package]\nname = "x"\n' >"$P/Cargo.toml"
verify agent
want "Rust without cargo fails" 2 "cargo not found"
new_project rustskip '{"verify-quality": {"severity": "error", "orchestrator": "none", "on_missing_runner": "skip"}}'
printf '[package]\nname = "x"\n' >"$P/Cargo.toml"
verify agent
want "on_missing_runner = skip: passes, with a line" 0 "SKIP: Rust" "cargo not found"
new_project py "{$NONE}"
printf '[project]\nname = "x"\n' >"$P/pyproject.toml"
echo 'def test_x(): pass' >"$P/test_x.py"
stub "$P/.venv/bin/ruff" <<<'exit 0'
TEST_PATH="$WORK/nopy:$SYS_PATH" verify agent
want "ruff resolves, pytest does not, tests exist: fails" 2 "pytest not found"
echo '{"hooks": {"verify-quality": {"severity": "error", "orchestrator": "none", "test_failures": "warn"}}}' >"$P/.cpf/policy.json"
verify agent
want "test_failures = warn: it warns" 0 "WARN: no resolver for .: pytest"
new_project pyplain "{$NONE}"
printf '[project]\nname = "x"\n' >"$P/pyproject.toml"
stub "$P/.venv/bin/ruff" <<<'exit 0'
verify agent
want "no tests and no pytest in the project: nothing missing" 0
new_project pkgjson "{$NONE}"
printf '{"scripts": {"test": "exit 1",}}\n' >"$P/package.json"
verify agent
want "a package.json with a syntax error fails" 2 "package.json (.)"

new_project testsdir "{$NONE}"
printf '[project]\nname = "x"\n' >"$P/pyproject.toml"
mkdir "$P/tests"
echo 'x = 1' >"$P/tests/helpers.py"
verify agent
want "a tests directory without pytest fails" 2 "FAIL: no resolver for .: pytest"
new_project bare "{$NONE}"
printf '[project]\nname = "x"\n' >"$P/pyproject.toml"
verify agent
want "a Python project with nothing configured: one line, no failure" 0 \
    "nothing is configured to check in . (no ruff, pytest, mypy or black)" "Warnings: 0"
new_project reqs "{$NONE}"
echo pytest >"$P/requirements.txt"
echo 'def test_x(): pass' >"$P/test_x.py"
verify agent
want "requirements.txt: tests without pytest fail" 2 "FAIL: no resolver for .: pytest"
stub "$P/.venv/bin/pytest" <<<'echo ran; exit 1'
verify agent
want "requirements.txt: pytest in .venv runs" 2 "FAIL: Pytest (.)"

echo ""
echo "=== the agent boundary lints what differs from HEAD ==="
# Logs one line per file each tool is given.
log_stub() {
    stub "$1" <<EOF
for a in "\$@"; do case "\$a" in *.py | *.js | .) echo "$2 \$a" >>"$WORK/lint.log" ;; esac; done
rc=0
for a in "\$@"; do [[ -f "\$a" ]] && grep -q BAD "\$a" && { echo "\$a: BAD"; rc=1; }; done
exit \$rc
EOF
}
for orch in '"orchestrator": "custom", "custom_command": "true"' '"orchestrator": "task"' '"orchestrator": "none"'; do
    new_project "changed$((n = n + 1))" '{"verify-quality": {"severity": "error", '"$orch"'}}'
    printf '[tool.ruff]\n' >"$P/pyproject.toml"
    echo '{"name": "x"}' >"$P/package.json"
    echo 'export default []' >"$P/eslint.config.js"
    echo 'BAD' >"$P/old.py"
    echo 'x' >"$P/a.py"
    echo 'x' >"$P/a.js"
    log_stub "$P/.venv/bin/ruff" ruff
    log_stub "$P/node_modules/.bin/eslint" eslint
    git -C "$P" add -A
    git -C "$P" commit -q --no-verify -m "chore: files"
    : >"$WORK/lint.log"
    label="${orch#*: \"}"
    label="${label%%\"*}"
    TEST_PATH="$WORK/taskbin:$SYS_PATH" verify agent
    if [[ "$label" != none ]]; then
        if [[ ! -s "$WORK/lint.log" ]]; then
            pass "$label: no change, no language lint"
        else
            fail "$label: no change, but linted: $(cat "$WORK/lint.log")" "$OUT"
        fi
    fi
    : >"$WORK/lint.log"
    echo 'BAD' >"$P/a.py"
    echo 'BAD' >"$P/staged.js"
    git -C "$P" add staged.js
    echo 'BAD' >"$P/new.py"
    TEST_PATH="$WORK/taskbin:$SYS_PATH" verify agent
    if [[ "$label" == none ]]; then
        # The walk has given both tools the whole directory.
        if [[ "$(sort "$WORK/lint.log")" == "eslint ." ]]; then
            pass "none: the walk's directories are not linted again file by file"
        else
            fail "none: linted twice: $(tr '\n' ';' <"$WORK/lint.log")" "$OUT"
        fi
    else
        want "$label: modified, staged and untracked files are linted" 2 "a.py: BAD" "new.py: BAD" "staged.js: BAD"
        not_in_out "$label: an unchanged file is not" "old.py"
    fi
done
new_project nohead "{$OFF}"
git -C "$P" update-ref -d HEAD
printf '[tool.ruff]\n' >"$P/pyproject.toml"
echo 'BAD' >"$P/a.py"
log_stub "$P/.venv/bin/ruff" ruff
verify agent
want "no commit yet: every file is linted" 2 "a.py: BAD"

echo ""
echo "=== nested projects the walk does not reach ==="
nested() { # <dir>: a package with a test script
    mkdir -p "$P/$1"
    echo '{"scripts": {"test": "true"}}' >"$P/$1/package.json"
}
new_project nested "{$NONE}"
nested a/b
nested a/fixtures/c
mkdir -p "$P/svc/py/tests" "$P/x/empty" "$P/go/m" "$P/tools/pins"
echo 'def test_x(): pass' >"$P/svc/py/tests/test_x.py"
printf '[project]\nname = "p"\n' >"$P/svc/py/pyproject.toml"
echo '{"type": "module"}' >"$P/x/empty/package.json"
printf 'module m\n' >"$P/go/m/go.mod"
printf 'package m\n' >"$P/go/m/m.go"
printf 'module pins\n' >"$P/tools/pins/go.mod"
git -C "$P" add -A
git -C "$P" commit -q --no-verify -m "chore: files"
verify agent
want "nested projects are named in one line, with the way to include them" 2 \
    "3 nested project(s) not checked: a/b, go/m, svc/py (" 'orchestrator "task" or "custom"'
for m in warn skip; do
    echo '{"hooks": {"verify-quality": {"severity": "error", "orchestrator": "none", "on_missing_runner": "'"$m"'"}}}' >"$P/.cpf/policy.json"
    verify agent
    want "on_missing_runner = $m" 0 "$(tr '[:lower:]' '[:upper:]' <<<"$m"): 3 nested project(s)"
done
new_project workspace "{$NONE}"
mkdir -p "$WORK/npmbin"
stub "$WORK/npmbin/npm" <<<'exit 0'
echo '{"scripts": {"test": "x"}, "workspaces": ["packages/*", "libs/**", "!packages/out"]}' >"$P/package.json"
nested packages/a
nested libs/x/y
TEST_PATH="$WORK/npmbin:$SYS_PATH" verify agent
want "npm workspace members are covered by the root" 0
not_in_out "and not reported" "nested project"
nested packages/out
nested packages/a/deep
TEST_PATH="$WORK/npmbin:$SYS_PATH" verify agent
want "an excluded and a deeper package are not members" 2 "2 nested project(s) not checked: packages/a/deep, packages/out ("
rm -rf "${P:?}/packages" "${P:?}/libs"
echo '{"scripts": {"test": "x"}}' >"$P/package.json"
printf 'packages:\n  # all\n  - "packages/*"\ncatalog:\n  - "other/*"\n' >"$P/pnpm-workspace.yaml"
nested packages/a
nested other/b
TEST_PATH="$WORK/npmbin:$WORK/pybin:$SYS_PATH" verify agent
want "pnpm-workspace.yaml members are covered" 2 "1 nested project(s) not checked: other/b ("
new_project cargows "{$NONE}"
mkdir -p "$P/crates/a" "$P/crates/b" "$WORK/cargobin"
printf '[workspace]\nmembers = ["crates/a"]\n' >"$P/Cargo.toml"
printf '[package]\nname = "a"\n' >"$P/crates/a/Cargo.toml"
printf '[package]\nname = "b"\n' >"$P/crates/b/Cargo.toml"
stub "$WORK/cargobin/cargo" <<EOF
[[ "\$1" == metadata ]] || exit 0
echo '{"packages": [{"id": "a", "manifest_path": "$P/crates/a/Cargo.toml"}], "workspace_members": ["a"], "workspace_default_members": ["a"]}'
EOF
TEST_PATH="$WORK/cargobin:$SYS_PATH" verify agent
want "Cargo: only what the workspace runs is covered" 2 "1 nested project(s) not checked: crates/b ("

echo ""
echo "=== 12. git and ci agree; real paths ==="
new_project parity '{"markdownlint": {"include": ["**/*.md"], "severity": "error"}, '"$OFF"'}'
# Fails docs/ files unless docs/.markdownlint.json is found next to them.
stub "$P/node_modules/.bin/markdownlint-cli2" <<'EOF'
for f in "$@"; do
    [[ "$f" == :* ]] || continue
    f="${f#:}"
    if [[ -f "$f" && ! -f "$(dirname "$f")/.markdownlint.json" ]]; then echo "$f: MD013"; exit 1; fi
    [[ -f "$f" ]] || { echo "$f: missing"; exit 1; }
    ok=1
done
[[ "${ok:-0}" -eq 1 ]]
EOF
mkdir -p "$P/docs"
echo '{}' >"$P/docs/.markdownlint.json"
echo '# x' >"$P/docs/x.md"
git -C "$P" add -A
for args in "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    verify $args
    want "$args: docs/.markdownlint.json is honoured" 0 "Markdownlint (1 file(s))"
done
echo 'dirty' >"$P/other.js"
verify git --staged
want "git, staged tree: docs/.markdownlint.json is honoured" 0 "Markdownlint (1 file(s))"

GO="$(_cpf_test_real_bin go || true)"
if [[ -n "$GO" ]] && GOROOT_BIN="$("$GO" env GOROOT 2>/dev/null)/bin" && [[ -x "$GOROOT_BIN/gofmt" ]]; then
    export GOCACHE="$WORK/gocache" GOFLAGS=-mod=mod GOTOOLCHAIN=local
    TEST_PATH="$GOROOT_BIN:$SYS_PATH"
    new_project go "{$OFF}"
    mkdir -p "$P/svc/lib"
    printf 'module example.com/svc\n\ngo 1.20\n' >"$P/svc/go.mod"
    printf 'package main\n\nimport "example.com/svc/lib"\n\nfunc main() { lib.F() }\n' >"$P/svc/main.go"
    printf 'package lib\n\nfunc F() {}\n' >"$P/svc/lib/f.go"
    git -C "$P" add -A
    commit
    want "7. a file at the root of a nested module passes go vet" 0 "PASS: go vet (svc)"
    printf '//go:build never\n\npackage only\n' >"$P/svc/only.go"
    mkdir "$P/svc/only"
    mv "$P/svc/only.go" "$P/svc/only/o.go"
    git -C "$P" add -A
    commit
    want "a package excluded by build constraints does not fail" 0
    printf 'package lib\n\nfunc F()   {}\n' >"$P/svc/lib/f.go"
    git -C "$P" add -A
    for args in "git --staged" "ci"; do
        # shellcheck disable=SC2086  # boundary and option
        verify $args
        want "$args: an unformatted .go file fails" 2 "gofmt" "svc/lib/f.go"
    done
    # The new function is only in the working tree: the commit is broken.
    printf 'package lib\n\nfunc F() {}\n' >"$P/svc/lib/f.go"
    printf 'package main\n\nimport "example.com/svc/lib"\n\nfunc main() { lib.G() }\n' >"$P/svc/main.go"
    git -C "$P" add -A
    printf 'package lib\n\nfunc F() {}\n\nfunc G() {}\n' >"$P/svc/lib/f.go"
    commit
    want "go vet sees the staged package, not the one on disk" 1 "go vet (svc)"
    git -C "$P" checkout -q -- svc/lib/f.go
    printf 'package lib\n\nfunc G() {}\n' >"$P/svc/lib/forgotten.go"
    commit
    want "a commit that needs a forgotten untracked file is blocked" 1 "go vet (svc)"
    printf '*.gen.go\n' >>"$P/.gitignore"
    mv "$P/svc/lib/forgotten.go" "$P/svc/lib/g.gen.go"
    git -C "$P" add .gitignore
    echo x >"$P/scratch.js"
    commit
    want "generated, ignored code is available in the staged tree" 0 "PASS: go vet (svc)"
    TEST_PATH=""
else
    skip_part "no go for the Go tests"
fi
new_project golangci "{$OFF}"
printf 'module x\n' >"$P/go.mod"
printf 'package x\n' >"$P/x.go"
stub "$WORK/gobin/golangci-lint" <<<'echo "golangci ran"; exit 1'
stub "$WORK/gobin/gofmt" <<<'exit 0'
# shellcheck disable=SC2016  # the body of the stub
stub "$WORK/gobin/go" <<<'[[ "$1" == list ]] && echo "$PWD"; exit 0'
for args in "agent" "git --staged" "ci"; do
    git -C "$P" add -A
    # shellcheck disable=SC2086  # boundary and option
    TEST_PATH="$WORK/gobin:$SYS_PATH" verify $args
    want "$args: a golangci-lint the project does not configure is not used" 0 "PASS: go vet (.)"
done
echo 'version: "2"' >"$P/.golangci.toml"
git -C "$P" add -A
TEST_PATH="$WORK/gobin:$SYS_PATH" verify agent
want "a configured golangci-lint runs" 2 "FAIL: golangci-lint (.)"
rm "$WORK/gobin/golangci-lint"
TEST_PATH="$WORK/gobin:$SYS_PATH" verify agent
want "configured but not installed fails; go vet still runs" 2 "golangci-lint (.): configured but not installed" "PASS: go vet (.)"
new_project nogo "{$OFF}"
printf 'module x\n' >"$P/go.mod"
printf 'package x\n' >"$P/x.go"
git -C "$P" add -A
verify ci
want "Go files without go fail, never silent" 2 "gofmt not found" "go not found" "the job's image needs the tool" "mise"

echo ""
echo "=== 13. more files than one command line holds ==="
new_project many '{"prettier": {"include": ["**/*.md"], "severity": "error"}, '"$OFF"'}'
prettier_stub
long="$(printf '%0200d' 0)"
mkdir -p "$P/$long"
(
    cd "$P/$long" || exit 1
    for ((i = 0; i < 5500; i++)); do : >"$i-$long.md"; done
)
echo UNFORMATTED >"$P/zz.md"
git -C "$P" add -A
export CPF_TEST_LOG="$WORK/many.log"
verify ci
want "5500 long names: no \"Argument list too long\", the bad file is found" 2 "Prettier (5501 file(s))" "zz.md"
if [[ "$(wc -l <"$CPF_TEST_LOG" 2>/dev/null)" -gt 1 ]]; then
    pass "the files are passed in several calls"
else
    fail "calls: $(cat "$CPF_TEST_LOG" 2>&1)"
fi
unset CPF_TEST_LOG
new_project dash "{$OFF}"
printf '%s' "$GOOD_SH" >"$P/-x.sh"
git -C "$P" add -A
verify ci
want "a file name starting with - is not an option" 0 "Shellcheck (1 file(s))"

echo ""
echo "=== a linter that is turned on but not installed ==="
new_project missing '{"prettier": {"include": ["**/*.md"], "severity": "error"}, "markdownlint": {"include": ["**/*.md"], "severity": "error"}, '"$OFF"'}'
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    verify $args
    want "$args: no files in scope, nothing to check" 0
done
echo x >"$P/a.md"
printf '%s' "$GOOD_SH" >"$P/a.sh"
git -C "$P" add -A
mkdir -p "$WORK/nosc"
for t in git jq bash; do ln -sf "$BIN/$t" "$WORK/nosc/$t"; done
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    TEST_PATH="$WORK/nosc:$SYS" verify $args
    for t in prettier markdownlint-cli2 shellcheck; do
        want "$args: $t fails with the ways out" 2 "FAIL: $t not installed; 1 file(s) not checked" \
            "install and pin it" "or turn it off" "pins.sh report"
    done
done

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
