#!/bin/bash
set -euo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# GitLab CI base selection (cpf-gitlab-variant.sh). mise is optional: a
# project without mise.toml or .mise.toml gets the default base and an
# unchanged host .gitlab-ci.yml; a mise project gets the mise base and a
# host file that includes it and names a pinned jdxcode/mise image. At
# upgrade the base a host already includes stays active.

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
V="$REPO_ROOT/.claude-plugin/lib/cpf-gitlab-variant.sh"
HOST_TEMPLATE="$REPO_ROOT/.claude-plugin/scaffold/gitlab/.gitlab-ci.yml"
SCAFFOLD_GITLAB="$REPO_ROOT/.claude-plugin/scaffold/gitlab"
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
expect() {
    local want="$1" got="$2" label="$3"
    if [[ "$got" == "$want" ]]; then
        pass "$label: $got"
    else
        fail "$label: want $want, got $got"
    fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "=== both variants ship ==="
for rel in "$(bash "$V" base default)" "$(bash "$V" base mise)"; do
    if [[ -f "$SCAFFOLD_GITLAB/$rel" ]]; then
        pass "scaffold has $rel"
    else
        fail "scaffold lacks $rel"
    fi
done
expect ci/gitlab/gitlab-ci-base.mise.yml "$(bash "$V" other default)" "other default"
expect ci/gitlab/gitlab-ci-base.yml "$(bash "$V" other mise)" "other mise"

echo ""
echo "=== detect: mise only with a mise config ==="
P="$TMP/plain"
mkdir -p "$P"
expect default "$(bash "$V" detect "$P")" "no mise config"
touch "$P/.tool-versions" "$P/mise.local.toml"
expect default "$(bash "$V" detect "$P")" ".tool-versions and mise.local.toml only"
M="$TMP/mise"
mkdir -p "$M"
touch "$M/mise.toml"
expect mise "$(bash "$V" detect "$M")" "mise.toml"
D="$TMP/dotmise"
mkdir -p "$D"
touch "$D/.mise.toml"
expect mise "$(bash "$V" detect "$D")" ".mise.toml"
# Every project config mise reads, and names that look like one but are
# not (the list measured with mise, highest precedence first).
CONFIGS=(.mise.toml mise.toml mise/config.toml mise/conf.d/go/mise.toml
    mise/conf.d/go.toml .mise/config.toml .mise/conf.d/go/mise.toml
    .mise/conf.d/go.toml .config/mise.toml .config/mise/mise.toml
    .config/mise/config.toml .config/mise/conf.d/go/mise.toml
    .config/mise/conf.d/go.toml)
NOT_CONFIGS=(mise/mise.toml .mise/mise.toml mise.local.toml .mise.local.toml
    mise.ci.toml mise/config.local.toml .config/mise/config.local.toml
    mise/conf.d/.go.toml mise/conf.d/.go/mise.toml mise/conf.d/go/other.toml
    .config/mise/conf.d/.go.toml mise.lock .tool-versions)
# The runtime has the same list (cpf_mise_configs): both must agree on
# every name, or the CI base and the checks disagree about mise.
MISE_LIB="$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/runtime/lib/cpf-mise.sh"
runtime_says() {
    if [[ -n "$(CPF_PROJECT_ROOT="$1" bash -c 'source "$1"; cpf_mise_configs' _ "$MISE_LIB" 2>/dev/null)" ]]; then
        echo mise
    else
        echo default
    fi
}
n=0
for want in mise default; do
    if [[ "$want" == mise ]]; then names=("${CONFIGS[@]}"); else names=("${NOT_CONFIGS[@]}"); fi
    for f in "${names[@]}"; do
        n=$((n + 1))
        D="$TMP/names/$n"
        mkdir -p "$(dirname "$D/$f")"
        touch "$D/$f"
        expect "$want" "$(bash "$V" detect "$D")" "detect with only $f"
        expect "$want" "$(runtime_says "$D")" "the runtime's cpf_mise_configs with only $f"
    done
done

echo ""
echo "=== host-ci: the default template is left alone without mise ==="
# Init writes the template as is for a default project: nothing to run.
# For a mise project it writes host-ci's output.
OUT="$TMP/host-mise.yml"
bash "$V" host-ci "$HOST_TEMPLATE" >"$OUT"
if grep -qE '^  - local: /ci/gitlab/gitlab-ci-base\.mise\.yml$' "$OUT" \
    && ! grep -qE 'gitlab-ci-base\.yml' <<<"$(grep -vE '^[[:space:]]*#' "$OUT")"; then
    pass "host-ci includes the mise base and no longer the default base"
else
    fail "host-ci include not switched"
fi
if grep -qE '^  image: jdxcode/mise:[0-9.]+-debian@sha256:[0-9a-f]{64}$' "$OUT" \
    && grep -q '^default:' "$OUT"; then
    pass "host-ci sets a jdxcode/mise -debian image pinned by tag and digest"
else
    fail "host-ci did not set a pinned mise image"
fi
if diff <(grep -vE '^(  - local:|default:|  image:|# The mise base|# jdxcode/mise)' "$OUT" | grep -v '^$') \
    <(grep -vE '^  - local:' "$HOST_TEMPLATE" | grep -v '^$') >/dev/null; then
    pass "host-ci changes nothing else in the template"
else
    fail "host-ci changed other lines of the template"
fi
if "$REPO_ROOT/node_modules/.bin/prettier" --config "$REPO_ROOT/.claude-plugin/scaffold/common/.prettierrc.json" \
    --check "$OUT" >/dev/null 2>&1; then
    pass "host-ci output is prettier-clean"
else
    fail "host-ci output is not prettier-clean"
fi

echo ""
echo "=== host-ci: an existing host file ==="
cat >"$TMP/existing.yml" <<'EOF'
include:
  - local: ci/gitlab/gitlab-ci-base.yml
  - local: ci/extra.yml

lint-python:
  script:
    - ruff check .
EOF
bash "$V" host-ci "$TMP/existing.yml" >"$TMP/existing.out"
n_extra="$(grep -n '^  - local: ci/extra.yml$' "$TMP/existing.out" | cut -d: -f1)"
n_default="$(grep -n '^default:' "$TMP/existing.out" | cut -d: -f1)"
n_job="$(grep -n '^lint-python:' "$TMP/existing.out" | cut -d: -f1)"
if [[ -z "$n_extra" || -z "$n_default" || -z "$n_job" ]] \
    || [[ "$n_default" -lt "$n_extra" || "$n_default" -gt "$n_job" ]]; then
    fail "default block not between the include list and the first job"
elif grep -q '^  - local: ci/extra.yml$' "$TMP/existing.out" \
    && grep -q '^default:' "$TMP/existing.out" \
    && grep -q '^lint-python:' "$TMP/existing.out"; then
    pass "default image follows the whole include list; other entries kept"
else
    fail "existing host file mangled: $(tr '\n' '|' <"$TMP/existing.out")"
fi
cat >"$TMP/has-default.yml" <<'EOF'
include:
  - local: ci/gitlab/gitlab-ci-base.yml
default:
  image: registry.example/own-mise:1
EOF
ERR="$(bash "$V" host-ci "$TMP/has-default.yml" 2>&1 >"$TMP/has-default.out")"
if [[ "$(grep -c '^default:' "$TMP/has-default.out")" -eq 1 ]] \
    && grep -q 'own-mise:1' "$TMP/has-default.out" \
    && grep -q 'already sets default' <<<"$ERR"; then
    pass "a host default: is kept, with a note"
else
    fail "host default: not kept"
fi

echo ""
echo "=== host-ci: common host layouts give the same document, switched ==="
# Every output is parsed with a YAML parser (js-yaml, from node_modules)
# and compared with the parsed input: only the include path of the cpf
# base and the default image may differ. GitLab rejects `image:` together
# with `default: image:`, so that combination must never be printed.
cat >"$TMP/compare.js" <<'EOF'
const fs = require('fs');
const yaml = require(process.argv[2]);
const load = (f) => yaml.loadAll(fs.readFileSync(f, 'utf8'));
const [, , , inFile, outFile, where] = process.argv;
const before = load(inFile);
const after = load(outFile);
const OLD = 'ci/gitlab/gitlab-ci-base.yml';
const NEW = 'ci/gitlab/gitlab-ci-base.mise.yml';
const die = (m) => { console.log(m); process.exit(1); };
const image = /^jdxcode\/mise:[0-9.]+-debian@sha256:[0-9a-f]{64}$/;
const doc = after[after.length - 1];
if (JSON.stringify(doc.include).split(NEW).length !== 2) die('mise base not included once');
if (doc.image !== undefined && doc.default && doc.default.image !== undefined)
  die('both image: and default: image:');
if (where === 'added') {
  if (!doc.default || !image.test(doc.default.image)) die('no pinned default image');
  delete doc.default.image;
  if (before[before.length - 1].default == null) {
    if (Object.keys(doc.default).length) die('default: has other keys');
    delete doc.default;
    delete before[before.length - 1].default;
  }
}
const switchBase = (v) => JSON.parse(JSON.stringify(v).split(OLD).join(NEW));
const last = before[before.length - 1];
last.include = switchBase(last.include);
if (JSON.stringify(before) !== JSON.stringify(after)) die('other content changed: ' + JSON.stringify(after));
EOF
JSYAML="$REPO_ROOT/node_modules/js-yaml"
[[ -d "$JSYAML" ]] || cpf_test_skip "node_modules/js-yaml not found (run npm ci)"
# GitLab parses with Ruby's psych: check with it too where ruby exists.
ruby_parses() {
    command -v ruby >/dev/null 2>&1 || return 0
    ruby -ryaml -e 'YAML.parse_stream(File.read(ARGV[0]))' "$1" >/dev/null 2>&1
}
# layout <label> <added|kept>: the host file is on stdin.
layout() {
    local label="$1" where="$2" rc=0 out
    cat >"$TMP/in.yml"
    bash "$V" host-ci "$TMP/in.yml" >"$TMP/out.yml" 2>"$TMP/err" || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        fail "$label: rc $rc: $(cat "$TMP/err")"
    elif ! out="$(node "$TMP/compare.js" "$JSYAML" "$TMP/in.yml" "$TMP/out.yml" "$where" 2>&1)"; then
        fail "$label: $(grep -m 1 . <<<"$out") in: $(tr '\n' '|' <"$TMP/out.yml")"
    elif ! ruby_parses "$TMP/out.yml"; then
        fail "$label: ruby cannot parse the output"
    elif [[ "$where" == kept ]] && ! grep -q 'already sets' "$TMP/err"; then
        fail "$label: no note about the image the host already sets"
    else
        pass "$label"
    fi
}
layout "the scaffold template" added <"$HOST_TEMPLATE"
layout "unindented include list" added <<'EOF'
include:
- local: /ci/gitlab/gitlab-ci-base.yml
- local: /ci/extra.yml

test:
  script:
  - make test
EOF
layout "unindented list, no blank line, comment before the job" added <<'EOF'
stages: [lint, test, release]
include:
- local: /ci/gitlab/gitlab-ci-base.yml
# The unit tests.
test:
  script: [make test]
EOF
layout "blank lines and comments inside the list" added <<'EOF'
include:

  # cpf
  - local: /ci/gitlab/gitlab-ci-base.yml

  # ours: gitlab-ci-base.yml must stay first
  - local: /ci/extra.yml

# Not indented, still inside the list.
  - project: group/ci
    file: /templates/build.yml

test:
  script: [make test]
EOF
layout "plain string" added <<'EOF'
include: ci/gitlab/gitlab-ci-base.yml
test:
  script: [make test]
EOF
layout "list of strings, quoted" added <<'EOF'
include:
  - "/ci/gitlab/gitlab-ci-base.yml"
  - '/ci/extra.yml'
EOF
layout "mapping" added <<'EOF'
include:
  local: /ci/gitlab/gitlab-ci-base.yml
test:
  script: [make test]
EOF
layout "flow list on one line" added <<'EOF'
include: [{ local: /ci/extra.yml }, { local: /ci/gitlab/gitlab-ci-base.yml }] # both
test:
  script: [make test]
EOF
layout "flow list over several lines" added <<'EOF'
include: [
  /ci/gitlab/gitlab-ci-base.yml,
  /ci/extra.yml,
  ]
test:
  script: [make test]
EOF
# A closing bracket in column 0: js-yaml rejects it, GitLab's parser
# (Ruby's psych) accepts it.
printf 'include: [\n  /ci/gitlab/gitlab-ci-base.yml,\n]\ntest:\n  script: [make]\n' >"$TMP/in.yml"
bash "$V" host-ci "$TMP/in.yml" >"$TMP/out.yml"
if [[ "$(grep -n '^]$' "$TMP/out.yml" | cut -d: -f1)" -lt "$(grep -n '^default:$' "$TMP/out.yml" | cut -d: -f1)" ]] \
    && ruby_parses "$TMP/out.yml"; then
    pass "flow list with the closing bracket in column 0"
else
    fail "flow list with the closing bracket in column 0: $(tr '\n' '|' <"$TMP/out.yml")"
fi
layout "include last, after the jobs" added <<'EOF'
test:
  script:
    - |
      echo one

      echo two
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
EOF
printf 'include:\n  - local: /ci/gitlab/gitlab-ci-base.yml' >"$TMP/nonl.yml"
layout "no newline at the end of the file" added <"$TMP/nonl.yml"
printf 'include:\r\n- local: /ci/gitlab/gitlab-ci-base.yml\r\n\r\ntest:\r\n  script: [make]\r\n' >"$TMP/crlf.yml"
layout "CRLF line ends" added <"$TMP/crlf.yml"
if [[ "$(grep -c $'\r$' "$TMP/out.yml")" -eq "$(grep -c '' "$TMP/out.yml")" ]]; then
    pass "CRLF line ends: the added lines use them too"
else
    fail "CRLF line ends: mixed line ends"
fi
layout "document start, spec header" added <<'EOF'
spec:
  inputs:
    env:
      default: test
---
include:
- local: /ci/gitlab/gitlab-ci-base.yml
test:
  script: [make test]
EOF
layout "the base path in a job is not touched" added <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
test:
  script: [make test]
  rules:
    - changes: [ci/gitlab/gitlab-ci-base.yml]
EOF
layout "include rules" added <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
    rules:
      - if: $CI_PIPELINE_SOURCE != "schedule"
test:
  script: [make test]
EOF
layout "top-level image:" kept <<'EOF'
image: python:3.13
include:
- local: /ci/gitlab/gitlab-ci-base.yml
test:
  script: [make test]
EOF
layout "top-level image: as a mapping, after the include" kept <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
image:
  name: python:3.13
  entrypoint: [""]
EOF
layout "top-level image: and default: without one" kept <<'EOF'
image: python:3.13
default:
  tags: [docker]
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
EOF
layout "default: with an image" kept <<'EOF'
default:

  # ours
  tags: [docker]
  image: registry.example/mise:1
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
EOF
layout "default: without an image gets one" added <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
default: # shared
    tags:
    - docker
    before_script:
      - echo "image: no"
test:
  image: python:3.13
  script: [make test]
EOF
layout "empty default:" added <<'EOF'
default:
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
EOF
layout "a job with its own image" added <<'EOF'
include:
- local: /ci/gitlab/gitlab-ci-base.yml
image-build:
  image: docker:28
  script: [make image]
EOF
layout "already on the mise base, no image yet" added <<'EOF'
include:
- local: /ci/gitlab/gitlab-ci-base.mise.yml
test:
  script: [make test]
EOF

echo ""
echo "=== host-ci: what it cannot switch safely is refused ==="
# refuse <label> <text in the message>: nothing on stdout, exit 1.
refuse() {
    local label="$1" text="$2" rc=0
    cat >"$TMP/in.yml"
    bash "$V" host-ci "$TMP/in.yml" >"$TMP/out.yml" 2>"$TMP/err" || rc=$?
    if [[ "$rc" -eq 1 && ! -s "$TMP/out.yml" ]] && grep -qF -- "$text" "$TMP/err" \
        && grep -qF 'gitlab-ci-base.mise.yml' "$TMP/err"; then
        pass "$label"
    else
        fail "$label: rc $rc, stdout $(grep -c '' "$TMP/out.yml") lines, stderr: $(cat "$TMP/err")"
    fi
}
refuse "no include" "no top-level include" <<'EOF'
test:
  script: [make test]
EOF
refuse "include without the cpf base" "does not include" <<'EOF'
include:
  - local: /ci/extra.yml
EOF
refuse "the base only in a comment" "does not include" <<'EOF'
include:
  # - local: /ci/gitlab/gitlab-ci-base.yml
  - local: /ci/extra.yml
EOF
refuse "the base of another project" "another project" <<'EOF'
include:
  - project: group/ci
    file: /ci/gitlab/gitlab-ci-base.yml
EOF
refuse "the base by URL" "another project" <<'EOF'
include:
  - remote: https://example.com/ci/gitlab/gitlab-ci-base.yml
EOF
refuse "include twice" "more than one" <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
include:
  - local: /ci/extra.yml
EOF
refuse "the base included twice" "more than once" <<'EOF'
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
  - local: ci/gitlab/gitlab-ci-base.yml
EOF
refuse "default: on one line without an image" "default:" <<'EOF'
default: { tags: [docker] }
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
EOF
refuse "default: that merges an anchor" "default:" <<'EOF'
.shared: &shared
  tags: [docker]
default:
  <<: *shared
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
EOF
refuse "default: with a flow mapping on the next line" "one key per line" <<'EOF'
default:
  { interruptible: true,
    tags: [a] }
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
EOF
refuse "default: with a flow mapping that has an image" "one key per line" <<'EOF'
default:
  # ours
  { interruptible: true, image: foo }
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
EOF
refuse "default: with an anchor on the next line" "one key per line" <<'EOF'
default:
  &d
  tags: [a]
include:
  - local: /ci/gitlab/gitlab-ci-base.yml
EOF
refuse "a file that is indented as a whole" "no top-level include" <<'EOF'
  include:
    - local: /ci/gitlab/gitlab-ci-base.yml
EOF

echo ""
echo "=== diff and switch ==="
# Upgrade shows the one and writes the other; no redirect into the file
# that is being read.
cp "$TMP/existing.yml" "$TMP/sw.yml"
bash "$V" diff "$TMP/sw.yml" >"$TMP/sw.diff"
if cmp -s "$TMP/existing.yml" "$TMP/sw.yml" && grep -q '^+  - local: ci/gitlab/gitlab-ci-base.mise.yml$' "$TMP/sw.diff"; then
    pass "diff shows the change and leaves the file"
else
    fail "diff: $(cat "$TMP/sw.diff")"
fi
bash "$V" switch "$TMP/sw.yml"
if cmp -s "$TMP/existing.out" "$TMP/sw.yml"; then pass "switch writes what host-ci prints"; else fail "switch differs from host-ci"; fi
printf 'test:\n  script: [make]\n' >"$TMP/no.yml"
cp "$TMP/no.yml" "$TMP/no.orig"
rc=0
bash "$V" switch "$TMP/no.yml" 2>/dev/null || rc=$?
if [[ "$rc" -eq 1 ]] && cmp -s "$TMP/no.yml" "$TMP/no.orig"; then pass "a refused file is not touched"; else fail "refused switch: rc $rc"; fi

# A project's file without the include: everything the include needs comes
# with it (cpf-gitlab-host.sh), and one mise image.
S="$TMP/no include"
mkdir -p "$S"
printf '[tools]\nnode = "22"\njq = "1.8.2"\nshellcheck = "0.12.0"\n' >"$S/mise.toml"
OWN="jdxcode/mise@sha256:$(printf 'b%.0s' $(seq 64))"
printf 'default:\n  image: %s\ntest:\n  script: [make]\n' "$OWN" >"$S/.gitlab-ci.yml"
cp "$S/.gitlab-ci.yml" "$TMP/before.yml"
rc=0
bash "$V" diff "$S/.gitlab-ci.yml" >"$TMP/sw.diff" 2>"$TMP/err" || rc=$?
if [[ "$rc" -eq 0 ]] && cmp -s "$S/.gitlab-ci.yml" "$TMP/before.yml" \
    && grep -q '^+  - local: /ci/gitlab/gitlab-ci-base.mise.yml$' "$TMP/sw.diff"; then
    pass "diff of a project's file without the include shows the include"
else
    fail "diff of a project's file without the include: rc $rc, $(cat "$TMP/err")"
fi
rc=0
(cd "$S" && bash "$V" switch .gitlab-ci.yml) 2>"$TMP/err" || rc=$?
{ diff -u "$TMP/before.yml" "$S/.gitlab-ci.yml" || true; } | tail -n +3 >"$TMP/written"
if [[ "$rc" -eq 0 ]] && cmp -s "$TMP/written" <(tail -n +3 "$TMP/sw.diff"); then
    pass "switch writes that change"
else
    fail "switch of a project's file without the include: rc $rc, $(cat "$TMP/err")"
fi
expect 1 "$(grep -c '^[^#]*/mise[:@]' "$S/.gitlab-ci.yml")" "switch without the include: mise images in the file"
printf 'include:\n  - project: group/ci\n    file: /ci/gitlab/gitlab-ci-base.yml\n' >"$S/.gitlab-ci.yml"
rc=0
bash "$V" switch "$S/.gitlab-ci.yml" 2>"$TMP/err" || rc=$?
expect 1 "$rc" "the base of another project is still refused, exit"
# With the include and no default image: the mise image that a job names.
printf 'include:\n  - local: /ci/gitlab/gitlab-ci-base.yml\ntest:\n  image: jdxcode/mise:2026.1.0-debian@%s\n  script: [make]\n' "${OWN#*@}" >"$S/.gitlab-ci.yml"
bash "$V" switch "$S/.gitlab-ci.yml"
expect 1 "$(grep -oE 'jdxcode/mise[:@][^ ]*' "$S/.gitlab-ci.yml" | sort -u | grep -c .)" "switch with the include: mise versions in the file"
expect 2 "$(grep -c '^[^#]*jdxcode/mise:2026.1.0' "$S/.gitlab-ci.yml")" "switch with the include: the job's image is the default one"
printf 'include:\n  - local: /ci/gitlab/gitlab-ci-base.yml\ndefault:\n  image: jdxcode/mise:2026.1.0-debian@%s\n' "${OWN#*@}" >"$S/.gitlab-ci.yml"
expect "" "$(bash "$V" switch "$S/.gitlab-ci.yml" 2>&1)" "a pinned mise image as the default: messages"

echo ""
echo "=== tools: the mise config provides what the mise base needs ==="
# want_tools <label> <want: names, or -> : the project is $T.
want_tools() {
    local label="$1" want="$2" rc=0 out got=-
    out="$(bash "$V" tools "$T" 2>&1)" || rc=$?
    [[ -z "$out" ]] || got="$(sed -nE 's/^([a-z]+) = "[0-9]+\.[0-9]+\.[0-9]+"$/\1/p' <<<"$out" | tr '\n' ' ')"
    got="${got% }"
    [[ "$rc" -eq 0 && "$got" == - || "$rc" -eq 1 && "$got" != - ]] || got="$got, rc $rc"
    expect "$want" "$got" "$label"
}
# tools_project <mise.toml text>
tools_project() {
    T="$TMP/tools project"
    rm -rf "$T"
    mkdir -p "$T"
    printf '%s\n' "$1" >"$T/mise.toml"
    git init -q "$T"
}
tools_project '[tools]
node = "22"'
want_tools "only node" "jq shellcheck"
MSG="$(bash "$V" tools "$T")" || true
expect 1 "$(grep -c 'below the \[tools\] line of mise.toml:' <<<"$MSG")" "says where the lines go"
# Pasted where it says, they are enough.
awk -v add="$(grep -E '^[a-z]+ = ' <<<"$MSG" | tr '\n' '|')" '{ print } /^\[tools\]/ { gsub(/[|]/, "\n", add); printf "%s", add }' "$T/mise.toml" >"$T/x"
mv "$T/x" "$T/mise.toml"
want_tools "the lines pasted" -
tools_project '[env]
A = "1"'
want_tools "no [tools]" "node jq shellcheck"
bash "$V" tools "$T" 2>/dev/null | grep -E '^\[tools\]|^[a-z]+ = ' >>"$T/mise.toml" || true
want_tools "no [tools], the lines pasted at the end" -
tools_project '[tools]
"core:node" = "22"
"aqua:jqlang/jq" = { version = "1.8.2" }
"ubi:koalaman/shellcheck" = "0.12.0"'
want_tools "names with a backend" -
tools_project '[tools]
nodejs = "22"
"pipx:shellcheck-py" = "0.12.0.1"
[tools.jq]
version = "1.8.2"'
want_tools "nodejs, shellcheck-py, a table" -
tools_project '[tools]
# jq = "1.8.2"
node = "22"
shellcheck = "0.12.0"'
want_tools "jq only in a comment" jq
printf 'jq 1.8.2\n' >"$T/.tool-versions"
want_tools "jq in .tool-versions, which mise reads" -
mkdir -p "$T/apps/a"
touch "$T/apps/a/uv.lock"
want_tools "a uv.lock below the root" uv
expect "uv = \"$(sed -n 's/^ *uv_version=//p' "$SCAFFOLD_GITLAB/ci/gitlab/gitlab-ci-base.yml")\"" \
    "$(bash "$V" tools "$T" 2>/dev/null | grep '^uv')" "the uv version of the default base"
tools_project '[tools]
jq = "1.8.2"'
printf '[[package]]\nname = "shellcheck-py"\n' >"$T/uv.lock"
want_tools "shellcheck-py in uv.lock" "node uv"
expect "node = \"$(sed -n 's/^ *NODE_VERSION: //p' "$SCAFFOLD_GITLAB/ci/gitlab/gitlab-ci-base.yml")\"" \
    "$(bash "$V" tools "$T" 2>/dev/null | grep '^node')" "the node version of the default base"
printf 'v24.1.0\r\n' >"$T/.nvmrc"
expect 'node = "24.1.0"' "$(bash "$V" tools "$T" 2>/dev/null | grep '^node')" "the project's own node version"
want_tools ".nvmrc without the setting that makes mise read it" "node uv"
printf '[settings]\nidiomatic_version_file_enable_tools = ["node"]\n' >>"$T/mise.toml"
want_tools ".nvmrc with it" uv
expect "shellcheck = \"$(sed -n 's/^shellcheck //p' "$REPO_ROOT/.tool-versions")\"" \
    "$(rm "$T/uv.lock" && bash "$V" tools "$T" 2>/dev/null | grep '^shellcheck')" "the shellcheck version cpf tests with"
# diff and switch say it, and change the file all the same.
printf 'include:\n  - local: /ci/gitlab/gitlab-ci-base.yml\n' >"$T/.gitlab-ci.yml"
for c in diff switch; do
    rc=0
    bash "$V" "$c" "$T/.gitlab-ci.yml" >/dev/null 2>"$TMP/err" || rc=$?
    expect "0 1" "$rc $(grep -c '^shellcheck = ' "$TMP/err")" "$c names the missing tools"
done
printf 'test:\n  script: [make]\n' >"$T/.gitlab-ci.yml"
for c in diff write; do
    rc=0
    bash "$REPO_ROOT/.claude-plugin/lib/cpf-gitlab-host.sh" "$c" "$T" mise >/dev/null 2>"$TMP/err" || rc=$?
    expect "0 1" "$rc $(grep -c '^shellcheck = ' "$TMP/err")" "cpf-gitlab-host.sh $c names the missing tools"
done

echo ""
echo "=== active: the base a host uses today ==="
H="$TMP/host-default"
mkdir -p "$H/ci/gitlab"
cp "$HOST_TEMPLATE" "$H/.gitlab-ci.yml"
touch "$H/mise.toml" "$H/ci/gitlab/gitlab-ci-base.yml"
expect default "$(bash "$V" active "$H")" "mise.toml added to a host that includes the default base"
H2="$TMP/host-mise"
mkdir -p "$H2/ci/gitlab"
cp "$OUT" "$H2/.gitlab-ci.yml"
touch "$H2/ci/gitlab/gitlab-ci-base.yml" "$H2/ci/gitlab/gitlab-ci-base.mise.yml"
expect mise "$(bash "$V" active "$H2")" "host that includes the mise base (old base still on disk)"
H3="$TMP/host-nohost"
mkdir -p "$H3/ci/gitlab"
touch "$H3/ci/gitlab/gitlab-ci-base.mise.yml"
expect mise "$(bash "$V" active "$H3")" "no host file, mise base on disk"
H4="$TMP/host-none"
mkdir -p "$H4"
expect default "$(bash "$V" active "$H4")" "nothing on disk, no mise config"

echo ""
echo "=== one mise image pin everywhere it is written ==="
# Not grep | head: with pipefail, grep can die of SIGPIPE.
PIN="$(sed -nE 's/^  image: (jdxcode\/mise:[^[:space:]]+)$/\1/p' "$OUT")"
GUIDE="$SCAFFOLD_GITLAB/ci/gitlab/gitlab-ci-guide.md"
for f in "$HOST_TEMPLATE" "$GUIDE"; do
    others="$(grep -oE 'jdxcode/mise:[^[:space:]"`]+' "$f" | grep -vxF "$PIN" || true)"
    if [[ -n "$PIN" ]] && grep -qF "$PIN" "$f" && [[ -z "$others" ]]; then
        pass "${f##*/} names the helper's mise image ($PIN)"
    else
        fail "${f##*/} mise image differs from the helper's ($PIN): $others"
    fi
done

echo ""
echo "=== usage errors ==="
rc=0
bash "$V" base other >/dev/null 2>&1 || rc=$?
expect 2 "$rc" "unknown variant exits"
rc=0
bash "$V" detect >/dev/null 2>&1 || rc=$?
expect 2 "$rc" "missing argument exits"
for c in detect active tools; do
    for d in "" "$TMP/none"; do
        rc=0
        out="$(bash "$V" "$c" "$d" 2>/dev/null)" || rc=$?
        expect "2:" "$rc:$out" "$c with project directory '${d#"$TMP"/}' exits"
    done
done

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
