#!/bin/bash
# shellcheck shell=bash
# Sourced by every scripts/test-*.sh: isolate the suites from the
# developer's environment so they give the same result locally and in CI.
#
# - No user-wide or system git config: a global commit.gpgsign with an
#   SSH key that needs a passphrase, core.hooksPath, or excludesFile would
#   otherwise change what the fixtures' git commands do. A fixed identity
#   replaces user.name and user.email.
# - Real binaries ahead of version-manager shims: a mise or asdf shim
#   resolves its version from the current directory's config, which the
#   temp-dir fixtures do not have ("No version is set for shim").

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
