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
# - GitLab lint jobs are interruptible and the release job is not.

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

# Both GitLab bases: the default one and the mise variant.
job_block() { awk -v j="$1:" '$0 == j {on=1; print; next} on && /^[a-z]/ {exit} on {print}' "$G"; }
for G in .claude-plugin/scaffold/gitlab/ci/gitlab/gitlab-ci-base.yml \
    .claude-plugin/scaffold/gitlab/ci/gitlab/gitlab-ci-base.mise.yml; do
    n="${G##*/}"
    if [[ ! -f "$G" ]]; then
        fail "$n missing"
        continue
    fi
    for job in checks commit-standards; do
        if grep -q '^  interruptible: true' <<<"$(job_block "$job")"; then
            pass "$n: $job is interruptible"
        else
            fail "$n: $job is not interruptible"
        fi
    done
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
