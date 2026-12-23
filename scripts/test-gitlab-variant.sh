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
PIN="$(grep -oE 'jdxcode/mise:[^[:space:]"]+' "$OUT" | head -n 1)"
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

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
