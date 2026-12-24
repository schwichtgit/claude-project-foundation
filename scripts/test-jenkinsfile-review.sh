#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# The Jenkinsfile at init and upgrade (INFRA-028): one file that cpf ships
# and the project extends. It goes through cpf-managed-file.sh.
# - the project's own stages are never lost: a three-way merge, or the file
#   is kept and the new version is pending;
# - what is shown before the question names the project's own changes;
# - init seeds the baseline; a symlink is never written through.

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CPF="$REPO_ROOT/.claude-plugin"
MF="$CPF/lib/cpf-managed-file.sh"
NEW="$CPF/scaffold/jenkins/Jenkinsfile"
TIERS="$CPF/upgrade-tiers.json"
FROM_TAG="v0.1.0-alpha.14"
J=Jenkinsfile
# The helpers run with the system bash: 3.2 on macOS.
bash() { /bin/bash "$@"; }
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

echo "=== tiers ==="
expect "Jenkinsfile is review tier only" \
    "$(jq -r '[.tiers | to_entries[] | select(.value | index("Jenkinsfile")) | .key] | join(" ")' "$TIERS")" review
expect "the records of an upgrade are skip tier" \
    "$(jq -r '[.tiers.skip[] | select(. == ".cpf/upstream-cache/" or . == ".cpf/kept-files.txt")] | length' "$TIERS")" 2

git -C "$REPO_ROOT" rev-parse -q --verify "refs/tags/$FROM_TAG" >/dev/null \
    || cpf_test_skip "tag $FROM_TAG not available (git fetch --tags)"
git -C "$REPO_ROOT" show "$FROM_TAG:.claude-plugin/scaffold/jenkins/Jenkinsfile" >"$WORK/old"
if cmp -s "$WORK/old" "$NEW"; then
    fail "the Jenkinsfile did not change since $FROM_TAG: these tests need a change"
fi
P=""
project() { # <name>: alpha.14's Jenkinsfile with its baseline
    P="$WORK/$1"
    mkdir -p "$P/.cpf/upstream-cache"
    cp "$WORK/old" "$P/$J"
    cp "$WORK/old" "$P/.cpf/upstream-cache/$J"
}
own_stage() { # the project's test stage and a stage of its own
    awk '
        /No test command configured/ { print "                sh \047make LOCAL_TEST\047"; next }
        { print }
        /^        \/\/ keeps it for a manual merge\./ { mark = 1 }
        mark && /^        \/\/ =+$/ {
            print "        stage(\047Deploy\047) {\n            steps { sh \047make LOCAL_DEPLOY\047 }\n        }"
            mark = 0
        }' "$1"
}
mf() { # <command>: RC, OUT
    RC=0
    OUT="$(bash "$MF" "$1" "$P" "$J" "$NEW" 2>&1)" || RC=$?
}
sums() { (cd "$P" && find . -type f -exec cksum {} + | LC_ALL=C sort -k3); }

echo ""
echo "=== init seeds the baseline ==="
P="$WORK/fresh"
mkdir -p "$P"
mf apply
if [[ "$RC" -eq 0 ]] && cmp -s "$P/$J" "$NEW" && cmp -s "$P/.cpf/upstream-cache/$J" "$NEW"; then
    pass "no Jenkinsfile: installed with its baseline"
else
    fail "no Jenkinsfile: rc $RC, $OUT"
fi
echo "// ours" >>"$P/$J"
mf status
expect "the first edit after init is no question for upgrade" "$OUT" unchanged

echo ""
echo "=== an unedited Jenkinsfile ==="
project clean
mf status
expect "alpha.14's file" "$OUT" clean
rm "$P/.cpf/upstream-cache/$J"
mf status
expect "alpha.14's file without a baseline (init did not seed one)" "$OUT" clean
mf preview
if grep -q '^No local changes' <<<"$OUT" && grep -q '^+.*CHANGE_FORK' <<<"$OUT"; then
    pass "preview shows what the new version changes"
else
    fail "preview of an unedited file: $(head -5 <<<"$OUT")"
fi
mf keep
mf status
expect "the user says no: not asked again" "$OUT" kept
mf preview
if grep -q '^No local changes' <<<"$OUT"; then pass "and preview still works"; else fail "preview after keep: $(head -3 <<<"$OUT")"; fi
mf merge
if [[ "$RC" -eq 0 || "$RC" -eq 3 ]] && ! grep -q LOCAL "$P/$J"; then pass "merge of a kept, unedited file does no harm"; else fail "merge: $RC $OUT"; fi
project clean2
mf apply
if [[ "$RC" -eq 0 ]] && cmp -s "$P/$J" "$NEW"; then pass "the user says yes: taken"; else fail "apply: rc $RC, $OUT"; fi

echo ""
echo "=== the project's own stages ==="
project own
own_stage "$WORK/old" >"$P/$J"
expect "the fixture has two own stages" "$(grep -c LOCAL_ "$P/$J")" 2
before="$(sums)"
mf status
expect "status" "$OUT" modified
mf preview
if grep -q '^+.*LOCAL_DEPLOY' <<<"$OUT" && grep -q '^+.*LOCAL_TEST' <<<"$OUT" \
    && grep -q 'accept would discard' <<<"$OUT" && grep -q '^merge: possible' <<<"$OUT" \
    && grep -q '^+.*CHANGE_FORK' <<<"$OUT"; then
    pass "preview names the own stages, and what the merge changes"
else
    fail "preview: $OUT"
fi
mf apply
expect "apply refuses" "$RC" 3
expect "none of this writes anything" "$(sums)" "$before"
mf merge
if [[ "$RC" -eq 0 && "$(grep -c LOCAL_ "$P/$J")" -eq 2 ]] && grep -q CHANGE_FORK "$P/$J" \
    && ! grep -q '^<<<<<<<' "$P/$J" && cmp -s "$P/.cpf/upstream-cache/$J" "$NEW"; then
    pass "merge: new version taken, both stages kept"
else
    fail "merge: rc $RC, $OUT"
fi
expect "merge: the file is the new version with the own stages" \
    "$(diff -u "$NEW" "$P/$J" | grep -c '^-[^-]')" 1 # the placeholder that LOCAL_TEST replaced
mf status
expect "the next upgrade has nothing to ask" "$OUT" unchanged

project conflict
sed 's/^\(  *\)bash .cpf\/runtime\/commit-check.sh --range .*/\1echo LOCAL_RULES/' "$WORK/old" >"$P/$J"
cp "$P/$J" "$WORK/conflict.orig"
mf preview
if grep -q '^merge: not possible, both sides' <<<"$OUT" && grep -q '^+.*LOCAL_RULES' <<<"$OUT"; then
    pass "changes in the same lines: preview says so and shows both"
else
    fail "conflict preview: $OUT"
fi
mf merge
if [[ "$RC" -eq 3 ]] && cmp -s "$P/$J" "$WORK/conflict.orig"; then pass "conflict: merge refuses, file unchanged"; else fail "conflict: rc $RC"; fi
mf keep
if cmp -s "$P/$J" "$WORK/conflict.orig" && cmp -s "$P/.cpf/pending/$J" "$NEW"; then
    pass "conflict: kept, the new version is pending"
else
    fail "conflict: keep: $OUT"
fi
mf status
expect "conflict: not asked again" "$OUT" kept
if grep -q '^kept: Jenkinsfile ' <<<"$(bash "$MF" kept "$P" "$CPF/scaffold")"; then
    pass "conflict: listed until it is resolved"
else
    fail "conflict: not listed"
fi

echo ""
echo "=== a Jenkinsfile that is not cpf's ==="
P="$WORK/foreign"
mkdir -p "$P"
echo "node { stage('LOCAL_BUILD') { sh 'make' } }" >"$P/$J"
mf status
expect "status" "$OUT" unknown
mf preview
if grep -q '^-node.*LOCAL_BUILD' <<<"$OUT" && grep -q 'merge: not possible' <<<"$OUT"; then
    pass "preview shows that accept would discard it"
else
    fail "foreign preview: $(head -5 <<<"$OUT")"
fi
mf merge
if [[ "$RC" -eq 3 ]] && grep -q LOCAL_BUILD "$P/$J"; then pass "merge refuses"; else fail "foreign merge: rc $RC"; fi

echo ""
echo "=== a symlink is never written through ==="
project linked
mv "$P/$J" "$WORK/shared"
echo "// LOCAL shared" >>"$WORK/shared"
cp "$WORK/shared" "$WORK/shared.orig"
ln -s ../shared "$P/$J"
mf status
expect "status" "$OUT" symlink
for c in apply merge keep; do
    mf "$c"
    if cmp -s "$WORK/shared" "$WORK/shared.orig" && [[ -L "$P/$J" ]]; then pass "$c leaves the link and its target"; else fail "$c wrote through the link"; fi
done

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
