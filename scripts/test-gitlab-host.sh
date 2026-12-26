#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# Adding the cpf base to a .gitlab-ci.yml the project already has
# (cpf-gitlab-host.sh).
# The change is applied and the result checked the way GitLab does it: the
# included files and the project's are merged, then its rules hold (a
# keyword not both at the top level and in default:, every stage exists,
# needs: look back, workflow: rules let the pipelines run). The check here
# is JavaScript with a YAML parser, independent of the helper's awk.

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CPF="$REPO_ROOT/.claude-plugin"
H="$CPF/lib/cpf-gitlab-host.sh"
SAFE="$CPF/scaffold/gitlab/ci/gitlab"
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

cat >"$WORK/gitlab.js" <<'JS'
// gitlab.js <js-yaml> <mode> <file> [base]: "ok" or the errors GitLab would raise.
const fs = require('fs');
const path = require('path');
const [, , jsyaml, mode, file, base] = process.argv;
const yaml = require(jsyaml);
const isMap = (v) => v && typeof v === 'object' && !Array.isArray(v);
const merge = (a, b) => {
  const r = { ...a };
  for (const [k, v] of Object.entries(b)) r[k] = isMap(v) && isMap(r[k]) ? merge(r[k], v) : v;
  return r;
};
const load = (f) => yaml.loadAll(fs.readFileSync(f, 'utf8')).pop() || {};
const host = load(file);
const root = path.dirname(file);
const list = (v) => (v === undefined || v === null ? [] : Array.isArray(v) ? v : [v]);
let all = {};
const errors = [];
for (const e of list(host.include)) {
  const local = typeof e === 'string' ? e : e.local;
  if (!local) continue;
  const f = path.join(root, local);
  if (!fs.existsSync(f)) errors.push('missing ' + local);
  else all = merge(all, load(f));
}
all = merge(all, host);
const RESERVED = ['default', 'include', 'stages', 'types', 'variables', 'workflow', 'image', 'services',
  'cache', 'before_script', 'after_script', 'spec'];
// extends: the template first, the job over it.
for (const k of Object.keys(all))
  if (isMap(all[k]) && typeof all[k].extends === 'string') {
    const { extends: t, ...own } = all[k];
    if (!all[t]) errors.push(k + ' extends the unknown ' + t);
    all[k] = merge(all[t] || {}, own);
  }
const jobs = Object.fromEntries(Object.entries(all).filter(([k]) => !RESERVED.includes(k) && !k.startsWith('.')));
for (const k of ['image', 'services', 'cache', 'before_script', 'after_script'])
  if (all[k] !== undefined && (all.default || {})[k] !== undefined)
    errors.push(k + ' is defined in top-level and `default:` entry');
const stages = ['.pre', ...(all.stages || ['build', 'test', 'deploy']), '.post'];
const at = (j) => stages.indexOf(jobs[j].stage || 'test');
for (const [n, j] of Object.entries(jobs)) {
  if (j.script === undefined && j.trigger === undefined && j.extends === undefined) errors.push(n + ' has no script');
  if (at(n) < 0) errors.push(n + ': chosen stage does not exist: ' + j.stage);
  for (const d of list(j.needs).map((x) => x.job || x))
    if (jobs[d] && at(d) >= at(n)) errors.push(n + ' needs ' + d + ', which is in no prior stage');
}
const runs = (vars) => {
  const rules = (all.workflow || {}).rules;
  if (!rules) return true;
  for (const r of rules) {
    const js = r.if === undefined ? 'true' : String(r.if)
      .replace(/\$(\w+)/g, (_, v) => JSON.stringify(vars[v] === undefined ? null : vars[v]))
      .replace(/("[^"]*"|null) =~ (\/[^/]*\/)/g, '($1 !== null && $2.test($1))');
    if (!eval(js)) continue;
    return r.when !== 'never';
  }
  return false;
};
const MR = { CI_PIPELINE_SOURCE: 'merge_request_event', CI_MERGE_REQUEST_IID: '7', CI_MERGE_REQUEST_ID: '9',
  CI_DEFAULT_BRANCH: 'main', CI_COMMIT_MESSAGE: 'feat: x' };
const PUSH = { CI_PIPELINE_SOURCE: 'push', CI_COMMIT_BRANCH: 'main', CI_DEFAULT_BRANCH: 'main', CI_COMMIT_MESSAGE: 'feat: x' };
if (!runs(MR)) errors.push('no merge request pipeline');
if (!runs(PUSH)) errors.push('no pipeline of the default branch');
if (mode === 'jobs') {
  // cpf's four jobs are cpf's, apart from the image the mise base needs;
  // the project's jobs and settings are as they were.
  const cpf = load(path.join(root, base));
  for (const n of ['checks', 'commit-standards', 'summary', 'release']) {
    const got = { ...jobs[n] };
    if (base.includes('mise')) {
      const text = (v) => {
        const t = String((v || {}).name || v);
        const m = /^\$\{?(\w+)\}?$/.exec(t);
        return m ? String((all.variables || {})[m[1]]) : t;
      };
      if (!/^jdxcode\/mise:[0-9.]+-debian@sha256:[0-9a-f]{64}$/.test(text(got.image))
        && !/\/mise[:@]/.test(text(all.image || (all.default || {}).image))) errors.push(n + ' has no mise image');
      delete got.image;
    }
    if (JSON.stringify(got) !== JSON.stringify(cpf[n])) errors.push(n + ' is not the job of cpf');
  }
  const old = load(path.join(root, 'before.yml'));
  for (const [k, v] of Object.entries(old))
    if (!['include', 'stages', 'workflow'].includes(k) && JSON.stringify(host[k]) !== JSON.stringify(v)) errors.push(k + ' changed');
  const norm = (v) => list(v).map((e) => JSON.stringify(typeof e === 'string' ? { local: e } : e));
  if (norm(host.include).slice(1).join() !== norm(old.include).join()) errors.push('other includes changed');
  if (old.stages && host.stages.filter((s) => old.stages.includes(s)).join() !== old.stages.join()) errors.push('order of stages');
}
console.log(errors.length ? errors.join('; ') : 'ok');
JS
gitlab() { node "$WORK/gitlab.js" "$JSYAML" "$@" 2>&1 | head -n 3; }

P=""
N=0
new_project() { # the .gitlab-ci.yml is on stdin
    N=$((N + 1))
    P="$WORK/p $N"
    mkdir -p "$P/ci/gitlab" "$P/ci/own"
    cp "$SAFE"/*.yml "$P/ci/gitlab/"
    printf 'own-lib:\n  script: [x]\n' >"$P/ci/own/x.yml"
    cat >"$P/.gitlab-ci.yml"
    cp "$P/.gitlab-ci.yml" "$P/before.yml"
}
h() { # <args...>: RC, OUT, ERR
    RC=0
    OUT="$(/bin/bash "$H" "$@" 2>"$WORK/err")" || RC=$?
    ERR="$(cat "$WORK/err")"
}
# adds <label> <text in the messages, or -> : for both variants the change is
# shown, applied, valid for GitLab, and complete.
adds() {
    local label="$1" want="$2" v got base
    cat >"$WORK/in.yml"
    for v in default mise; do
        base=ci/gitlab/gitlab-ci-base.yml
        [[ "$v" == mise ]] && base=ci/gitlab/gitlab-ci-base.mise.yml
        new_project <"$WORK/in.yml"
        h diff "$P" "$v"
        if [[ "$RC" -ne 0 ]] || ! cmp -s "$P/before.yml" "$P/.gitlab-ci.yml"; then
            fail "$label, $v: diff rc $RC or file written: $ERR"
            continue
        fi
        if [[ "$want" != - ]] && ! grep -qF -- "$want" <<<"$ERR"; then
            fail "$label, $v: does not say '$want': $ERR"
            continue
        fi
        FIRST_ERR="$ERR"
        printf '%s\n' "$OUT" | tail -n +3 >"$WORK/shown"
        h write "$P" "$v"
        got="$(gitlab jobs "$P/.gitlab-ci.yml" "$base")"
        diff -u "$P/before.yml" "$P/.gitlab-ci.yml" | tail -n +3 >"$WORK/written"
        if [[ "$RC" -ne 0 || "$got" != ok ]]; then
            fail "$label, $v: rc $RC, GitLab: $got; file: $(tr '\n' '|' <"$P/.gitlab-ci.yml")"
        elif ! cmp -s "$WORK/written" "$WORK/shown"; then
            fail "$label, $v: what was written is not what was shown"
        else
            h write "$P" "$v"
            if [[ "$RC" -eq 0 ]] && grep -q 'already includes' <<<"$ERR"; then pass "$label, $v"; else fail "$label, $v: a second run: $ERR"; fi
        fi
    done
}

echo "=== the base itself does not clash with a host file ==="
# Without the helper: only the include, as for a template host.
for kw in "image: python:3.13" "services: [redis:7]" "cache: { paths: [x] }" "before_script: [date]" "after_script: [date]"; do
    for f in gitlab-ci-base.yml gitlab-ci-base.mise.yml; do
        new_project <<<"include: /ci/gitlab/$f"$'\n'"$kw"
        expect "$f with a top-level ${kw%%:*}:" "$(gitlab valid "$P/.gitlab-ci.yml")" ok
    done
done


echo ""
echo "=== the include alone is not enough ==="
# What init used to propose: only the include. It shows that the check below
# sees the errors the helper has to avoid.
alone() { # <label> <variant suffix> <error>, the file on stdin
    local got
    new_project < <(printf 'include:\n  - local: /ci/gitlab/gitlab-ci-base%s.yml\n' "$2"; cat)
    got="$(gitlab jobs "$P/.gitlab-ci.yml" "ci/gitlab/gitlab-ci-base$2.yml")"
    if grep -qF -- "$3" <<<"$got"; then pass "$1: $3"; else fail "$1: $got"; fi
}
alone "own stages" "" "checks: chosen stage does not exist: lint" <<'EOF'
stages: [build, test]
unit:
  script: [make]
EOF
alone "GitLab's own stages" "" "ship: chosen stage does not exist: deploy" <<'EOF'
ship:
  stage: deploy
  script: [make]
EOF
alone "branch pipelines only" "" "no merge request pipeline" <<'EOF'
workflow:
  rules:
    - if: $CI_COMMIT_BRANCH
EOF
alone "a job named release" "" "release is not the job of cpf" <<'EOF'
release:
  script: [make release]
EOF
alone "the mise base with the project's image" .mise "checks has no mise image" <<'EOF'
image: python:3.13
EOF

echo ""
echo "=== what a project's file may look like ==="
adds "a file with one job" "have no rules:" <<'EOF'
unit:
  script: [make test]
EOF
adds "own stages, block list" "lacks lint, release" <<'EOF'
stages:
  - build # first
  - test
  - deploy
unit:
  stage: build
  script: [make]
EOF
adds "own stages, flow list with a comment" "lacks lint, test, release" <<'EOF'
stages: [build, "deploy"] # ours
unit:
  stage: build
  script: [make]
EOF
adds "own stages, unindented list, lint without test" "lacks test, release" <<'EOF'
stages:
- prepare
- lint
- deploy
unit:
  stage: deploy
  script:
  - make
EOF
adds "own stages, complete" - <<'EOF'
stages: [lint, test, release, publish]
unit:
  stage: publish
  script: [make]
EOF
adds "no stages: but GitLab's own ones are used" "a complete list is added" <<'EOF'
compile:
  stage: build
  script: [make]
ship:
  stage: deploy
  script: [make ship]
EOF
adds "no stages: with another include and GitLab's own ones" "a complete list is added" <<'EOF'
include:
  - local: /ci/own/x.yml
compile:
  stage: build
  script: [make]
EOF
adds "workflow: branch pipelines only" "let no merge request pipeline run" <<'EOF'
workflow:
  rules:
    - if: $CI_COMMIT_TAG
    - if: $CI_COMMIT_BRANCH
unit:
  script: [make]
EOF
adds "workflow: merge requests switched off by a rule" "let no merge request pipeline run" <<'EOF'
workflow:
  name: ours
  rules:
  - if: '$CI_PIPELINE_SOURCE == "merge_request_event"'
    when: never
  - when: always
unit:
  script: [make]
EOF
adds "workflow: a guard on the commit message" "let no merge request pipeline run" <<'EOF'
workflow:
  rules:
    - if: $CI_COMMIT_MESSAGE =~ /-draft$/
      when: never
    - if: $CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH
      variables:
        DEPLOY: "yes"
unit:
  script: [make]
EOF
expect "the guard is still the first rule" "$(grep -E '^ +- if:' "$P/.gitlab-ci.yml" | head -n 1 | grep -c -- '-draft')" 1
adds "workflow: merge requests only" "let no pipeline of the default branch run" <<'EOF'
workflow:
  rules:
    - if: $CI_MERGE_REQUEST_IID
    - if: $CI_COMMIT_TAG && $CI_COMMIT_REF_PROTECTED == "true"
unit:
  script: [make]
EOF
adds "workflow: both run" - <<'EOF'
workflow:
  rules:
    - if: $CI_PIPELINE_SOURCE == 'merge_request_event' || $CI_COMMIT_TAG
    - if: $CI_COMMIT_BRANCH && $CI_OPEN_MERGE_REQUESTS
      when: never
    - if: $CI_COMMIT_BRANCH
unit:
  script: [make]
EOF
expect "workflow: both run: left alone" "$(grep -cE '^ +- if:' "$P/.gitlab-ci.yml")" 3
adds "top-level image, services, cache, scripts, and a default: beside them" - <<'EOF'
image: python:3.13
services: [redis:7]
cache:
  paths: [.cache]
before_script:
  - pip --version
after_script: [date]
default:
  tags: [docker]
  retry: 1
unit:
  script: [make]
EOF
adds "default: image:" - <<'EOF'
default:
  image: python:3.13
unit:
  script: [make]
EOF
adds "a mise image of its own" - <<'EOF'
default:
  image: jdxcode/mise:2026.1.0-debian
unit:
  script: [make]
EOF
expect "a mise image of its own: no second one" "$(grep -c jdxcode "$P/.gitlab-ci.yml")" 1
expect "a mise image of its own that has no digest: says so" "$(grep -c 'should be pinned by tag and digest' <<<"$FIRST_ERR")" 1
PIN="jdxcode/mise:2026.1.0-debian@sha256:$(printf 'a%.0s' $(seq 64))"
# one_image <label> <count>: the file on stdin; that many lines name mise.
one_image() {
    adds "$1" -
    expect "$1: mise images in the file" "$(grep -cE '^[^#]*/mise[:@]' "$P/.gitlab-ci.yml")" "$2"
    expect "$1: no other version" "$(grep -oE '[a-z./]+/mise[:@][^" ]*' "$P/.gitlab-ci.yml" | sort -u | grep -c .)" 1
}
one_image "a mise image of its own, digest only" 1 <<EOF
default:
  image: jdxcode/mise@${PIN#*@}
unit:
  script: [make]
EOF
one_image "a mise image of its own, a mapping" 1 <<EOF
default:
  tags: [docker]
  image:
    # ours
    name: "$PIN"
    entrypoint: [""]
unit:
  script: [make]
EOF
one_image "a mise image of its own, a mapping on one line" 1 <<EOF
default: { image: { name: "$PIN", entrypoint: [""] }, tags: [a] }
unit:
  script: [make]
EOF
one_image "a mise image of its own, top level, a mapping" 1 <<EOF
image:
  name: $PIN
unit:
  script: [make]
EOF
one_image "a mise image of its own, from a variable" 1 <<EOF
variables:
  MISE_IMAGE: $PIN
default:
  image: \$MISE_IMAGE
unit:
  script: [make]
EOF
one_image "a mise image of its own, from an anchor" 1 <<EOF
.image: &image $PIN
default:
  image: *image
unit:
  script: [make]
EOF
one_image "a mise image of its own, another registry" 1 <<'EOF'
default:
  image: registry.example/mirror/mise:2026.1.0-debian
unit:
  script: [make]
EOF
one_image "no default image, a job with a mise image" 2 <<EOF
unit:
  image: $PIN
  script: [make]
EOF
one_image "another default image, a job with a mise image" 2 <<EOF
default:
  image: python:3.13
unit:
  image: { name: "$PIN" }
  script: [make]
EOF
one_image "another default image, no mise image" 1 <<'EOF'
default:
  image: python:3.13
  cache:
    key: mise
unit:
  script: [make]
EOF
adds "include: a string" "other files" <<'EOF'
include: '/ci/own/x.yml'
unit:
  script: [make]
EOF
adds "include: a flow list" "other files" <<'EOF'
include: [ '/ci/own/x.yml' ] # ours
unit:
  script: [make]
EOF
adds "include: a mapping" "other files" <<'EOF'
include:
  # ours
  local: /ci/own/x.yml
  rules:
    - if: $CI_COMMIT_BRANCH

unit:
  script: [make]
EOF
adds "include: a list, unindented" "other files" <<'EOF'
include:
- local: /ci/own/x.yml
- project: group/ci
  file: /ci/gitlab.yml
unit:
  script: [make]
EOF
adds "comments, a document start, and a job after it" - <<'EOF'
# Our pipeline.
---
# The unit tests.
unit:
  script:
    - |
      stages: no key
      echo "stage: build"
EOF
adds "an empty file" - </dev/null
printf 'stages: [test]\r\nunit:\r\n  script: [make]\r\n' >"$WORK/crlf.yml"
adds "CRLF line ends" "lacks lint, release" <"$WORK/crlf.yml"
expect "CRLF line ends: on every line" "$(grep -vc $'\r$' "$P/.gitlab-ci.yml")" 0

echo ""
echo "=== what cannot be added safely ==="
refuses() { # <label> <text>
    local label="$1" want="$2" v
    cat >"$WORK/in.yml"
    for v in default mise; do
        new_project <"$WORK/in.yml"
        h write "$P" "$v"
        if [[ "$RC" -eq 1 ]] && grep -qF "PROBLEM: " <<<"$ERR" && grep -qF -- "$want" <<<"$ERR" \
            && cmp -s "$P/before.yml" "$P/.gitlab-ci.yml"; then
            pass "$label, $v"
        else
            fail "$label, $v: rc $RC, $ERR"
        fi
    done
}
for j in release checks summary commit-standards; do
    refuses "a job named $j" "it has a job \"$j\"" <<<"$j:"$'\n'"  script: [make]"
done
refuses "a keyword both at the top level and in default:" "cache: is at the top level and in default:" <<'EOF'
cache: { paths: [a] }
default:
  cache:
    paths: [b]
unit:
  script: [make]
EOF
refuses "test before lint" "lint must come first" <<'EOF'
stages: [test, lint, release]
unit:
  script: [make]
EOF
refuses "stages from an anchor" "not a plain list" <<'EOF'
.s: &s [build, test]
stages: *s
unit:
  script: [make]
EOF
refuses "an include cpf cannot extend" "include: is written in a way" <<'EOF'
include: [
  '/ci/own/x.yml']
unit:
  script: [make]
EOF
refuses "a file in flow style" "flow style" <<<'{ unit: { script: [make] } }'
refuses "types:" "old name of stages" <<'EOF'
types: [build]
unit:
  script: [make]
EOF
new_project <<'EOF'
workflow:
  rules:
    - if: $OUR_SWITCH == "on"
unit:
  script: [make]
EOF
h diff "$P" default
if [[ "$RC" -eq 0 ]] && grep -q 'cannot tell from its workflow: rules whether merge request pipelines and pipelines of the default branch run' <<<"$ERR"; then
    pass "rules on a variable of the project: says that it cannot tell"
else
    fail "rules on a variable of the project: rc $RC, $ERR"
fi
new_project <<'EOF'
workflow:
  rules:
    - if: $CI_COMMIT_BRANCH == "main"
    - if: $CI_MERGE_REQUEST_IID
unit:
  script: [make]
EOF
git init -q "$P"
git -C "$P" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
h diff "$P" default
if [[ "$RC" -eq 0 ]] && ! grep -q workflow <<<"$ERR"; then pass "a rule on the name of the default branch"; else fail "a rule on the name of the default branch: $ERR"; fi
mv "$P/.gitlab-ci.yml" "$WORK/shared.yml"
cp "$WORK/shared.yml" "$WORK/shared.orig"
ln -s "$WORK/shared.yml" "$P/.gitlab-ci.yml"
h write "$P" default
if [[ "$RC" -eq 1 && -L "$P/.gitlab-ci.yml" ]] && cmp -s "$WORK/shared.yml" "$WORK/shared.orig"; then
    pass "a symlink is not written through"
else
    fail "a symlink: rc $RC"
fi

echo ""
echo "=== jobs that ran in the base's default image ==="
OLD_IMAGE="node:22.24.0-slim@sha256:0000000000000000000000000000000000000000000000000000000000000000"
old_base() { printf 'stages:\n  - lint\ndefault:\n  # ours\n  image: %s\n\nchecks:\n  image: x\n' "$OLD_IMAGE" >"$P/ci/gitlab/gitlab-ci-base.yml"; }
image_case() { # <label> <added|nothing|refused>
    local got
    new_project
    old_base
    h image-diff "$P"
    cmp -s "$P/before.yml" "$P/.gitlab-ci.yml" || fail "$1: image-diff wrote the file"
    h image-write "$P"
    if [[ "$RC" -ne 0 ]]; then
        got=refused
    elif grep -q 'nothing to change' <<<"$ERR"; then
        got=nothing
    else
        got=added
        cp "$SAFE/gitlab-ci-base.yml" "$P/ci/gitlab/"
        [[ "$(node -e 'const d=require(process.argv[1]).load(require("fs").readFileSync(process.argv[2],"utf8"));console.log(d.default.image)' "$JSYAML" "$P/.gitlab-ci.yml")" == "$OLD_IMAGE" ]] || got="wrong image"
        [[ "$(gitlab valid "$P/.gitlab-ci.yml")" == ok ]] || got="$(gitlab valid "$P/.gitlab-ci.yml")"
    fi
    expect "$1" "$got" "$2"
}
image_case "a job without an image" added <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
unit:
  script: [npm test]
EOF
image_case "the same, with a default: for other things" added <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
default:
  tags: [docker]
unit:
  script: [npm test]
EOF
image_case "every job names its image" nothing <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
unit:
  image: node:22
  script: [npm test]
child:
  trigger: group/other
EOF
image_case "the project has a default image" nothing <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
default: { image: node:22 }
unit:
  script: [npm test]
EOF
image_case "no jobs" nothing <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
EOF
image_case "a default: on one line" refused <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
default: { tags: [docker] }
unit:
  script: [npm test]
EOF
image_case "an image through an anchor, extends: and both" nothing <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
.setup: &setup
  image: foo:1
.more:
  extends: .setup
lint:
  <<: *setup
  script: [lint]
unit:
  extends: .more
  script: [npm test]
EOF
image_case "an anchor and extends: without an image" added <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
.setup: &setup
  before_script: [x]
lint:
  <<: *setup
  script: [lint]
unit:
  extends: .setup
  script: [npm test]
EOF
image_case "a job name with a colon" added <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
"build:mac":
  image: foo:1
  script: [x]
build:linux:
  script: [x]
EOF
image_case "a list of anchors" nothing <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
.a: &a
  before_script: [x]
.b: &b
  image: foo:1
unit:
  <<:
    - *a
    - *b
  script: [npm test]
EOF
image_case "a job on one line" refused <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
unit: { script: [npm test] }
EOF
image_case "extends: over several lines" refused <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
.a:
  image: foo:1
unit:
  extends: [
    .a
  ]
  script: [npm test]
EOF
image_case "extends: out of the file: cannot tell, nothing written" refused <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
  - local: /other.yml
unit:
  extends: .elsewhere
  script: [npm test]
EOF
if grep -q 'cannot tell whether these jobs name an image.*: unit\.' <<<"$ERR"; then pass "and names the job"; else fail "cannot tell: $ERR"; fi
new_project <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.mise.yml
unit:
  script: [npm test]
EOF
old_base
h image-diff "$P"
if [[ "$RC" -eq 0 && -z "$OUT" ]] && grep -q 'on the mise base' <<<"$ERR"; then pass "on the mise base no node image is offered"; else fail "mise base: $RC $ERR"; fi
new_project <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
unit:
  script: [npm test]
EOF
h image-diff "$P"
if [[ "$RC" -eq 0 && -z "$OUT" ]] && grep -q 'sets no default image' <<<"$ERR"; then
    pass "the base of this version is installed: nothing to ask"
else
    fail "the base of this version is installed: $RC $ERR"
fi

new_project <<'EOF'
unit:
  script: [npm test]
EOF
old_base
h image-diff "$P"
if [[ "$RC" -eq 0 && -z "$OUT" ]] && grep -q 'does not include the cpf base' <<<"$ERR" && ! grep -q 'sets no default image' <<<"$ERR"; then
    pass "a file without the include: says that, not something about the base"
else
    fail "a file without the include: $RC $ERR"
fi

echo ""
echo "=== jobs that keep a merge request pipeline from being cancelled ==="
CURRENT="$CPF/scaffold/gitlab-current/ci/gitlab"
# blocks <label> <jobs, or -> [level directory]: the file on stdin, without its include.
blocks() {
    local got
    new_project < <(printf 'include:\n  - local: /ci/gitlab/gitlab-ci-base.yml\n'; cat)
    cp "${3:-$CURRENT}"/*.yml "$P/ci/gitlab/"
    h interruptible "$P"
    got="$(sed -n 's/^These jobs of .gitlab-ci.yml are not interruptible: \(.*\)\. Once one.*/\1/p' <<<"$OUT")"
    [[ -n "$OUT" ]] || got=-
    cmp -s "$P/before.yml" "$P/.gitlab-ci.yml" || got="file written"
    expect "$1" "$RC $got$ERR" "0 $2"
}
# shellcheck disable=SC2016  # GitLab variables
MR_JOB='  script: [make]
  rules:
    - if: $CI_MERGE_REQUEST_IID'
blocks "a job for merge requests" "lint, e2e" <<EOF
lint:
$MR_JOB
e2e:
  interruptible: false
$MR_JOB
unit:
  interruptible: true
$MR_JOB
EOF
blocks "the same at the safe level: nothing to say" - "$SAFE" <<EOF
lint:
$MR_JOB
EOF
blocks "interruptible on the rule, and from default:" one <<EOF
default:
  interruptible: true
unit:
$MR_JOB
      interruptible: true
lint:
$MR_JOB
one:
  interruptible: false
$MR_JOB
EOF
blocks "jobs that no merge request pipeline has, or that wait for a click" - <<EOF
branch:
  script: [make]
main:
  script: [make]
  rules:
    - if: \$CI_COMMIT_BRANCH == \$CI_DEFAULT_BRANCH
old:
  script: [make]
  only: [main]
click:
$MR_JOB
      when: manual
click2:
  when: manual
$MR_JOB
child:
  trigger: group/other
  rules:
    - if: \$CI_MERGE_REQUEST_IID
.template:
$MR_JOB
EOF
blocks "only: merge_requests" old <<'EOF'
old:
  script: [make]
  only:
    - merge_requests
EOF
blocks "extends, a list of them, and anchors" "a, c, e" <<EOF
.mr: &mr
$MR_JOB
.ok:
  interruptible: true
a:
  extends: .mr
b:
  extends: [.mr, .ok]
c:
  extends:
  - .ok
  - .no
.no:
  extends: .mr
  interruptible: false
d:
  <<: *mr
  interruptible: true
e:
  <<: *mr
EOF
blocks "a template of another file" "a (?)" <<'EOF'
a:
  extends: .elsewhere
b:
  extends: .elsewhere
  interruptible: true
EOF
if grep -q '(?): it takes settings from another file' <<<"$OUT"; then pass "says what (?) means"; else fail "(?) unexplained: $OUT"; fi
for v in interruptible none; do
    blocks "the project's own auto_cancel: $v" - <<EOF
workflow:
  auto_cancel:
    on_new_commit: $v
lint:
$MR_JOB
EOF
done
blocks "auto_cancel: conservative is the default" lint <<EOF
workflow:
  auto_cancel:
    on_new_commit: conservative
lint:
$MR_JOB
EOF

echo ""
echo "=== usage ==="
rm -f "$P/.gitlab-ci.yml"
h diff "$P" default
expect "no .gitlab-ci.yml" "$RC" 0
for a in "diff|" "diff|/" "image-diff|$WORK/none" "interruptible|$WORK/none" "nothing|$P"; do
    h "${a%%|*}" "${a#*|}" default
    expect "'${a%%|*}' for '${a#*|}'" "$RC" 2
done

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
