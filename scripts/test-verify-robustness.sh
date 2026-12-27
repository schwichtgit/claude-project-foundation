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
        "$BASH" "$P/.cpf/runtime/verify.sh" --boundary "$b" "$@" 2>&1 | LC_ALL=C tr -d '\000'; exit "${PIPESTATUS[0]}")" || RC=$?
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
# A typo in the policy is no silent one; a section without a severity is fine.
new_project typo '{"shellcheck": {"severity": "eror", "inclued": ["x"]}, "verify-quality": {"severity": "error", "orchestrator": "none"}}'
for b in agent git ci; do
    verify "$b"
    want "$b: a typo in the policy warns" 0 "WARN: .cpf/policy.json has settings cpf does not know" \
        'invalid severity "eror"' 'unknown field "inclued"'
done
if [[ "$(jq -r '.gates[] | select(.id == "policy") | .verdict' "$P/.git/cpf-verify-report.json")" == warn ]]; then
    pass "and is in the record"
else
    fail "the record lacks the policy warning: $(jq -c '.gates' "$P/.git/cpf-verify-report.json")"
fi
new_project nosev '{"verify-quality": {"test_failures": "warn"}}'
verify agent
not_in_out "a section without a severity is fine" "does not know"
# A long output: the first errors and the end, and where the rest is.
new_project long '{"verify-quality": {"severity": "error", "orchestrator": "custom", "custom_command": "bash long.sh"}}'
cat >"$P/long.sh" <<'EOF'
echo "task: [lint:web] eslint ."
echo "Checked 40 files, 0 errors"
i=0; while [ "$i" -lt 30 ]; do echo "quiet $i"; i=$((i + 1)); done
echo "src/first.ts"
printf '  \033[2m3:5\033[22m  \033[31merror\033[39m  the first one  no-undef\n'
echo "app/a.py:7:1: F401 unused"
echo "app/b.sh:7:1: note: only a note"
i=0; while [ "$i" -lt 400 ]; do echo "more $i"; echo "x$i.ts(1,1): error TS1"; i=$((i + 1)); done
i=0; while [ "$i" -lt 40 ]; do echo "end $i"; i=$((i + 1)); done
exit 1
EOF
verify agent
want "a long output: its first errors, its end, and where all of it is" 2 "[... 32 line(s)]" "| src/first.ts" "the first one" \
    "app/a.py:7:1: F401" "x0.ts(1,1): error TS1" "| end 39" "all of the output: $P/.git/cpf-verify-output.agent.log"
not_in_out "and not what says that there are no errors" "0 errors"
not_in_out "nor the middle" "more 200"
n="$(grep -c '^      | ' <<<"$OUT")"
if [[ "$n" -le 51 ]]; then pass "the excerpt is bounded ($n lines)"; else fail "excerpt of $n lines"; fi
if [[ "$(grep -c . "$P/.git/cpf-verify-output.agent.log")" -eq 877 ]] && grep -q '^more 200$' "$P/.git/cpf-verify-output.agent.log"; then
    pass "the file holds all of it"
else
    fail "kept output: $(wc -l "$P/.git/cpf-verify-output.agent.log" 2>&1)"
fi
if [[ "$(jq -r '.gates[] | select(.id == "project") | .detail' "$P/.git/cpf-verify-report.json")" == *"the first one"*"end 39"* ]]; then
    pass "the record has the first error too"
else
    fail "the record lacks the first error"
fi
# "error" in the name of a test that passes or of a package is none.
cat >"$P/long.sh" <<'EOF'
i=0; while [ "$i" -lt 12 ]; do
    echo "test error::tests::test_error_$i ... ok"
    echo "   Compiling thiserror v2.0.$i"
    echo "tests/test_a.py::test_error_$i PASSED [ 10%]"
    echo "--- PASS: TestError$i (0.00s)"
    i=$((i + 1))
done
echo "=== FAILURES ==="
echo "1 failed, 2 errors, 3 passed"
echo "error[E0308]: the real one"
echo "FAILED tests/test_a.py::test_b - AssertionError: 3 tests were skipped"
echo "E   TypeError: pkg::load() error: argument not passed"
echo "Building foo v1.2.3: error: cannot find module"
echo "Downloading foo v1.2.3 failed: 404"
echo "✓ 3 passed, ✗ 1 failed"
i=0; while [ "$i" -lt 40 ]; do echo "end $i"; i=$((i + 1)); done
exit 1
EOF
verify agent
want "names of passing tests and packages are no errors" 2 "=== FAILURES ===" "1 failed, 2 errors, 3 passed" "error[E0308]: the real one" \
    "3 tests were skipped" "argument not passed" "cannot find module" "failed: 404" "✗ 1 failed"
not_in_out "a passing cargo test" "test_error_3 ... ok"
not_in_out "a package" "thiserror"
not_in_out "a passing pytest" "PASSED"
not_in_out "a passing go test" "PASS: TestError"
# Only places in files, no line that says "error": those then.
# shellcheck disable=SC2016  # expanded by the script it writes
printf 'i=0; while [ "$i" -lt 50 ]; do echo "a$i.sh:1:1: note: quote"; i=$((i + 1)); done; exit 1\n' >"$P/long.sh"
verify agent
want "places in files stand in for errors" 2 "| a0.sh:1:1" "| a9.sh:1:1" "[... 20 line(s)]" "| a49.sh:1:1"
if [[ "$(grep -c . "$P/.git/cpf-verify-output.agent.log")" -eq 51 ]]; then pass "the next run begins the file anew"; else fail "the file was not begun anew"; fi
# shellcheck disable=SC2016  # expanded by the script it writes
printf 'i=0; while [ "$i" -lt 30 ]; do echo "line $i"; i=$((i + 1)); done; exit 1\n' >"$P/long.sh"
verify agent
want "an output that fits is shown as it is" 2 "| line 0" "| line 29"
not_in_out "without a file" "all of the output"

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
want "no jq: agent fails and says how to install it" 2 "jq not found" "brew install jq"
TEST_PATH="$WORK/nojq" verify ci
want "no jq: ci fails" 2 "jq not found"
stub "$WORK/nojq/jq" <<<'exit 1'
TEST_PATH="$WORK/nojq" verify ci
want "a jq that does not run: ci fails and names it" 2 "jq does not run"
stub "$WORK/nojq/jq" <<<'echo "mise ERROR No version is set for shim: jq" >&2; exit 1'
for b in agent git ci; do
    TEST_PATH="$WORK/nojq:$SYS" verify "$b"
    want "$b: a shim without a version says so" 2 "no jq version is set here" "mise use -g jq"
done
# mise was told to ignore the config: it does not say "not trusted" then.
mkdir -p "$WORK/ignored/mise/shims"
cp "$WORK/nojq/jq" "$WORK/ignored/mise/shims/jq"
printf '[tools]\njq = "1.8.1"\n' >"$P/mise.toml"
TEST_PATH="$WORK/ignored/mise/shims:$WORK/nojq:$SYS" verify agent
want "a mise config with jq that mise does not use: mise trust" 2 "no jq version is set here" "run: cd $P && mise trust $P/mise.toml && mise install"
printf '[tools]\n' >"$P/mise.toml"
stub "$WORK/nojq/jq" <<<"echo 'mise ERROR Config files in $P/mise.toml are not trusted.' >&2; exit 1"
for b in agent git ci; do
    TEST_PATH="$WORK/nojq:$SYS" verify "$b"
    want "$b: jq from an untrusted mise config names mise trust" 2 "cpf: mise does not trust $P/mise.toml; run: mise trust $P/mise.toml"
    not_in_out "$b: and is no internal error" "internal error"
done
TEST_PATH="$WORK/nojq:$SYS" stop_hook '{"stop_hook_active": false}'
want "the Stop hook blocks without a jq that runs" 2 "mise trust"
TEST_PATH="$WORK/nojq:$SYS" stop_hook '{"last_assistant_message": "\"stop_hook_active\": true", "stop_hook_active" : false}'
want "also when the message quotes the field" 2 "mise trust"
TEST_PATH="$WORK/nojq:$SYS" stop_hook '{"stop_hook_active": true}'
want "but only once" 0

echo ""
echo "=== 2b. a linter that cannot start is a missing tool ==="
# As npm installs it, without node; and with a PATH node that is a shim.
new_project nonode "{$OFF, \"prettier\": {\"include\": [\"**/*.md\"], \"severity\": \"warning\"}, \"markdownlint\": {\"include\": [\"**/*.md\"]}}"
mkdir -p "$P/node_modules/.bin"
for t in prettier markdownlint-cli2 eslint tsc; do
    printf '#!/usr/bin/env node\nconsole.log(1)\n' >"$P/node_modules/.bin/$t"
    chmod +x "$P/node_modules/.bin/$t"
done
echo '# a' >"$P/a.md"
git -C "$P" add -A
for b in agent git ci; do
    a=()
    [[ "$b" != git ]] || a=(--staged)
    verify "$b" ${a[@]+"${a[@]}"}
    want "$b: no node" 2 "FAIL: prettier cannot start" "FAIL: markdownlint-cli2 cannot start" "1 file(s) not checked"
    not_in_out "$b: which is no finding in a file" "not formatted"
done
stub "$WORK/nodeshim/node" <<<'echo "mise ERROR No version is set for shim: node" >&2; exit 1'
TEST_PATH="$WORK/nodeshim:$SYS_PATH" verify ci
want "a node shim without a version" 2 "FAIL: prettier cannot start: mise ERROR No version"
# shellcheck disable=SC2016  # the text of a script
stub "$WORK/nodereal/node" <<<'[[ "$2" != --version ]] || exit 0; echo "[warn] a.md"; exit 1'
TEST_PATH="$WORK/nodereal:$SYS_PATH" verify ci
want "a linter that starts still reports its findings" 2 "WARN: prettier: files not formatted" "markdownlint reported issues"
new_project noeslint "{\"verify-quality\": {\"severity\": \"error\", \"orchestrator\": \"none\", \"on_missing_runner\": \"warn\"}}"
mkdir -p "$P/node_modules"
cp -R "$WORK/nonode/node_modules/.bin" "$P/node_modules/.bin"
echo '{"name": "x"}' >"$P/package.json"
echo '{}' >"$P/tsconfig.json"
echo 'export default []' >"$P/eslint.config.mjs"
echo 'x' >"$P/a.js"
git -C "$P" add -A
verify agent
want "ESLint and TypeScript without node follow on_missing_runner" 0 "WARN: ESLint (.): the linter cannot start" "WARN: TypeScript (.): node not found"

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
want "agent: an eslint error fails like at git and ci" 2 "FAIL: ESLint (packages/a)"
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
echo "=== cpf's own files are never linted ==="
# At the top and in a cpf project below it, also when the policy names them.
new_project own '{"prettier": {"include": ["**/*.md", "**/*.json", ".cpf/**"], "severity": "error"},
    "shellcheck": {"include": ["**/*.sh", "**/.cpf/**/*.sh"], "exclude": []}, '"$OFF"'}'
prettier_stub
mkdir -p "$P/app"
cp -R "$P/.cpf" "$P/app/"
for d in "$P/.cpf" "$P/app/.cpf"; do
    for f in runtime/x scripts/x upstream-cache/.cpf/runtime/x pending/ci/x; do
        mkdir -p "$d/${f%/*}"
        printf '%s' "$BAD_SH" >"$d/$f.sh"
        echo UNFORMATTED >"$d/$f.md"
    done
done
verify agent
want "agent: not the files of cpf, at the top or in app/" 0
git -C "$P" add -A
verify git --staged
want "git: the same" 0
commit
want "and they can be committed" 0
verify ci
want "ci: the same" 0
mkdir -p "$P/app/runtime"
printf '%s' "$BAD_SH" >"$P/app/runtime/own.sh"
git -C "$P" add -A
verify ci
want "a directory of the project with such a name is checked" 2 "app/runtime/own.sh"
not_in_out "and it is the only finding" "/x.sh"
rm -r "$P/app/runtime"
for d in "" app/; do
    cp "$P/${d}.cpf/policy.json" "$WORK/policy.keep"
    jq '._comment = "UNFORMATTED"' "$WORK/policy.keep" >"$P/${d}.cpf/policy.json"
    git -C "$P" add -A
    verify ci
    want "${d}.cpf/policy.json is the project's and is checked" 2 "${d}.cpf/policy.json"
    cp "$WORK/policy.keep" "$P/${d}.cpf/policy.json"
done
# The repository cpf is developed in: .cpf/runtime is a link to its source.
new_project source "{$OFF}"
mkdir -p "$P/src/common/.cpf/scripts"
mv "$P/.cpf/runtime" "$P/src/common/.cpf/runtime"
ln -s ../src/common/.cpf/runtime "$P/.cpf/runtime"
printf '%s' "$BAD_SH" >"$P/src/common/.cpf/scripts/x.sh"
printf '%s' "$BAD_SH" >"$P/src/common/.cpf/runtime/x.sh"
git -C "$P" add -A
verify ci
want "the source behind a linked .cpf/runtime is checked" 2 "common/.cpf/scripts/x.sh" "common/.cpf/runtime/x.sh"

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
    "no tests or type checks are configured in . (no pytest or mypy)" "Warnings: 0"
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
    if [[ ! -s "$WORK/lint.log" ]]; then
        pass "$label: no change, no language lint"
    else
        fail "$label: no change, but linted: $(cat "$WORK/lint.log")" "$OUT"
    fi
    : >"$WORK/lint.log"
    echo 'BAD' >"$P/a.py"
    echo 'BAD' >"$P/staged.js"
    git -C "$P" add staged.js
    echo 'BAD' >"$P/new.py"
    TEST_PATH="$WORK/taskbin:$SYS_PATH" verify agent
    want "$label: modified, staged and untracked files are linted" 2 "a.py: BAD" "new.py: BAD" "staged.js: BAD"
    not_in_out "$label: an unchanged file is not" "old.py"
    if [[ "$(grep -c '^eslint' "$WORK/lint.log")" -eq 1 ]]; then
        pass "$label: a file is linted once"
    else
        fail "$label: linted twice: $(tr '\n' ';' <"$WORK/lint.log")" "$OUT"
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
want "Go files without go fail, never silent" 2 "gofmt not found" "go not found" "what a mise config pins: add the tool there" "mise"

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
echo "=== a Python tool counts as used only where the project has it ==="
# uv, as it behaves without the tool: "Failed to spawn", or the tool from
# PATH. A file $P/.uvenv/<tool> stands for the environment uv makes.
# shellcheck disable=SC2016  # the body of the stub
stub "$WORK/uvbin/uv" <<'EOF'
echo "uv $*" >>"$CPF_TEST_LOG"
[[ "$1 $2 $3" == "run --frozen --project" ]] || exit 0
export VIRTUAL_ENV="$4/.uvenv"
shift 4
export PATH="$VIRTUAL_ENV/bin:$PATH"
command -v "$1" >/dev/null || { echo "error: Failed to spawn: $1" >&2; exit 2; }
exec "$@"
EOF
stub "$WORK/uvbin/ruff" <<<'echo "ruff from PATH"; exit 1'
stub "$WORK/uvbin/pytest" <<<'echo "pytest from PATH"; exit 1'
export CPF_TEST_LOG="$WORK/uv.log"
# With a .venv, which the uv stub calls current: the agent and git boundaries
# would ask for a sync first.
uv_project() { # <name> <pyproject text> [<locked package>]
    new_project "$1" "{$NONE}"
    mkdir "$P/svc"
    printf '[project]\nname = "x"\n%s\n' "$2" >"$P/svc/pyproject.toml"
    printf 'version = 1\n' >"$P/svc/uv.lock"
    [[ -z "${3:-}" ]] || printf '\n[[package]]\nname = "%s"\nversion = "1.0.0"\n' "$3" >>"$P/svc/uv.lock"
    echo 'import os' >"$P/svc/a.py"
    mkdir "$P/svc/.venv"
    echo "home = /x" >"$P/svc/.venv/pyvenv.cfg"
    git -C "$P" add -A
}
uv_project uvplain 'dependencies = []'
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    TEST_PATH="$WORK/uvbin:$SYS_PATH" verify $args
    want "$args: a uv project without ruff and pytest passes, whatever is on PATH" 0 "Failed: 0"
    not_in_out "$args: and no copy from PATH runs" "from PATH"
done
uv_project uvlocked 'dependencies = []' ruff
stub "$P/svc/.uvenv/bin/ruff" <<<'echo "ruff from the lock"; exit 1'
echo '.uvenv' >>"$P/.gitignore"
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    TEST_PATH="$WORK/uvbin:$SYS_PATH" verify $args
    want "$args: a ruff that uv.lock lists runs through uv" 2 "FAIL: Ruff lint (svc)" "ruff from the lock"
done
# Locked for an extra: uv does not install it, and would run the PATH copy.
rm -rf "${P:?}/svc/.uvenv"
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    TEST_PATH="$WORK/uvbin:$SYS_PATH" verify $args
    want "$args: locked but not installed by uv: fails, not the PATH copy" 2 \
        "ruff not found: svc/uv.lock lists it, but it is not installed in svc/.venv; 1 file(s) not checked" \
        "run: (cd svc && uv sync --frozen --inexact)"
    not_in_out "$args: and no copy from PATH runs" "from PATH"
done
# The cause and the command, by what is there. The ci boundary has no toolchain
# gate before it.
rm -rf "$P/svc/.venv"
TEST_PATH="$WORK/uvbin:$SYS_PATH" verify ci
want "no .venv: named" 2 "ruff not found: there is no svc/.venv (svc/uv.lock lists it); 1 file(s)" "run: (cd svc && uv sync --frozen --inexact)"
NOUV="$WORK/nouv"
mkdir -p "$NOUV"
TEST_PATH="$NOUV:$SYS_PATH" verify ci
want "no uv: named" 2 "there is no svc/.venv (svc/uv.lock lists it); uv is not installed"
mkdir "$P/svc/.venv"
holder() { # <label> <the project's part of uv.lock> <cause> <command>
    printf 'version = 1\n\n[[package]]\nname = "ruff"\nversion = "1.0.0"\n\n%s\n' "$2" >"$P/svc/uv.lock"
    TEST_PATH="$WORK/uvbin:$SYS_PATH" verify ci
    want "$1" 2 "ruff not found: svc/uv.lock $3 svc/.venv; 1 file(s)" "run: (cd svc && $4)"
}
X=$'[[package]]\nname = "x"\nversion = "0"\nsource = { virtual = "." }\n'
# What the metadata says is not where it is installed from.
META=$'\n\n[package.metadata]\nrequires-dist = [{ name = "ruff", marker = "extra == '"'no'"'" }]'
holder "in an extra" "$X"$'\n[package.optional-dependencies]\ndocs = [\n    { name = "furo" },\n]\nqa = [\n    { name = "ruff" },\n]'"$META" \
    'has it in the extra "qa", which is not installed in' "uv sync --frozen --inexact --extra qa"
holder "in a group" "$X"$'\n[package.dev-dependencies]\nlint = [{ name = "ruff" }]' \
    'has it in the group "lint", which is not installed in' "uv sync --frozen --inexact --group lint"
holder "in a group of a root without [project]" $'[manifest.dependency-groups]\nlint = [{ name = "ruff", specifier = "==1" }]' \
    'has it in the group "lint", which is not installed in' "uv sync --frozen --inexact --group lint"
holder "in a workspace member" "$X"$'\n[[package]]\nname = "m"\nversion = "0"\nsource = { editable = "m" }\n\n[package.dev-dependencies]\ndev = [{ name = "ruff" }]' \
    'has it in the group "dev" of m, which is not installed in' "uv sync --frozen --inexact --package m --group dev"
holder "a dependency" "$X"$'dependencies = [\n    { name = "ruff" },\n]' \
    'lists it, but it is not installed in' "uv sync --frozen --inexact"
new_project uvnolock "{$NONE}"
printf '[project]\nname = "x"\n[tool.ruff]\n' >"$P/pyproject.toml"
echo 'import os' >"$P/a.py"
git -C "$P" add -A
TEST_PATH="$WORK/uvbin:$SYS_PATH" verify git --staged
want "no .venv and no uv.lock: named" 2 "ruff not found: there is no .venv and no uv.lock; 1 file(s)" "    run: uv add --dev ruff, or set"
rm "$P/pyproject.toml"
echo 'ruff==1.0.0' >"$P/requirements.txt"
git -C "$P" add -A
TEST_PATH="$WORK/uvbin:$SYS_PATH" verify git --staged
want "only a requirements.txt: pip" 2 "run: python3 -m venv .venv && .venv/bin/pip install -r requirements.txt, or set"

uv_project uvconfigured "$(printf 'dependencies = []\n[tool.ruff]')"
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    TEST_PATH="$WORK/uvbin:$SYS_PATH" verify $args
    want "$args: configured but not in the lock follows on_missing_runner" 2 \
        "Ruff lint (svc): ruff not found: svc/uv.lock does not list it" "(cd svc && uv add --dev ruff)"
done
echo '{"hooks": {"verify-quality": {"severity": "error", "orchestrator": "none", "on_missing_runner": "skip"}}}' >"$P/.cpf/policy.json"
TEST_PATH="$WORK/uvbin:$SYS_PATH" verify ci
want "on_missing_runner = skip: passes, with a line" 0 "SKIP: Ruff lint (svc)"
unset CPF_TEST_LOG

echo ""
echo "=== services: requirements.txt, a tool at the root, opt-outs ==="
new_project reqsvc "{$NONE}"
mkdir -p "$P/svc" "$P/docs" "$P/lib"
echo 'ruff==0.9.0' >"$P/svc/requirements.txt"
echo 'BAD' >"$P/svc/a.py"
log_stub "$P/svc/.venv/bin/ruff" ruff
git -C "$P" add -A
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    verify $args
    want "$args: a service with only a requirements.txt is linted" 2 "FAIL: Ruff lint (svc)" "a.py: BAD"
done
rm -rf "${P:?}/svc"
# The files of a project without the tool go to the nearest parent that has it.
printf '[tool.ruff]\n' >"$P/pyproject.toml"
log_stub "$P/.venv/bin/ruff" ruff
echo sphinx >"$P/docs/requirements.txt"
printf '[project]\nname = "lib"\n' >"$P/lib/pyproject.toml"
echo 'BAD' >"$P/docs/conf.py"
echo 'BAD' >"$P/lib/a.py"
git -C "$P" add -A
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    verify $args
    want "$args: the root's ruff checks projects without one" 2 "FAIL: Ruff lint (docs)" "FAIL: Ruff lint (lib)"
done
printf '[project]\nname = "lib"\n\n[tool.cpf.hooks]\nskip = [\n  "ruff", # generated\n]\n' >"$P/lib/pyproject.toml"
rm -rf "${P:?}/docs"
git -C "$P" add -A
verify ci
want "an opt-out over several lines holds" 0 "SKIP: opted out (ruff, lib)"

new_project optout "{$NONE}"
mkdir -p "$P/a/b" "$P/c/d" "$P/e/f"
printf '[project]\nname = "x"\n[tool.cpf.hooks]\nskip = ["pytest"]\n' >"$P/a/b/pyproject.toml"
printf '[project]\nname = "x"\n# no pytest here yet\ndependencies = [] # nor "pytest"\n' >"$P/c/d/pyproject.toml"
verify agent
want "a nested project that opts out of pytest, or only mentions it, is not reported" 0
not_in_out "and there is no line about it" "nested project"
printf '[project]\nname = "x"\ndependencies = ["a # b", "pytest>=8"]\n' >"$P/e/f/pyproject.toml"
verify agent
want "one that depends on pytest is" 2 "1 nested project(s) not checked: e/f ("

echo ""
echo "=== black: the project's own excludes ==="
# black: --include walks the directory without the project's excludes; a file
# named on the command line is always checked.
black_stub() {
    stub "$1" <<'EOF'
files=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --check) ;;
        --include)
            while IFS= read -r f; do
                [[ "$f" != ./migrations/* && "${f#.}" =~ $2 ]] && files+=("$f")
            done < <(find . -name '*.py')
            shift
            ;;
        .) ;;
        *) files+=("$1") ;;
    esac
    shift
done
[[ "${#files[@]}" -gt 0 ]] || exit 0
! grep -l UNFORMATTED "${files[@]}"
EOF
}
new_project black "{$NONE}"
mkdir -p "$P/svc/migrations" "$P/svc/app"
printf '[tool.black]\nextend-exclude = "migrations"\n' >"$P/svc/pyproject.toml"
echo UNFORMATTED >"$P/svc/migrations/m.py"
echo fine >"$P/svc/app/a (1)+[x].py"
echo UNFORMATTED >"$P/svc/app/.hidden.txt"
black_stub "$P/svc/.venv/bin/black"
git -C "$P" add -A
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    verify $args
    want "$args: a file black excludes is not checked" 0 "PASS: Black (svc)"
done
echo UNFORMATTED >"$P/svc/app/a (1)+[x].py"
echo UNFORMATTED >"$P/svc/app/not staged.py"
git -C "$P" add "svc/app/a (1)+[x].py"
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    verify $args
    want "$args: another file is" 2 "FAIL: Black (svc)" "app/a (1)+[x].py"
    not_in_out "$args: the excluded one is not named" "migrations"
    [[ "$args" == agent ]] || not_in_out "$args: nor a file that is not in scope" "not staged.py"
done

echo ""
echo "=== the walk leaves out what git ignores, dependencies and fixtures ==="
new_project ignored "{$NONE}"
mkdir -p "$P/dist" "$P/vendor" "$P/testdata" "$P/fixtures" "$P/app" "$WORK/failnpm"
echo 'dist/' >>"$P/.gitignore"
for d in dist vendor testdata fixtures; do echo '{"scripts": {"test": "x"}}' >"$P/$d/package.json"; done
# shellcheck disable=SC2016  # the body of the stub
stub "$WORK/failnpm/npm" <<<'echo "npm in $PWD"; exit 1'
TEST_PATH="$WORK/failnpm:$SYS_PATH" verify agent
want "dist/ (ignored), vendor/, testdata/ and fixtures/ are not projects" 0 "No recognized project type"
echo '{"scripts": {"test": "x"}}' >"$P/app/package.json"
TEST_PATH="$WORK/failnpm:$SYS_PATH" verify agent
want "an untracked project that is not ignored is walked" 2 "FAIL: Tests (app)" "npm in $P/app"

echo ""
echo "=== npm and cargo ==="
new_project nonpm "{$NONE}"
echo '{"scripts": {"test": "x"}}' >"$P/package.json"
verify agent
want "tests without npm fail, named" 2 "Tests (.): npm not found; npm test did not run"
echo '{"hooks": {"verify-quality": {"severity": "error", "orchestrator": "none", "on_missing_runner": "skip"}}}' >"$P/.cpf/policy.json"
verify agent
want "on_missing_runner = skip holds for npm" 0 "SKIP: Tests (.): npm not found"
new_project cargodir "{$NONE}"
mkdir "$P/rs"
printf '[package]\nname = "x"\n' >"$P/rs/Cargo.toml"
# shellcheck disable=SC2016  # the body of the stub
stub "$WORK/cargopwd/cargo" <<<'echo "cargo $* in $PWD"; exit 1'
TEST_PATH="$WORK/cargopwd:$SYS_PATH" verify agent
want "cargo runs in the service's directory" 2 "cargo check in $P/rs" \
    "cargo clippy -- -D warnings in $P/rs" "cargo test in $P/rs"

echo ""
echo "=== an ESLint config without its own package.json ==="
new_project eslintdir "{$NONE}"
mkdir -p "$P/web/src" "$P/old"
echo '{"name": "root"}' >"$P/package.json"
echo '[]' >"$P/web/eslint.config.js"
echo x >"$P/web/src/a.js"
echo '{}' >"$P/old/.eslintrc.json"
echo x >"$P/old/b.js"
echo x >"$P/plain.js"
# shellcheck disable=SC2016  # the body of the stub
stub "$P/node_modules/.bin/eslint" <<<'echo "$PWD: $*"; exit 1'
git -C "$P" add -A
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    verify $args
    want "$args: ESLint runs where the config is" 2 "$P/web: --quiet eslint.config.js src/a.js" "$P/old: --quiet b.js"
    not_in_out "$args: not where there is none" "plain.js"
done
# One .eslintrc above another: eslint combines them, from the package.
echo '{}' >"$P/.eslintrc.json"
rm "$P/web/eslint.config.js"
git -C "$P" add -A
verify ci
want "nested .eslintrc files stay one run, in the package" 2 "$P: --quiet old/b.js plain.js web/src/a.js"

echo ""
echo "=== YAML that prettier ignores is still parsed ==="
new_project yamlignore '{"prettier": {"include": ["**/*.yml"], "severity": "error"}, '"$OFF"'}'
# prettier: 2 for a file that does not parse, 1 for one that is not formatted;
# without --ignore-path it skips what .prettierignore names.
# shellcheck disable=SC2016  # the body of the stub
stub "$P/node_modules/.bin/prettier" <<'EOF'
skip=1 rc=0
for f in "$@"; do
    case "$f" in --ignore-path) skip=0 ;; -*) continue ;; esac
    [[ -f "$f" ]] || continue
    [[ "$skip" -eq 1 ]] && grep -qxF "$f" .prettierignore && continue
    if grep -q BROKEN "$f"; then echo "[error] $f: SyntaxError"; rc=2; fi
    if [[ "$rc" -eq 0 ]] && grep -q UNFORMATTED "$f"; then rc=1; fi
done
exit "$rc"
EOF
printf 'bad.yml\nugly.yml\n' >"$P/.prettierignore"
echo 'a: UNFORMATTED' >"$P/ugly.yml"
echo 'a: 1' >"$P/a.yml"
git -C "$P" add -A
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    TEST_PATH="$WORK/nopy:$SYS_PATH" verify $args
    want "$args: an ignored file that only is not formatted passes" 0 "PASS: YAML syntax"
done
echo 'a: BROKEN' >"$P/bad.yml"
git -C "$P" add -A
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    TEST_PATH="$WORK/nopy:$SYS_PATH" verify $args
    want "$args: a broken file that prettier ignores fails" 2 "FAIL: YAML syntax" "bad.yml: SyntaxError"
done

echo ""
echo "=== globs that match nothing are not silent ==="
new_project braces '{"prettier": {"include": ["**/*.{md,{yml,json5}}"], "severity": "error"}, '"$OFF"'}'
prettier_stub
echo UNFORMATTED >"$P/a.md"
git -C "$P" add -A
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    verify $args
    want "$args: a brace glob selects its files" 2 "Prettier (1 file(s))" "a.md"
done
new_project range '{"prettier": {"include": ["v{1..3}/*.md"], "severity": "error"}, '"$OFF"'}'
for args in "agent" "git --staged" "ci"; do
    # shellcheck disable=SC2086  # boundary and option
    verify $args
    want "$args: a glob with a range is refused by name" 2 "policy.json cannot be used" 'unsupported braces in "v{1..3}/*.md"'
done
S='"severity": "error", "include": ["**/*.nothing"]'
new_project zero "{\"prettier\": {$S}, \"markdownlint\": {$S}, \"eslint\": {$S}, \"ruff\": {$S}, \"black\": {$S}, \"go\": {$S}, \"yaml\": {$S}, $OFF}"
for args in "agent" "ci"; do
    verify "$args"
    want "$args: linters without files say so" 0 "Prettier (0 files; check include and exclude of hooks.prettier" "Markdownlint (0 files"
done
want "ci: the language linters the policy names too" 0 "ESLint (0 files" "Ruff (0 files" "Black (0 files" "Go (0 files" "YAML (0 files"
echo x >"$P/a.txt"
git -C "$P" add -A
verify git --staged
want "a commit without such files passes" 0
not_in_out "and says nothing" "(0 files"

echo ""
echo "=== a process a command leaves behind does not hold the gate ==="
new_project background '{"verify-quality": {"severity": "error", "orchestrator": "custom", "custom_command": "echo started; sleep 30 & echo $! >pid; false"}}'
T0="$SECONDS"
verify agent
T1=$((SECONDS - T0))
want "the command's own result and output count" 2 "FAIL: custom_command" "| started"
if [[ "$T1" -lt 15 ]]; then
    pass "the gate does not wait for a background process"
else
    fail "the gate took $T1 s"
fi
kill "$(cat "$P/pid")" 2>/dev/null

new_project cdpath "{$OFF}"
RC=0
OUT="$(cd "$P" && env PATH="$SYS_PATH" CDPATH=. "$BASH" .cpf/runtime/verify.sh --boundary ci 2>&1)" || RC=$?
want "an exported CDPATH changes nothing" 0 "Failed: 0"

echo ""
echo "=== a change that decides the verdict on unchanged files ==="
# Every tool with one committed file, so a tool that lists files checks files
# that did not change. In app/: at the root, lockfiles are the toolchain's.
new_project config '{"prettier": {"include": ["**/*.json5"], "severity": "error"}, "markdownlint": {"include": ["**/*.md"], "severity": "error"}, "yaml": {"severity": "error"}, '"$OFF"'}'
mkdir -p "$P/app/sub"
printf '[project]\nname = "app"\ndependencies = [\n  "requests>=2",\n]\n\n[tool.ruff]\nline-length = 100\n\n[tool.pytest.ini_options]\naddopts = "-q"\n' >"$P/app/pyproject.toml"
printf 'version = 1\n\n[[package]]\nname = "requests"\nversion = "2.0.0"\n\n[[package]]\nname = "ruff"\nversion = "0.9.0"\n' >"$P/app/uv.lock"
# An environment newer than every lockfile these cases write: the toolchain gate,
# which comes first, has nothing to say.
mkdir -p "$P/app/.venv"
touch -t 203001010000 "$P/app/.venv/pyvenv.cfg"
echo '{"name": "app", "version": "1.0.0", "scripts": {"build": "x"}, "devDependencies": {"eslint": "9.0.0", "prettier": "3.0.0"}}' >"$P/app/package.json"
printf 'lockfileVersion: "9.0"\npackages:\n  lodash@4.0.0:\n    resolution: {}\n    engines: {}\n    x: 1\n  prettier@3.0.0:\n    resolution: {}\n' >"$P/app/pnpm-lock.yaml"
echo '[]' >"$P/app/eslint.config.js"
printf 'module app\n' >"$P/app/go.mod"
printf 'package app\n' | tee "$P/app/x.go" >"$P/app/y.go"
printf '%s' "$GOOD_SH" >"$P/app/x.sh"
for f in x.py x.js x.md x.json5 x.yml; do echo BAD >"$P/app/$f"; done
log_stub "$P/app/.venv/bin/ruff" ruff
log_stub "$P/node_modules/.bin/eslint" eslint
log_stub "$P/node_modules/.bin/markdownlint-cli2" markdownlint
prettier_stub
git -C "$P" add -A
git -C "$P" commit -q --no-verify -m "chore: files"
# whole_case <label> <tools expected, sorted> <command that changes something>
whole_case() {
    local got want agent
    git -C "$P" reset -q --hard
    (cd "$P" && eval "$3")
    git -C "$P" add -A
    TEST_PATH="$WORK/gobin:$WORK/nopy:$SYS_PATH" verify git --staged
    got="$(sed -n 's/^  .* differs from HEAD: \([a-z]*\) checks all of its .*/\1/p' <<<"$OUT" | sort | tr '\n' ' ')"
    if [[ "${got% }" == "$2" ]]; then pass "git: $1: ${2:-only what changed}"; else fail "git: $1: got ${got:-nothing}, expected ${2:-nothing}" "$OUT"; fi
    [[ -n "${4:-}" ]] || return 0
    # At Stop prettier, markdownlint and shellcheck check every file anyway.
    TEST_PATH="$WORK/gobin:$WORK/nopy:$SYS_PATH" verify agent
    got="$(sed -n 's/^  .* differs from HEAD: \([a-z]*\) checks all of its .*/\1/p' <<<"$OUT" | sort | tr '\n' ' ')"
    agent=""
    for want in $2; do
        case "$want" in prettier | markdownlint | shellcheck) ;; *) agent+="$want " ;; esac
    done
    if [[ "$got" == "$agent" ]]; then pass "agent: $1"; else fail "agent: $1: got ${got:-nothing}, expected ${agent:-nothing}" "$OUT"; fi
}
whole_case "a source file" "" 'echo x >>app/x.py' agent
whole_case "[tool.ruff]" "ruff" 'echo "select = [\"E501\"]" >>app/pyproject.toml; sed "s/= 100/= 80/" app/pyproject.toml >t && mv t app/pyproject.toml' agent
whole_case "pyproject.toml: another dependency, version, pytest" "" \
    'sed -e "s/requests>=2/requests>=3/" -e "s/-q/-v/" -e "s/^name.*/&\nversion = \"2\"/" app/pyproject.toml >t && mv t app/pyproject.toml' agent
whole_case "pyproject.toml: requires-python" "ruff" 'sed "s/^name.*/&\nrequires-python = \">=3.12\"/" app/pyproject.toml >t && mv t app/pyproject.toml'
whole_case "a table that is not known" "ruff" 'printf "\n[tool.other]\nx = 1\n" >>app/pyproject.toml'
whole_case "a deleted pyproject.toml" "ruff" 'echo "[tool.ruff]" >pyproject.toml; git rm -q app/pyproject.toml'
whole_case "a new ruff.toml" "ruff" 'echo "line-length = 80" >app/ruff.toml'
whole_case "uv.lock: ruff" "ruff" 'sed "s/0.9.0/0.9.1/" app/uv.lock >t && mv t app/uv.lock' agent
whole_case "uv.lock: another package" "" 'sed "s/2.0.0/2.0.1/" app/uv.lock >t && mv t app/uv.lock'
whole_case "a new eslint.config.js in a renamed place" "eslint" 'git mv app/eslint.config.js eslint.config.js' agent
whole_case "a config that ESLint configs import" "eslint" 'mkdir -p tools/eslint; echo 1 >tools/eslint/base.js'
whole_case "a document about ESLint" "" 'mkdir -p docs/eslint; echo 1 >docs/eslint/guide.txt'
whole_case "package.json: scripts and version" "" 'jq ".version = \"2.0.0\" | .scripts.build = \"y\"" app/package.json >t && mv t app/package.json' agent
whole_case "package.json: a dependency" "eslint" 'jq ".devDependencies.eslint = \"9.1.0\"" app/package.json >t && mv t app/package.json'
whole_case "package.json: prettier" "eslint prettier" 'jq ".devDependencies.prettier = \"3.1.0\"" app/package.json >t && mv t app/package.json'
whole_case "lockfile: prettier" "prettier" 'sed "s/prettier@3.0.0/prettier@3.1.0/" app/pnpm-lock.yaml >t && mv t app/pnpm-lock.yaml'
whole_case "lockfile: another package" "" 'sed "s/lodash@4.0.0/lodash@4.1.0/" app/pnpm-lock.yaml >t && mv t app/pnpm-lock.yaml'
whole_case ".prettierrc" "prettier" 'echo "{}" >app/.prettierrc' agent
whole_case ".editorconfig" "prettier" 'echo "root = true" >.editorconfig'
whole_case ".markdownlint.json" "markdownlint" 'echo "{}" >app/sub/.markdownlint.json'
whole_case ".shellcheckrc" "shellcheck" 'echo "disable=SC2086" >.shellcheckrc'
whole_case "go.mod" "go" 'echo "go 1.21" >>app/go.mod' agent
whole_case "a changed Go file" "" 'echo "// x" >>app/x.go'
whole_case "a deleted Go file, and nothing else" "go" 'rm app/x.go' agent
whole_case "a deleted config, and nothing else" "eslint" 'rm app/eslint.config.js; echo "[]" >eslint.config.js; git add -A; git rm -q -f app/x.md'
whole_case "mise.toml" "eslint go markdownlint prettier ruff shellcheck" 'echo "[tools]" >mise.toml'
whole_case "policy: a section" "yaml" 'jq ".hooks.yaml.exclude = [\"z/**\"]" .cpf/policy.json >t && mv t .cpf/policy.json' agent
whole_case "policy: the default severity" "eslint go markdownlint prettier ruff shellcheck yaml" \
    'jq ".hooks[\"verify-quality\"].severity = \"warning\"" .cpf/policy.json >t && mv t .cpf/policy.json'
whole_case "policy: tests and pins" "" 'jq ".pins = {severity: \"warn\"} | .hooks[\"verify-quality\"].test_failures = \"warn\"" .cpf/policy.json >t && mv t .cpf/policy.json'
whole_case "a new cpf runtime" "eslint go markdownlint prettier ruff shellcheck yaml" 'echo "# x" >>.cpf/runtime/report.sh'
# The unchanged file is judged as the commit has it, not as it is on disk.
git -C "$P" reset -q --hard
echo 'export default [1]' >"$P/app/eslint.config.js"
git -C "$P" add -A
echo fine >"$P/app/x.js"
commit
want "the whole set is read from the commit, not from disk" 1 "app/eslint.config.js differs from HEAD: eslint checks all" "x.js: BAD"
git -C "$P" reset -q --hard
mkdir "$P/new"
echo '# x' >"$P/new/later.md"
echo '{}' >"$P/.markdownlint.json"
echo ok >"$P/app/x.md"
git -C "$P" add -A
git -C "$P" reset -q new
git -C "$P" add -N new/later.md
verify git --staged
want "git add -N is not in the whole set" 0 "markdownlint checks all of its 1 file(s)"
# A project in a subdirectory: a config above it counts.
new_project above "{$OFF}"
mkdir -p "$WORK/outer/proj"
cp -R "$P/.cpf" "$WORK/outer/proj/"
P="$WORK/outer/proj"
printf '%s' "$BAD_SH" >"$P/a.sh"
git init -q -b feat "$WORK/outer"
git -C "$WORK/outer" add -A
git -C "$WORK/outer" commit -q -m "chore: base"
echo 'external-sources=true' >"$WORK/outer/.shellcheckrc"
mkdir "$WORK/outer/other"
echo '{}' >"$WORK/outer/other/.prettierrc"
git -C "$WORK/outer" add -A
verify git --staged
want "a config above the project counts, one beside it does not" 2 "../.shellcheckrc differs from HEAD: shellcheck" "a.sh"
not_in_out "and nothing else is widened" "prettier checks"

echo ""
echo "=== third review: what is linted, and with which configuration ==="
# 7: a commit check runs no Git LFS filter, and lints no LFS file.
new_project lfs '{"prettier": {"include": ["**/*.md", "**/*.json"], "exclude": [".cpf/**"], "severity": "error"}, '"$OFF"'}'
prettier_stub
git -C "$P" config filter.lfs.clean cat
git -C "$P" config filter.lfs.smudge "sh -c 'echo x >>\"$WORK/smudged\"; exit 1'"
git -C "$P" config filter.lfs.required true
printf '*.bin filter=lfs\ndata/*.json filter=lfs\n' >"$P/.gitattributes"
mkdir "$P/data"
echo pointer >"$P/big.bin"
echo UNFORMATTED >"$P/data/a.json"
git -C "$P" add -A
git -C "$P" commit -q --no-verify -m "chore: lfs"
echo fine >"$P/a.md"
echo UNFORMATTED again >"$P/data/a.json"
git -C "$P" add -A
echo untracked >"$P/untracked.txt"
verify git --staged
want "a partly staged commit with LFS files is checked" 0 "Prettier (1 file(s))" "1 Git LFS file(s) are not checked"
if [[ -e "$WORK/smudged" ]]; then fail "the LFS filter ran"; else pass "without running the LFS filter"; fi
verify ci
want "ci: an LFS file, which can be a pointer there, is not linted" 0 "2 Git LFS file(s) are not checked"

# 10: links to directories.
new_project links '{"verify-quality": {"severity": "error", "orchestrator": "none"}}'
stub "$BIN/npm" <<<'exit 1'
mkdir "$WORK/store"
echo '{"scripts": {"test": "x"}}' >"$WORK/store/package.json"
ln -s "$WORK/store" "$P/result"
echo result >>"$P/.gitignore"
verify agent
want "a link that git ignores is not walked" 0
ln -s "$WORK/store" "$P/other"
verify agent
want "nor one that leaves the repository" 0
mkdir -p "$P/pkgs/real"
echo '{"scripts": {"test": "x"}}' >"$P/pkgs/real/package.json"
ln -s pkgs/real "$P/inside"
verify agent
want "a link to a directory of the repository is" 2 "FAIL: Tests (inside)"
rm "$BIN/npm"

# 11: diff.relative prints names without the project's directory.
new_project relative "{$OFF}"
mkdir -p "$WORK/relrepo/app"
cp -R "$P/.cpf" "$WORK/relrepo/app/"
P="$WORK/relrepo/app"
git init -q -b feat "$WORK/relrepo"
printf '%s' "$GOOD_SH" >"$P/a.sh"
git -C "$WORK/relrepo" add -A
git -C "$WORK/relrepo" commit -q -m "chore: base"
git -C "$WORK/relrepo" config diff.relative true
printf '%s' "$BAD_SH" >"$P/a.sh"
git -C "$P" add -A
verify git --staged
want "diff.relative = true in a subproject hides no staged file" 2 "a.sh"

# 13: prettier passes over a file without parsing it.
stub "$WORK/nopy13/python3" <<<'exit 1'
pragma_prettier() { # as prettier: requirePragma skips unless overridden
    stub "$P/node_modules/.bin/prettier" <<'EOF'
skip=2
for a in "$@"; do case "$a" in --no-require-pragma | --no-check-ignore-pragma) skip=$((skip - 1)) ;; esac; done
[[ "$skip" -eq 0 ]] || exit 0
for f in "$@"; do
    case "$f" in *.yml) ! grep -q BROKEN "$f" || { echo "$f: SyntaxError"; exit 2; } ;; esac
done
EOF
}
for conf in '.prettierrc {"requirePragma":true}' '.prettierrc.js module.exports={}' '.prettierrc "@org/shared"' \
    'package.json {"prettier":"@org/shared"}' '.prettierrc.yaml checkIgnorePragma:true'; do
    new_project "pragma" '{"prettier": {"include": ["**/*.yml"], "severity": "error"}, '"$OFF"'}'
    pragma_prettier
    printf '%s\n' "${conf#* }" >"$P/${conf%% *}"
    echo 'a: BROKEN' >"$P/a.yml"
    git -C "$P" add -A
    TEST_PATH="$WORK/nopy13:$SYS_PATH" verify git --staged
    want "broken YAML is found with $conf" 2 "FAIL: YAML syntax"
    rm -rf "${P:?}"
done

# 14: a configuration above the repository.
UP="$WORK/up"
mkdir -p "$UP"
new_project up/p '{"prettier": {"include": ["**/*.md"], "severity": "error"}, '"$OFF"'}'
stub "$P/node_modules/.bin/prettier" <<'EOF'
# The nearest .prettierrc decides, as in prettier: "bad" fails.
conf=""
files=()
rc=0
while [[ $# -gt 0 ]]; do
    case "$1" in --check) ;; --config) conf="$2"; shift ;; *) files+=("$1") ;; esac
    shift
done
for f in "${files[@]}"; do
    c="$conf"
    d="$(cd "$(dirname "$f")" && pwd -P)"
    while [[ -z "$c" && -n "$d" ]]; do
        [[ ! -f "$d/.prettierrc" ]] || c="$d/.prettierrc"
        d="${d%/*}"
    done
    [[ -z "$c" ]] || ! grep -q bad "$c" || { echo "$f"; rc=1; }
done
exit "$rc"
EOF
echo bad >"$UP/.prettierrc"
mkdir "$P/own"
echo x >"$P/a.md"
echo x >"$P/own/b.md"
echo '{}' >"$P/own/.prettierrc"
git -C "$P" add -A
three=""
verify agent
three+="$RC"
verify git --staged
three+="$RC"
echo x >"$P/untracked.txt"
verify git --staged
three+="$RC"
rm "$P/untracked.txt"
verify ci
three+="$RC"
if [[ "$three" == 0000 ]]; then
    pass "a .prettierrc above the repository counts at no boundary"
else
    fail "a .prettierrc above the repository: agent, git, git in a copy, ci gave $three" "$OUT"
fi
echo bad >"$P/own/.prettierrc"
git -C "$P" add -A
three=""
verify agent
three+="$RC"
verify git --staged
three+="$RC"
verify ci
three+="$RC"
if [[ "$three" == 222 && "$OUT" == *"own/b.md"* && "$OUT" != *"| a.md"* ]]; then
    pass "one inside it does, everywhere"
else
    fail "a .prettierrc inside: $three" "$OUT"
fi
# The real shellcheck, which also reads ~/.shellcheckrc (HOME is this
# suite's).
new_project up/sc "{$OFF}"
printf '%s' "$BAD_SH" >"$P/a.sh"
git -C "$P" add -A
echo 'disable=SC2086' >"$UP/.shellcheckrc"
three=""
verify agent
three+="$RC"
verify git --staged
three+="$RC"
verify ci
three+="$RC"
rm "$UP/.shellcheckrc"
echo 'disable=SC2086' >"$WORK/home/.shellcheckrc"
verify ci
three+="$RC"
rm "$WORK/home/.shellcheckrc"
if [[ "$three" == 2222 ]]; then
    pass "a .shellcheckrc above the repository or in the home directory hides nothing"
else
    fail "a .shellcheckrc outside: $three" "$OUT"
fi

# 8: a service with settings of its own, and ruff at the root.
ruff_stub() { # logs its subcommand; a file holding BAD fails
    stub "$P/.venv/bin/ruff" <<'EOF'
echo "$1" >>"${CPF_TEST_LOG:-/dev/null}"
rc=0
for f in "$@"; do
    [[ ! -f "$f" ]] || ! grep -q BAD "$f" || { echo "$f: BAD"; rc=1; }
done
exit "$rc"
EOF
}
new_project rootruff "{$OFF}"
ruff_stub
printf '[tool.ruff]\n' >"$P/pyproject.toml"
mkdir -p "$P/packages/api"
printf '[tool.ruff]\nextend = "../../pyproject.toml"\n' >"$P/packages/api/pyproject.toml"
echo 'x = 1' >"$P/packages/api/a.py"
git -C "$P" add -A
verify git --staged
want "a service with its own [tool.ruff] uses the ruff at the root" 0 "PASS: Ruff lint (packages/api)"
rm "$P/.venv/bin/ruff"
verify ci
want "without a copy anywhere it is reported missing" 2 "Ruff lint (packages/api): ruff not found"
printf '[tool.ruff]\n[tool.cpf.hooks]\nskip = ["ruff"]\n' >"$P/pyproject.toml"
verify ci
want "an opt-out at the root does not hide a service that uses ruff" 2 "Ruff lint (packages/api): ruff not found"

# What helps depends on where the job runs.
printf '[tool.ruff]\n' >"$P/pyproject.toml"
for where in GITHUB_ACTIONS=true GITLAB_CI=true JENKINS_URL=x; do
    RC=0
    OUT="$(cd "$P" && env -u GITHUB_ACTIONS -u GITLAB_CI -u JENKINS_URL "$where" PATH="$SYS_PATH" CLAUDE_PROJECT_DIR="$P" \
        "$BASH" .cpf/runtime/verify.sh --boundary ci 2>&1)" || RC=$?
    case "$where" in
        GITHUB*) want "GitHub: a lockfile or mise" 2 "what a mise config pins: add the tool there, or set hooks" ;;
        GITLAB*) want "GitLab: also a step of one's own" 2 "step of your own before the checks (ci/gitlab/gitlab-ci-guide.md)" ;;
        *) want "Jenkins: also a stage of one's own" 2 "stage of your own before Lint (ci/jenkins/jenkinsfile-guide.md)" ;;
    esac
done

# 17: many services, one run of ruff.
new_project services "{$OFF}"
ruff_stub
printf '[tool.ruff]\n' >"$P/pyproject.toml"
for ((i = 1; i <= 12; i++)); do
    mkdir -p "$P/s/$i"
    printf '[project]\nname = "s%s"\n' "$i" >"$P/s/$i/pyproject.toml"
    echo 'x = 1' >"$P/s/$i/a.py"
done
git -C "$P" add -A
export CPF_TEST_LOG="$WORK/ruff.log"
: >"$CPF_TEST_LOG"
verify ci
want "12 services below one ruff pass" 0 "PASS: Ruff lint (12 projects)" "PASS: Ruff format (12 projects)"
runs="$(grep -c . "$CPF_TEST_LOG")"
if [[ "$runs" -eq 2 ]]; then pass "in two runs of ruff, not 24"; else fail "ruff ran $runs times"; fi
echo BAD >"$P/s/7/a.py"
verify ci
want "and a finding names its file" 2 "s/7/a.py: BAD"
unset CPF_TEST_LOG

# 17: matching the YAML files against prettier's takes one pass. CPU time,
# which does not depend on what else the machine does.
new_project yamlmany "{$OFF}"
(
    set +eu
    _CPF_TMP="$WORK/many"
    CPF_LINT_ROOT="$P"
    mkdir "$_CPF_TMP"
    awk 'BEGIN { for (i = 0; i < 30000; i++) printf "some/directory/with/files/number-%d.yml\n", i }' \
        | tr '\n' '\0' >"$_CPF_TMP/files.prettier"
    { printf 'only\nhere.yml\0'; cat "$_CPF_TMP/files.prettier"; } >"$_CPF_TMP/list"
    eval "$(sed -n '/^_cpf_yaml_unparsed() {/,/^}/p' "$RUNTIME_SRC/verify.sh")"
    # shellcheck disable=SC2329  # called by the function above
    _cpf_prettier_may_skip() { return 1; }
    ulimit -t 20
    _cpf_yaml_unparsed "$_CPF_TMP/list" >"$_CPF_TMP/out"
    : "$CPF_LINT_ROOT"
) 2>/dev/null
if [[ "$(LC_ALL=C tr '\n\0' '|\n' <"$WORK/many/out" 2>/dev/null)" == "only|here.yml" ]]; then
    pass "30000 YAML files are matched in one pass"
else
    fail "30000 YAML files: not within the CPU time"
fi

# 17: TERM ends the run and what it started, without leftovers. The commands
# never end by themselves.
for how in command hook; do
    new_project "term-$how" '{"verify-quality": {"severity": "error", "orchestrator": "custom", "custom_command": "sh loop.sh & sh loop.sh"}}'
    # shellcheck disable=SC2016  # the text is the script
    echo 'echo $$ >>pids; while :; do sleep 1; done' >"$P/loop.sh"
    echo pids >>"$P/.gitignore"
    mkdir -p "$WORK/termtmp"
    if [[ "$how" == hook ]]; then
        (cd "$P" && exec env TMPDIR="$WORK/termtmp" PATH="$SYS_PATH" CLAUDE_PROJECT_DIR="$P" \
            "$BASH" "$STOP_HOOK" </dev/null >"$WORK/term.out" 2>&1) &
    else
        (cd "$P" && exec env TMPDIR="$WORK/termtmp" PATH="$SYS_PATH" CLAUDE_PROJECT_DIR="$P" \
            "$BASH" .cpf/runtime/verify.sh --boundary agent </dev/null >"$WORK/term.out" 2>&1) &
    fi
    run=$!
    for ((i = 0; i < 600; i++)); do
        [[ "$(grep -c . "$P/pids" 2>/dev/null)" != 2 ]] || break
        sleep 0.1
    done
    kill -TERM "$run"
    # A guard for a runtime that does not react.
    for ((i = 0; i < 300; i++)); do
        kill -0 "$run" 2>/dev/null || break
        sleep 0.1
    done
    left=""
    if kill -0 "$run" 2>/dev/null; then left+="the run, "; fi
    while read -r pid; do
        if kill -0 "$pid" 2>/dev/null; then
            left+="process $pid, "
            kill -KILL "$pid"
        fi
    done <"$P/pids"
    RC=0
    wait "$run" || RC=$?
    left+="$(ls -A "$WORK/termtmp")"
    if [[ -z "$left" && "$RC" -eq 2 ]]; then
        pass "TERM to the $how: all ends, nothing is left"
    else
        fail "TERM to the $how (exit $RC) left: $left" "$(cat "$WORK/term.out")"
    fi
    rm -rf "${WORK:?}/termtmp"
done

# 12: black's own include setting. A black that decides as black does.
PY="$(_cpf_test_real_bin python3 || true)"
if [[ -z "$PY" ]]; then
    skip_part "black's include setting: no python3"
else
    new_project blackinc "{$OFF}"
    mkdir -p "$P/.venv/lib/black" "$P/.venv/bin" "$P/src" "$P/tools"
    cat >"$P/.venv/lib/black/files.py" <<'EOF'
import os
import re


def find_pyproject_toml(start, stdin=None):
    path = os.path.join(os.path.realpath(start[0]), "pyproject.toml")
    return path if os.path.exists(path) else None


def parse_pyproject_toml(path):
    with open(path) as f:
        text = f.read()
    m = re.search(r"include = '''(.*?)'''", text, re.S) or re.search(r"include = '(.*?)'", text)
    return {"include": m.group(1)} if m else {}
EOF
    cat >"$P/.venv/lib/black/__init__.py" <<'EOF'
import os
import re
import sys


def main():
    from black.files import parse_pyproject_toml

    args = [a for a in sys.argv[1:] if a != "--check"]
    include = parse_pyproject_toml("pyproject.toml").get("include", r"(\.pyi?|\.ipynb)$")
    if "--include" in args:
        i = args.index("--include")
        include = args[i + 1]
        del args[i : i + 2]
    if "\n" in include:
        include = "(?x)" + include
    files = [a for a in args if a != "."]
    if "." in args:
        for root, dirs, names in os.walk("."):
            dirs[:] = [d for d in dirs if not d.startswith(".")]
            found = (os.path.join(root, n)[2:] for n in names)
            files += [f for f in found if re.search(include, "/" + f)]
    bad = [f for f in files if "BAD" in open(f).read()]
    print("\n".join("would reformat " + f for f in bad))
    sys.exit(1 if bad else 0)
EOF
    # The interpreter runs without black's path: as a venv, it knows it.
    stub "$P/.venv/bin/python" <<EOF
PYTHONPATH="$P/.venv/lib" exec "$PY" "\$@"
EOF
    # A shebang that names no python: the one beside black is asked.
    printf '#!/bin/sh\nexec "%s" "%s" "$@"\n' "$PY" "$P/.venv/lib/run.py" >"$P/.venv/bin/black"
    chmod +x "$P/.venv/bin/black"
    printf 'import black\nblack.main()\n' >"$P/.venv/lib/run.py"
    for inc in "'src/.*\\.pyi?\$'" "'''
(
  src/.*\\.pyi?\$  # sources
)
'''"; do
        printf '[tool.black]\ninclude = %s\n' "$inc" >"$P/pyproject.toml"
        echo ok >"$P/src/a.py"
        echo BAD >"$P/tools/b.py"
        git -C "$P" add -A
        verify ci
        want "a file outside black's include setting is not checked" 0 "PASS: Black (.)"
        echo BAD >"$P/src/a.py"
        verify ci
        want "one inside it is" 2 "would reformat src/a.py"
    done
fi

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
