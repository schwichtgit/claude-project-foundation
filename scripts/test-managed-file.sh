#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# Tests for .claude-plugin/lib/cpf-managed-file.sh: upgrade of
# overwrite-tier files must never silently discard local edits.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Pinned shellcheck (.tool-versions); never the OS binary.
SHELLCHECK="$REPO_ROOT/scripts/shellcheck.sh"
MF="$REPO_ROOT/.claude-plugin/lib/cpf-managed-file.sh"
REL=".github/workflows/ci-base.yml"

# The helpers run with the system bash: 3.2 on macOS.
bash() { /bin/bash "$@"; }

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
WORKDIR="$(mktemp -d 2>/dev/null || mktemp -d -t 'cpf-mf')"

printf 'upstream: v1\n' >"$WORKDIR/v1.yml"
printf 'upstream: v2\n' >"$WORKDIR/v2.yml"

new_project() {
    local dir="$WORKDIR/$1"
    mkdir -p "$dir"
    printf '%s\n' "$dir"
}

status_is() {
    local label="$1" dir="$2" new="$3" want="$4" rel="${5:-$REL}" got
    got="$(bash "$MF" status "$dir" "$rel" "$new")"
    if [[ "$got" == "$want" ]]; then
        pass "$label: status $want"
    else
        fail "$label: status expected $want, got $got"
    fi
}

echo "=== review tier: asked once per version ==="
P="$(new_project review)"
T="$WORKDIR/template.yml"
printf 'a:\n  b: 1\n' >"$T"
F=.github/dependabot.yml
review() { # <label> <expected exit code> <expected first line>
    local rc=0 out
    out="$(bash "$MF" review "$P" "$F" "$T" 2>&1)" || rc=$?
    # Without the time in the header of a diff.
    if [[ "$rc" -eq "$2" && "${out%%[$'\n\t']*}" == "$3" ]]; then pass "review: $1"; else fail "review: $1 (exit $rc): $out"; fi
}
review "a file the project does not have" 1 "missing: $F"
bash "$MF" decline "$P" "$F" "$T" >/dev/null
review "missing, and the answer was no" 0 "declined: $F"
if [[ ! -e "$P/$F" && ! -e "$P/.cpf/pending" ]]; then pass "decline writes the record only"; else fail "decline wrote a file"; fi
if [[ "$(bash "$MF" kept "$P" "$REPO_ROOT/.claude-plugin/scaffold")" == "No cpf file waits for a merge." ]]; then
    pass "a declined file is no reminder to merge"
else
    fail "a declined file is listed as kept"
fi
printf 'a:\n  b: 2\n' >"$T"
review "a new version is asked about" 1 "missing: $F"
mkdir -p "$P/.github"
cp "$T" "$P/$F"
review "the same content" 0 ""
printf 'a:\n  b: ours\n' >"$P/$F"
review "an edited file" 1 "--- $P/$F"
bash "$MF" decline "$P" "$F" "$T" >/dev/null
review "and the answer was no" 0 "declined: $F"
printf 'a:\n  b: 3\n' >"$T"
review "until cpf changes it" 1 "--- $P/$F"
# An accepted file in the style of a project with an indentation of four.
mkdir -p "$P/node_modules/.bin"
cat >"$P/node_modules/.bin/prettier" <<'EOF'
#!/bin/sh
case "$*" in *--stdin-filepath*.yml) exec sed 's/^  /    /' ;; esac
exit 2
EOF
chmod +x "$P/node_modules/.bin/prettier"
printf 'a:\n    b: 3\n' >"$P/$F"
review "accepted, and formatted by the project's prettier" 0 ""
printf 'a:\n    b: 3\n    c: 4\n' >"$P/$F"
out="$(bash "$MF" review "$P" "$F" "$T")"
if [[ "$(grep -c '^[-+][^-+]' <<<"$out")" -eq 1 ]]; then pass "review: the diff leaves the style out"; else fail "review: the diff has the style: $out"; fi
F=.github/CODEOWNERS
cp "$T" "$P/$F"
echo "# ours" >>"$P/$F"
review "a file prettier does not know" 1 "--- $P/$F"

echo ""
echo "=== fresh project: missing -> apply installs and seeds cache ==="
P="$(new_project fresh)"
status_is "fresh" "$P" "$WORKDIR/v1.yml" missing
bash "$MF" apply "$P" "$REL" "$WORKDIR/v1.yml" >/dev/null
if cmp -s "$P/$REL" "$WORKDIR/v1.yml" && cmp -s "$P/.cpf/upstream-cache/$REL" "$WORKDIR/v1.yml"; then
    pass "apply wrote host file and baseline cache"
else
    fail "apply did not write host + cache"
fi
status_is "fresh after apply" "$P" "$WORKDIR/v1.yml" current

echo ""
echo "=== untouched file: clean -> apply upgrades ==="
status_is "untouched" "$P" "$WORKDIR/v2.yml" clean
bash "$MF" apply "$P" "$REL" "$WORKDIR/v2.yml" >/dev/null
if cmp -s "$P/$REL" "$WORKDIR/v2.yml" && cmp -s "$P/.cpf/upstream-cache/$REL" "$WORKDIR/v2.yml"; then
    pass "clean file replaced; cache advanced to v2"
else
    fail "clean file not upgraded"
fi

echo ""
echo "=== locally edited file: modified -> apply refuses, keep preserves ==="
P="$(new_project edited)"
bash "$MF" apply "$P" "$REL" "$WORKDIR/v1.yml" >/dev/null
printf 'upstream: v1\nlocal: pinned-sha-hardening\n' >"$P/$REL"
cp "$P/$REL" "$WORKDIR/edited.orig"
status_is "edited" "$P" "$WORKDIR/v2.yml" modified
RC=0
bash "$MF" apply "$P" "$REL" "$WORKDIR/v2.yml" >/dev/null 2>&1 || RC=$?
if [[ "$RC" -eq 3 ]] && cmp -s "$P/$REL" "$WORKDIR/edited.orig"; then
    pass "apply refused (rc=3) and left the edited file untouched"
else
    fail "apply on a modified file: rc=$RC, file changed=$(cmp -s "$P/$REL" "$WORKDIR/edited.orig" && echo no || echo yes)"
fi
OUT="$(bash "$MF" keep "$P" "$REL" "$WORKDIR/v2.yml")"
if cmp -s "$P/$REL" "$WORKDIR/edited.orig" \
    && cmp -s "$P/.cpf/pending/$REL" "$WORKDIR/v2.yml" \
    && grep -q "diff -u $REL .cpf/pending/$REL" <<<"$OUT"; then
    pass "keep: host untouched, upstream at .cpf/pending, merge hint printed"
else
    fail "keep did not preserve host / write pending"
fi
if [[ "$(cat "$P/.cpf/pending/.gitignore" 2>/dev/null)" == "*" ]]; then
    pass "keep makes .cpf/pending/ self-ignoring"
else
    fail ".cpf/pending/.gitignore missing"
fi
status_is "edited after keep" "$P" "$WORKDIR/v2.yml" kept
if cmp -s "$P/.cpf/upstream-cache/$REL.base" "$WORKDIR/v1.yml" && [[ ! -e "$P/.cpf/upstream-cache/$REL" ]]; then
    pass "keep leaves the baseline at the version the file was made from, under a name no linter looks for"
else
    fail "keep moved the baseline"
fi
RC=0
bash "$MF" apply "$P" "$REL" "$WORKDIR/v2.yml" >/dev/null 2>&1 || RC=$?
if [[ "$RC" -eq 3 ]] && cmp -s "$P/$REL" "$WORKDIR/edited.orig"; then
    pass "kept: apply refuses and leaves the file"
else
    fail "kept: apply rc $RC"
fi
printf 'upstream: v3\n' >"$WORKDIR/v3.yml"
status_is "edited, upstream moves again" "$P" "$WORKDIR/v3.yml" modified
# Upstream back at the baseline: nothing to take, the reminder goes.
bash "$MF" apply "$P" "$REL" "$WORKDIR/v1.yml" >/dev/null
if [[ ! -e "$P/.cpf/kept-files.txt" && ! -e "$P/.cpf/pending/$REL" && ! -e "$P/.cpf/upstream-cache/$REL.base" ]] \
    && cmp -s "$P/.cpf/upstream-cache/$REL" "$WORKDIR/v1.yml" && cmp -s "$P/$REL" "$WORKDIR/edited.orig"; then
    pass "unchanged upstream: the file stays, the reminder of another version goes"
else
    fail "unchanged upstream: record or pending copy left"
fi
sum1="$(cd "$P" && find . -type f -exec cksum {} + | sort)"
bash "$MF" apply "$P" "$REL" "$WORKDIR/v1.yml" >/dev/null
if [[ "$sum1" == "$(cd "$P" && find . -type f -exec cksum {} + | sort)" ]]; then
    pass "a second apply changes nothing"
else
    fail "a second apply changes something"
fi

echo ""
echo "=== kept: listed until it is resolved, also in a fresh clone ==="
SC="$WORKDIR/scaffold"
mkdir -p "$SC/common" "$SC/github/.github/workflows"
printf 'a: 1\nb: 1\nc: 1\nd: 1\ne: 1\nf: 1\n' >"$WORKDIR/b1.yml"
sed 's/^b: 1/b: 2/' "$WORKDIR/b1.yml" >"$SC/github/$REL"
NEW="$SC/github/$REL"
kept_project() { # <name>: edited (f), then kept against $NEW
    P="$(new_project "$1")"
    bash "$MF" apply "$P" "$REL" "$WORKDIR/b1.yml" >/dev/null
    sed 's/^f: 1/f: ours/' "$WORKDIR/b1.yml" >"$P/$REL"
    bash "$MF" keep "$P" "$REL" "$NEW" >/dev/null
}
kept_project listed
git init -q "$P"
git -C "$P" add -A
git -C "$P" commit -q -m "chore: x"
rm -rf "$WORKDIR/clone"
git clone -q "$P" "$WORKDIR/clone"
if [[ ! -e "$WORKDIR/clone/.cpf/pending" ]]; then pass "the pending copy is not committed"; else fail "the pending copy is committed"; fi
for i in first second; do
    OUT="$(bash "$MF" kept "$WORKDIR/clone" "$SC")"
    if [[ "$(grep -c "^kept: $REL .*merge .cpf/pending/$REL into it" <<<"$OUT")" == 1 ]] \
        && cmp -s "$WORKDIR/clone/.cpf/pending/$REL" "$NEW" && [[ -z "$(git -C "$WORKDIR/clone" status --porcelain)" ]]; then
        pass "fresh clone, $i run: listed, the pending copy is there, no other change"
    else
        fail "fresh clone, $i run: $OUT; $(git -C "$WORKDIR/clone" status --porcelain)"
    fi
done
echo "half merged" >>"$WORKDIR/clone/.cpf/pending/$REL"
bash "$MF" kept "$WORKDIR/clone" "$SC" >/dev/null
if grep -q 'half merged' "$WORKDIR/clone/.cpf/pending/$REL"; then pass "a pending copy the user works on is left alone"; else fail "the user's pending copy was replaced"; fi
P="$WORKDIR/clone"
status_is "fresh clone" "$P" "$NEW" kept
sed 's/^b: 1/b: 2/' "$P/$REL" >"$P/x" && mv "$P/x" "$P/$REL"
status_is "merged by hand" "$P" "$NEW" merged
OUT="$(bash "$MF" kept "$P" "$SC")"
if [[ "$OUT" == "No cpf file waits for a merge." ]]; then pass "merged by hand: no longer listed"; else fail "merged by hand: $OUT"; fi
bash "$MF" apply "$P" "$REL" "$NEW" >/dev/null
if [[ ! -e "$P/.cpf/kept-files.txt" && ! -e "$P/.cpf/upstream-cache/$REL.base" ]] && grep -q 'f: ours' "$P/$REL" && cmp -s "$P/.cpf/upstream-cache/$REL" "$NEW"; then
    pass "merged by hand: apply moves the baseline and keeps the edits"
else
    fail "merged by hand: apply"
fi
kept_project newer
sed 's/^c: 1/c: 2/' "$NEW" >"$SC/new.tmp" && mv "$SC/new.tmp" "$NEW"
if grep -q 'has a newer one than was offered: run /cpf:specforge upgrade' <<<"$(bash "$MF" kept "$P" "$SC")"; then
    pass "a newer plugin: says that upgrade has more"
else
    fail "a newer plugin: $(bash "$MF" kept "$P" "$SC")"
fi
OUT="$(bash "$MF" merge "$P" "$REL" "$NEW")"
if [[ "$(tr '\n' ' ' <"$P/$REL")" == "a: 1 b: 2 c: 2 d: 1 e: 1 f: ours " && ! -e "$P/.cpf/kept-files.txt" ]]; then
    pass "a later merge brings the changes of the skipped version too"
else
    fail "a later merge: $(tr '\n' ' ' <"$P/$REL") $OUT"
fi
kept_project theirs
bash "$MF" resolved "$P" "$REL" "$NEW" >/dev/null
status_is "resolved by the user" "$P" "$NEW" unchanged
if grep -q 'f: ours' "$P/$REL" && [[ "$(bash "$MF" kept "$P" "$SC")" == "No cpf"* ]]; then pass "resolved: file unchanged, not listed"; else fail "resolved"; fi
# A project that kept a file with alpha.14: baseline moved on, no record.
P="$(new_project old-keep)"
bash "$MF" apply "$P" "$REL" "$WORKDIR/b1.yml" >/dev/null
sed 's/^f: 1/f: ours/' "$WORKDIR/b1.yml" >"$P/$REL"
mkdir -p "$P/.cpf/pending/.github/workflows"
cp "$NEW" "$P/.cpf/pending/$REL"
cp "$NEW" "$P/.cpf/upstream-cache/$REL"
# Nobody knows whether the project saw this version: it is asked, not passed
# over, and the answer is recorded.
status_is "kept with alpha.14" "$P" "$NEW" modified
bash "$MF" keep "$P" "$REL" "$NEW" >/dev/null
status_is "kept with alpha.14, asked and kept again" "$P" "$NEW" kept
if grep -q "^kept: $REL" <<<"$(bash "$MF" kept "$P" "$SC")"; then pass "kept with alpha.14, asked and kept again: listed"; else fail "kept with alpha.14: not listed"; fi
sed 's/^d: 1/d: 2/' "$NEW" >"$WORKDIR/b4.yml"
RC=0
bash "$MF" merge "$P" "$REL" "$WORKDIR/b4.yml" >"$WORKDIR/out" 2>&1 || RC=$?
if [[ "$RC" -eq 3 ]] && grep -q 'cannot be merged (unknown)' "$WORKDIR/out" && ! grep -q 'd: 2' "$P/$REL"; then
    pass "kept with alpha.14: no merge on a baseline that never was merged"
else
    fail "kept with alpha.14: merge rc $RC: $(cat "$WORKDIR/out")"
fi
# .cpf/pending/ is git-ignored: after a branch switch the copy of the other
# branch is still there, and its record is not.
kept_project branches
git init -q -b kept "$P"
git -C "$P" add -A
git -C "$P" commit -q -m "chore: kept here"
git -C "$P" checkout -q -b other
git -C "$P" rm -q --cached .cpf/kept-files.txt ".cpf/upstream-cache/$REL.base"
rm -f "$P/.cpf/kept-files.txt" "$P/.cpf/upstream-cache/$REL.base"
cp "$WORKDIR/b1.yml" "$P/.cpf/upstream-cache/$REL"
git -C "$P" add -A
git -C "$P" commit -q -m "chore: never asked here"
status_is "a pending copy of another branch, no record" "$P" "$NEW" modified
OUT="$(bash "$MF" kept "$P" "$SC")"
if [[ "$OUT" == "No cpf file waits for a merge." ]]; then pass "a pending copy of another branch: not listed as kept"; else fail "a pending copy of another branch: $OUT"; fi
git -C "$P" checkout -q kept
status_is "back on the branch with the record" "$P" "$NEW" kept
# The same, but the first upgrade offers a newer version, which is kept.
P="$(new_project old-keep-newer)"
bash "$MF" apply "$P" "$REL" "$WORKDIR/b1.yml" >/dev/null
sed 's/^f: 1/f: ours/' "$WORKDIR/b1.yml" >"$P/$REL"
mkdir -p "$P/.cpf/pending/.github/workflows"
cp "$NEW" "$P/.cpf/pending/$REL"
cp "$NEW" "$P/.cpf/upstream-cache/$REL"
bash "$MF" keep "$P" "$REL" "$WORKDIR/b4.yml" >/dev/null
status_is "kept with alpha.14, a newer one kept now" "$P" "$WORKDIR/b4.yml" kept
RC=0
bash "$MF" merge "$P" "$REL" "$WORKDIR/b4.yml" >"$WORKDIR/out" 2>&1 || RC=$?
if [[ "$RC" -eq 3 ]] && grep -q 'no baseline' "$WORKDIR/out" && ! grep -q 'd: 2' "$P/$REL"; then
    pass "kept with alpha.14, a newer one kept now: no merge that loses the changes of the first"
else
    fail "kept with alpha.14, a newer one kept now: merge rc $RC: $(tr '\n' ' ' <"$P/$REL")"
fi
P="$(new_project record-link)"
bash "$MF" apply "$P" "$REL" "$WORKDIR/b1.yml" >/dev/null
echo "x: ours" >>"$P/$REL"
ln -s "$WORKDIR/elsewhere" "$P/.cpf/kept-files.txt"
if ! bash "$MF" keep "$P" "$REL" "$NEW" >/dev/null 2>&1 && [[ ! -e "$WORKDIR/elsewhere" ]]; then
    pass "a symlinked record is not written through"
else
    fail "a symlinked record was written through"
fi

echo ""
echo "=== project from before the cache existed: unknown -> refused ==="
P="$(new_project legacy)"
mkdir -p "$P/.github/workflows"
printf 'upstream: v0\nlocal: a year of CI changes\n' >"$P/$REL"
cp "$P/$REL" "$WORKDIR/legacy.orig"
status_is "legacy" "$P" "$WORKDIR/v2.yml" unknown
RC=0
bash "$MF" apply "$P" "$REL" "$WORKDIR/v2.yml" >/dev/null 2>&1 || RC=$?
if [[ "$RC" -eq 3 ]] && cmp -s "$P/$REL" "$WORKDIR/legacy.orig"; then
    pass "unknown baseline: apply refused, customized file untouched"
else
    fail "unknown baseline: apply rc=$RC or file changed"
fi

echo ""
echo "=== accept replaces on explicit choice ==="
bash "$MF" accept "$P" "$REL" "$WORKDIR/v2.yml" >/dev/null
if cmp -s "$P/$REL" "$WORKDIR/v2.yml" && [[ ! -e "$P/.cpf/pending/$REL" ]]; then
    pass "accept replaced the file and cleared pending"
else
    fail "accept did not replace the file"
fi

echo ""
echo "=== executable bit follows the new file ==="
P="$(new_project execbit)"
printf '#!/bin/bash\necho hook\n' >"$WORKDIR/hook"
chmod +x "$WORKDIR/hook"
bash "$MF" apply "$P" ".cpf/scripts/hooks/pre-commit" "$WORKDIR/hook" >/dev/null
if [[ -x "$P/.cpf/scripts/hooks/pre-commit" ]]; then
    pass "installed hook is executable"
else
    fail "installed hook lost its executable bit"
fi

echo ""
echo "=== no baseline, host matches a released version: clean ==="
P="$(new_project released)"
mkdir -p "$P/.github/workflows"
cp "$WORKDIR/v1.yml" "$P/$REL"
V1SUM="$( (sha256sum "$WORKDIR/v1.yml" 2>/dev/null || shasum -a 256 "$WORKDIR/v1.yml") | cut -d' ' -f1)"
printf '{"%s": ["%s"]}\n' "$REL" "$V1SUM" >"$WORKDIR/known.json"
export CPF_MF_KNOWN="$WORKDIR/known.json"
status_is "released v1, no cache" "$P" "$WORKDIR/v2.yml" clean
bash "$MF" apply "$P" "$REL" "$WORKDIR/v2.yml" >/dev/null
if cmp -s "$P/$REL" "$WORKDIR/v2.yml"; then
    pass "untouched released version upgraded without prompting"
else
    fail "released version not upgraded"
fi
printf 'upstream: v1\nlocal: edit\n' >"$P/other.yml"
REL2="other.yml"
if [[ "$(bash "$MF" status "$P" "$REL2" "$WORKDIR/v2.yml")" == "unknown" ]]; then
    pass "edited file with no baseline still reports unknown"
else
    fail "edited file with no baseline not reported unknown"
fi
unset CPF_MF_KNOWN

echo ""
echo "=== adopt: relocated file carries local edits to the new path ==="
P="$(new_project relocated)"
HOOK_HEADER="# Checks staged files for forbidden files, secrets, and lint issues."
mkdir -p "$P/scripts/hooks"
printf '%s\n' '#!/bin/bash' "$HOOK_HEADER" '# local fix: allow .env.sample' 'echo legacy' >"$P/scripts/hooks/pre-commit"
chmod +x "$P/scripts/hooks/pre-commit"
NEWREL=".cpf/scripts/hooks/pre-commit"
OUT="$(bash "$MF" adopt "$P" "$NEWREL" scripts/hooks/pre-commit)"
if cmp -s "$P/$NEWREL" "$P/scripts/hooks/pre-commit" && [[ -x "$P/$NEWREL" ]] \
    && grep -q "adopted: scripts/hooks/pre-commit -> $NEWREL" <<<"$OUT"; then
    pass "adopt copied the legacy hook (with edits, executable) to the new path"
else
    fail "adopt did not carry the legacy hook over"
fi
if [[ "$(bash "$MF" status "$P" "$NEWREL" "$WORKDIR/hook")" == "unknown" ]]; then
    pass "adopted edited hook then goes through keep/replace (unknown)"
else
    fail "adopted hook not reported unknown"
fi
printf '%s\n' "$HOOK_HEADER" 'different' >"$P/scripts/hooks/pre-commit"
OUT="$(bash "$MF" adopt "$P" "$NEWREL" scripts/hooks/pre-commit)"
if grep -q "^leftover: scripts/hooks/pre-commit " <<<"$OUT"; then
    pass "a later adopt names the dead old copy"
else
    fail "a later adopt does not mention the old copy: $OUT"
fi
if ! grep -q different "$P/$NEWREL"; then
    pass "adopt never overwrites an existing new-path file"
else
    fail "adopt overwrote an existing new-path file"
fi

echo ""
echo "=== adopt: a project's own file with the same name ==="
P="$(new_project own-doctor)"
mkdir -p "$P/scripts"
printf '#!/bin/sh\necho my own doctor\n' >"$P/scripts/doctor.sh"
OUT="$(bash "$MF" adopt "$P" .cpf/scripts/doctor.sh scripts/doctor.sh)"
if [[ ! -e "$P/.cpf" ]] && grep -q '^own: scripts/doctor.sh ' <<<"$OUT"; then
    pass "an unrelated scripts/doctor.sh is not adopted, and named as the project's own"
else
    fail "unrelated scripts/doctor.sh: $OUT"
fi
# Every release's copy, edited, is still recognized.
seen=0
while IFS= read -r t; do
    for f in scripts/hooks/pre-commit scripts/hooks/commit-msg scripts/install-hooks.sh scripts/doctor.sh; do
        git -C "$REPO_ROOT" show "$t:.claude-plugin/scaffold/common/$f" >"$WORKDIR/released.tmp" 2>/dev/null || continue
        seen=$((seen + 1))
        P="$(new_project "legacy-$seen")"
        mkdir -p "$P/$(dirname "$f")"
        { cat "$WORKDIR/released.tmp"; echo '# local edit'; } >"$P/$f"
        OUT="$(bash "$MF" adopt "$P" ".cpf/$f" "$f")"
        if ! grep -q '^adopted:' <<<"$OUT" || ! cmp -s "$P/$f" "$P/.cpf/$f"; then
            fail "$t $f, edited: $OUT"
        fi
    done
done < <(git -C "$REPO_ROOT" tag -l 'v*')
if [[ "$seen" -gt 0 ]]; then
    pass "edited copies of $seen released files are adopted"
else
    echo "SKIP: no release tags (git fetch --tags)"
fi

echo ""
echo "=== a directory, a symlink, or a path out of the project ==="
P="$(new_project in-the-way)"
mkdir -p "$P/$REL"
status_is "directory at the target" "$P" "$WORKDIR/v1.yml" blocked 2>/dev/null
for c in apply accept; do
    RC=0
    bash "$MF" "$c" "$P" "$REL" "$WORKDIR/v1.yml" >"$WORKDIR/out" 2>&1 || RC=$?
    if [[ "$RC" -eq 3 && -z "$(find "$P" -type f)" ]] && ! grep -q '^missing' "$WORKDIR/out"; then
        pass "directory at the target: $c refuses (rc 3) and writes nothing"
    else
        fail "directory at the target: $c rc $RC, $(cat "$WORKDIR/out"), files: $(find "$P" -type f)"
    fi
done
P="$(new_project linked)"
mkdir -p "$P/.github/workflows" "$P/ours"
cp "$WORKDIR/v1.yml" "$P/ours/ci.yml"
ln -s ../../ours/ci.yml "$P/$REL"
export CPF_MF_KNOWN="$WORKDIR/known.json"
status_is "unedited file behind a symlink" "$P" "$WORKDIR/v2.yml" symlink
RC=0
bash "$MF" apply "$P" "$REL" "$WORKDIR/v2.yml" >/dev/null 2>&1 || RC=$?
if [[ "$RC" -eq 3 && -L "$P/$REL" ]] && cmp -s "$P/ours/ci.yml" "$WORKDIR/v1.yml"; then
    pass "symlink: apply refuses and leaves the link and its target"
else
    fail "symlink: apply rc $RC, link kept: $([[ -L "$P/$REL" ]] && echo yes || echo no)"
fi
bash "$MF" keep "$P" "$REL" "$WORKDIR/v2.yml" >/dev/null
status_is "symlink after keep" "$P" "$WORKDIR/v2.yml" kept
RC=0
bash "$MF" merge "$P" "$REL" "$WORKDIR/v2.yml" >/dev/null 2>&1 || RC=$?
if [[ "$RC" -eq 3 && -L "$P/$REL" ]] && cmp -s "$P/ours/ci.yml" "$WORKDIR/v1.yml"; then
    pass "symlink: merge refuses"
else
    fail "symlink: merge rc $RC"
fi
OUT="$(bash "$MF" accept "$P" "$REL" "$WORKDIR/v2.yml")"
if [[ ! -L "$P/$REL" ]] && cmp -s "$P/$REL" "$WORKDIR/v2.yml" \
    && cmp -s "$P/ours/ci.yml" "$WORKDIR/v1.yml" && grep -q 'was a symlink to ../../ours/ci.yml' <<<"$OUT"; then
    pass "symlink: accept puts a file in its place, says so, and leaves the target"
else
    fail "symlink: accept: $OUT"
fi
unset CPF_MF_KNOWN
mkdir -p "$WORKDIR/outside"
P="$(new_project escapes)"
ln -s "$WORKDIR/outside" "$P/.github"
RC=0
bash "$MF" apply "$P" "$REL" "$WORKDIR/v1.yml" >/dev/null 2>&1 || RC=$?
bash "$MF" apply "$P" "../outside/x" "$WORKDIR/v1.yml" >/dev/null 2>&1 && RC=0
bash "$MF" apply "" "$REL" "$WORKDIR/v1.yml" >/dev/null 2>&1 && RC=0
if [[ "$RC" -eq 3 && -z "$(ls -A "$WORKDIR/outside")" ]]; then
    pass "a parent symlink, .. or an empty project directory: nothing is written outside"
else
    fail "written outside the project (rc $RC): $(ls -A "$WORKDIR/outside")"
fi

echo ""
echo "=== modes ==="
P="$(new_project modes)"
bash "$MF" apply "$P" .cpf/scripts/hooks/pre-commit "$WORKDIR/hook" >/dev/null
chmod -x "$P/.cpf/scripts/hooks/pre-commit"
OUT="$(bash "$MF" apply "$P" .cpf/scripts/hooks/pre-commit "$WORKDIR/hook")"
if [[ -x "$P/.cpf/scripts/hooks/pre-commit" ]] && grep -q 'restored the executable bit' <<<"$OUT"; then
    pass "a current file gets its lost executable bit back"
else
    fail "a current file stays without its executable bit: $OUT"
fi
# A library that ships without the bit, in a project where it has one (init
# set it on every .sh file): no command changes it, and a second run is quiet.
LIBREL=.cpf/runtime/lib/cpf-tools.sh
printf 'echo 1\necho a\necho b\necho c\n' >"$WORKDIR/lib1"
sed 's/echo 1/echo 2/' "$WORKDIR/lib1" >"$WORKDIR/lib2"
for cmd in apply accept merge; do
    P="$(new_project "modes-$cmd")"
    bash "$MF" apply "$P" "$LIBREL" "$WORKDIR/lib1" >/dev/null
    if [[ ! -x "$P/$LIBREL" ]]; then pass "$cmd: a new library is not executable"; else fail "$cmd: a new library is executable"; fi
    chmod +x "$P/$LIBREL"
    [[ "$cmd" == apply ]] || echo "echo ours" >>"$P/$LIBREL"
    bash "$MF" "$cmd" "$P" "$LIBREL" "$WORKDIR/lib2" >/dev/null
    first="$([[ -x "$P/$LIBREL" ]] && echo x)$(grep -c 'echo 2' "$P/$LIBREL")"
    want=current
    [[ "$cmd" != merge ]] || want=unchanged
    status_is "$cmd: after the new version" "$P" "$WORKDIR/lib2" "$want" "$LIBREL"
    bash "$MF" apply "$P" "$LIBREL" "$WORKDIR/lib2" >/dev/null
    if [[ "$first" == x1 && -x "$P/$LIBREL" ]]; then
        pass "$cmd: a file that is executable in the project stays so, also in a second run"
    else
        fail "$cmd: executable bit and content after the first run: $first"
    fi
done
P="$(new_project modes-private)"
# A plugin directory can be read-only or private; the project's copy is not.
cp "$WORKDIR/v1.yml" "$WORKDIR/private.yml"
chmod 0400 "$WORKDIR/private.yml"
(umask 022 && bash "$MF" apply "$P" "$REL" "$WORKDIR/private.yml" >/dev/null)
# shellcheck disable=SC2012  # one known name, mode only
if [[ "$(ls -l "$P/$REL" | cut -c1-10)" == "-rw-r--r--" ]]; then
    pass "an installed file has the mode of a new file"
else
    fail "installed file mode: $(ls -l "$P/$REL")"
fi

echo ""
echo "=== shellcheck the helper ==="
if "$SHELLCHECK" -x "$MF" >/dev/null 2>&1; then
    pass "shellcheck clean"
else
    fail "shellcheck reported issues"
    "$SHELLCHECK" -x "$MF" || true
fi

echo ""
echo "$PASSED of $TOTAL tests passed"
if [[ "$FAILED" -eq 0 ]]; then
    exit 0
else
    exit 1
fi
