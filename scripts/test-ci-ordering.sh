#!/bin/bash
set -euo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# CI ordering rules that prevent races and false greens:
# - a required summary job that runs under always() fails on any result
#   other than success, skipped and cancelled included
#   (test-ci-templates.sh runs its script with every result);
# - the GitHub CI entry workflows have a concurrency group;
# - GitLab lint jobs are never interruptible on the default branch; in MRs
#   commit-standards is, and checks at the current feature level (the safe
#   one cannot tell MRs apart); the release job never is.

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$REPO_ROOT"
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

for f in .github/workflows/ci.yml \
    .claude-plugin/scaffold/github/.github/workflows/ci-base.yml; do
    if grep -qE '== "?failure|success \| skipped' "$f"; then
        fail "$f: summary passes jobs that did not run"
    elif grep -qF "\"\$result\" != success" "$f"; then
        pass "$f: summary fails on any result but success"
    else
        fail "$f: summary result check not found"
    fi
done

for f in .github/workflows/ci.yml \
    .claude-plugin/scaffold/github/.github/workflows/ci.yml; do
    if grep -q '^concurrency:' "$f" \
        && grep -qF "group: ci-\${{ github.event.pull_request.number || github.run_id }}" "$f" \
        && grep -qF "cancel-in-progress: \${{ github.event_name == 'pull_request' }}" "$f"; then
        pass "$f: superseded PR runs are cancelled, every other run has its own group"
    else
        fail "$f: concurrency group missing, or shared by pushes"
    fi
done

# Both GitLab bases, the default one and the mise variant, at both levels.
job_block() { awk -v j="$1:" '$0 == j {on=1; print; next} on && /^[a-z]/ {exit} on {print}' "$G"; }
for G in .claude-plugin/scaffold/gitlab/ci/gitlab/gitlab-ci-base.yml \
    .claude-plugin/scaffold/gitlab/ci/gitlab/gitlab-ci-base.mise.yml \
    .claude-plugin/scaffold/gitlab-current/ci/gitlab/gitlab-ci-base.yml \
    .claude-plugin/scaffold/gitlab-current/ci/gitlab/gitlab-ci-base.mise.yml; do
    n="${G#.claude-plugin/scaffold/}"
    n="${n%%/*}/${n##*/}"
    if [[ ! -f "$G" ]]; then
        fail "$n missing"
        continue
    fi
    if grep -q '^  interruptible: true' <<<"$(job_block commit-standards)"; then
        pass "$n: commit-standards (MRs only) is interruptible"
    else
        fail "$n: commit-standards is not interruptible"
    fi
    # On the default branch every commit's checks run to the end. At the
    # current level superseded MR checks may stop.
    block="$(job_block checks)"
    if [[ "$n" == gitlab/* ]]; then
        if grep -q '^  interruptible: false' <<<"$block" && ! grep -qE '^[^#]*interruptible: true' <<<"$block"; then
            pass "$n: checks is never interruptible"
        else
            fail "$n: checks can be cancelled on the default branch"
        fi
        block=""
    fi
    # shellcheck disable=SC2016  # GitLab variables
    if [[ -z "$block" ]]; then
        :
    elif grep -q '^  interruptible: false' <<<"$block" \
        && [[ "$(grep -B 1 '^      interruptible: true' <<<"$block" | head -n 1)" == '    - if: $CI_MERGE_REQUEST_IID' ]] \
        && [[ "$(grep -c 'interruptible: true' <<<"$block")" -eq 1 ]]; then
        pass "$n: checks is interruptible only in MR pipelines"
    else
        fail "$n: checks can be cancelled on the default branch, or not in MRs"
    fi
    block="$(job_block release)"
    if [[ -z "$block" ]]; then
        fail "$n: release job not found"
    elif grep -q 'interruptible: true' <<<"$block"; then
        fail "$n: release must not be interruptible"
    else
        pass "$n: release is not interruptible"
    fi
done

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
