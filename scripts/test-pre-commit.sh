#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# Behavior tests for the scaffold git pre-commit hook
# (.claude-plugin/scaffold/common/.cpf/scripts/hooks/pre-commit).
# Real git fixtures; ruff, uv, and python3 are stubs on PATH so results do
# not depend on what the machine has installed.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Pinned shellcheck (.tool-versions); never the OS binary.
SHELLCHECK="$REPO_ROOT/scripts/shellcheck.sh"
HOOK="$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/scripts/hooks/pre-commit"
RUNTIME_SRC="$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/runtime"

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
WORKDIR="$(mktemp -d 2>/dev/null || mktemp -d -t 'cpf-precommit')"
BIN="$WORKDIR/bin"
mkdir -p "$BIN"

# Global ruff on PATH: must never be used.
cat >"$BIN/ruff" <<'MOCK'
#!/bin/bash
echo "PATH-ruff $*" >>"${CPF_TEST_LOG:-/dev/null}"
exit 0
MOCK
# uv stub: records the argv.
cat >"$BIN/uv" <<'MOCK'
#!/bin/bash
echo "uv $*" >>"${CPF_TEST_LOG:-/dev/null}"
exit 0
MOCK
# python3 stub without PyYAML: `import yaml` fails, anything else passes.
cat >"$BIN/python3" <<'MOCK'
#!/bin/bash
if [[ "${1:-}" == "-c" && "$2" == "import yaml" ]]; then exit 1; fi
cat >/dev/null
exit 0
MOCK
chmod +x "$BIN"/*

# New git repo on a feature branch with the hook's inputs staged.
new_repo() {
    local dir="$WORKDIR/$1"
    mkdir -p "$dir"
    (
        cd "$dir" || exit 1
        git init -q
        git config user.email t@e
        git config user.name t
        git checkout -q -b feat/test
    )
    # A downstream project carries its projected checks runtime.
    mkdir -p "$dir/.cpf"
    cp -R "$RUNTIME_SRC" "$dir/.cpf/runtime"
    printf '%s\n' "$dir"
}

# Run the hook in <dir>; sets LAST_OUT and LAST_RC.
run_hook() {
    local dir="$1"
    shift
    local rc=0 out
    out="$(cd "$dir" && env -i HOME="$HOME" \
        PATH="$BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" \
        "$@" bash "$HOOK" 2>&1)" || rc=$?
    LAST_OUT="$out"
    LAST_RC="$rc"
}

echo "=== .env templates are allowed; real .env is blocked ==="
R="$(new_repo env)"
for f in .env.sample .env.example .env.template .env.dist; do
    printf 'KEY=\n' >"$R/$f"
done
(cd "$R" && git add .env.sample .env.example .env.template .env.dist)
run_hook "$R"
if [[ "$LAST_RC" -eq 0 ]]; then
    pass ".env.sample/.example/.template/.dist can be committed"
else
    fail "env template files blocked (rc=$LAST_RC): $LAST_OUT"
fi
printf 'KEY=value\n' >"$R/.env"
printf 'KEY=value\n' >"$R/.env.local"
(cd "$R" && git add -f .env .env.local)
run_hook "$R"
if [[ "$LAST_RC" -ne 0 ]] && grep -q 'Forbidden file: .env$' <<<"$LAST_OUT" \
    && grep -q 'Forbidden file: .env.local' <<<"$LAST_OUT"; then
    pass ".env and .env.local are still blocked"
else
    fail ".env/.env.local not blocked (rc=$LAST_RC): $LAST_OUT"
fi

echo ""
echo "=== credential assignments: both quote styles, not variable references ==="
# Built from parts so this file holds no credential pattern itself.
kw="pass""word"
R="$(new_repo creds)"
for v in "$kw = 'mysecretpass'" "$kw=\"sunshine2026\"" "$kw = \"hunter2hunter2\""; do
    printf '%s\n' "$v" >"$R/settings.py"
    (cd "$R" && git add settings.py)
    run_hook "$R"
    if [[ "$LAST_RC" -ne 0 ]] && grep -q 'SECRET' <<<"$LAST_OUT"; then
        pass "credential literal blocked: $v"
    else
        fail "credential literal not blocked (rc=$LAST_RC): $v"
    fi
done
for v in "TOKEN=\"\$GITHUB_TOKEN\"" "$kw: \"\${DB_PASSWORD}\""; do
    printf '%s\n' "$v" >"$R/settings.py"
    (cd "$R" && git add settings.py)
    run_hook "$R"
    if ! grep -q 'SECRET' <<<"$LAST_OUT"; then
        pass "variable reference allowed: $v"
    else
        fail "variable reference blocked: $v"
    fi
done

echo ""
echo "=== credential assignments: names with numbers, and random values ==="
# The first word of each line is the name the value is assigned to: T, S, K
# and W stand for token, secret, key and password, so that no line of this
# file is a finding itself.
tk="tok""en" sc="sec""ret" ky="ke""y"
# scan_case <found|clean> <name> <value>
scan_case() {
    local want="$1" line="$2 = \"$3\"" rc=0
    # From variables: bash 3.2 keeps quotes in a replacement.
    line="${line//T/$tk}"
    line="${line//S/$sc}"
    line="${line//K/$ky}"
    line="${line//W/$kw}"
    # shellcheck disable=SC2016  # expands in the inner shell
    bash -c 'source "$1"; cpf_secret_scan >/dev/null' _ "$RUNTIME_SRC/lib/cpf-secrets.sh" <<<"$line" || rc=$?
    if [[ "$want $rc" == "found 0" || "$want $rc" == "clean 1" ]]; then
        pass "$want: $2 $3"
    else
        fail "$want: $2 $3 (scan exit $rc)"
    fi
}
while read -r want name value; do
    scan_case "$want" "$name" "$value"
done <<'CASES'
clean passwd root:x:0:0:root:/root:/sbin/nologin\nnobody:x:65534:65534:
found passwd root:$6$c5lGnd4f$8Hqk2:0:0:root:/root:/bin/sh
found passwd x9Rd83ndRQq
clean T test-T-12345
clean T T-1234567890
clean T my-T-1234
clean api_K test-api-K-12345
clean S test-S-12345
clean S_K fake-S-K-0001
clean S tls-S-2024
clean S backup-S-2024-01-15
clean T S-T-2024
clean S db-S-prod-eu-west-1a
clean api_K rsa-4096-K
clean api_K es256-K-1
clean T T-count-128k
clean T Ts.color.blue500
found W W-2024
found W summer-W-12345
found T T-84930217584930
found T T-9f8d7f6g5h4j3k2l
found api_K K-4821-7730
found S S-4a-7f-3c-9d-1b
found T T-550e8400-e29b-41d4-a716-446655440000
CASES

echo ""
echo "=== YAML that cannot be checked (no PyYAML) fails ==="
R="$(new_repo yaml)"
printf '[project]\nname = "x"\n' >"$R/pyproject.toml"
printf 'key: value\n' >"$R/config.yml"
(cd "$R" && git add pyproject.toml config.yml)
run_hook "$R"
if [[ "$LAST_RC" -ne 0 ]] \
    && grep -q 'FAIL: YAML syntax: no python with PyYAML; 1 YAML file(s) not checked' <<<"$LAST_OUT" \
    && grep -q 'install it: pyyaml' <<<"$LAST_OUT"; then
    pass "python3 without PyYAML: the unchecked YAML fails, with the ways out"
else
    fail "unchecked YAML (rc=$LAST_RC): $LAST_OUT"
fi
mkdir -p "$R/.venv/bin"
cat >"$R/.venv/bin/python" <<'MOCK'
#!/bin/bash
if [[ "${1:-}" == "-c" && "$2" == "import yaml" ]]; then exit 0; fi
shift 2
! grep -H 'BAD' "$@"
MOCK
chmod +x "$R/.venv/bin/python"
printf 'key: BAD\n' >"$R/config.yml"
(cd "$R" && git add config.yml)
run_hook "$R"
if [[ "$LAST_RC" -ne 0 ]] && grep -q 'FAIL: YAML syntax' <<<"$LAST_OUT" \
    && grep -q 'config.yml' <<<"$LAST_OUT"; then
    pass "venv python with PyYAML is preferred and catches invalid YAML"
else
    fail "invalid YAML not caught via venv python (rc=$LAST_RC): $LAST_OUT"
fi

echo ""
echo "=== ruff resolves the project's pinned copy, never PATH ==="
R="$(new_repo ruff-venv)"
printf '[project]\nname = "x"\n' >"$R/pyproject.toml"
mkdir -p "$R/.venv/bin"
cat >"$R/.venv/bin/ruff" <<'MOCK'
#!/bin/bash
echo "venv-ruff $*" >>"${CPF_TEST_LOG:-/dev/null}"
exit 0
MOCK
chmod +x "$R/.venv/bin/ruff"
printf 'x = 1\n' >"$R/app.py"
(cd "$R" && git add pyproject.toml app.py)
: >"$WORKDIR/ruff.log"
run_hook "$R" CPF_TEST_LOG="$WORKDIR/ruff.log"
if grep -q '^venv-ruff check --force-exclude app.py' "$WORKDIR/ruff.log" \
    && grep -q '^venv-ruff format --check --force-exclude app.py' "$WORKDIR/ruff.log" \
    && ! grep -q 'PATH-ruff' "$WORKDIR/ruff.log"; then
    pass ".venv/bin/ruff runs check and format --check; PATH ruff unused"
else
    fail "ruff resolution: $(tr '\n' ';' <"$WORKDIR/ruff.log")"
fi

R="$(new_repo ruff-uv)"
printf '[project]\nname = "x"\n' >"$R/pyproject.toml"
printf 'version = 1\n\n[[package]]\nname = "ruff"\nversion = "0.9.0"\n' >"$R/uv.lock"
printf 'x = 1\n' >"$R/app.py"
# No .venv: a project whose toolchain sync is its own command (here one
# that creates no .venv) and has synced, so the toolchain is current.
printf '{"hooks": {}, "toolchain": {"sync_command": "true"}}\n' >"$R/.cpf/policy.json"
(cd "$R" && PATH="$BIN:$PATH" bash .cpf/runtime/pins.sh ensure >/dev/null 2>&1)
(cd "$R" && git add pyproject.toml uv.lock app.py)
: >"$WORKDIR/ruff.log"
run_hook "$R" CPF_TEST_LOG="$WORKDIR/ruff.log"
if grep -qE '^uv run --frozen --project .*/ruff-uv ruff check --force-exclude app.py' "$WORKDIR/ruff.log" \
    && ! grep -q 'PATH-ruff' "$WORKDIR/ruff.log"; then
    pass "no .venv: ruff runs via uv run --frozen (lock untouched)"
else
    fail "uv fallback: $(tr '\n' ';' <"$WORKDIR/ruff.log")"
fi

R="$(new_repo ruff-none)"
printf '[project]\nname = "x"\n' >"$R/pyproject.toml"
printf 'x = 1\n' >"$R/app.py"
(cd "$R" && git add pyproject.toml app.py)
: >"$WORKDIR/ruff.log"
run_hook "$R" CPF_TEST_LOG="$WORKDIR/ruff.log"
if ! grep -q 'PATH-ruff' "$WORKDIR/ruff.log"; then
    pass "no .venv and no uv.lock: PATH ruff is not used"
else
    fail "PATH ruff used without a pinned copy"
fi

echo ""
echo "=== no projected runtime: the commit fails with a rebase hint ==="
R="$(new_repo no-runtime)"
rm -rf "$R/.cpf/runtime"
printf 'x = 1\n' >"$R/app.py"
(cd "$R" && git add app.py)
run_hook "$R"
if [[ "$LAST_RC" -ne 0 ]] && grep -q 'predates the cpf checks runtime' <<<"$LAST_OUT" \
    && grep -q 'git rebase ' <<<"$LAST_OUT" && grep -q -- '--no-verify' <<<"$LAST_OUT"; then
    pass "missing runtime: commit blocked, rebase and --no-verify named"
else
    fail "missing runtime (rc=$LAST_RC): $LAST_OUT"
fi

echo ""
echo "=== install-hooks.sh works from a git worktree ==="
R="$(new_repo wt-main)"
(cd "$R" && git commit -q --allow-empty --no-verify -m "chore: base" \
    && git worktree add -q "$WORKDIR/wt-linked" -b feat/wt 2>/dev/null)
mkdir -p "$WORKDIR/wt-linked/.cpf"
cp -R "$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/scripts" "$WORKDIR/wt-linked/.cpf/scripts"
rc=0
(cd "$WORKDIR/wt-linked" && bash .cpf/scripts/install-hooks.sh) >/dev/null 2>&1 || rc=$?
HOOKS_DIR="$(cd "$WORKDIR/wt-linked" && git rev-parse --path-format=absolute --git-path hooks)"
if [[ "$rc" -eq 0 && -x "$HOOKS_DIR/pre-commit" && -x "$HOOKS_DIR/commit-msg" ]]; then
    pass "hooks installed into the repository's hooks dir from a worktree"
else
    fail "install-hooks.sh in a worktree (rc=$rc, hooks dir $HOOKS_DIR)"
fi

echo ""
echo "=== the hook applies the shared name and content rules ==="
# The rules themselves are tested in test-hooks.sh.
R="$(new_repo shared)"
staged() {
    git -C "$R" rm -rq --cached . >/dev/null 2>&1
    mkdir -p "$R/$(dirname "$1")"
    printf '%s\n' "$2" >"$R/$1"
    git -C "$R" add -f -- "$1"
    run_hook "$R"
}
for f in .aws/config sub/.aws/config gcloud-prod.json server.pem .env.production; do
    staged "$f" "x"
    if [[ "$LAST_RC" -ne 0 ]] && grep -qF "Forbidden file: $f" <<<"$LAST_OUT"; then
        pass "forbidden name: $f"
    else
        fail "name not blocked: $f: $LAST_OUT"
    fi
done
staged .env.production.example "KEY="
if ! grep -q 'Forbidden' <<<"$LAST_OUT"; then
    pass ".env.production.example is a template"
else
    fail ".env.production.example blocked"
fi
staged key.txt "-----BEGIN RSA PRIV""ATE KEY-----"
if grep -q 'SECRET: private key in key.txt' <<<"$LAST_OUT"; then
    pass "private key header blocked"
else
    fail "private key header: $LAST_OUT"
fi
staged conf.json "{\"$kw\": \"hunter2hunter2\"}"
if grep -q 'SECRET: Possible credential assignment in conf.json' <<<"$LAST_OUT"; then
    pass "quoted JSON key blocked"
else
    fail "quoted JSON key: $LAST_OUT"
fi
staged ui.ts "const $kw = \"Password is required\";"
if ! grep -q 'SECRET' <<<"$LAST_OUT"; then
    pass "text for people is no credential"
else
    fail "UI text blocked: $LAST_OUT"
fi
printf 'gr\374n k=AKI%s\n' "AABCDEFGHIJKLMNOP" >"$R/latin1.txt"
git -C "$R" add latin1.txt
run_hook "$R"
if grep -q 'SECRET: AWS key pattern in latin1.txt' <<<"$LAST_OUT"; then
    pass "a key after an invalid UTF-8 byte is found"
else
    fail "key after an invalid UTF-8 byte: $LAST_OUT"
fi
# The tools of a stock Mac in a UTF-8 locale: its tr stops at a byte that is
# not valid UTF-8, and every image was rejected.
STOCK_BASH="$(command -v bash)"
[[ "$(uname -s)" != Darwin ]] || STOCK_BASH=/bin/bash
stock_hook() {
    LAST_RC=0
    LAST_OUT="$(cd "$R" && env -i HOME="$HOME" LANG=en_US.UTF-8 PATH="/usr/bin:/bin:$BIN:/usr/local/bin" \
        "$STOCK_BASH" "$HOOK" 2>&1)" || LAST_RC=$?
}
git -C "$R" rm -rq --cached . >/dev/null 2>&1
printf '\211PNG\r\n\032\n\000\000\000\rIHDR\377\376\000\351' >"$R/img.png"
printf 'caf\351\n' >"$R/latin1.txt"
git -C "$R" add img.png latin1.txt
stock_hook
if [[ "$LAST_RC" -eq 0 ]]; then
    pass "a binary and a Latin-1 file can be committed"
else
    fail "binary and Latin-1 files (rc=$LAST_RC): $LAST_OUT"
fi
printf '\211PNG\000\377 k=AKI%s \000' "AABCDEFGHIJKLMNOP" >"$R/img.png"
git -C "$R" add img.png
stock_hook
if [[ "$LAST_RC" -ne 0 ]] && grep -q 'SECRET: AWS key pattern in img.png' <<<"$LAST_OUT"; then
    pass "a key in a binary file is found"
else
    fail "a key in a binary file (rc=$LAST_RC): $LAST_OUT"
fi
# All files are scanned in one go; each finding names its file.
git -C "$R" rm -rq --cached . >/dev/null 2>&1
mkdir -p "$R/many"
for ((i = 0; i < 1000; i++)); do echo "line $i of a token: text" >"$R/many/f$i.txt"; done
git -C "$R" add many
START="$SECONDS"
stock_hook
TOOK=$((SECONDS - START))
if [[ "$LAST_RC" -eq 0 && "$TOOK" -le 10 ]]; then
    pass "1000 small files"
else
    fail "1000 small files (rc=$LAST_RC, $TOOK s): $LAST_OUT"
fi
printf 'k=AKI%s' "AABCDEFGHIJKLMNOP" | tee "$R/many/f0.txt" "$R/many/f999.txt" >"$R/many/f500.txt"
printf '%s' "-----BEGIN RSA PRIV" >"$R/many/f600.txt"
printf '%s\n' "ATE KEY-----" >"$R/many/f601.txt"
git -C "$R" add many
stock_hook
if [[ "$LAST_RC" -ne 0 && "$(grep -c 'SECRET:' <<<"$LAST_OUT")" -eq 3 ]] \
    && grep -q 'in many/f0.txt' <<<"$LAST_OUT" && grep -q 'in many/f500.txt' <<<"$LAST_OUT" \
    && grep -q 'in many/f999.txt' <<<"$LAST_OUT"; then
    pass "three secrets in 1000 files are found, each in its file"
else
    fail "three secrets in 1000 files (rc=$LAST_RC): $LAST_OUT"
fi
printf '%s = "%s"\n' "$kw" "s3cr3tvalue9" >"$R/made-up.py"
git -C "$R" add made-up.py
stock_hook
if grep -q 'A made-up value passes when it says so' <<<"$LAST_OUT"; then
    pass "a credential assignment: the message has a way out for made-up values"
else
    fail "no way out for made-up values: $LAST_OUT"
fi
git -C "$R" rm -qf --cached made-up.py
rm -f "$R/made-up.py"
stock_hook
if grep -q 'Pre-commit failed: 3 finding(s) marked SECRET or BLOCKED above' <<<"$LAST_OUT"; then
    pass "the last line says that the linters' summary does not count them"
else
    fail "the last line of a refused commit: $(tail -3 <<<"$LAST_OUT")"
fi
git -C "$R" rm -rqf --cached many >/dev/null 2>&1
rm -rf "$R/many"
git -C "$R" add latin1.txt
# An object git cannot read is a failed check.
BLOB="$(git -C "$R" rev-parse :latin1.txt)"
mv "$R/.git/objects/${BLOB:0:2}/${BLOB:2}" "$WORKDIR/blob"
stock_hook
if [[ "$LAST_RC" -ne 0 ]] && grep -q 'cannot read the staged content of latin1.txt' <<<"$LAST_OUT"; then
    pass "staged content that cannot be read fails"
else
    fail "unreadable staged content (rc=$LAST_RC): $LAST_OUT"
fi
mv "$WORKDIR/blob" "$R/.git/objects/${BLOB:0:2}/${BLOB:2}"
rm "$R/.cpf/runtime/lib/cpf-secrets.sh"
run_hook "$R"
if [[ "$LAST_RC" -ne 0 ]] && grep -q 'cpf-secrets.sh is missing' <<<"$LAST_OUT"; then
    pass "a runtime without the rules fails the commit"
else
    fail "a runtime without the rules (rc=$LAST_RC): $LAST_OUT"
fi

echo ""
echo "=== shellcheck the hook ==="
if "$SHELLCHECK" -x "$HOOK" >/dev/null 2>&1; then
    pass "shellcheck clean"
else
    fail "shellcheck reported issues"
    "$SHELLCHECK" -x "$HOOK" || true
fi


echo ""
echo "=== projects below the top of the repository ==="
MONO="$WORKDIR/mono"
mkdir "$MONO"
git -C "$MONO" init -q -b feat
for sub in "app one" two; do
    mkdir -p "$MONO/$sub/.cpf"
    cp -R "$REPO_ROOT"/.claude-plugin/scaffold/common/.cpf/{runtime,scripts} "$MONO/$sub/.cpf/"
    printf '{"hooks":{"verify-quality":{"orchestrator":"none","severity":"error"}}}\n' >"$MONO/$sub/.cpf/policy.json"
    (cd "$MONO/$sub" && bash .cpf/scripts/install-hooks.sh) >/dev/null 2>&1
done
mono_commit() { # <expected 0|1> <message> <what>
    local rc=0 out
    out="$(cd "$MONO" && git add -A && git commit -qm "$2" 2>&1)" || rc=$?
    if [[ "$rc" -eq "$1" ]]; then pass "$3"; else fail "$3 (rc=$rc): $out"; fi
}
mono_commit 0 "chore: start" "two projects below the top: a commit passes"
printf 'broken: [\n' >"$MONO/two/a.yml"
mono_commit 1 "feat: x" "a bad file in the second project blocks"
rm "$MONO/two/a.yml"
echo x >"$MONO/app one/t.txt"
mono_commit 1 "not conventional" "the commit rules apply"
mono_commit 0 "feat: good" "and a good message passes"

echo ""
echo "$PASSED of $TOTAL tests passed"
if [[ "$FAILED" -eq 0 ]]; then
    exit 0
else
    exit 1
fi
