#!/bin/bash
set -euo pipefail

# CI ordering rules that prevent races and false greens:
# - a required summary job that runs under always() fails on any result
#   other than success or skipped (cancelled included);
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
    if grep -q '== "failure"' "$f"; then
        fail "$f: summary passes cancelled jobs (checks only == \"failure\")"
    elif grep -q 'success | skipped)' "$f"; then
        pass "$f: summary fails on any result but success or skipped"
    else
        fail "$f: summary result check not found"
    fi
done

for f in .github/workflows/ci.yml \
    .claude-plugin/scaffold/github/.github/workflows/ci.yml; do
    if grep -q '^concurrency:' "$f" \
        && grep -q "cancel-in-progress: \${{ github.event_name == 'pull_request' }}" "$f"; then
        pass "$f: concurrency group, cancelling only PR runs"
    else
        fail "$f: missing concurrency group"
    fi
done

G=.claude-plugin/scaffold/gitlab/ci/gitlab/gitlab-ci-base.yml
job_block() { awk -v j="$1:" '$0 == j {on=1; print; next} on && /^[a-z]/ {exit} on {print}' "$G"; }
for job in checks commit-standards; do
    if grep -q '^  interruptible: true' <<<"$(job_block "$job")"; then
        pass "gitlab $job is interruptible"
    else
        fail "gitlab $job is not interruptible"
    fi
done
if grep -q 'interruptible: true' <<<"$(job_block release)"; then
    fail "gitlab release must not be interruptible"
else
    pass "gitlab release is not interruptible"
fi

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
