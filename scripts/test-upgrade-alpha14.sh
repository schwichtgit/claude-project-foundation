#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# Upgrade scenarios from v0.1.0-alpha.14 to the working tree. Each host
# is projected from the alpha.14 scaffold with alpha.14's own helpers
# (projection, baseline seeding, config generation), committed on a
# feature branch, and upgraded through the deterministic steps of
# `/cpf:specforge upgrade` (SKILL.md steps 5, 9, 9a, 10b, 12-16, 18).
# The prompts are answered by the driver's arguments: overwrite-tier
# conflicts take the default (keep), review-tier diffs and the GitLab
# mise switch take the answer each scenario passes.
#
#   1  clean GitHub host
#   2  GitHub host with local patches (pre-commit, verify.sh) -> pending
#   3  GitLab hosts: default base; mise config with the switch declined
#      and accepted; GitLab 14.x and a current version, from one to the
#      other, with and without local edits
#   4  plugin-only project (no .cpf/) on the bundled runtime
#   5  git hooks reinstalled next to foreign post-checkout/post-merge
#   6  a second upgrade changes nothing (run on hosts 1, 2, 3, 5, 7)
#   7  hosts with an edited pre-commit, kept and merged: the commit of the
#      upgrade goes through the installed hook. One has a prettier style of
#      its own: accepted files do not come back as a change
#
# Requires the release tags (git fetch --tags) and, for the verify
# checks, node_modules (npm ci).

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CPF="$REPO_ROOT/.claude-plugin"
MF="$CPF/lib/cpf-managed-file.sh"
VARIANT="$CPF/lib/cpf-gitlab-variant.sh"
LEVEL="$CPF/lib/cpf-gitlab-level.sh"
BRANCHES="$CPF/lib/cpf-default-branch.sh"
TIERS="$CPF/upgrade-tiers.json"
BUNDLED_VERIFY="$CPF/scaffold/common/.cpf/runtime/verify.sh"
FROM_TAG="v0.1.0-alpha.14"
FROM_VERSION="0.1.0-alpha.14"
PLUGIN_VERSION="$(jq -r .version "$CPF/plugin.json")"

# The suite sets the project dir on every call; one inherited from the
# calling session would point the runtime at the wrong tree. Hook
# behaviour inside Claude Code (background syncs) is not under test.
unset CLAUDE_PROJECT_DIR CLAUDECODE CLAUDE_CODE_ENTRYPOINT CPF_POLICY_FILE
# The toolchain stamp gate stays on: the fixtures must pass it as a real
# project would (the ci boundary ignores the stamp; the plugin-only and
# hook scenarios have no pins).
unset CPF_TOOLCHAIN_CHECK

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

indent() { sed 's/^/    /'; }

if ! git -C "$REPO_ROOT" rev-parse -q --verify "refs/tags/$FROM_TAG" >/dev/null; then
    cpf_test_skip "tag $FROM_TAG not available (git fetch --tags)"
fi
HAVE_NODE=1
[[ -x "$REPO_ROOT/node_modules/.bin/prettier" ]] || HAVE_NODE=0
[[ "$HAVE_NODE" -eq 1 || -z "${CI:-}" ]] || cpf_test_skip "node_modules missing; run npm ci"
# The fixture hosts pin no shellcheck and take it from PATH: use this
# repo's pinned copy, not whatever the machine has (or lacks).
PINNED_SC="$(cpf_test_pinned_shellcheck)"

WORKDIR=""
trap '[[ -n "$WORKDIR" && -d "$WORKDIR" ]] && rm -rf "$WORKDIR"' EXIT
WORKDIR="$(mktemp -d 2>/dev/null || mktemp -d -t 'cpf-a14')"
WORKDIR="$(cd -P "$WORKDIR" && pwd -P)"
mkdir -p "$WORKDIR/hosts" "$WORKDIR/logs" "$WORKDIR/home" "$WORKDIR/marks"
mkdir -p "$WORKDIR/bin"
ln -s "$PINNED_SC" "$WORKDIR/bin/shellcheck"
export PATH="$WORKDIR/bin:$PATH"
# Anything the upgrade writes under $HOME lands here and is caught.
export HOME="$WORKDIR/home"

# alpha.14's plugin tree: scaffold, helpers, tiers.
A14="$WORKDIR/a14"
mkdir -p "$A14"
git -C "$REPO_ROOT" archive "$FROM_TAG" .claude-plugin | tar -x -C "$A14"
A14CPF="$A14/.claude-plugin"
A14TIERS="$A14CPF/upgrade-tiers.json"

# Checksums of a file list, one line per file, sorted by path.
sums() { # <dir> [find args...]
    local dir="$1"
    shift
    (cd "$dir" && find . "$@" -type f -exec cksum {} + | LC_ALL=C sort -k3)
}
host_sums() { sums "$1" -not -path './.git/*'; }

# Plugin files the suite must never write. Files another change owns are
# left out so concurrent edits there do not read as writes.
plugin_sums() {
    sums "$CPF" \( -path './lib/*' -o -path './scaffold/*' -o -name upgrade-tiers.json \) \
        -not -name install-hooks.sh -not -name 'post-*' -not -name 'cpf-toolchain*'
}
plugin_sums >"$WORKDIR/plugin.before"
sums "$A14" >"$WORKDIR/a14.before"

# Exit 0 when <rel> is listed in tier <tier> of <tiers file>: an exact
# entry, a prefix entry ending in "/", or a glob entry with "*".
in_tier() { # <tiers> <tier> <rel>
    local entry
    while IFS= read -r entry; do
        case "$entry" in
            */) [[ "$2" != "$3" && "$3" == "$entry"* ]] && return 0 ;;
            # Glob entries are "<dir>/*" (prefix match).
            *"*") [[ "$3" == "${entry%\*}"* ]] && return 0 ;;
            *) [[ "$3" == "$entry" ]] && return 0 ;;
        esac
    done < <(jq -r --arg t "$2" '.tiers[$t][]' "$1")
    return 1
}
in_any_tier() { # <tiers> <rel>
    local t
    for t in overwrite review customizable skip plugin-cache; do
        in_tier "$1" "$t" "$2" && return 0
    done
    return 1
}

# Scaffold source of <rel> for <platform> in plugin tree <cpf>. The GitLab
# CI bases come from the directory of the feature level (GL_LEVEL, set by
# run_upgrade; each scenario has its own).
GL_LEVEL=safe
src_of() { # <cpf> <platform> <rel>
    local d dirs="common $2"
    [[ "$2" == gitlab && "$GL_LEVEL" == current ]] && dirs="gitlab-current $dirs"
    for d in $dirs; do
        if [[ -f "$1/scaffold/$d/$3" ]]; then
            printf '%s\n' "$1/scaffold/$d/$3"
            return 0
        fi
    done
    return 1
}

# --- alpha.14 init ------------------------------------------------------------
# What alpha.14's init produced (its SKILL.md steps 5-12): common and
# platform scaffold minus plugin-cache paths, baselines seeded with
# alpha.14's managed-file helper, configs from alpha.14's generator, a
# CLAUDE.md, the version files (no hooks installed: scenario 5 does
# that). alpha.14 init does not write
# .specforge-migrations-applied. Committed on main, then a feature branch.
make_host() { # <name> <platform> [mise]
    local host="$WORKDIR/hosts/$1" platform="$2" d rel path src
    mkdir -p "$host"
    git -C "$host" init -q -b main
    if [[ "${3:-}" == mise ]]; then
        printf '[tools]\njq = "1.7.1"\n' >"$host/mise.toml"
    fi
    for d in common "$platform"; do
        while IFS= read -r rel; do
            rel="${rel#./}"
            in_tier "$A14TIERS" plugin-cache "$rel" && continue
            mkdir -p "$host/$(dirname "$rel")"
            cp -p "$A14CPF/scaffold/$d/$rel" "$host/$rel"
        done < <(cd "$A14CPF/scaffold/$d" && find . -type f)
    done
    mkdir -p "$host/.specify/proposals"
    find "$host" -name '*.sh' -not -path '*/.git/*' -exec chmod +x {} +
    while IFS= read -r path; do
        [[ -f "$host/$path" ]] || continue
        src="$(src_of "$A14CPF" "$platform" "$path")" || continue
        bash "$A14CPF/lib/cpf-managed-file.sh" apply "$host" "$path" "$src" >/dev/null
    done < <(jq -r '.tiers.overwrite[]' "$A14TIERS")
    # Init step 8, default answer: no Taskfile, so verify-quality's
    # orchestrator becomes "none" (the bundled default is "task"). The jq
    # rewrite is not prettier-clean; the file is formatted as a project
    # would commit it.
    jq '.hooks["verify-quality"].orchestrator = "none"' "$host/.cpf/policy.json" \
        >"$host/.cpf/policy.json.tmp"
    mv "$host/.cpf/policy.json.tmp" "$host/.cpf/policy.json"
    if [[ "$HAVE_NODE" -eq 1 ]]; then
        "$REPO_ROOT/node_modules/.bin/prettier" --config "$host/.prettierrc.json" \
            --write "$host/.cpf/policy.json" >/dev/null
    fi
    bash "$A14CPF/lib/cpf-generate-configs.sh" --project-dir "$host" >/dev/null 2>&1 \
        || fail "$1: alpha.14 generator failed"
    printf '# CLAUDE.md\n\nProject guidance.\n' >"$host/CLAUDE.md"
    printf '%s\n' "$FROM_VERSION" >"$host/.specforge-version"
    printf '%s\n' "$platform" >"$host/.specforge-ci-platform"
    (
        cd "$host" || exit 1
        git add -A
        git commit -q --no-verify -m "chore: scaffold with cpf alpha.14"
        git checkout -q -b feat/cpf-upgrade
    )
    # node_modules for the verify checks: ignored outside the fixture's
    # own files, so the tree stays as init left it.
    printf 'node_modules\n' >>"$host/.git/info/exclude"
}

link_node() { ln -s "$REPO_ROOT/node_modules" "$1/node_modules"; }

# --- the upgrade -------------------------------------------------------------
# run_upgrade <host> <platform> <log> <review: accept|decline> <mise switch: yes|no>
# SKILL.md steps 1-4 (self-detection, version checks) and 19-21 (summary,
# reports) are conversation only; step 17 (install-hooks) runs in
# scenario 5. The rest, in order. Two more answers come from variables:
#   GL_ANSWER  the GitLab version the user names; empty: no answer
#   MR_ANSWER  on_missing_runner: fail or warn; empty: no answer
#   OV_ANSWER  a locally edited overwrite-tier file: keep or merge
GL_ANSWER=""
MR_ANSWER=warn
OV_ANSWER=keep
run_upgrade() {
    local host="$1" platform="$2" log="$3" review="$4" switch="$5"
    local ver suffix path new legacy state skip_base="" active="" rel d rc accepted=()
    : >"$log"
    # Step 5: migration guides not yet recorded as applied.
    while IFS= read -r ver; do
        grep -qxF "$ver" "$host/.specforge-migrations-applied" 2>/dev/null && continue
        # cpf-migrate-<suffix>.sh: 0.1.0-alpha.12 -> alpha12.
        suffix="${ver#0.1.0-}"
        CLAUDE_PROJECT_DIR="$host" bash "$CPF/lib/cpf-migrate-${suffix//./}.sh" \
            --project-dir "$host" --tiers-file "$TIERS" >>"$log" 2>&1 \
            || echo "migration $ver rc=$?" >>"$log"
    done < <(jq -r '.migrations | keys[]' "$TIERS")
    # Step 9a: a GitLab host gets one CI base, the active one.
    if [[ "$platform" == gitlab ]]; then
        active="$(bash "$VARIANT" active "$host")"
        skip_base="$(bash "$VARIANT" other "$active")"
        echo "gitlab active $active" >>"$log"
        rc=0
        GL_LEVEL="$(bash "$LEVEL" detect "$host" 2>>"$log")" || rc=$?
        echo "gitlab level $GL_LEVEL exit $rc" >>"$log"
        if [[ "$rc" -eq 4 && -n "$GL_ANSWER" ]]; then
            GL_LEVEL="$(bash "$LEVEL" record "$host" "$GL_ANSWER" 2>>"$log")"
            echo "gitlab level $GL_LEVEL answered" >>"$log"
        fi
    fi
    # Step 9: overwrite tier; conflicts take the default answer, keep, unless
    # the scenario merges.
    while IFS= read -r path; do
        [[ "$path" == "$skip_base" ]] && continue
        new="$(src_of "$CPF" "$platform" "$path")" || continue
        legacy="$(jq -r --arg p "$path" '.relocations[$p] // empty' "$TIERS")"
        [[ -n "$legacy" ]] && bash "$MF" adopt "$host" "$path" "$legacy" >>"$log"
        state="$(bash "$MF" status "$host" "$path" "$new")"
        echo "status $path $state" >>"$log"
        case "$state" in
            missing | current | clean | merged | unchanged) bash "$MF" apply "$host" "$path" "$new" >>"$log" ;;
            kept) ;;
            modified | unknown | symlink | blocked) bash "$MF" "$OV_ANSWER" "$host" "$path" "$new" >>"$log" ;;
        esac
    done < <(jq -r '.tiers.overwrite[]' "$TIERS")
    # Step 9a: the switch to the mise base is offered, never applied
    # silently.
    if [[ "$active" == default && "$(bash "$VARIANT" detect "$host")" == mise ]]; then
        echo "gitlab switch offered" >>"$log"
        bash "$VARIANT" host-ci "$host/.gitlab-ci.yml" >"$log.host-ci" 2>"$log.host-ci.err"
        diff -u "$host/.gitlab-ci.yml" "$log.host-ci" >"$log.switch.diff"
        if [[ "$switch" == yes ]]; then
            bash "$MF" apply "$host" ci/gitlab/gitlab-ci-base.mise.yml \
                "$(src_of "$CPF" gitlab ci/gitlab/gitlab-ci-base.mise.yml)" >>"$log"
            cp "$log.host-ci" "$host/.gitlab-ci.yml.cpf-tmp"
            mv "$host/.gitlab-ci.yml.cpf-tmp" "$host/.gitlab-ci.yml"
            echo "gitlab switched" >>"$log"
        fi
    fi
    # Step 10: the default branch; the hosts are on main.
    local branch=main
    [[ "$platform" != github ]] || bash "$BRANCHES" check "$host" "$branch" >>"$log"
    # Step 10b: review tier (the Jenkinsfile flow is Jenkins only).
    while IFS= read -r path; do
        [[ "$path" == Jenkinsfile && "$platform" != jenkins ]] && continue
        new="$(src_of "$CPF" "$platform" "$path")" || continue
        bash "$BRANCHES" diff "$host" "$branch" "$path" "$new" >/dev/null && continue
        echo "review $path differs" >>"$log"
        if [[ "$review" == accept ]]; then
            bash "$BRANCHES" write "$host" "$branch" "$path" "$new" >>"$log"
            accepted+=("$path")
        else
            bash "$BRANCHES" decline "$host" "$branch" "$path" "$new" >>"$log"
        fi
    done < <(jq -r '.tiers.review[]' "$TIERS")
    # Step 12: customizable tier, added only when missing.
    [[ -f "$host/.cpf/policy.json" ]] \
        || bash "$CPF/lib/cpf-policy-infer.sh" "$host" "$host/.cpf/policy.json" --upgrade >>"$log" 2>&1
    if [[ "$(bash "$CPF/lib/cpf-prettier-config.sh" find "$host")" == none ]]; then
        cp "$CPF/scaffold/common/.prettierrc.json" "$host/.prettierrc.json"
    fi
    rc=0
    CPF_MISSING_RUNNER_ANSWER="$MR_ANSWER" bash "$CPF/lib/cpf-missing-runner.sh" "$host" \
        >>"$log" 2>&1 </dev/null || rc=$?
    echo "missing-runner exit $rc" >>"$log"
    # Step 13: configs from the policy, then the coverage report.
    bash "$CPF/lib/cpf-generate-configs.sh" --project-dir "$host" >>"$log" 2>&1 \
        || echo "generator rc=$?" >>"$log"
    bash "$CPF/lib/cpf-coverage-report.sh" "$host" >>"$log" 2>&1 \
        || echo "coverage-report rc=$?" >>"$log"
    # Step 14: scaffold files in no tier, handled like the overwrite tier.
    for d in common "$platform"; do
        while IFS= read -r rel; do
            rel="${rel#./}"
            in_any_tier "$TIERS" "$rel" && continue
            [[ "$rel" == "$skip_base" ]] && continue
            state="$(bash "$MF" status "$host" "$rel" "$CPF/scaffold/$d/$rel")"
            echo "new $rel $state" >>"$log"
            case "$state" in
                missing | current | clean) bash "$MF" apply "$host" "$rel" "$CPF/scaffold/$d/$rel" >>"$log" ;;
            esac
        done < <(cd "$CPF/scaffold/$d" && find . -type f)
    done
    # Step 15: deprecated files are reported, never deleted.
    while IFS= read -r path; do
        [[ "$path" == */ || "$path" == *"*"* ]] && continue
        src_of "$CPF" common "$path" >/dev/null && continue
        src_of "$CPF" github "$path" >/dev/null && continue
        src_of "$CPF" gitlab "$path" >/dev/null && continue
        src_of "$CPF" jenkins "$path" >/dev/null && continue
        echo "deprecated $path" >>"$log"
    done < <(jq -r '.tiers.overwrite[], .tiers.review[]' "$TIERS")
    # Step 16: the project's own prettier style, .sh files executable.
    if [[ "${#accepted[@]}" -gt 0 && "$(bash "$CPF/lib/cpf-prettier-config.sh" find "$host")" != none ]]; then
        bash "$CPF/lib/cpf-prettier-config.sh" format "$host" "${accepted[@]}" >>"$log"
    fi
    find "$host" -name '*.sh' -not -path '*/.git/*' -not -path '*/node_modules/*' \
        -exec chmod +x {} +
    # Step 18: version tracking. Step 19: what still waits for a merge.
    bash "$MF" kept "$host" "$CPF/scaffold" >>"$log"
    printf '%s\n' "$PLUGIN_VERSION" >"$host/.specforge-version"
}

# --- shared assertions -------------------------------------------------------
# Every overwrite-tier file the host should have equals the working-tree
# scaffold (content and executable bit), except the paths given.
assert_overwrite_current() { # <label> <host> <platform> <skip_base> [kept paths...]
    local label="$1" host="$2" platform="$3" skip_base="$4" path new bad=""
    shift 4
    while IFS= read -r path; do
        [[ "$path" == "$skip_base" ]] && continue
        new="$(src_of "$CPF" "$platform" "$path")" || continue
        case " $* " in *" $path "*) continue ;; esac
        if ! cmp -s "$host/$path" "$new"; then
            bad+=" $path"
        elif [[ -x "$new" && ! -x "$host/$path" ]]; then
            bad+=" $path(mode)"
        elif ! cmp -s "$host/.cpf/upstream-cache/$path" "$new"; then
            bad+=" $path(baseline)"
        fi
    done < <(jq -r '.tiers.overwrite[]' "$TIERS")
    if [[ -z "$bad" ]]; then
        pass "$label: overwrite-tier files equal the working-tree scaffold, baselines current"
    else
        fail "$label: overwrite-tier files differ from the scaffold:$bad"
    fi
}

# What the upgrade changed in the work tree (git status) is limited to
# cpf-owned paths and the given extra paths; .cpf/pending/ is never
# listed, and is self-ignoring whenever it exists.
assert_writes() { # <label> <host> [extra allowed paths...]
    local label="$1" host="$2" line path bad=""
    shift 2
    while IFS= read -r line; do
        path="${line:3}"
        if jq -e --arg p "$path" '.tiers.overwrite | index($p) != null' "$TIERS" >/dev/null; then
            continue
        fi
        case "$path" in
            .cpf/upstream-cache/* | .cpf/kept-files.txt | .specforge-version | .specforge-migrations-applied) continue ;;
            .prettierignore | .markdownlint-cli2.yaml | .cpf/shellcheck-excludes.txt) continue ;;
        esac
        case " $* " in *" $path "*) continue ;; esac
        bad+=" $path"
    done < <(git -C "$host" status --porcelain --untracked-files=all)
    if [[ -z "$bad" ]]; then
        pass "$label: the upgrade wrote only cpf-owned and expected paths"
    else
        fail "$label: unexpected writes:$bad"
    fi
    if [[ -d "$host/.cpf/pending" ]]; then
        if [[ "$(cat "$host/.cpf/pending/.gitignore" 2>/dev/null)" == "*" ]] \
            && git -C "$host" check-ignore -q .cpf/pending/.gitignore \
            && git -C "$host" check-ignore -q .cpf/pending/.cpf/runtime/verify.sh; then
            pass "$label: .cpf/pending/ is git-ignored by its own .gitignore"
        else
            fail "$label: .cpf/pending/ is not self-ignoring"
        fi
    else
        pass "$label: no .cpf/pending/"
    fi
}

assert_no_conflicts() { # <label> <log>
    if grep -qE '^status .* (modified|unknown)$' "$2"; then
        fail "$1: unexpected local-change prompts"
        grep -E '^status .* (modified|unknown)$' "$2" | indent
    else
        pass "$1: no overwrite-tier file reported as locally changed"
    fi
}

# A second upgrade: no prompts beyond the expected ones, no changes.
assert_idempotent() { # <label> <host> <platform> <review> <switch> [expected unchanged paths...]
    local label="$1" host="$2" platform="$3" review="$4" switch="$5" log
    shift 5
    log="$WORKDIR/logs/$label.again.log"
    host_sums "$host" >"$WORKDIR/$label.sum1"
    run_upgrade "$host" "$platform" "$log" "$review" "$switch"
    host_sums "$host" >"$WORKDIR/$label.sum2"
    local states
    states="$(grep -E '^status ' "$log" | grep -vE ' (current|missing)$' || true)"
    # What a merge leaves: the new version and the project's own lines.
    [[ "$OV_ANSWER" != merge ]] || states="$(grep -v ' unchanged$' <<<"$states" || true)"
    local want="" p
    for p in "$@"; do want+="status $p kept"$'\n'; done
    if diff -q "$WORKDIR/$label.sum1" "$WORKDIR/$label.sum2" >/dev/null \
        && [[ "$states" == "${want%$'\n'}" ]] \
        && ! grep -qE '^(status .* missing|review .*)$' "$log"; then
        pass "$label: a second upgrade changes nothing and asks nothing"
    else
        fail "$label: second upgrade not idempotent"
        printf '%s\n' "$states" | indent
        grep '^review ' "$log" | indent
        diff "$WORKDIR/$label.sum1" "$WORKDIR/$label.sum2" | head -10 | indent
    fi
}

verify_ci() { # <host> <log>; prints the exit code
    local rc=0
    (cd "$1" && CLAUDE_PROJECT_DIR="$1" bash .cpf/runtime/verify.sh --boundary ci) >"$2" 2>&1 || rc=$?
    printf '%s\n' "$rc"
}

commit_all() { # <host> <message>
    (cd "$1" && git add -A && git commit -q --no-verify -m "$2")
}

NEW_FILES=(
    .cpf/.gitignore
    .cpf/runtime/pins.sh
    .cpf/runtime/report.sh
    .cpf/runtime/lib/cpf-mise.sh
    .cpf/runtime/lib/cpf-secrets.sh
    .cpf/runtime/lib/cpf-toolchain.sh
    .cpf/runtime/lib/cpf-toolchain-cli.sh
    .cpf/scripts/hooks/post-checkout
    .cpf/scripts/hooks/post-merge
    .cpf/scripts/hooks/post-rewrite
)

# =============================================================================
scenario_1() {
echo "=== 1. clean alpha.14 GitHub host ==="
make_host s1 github
H1="$WORKDIR/hosts/s1"
link_node "$H1"
L1="$WORKDIR/logs/s1.log"
MR_ANSWER=""
run_upgrade "$H1" github "$L1" accept no
sed 's/^/  /' "$L1" | grep -E '^  (status|review|new|deprecated|migration|generator|coverage)' \
    | grep -vE ' current$' || true

assert_no_conflicts s1 "$L1"
assert_overwrite_current s1 "$H1" github ""
missing=""
for f in "${NEW_FILES[@]}"; do
    grep -qxF "status $f missing" "$L1" && [[ -f "$H1/$f" ]] || missing+=" $f"
done
if [[ -z "$missing" ]]; then
    pass "s1: new runtime files and post-* hooks installed"
else
    fail "s1: new files not installed:$missing"
fi
if [[ -x "$H1/.cpf/scripts/hooks/post-checkout" && -x "$H1/.cpf/runtime/pins.sh" ]]; then
    pass "s1: new hooks and scripts are executable"
else
    fail "s1: new hooks or scripts not executable"
fi
if [[ "$(cat "$H1/.cpf/runtime/VERSION")" == "$PLUGIN_VERSION" \
    && "$(cat "$H1/.specforge-version")" == "$PLUGIN_VERSION" ]]; then
    pass "s1: .cpf/runtime/VERSION and .specforge-version are $PLUGIN_VERSION"
else
    fail "s1: VERSION $(cat "$H1/.cpf/runtime/VERSION"), plugin $PLUGIN_VERSION"
fi
# Project-owned files are left as alpha.14 init wrote them.
if git -C "$H1" diff --quiet HEAD -- .github/workflows/ci.yml .cpf/policy.json CLAUDE.md \
    .prettierignore .markdownlint-cli2.yaml .cpf/shellcheck-excludes.txt; then
    pass "s1: ci.yml, policy.json, CLAUDE.md and the generated configs unchanged"
else
    fail "s1: project-owned files changed"
    git -C "$H1" diff --stat HEAD | indent
fi
if grep -qxF 'missing-runner exit 4' "$L1" && grep -qF 'left at "warn" (no answer)' "$L1" \
    && [[ "$(jq -r '.hooks["verify-quality"].on_missing_runner' "$H1/.cpf/policy.json")" == warn ]] \
    && ! grep -q on_missing_runner "$H1/.specforge-migrations-applied"; then
    pass "s1: on_missing_runner stays \"warn\" without an answer, says so, and is asked again"
else
    fail "s1: unanswered on_missing_runner question"
    grep missing-runner "$L1" | indent
fi
# Accepted review-tier diffs: the host now equals the scaffold.
bad=""
while IFS= read -r path; do
    [[ "$path" == Jenkinsfile ]] && continue
    new="$(src_of "$CPF" github "$path")" || continue
    cmp -s "$H1/$path" "$new" || bad+=" $path"
done < <(jq -r '.tiers.review[]' "$TIERS")
if [[ -z "$bad" ]] && grep -qxF '0.1.0-alpha.12' "$H1/.specforge-migrations-applied"; then
    pass "s1: accepted review-tier files equal the scaffold; migration guide recorded"
else
    fail "s1: review files differ:$bad (or migration not recorded)"
fi
if ! grep -q '^deprecated ' "$L1" && ! grep -q 'rc=' "$L1"; then
    pass "s1: no deprecated tier entries; migration, generator, coverage report exit 0"
else
    fail "s1: deprecated entries or helper failures"
    grep -E '^deprecated |rc=' "$L1" | indent
fi
assert_writes s1 "$H1" .github/dependabot.yml ci/github/dependabot.yml \
    .github/PULL_REQUEST_TEMPLATE.md ci/github/PULL_REQUEST_TEMPLATE.md \
    .github/CODEOWNERS ci/github/CODEOWNERS.template .prettierrc.json \
    .github/workflows/release.yml .github/workflows/codeql.yml \
    ci/github/repo-settings.md ci/github/workflows/commit-standards.yml \
    .github/ISSUE_TEMPLATE/bug_report.yml .github/ISSUE_TEMPLATE/config.yml \
    .github/ISSUE_TEMPLATE/feature_request.yml

commit_all "$H1" "chore: upgrade cpf"
if [[ "$HAVE_NODE" -eq 1 ]]; then
    rc="$(verify_ci "$H1" "$WORKDIR/logs/s1.ci.log")"
    if [[ "$rc" -eq 0 ]] && grep -q 'Quality Gate (ci)' "$WORKDIR/logs/s1.ci.log"; then
        pass "s1: verify.sh --boundary ci passes on the upgraded host"
    else
        fail "s1: verify.sh --boundary ci (rc=$rc)"
        tail -15 "$WORKDIR/logs/s1.ci.log" | indent
    fi
    # The Stop hook on the upgraded project: its own runtime, the agent
    # boundary, the toolchain stamp gate active.
    rc=0
    out="$(cd "$H1" && printf '{"stop_hook_active":false}' \
        | CLAUDE_PROJECT_DIR="$H1" bash "$CPF/hooks/verify-quality.sh" 2>&1)" || rc=$?
    # The run record shows the stamp gate ran and passed.
    stamp="$(jq -r '.gates[] | select(.id == "toolchain-stamp") | .verdict' \
        "$H1/.git/cpf-verify-report.json" 2>/dev/null)"
    if [[ "$rc" -eq 0 ]] && grep -q 'Quality Gate (agent)' <<<"$out" \
        && ! grep -q 'project checks runtime is' <<<"$out" && [[ "$stamp" == pass ]]; then
        pass "s1: plugin Stop hook runs the upgraded project runtime and passes (toolchain stamp gate ran: pass)"
    else
        fail "s1: Stop hook on the upgraded host (rc=$rc, toolchain-stamp gate: ${stamp:-absent})"
        printf '%s\n' "$out" | tail -60 | indent
    fi
else
    echo "SKIP: s1 verify (node_modules missing; run npm ci)"
fi
assert_idempotent s1 "$H1" github accept no

}

# =============================================================================
scenario_2() {
echo ""
echo "=== 2. alpha.14 GitHub host with local patches ==="
make_host s2 github
H2="$WORKDIR/hosts/s2"
link_node "$H2"
# A here-string fix for the secret scan, as downstream projects made for
# SC2337 before alpha.15.
pc="$(<"$H2/.cpf/scripts/hooks/pre-commit")"
old="if echo \"\$content\" | grep -qE 'AKIA[0-9A-Z]{16}'; then"
newl="if grep -qE 'AKIA[0-9A-Z]{16}' <<<\"\$content\"; then  # local fix (SC2337)"
if [[ "$pc" == *"$old"* ]]; then
    printf '%s\n' "${pc/"$old"/"$newl"}" >"$H2/.cpf/scripts/hooks/pre-commit"
else
    fail "s2: alpha.14 pre-commit has no AKIA check to patch"
fi
# A mise re-exec guard in verify.sh (inert without mise.toml).
vf="$(<"$H2/.cpf/runtime/verify.sh")"
guard="$(
    cat <<'EOF'
set -euo pipefail

# local: re-run under mise so the pinned tools come first on PATH
if [[ -z "${CPF_MISE_REEXEC:-}" && -f "${CLAUDE_PROJECT_DIR:-.}/mise.toml" ]] \
    && command -v mise >/dev/null 2>&1; then
    export CPF_MISE_REEXEC=1
    exec mise exec -- bash "$0" "$@"
fi
EOF
)"
# Quoted replacement: bash 5.2+ expands an unquoted & to the match.
printf '%s\n' "${vf/set -euo pipefail/"$guard"}" >"$H2/.cpf/runtime/verify.sh"
cp "$H2/.cpf/scripts/hooks/pre-commit" "$WORKDIR/s2.pre-commit.local"
cp "$H2/.cpf/runtime/verify.sh" "$WORKDIR/s2.verify.local"
commit_all "$H2" "fix: local secret-scan and mise patches"

L2="$WORKDIR/logs/s2.log"
MR_ANSWER=fail
run_upgrade "$H2" github "$L2" decline no
KEPT=(.cpf/scripts/hooks/pre-commit .cpf/runtime/verify.sh)
if grep -qxF 'status .cpf/scripts/hooks/pre-commit modified' "$L2" \
    && grep -qxF 'status .cpf/runtime/verify.sh modified' "$L2" \
    && [[ "$(grep -cE '^status .* (modified|unknown)$' "$L2")" -eq 2 ]]; then
    pass "s2: exactly the two patched files reported as locally modified"
else
    fail "s2: local-change states"
    grep -E '^status .* (modified|unknown)$' "$L2" | indent
fi
if cmp -s "$H2/.cpf/scripts/hooks/pre-commit" "$WORKDIR/s2.pre-commit.local" \
    && cmp -s "$H2/.cpf/runtime/verify.sh" "$WORKDIR/s2.verify.local"; then
    pass "s2: patched files kept"
else
    fail "s2: patched files overwritten"
fi
if cmp -s "$H2/.cpf/pending/.cpf/scripts/hooks/pre-commit" "$CPF/scaffold/common/.cpf/scripts/hooks/pre-commit" \
    && cmp -s "$H2/.cpf/pending/.cpf/runtime/verify.sh" "$CPF/scaffold/common/.cpf/runtime/verify.sh" \
    && [[ "$(cd "$H2/.cpf/pending" && find . -type f | LC_ALL=C sort | tr '\n' ' ')" \
        == "./.cpf/runtime/verify.sh ./.cpf/scripts/hooks/pre-commit ./.gitignore " ]]; then
    pass "s2: new versions in .cpf/pending/<path>, nothing else pending"
else
    fail "s2: .cpf/pending/ contents"
    (cd "$H2/.cpf/pending" && find . -type f) | indent
fi
assert_overwrite_current s2 "$H2" github "" "${KEPT[@]}"
if [[ "$(git -C "$H2" diff HEAD -- .cpf/policy.json | grep -E '^[-+] ' | tr -s ' ')" \
    == $'- "on_missing_runner": "warn",\n+ "on_missing_runner": "fail",' ]]; then
    pass "s2: answered fail: that one value of the policy changed"
else
    fail "s2: policy after the answer fail"
    git -C "$H2" diff HEAD -- .cpf/policy.json | indent
fi
assert_writes s2 "$H2" .cpf/policy.json
assert_idempotent s2 "$H2" github decline no "${KEPT[@]}"

if [[ "$HAVE_NODE" -eq 1 ]]; then
    # The state a project is in until it merges: its kept alpha.14
    # verify.sh runs against the new runtime libs.
    commit_all "$H2" "chore: upgrade cpf, local patches kept"
    rc="$(verify_ci "$H2" "$WORKDIR/logs/s2.ci-kept.log")"
    if [[ "$rc" -eq 0 ]]; then
        pass "s2: kept alpha.14 verify.sh runs with the new runtime libs (ci passes)"
    else
        fail "s2: kept alpha.14 verify.sh with the new libs (rc=$rc)"
        tail -15 "$WORKDIR/logs/s2.ci-kept.log" | indent
    fi
fi

# Taking the pending versions (SKILL.md step 9 "replace": accept).
for f in "${KEPT[@]}"; do
    bash "$MF" accept "$H2" "$f" "$CPF/scaffold/common/$f" >>"$L2"
done
if [[ -z "$(cd "$H2/.cpf/pending" && find . -type f -not -name .gitignore)" ]]; then
    pass "s2: accept removes the pending copies"
else
    fail "s2: pending copies left after accept"
fi
assert_overwrite_current s2-accepted "$H2" github ""
if [[ "$HAVE_NODE" -eq 1 ]]; then
    commit_all "$H2" "chore: take upstream pre-commit and verify.sh"
    rc="$(verify_ci "$H2" "$WORKDIR/logs/s2.ci.log")"
    if [[ "$rc" -eq 0 ]]; then
        pass "s2: verify.sh --boundary ci passes after accepting"
    else
        fail "s2: verify after accept (rc=$rc)"
        tail -15 "$WORKDIR/logs/s2.ci.log" | indent
    fi
fi

}

# =============================================================================
scenario_3() {
echo ""
echo "=== 3. alpha.14 GitLab hosts ==="
DEFAULT_BASE=ci/gitlab/gitlab-ci-base.yml
MISE_BASE=ci/gitlab/gitlab-ci-base.mise.yml
A14_GITLAB_CI="$A14CPF/scaffold/gitlab/.gitlab-ci.yml"

# 3a: no mise config.
make_host s3a gitlab
H3A="$WORKDIR/hosts/s3a"
L3A="$WORKDIR/logs/s3a.log"
run_upgrade "$H3A" gitlab "$L3A" accept no
assert_no_conflicts s3a "$L3A"
if grep -qxF 'gitlab active default' "$L3A" \
    && grep -qxF "status $DEFAULT_BASE clean" "$L3A" \
    && cmp -s "$H3A/$DEFAULT_BASE" "$CPF/scaffold/gitlab/$DEFAULT_BASE" \
    && [[ ! -e "$H3A/$MISE_BASE" && ! -e "$H3A/.cpf/upstream-cache/$MISE_BASE" ]] \
    && ! grep -q 'gitlab switch' "$L3A"; then
    pass "s3a: default base updated; no mise base projected or offered"
else
    fail "s3a: GitLab default base handling"
    grep -E 'gitlab|gitlab-ci-base' "$L3A" | indent
fi
if cmp -s "$H3A/.gitlab-ci.yml" "$A14_GITLAB_CI"; then
    pass "s3a: host .gitlab-ci.yml untouched (skip tier)"
else
    fail "s3a: host .gitlab-ci.yml changed"
fi
if grep -qxF 'gitlab level safe exit 4' "$L3A" && grep -q '^# Feature level: safe ' "$H3A/$DEFAULT_BASE" \
    && [[ ! -e "$H3A/.cpf/gitlab.json" ]]; then
    pass "s3a: GitLab version not known and no answer: safe level, nothing recorded"
else
    fail "s3a: feature level without an answer"
    grep 'gitlab level' "$L3A" | indent
fi
assert_overwrite_current s3a "$H3A" gitlab "$MISE_BASE"
assert_writes s3a "$H3A" .gitlab/merge_request_templates/Default.md .prettierrc.json
assert_idempotent s3a "$H3A" gitlab accept no

# 3b: mise config, switch declined.
make_host s3b-no gitlab mise
H3N="$WORKDIR/hosts/s3b-no"
L3N="$WORKDIR/logs/s3b-no.log"
v_detect="$(bash "$VARIANT" detect "$H3N")"
v_active="$(bash "$VARIANT" active "$H3N")"
if [[ "$v_detect" == mise && "$v_active" == default ]]; then
    pass "s3b: variant helper: detect=mise, active=default on an alpha.14 host with mise.toml"
else
    fail "s3b: variant helper detect=$v_detect active=$v_active"
fi
run_upgrade "$H3N" gitlab "$L3N" accept no
if grep -qxF 'gitlab switch offered' "$L3N" \
    && grep -qE '^\+.*gitlab-ci-base\.mise\.yml' "$L3N.switch.diff" \
    && grep -qE '^-.*gitlab-ci-base\.yml' "$L3N.switch.diff" \
    && grep -qE '^\+  image: jdxcode/mise:[^ ]*-debian@sha256:[0-9a-f]{64}$' "$L3N.switch.diff" \
    && [[ ! -s "$L3N.host-ci.err" ]]; then
    pass "s3b: switch offered with a diff: include -> mise base, pinned jdxcode/mise default image"
else
    fail "s3b: switch offer / diff"
    indent <"$L3N.switch.diff"
    indent <"$L3N.host-ci.err"
fi
if cmp -s "$H3N/.gitlab-ci.yml" "$A14_GITLAB_CI" \
    && [[ ! -e "$H3N/$MISE_BASE" ]] \
    && cmp -s "$H3N/$DEFAULT_BASE" "$CPF/scaffold/gitlab/$DEFAULT_BASE"; then
    pass "s3b: declined: .gitlab-ci.yml byte-identical, no mise base, default base updated"
else
    fail "s3b: declined switch changed the host"
fi
assert_writes s3b-no "$H3N" .gitlab/merge_request_templates/Default.md .prettierrc.json
assert_idempotent s3b-no "$H3N" gitlab accept no

# 3b: mise config, switch accepted.
make_host s3b-yes gitlab mise
H3Y="$WORKDIR/hosts/s3b-yes"
L3Y="$WORKDIR/logs/s3b-yes.log"
bash "$VARIANT" host-ci "$A14_GITLAB_CI" >"$WORKDIR/s3b.expected-ci" 2>/dev/null
run_upgrade "$H3Y" gitlab "$L3Y" accept yes
if grep -qxF 'gitlab switched' "$L3Y" \
    && cmp -s "$H3Y/$MISE_BASE" "$CPF/scaffold/gitlab/$MISE_BASE" \
    && cmp -s "$H3Y/.cpf/upstream-cache/$MISE_BASE" "$CPF/scaffold/gitlab/$MISE_BASE" \
    && cmp -s "$H3Y/.gitlab-ci.yml" "$WORKDIR/s3b.expected-ci" \
    && [[ -f "$H3Y/$DEFAULT_BASE" ]] \
    && [[ "$(bash "$VARIANT" active "$H3Y")" == mise ]]; then
    pass "s3b: accepted: mise base projected, .gitlab-ci.yml from host-ci, old base kept, active=mise"
else
    fail "s3b: accepted switch"
    grep -E 'gitlab' "$L3Y" | indent
fi
assert_writes s3b-yes "$H3Y" .gitlab-ci.yml .gitlab/merge_request_templates/Default.md .prettierrc.json
commit_all "$H3Y" "ci: switch to the mise GitLab base"
assert_idempotent s3b-yes "$H3Y" gitlab accept yes
if ! grep -q 'gitlab switch' "$WORKDIR/logs/s3b-yes.again.log"; then
    pass "s3b: a switched host is not offered the switch again"
else
    fail "s3b: switch offered again after switching"
fi

# 3c: GitLab 14.x, later upgraded; clean base, and one with local edits.
for kind in clean edited; do
    n="s3c-$kind"
    make_host "$n" gitlab
    H="$WORKDIR/hosts/$n"
    if [[ "$kind" == edited ]]; then
        printf '\n# ours\n' >>"$H/$DEFAULT_BASE"
        commit_all "$H" "ci: local edit"
    fi
    cp "$H/$DEFAULT_BASE" "$WORKDIR/$n.base"
    GL_ANSWER=14.10.5
    run_upgrade "$H" gitlab "$WORKDIR/logs/$n.log" decline no
    GL_ANSWER=""
    check_level() { # <label> <scaffold dir>
        local new="$CPF/scaffold/$2/$DEFAULT_BASE" ok=0
        if [[ "$kind" == clean ]]; then
            if cmp -s "$H/$DEFAULT_BASE" "$new" && [[ ! -e "$H/.cpf/pending" ]]; then ok=1; fi
        elif cmp -s "$H/$DEFAULT_BASE" "$WORKDIR/$n.base" && cmp -s "$H/.cpf/pending/$DEFAULT_BASE" "$new"; then
            ok=1
        fi
        if [[ "$ok" -eq 1 ]]; then pass "$n: $1"; else fail "$n: $1"; fi
    }
    if [[ "$kind" == clean ]]; then where="installed"; kept=(); else where="pending, local edits kept"; kept=("$DEFAULT_BASE"); fi
    check_level "alpha.14 to 14.10: the safe base is $where" gitlab
    if [[ "$(jq -r .version "$H/.cpf/gitlab.json")" == 14.10.5 ]]; then
        pass "$n: the version is recorded"
    else
        fail "$n: version not recorded"
    fi
    assert_overwrite_current "$n" "$H" gitlab "$MISE_BASE" ${kept[@]+"${kept[@]}"}
    assert_writes "$n" "$H" .cpf/gitlab.json
    assert_idempotent "$n" "$H" gitlab decline no ${kept[@]+"${kept[@]}"}
    if grep -qxF 'gitlab level safe exit 0' "$WORKDIR/logs/$n.again.log"; then
        pass "$n: the second upgrade does not ask for the version"
    else
        fail "$n: second upgrade: $(grep 'gitlab level' "$WORKDIR/logs/$n.again.log")"
    fi
    # The instance is upgraded and the user names the new version.
    bash "$LEVEL" record "$H" 17.5.2 >/dev/null 2>&1
    run_upgrade "$H" gitlab "$WORKDIR/logs/$n.17.log" decline no
    check_level "14.10 to 17.5: the current base is $where" gitlab-current
    assert_idempotent "$n" "$H" gitlab decline no ${kept[@]+"${kept[@]}"}
done

# 3d: a current GitLab and a mise config, switch accepted.
make_host s3d gitlab mise
H3D="$WORKDIR/hosts/s3d"
GL_ANSWER=17.5
run_upgrade "$H3D" gitlab "$WORKDIR/logs/s3d.log" decline yes
GL_ANSWER=""
if cmp -s "$H3D/$MISE_BASE" "$CPF/scaffold/gitlab-current/$MISE_BASE" \
    && cmp -s "$H3D/.gitlab-ci.yml" "$WORKDIR/s3b.expected-ci"; then
    pass "s3d: alpha.14 to 17.5 with mise: the current mise base, same .gitlab-ci.yml as at the safe level"
else
    fail "s3d: current level with mise"
    grep gitlab "$WORKDIR/logs/s3d.log" | indent
fi
assert_writes s3d "$H3D" .gitlab-ci.yml .cpf/gitlab.json
assert_idempotent s3d "$H3D" gitlab decline yes

}

# =============================================================================
scenario_4() {
echo ""
echo "=== 4. plugin-only project (no .cpf/) on the bundled runtime ==="
H4="$WORKDIR/hosts/s4"
mkdir -p "$H4/scripts" "$H4/docs"
printf '# Plugin-only project\n\nNo cpf scaffold.\n' >"$H4/README.md"
printf '#!/bin/bash\nset -euo pipefail\necho "ok"\n' >"$H4/scripts/ok.sh"
printf '# Notes\n\nText.\n' >"$H4/docs/notes.md"
(cd "$H4" && git init -q -b main && git add -A && git commit -q --no-verify -m "chore: init" \
    && git checkout -q -b feat/x)
run_bundled() { # <boundary> <log>; prints the exit code
    local b="$1" log="$2" rc=0
    (cd "$H4" && CLAUDE_PROJECT_DIR="$H4" bash "$BUNDLED_VERIFY" --boundary "$b") \
        >"$log" 2>&1 || rc=$?
    printf '%s\n' "$rc"
}
clean_run_ok() { # <log>
    ! grep -qE 'command not found|No such file|unbound variable|syntax error' "$1"
}
for b in agent ci; do
    rc="$(run_bundled "$b" "$WORKDIR/logs/s4.$b.log")"
    if [[ "$rc" -eq 0 ]] && clean_run_ok "$WORKDIR/logs/s4.$b.log" \
        && grep -q "Quality Gate ($b)" "$WORKDIR/logs/s4.$b.log"; then
        pass "s4: bundled runtime, $b boundary, clean project: passes without errors"
    else
        fail "s4: bundled runtime, $b boundary, clean project (rc=$rc)"
        tail -12 "$WORKDIR/logs/s4.$b.log" | indent
    fi
done
if grep -q 'falling back to legacy walk' "$WORKDIR/logs/s4.agent.log"; then
    pass "s4: no policy -> legacy mode"
else
    fail "s4: legacy mode not reported"
fi
rc=0
out="$(cd "$H4" && printf '{"stop_hook_active":false}' \
    | CLAUDE_PROJECT_DIR="$H4" bash "$CPF/hooks/verify-quality.sh" 2>&1)" || rc=$?
if [[ "$rc" -eq 0 ]] && grep -q 'has no .cpf/' <<<"$out" && ! grep -q 'Quality Gate' <<<"$out"; then
    pass "s4: the plugin's Stop hook checks nothing, and says so"
else
    fail "s4: Stop hook on a plugin-only project (rc=$rc)"
    printf '%s\n' "$out" | tail -8 | indent
fi
cat >"$H4/scripts/bad.sh" <<'EOF'
#!/bin/bash
for f in $(ls *.txt); do cat $f; done
EOF
(cd "$H4" && git add scripts/bad.sh)
for b in agent ci; do
    rc="$(run_bundled "$b" "$WORKDIR/logs/s4.bad.$b.log")"
    if [[ "$rc" -eq 2 ]] && grep -q 'scripts/bad.sh' "$WORKDIR/logs/s4.bad.$b.log" \
        && clean_run_ok "$WORKDIR/logs/s4.bad.$b.log"; then
        pass "s4: bundled runtime, $b boundary, bad shell file: fails (exit 2) naming it"
    else
        fail "s4: bundled runtime, $b boundary, bad file (rc=$rc)"
        tail -12 "$WORKDIR/logs/s4.bad.$b.log" | indent
    fi
done
if [[ -z "$(git -C "$H4" status --porcelain --untracked-files=all | grep -v ' scripts/bad.sh$' || true)" ]]; then
    pass "s4: the bundled runtime wrote nothing into the project"
else
    fail "s4: the runtime wrote into the project"
    git -C "$H4" status --porcelain --untracked-files=all | indent
fi

}

# =============================================================================
scenario_5() {
echo ""
echo "=== 5. hooks reinstalled next to foreign hooks ==="
# No package.json, lockfiles, or node_modules here: the toolchain
# triggers in the new post-* hooks have nothing to sync.
make_host s5 github
H5="$WORKDIR/hosts/s5"
MARK="$WORKDIR/marks/s5"
(cd "$H5" && bash .cpf/scripts/install-hooks.sh >/dev/null)
for h in post-checkout post-merge; do
    printf '#!/bin/sh\n# foreign hook (git-lfs stand-in)\necho "%s $*" >>"%s"\n' "$h" "$MARK" \
        >"$H5/.git/hooks/$h"
    chmod +x "$H5/.git/hooks/$h"
    cp "$H5/.git/hooks/$h" "$WORKDIR/s5.$h.foreign"
done
L5="$WORKDIR/logs/s5.log"
run_upgrade "$H5" github "$L5" accept no
assert_no_conflicts s5 "$L5"
assert_overwrite_current s5 "$H5" github ""
assert_writes s5 "$H5" .github/dependabot.yml ci/github/dependabot.yml .github/workflows/release.yml \
    .github/workflows/codeql.yml ci/github/repo-settings.md ci/github/workflows/commit-standards.yml
commit_all "$H5" "chore: upgrade cpf"
: >"$MARK"
rc=0
(cd "$H5" && bash .cpf/scripts/install-hooks.sh) >"$WORKDIR/logs/s5.install.log" 2>&1 || rc=$?
bad=""
for h in pre-commit commit-msg post-checkout post-merge post-rewrite; do
    cmp -s "$H5/.git/hooks/$h" "$H5/.cpf/scripts/hooks/$h" && [[ -x "$H5/.git/hooks/$h" ]] || bad+=" $h"
done
if [[ "$rc" -eq 0 && -z "$bad" ]]; then
    pass "s5: install-hooks installs the new cpf hooks"
else
    fail "s5: install-hooks (rc=$rc) hooks not current:$bad"
    indent <"$WORKDIR/logs/s5.install.log"
fi
if [[ -f "$H5/.git/cpf-runtime-trusted" ]] \
    && grep -qE '^[0-9a-f]{40} \.cpf/runtime/verify\.sh$' "$H5/.git/cpf-runtime-trusted" \
    && [[ "$(grep -c . "$H5/.git/cpf-runtime-trusted")" -eq "$(find "$H5/.cpf/runtime" -type f | grep -c .)" ]]; then
    pass "s5: install-hooks records the upgraded runtime as trusted (one line per file)"
else
    fail "s5: no trusted-runtime record after install-hooks"
fi
if cmp -s "$H5/.git/hooks/post-checkout.cpf-chained" "$WORKDIR/s5.post-checkout.foreign" \
    && cmp -s "$H5/.git/hooks/post-merge.cpf-chained" "$WORKDIR/s5.post-merge.foreign" \
    && [[ ! -e "$H5/.git/hooks/pre-commit.cpf-chained" && ! -e "$H5/.git/hooks/commit-msg.cpf-chained" ]]; then
    pass "s5: foreign hooks chained; alpha.14 cpf hooks replaced, not chained"
else
    fail "s5: chaining"
    find "$H5/.git/hooks" -type f -not -name '*.sample' | LC_ALL=C sort | indent
fi
rc=0
(
    cd "$H5" || exit 1
    git checkout -q -b side
    printf 'x\n' >side.txt
    git add side.txt
    git commit -q --no-verify -m "docs: side"
    git checkout -q feat/cpf-upgrade
    # The commit-msg hook checks merge commits too (pre-existing).
    git merge -q --no-ff -m "chore: merge side" side
) >"$WORKDIR/logs/s5.git.log" 2>&1 || rc=$?
if [[ "$rc" -eq 0 ]] && grep -q '^post-checkout ' "$MARK" && grep -q '^post-merge ' "$MARK"; then
    pass "s5: foreign post-checkout and post-merge still run on git checkout/merge"
else
    fail "s5: foreign hooks did not run (rc=$rc)"
    indent <"$MARK"
    indent <"$WORKDIR/logs/s5.git.log"
fi
if ! grep -qiE 'error|fail|differs from the trusted copy' "$WORKDIR/logs/s5.git.log" \
    && [[ -z "$(git -C "$H5" status --porcelain --untracked-files=all)" ]]; then
    pass "s5: cpf post-* hooks print no errors and write nothing into the tree"
else
    fail "s5: post-* hooks printed errors or wrote into the tree"
    git -C "$H5" status --porcelain --untracked-files=all | indent
    indent <"$WORKDIR/logs/s5.git.log"
fi
sums "$H5/.git/hooks" >"$WORKDIR/s5.hooks1"
rc=0
(cd "$H5" && bash .cpf/scripts/install-hooks.sh) >"$WORKDIR/logs/s5.install2.log" 2>&1 || rc=$?
sums "$H5/.git/hooks" >"$WORKDIR/s5.hooks2"
if [[ "$rc" -eq 0 ]] && diff -q "$WORKDIR/s5.hooks1" "$WORKDIR/s5.hooks2" >/dev/null \
    && [[ -z "$(find "$H5/.git/hooks" -name '*.cpf-chained.old')" ]]; then
    pass "s5: re-running install-hooks is idempotent"
else
    fail "s5: install-hooks not idempotent (rc=$rc)"
    diff "$WORKDIR/s5.hooks1" "$WORKDIR/s5.hooks2" | indent
fi
assert_idempotent s5 "$H5" github accept no

}

# =============================================================================
scenario_7() {
echo ""
echo "=== 7. an edited pre-commit, kept and merged; a prettier style of its own ==="
[[ "$HAVE_NODE" -eq 1 ]] || return 0
local answer host log rc hook=.cpf/scripts/hooks/pre-commit
for answer in keep merge; do
    make_host "s7-$answer" github
    host="$WORKDIR/hosts/s7-$answer"
    log="$WORKDIR/logs/s7-$answer.log"
    link_node "$host"
    # Before the last line, "exit 0": it runs, and cpf changes nothing there.
    { sed '$d' "$host/$hook"; printf 'echo "our own line"\nexit 0\n'; } >"$host/x"
    cat "$host/x" >"$host/$hook" && rm "$host/x"
    if [[ "$answer" == merge ]]; then
        # As init sets it up: the overwrite-tier YAML file is excluded, the
        # rest is in the project's style.
        jq '.tabWidth = 4 | del(.overrides)' "$host/.prettierrc.json" >"$host/x" && mv "$host/x" "$host/.prettierrc.json"
        jq '.hooks.prettier.exclude += [".github/workflows/ci-base.yml"]' "$host/.cpf/policy.json" >"$host/x" \
            && mv "$host/x" "$host/.cpf/policy.json"
        bash "$A14CPF/lib/cpf-generate-configs.sh" --project-dir "$host" >/dev/null 2>&1
        (cd "$host" && git ls-files -z -- ':!.cpf/upstream-cache' | xargs -0 node_modules/.bin/prettier --log-level error --ignore-unknown --write)
    fi
    commit_all "$host" "chore: our own changes"
    OV_ANSWER="$answer"
    run_upgrade "$host" github "$log" accept no
    if grep -qxF "status $hook modified" "$log" && grep -q 'our own line' "$host/$hook"; then
        pass "s7 $answer: the edit is found and still there"
    else
        fail "s7 $answer: the edited hook"
        grep -F "$hook" "$log" | indent
    fi
    rc=0
    (cd "$host" && CLAUDE_PROJECT_DIR="$host" bash .cpf/scripts/install-hooks.sh && git add -A \
        && git commit -m "chore: upgrade cpf") >"$log.commit" 2>&1 </dev/null || rc=$?
    if [[ "$rc" -eq 0 ]] && grep -q 'our own line' "$log.commit"; then
        pass "s7 $answer: the upgrade can be committed through the installed hook"
    else
        fail "s7 $answer: git commit (rc=$rc)"
        tail -15 "$log.commit" | indent
    fi
    rc="$(verify_ci "$host" "$log.ci")"
    if [[ "$rc" -eq 0 ]]; then
        pass "s7 $answer: verify.sh --boundary ci passes"
    else
        fail "s7 $answer: verify.sh --boundary ci (rc=$rc)"
        tail -15 "$log.ci" | indent
    fi
    if [[ "$answer" == keep ]]; then
        assert_idempotent "s7-$answer" "$host" github accept no "$hook"
    else
        assert_idempotent "s7-$answer" "$host" github accept no
    fi
done
}

# The scenarios use separate hosts and log names: run them in parallel,
# then print each one's output in order and count its results.
{ scenario_1; echo "END: scenario 1"; } >"$WORKDIR/logs/scenario-1.out" 2>&1 &
{ scenario_2; echo "END: scenario 2"; } >"$WORKDIR/logs/scenario-2.out" 2>&1 &
{ scenario_3; echo "END: scenario 3"; } >"$WORKDIR/logs/scenario-3.out" 2>&1 &
{ scenario_4; echo "END: scenario 4"; } >"$WORKDIR/logs/scenario-4.out" 2>&1 &
{ scenario_5; echo "END: scenario 5"; } >"$WORKDIR/logs/scenario-5.out" 2>&1 &
{ scenario_7; echo "END: scenario 7"; } >"$WORKDIR/logs/scenario-7.out" 2>&1 &
wait
for n in 1 2 3 4 5 7; do
    cat "$WORKDIR/logs/scenario-$n.out"
    c="$(grep -c '^PASS: ' "$WORKDIR/logs/scenario-$n.out")"
    PASSED=$((PASSED + c))
    TOTAL=$((TOTAL + c))
    c="$(grep -c '^FAIL: ' "$WORKDIR/logs/scenario-$n.out")"
    FAILED=$((FAILED + c))
    TOTAL=$((TOTAL + c))
    if ! grep -qx "END: scenario $n" "$WORKDIR/logs/scenario-$n.out"; then
        fail "scenario $n stopped before its end"
    fi
done

# =============================================================================
echo ""
echo "=== outside the hosts ==="
plugin_sums >"$WORKDIR/plugin.after"
sums "$A14" >"$WORKDIR/a14.after"
if diff -q "$WORKDIR/plugin.before" "$WORKDIR/plugin.after" >/dev/null \
    && diff -q "$WORKDIR/a14.before" "$WORKDIR/a14.after" >/dev/null; then
    pass "plugin tree (working tree and alpha.14 copy) not written"
else
    fail "plugin tree changed during the run"
    diff "$WORKDIR/plugin.before" "$WORKDIR/plugin.after" | indent
fi
# macOS python3 (/usr/bin) keeps its bytecode there.
rm -rf "$HOME/Library/Caches/com.apple.python"
if [[ -z "$(find "$HOME" -mindepth 1 -type f -print -quit)" ]]; then
    pass "nothing written under \$HOME"
else
    fail "files written under \$HOME"
    find "$HOME" -mindepth 1 | head -10 | indent
fi

echo ""
echo "$PASSED of $TOTAL tests passed"
if [[ "$FAILED" -eq 0 ]]; then
    exit 0
else
    exit 1
fi
