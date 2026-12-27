#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# The scaffold and the older tools it meets in a project. This repo pins the
# newest shellcheck, so its own lint does not see what another version says.
# - Every shell file of the scaffold is clean with the oldest and newest
#   version of shellcheck cpf has checksums for, and with the one on PATH, if
#   any (on GitHub's runners the distribution's, which is older).
# - The secret and file-name rules in the pre-commit of every release since
#   alpha.10 pass every file of the scaffold: a project that keeps its edited
#   hook commits the upgrade through it.
#
# Downloads shellcheck through cpf's own checksum-verified download, once per
# version. Requires the release tags (git fetch --tags).

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SCAFFOLD="${CPF_TEST_PLUGIN:-$REPO_ROOT/.claude-plugin}/scaffold"
INSTALLER="$SCAFFOLD/common/.cpf/runtime/lib/cpf-shellcheck.sh"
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
WORK="$(mktemp -d)"
WORK="$(cd -P "$WORK" && pwd -P)"
trap 'rm -rf "${WORK:?}"' EXIT

echo "=== shellcheck ==="
FILES=()
while IFS= read -r f; do FILES+=("$f"); done < <(
    cd "$SCAFFOLD" && find . -type f \( -name '*.sh' -o -path '*/scripts/hooks/*' \) | LC_ALL=C sort
)
if [[ "${#FILES[@]}" -ge 15 ]]; then pass "${#FILES[@]} shell files"; else fail "only ${#FILES[@]} shell files"; fi
lint() { # <label> <shellcheck>
    local out n
    # As cpf runs it, and as the hooks up to alpha.13 did, without -x.
    if out="$(cd "$SCAFFOLD" && "$2" -x -f gcc "${FILES[@]}" 2>&1 && "$2" -f gcc "${FILES[@]}" 2>&1)"; then
        pass "$1: the scaffold is clean"
    else
        n="$(grep -c . <<<"$out")"
        fail "$1: $n finding(s)"
        head -n 20 <<<"$out" | sed 's/^/    /'
    fi
}
VERSIONS="$(sed -nE 's|^ *([0-9]+\.[0-9]+\.[0-9]+)/linux\.x86_64\).*|\1|p' "$INSTALLER" \
    | sort -t. -k1,1n -k2,2n -k3,3n)"
if [[ "$(grep -c . <<<"$VERSIONS")" -ge 2 ]]; then
    pass "versions with checksums: $(tr '\n' ' ' <<<"$VERSIONS")"
else
    fail "cannot read the versions from cpf-shellcheck.sh: [$VERSIONS]"
fi
while IFS= read -r v <&3; do
    mkdir -p "$WORK/$v"
    echo "shellcheck $v" >"$WORK/$v/.tool-versions"
    if bin="$(CPF_PROJECT_ROOT="$WORK/$v" bash "$INSTALLER" --print-path 2>"$WORK/err")"; then
        lint "shellcheck $v" "$bin"
    elif [[ -n "${CI:-}" ]]; then
        fail "shellcheck $v cannot be downloaded: $(tail -n 1 "$WORK/err")"
    else
        echo "SKIP: shellcheck $v cannot be downloaded: $(tail -n 1 "$WORK/err")"
    fi
done 3< <(sed -n '1p;$p' <<<"$VERSIONS")
if bin="$(_cpf_test_real_bin shellcheck)" \
    && v="$("$bin" --version 2>/dev/null | sed -n 's/^version: //p')" && [[ -n "$v" ]]; then
    lint "shellcheck $v from PATH" "$bin"
else
    echo "SKIP: no other shellcheck on PATH"
fi

echo ""
echo "=== the pre-commit rules of the releases ==="
TAGS="$(git -C "$REPO_ROOT" tag -l 'v0.1.0-alpha.1[0-4]' --sort=version:refname)"
if [[ -z "$TAGS" ]]; then
    if [[ -n "${CI:-}" ]]; then fail "no release tags (git fetch --tags)"; else echo "SKIP: no release tags (git fetch --tags)"; fi
fi
ALL=()
while IFS= read -r f; do ALL+=("${f#./}"); done < <(cd "$SCAFFOLD" && find . -type f | LC_ALL=C sort)
for tag in $TAGS; do
    hook="$WORK/$tag"
    for f in .cpf/scripts/hooks/pre-commit scripts/hooks/pre-commit; do
        git -C "$REPO_ROOT" show "$tag:.claude-plugin/scaffold/common/$f" >"$hook" 2>/dev/null && break
    done
    # The two rule functions of that hook. It reads the file with `git show`.
    # Without pipefail: with it, `echo | grep -q` misses a match early in a
    # large file.
    {
        echo "git() { cat \"\$CPF_TEST_FILE\"; }"
        awk '/^check_(forbidden_files|for_secrets)\(\) \{/ { on = 1 } on { print } /^\}/ { on = 0 }' "$hook"
    } >"$hook.rules"
    out="$(
        set +o pipefail
        # shellcheck disable=SC1090
        source "$hook.rules"
        printf 'password = "%s"\n' abcdefgh1 >"$WORK/secret"
        export CPF_TEST_FILE="$WORK/secret" # read by git() above
        ! check_for_secrets x 2>/dev/null || echo "the rules do not find a password"
        check_forbidden_files .env && echo "the rules let .env pass"
        for f in "${ALL[@]}"; do
            CPF_TEST_FILE="$SCAFFOLD/$f"
            check_forbidden_files "${f#*/}" || echo "BLOCKED: Forbidden file: $f"
            check_for_secrets "$f"
        done 2>&1
    )"
    if [[ -z "$out" ]]; then
        pass "$tag: its hook accepts all ${#ALL[@]} files"
    else
        fail "$tag: its hook refuses:"
        while IFS= read -r line; do echo "    $line"; done <<<"$out"
    fi
done

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
