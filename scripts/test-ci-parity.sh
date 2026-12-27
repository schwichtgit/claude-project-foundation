#!/bin/bash
set -euo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# TEST-008: CI platform parity.
# Every CI platform template runs its checks through the cpf checks
# runtime -- the same entry points the Claude Code hooks and git hooks
# use -- and none invokes a linter directly. That is what makes the
# platforms equivalent: they cannot drift because they share one
# implementation.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCAFFOLD="$REPO_ROOT/.claude-plugin/scaffold"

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

GITHUB_BASE="$SCAFFOLD/github/.github/workflows/ci-base.yml"
GITHUB_HOST="$SCAFFOLD/github/.github/workflows/ci.yml"
GITHUB_RELEASE="$SCAFFOLD/github/.github/workflows/release.yml"
GITHUB_COMMITS="$SCAFFOLD/github/ci/github/workflows/commit-standards.yml"
GITLAB_BASE="$SCAFFOLD/gitlab/ci/gitlab/gitlab-ci-base.yml"
GITLAB_MISE="$SCAFFOLD/gitlab/ci/gitlab/gitlab-ci-base.mise.yml"
GITLAB_HOST="$SCAFFOLD/gitlab/.gitlab-ci.yml"
JENKINS="$SCAFFOLD/jenkins/Jenkinsfile"

# Non-comment lines only (YAML `#`, Groovy `//`).
code() { grep -vE '^[[:space:]]*(#|//)' "$1"; }

echo "=== templates exist ==="
for f in "$GITHUB_BASE" "$GITHUB_HOST" "$GITHUB_RELEASE" "$GITHUB_COMMITS" \
  "$GITLAB_BASE" "$GITLAB_MISE" "$GITLAB_HOST" "$JENKINS"; do
  if [[ -f "$f" ]]; then
    pass "${f#"$SCAFFOLD"/} exists"
  else
    fail "${f#"$SCAFFOLD"/} missing"
  fi
done

echo ""
echo "=== every platform runs the checks runtime at the ci boundary ==="
for f in "$GITHUB_BASE" "$GITHUB_RELEASE" "$GITLAB_BASE" "$GITLAB_MISE" "$JENKINS"; do
  if grep -qF 'bash .cpf/runtime/verify.sh --boundary ci' <<<"$(code "$f")"; then
    pass "${f#"$SCAFFOLD"/} calls verify.sh --boundary ci"
  else
    fail "${f#"$SCAFFOLD"/} does not call verify.sh --boundary ci"
  fi
done

echo ""
echo "=== every platform checks commits through the shared rules ==="
for f in "$GITHUB_BASE" "$GITHUB_COMMITS" "$GITLAB_BASE" "$GITLAB_MISE" "$JENKINS"; do
  if grep -qF '.cpf/runtime/commit-check.sh --range' <<<"$(code "$f")"; then
    pass "${f#"$SCAFFOLD"/} calls commit-check.sh --range"
  else
    fail "${f#"$SCAFFOLD"/} does not call commit-check.sh --range"
  fi
done

echo ""
echo "=== no template invokes a linter or re-implements a rule directly ==="
DIRECT='xargs (-0 )?shellcheck|npx (--yes )?prettier|npx markdownlint|markdownlint-cli2-action|conventional commit format|grep -qiE .*(seamless|I have)'
for f in "$GITHUB_BASE" "$GITHUB_RELEASE" "$GITHUB_COMMITS" "$GITLAB_BASE" "$GITLAB_MISE" "$JENKINS"; do
  hits="$(code "$f" | grep -nE "$DIRECT" || true)"
  if [[ -z "$hits" ]]; then
    pass "${f#"$SCAFFOLD"/} has no direct linter or rule invocation"
  else
    fail "${f#"$SCAFFOLD"/} invokes a check directly: $hits"
  fi
done

echo ""
echo "=== the host files wire in the base ==="
if grep -qF './.github/workflows/ci-base.yml' <<<"$(code "$GITHUB_HOST")"; then
  pass "GitHub host ci.yml calls ci-base.yml"
else
  fail "GitHub host ci.yml does not call ci-base.yml"
fi
if grep -qF 'gitlab-ci-base.yml' <<<"$(code "$GITLAB_HOST")"; then
  pass "GitLab host .gitlab-ci.yml includes the base"
else
  fail "GitLab host .gitlab-ci.yml does not include the base"
fi

echo ""
echo "=== the called base asks for no more than the host grants ==="
# A reusable workflow cannot exceed its caller's permissions; exceeding
# them makes every run a startup_failure.
BASE_PERMS="$(awk '/^permissions:/{f=1;next} f&&/^[^ ]/{f=0} f&&/:/{gsub(/ /,"");print}' "$GITHUB_BASE" | sort | tr '\n' ' ')"
HOST_PERMS="$(awk '/^permissions:/{f=1;next} f&&/^[^ ]/{f=0} f&&/:/{gsub(/ /,"");print}' "$GITHUB_HOST" | sort | tr '\n' ' ')"
if [[ -n "$HOST_PERMS" && "$BASE_PERMS" == "$HOST_PERMS" ]]; then
  pass "ci-base.yml permissions ($BASE_PERMS) match the host ci.yml grant"
else
  fail "ci-base.yml permissions [$BASE_PERMS] exceed or differ from host ci.yml [$HOST_PERMS]"
fi

echo ""
echo "=== plugin-only release steps are guarded for downstream projects ==="
for f in "$GITHUB_RELEASE" "$GITLAB_BASE" "$GITLAB_MISE" "$JENKINS"; do
  if grep -qE "! -f \.claude-plugin/plugin\.json|fileExists\('\.claude-plugin/plugin\.json'\)" "$f"; then
    pass "${f#"$SCAFFOLD"/} only uses the plugin manifest when it exists"
  else
    fail "${f#"$SCAFFOLD"/} reads the plugin manifest unconditionally"
  fi
done

echo ""
echo "=== GitLab bases pin their images; the mise base names none ==="
# Every image in the default base is pinned by tag and digest.
unpinned="$(code "$GITLAB_BASE" | grep -E '^[[:space:]]*image:' | grep -vE 'image: [^[:space:]:@]+:[0-9][^[:space:]@]*@sha256:[0-9a-f]{64}$' || true)"
if [[ -z "$unpinned" ]] && grep -qE '^[[:space:]]*image:' <<<"$(code "$GITLAB_BASE")"; then
  pass "gitlab-ci-base.yml pins every image by version tag and digest"
else
  fail "gitlab-ci-base.yml has an image without a version tag and digest: $unpinned"
fi
# NODE_VERSION stays as a variable for host jobs, but no image may be
# built from it (or from any variable): images are pinned literally.
if grep -qE 'image:.*\$|:latest' <<<"$(code "$GITLAB_BASE")"; then
  fail "gitlab-ci-base.yml builds an image from a variable or uses a :latest tag"
else
  pass "gitlab-ci-base.yml pins images literally (no variable, no :latest)"
fi
# GitLab raises "image is defined in top-level and `default:` entry" when the
# host file sets at the top level what an included file sets in default:.
for f in "$GITLAB_BASE" "$GITLAB_MISE"; do
  if grep -qE '^(default|image|services|cache|before_script|after_script|workflow):' <<<"$(code "$f")"; then
    fail "${f##*/} sets a pipeline-wide default that can clash with the host file"
  else
    pass "${f##*/} sets no pipeline-wide default"
  fi
done
hits="$(code "$GITLAB_MISE" | grep -nE '^[[:space:]]*image:|^default:|NODE_VERSION|apt-get|apk add|npm install[^|]*(prettier|markdownlint)|unpinned fallback' || true)"
if [[ -z "$hits" ]]; then
  pass "gitlab-ci-base.mise.yml names no image and no tool outside mise and the lockfiles"
else
  fail "gitlab-ci-base.mise.yml: $hits"
fi
for want in 'mise trust . && mise install' "eval \"\$(mise env -s bash)\"" \
  "npm ci --ignore-scripts --prefix \"\$dir\"" 'uv sync --frozen' \
  'bash .cpf/runtime/pins.sh check' 'bash .cpf/runtime/report.sh junit'; do
  if grep -qF -- "$want" <<<"$(code "$GITLAB_MISE")"; then
    pass "gitlab-ci-base.mise.yml runs: $want"
  else
    fail "gitlab-ci-base.mise.yml does not run: $want"
  fi
done
# A host file's default: is written for its own jobs. GitLab takes a
# default only for a keyword the job does not have, so each cpf job names
# before_script, after_script and interruptible, and in the default base
# its image; [] is GitLab's way to have none.
# awk reads to the end: with exit, code would die of SIGPIPE.
job_keys() { code "$1" | awk -v j="$2:" '$0 == j {on=1; next} /^[a-z.]/ {on=0} on && /^  [a-z_]+:/ {sub(/:.*/, ""); sub(/^ +/, ""); print}'; }
for f in "$GITLAB_BASE" "$GITLAB_MISE"; do
  for job in checks commit-standards summary release; do
    keys="$(job_keys "$f" "$job")"
    missing=""
    for k in before_script after_script interruptible image; do
      [[ "$k" == image && "$f" == "$GITLAB_MISE" ]] && continue
      grep -qx "$k" <<<"$keys" || missing+=" $k"
    done
    if [[ -n "$keys" && -z "$missing" ]]; then
      pass "${f##*/}: $job inherits no script or image from the host's default:"
    else
      fail "${f##*/}: $job inherits from the host's default::$missing"
    fi
  done
done
if [[ "$(code "$GITLAB_BASE" | grep -c 'image: node:')" -eq 2 \
    && "$(code "$GITLAB_BASE" | grep -o 'image: node:.*' | sort -u | wc -l)" -eq 1 ]]; then
  pass "gitlab-ci-base.yml uses one node image (checks, summary)"
else
  fail "gitlab-ci-base.yml: node images differ"
fi
# Same jobs in both bases.
jobs_of() { code "$1" | grep -E '^[a-z][a-z-]*:' | grep -vE '^(stages|variables|default|include):' | sort; }
if [[ "$(jobs_of "$GITLAB_BASE")" == "$(jobs_of "$GITLAB_MISE")" ]]; then
  pass "both GitLab bases define the same jobs ($(jobs_of "$GITLAB_BASE" | tr -d ':' | tr '\n' ' '))"
else
  fail "GitLab bases define different jobs: [$(jobs_of "$GITLAB_BASE" | tr '\n' ' ')] vs [$(jobs_of "$GITLAB_MISE" | tr '\n' ' ')]"
fi
# Same rules per job (lines from `rules:` to the end of the job).
for job in checks commit-standards summary release; do
  r1="$(awk -v j="$job:" '$0 == j {on=1; next} on && /^[a-z.]/ {exit} on && /^  rules:/ {r=1} on && r {print}' "$GITLAB_BASE")"
  r2="$(awk -v j="$job:" '$0 == j {on=1; next} on && /^[a-z.]/ {exit} on && /^  rules:/ {r=1} on && r {print}' "$GITLAB_MISE")"
  if [[ -n "$r1" && "$r1" == "$r2" ]]; then
    pass "$job has the same rules in both GitLab bases"
  else
    fail "$job rules differ between the GitLab bases"
  fi
done

echo ""
echo "$PASSED of $TOTAL tests passed"
[[ "$FAILED" -eq 0 ]] && exit 0 || exit 1
