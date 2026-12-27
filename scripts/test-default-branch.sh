#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# The default branch in cpf's GitHub workflows (cpf-default-branch.sh): a
# template that says "main" starts nothing in a repository whose default
# branch is "master", and nobody notices.
# - detect: origin/HEAD, gh, the only branch, else ask;
# - the templates get the name, and upgrade's comparison knows it;
# - check reports a workflow that leaves the default branch out.
# No network: gh is a stub.

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CPF="$REPO_ROOT/.claude-plugin"
B="$CPF/lib/cpf-default-branch.sh"
GH="$CPF/scaffold/github"
W=.github/workflows
JSYAML="$REPO_ROOT/node_modules/js-yaml"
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
[[ -d "$JSYAML" ]] || cpf_test_skip "node_modules/js-yaml not found (run npm ci)"
command -v node >/dev/null 2>&1 || cpf_test_skip "node not found"
WORK="$(mktemp -d)"
WORK="$(cd -P "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

# A PATH without the machine's gh, and one with a stub in front.
mkdir -p "$WORK/sys" "$WORK/gh" "$WORK/home"
for t in bash sh git grep sed tr cat mktemp rm mkdir sleep env dirname basename sort awk diff jq cmp rm cut sha256sum shasum perl; do
    p="$(type -P "$t" 2>/dev/null)" && ln -sf "$p" "$WORK/sys/$t"
done
# Apple's mktemp -d ignores TMPDIR: a mktemp that makes everything in one place,
# where a directory that is left over shows.
mkdir -p "$WORK/temp"
rm -f "$WORK/sys/mktemp"
printf '#!/bin/sh\nexec "%s" "$@" "%s/tmp.XXXXXX"\n' "$(type -P mktemp)" "$WORK/temp" >"$WORK/sys/mktemp"
chmod +x "$WORK/sys/mktemp"
cat >"$WORK/gh/gh" <<STUB
#!/bin/sh
echo "gh \$*" >>"$WORK/gh.log"
env | grep -E '^(GH_TOKEN|GITHUB_TOKEN|GH_HOST)=' >>"$WORK/gh.log"
case "\$1 \$2" in
    "auth status") [ -f "$WORK/signed-in" ] ;;
    "repo view") if [ -f "$WORK/hang" ]; then exec sleep 60; fi; echo "develop" ;;
esac
STUB
chmod +x "$WORK/gh/gh"
P=""
project() { # <name> <branch>
    P="$WORK/my projects/$1"
    rm -rf "$P"
    mkdir -p "$P"
    git init -q -b "$2" "$P"
}
commit() { git -C "$P" commit -q --allow-empty -m "chore: x"; }
b() { # <args...>: RC, OUT, ERR
    local path="$WORK/sys"
    [[ -z "${WITH_GH:-}" ]] || path="$WORK/gh:$path"
    : >"$WORK/gh.log"
    RC=0
    OUT="$(cd "$WORK" && env -i HOME="$WORK/home" PATH="$path" TMPDIR="$WORK" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
        CPF_GH_WAIT=1 GH_TOKEN=t1 GITHUB_TOKEN=t2 GH_HOST=other.invalid /bin/bash "$B" "$@" 2>"$WORK/err" </dev/null)" || RC=$?
    ERR="$(cat "$WORK/err")"
}

echo "=== detect ==="
project unborn trunk
b detect "$P"
expect "a new repository: its only branch" "$RC $OUT" "0 trunk"
commit
b detect "$P"
expect "one branch" "$RC $OUT" "0 trunk"
git -C "$P" switch -q -c feat/cpf
b detect "$P"
expect "on a feature branch, no remote: ask, never the current branch" "$RC $OUT" "4 "
if grep -q 'Which branch' <<<"$ERR"; then pass "the question"; else fail "the question: $ERR"; fi
git -C "$P" remote add origin git@github.com:o/r.git
git -C "$P" update-ref refs/remotes/origin/feat/cpf HEAD
WITH_GH=1 b detect "$P"
expect "gh without a sign-in: ask" "$RC $OUT" "4 "
expect "and gh was asked nothing else" "$(cat "$WORK/gh.log")" "gh auth status --hostname github.com"
touch "$WORK/signed-in"
WITH_GH=1 b detect "$P"
expect "gh knows it" "$RC $OUT" "0 develop"
expect "for this repository, without a token or host from the environment" "$(tail -n 1 "$WORK/gh.log")" \
    "gh repo view o/r --json defaultBranchRef --jq .defaultBranchRef.name"
touch "$WORK/hang"
WITH_GH=1 b detect "$P"
expect "gh does not answer: ask" "$RC $OUT" "4 "
rm "$WORK/hang"
git -C "$P" remote set-url origin git@gitlab.example.invalid:o/r.git
WITH_GH=1 b detect "$P"
expect "another host: gh is not called" "$RC $(cat "$WORK/gh.log")" "4 "
git -C "$P" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/release/1.x
git -C "$P" update-ref refs/remotes/origin/release/1.x HEAD
WITH_GH=1 b detect "$P"
expect "origin/HEAD goes first" "$RC $OUT $(cat "$WORK/gh.log")" "0 release/1.x "
# A clone from before a rename on the server, after git fetch --prune.
git -C "$P" update-ref -d refs/remotes/origin/release/1.x
b detect "$P"
expect "origin/HEAD names a branch that is gone: ask" "$RC $OUT" "4 "
git -C "$P" remote set-url origin git@github.com:o/r.git
WITH_GH=1 b detect "$P"
expect "or gh knows the new name" "$RC $OUT" "0 develop"
expect "no temporary directory is left" "$(ls "$WORK/temp")" ""

echo ""
echo "=== the workflows get the name ==="
yget() {
    node -e '
      const d = require(process.argv[1]).load(require("fs").readFileSync(process.argv[2], "utf8"));
      process.stdout.write(JSON.stringify(eval(process.argv[3])));
    ' "$JSYAML" "$1" "$2"
}
FILES=("$W/ci.yml" "$W/codeql.yml" ci/github/workflows/commit-standards.yml)
for name in main master develop release/1.x feature+x 1.0 on "it's"; do
    project "add" main
    want="$name"
    [[ "$name" == feature+x ]] && want='feature\+x' # + is a quantifier in a filter
    for f in "${FILES[@]}"; do
        b add "$P" "$name" "$f" "$GH/$f"
        got="$(yget "$P/$f" '[...new Set([d.on.push, d.on.pull_request].filter(Boolean).flatMap((e) => e.branches))]')"
        expect "$name: ${f##*/}" "$RC $got" "0 $(jq -cn --arg b "$want" '[$b]')"
    done
    b check "$P" "$name"
    expect "$name: check is content" "$RC" 0
    for f in "${FILES[@]}"; do
        b diff "$P" "$name" "$f" "$GH/$f"
        expect "$name: upgrade sees no difference in ${f##*/}" "$RC $OUT" "0 "
    done
done
project same main
b add "$P" main "$W/ci.yml" "$GH/$W/ci.yml"
if cmp -s "$P/$W/ci.yml" "$GH/$W/ci.yml"; then pass "main: the template as it is"; else fail "main: the file differs from the template"; fi
echo "# ours" >"$P/$W/ci.yml"
b add "$P" main "$W/ci.yml" "$GH/$W/ci.yml"
expect "add leaves an existing file" "$RC $(cat "$P/$W/ci.yml")" "0 # ours"
b diff "$P" master "$W/ci.yml" "$GH/$W/ci.yml"
if [[ "$RC" -eq 1 ]] && grep -q '^+    branches: \[master\]' <<<"$OUT"; then pass "diff shows a real difference, with the name in place"; else fail "diff: rc $RC"; fi
b decline "$P" master "$W/ci.yml" "$GH/$W/ci.yml"
b diff "$P" master "$W/ci.yml" "$GH/$W/ci.yml"
expect "a no is remembered" "$RC $OUT" "0 declined: $W/ci.yml"
b diff "$P" main "$W/ci.yml" "$GH/$W/ci.yml"
expect "for this version and branch only" "$RC" 1
b write "$P" master "$W/ci.yml" "$GH/$W/ci.yml"
expect "write replaces it" "$RC $(grep -c 'branches: \[master\]' "$P/$W/ci.yml")" "0 2"
ln -sf "$WORK/outside.yml" "$P/$W/codeql.yml"
b write "$P" master "$W/codeql.yml" "$GH/$W/codeql.yml"
if [[ "$RC" -eq 1 && ! -e "$WORK/outside.yml" ]]; then pass "a symlink is not written through"; else fail "symlink: rc $RC"; fi
if grep -rlE '^ *branches: \[main\]$' "$CPF/scaffold" | grep -vE '/(ci|codeql|commit-standards)\.yml$' >/dev/null; then
    fail "another template has the branch name: $(grep -rlE '^ *branches: \[main\]$' "$CPF/scaffold")"
else
    pass "no other template names the branch"
fi
bad="$(jq -r '.tiers.overwrite[]' "$CPF/upgrade-tiers.json" | while IFS= read -r f; do
    ! grep -qs 'branches: \[main\]' "$CPF"/scaffold/*/"$f" || echo "$f"
done)"
expect "no overwrite-tier file does: they are compared byte for byte" "$bad" ""

echo ""
echo "=== check: a workflow that never starts ==="
wf() { # <file>, content on stdin
    mkdir -p "$P/$W"
    cat >"$P/$W/$1"
}
silent() { # <label> <branch> <expected lines>
    b check "$P" "$2"
    expect "$1" "$RC $(grep -c 'never starts' <<<"$OUT")" "$([[ "$3" -gt 0 ]] && echo 1 || echo 0) $3"
}
project old master
cp "$GH/$W/ci.yml" "$GH/$W/codeql.yml" "$WORK/"
mkdir -p "$P/$W"
cp "$GH/$W/ci.yml" "$GH/$W/codeql.yml" "$P/$W/"
sums="$(cksum "$P/$W"/*)"
silent "the files of alpha.14 in a repository on master" master 4
expect "check writes nothing" "$(cksum "$P/$W"/*)" "$sums"
silent "the same on main" main 0
rm "${P:?}/$W"/*
wf ours.yml <<'YML'
"on":
  push:
    branches:
      - main
      - 'release/**' # and releases
  pull_request:
    types: [opened]
jobs:
  base:
    uses: ./.github/workflows/ci-base.yml
YML
silent "a list, in a file with another name" develop 1
silent "a pattern that matches" release/2.0 0
wf ours.yml <<'YML'
on:
  push:
    branches: ['**', '!main']
  pull_request:
    branches: [main, develop]
jobs:
  base:
    uses: ./.github/workflows/ci-base.yml
YML
silent "every branch" develop 0
wf ours.yml <<'YML'
on: [push, pull_request]
jobs:
  base:
    uses: ./.github/workflows/ci-base.yml
YML
silent "no filter" develop 0
wf ours.yml <<'YML'
on:
  push:
    branches: [gh-pages]
jobs:
  x:
    steps:
      # - uses: ./.github/workflows/ci-base.yml
      - run: make pages
YML
silent "a workflow that has nothing to do with cpf" develop 0

echo ""
echo "=== check: filters ==="
# filter <label> <branch> <covers|never|unknown>, the text below "on:" on stdin
filter() {
    { echo "on:"; cat; printf 'jobs:\n  base:\n    uses: ./.github/workflows/ci-base.yml\n'; } | wf ours.yml
    b check "$P" "$2"
    local got=covers
    ! grep -q 'never starts' <<<"$OUT" || got=never
    ! grep -q 'cannot tell' <<<"$OUT" || got=unknown
    ! grep -q 'Every workflow' <<<"$OUT" || got+=" all"
    expect "$1 ($2)" "$RC $got" "$([[ "$3" == covers ]] && echo "0 covers all" || echo "1 $3")"
}
filter "a name without a list" develop unknown <<<$'  push:\n    branches: main'
filter "a list on the next line" develop unknown <<<$'  push:\n    branches:\n      [main]'
filter "a list over several lines" develop unknown <<<$'  push:\n    branches: [\n      main]'
filter "branches-ignore" develop unknown <<<$'  push:\n    branches-ignore: [develop]'
filter "an event in braces" develop unknown <<<$'  push: {branches: [main]}\n  pull_request:'
filter "an alias" develop unknown <<<$'  push:\n    branches: *names'
filter "an event that is an alias" develop unknown <<<$'  push:\n    branches: [develop]\n  pull_request: *event'
filter "* does not match a slash" team/main never <<<$'  push:\n    branches: ["*"]'
filter "* matches a name" develop covers <<<$'  push:\n    branches: ["*"]'
filter "** matches a slash" team/main covers <<<$'  push:\n    branches: ["**"]'
filter "one that is taken away" develop never <<<$'  push:\n    branches: ["**", "!develop"]'
filter "and added again" develop covers <<<$'  push:\n    branches: ["**", "!dev*", develop]'
filter "a dot is a dot" 1x0 never <<<$'  push:\n    branches: [1.0]'
filter "a class and a repetition" v12 covers <<<$'  push:\n    branches: ["v[0-9]+"]'
filter "the same, no match" vx never <<<$'  push:\n    branches: ["v[0-9]+"]'
filter "not a pattern" develop unknown <<<$'  push:\n    branches: ["v[0-9"]'
filter "other keys of the event" develop covers <<<$'  push:\n    paths: [src/**]\n    branches: [develop]\n    tags:\n      - v1'
filter "other events" develop covers <<<$'  schedule:\n    - cron: "0 1 * * 1"\n  pull_request:\n    branches: [develop]'

echo ""
echo "=== usage ==="
for a in "" / "$WORK/none"; do
    b detect "$a"
    expect "detect '${a#"$WORK"}'" "$RC $OUT" "2 "
done
for n in "" "-x" "a b" "a..b"; do
    b check "$P" "$n"
    expect "branch '$n'" "$RC" 2
done

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
