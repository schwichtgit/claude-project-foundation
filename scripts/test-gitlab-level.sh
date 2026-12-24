#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# Feature levels of the GitLab CI bases: safe (GitLab 14.0) and current
# (16.10).
# - the keywords and predefined variables each level uses, against the
#   version that introduced them; the current files are generated;
# - cpf-gitlab-level.sh: which version makes which level, the order of the
#   sources, glab asked for the project's own host only, no answer is safe;
# - moving a project between levels through cpf-managed-file.sh;
# - the note in the summary job, which never fails it.
# No network: glab is a stub, hosts end in .invalid.

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CPF="$REPO_ROOT/.claude-plugin"
LEVEL="$CPF/lib/cpf-gitlab-level.sh"
VARIANT="$CPF/lib/cpf-gitlab-variant.sh"
MF="$CPF/lib/cpf-managed-file.sh"
SAFE="$CPF/scaffold/gitlab"
CURRENT="$CPF/scaffold/gitlab-current"
BASE=ci/gitlab/gitlab-ci-base.yml
MISE=ci/gitlab/gitlab-ci-base.mise.yml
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
# The helpers run with the system bash: 3.2 on macOS.
bash() { /bin/bash "$@"; }

echo "=== the current level is generated from the safe one ==="
if bash "$REPO_ROOT/scripts/gen-gitlab-levels.sh" --check; then
    pass "scaffold/gitlab-current is up to date"
else
    fail "scaffold/gitlab-current is out of date"
fi
expect "scaffold/gitlab-current holds the two bases only" \
    "$(cd "$CURRENT" && find . -type f | LC_ALL=C sort | tr '\n' ' ')" "./$MISE ./$BASE "
for f in "$BASE" "$MISE"; do
    expect "${f##*/}: the levels differ in the header, the rule, and the note" \
        "$(diff -U0 "$SAFE/$f" "$CURRENT/$f" | grep '^[-+][^-+]' | sed 's/^[-+] *//')" \
        "# Feature level: safe (GitLab 14.0 or later)
# Feature level: current (GitLab 16.10 or later)
# cpf:current interruptible: true
interruptible: true
level=safe
level=current"
done

echo ""
echo "=== keywords and predefined variables per level ==="
# GitLab rejects a file with a keyword it does not know. The version each
# one came with is from the docs history notes, checked with the entry
# classes of v14.0.0-ee (lib/gitlab/ci/config/entry/), since GitLab has
# published its CI JSON schema only since 14.x. A keyword that is not in
# this list fails: look its version up before adding it.
cat >"$WORK/keywords.js" <<'JS'
const [, , jsyaml, max, ...files] = process.argv;
const fs = require('fs');
const yaml = require(jsyaml);
const since = {
  'include': '10.5', 'include:local': '11.7', 'stages': '9.0', 'variables': '9.0',
  'default': '12.3', 'default:image': '12.3',
  'job:stage': '9.0', 'job:image': '9.0', 'job:script': '9.0', 'job:variables': '9.0',
  'job:before_script': '9.0', 'job:after_script': '9.0', 'job:interruptible': '12.3',
  'job:artifacts': '9.0', 'job:artifacts:when': '9.0', 'job:artifacts:expire_in': '9.0',
  'job:artifacts:paths': '9.0', 'job:artifacts:reports': '11.2', 'job:artifacts:reports:junit': '11.2',
  'job:needs': '12.2', 'job:needs:job': '12.6', 'job:needs:optional': '14.0', // 13.10 behind a flag
  'job:rules': '12.3', 'job:rules:if': '12.3', 'job:rules:interruptible': '16.10',
  'job:before_script:nested list': '13.9', // one level deep only
  'CI_COMMIT_TAG': '9.0', 'CI_COMMIT_BRANCH': '12.6', 'CI_DEFAULT_BRANCH': '12.4',
  'CI_MERGE_REQUEST_IID': '11.6', 'CI_MERGE_REQUEST_TARGET_BRANCH_NAME': '11.6',
  'CI_MERGE_REQUEST_TITLE': '11.9', 'CI_MERGE_REQUEST_DIFF_BASE_SHA': '13.7',
  'CI_MERGE_REQUEST_SOURCE_BRANCH_SHA': '11.9', 'CI_MERGE_REQUEST_PROJECT_ID': '11.6',
  'CI_MERGE_REQUEST_PROJECT_URL': '11.6', 'CI_PROJECT_ID': '9.0', 'CI_SERVER_VERSION': '9.0',
  'CI_SERVER_VERSION_MAJOR': '11.4', 'CI_SERVER_VERSION_MINOR': '11.4',
};
const num = (v) => v.split('.').reduce((a, n) => a * 1000 + Number(n), 0);
const used = new Set();
const isMap = (v) => v && typeof v === 'object' && !Array.isArray(v);
const list = (v) => (Array.isArray(v) ? v : [v]);
for (const f of files) {
  const text = fs.readFileSync(f, 'utf8');
  for (const m of text.replace(/^\s*#.*$/gm, '').matchAll(/\bCI_[A-Z_]+/g)) used.add(m[0]);
  for (const [name, v] of Object.entries(yaml.load(text))) {
    if (['include', 'stages', 'variables', 'default'].includes(name)) {
      used.add(name);
      if (name === 'include') list(v).filter(isMap).forEach((e) => Object.keys(e).forEach((k) => used.add('include:' + k)));
      if (name === 'default') Object.keys(v).forEach((k) => used.add('default:' + k));
      continue;
    }
    for (const [k, w] of Object.entries(v)) {
      used.add('job:' + k);
      if (['rules', 'needs'].includes(k)) w.filter(isMap).forEach((e) => Object.keys(e).forEach((s) => used.add('job:' + k + ':' + s)));
      if (k === 'artifacts') {
        Object.keys(w).forEach((s) => used.add('job:artifacts:' + s));
        Object.keys(w.reports || {}).forEach((s) => used.add('job:artifacts:reports:' + s));
      }
      if (/script$/.test(k) && list(w).some(Array.isArray)) {
        used.add('job:' + k + ':nested list');
        if (list(w).some((e) => Array.isArray(e) && e.some(Array.isArray))) used.add('job:' + k + ':list nested twice');
      }
    }
  }
}
const bad = [...used].filter((k) => !since[k] || num(since[k]) > num(max));
console.log(bad.map((k) => k + ' (' + (since[k] || 'not in the list') + ')').join(', '));
JS
kw() { node "$WORK/keywords.js" "$JSYAML" "$@"; }
for f in "$BASE" "$MISE"; do
    expect "safe ${f##*/}: nothing newer than GitLab 14.0" "$(kw 14.0 "$SAFE/$f")" ""
    expect "current ${f##*/}: nothing newer than GitLab 16.10" "$(kw 16.10 "$CURRENT/$f")" ""
    expect "current ${f##*/}: on 16.9 only rules:interruptible is too new" \
        "$(kw 16.9 "$CURRENT/$f")" "job:rules:interruptible (16.10)"
done
expect "host .gitlab-ci.yml: nothing newer than GitLab 14.0" "$(kw 14.0 "$SAFE/.gitlab-ci.yml")" ""
bash "$VARIANT" host-ci "$SAFE/.gitlab-ci.yml" >"$WORK/host-mise.yml"
expect "host .gitlab-ci.yml for mise: nothing newer than GitLab 14.0" "$(kw 14.0 "$WORK/host-mise.yml")" ""
# shellcheck disable=SC2016  # a GitLab variable
printf 'a:\n  script: [x]\n  id_tokens: {}\n  rules:\n    - if: $CI_FOO\n      needs: []\n' >"$WORK/new.yml"
expect "the check reports keywords and variables it does not know" "$(kw 99.0 "$WORK/new.yml")" \
    "CI_FOO (not in the list), job:id_tokens (not in the list), job:rules:needs (not in the list)"

echo ""
echo "=== what neither level may lose ==="
yget() {
    node -e '
      const d = require(process.argv[1]).load(require("fs").readFileSync(process.argv[2], "utf8"));
      const v = eval(process.argv[3]);
      process.stdout.write(typeof v === "string" ? v : JSON.stringify(v));
    ' "$JSYAML" "$1" "$2"
}
for d in "$SAFE" "$CURRENT"; do
    for f in "$BASE" "$MISE"; do
        n="${d##*/}/${f##*/}"
        expect "$n: checks on the default branch and tags are not interruptible" \
            "$(yget "$d/$f" '[d.checks.interruptible, d.checks.rules.slice(1).some((r) => "interruptible" in r)]')" "[false,false]"
        expect "$n: full history for commit-standards" "$(yget "$d/$f" 'd["commit-standards"].variables.GIT_DEPTH')" 0
        expect "$n: summary waits for both lint jobs, on every pipeline that has checks" \
            "$(yget "$d/$f" '[d.summary.needs, JSON.stringify(d.summary.rules) === JSON.stringify(d.checks.rules.map((r) => ({if: r.if})))]')" \
            '[[{"job":"checks","optional":true},{"job":"commit-standards","optional":true}],true]'
    done
done

# --- the helper ---------------------------------------------------------------
# A PATH without the machine's glab, and one with a stub in front.
mkdir -p "$WORK/sys" "$WORK/glab" "$WORK/home"
for t in bash sh jq git grep sed tr cat mktemp rm mkdir sleep env dirname basename sort awk wc paste; do
    p="$(type -P "$t" 2>/dev/null)" && ln -sf "$p" "$WORK/sys/$t"
done
# Apple's mktemp -d ignores TMPDIR: a mktemp that makes everything in one place,
# where a directory that is left over shows.
mkdir -p "$WORK/temp"
rm -f "$WORK/sys/mktemp"
printf '#!/bin/sh\nexec "%s" "$@" "%s/tmp.XXXXXX"\n' "$(type -P mktemp)" "$WORK/temp" >"$WORK/sys/mktemp"
chmod +x "$WORK/sys/mktemp"
# The stub: signed in for the hosts in $WORK/hosts, one "host version" per
# line. It logs its arguments and what it got from the environment.
cat >"$WORK/glab/glab" <<STUB
#!/bin/sh
echo "glab \$*" >>"$WORK/glab.log"
env | grep -E '^(GITLAB_|GL_HOST|OAUTH_TOKEN|CI_JOB_TOKEN|GLAB_|CHECK_UPDATE|NO_PROMPT|DEBUG)' | sort >"$WORK/glab.env"
echo "Token: glpat-secret" >&2
for h; do :; done
line="\$(grep "^\$h " "$WORK/hosts")" || exit 1
v="\${line#* }"
case "\$1 \$2" in
    "auth status") [ "\$v" != unauthorized ] || exit 1 ;;
    "api version")
        case "\$v" in
            hang) exec sleep 60 ;;
            html) echo "<html>sign in</html>" ;;
            *) printf '{"version":"%s","revision":"abc"}\n' "\$v" ;;
        esac
        ;;
    *) exit 2 ;;
esac
STUB
chmod +x "$WORK/glab/glab"
: >"$WORK/hosts"
P=""
project() { # <name> [remote url]
    P="$WORK/p/$1"
    rm -rf "$P"
    mkdir -p "$P/.cpf"
    git init -q -b main "$P"
    [[ -z "${2:-}" ]] || git -C "$P" remote add origin "$2"
}
# lv <glab|plain> <args...>: OUT, ERR, RC
lv() {
    local path="$WORK/sys"
    [[ "$1" == plain ]] || path="$WORK/glab:$path"
    shift
    : >"$WORK/glab.log"
    RC=0
    OUT="$(cd "$WORK" && env -i HOME="$WORK/home" PATH="$path" TMPDIR="$WORK" ${ENVS[@]+"${ENVS[@]}"} \
        /bin/bash "$LEVEL" "$@" 2>"$WORK/err" </dev/null)" || RC=$?
    ERR="$(cat "$WORK/err")"
}
ENVS=()
rec() { jq -c . "$P/.cpf/gitlab.json" 2>/dev/null || echo none; }

echo ""
echo "=== which version makes which level ==="
for v in 14.0:safe 14.10.5:safe 15.11.13-ee:safe 16.9.8:safe 16.10.0-pre:safe 16.10.0-rc42-ee:safe \
    16.10:current 16.10.0-ee:current v16.11.2:current 17.0.0-pre:current 18.5.1-ee:current 100.1:current \
    9.5.0:safe unknown:safe; do
    project version https://git.example.invalid/g/p.git
    lv plain record "$P" "${v%:*}"
    expect "${v%:*} -> ${v#*:}" "$RC $OUT" "0 ${v#*:}"
done
if grep -q 'older than 14.0' <<<"$(lv plain record "$P" 13.12.1; echo "$ERR")"; then
    pass "a GitLab below 14.0 is named as too old"
else
    fail "a GitLab below 14.0 gets no warning"
fi
for v in 16 "" newest "16.10; rm" 16.x -- 'GitLab 16.10'; do
    project bad https://git.example.invalid/g/p.git
    lv plain record "$P" "$v"
    expect "record '$v': refused, nothing written" "$RC $OUT $(rec)" "2  none"
done

echo ""
echo "=== nobody knows the version: ask, and use the safe level ==="
project ask git@git.example.invalid:g/p.git
lv plain detect "$P"
expect "no glab, no record: exit 4, safe, nothing recorded" "$RC $OUT $(rec)" "4 safe none"
if grep -q 'Which GitLab version does git.example.invalid run' <<<"$ERR" \
    && grep -qF 'https://git.example.invalid/help' <<<"$ERR"; then
    pass "the question names the instance and the Help page"
else
    fail "the question: $ERR"
fi
lv glab detect "$P"
expect "glab without a sign-in for this host: ask" "$RC $OUT $(rec)" "4 safe none"
expect "then it asked nothing but the sign-in state" "$(cat "$WORK/glab.log")" "glab auth status --hostname git.example.invalid"
lv plain record "$P" 14.10.5
expect "the answer is recorded with the host" "$OUT $(rec)" 'safe {"version":"14.10.5","host":"git.example.invalid"}'
lv plain detect "$P"
expect "asked once" "$RC $OUT" "0 safe"
lv plain record "$P" 17.2
lv plain detect "$P"
expect "a new answer replaces it" "$RC $OUT" "0 current"
lv plain record "$P" unknown
lv plain detect "$P"
expect "\"I do not know\" is safe and not asked again" "$RC $OUT" "0 safe"
project noremote
lv glab detect "$P"
expect "no remote: ask; glab is not called" "$RC $OUT [$(cat "$WORK/glab.log")]" "4 safe []"

echo ""
echo "=== glab ==="
echo "git.example.invalid 14.10.5-ee" >"$WORK/hosts"
project g https://user:hunter2@git.example.invalid/g/p.git
ENVS=(GITLAB_TOKEN=t1 GITLAB_ACCESS_TOKEN=t2 OAUTH_TOKEN=t3 CI_JOB_TOKEN=t4 GITLAB_HOST=other.invalid
    GITLAB_API_HOST=other.invalid GL_HOST=other.invalid GLAB_DEBUG=true)
lv glab detect "$P"
ENVS=()
expect "14.10 -> safe, recorded" "$RC $OUT $(rec)" '0 safe {"version":"14.10.5-ee","host":"git.example.invalid"}'
expect "two read-only calls, for the project's own host" "$(cat "$WORK/glab.log")" \
    "glab auth status --hostname git.example.invalid
glab api version --hostname git.example.invalid"
expect "no token or host from the environment; no update check, no telemetry" "$(tr '\n' ' ' <"$WORK/glab.env")" \
    "CHECK_UPDATE=false GLAB_CHECK_UPDATE=false GLAB_NO_PROMPT=true GLAB_SEND_TELEMETRY=false NO_PROMPT=true "
if grep -qE 'glpat|hunter2|t[1-4]$' <<<"$OUT$ERR$(cat "$P/.cpf/gitlab.json")"; then
    fail "a token or password was printed or stored"
else
    pass "no token or password printed or stored"
fi
cksum "$P/.cpf/gitlab.json" >"$WORK/sum"
echo "git.example.invalid 14.10.7-ee" >"$WORK/hosts"
lv glab detect "$P"
if cksum "$P/.cpf/gitlab.json" | cmp -s - "$WORK/sum"; then pass "a patch release does not change the file"; else fail "a patch release changes the file"; fi
echo "git.example.invalid 17.8.1-ee" >"$WORK/hosts"
lv glab check "$P"
expect "check sees the upgrade and writes nothing" "$RC $OUT $(cksum "$P/.cpf/gitlab.json")" "0 current $(cat "$WORK/sum")"
lv glab detect "$P"
expect "detect records it" "$RC $OUT $(rec)" '0 current {"version":"17.8.1-ee","host":"git.example.invalid"}'
lv plain detect "$P"
expect "without glab the record counts" "$RC $OUT" "0 current"
echo "git.example.invalid 15.4.0" >"$WORK/hosts"
lv glab detect "$P"
expect "glab goes before the record, also downwards" "$RC $OUT" "0 safe"
for v in html "" "not a version" unauthorized; do
    echo "git.example.invalid $v" >"$WORK/hosts"
    project g2 https://git.example.invalid/g/p.git
    lv glab detect "$P"
    expect "glab answers '$v': ask, safe" "$RC $OUT $(rec)" "4 safe none"
done
echo "git.example.invalid hang" >"$WORK/hosts"
ENVS=(CPF_GLAB_WAIT=1)
start="$SECONDS"
lv glab detect "$P"
ENVS=()
if [[ "$RC $OUT" == "4 safe" && $((SECONDS - start)) -lt 15 ]]; then
    pass "a host that does not answer: given up after the limit, safe"
else
    fail "a host that does not answer: rc $RC, $OUT, $((SECONDS - start)) s"
fi

echo ""
echo "=== the host comes from the project's remote ==="
: >"$WORK/hosts"
for u in \
    "https://git.example.invalid/g/p.git|git.example.invalid" \
    "https://Git.Example.invalid:8443/g/p.git|git.example.invalid:8443" \
    "https://u:p@ss@git.example.invalid/g@x/p.git|git.example.invalid" \
    "git@git.example.invalid:g/p.git|git.example.invalid" \
    "git.example.invalid:g/p.git|git.example.invalid" \
    "ssh://git@git.example.invalid:2222/g/p.git|git.example.invalid" \
    "ssh://git.example.invalid/g/p.git|git.example.invalid" \
    "/srv/git/p.git|" "../p.git|" "file:///srv/git/p.git|" \
    "https://-hostname/g/p|" "https://github.com/g/p|" "git@github.com:g/p.git|"; do
    project url "${u%|*}"
    lv glab check "$P"
    got="$(sed -n '1s/.*--hostname //p' "$WORK/glab.log")"
    expect "${u%|*}" "$got" "${u##*|}"
done
echo "git.example.invalid 17.1.0" >"$WORK/hosts"
project two https://github.com/g/mirror.git
git -C "$P" remote add lab git@git.example.invalid:g/p.git
lv glab detect "$P"
expect "origin on GitHub, another remote on GitLab: the latter" "$RC $OUT" "0 current"
project altssh ssh://git@altssh.gitlab.com:443/g/p.git
lv glab detect "$P"
expect "altssh.gitlab.com is gitlab.com" "$RC $OUT [$(cat "$WORK/glab.log")]" "0 current []"

echo ""
echo "=== several GitLab instances ==="
: >"$WORK/hosts"
project several git@gitlab.com:g/p.git
git -C "$P" remote add old git@git14.example.invalid:g/p.git
lv plain detect "$P"
expect "gitlab.com and one that nobody knows: safe, ask" "$RC $OUT $(rec)" "4 safe none"
if grep -q 'Which GitLab version does git14.example.invalid run' <<<"$ERR" && ! grep -q 'does gitlab.com run' <<<"$ERR"; then
    pass "the question is about that instance"
else
    fail "the question: $ERR"
fi
lv plain record "$P" 14.10
expect "an answer without a host is not guessed" "$RC $OUT $(rec)" "2  none"
lv plain record "$P" 14.10.5 git14.example.invalid
expect "14.10: safe, recorded next to the main one" "$RC $OUT $(rec)" '0 safe {"others":{"git14.example.invalid":"14.10.5"}}'
lv plain detect "$P"
if [[ "$RC $OUT" == "0 safe" ]] && grep -q 'every one of them must be 16.10 or later.*git14.example.invalid' <<<"$ERR"; then
    pass "and it says why"
else
    fail "why: $RC $OUT $ERR"
fi
lv plain record "$P" 17.2 git14.example.invalid
expect "both new enough: current" "$RC $OUT" "0 current"
lv plain record "$P" unknown git14.example.invalid
lv plain detect "$P"
expect "\"I do not know\" for one of them: safe, not asked again" "$RC $OUT" "0 safe"
lv plain record "$P" none git14.example.invalid
expect "it is no GitLab: does not count" "$RC $OUT" "0 current"
lv plain detect "$P"
expect "and is not asked about again" "$RC $OUT" "0 current"
lv plain record "$P" 17.2 elsewhere.invalid
expect "a host without a remote is refused" "$RC" 2
lv plain record "$P" 14.2 git14.example.invalid
expect "\"none\" was a mistake: the version replaces it" "$RC $OUT $(rec)" '0 safe {"others":{"git14.example.invalid":"14.2"}}'
project mistake git@git14.example.invalid:g/p.git
git -C "$P" remote add new git@gitlab.com:g/p.git
lv plain record "$P" none git14.example.invalid
lv plain record "$P" 14.2 git14.example.invalid
expect "the same for the host of origin" "$RC $OUT" "0 safe"
project pushurl git@gitlab.com:g/p.git
git -C "$P" remote set-url --add --push origin git@gitlab.com:g/p.git
git -C "$P" remote set-url --add --push origin git@git14.example.invalid:g/p.git
lv plain detect "$P"
expect "a second push address of origin counts" "$RC $OUT" "4 safe"
project both https://git.example.invalid/g/p.git
git -C "$P" remote add old https://git14.example.invalid/g/p.git
printf 'git.example.invalid 18.1.0\ngit14.example.invalid 14.9.1\n' >"$WORK/hosts"
lv glab detect "$P"
expect "glab knows both: safe" "$RC $OUT $(rec)" \
    '0 safe {"version":"18.1.0","host":"git.example.invalid","others":{"git14.example.invalid":"14.9.1"}}'
expect "glab was asked about these two only" "$(sed 's/.*--hostname //' "$WORK/glab.log" | sort -u | tr '\n' ' ')" \
    "git.example.invalid git14.example.invalid "
printf 'git.example.invalid 18.1.0\ngit14.example.invalid 16.10.2\n' >"$WORK/hosts"
lv glab detect "$P"
expect "after its upgrade: current" "$RC $OUT" "0 current"
expect "no temporary directory is left" "$(ls "$WORK/temp")" ""
project same https://git.example.invalid/g/p.git
git -C "$P" remote add ssh git@git.example.invalid:g/p.git
git -C "$P" remote add fork git@git.example.invalid:me/p.git
git -C "$P" remote add gh git@github.com:g/p.git
echo "git.example.invalid 18.1.0" >"$WORK/hosts"
lv glab detect "$P"
expect "several remotes on one instance are one" "$RC $OUT $(rec)" '0 current {"version":"18.1.0","host":"git.example.invalid"}'
project only https://git.example.invalid/g/p.git
lv plain record "$P" none
expect "the only instance cannot be \"none\"" "$RC $(rec)" "2 none"
project moved https://new.example.invalid/g/p.git
printf '{ "version": "17.1.0", "host": "git.example.invalid" }\n' >"$P/.cpf/gitlab.json"
lv plain detect "$P"
expect "a version recorded for another instance does not count" "$RC $OUT" "4 safe"
project alias git@work-gitlab:g/p.git
printf '{ "version": "17.1.0", "host": "git.example.invalid" }\n' >"$P/.cpf/gitlab.json"
lv plain detect "$P"
expect "an ssh alias says nothing about the instance: the record counts" "$RC $OUT" "0 current"
project com git@gitlab.com:g/p.git
lv glab detect "$P"
expect "gitlab.com: current without a question or a call" "$RC $OUT $(rec) [$(cat "$WORK/glab.log")]" "0 current none []"

echo ""
echo "=== the project's own setting goes first ==="
project own https://git.example.invalid/g/p.git
printf '{\n  "level": "safe"\n}\n' >"$P/.cpf/gitlab.json"
lv glab detect "$P"
expect "level safe on a new GitLab: safe, glab is not asked" "$RC $OUT [$(cat "$WORK/glab.log")]" "0 safe []"
printf '{\n  "level": "current",\n  "version": "14.10.5"\n}\n' >"$P/.cpf/gitlab.json"
lv plain detect "$P"
if [[ "$RC $OUT" == "0 current" ]] && grep -q 'rejects the current level' <<<"$ERR"; then
    pass "level current with 14.10 recorded: honored, with a warning"
else
    fail "level current with 14.10 recorded: $RC $OUT $ERR"
fi
printf '{\n  "level": "safe",\n  "note": "kept"\n}\n' >"$P/.cpf/gitlab.json"
lv plain record "$P" 17.3
expect "record keeps the other keys, and the setting still goes first" "$OUT $(rec)" \
    'safe {"level":"safe","note":"kept","version":"17.3","host":"git.example.invalid"}'
for bad in '{ "level": "newest" }' '{ "level": ' '[]' ''; do
    printf '%s\n' "$bad" >"$P/.cpf/gitlab.json"
    lv glab detect "$P"
    expect "broken file '$bad': exit 3, safe, file left alone" "$RC $OUT $(cat "$P/.cpf/gitlab.json")" "3 safe $bad"
done
rm "$P/.cpf/gitlab.json"
ln -s "$WORK/outside.json" "$P/.cpf/gitlab.json"
lv plain record "$P" 17.3
if [[ "$RC $OUT" == "3 safe" && ! -e "$WORK/outside.json" ]]; then pass "a symlink is not written through"; else fail "symlink: $RC $OUT"; fi
if [[ -x "$REPO_ROOT/node_modules/.bin/prettier" ]]; then
    project fmt https://git.example.invalid/g/p.git
    lv plain record "$P" 14.10.5
    if "$REPO_ROOT/node_modules/.bin/prettier" --config "$CPF/scaffold/common/.prettierrc.json" --check "$P/.cpf/gitlab.json" >/dev/null 2>&1; then
        pass "the recorded file is prettier-clean"
    else
        fail "the recorded file is not prettier-clean"
    fi
fi

echo ""
echo "=== moving between the levels ==="
# SKILL.md step 9 with the <src> of the level.
move() { # <variant> <level>: prints status, and what was done
    local rel src st
    rel="$(bash "$VARIANT" base "$1")"
    case "$2" in current) src="$CURRENT/$rel" ;; *) src="$SAFE/$rel" ;; esac
    st="$(bash "$MF" status "$P" "$rel" "$src")"
    case "$st" in
        missing | current | clean | merged | unchanged) bash "$MF" apply "$P" "$rel" "$src" >/dev/null ;;
        kept) ;;
        *) bash "$MF" keep "$P" "$rel" "$src" >/dev/null ;;
    esac
    echo "$st"
}
for v in default mise; do
    f="$(bash "$VARIANT" base "$v")"
    project "move-$v" https://git.example.invalid/g/p.git
    printf 'include:\n  - local: /%s\n' "$f" >"$P/.gitlab-ci.yml"
    move "$v" safe >/dev/null
    for want in "safe current" "current clean" "current current" "safe clean"; do
        st="$(move "$v" "${want% *}")"
        d="$SAFE"
        [[ "${want% *}" == current ]] && d="$CURRENT"
        if [[ "$st" == "${want#* }" ]] && cmp -s "$P/$f" "$d/$f" && [[ ! -e "$P/.cpf/pending" ]]; then
            pass "$v: to ${want% *}: $st, replaced without a question"
        else
            fail "$v: to ${want% *}: $st"
        fi
        lv plain check "$P"
        if grep -q "CI base: ${want% *}\$" <<<"$ERR"; then pass "$v: check names the installed level"; else fail "$v: check: $ERR"; fi
    done
    echo "# ours" >>"$P/$f"
    cp "$P/$f" "$WORK/edited"
    expect "$v: an edited base is kept on the way to current" "$(move "$v" current)" modified
    if cmp -s "$P/$f" "$WORK/edited" && cmp -s "$P/.cpf/pending/$f" "$CURRENT/$f"; then
        pass "$v: the current version is pending"
    else
        fail "$v: edits lost, or the wrong version pending"
    fi
    expect "$v: a second run has nothing to ask" "$(move "$v" current)" kept
    # The edited file was made from the safe version: nothing to merge.
    expect "$v: and back" "$(move "$v" safe)" unchanged
    if cmp -s "$P/$f" "$WORK/edited" && [[ ! -e "$P/.cpf/pending/$f" && ! -e "$P/.cpf/kept-files.txt" ]]; then
        pass "$v: the pending copy of the other level is gone"
    else
        fail "$v: pending after moving back"
    fi
done
project danger https://git.example.invalid/g/p.git
move default current >/dev/null
printf '{ "version": "14.10.5" }\n' >"$P/.cpf/gitlab.json"
lv plain check "$P"
if [[ "$OUT" == safe ]] && grep -q 'no pipeline runs' <<<"$ERR"; then
    pass "check warns about a current base on 14.10"
else
    fail "current base on 14.10: $OUT $ERR"
fi

echo ""
echo "=== the note in the summary job ==="
SHELLS=("bash -eo pipefail" "sh -e")
command -v dash >/dev/null 2>&1 && SHELLS+=("dash -e")
note() { # <base> <server version> <record>: the output of the note
    local s out first="" n=0 rc
    yget "$1" 'd.summary.script.find((s) => s.includes("CI_SERVER_VERSION"))' >"$WORK/note.sh"
    rm -rf "$WORK/job"
    mkdir -p "$WORK/job/.cpf"
    [[ -z "$3" ]] || printf '%s\n' "$3" >"$WORK/job/.cpf/gitlab.json"
    for s in "${SHELLS[@]}"; do
        rc=0
        # shellcheck disable=SC2086  # shell and options
        out="$(cd "$WORK/job" && env CI_SERVER_VERSION="$2" CI_SERVER_VERSION_MAJOR="${2%%.*}" \
            CI_SERVER_VERSION_MINOR="$(cut -d. -f2 <<<"$2")" $s "$WORK/note.sh" 2>&1)" || rc=$?
        [[ "$rc" -eq 0 ]] || out="rc $rc: $out"
        n=$((n + 1))
        [[ "$n" -eq 1 || "$out" == "$first" ]] || out="shells differ: $first / $out"
        first="$out"
    done
    case "$out" in
        "") echo none ;;
        "cpf: note: "*"supports cpf's current CI level"*) echo upgrade ;;
        "cpf: note: "*"out of date"*) echo outdated ;;
        *) echo "$out" ;;
    esac
}
for f in "$BASE" "$MISE"; do
    n="${f##*/}"
    R14='{
  "version": "14.10.5",
  "host": "git.example.invalid"
}'
    expect "$n safe, 14.10 as recorded: nothing" "$(note "$SAFE/$f" 14.10.7-ee "$R14")" none
    expect "$n safe, no record, 14.0: nothing" "$(note "$SAFE/$f" 14.0.0 "")" none
    expect "$n safe, 16.9: nothing without a record" "$(note "$SAFE/$f" 16.9.1 "")" none
    expect "$n safe, 16.10: could use current" "$(note "$SAFE/$f" 16.10.0-ee "")" upgrade
    expect "$n safe, 18.0 with 14.10 recorded: could use current" "$(note "$SAFE/$f" 18.0.1 "$R14")" upgrade
    expect "$n safe, version unknown recorded, 17.1" "$(note "$SAFE/$f" 17.1.0 '{ "version": "unknown" }')" upgrade
    expect "$n safe, 15.11 with 14.10 recorded: out of date" "$(note "$SAFE/$f" 15.11.0 "$R14")" outdated
    expect "$n safe because the project says so: nothing" "$(note "$SAFE/$f" 18.0.1 '{ "level": "safe" }')" none
    expect "$n current, 18.5 with 18.1 recorded: nothing" "$(note "$CURRENT/$f" 18.5.0 '{ "version": "18.1.0" }')" none
    expect "$n current, 18.5 with 17.1 recorded: out of date" "$(note "$CURRENT/$f" 18.5.0 '{ "version": "17.1.0" }')" outdated
    RB='{
  "version": "18.1.0",
  "host": "git.example.invalid",
  "others": {
    "git14.example.invalid": "14.10.5"
  }
}'
    expect "$n safe because of a second instance, on the new one: nothing" "$(note "$SAFE/$f" 18.1.0 "$RB")" none
    expect "$n, and on the old one: nothing" "$(note "$SAFE/$f" 14.10.5 "$RB")" none
    expect "$n: a version that is no number never fails the job" "$(note "$SAFE/$f" next "")" none
    expect "$n: no version at all never fails the job" "$(note "$SAFE/$f" "" "")" none
    expect "$n: a broken record never fails the job" "$(note "$SAFE/$f" 14.10.0 '{ "version": ')" none
done

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
