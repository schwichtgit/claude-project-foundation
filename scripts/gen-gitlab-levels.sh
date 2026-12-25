#!/bin/bash
# Generate the GitLab CI bases of the current feature level from those of
# the safe level.
#
#   scaffold/gitlab/ci/gitlab/          safe: GitLab 14.0 or later. Edit
#                                       these. A project gets them unless
#                                       its GitLab is known to be newer.
#   scaffold/gitlab-current/ci/gitlab/  current: GitLab 16.10 or later.
#                                       Generated, never edited.
#
# Both are projected to the same path in a project. What only the current
# level has is a comment in the safe file, "# cpf:current <yaml>", which
# loses its marker here. The other two changes are the "Feature level"
# header line and the level the summary job's note compares with.
#
#   scripts/gen-gitlab-levels.sh           # write the files
#   scripts/gen-gitlab-levels.sh --check   # exit 1 if they are out of date
set -euo pipefail

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SAFE="$REPO_ROOT/.claude-plugin/scaffold/gitlab/ci/gitlab"
CURRENT="$REPO_ROOT/.claude-plugin/scaffold/gitlab-current/ci/gitlab"
rc=0
for f in gitlab-ci-base.yml gitlab-ci-base.mise.yml; do
    text="$(sed -e 's/^# Feature level: safe .*$/# Feature level: current (GitLab 16.10 or later)/' \
        -e 's/^\( *\)level=safe$/\1level=current/' \
        -e 's/^\( *\)# cpf:current /\1/' "$SAFE/$f")"
    if [[ "${1:-}" == --check ]]; then
        if [[ "$text" != "$(cat "$CURRENT/$f" 2>/dev/null)" ]]; then
            echo "gitlab-levels: scaffold/gitlab-current/ci/gitlab/$f is out of date; run scripts/gen-gitlab-levels.sh" >&2
            rc=1
        fi
    else
        mkdir -p "$CURRENT"
        printf '%s\n' "$text" >"$CURRENT/$f"
    fi
done
exit "$rc"
