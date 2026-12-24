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
if unchanged && grep -q 'as answered before' <<<"$OUT"; then pass "and says why"; else fail "later upgrade: $OUT"; fi
ask fail
if unchanged; then pass "an answer without a question changes nothing"; else fail "the recorded no was overruled"; fi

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
touch "$P/svc/uv.lock"
echo 'x = 1' >"$P/svc/app.py"
echo 'def test_a(): pass' >"$P/svc/tests/test_app.py"
echo '{"name": "web", "scripts": {"test": "touch ran"}}' >"$P/web/package.json"
git -C "$P" add -A
git -C "$P" commit -q -m "feat: services"
cp "$P/.cpf/policy.json" "$WORK/before.json"
path_ask() { PATH="$WORK/bin" ask "$@"; }
path_ask
listed="$(sed -n 's/^  - //p' <<<"$OUT")"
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
