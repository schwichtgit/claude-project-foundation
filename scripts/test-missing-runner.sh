#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# cpf-missing-runner.sh: upgrade's question whether on_missing_runner may
# change from "warn" to "fail".
# - only "warn" is asked about, once; no answer changes nothing;
# - the missing tools shown are the lines that really fail after the
#   change: the runtime is run again to compare;
# - the edit changes one value and no other byte.

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CPF="$REPO_ROOT/.claude-plugin"
HELPER="$CPF/lib/cpf-missing-runner.sh"
BUNDLED="$CPF/scaffold/common/.cpf/policy.json"
PRETTIER="$REPO_ROOT/node_modules/.bin/prettier"
MARK="0.1.0-alpha.15:on_missing_runner"
PASS=0
FAIL=0
pass() {
    echo "PASS: $1"
    PASS=$((PASS + 1))
}
fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
}
expect() { # <label> <got> <want>
    if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (got [$2], want [$3])"; fi
}
WORK="$(mktemp -d)"
WORK="$(cd -P "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
unset CLAUDE_PROJECT_DIR CPF_POLICY_FILE CPF_MISSING_RUNNER_ANSWER CI_JOB_ID

P=""
# project <name>: a repository with the bundled policy as alpha.14 left it.
project() {
    P="$WORK/$1"
    mkdir -p "$P/.cpf"
    sed -e 's/"on_missing_runner": "fail"/"on_missing_runner": "warn"/' \
        -e 's/"orchestrator": "task"/"orchestrator": "none"/' "$BUNDLED" >"$P/.cpf/policy.json"
    git init -q -b main "$P"
    git -C "$P" add -A
    git -C "$P" commit -q -m "chore: init"
    cp "$P/.cpf/policy.json" "$WORK/before.json"
}
# ask [answer]: OUT, RC
ask() {
    RC=0
    OUT="$(cd "$WORK" && CPF_MISSING_RUNNER_ANSWER="${1:-}" /bin/bash "$HELPER" "$P" 2>&1 </dev/null)" || RC=$?
}
recorded() { grep -cxF "$MARK" "$P/.specforge-migrations-applied" 2>/dev/null || true; }
unchanged() { cmp -s "$WORK/before.json" "$P/.cpf/policy.json"; }

echo "=== no answer: nothing changes, the question is asked again ==="
project plain
for i in first second; do
    ask
    if [[ "$RC" -eq 4 && "$(recorded)" != 1 ]] && unchanged \
        && [[ "$(git -C "$P" status --porcelain)" == "" ]]; then
        pass "$i run: exit 4, policy, record and work tree untouched"
    else
        fail "$i run: rc $RC, $(git -C "$P" status --porcelain)"
    fi
done
if grep -qi 'nothing would fail' <<<"$OUT"; then fail "it promises that nothing would fail"; else pass "it promises nothing about CI"; fi
for want in 'left at "warn" (no answer)' 'recommended: fail' 'CPF_MISSING_RUNNER_ANSWER=' 'Missing on this machine now: nothing'; do
    if grep -qF "$want" <<<"$OUT"; then pass "it says: $want"; else fail "it does not say '$want': $OUT"; fi
done
ask maybe
if [[ "$RC" -eq 4 ]] && unchanged && grep -q "unrecognized answer 'maybe'" <<<"$OUT"; then
    pass "an answer it does not know is no answer"
else
    fail "unknown answer: rc $RC, $OUT"
fi

echo ""
echo "=== fail: one value changes ==="
ask fail
expect "exit 0 and recorded" "$RC $(recorded)" "0 1"
expect "one line of the policy differs" "$(diff -U0 "$WORK/before.json" "$P/.cpf/policy.json" | grep '^[-+][^-+]' | tr -s ' ')" \
    '- "on_missing_runner": "warn",
+ "on_missing_runner": "fail",'
if bash "$CPF/lib/cpf-policy.sh" validate "$P/.cpf/policy.json"; then pass "the policy is valid"; else fail "the policy is not valid"; fi
if [[ -x "$PRETTIER" ]]; then
    if "$PRETTIER" --config "$CPF/scaffold/common/.prettierrc.json" --check "$P/.cpf/policy.json" >/dev/null 2>&1; then
        pass "the policy is prettier-clean"
    else
        fail "the policy is not prettier-clean"
    fi
fi
ask
expect "a second upgrade has nothing to ask" "$RC $(recorded)" "0 1"

echo ""
echo "=== warn: kept, and not asked again ==="
project no
ask warn
expect "exit 0 and recorded" "$RC $(recorded)" "0 1"
if unchanged; then pass "the policy is untouched"; else fail "the policy changed"; fi
printf '0.1.0-alpha.12\n%s\n' "$MARK" >"$P/.specforge-migrations-applied"
ask
expect "a later upgrade does not ask" "$RC" 0
if unchanged && grep -q 'as answered before. To change it: set hooks.verify-quality.on_missing_runner' <<<"$OUT"; then pass "and says why"; else fail "later upgrade: $OUT"; fi
ask fail
if unchanged; then pass "an answer without a question changes nothing"; else fail "the recorded no was overruled"; fi

echo ""
echo "=== a kept CI file from before alpha.15 ==="
project old-ci
mkdir -p "$P/.github/workflows" "$P/api"
printf 'x = 1\n' >"$P/api/a.py"
printf 'version = 1\n\n[[package]]\nname = "ruff"\nversion = "0.6.0"\n' >"$P/api/uv.lock"
printf '[project]\nname = "a"\n[project.optional-dependencies]\nlint = ["ruff"]\n' >"$P/api/pyproject.toml"
printf 'jobs:\n  lint:\n    steps:\n      # no uv sync here\n      - run: bash .cpf/runtime/verify.sh --boundary ci\n' >"$P/.github/workflows/ci-base.yml"
git -C "$P" add -A
ask
if grep -q 'recommended: warn' <<<"$OUT" && grep -q '^.github/workflows/ci-base.yml does not install the Python tools of uv.lock' <<<"$OUT"; then
    pass "it recommends warn and names the file"
else
    fail "an old CI file: $OUT"
fi
cp "$CPF/scaffold/github/.github/workflows/ci-base.yml" "$P/.github/workflows/ci-base.yml"
ask
if grep -q 'recommended: fail' <<<"$OUT"; then pass "with the new one: fail"; else fail "the new CI file: $OUT"; fi
sed -i.bak '/uv sync/d' "$P/.github/workflows/ci-base.yml"
mkdir -p "$P/tests/fixtures"
git -C "$P" mv api tests/fixtures/x
ask
if grep -q 'recommended: fail' <<<"$OUT"; then pass "a uv.lock of a fixture does not count"; else fail "a fixture: $OUT"; fi

echo ""
echo "=== nothing to ask ==="
for v in absent fail skip; do
    project "v-$v"
    case "$v" in
        absent) sed -i.bak '/"on_missing_runner"/d' "$P/.cpf/policy.json" ;;
        *) sed -i.bak "s/\"on_missing_runner\": \"warn\"/\"on_missing_runner\": \"$v\"/" "$P/.cpf/policy.json" ;;
    esac
    cp "$P/.cpf/policy.json" "$WORK/before.json"
    ask fail
    if [[ "$RC" -eq 0 && "$(recorded)" != 1 ]] && unchanged && grep -q 'nothing to ask' <<<"$OUT"; then
        pass "$v: left alone, also with an answer in the environment"
    else
        fail "$v: rc $RC, $OUT"
    fi
done
project nopolicy
rm "$P/.cpf/policy.json"
ask fail
expect "no policy: nothing is created" "$RC $(find "$P/.cpf" -type f)" "0 "
project broken
echo '{ "hooks": ' >"$P/.cpf/policy.json"
ask fail
expect "a broken policy: exit 3, left alone" "$RC $(cat "$P/.cpf/policy.json")" '3 { "hooks": '

echo ""
echo "=== every layout keeps its other bytes ==="
layout() { # <label>: the policy is on stdin; WARN marks the value that must change
    local text
    text="$(cat && echo x)"
    text="${text%x}"
    project "layout-$((PASS + FAIL))"
    printf '%s' "${text//WARN/warn}" >"$P/.cpf/policy.json"
    printf '%s' "${text//WARN/fail}" >"$WORK/want.json"
    ask fail
    if [[ "$RC" -eq 0 ]] && cmp -s "$WORK/want.json" "$P/.cpf/policy.json"; then pass "$1"; else fail "$1: rc $RC: $(cat "$P/.cpf/policy.json")"; fi
}
layout "four spaces, last key, a note of the same text" <<'JSON'
{
    "_comment": "on_missing_runner is warn: \"on_missing_runner\": \"warn\"",
    "hooks": {
        "ruff": { "severity": "error", "on_missing_runner": "warn" },
        "verify-quality": {
            "severity":   "error",
            "on_missing_runner" : "WARN"
        }
    }
}
JSON
layout "everything on one line" <<<'{"hooks":{"mypy":{"severity":"error","on_missing_runner":"warn"},"verify-quality":{"on_missing_runner":"WARN","severity":"error"}}}'
printf '{\r\n\t"hooks": {\r\n\t\t"verify-quality": { "on_missing_runner": "WARN", "severity": "error" }\r\n\t}\r\n}\r\n' >"$WORK/crlf.json"
layout "tabs and CRLF" <"$WORK/crlf.json"
project split
printf '{\n  "hooks": {\n    "verify-quality": {\n      "severity": "error",\n      "on_missing_runner":\n        "warn"\n    }\n  }\n}\n' >"$P/.cpf/policy.json"
ask fail
expect "key and value on two lines: rewritten, and said so" \
    "$RC $(jq -c '.hooks["verify-quality"]' "$P/.cpf/policy.json") $(grep -c 'was rewritten' <<<"$OUT")" \
    '0 {"severity":"error","on_missing_runner":"fail"} 1'
project link
mv "$P/.cpf/policy.json" "$WORK/linked.json"
ln -s "$WORK/linked.json" "$P/.cpf/policy.json"
ask fail
if [[ "$RC" -eq 3 && "$(recorded)" != 1 ]] && cmp -s "$WORK/before.json" "$WORK/linked.json"; then
    pass "a symlink is not written through"
else
    fail "symlink: rc $RC"
fi

echo ""
echo "=== the missing tools are what the runtime reports ==="
# PATH without the tools under test; .venv and uv.lock have none either.
mkdir -p "$WORK/bin"
for d in /bin /usr/bin; do
    for f in "$d"/*; do
        case "${f##*/}" in ruff | black | mypy | pytest* | py.test* | npm | npx | go | gofmt | cargo | uv | mise) ;; *) ln -sf "$f" "$WORK/bin/" ;; esac
    done
done
ln -sf "$(type -P jq)" "$WORK/bin/jq"
ln -sf "$(type -P git)" "$WORK/bin/git"
ln -sf "$(cpf_test_pinned_shellcheck)" "$WORK/bin/shellcheck"
for t in prettier markdownlint-cli2; do printf '#!/bin/sh\nexit 0\n' >"$WORK/bin/$t"; chmod +x "$WORK/bin/$t"; done
project tools
mkdir -p "$P/svc/tests" "$P/web"
printf '[project]\nname = "svc"\nversion = "1"\n[tool.ruff]\n[tool.mypy]\n' >"$P/svc/pyproject.toml"
# An environment newer than the lockfile, so the toolchain counts as current.
touch -t 202001010000 "$P/svc/uv.lock" "$P/svc/pyproject.toml"
mkdir "$P/svc/.venv"
touch "$P/svc/.venv/pyvenv.cfg"
echo '.venv' >>"$P/.gitignore"
echo 'x = 1' >"$P/svc/app.py"
echo 'def test_a(): pass' >"$P/svc/tests/test_app.py"
echo '{"name": "web", "scripts": {"test": "touch ran"}}' >"$P/web/package.json"
git -C "$P" add -A
git -C "$P" commit -q -m "feat: services"
cp "$P/.cpf/policy.json" "$WORK/before.json"
path_ask() { PATH="$WORK/bin" ask "$@"; }
path_ask
listed="$(sed -n -e '/^CI cannot find/q' -e 's/^  - //p' <<<"$OUT")"
expect "exit 4, nothing written" "$RC $(git -C "$P" status --porcelain)" "4 "
for want in "Ruff lint (svc): ruff not found" "mypy not found" "pytest not found" "npm not found"; do
    if grep -qF "$want" <<<"$listed"; then pass "listed: $want"; else fail "not listed: $want in: $OUT"; fi
done
path_ask fail
# Now the runtime itself, on the changed policy.
real=""
for b in ci agent; do
    real+="$(cd "$P" && PATH="$WORK/bin" CLAUDE_PROJECT_DIR="$P" /bin/bash "$CPF/scaffold/common/.cpf/runtime/verify.sh" \
        --boundary "$b" --report "$WORK/r.json" 2>&1 </dev/null | sed -n 's/^  FAIL: //p')"$'\n'
done
expect "exactly these fail once it is \"fail\"" "$listed" "$(LC_ALL=C sort -u <<<"$real" | sed '/^$/d')"

echo ""
echo "=== Python linters that CI cannot install ==="
# A .venv on this machine has the tool: nothing is missing here, and the
# runtime in a fresh clone, as in CI, does not find it.
PT="$CPF/lib/cpf-python-tools.sh"
py_project() { # <name>: the declaring files are written by the caller
    project "$1"
    echo 'x = 1' >"$P/app.py"
    mkdir -p "$P/.venv/bin"
    for t in ruff black; do printf '#!/bin/sh\nexit 0\n' >"$P/.venv/bin/$t"; chmod +x "$P/.venv/bin/$t"; done
    echo '.venv/' >"$P/.gitignore"
}
py_done() {
    git -C "$P" add -A
    git -C "$P" commit -q -m "feat: x"
    cp "$P/.cpf/policy.json" "$WORK/before.json"
}
ci_lines() { # what CI reports for a fresh clone with "fail"
    rm -rf "$WORK/ci"
    git clone -q "$P" "$WORK/ci"
    sed -i.bak 's/"on_missing_runner": "warn"/"on_missing_runner": "fail"/' "$WORK/ci/.cpf/policy.json"
    (cd "$WORK/ci" && PATH="$WORK/bin" CLAUDE_PROJECT_DIR="$WORK/ci" /bin/bash "$CPF/scaffold/common/.cpf/runtime/verify.sh" --boundary ci 2>&1 </dev/null) \
        | grep -cE 'FAIL: .*(ruff|black) not found' || true
}
declared() { # <label> <file that names ruff> <found|-> <fails in CI: yes|no>
    local rc=0 out n
    py_done
    out="$(/bin/bash "$PT" "$P" 2>&1)" || rc=$?
    n="$(ci_lines)"
    if [[ "$3" == found ]]; then
        if [[ "$rc" -eq 1 ]] && grep -qF -- "- ruff ($2)" <<<"$out" && grep -q 'uv.lock' <<<"$out"; then pass "$1: named"; else fail "$1: rc $rc, $out"; fi
    else
        expect "$1: nothing to say" "$rc" 0
    fi
    if [[ "$4" == yes ]]; then
        if [[ "$n" -gt 0 ]]; then pass "$1: the runtime agrees, a fresh clone fails"; else fail "$1: a fresh clone does not fail"; fi
    else
        expect "$1: a fresh clone does not fail for it" "$n" 0
    fi
    PATH="$WORK/bin" ask
    if [[ "$3" == found ]]; then
        if [[ "$RC" -eq 4 ]] && grep -q 'recommended: warn' <<<"$OUT" && grep -q 'CI cannot find these' <<<"$OUT" \
            && grep -q 'machine now: nothing. That says nothing about CI' <<<"$OUT"; then
            pass "$1: the question recommends warn"
        else
            fail "$1: the question: rc $RC, $OUT"
        fi
    elif grep -q 'recommended: fail' <<<"$OUT"; then
        pass "$1: the question recommends fail"
    else
        fail "$1: the question: $OUT"
    fi
}
py_project req
printf 'flask\nruff==0.6.0 # lint\n' >"$P/requirements-dev.txt"
printf 'flask\n' >"$P/requirements.txt"
declared "requirements-dev.txt" requirements-dev.txt found yes
py_project extra
printf '[project]\nname = "x"\nversion = "1"\n[project.optional-dependencies]\ndev = ["ruff>=0.6"]\n' >"$P/pyproject.toml"
declared "an extra in pyproject.toml" pyproject.toml found yes
py_project group
printf '[project]\nname = "x"\nversion = "1"\n[dependency-groups]\nlint = [\n  "ruff",\n]\n' >"$P/pyproject.toml"
declared "a dependency group" pyproject.toml found yes
py_project poetry
printf '[tool.poetry]\nname = "x"\n[tool.poetry.group.dev.dependencies]\nruff = "^0.6"\n' >"$P/pyproject.toml"
touch "$P/poetry.lock"
declared "Poetry" pyproject.toml found yes
py_project pdm
printf '[project]\nname = "x"\n[tool.pdm.dev-dependencies]\nlint = ["ruff"]\n' >"$P/pyproject.toml"
declared "PDM" pyproject.toml found yes
py_project pipenv
printf '[dev-packages]\nruff = "*"\n' >"$P/Pipfile"
declared "Pipenv (the runtime does not read a Pipfile)" Pipfile found no
py_project uv
printf '[project]\nname = "x"\nversion = "1"\n[dependency-groups]\ndev = ["ruff"]\n' >"$P/pyproject.toml"
printf 'version = 1\n[[package]]\nname = "ruff"\nversion = "0.6.0"\n' >"$P/uv.lock"
rc=0
/bin/bash "$PT" "$P" >/dev/null || rc=$?
expect "a uv.lock that lists it: nothing to say" "$rc" 0
printf 'version = 1\n[[package]]\nname = "flask"\nversion = "3.0.0"\n' >"$P/uv.lock"
rc=0
/bin/bash "$PT" "$P" >/dev/null || rc=$?
expect "a uv.lock without it: named" "$rc" 1
py_project mise
printf 'ruff\n' >"$P/requirements.txt"
printf '[tools]\nruff = "0.6.0"\n' >"$P/mise.toml"
rc=0
/bin/bash "$PT" "$P" >/dev/null || rc=$?
expect "pinned with mise: nothing to say" "$rc" 0
py_project other
printf '# ruff would be nice\nruff-lsp\n' >"$P/requirements.txt"
declared "a comment and a longer name" requirements.txt - no
project nopy
printf 'ruff\n' >"$P/requirements.txt"
rc=0
/bin/bash "$PT" "$P" >/dev/null || rc=$?
expect "no Python files: nothing to say" "$rc" 0

echo ""
echo "=== the own step the CI guides describe ==="
# Its commands, run in a fresh clone with a stub python3, give the runtime
# the linter.
# These names are links to the machine's own tools: remove them first.
rm -f "$WORK/bin/python3" "$WORK/bin/apt-get"
cat >"$WORK/bin/python3" <<'STUB'
#!/bin/sh
[ "$1 $2" = "-m venv" ] || exit 1
mkdir -p "$3/bin"
cat >"$3/bin/pip" <<'PIP'
#!/bin/sh
[ "$1 $2" = "install -r" ] && [ -f "$3" ] || exit 1
printf '#!/bin/sh\necho ran >>"$RUFF_LOG"\n' >"$(dirname "$0")/ruff"
chmod +x "$(dirname "$0")/ruff"
PIP
chmod +x "$3/bin/pip"
STUB
printf '#!/bin/sh\nexit 0\n' >"$WORK/bin/apt-get"
chmod +x "$WORK/bin/python3" "$WORK/bin/apt-get"
py_project own-step
printf 'ruff==0.6.0\n' >"$P/requirements-dev.txt"
py_done
for g in gitlab/ci/gitlab/gitlab-ci-guide.md jenkins/ci/jenkins/jenkinsfile-guide.md; do
    before="$(ci_lines)"
    # The lines of the example that make the environment.
    sed -nE "s/^ *(- |sh ')?(apt-get .*|python3 -m venv .*|\\.venv\\/bin\\/pip .*)\$/\\2/p" "$CPF/scaffold/$g" | sed "s/'\$//" >"$WORK/step.sh"
    n="$(grep -c . "$WORK/step.sh")"
    rm -f "$WORK/ruff.log"
    out="$(cd "$WORK/ci" && export PATH="$WORK/bin" RUFF_LOG="$WORK/ruff.log" CLAUDE_PROJECT_DIR="$WORK/ci" && sh -e "$WORK/step.sh" 2>&1 \
        && /bin/bash "$CPF/scaffold/common/.cpf/runtime/verify.sh" --boundary ci 2>&1 </dev/null)"
    if [[ "$before" -gt 0 && "$n" -ge 2 && -s "$WORK/ruff.log" ]] && ! grep -q 'ruff not found' <<<"$out"; then
        pass "${g##*/}: the checks find the linter"
    else
        fail "${g##*/}: $n command(s), $(tail -n 5 <<<"$out")"
    fi
done
rm "$WORK/bin/python3" "$WORK/bin/apt-get"

echo ""
echo "=== checks that stop early are not \"nothing missing\" ==="
project stale
printf '{"name": "x", "private": true, "devDependencies": {"prettier": "3.6.2"}}\n' >"$P/package.json"
printf '{"name": "x", "lockfileVersion": 3, "packages": {"": {"devDependencies": {"prettier": "3.6.2"}}, "node_modules/prettier": {"version": "3.6.2"}}}\n' >"$P/package-lock.json"
git -C "$P" add -A
ask
if [[ "$RC" -eq 4 ]] && grep -q 'stopped early' <<<"$OUT" && grep -q 'toolchain is stale' <<<"$OUT" \
    && ! grep -q 'now: nothing' <<<"$OUT"; then
    pass "a stale toolchain is named"
else
    fail "a stale toolchain: rc $RC, $OUT"
fi

echo ""
echo "=== a runtime kept from alpha.14 rejects \"fail\" ==="
if git -C "$REPO_ROOT" rev-parse -q --verify refs/tags/v0.1.0-alpha.14 >/dev/null; then
    project kept
    mkdir -p "$P/.cpf/runtime/lib"
    git -C "$REPO_ROOT" show v0.1.0-alpha.14:.claude-plugin/scaffold/common/.cpf/runtime/lib/cpf-policy.sh \
        >"$P/.cpf/runtime/lib/cpf-policy.sh"
    ask fail
    if [[ "$RC" -eq 0 && "$(recorded)" != 1 ]] && unchanged && grep -q '.cpf/pending/' <<<"$OUT"; then
        pass "not changed, not recorded, and it says what to do first"
    else
        fail "kept runtime: rc $RC, $OUT"
    fi
else
    [[ -z "${CI:-}" ]] || cpf_test_skip "tag v0.1.0-alpha.14 not available (git fetch --tags)"
    echo "SKIP: tag v0.1.0-alpha.14 not available"
fi

echo ""
echo "=== usage ==="
for d in "" "$WORK/none" /; do
    P="$d"
    ask fail
    expect "project directory '${d#"$WORK"}'" "$RC" 2
done

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
