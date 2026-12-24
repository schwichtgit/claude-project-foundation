#!/bin/bash
# shellcheck shell=bash
# Sourced by every scripts/test-*.sh: isolate the suites from the
# developer's environment so they give the same result locally and in CI.
#
# - No user-wide or system git config: a global commit.gpgsign with an
#   SSH key that needs a passphrase, core.hooksPath, or excludesFile would
#   otherwise change what the fixtures' git commands do. A fixed identity
#   replaces user.name and user.email.
# - No marker of a CI system: the runtime words some messages for it. A test
#   of that sets the marker itself. CI stays: it makes skips fail.
# - Real binaries ahead of version-manager shims: a mise or asdf shim
#   resolves its version from the current directory's config, which the
#   temp-dir fixtures do not have ("No version is set for shim").

unset GITHUB_ACTIONS GITLAB_CI JENKINS_URL
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME="cpf test" GIT_AUTHOR_EMAIL="cpf-test@example.invalid"
export GIT_COMMITTER_NAME="cpf test" GIT_COMMITTER_EMAIL="cpf-test@example.invalid"

# First PATH entry for <tool> that is not a shim (a */shims/* path, or a
# symlink to mise/rtx/asdf).
_cpf_test_real_bin() {
    local tool="$1" p target
    while IFS= read -r p; do
        case "$p" in */shims/*) continue ;; esac
        if [[ -L "$p" ]]; then
            target="$(basename "$(readlink "$p")")"
            case "$target" in mise | rtx | asdf) continue ;; esac
        fi
        printf '%s\n' "$p"
        return 0
    done < <(type -ap "$tool" 2>/dev/null)
    return 1
}

# jq is the one tool every suite needs outside a project directory.
if _cpf_p="$(_cpf_test_real_bin jq)"; then
    PATH="$(dirname "$_cpf_p"):$PATH"
fi
unset _cpf_p
export PATH

# A suite that cannot run here: SKIP on a developer machine, a failure in
# CI, where a skip would read as a pass.
cpf_test_skip() {
    if [[ -n "${CI:-}" ]]; then
        echo "FAIL: cannot run in CI: $1"
        exit 1
    fi
    echo "SKIP: $1"
    exit 0
}

# Path of the shellcheck this repo pins (downloaded once, checksum
# verified). For fixtures that take shellcheck from PATH: link it into a
# directory put first on PATH, so the result does not depend on whether
# the machine has a shellcheck, or which.
cpf_test_pinned_shellcheck() {
    local root
    root="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
    CPF_PROJECT_ROOT="$root" bash "$root/.claude-plugin/scaffold/common/.cpf/runtime/lib/cpf-shellcheck.sh" --print-path
}
