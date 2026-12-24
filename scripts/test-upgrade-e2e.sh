#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# End-to-end migration test: a GitHub project scaffolded by the real
# v0.1.0-alpha.10 release, carrying the kinds of local edits downstream
# projects make, is upgraded through the deterministic steps of
# `/cpf:specforge upgrade` (SKILL.md steps 5, 9, 12, 13):
#   migration guide -> overwrite tier (adopt, status, apply/keep)
#   -> customizable tier -> config generation
# and then upgraded again to prove the run is idempotent.
#
# The interactive keep/replace prompt is answered with its default, keep.
# Requires the release tags (git fetch --tags).

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CPF="$REPO_ROOT/.claude-plugin"
MF="$CPF/lib/cpf-managed-file.sh"
TIERS="$CPF/upgrade-tiers.json"
FROM_TAG="v0.1.0-alpha.10"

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

if ! git -C "$REPO_ROOT" rev-parse -q --verify "refs/tags/$FROM_TAG" >/dev/null; then
    cpf_test_skip "tag $FROM_TAG not available (git fetch --tags)"
fi

WORKDIR=""
trap '[[ -n "$WORKDIR" && -d "$WORKDIR" ]] && rm -rf "$WORKDIR"' EXIT
WORKDIR="$(mktemp -d 2>/dev/null || mktemp -d -t 'cpf-e2e')"
HOST="$WORKDIR/host"
mkdir -p "$HOST" "$WORKDIR/bin"
ln -s "$(cpf_test_pinned_shellcheck)" "$WORKDIR/bin/shellcheck"
export PATH="$WORKDIR/bin:$PATH"

# --- 1. Project the alpha.10 scaffold (common + github) -----------------
while IFS= read -r src; do
    rel="${src#.claude-plugin/scaffold/common/}"
    rel="${rel#.claude-plugin/scaffold/github/}"
    mkdir -p "$HOST/$(dirname "$rel")"
    git -C "$REPO_ROOT" show "$FROM_TAG:$src" >"$HOST/$rel"
done < <(git -C "$REPO_ROOT" ls-tree -r --name-only "$FROM_TAG" -- \
    .claude-plugin/scaffold/common .claude-plugin/scaffold/github)
chmod +x "$HOST"/scripts/hooks/* "$HOST"/scripts/*.sh 2>/dev/null
printf '0.1.0-alpha.10\n' >"$HOST/.specforge-version"
printf 'github\n' >"$HOST/.specforge-ci-platform"

# --- 2. Local edits a downstream project makes ------------------------------
printf '\n# local: every action pinned to a commit SHA\n' >>"$HOST/.github/workflows/ci-base.yml"
cp "$HOST/.github/workflows/ci-base.yml" "$WORKDIR/ci-base.local"
sed -i.bak 's/^        \.env|\.env\.\*) return 1 ;;/        .env.sample) ;;  # local fix\n        .env|.env.*) return 1 ;;/' \
    "$HOST/scripts/hooks/pre-commit"
rm -f "$HOST/scripts/hooks/pre-commit.bak"
cp "$HOST/scripts/hooks/pre-commit" "$WORKDIR/pre-commit.local"
printf 'build/\n*.min.js\n' >"$HOST/.prettierignore"
printf 'config:\n  MD013:\n    line_length: 120\nignores:\n  - "docs/generated/**"\n' \
    >"$HOST/.markdownlint-cli2.yaml"
cp "$HOST/.prettierignore" "$WORKDIR/prettierignore.local"
cp "$HOST/.markdownlint-cli2.yaml" "$WORKDIR/markdownlint.local"
mkdir -p "$HOST/.cpf" "$HOST/scripts"
printf '#!/bin/bash\necho "project lint ok"\n' >"$HOST/scripts/lint-changed.sh"
chmod +x "$HOST/scripts/lint-changed.sh"
cat >"$HOST/.cpf/policy.json" <<'JSON'
{
  "hooks": {
    "verify-quality": { "orchestrator": "custom", "custom_command": "scripts/lint-changed.sh", "severity": "error" },
    "shellcheck": { "include": ["**/*.sh"], "exclude": ["*/.venv/*"], "orchestrator": "none", "severity": "error" }
  }
}
JSON

# --- 3. The upgrade, as SKILL.md describes it -------------------------------
upgrade() {
    local log="$1"
    : >"$log"
    # Step 5: migration guide (policy present -> no prompt).
    CLAUDE_PROJECT_DIR="$HOST" bash "$CPF/lib/cpf-migrate-alpha12.sh" \
        --project-dir "$HOST" --tiers-file "$TIERS" >>"$log" 2>&1
    # Step 9: overwrite tier.
    local path legacy new state
    while IFS= read -r path; do
        new=""
        for d in common github; do
            [[ -f "$CPF/scaffold/$d/$path" ]] && new="$CPF/scaffold/$d/$path"
        done
        [[ -n "$new" ]] || continue
        legacy="$(jq -r --arg p "$path" '.relocations[$p] // empty' "$TIERS")"
        [[ -n "$legacy" ]] && bash "$MF" adopt "$HOST" "$path" "$legacy" >>"$log"
        state="$(bash "$MF" status "$HOST" "$path" "$new")"
        echo "status $path $state" >>"$log"
        case "$state" in
            missing | current | clean | merged | unchanged) bash "$MF" apply "$HOST" "$path" "$new" >>"$log" ;;
            modified | unknown | symlink | blocked) bash "$MF" keep "$HOST" "$path" "$new" >>"$log" ;;
        esac
    done < <(jq -r '.tiers.overwrite[]' "$TIERS")
    # Step 12: customizable tier (seed only when missing).
    [[ -f "$HOST/.cpf/policy.json" ]] || cp "$CPF/scaffold/common/.cpf/policy.json" "$HOST/.cpf/policy.json"
    # Step 13: config generation.
    CPF_POLICY_FILE="$HOST/.cpf/policy.json" bash "$CPF/lib/cpf-generate-configs.sh" \
        --project-dir "$HOST" >>"$log" 2>&1
}

upgrade "$WORKDIR/run1.log"
echo "--- first upgrade log ---"
sed 's/^/  /' "$WORKDIR/run1.log"
echo "-------------------------"

has() { grep -qF -- "$1" "$WORKDIR/run1.log"; }

# Customized ci-base.yml: kept, upstream staged for merge.
if cmp -s "$HOST/.github/workflows/ci-base.yml" "$WORKDIR/ci-base.local" \
    && cmp -s "$HOST/.cpf/pending/.github/workflows/ci-base.yml" \
        "$CPF/scaffold/github/.github/workflows/ci-base.yml"; then
    pass "customized ci-base.yml kept; new version in .cpf/pending/"
else
    fail "ci-base.yml not preserved/staged"
fi

# Edited legacy pre-commit: adopted to the new path with its fix, kept.
if grep -q 'local fix' "$HOST/.cpf/scripts/hooks/pre-commit" \
    && has "adopted: scripts/hooks/pre-commit -> .cpf/scripts/hooks/pre-commit" \
    && [[ -f "$HOST/.cpf/pending/.cpf/scripts/hooks/pre-commit" ]]; then
    pass "edited scripts/hooks/pre-commit adopted with its fix; upstream in pending"
else
    fail "legacy pre-commit fix lost or not staged"
fi

# Untouched legacy files: adopted, recognized as released, upgraded silently.
for f in .cpf/scripts/hooks/commit-msg .cpf/scripts/install-hooks.sh .cpf/scripts/doctor.sh; do
    # `current` when the file did not change between releases, `clean`
    # when it did: both mean upgraded without a prompt.
    if cmp -s "$HOST/$f" "$CPF/scaffold/common/$f" \
        && grep -qE "^status $f (clean|current)$" "$WORKDIR/run1.log" \
        && [[ ! -e "$HOST/.cpf/pending/$f" ]]; then
        pass "untouched $f upgraded without prompting"
    else
        fail "$f: expected clean upgrade ($(grep "status $f" "$WORKDIR/run1.log"))"
    fi
done

# Lint configs the policy does not own are untouched.
if cmp -s "$HOST/.prettierignore" "$WORKDIR/prettierignore.local" \
    && cmp -s "$HOST/.markdownlint-cli2.yaml" "$WORKDIR/markdownlint.local"; then
    pass ".prettierignore and .markdownlint-cli2.yaml untouched"
else
    fail "host lint configs changed"
fi
if [[ "$(cat "$HOST/.cpf/shellcheck-excludes.txt" 2>/dev/null)" == "*/.venv/*" ]]; then
    pass "shellcheck-excludes generated from the policy"
else
    fail "shellcheck-excludes not generated"
fi

# Migration recorded; baselines seeded for every managed file.
if grep -qx '0.1.0-alpha.12' "$HOST/.specforge-migrations-applied" 2>/dev/null; then
    pass "alpha.12 migration recorded"
else
    fail "migration not recorded"
fi
missing_cache=0
while IFS= read -r path; do
    [[ -f "$CPF/scaffold/common/$path" || -f "$CPF/scaffold/github/$path" ]] || continue
    # A kept file is on record instead. It has no baseline when the version
    # it was made from is unknown.
    [[ -f "$HOST/.cpf/upstream-cache/$path" ]] || grep -qs "  $path\$" "$HOST/.cpf/kept-files.txt" || missing_cache=1
done < <(jq -r '.tiers.overwrite[]' "$TIERS")
if [[ "$missing_cache" -eq 0 ]]; then
    pass "baseline cached, or on record as kept, for every managed file"
else
    fail "baseline missing for some managed files"
fi

# --- 4. Second upgrade: idempotent, no new prompts ---------------------------
rm -rf "$HOST/.cpf/pending"
( cd "$HOST" && find . -type f -not -path './.git/*' -exec cksum {} + | sort ) >"$WORKDIR/before2"
upgrade "$WORKDIR/run2.log"
( cd "$HOST" && find . -type f -not -path './.git/*' -exec cksum {} + | sort ) >"$WORKDIR/after2"
if ! grep -qE 'status .* (modified|unknown)$' "$WORKDIR/run2.log" \
    && [[ ! -d "$HOST/.cpf/pending" ]] \
    && diff -q "$WORKDIR/before2" "$WORKDIR/after2" >/dev/null; then
    pass "second upgrade: no prompts, no pending files, no changes"
else
    fail "second upgrade not idempotent"
    grep 'status ' "$WORKDIR/run2.log" | sed 's/^/    /'
    diff "$WORKDIR/before2" "$WORKDIR/after2" | sed 's/^/    /' | head -10
fi

# --- 5. The upgraded project runs its projected runtime ---------------------
# A downstream tree has no plugin source: everything below runs from the
# project's own .cpf/runtime.
echo ""
echo "=== the upgraded project runs its own checks runtime ==="
if [[ -f "$HOST/.cpf/runtime/verify.sh" && ! -e "$HOST/.claude-plugin" ]]; then
    pass "runtime projected into .cpf/runtime; no plugin tree in the project"
else
    fail "runtime not projected (or a plugin tree is present)"
fi

(
    cd "$HOST" || exit 1
    git init -q
    git config user.email t@e
    git config user.name t
    git checkout -q -b feat/upgrade
    # Remove the old copies the upgrade said can go (alpha.10's doctor.sh
    # fails shellcheck 0.12).
    sed -nE 's/^(adopted|leftover): ([^ ]+) .*/\2/p' "$WORKDIR/run1.log" | sort -u |
        while IFS= read -r old; do rm -f "$old"; done
    bash .cpf/scripts/install-hooks.sh >/dev/null
    git add -A >/dev/null
    git commit -q --no-verify -m "chore: baseline after upgrade"
)

rc=0
(cd "$HOST" && CLAUDE_PROJECT_DIR="$HOST" bash .cpf/runtime/verify.sh --boundary ci) \
    >"$WORKDIR/ci.log" 2>&1 || rc=$?
if [[ "$rc" -eq 0 ]] && grep -q 'Quality Gate (ci)' "$WORKDIR/ci.log"; then
    pass "ci boundary runs from the project's runtime and passes"
else
    fail "ci boundary (rc=$rc)"
    tail -8 "$WORKDIR/ci.log" | sed 's/^/    /'
fi

# The project kept its customized pre-commit (the default), and that
# alpha.10 hook does not call the runtime. Merging the upstream version
# from .cpf/pending/ -- which already carries the .env template fix --
# is what moves the git boundary onto the runtime.
if ! grep -q '.cpf/runtime/verify.sh' "$HOST/.cpf/scripts/hooks/pre-commit"; then
    pass "kept alpha.10 pre-commit does not run the runtime until merged"
else
    fail "kept pre-commit unexpectedly calls the runtime"
fi
# (.cpf/pending/ was cleared by the idempotence check above; the upstream
# version is the scaffold copy.)
cp "$CPF/scaffold/common/.cpf/scripts/hooks/pre-commit" "$HOST/.cpf/scripts/hooks/pre-commit"
(cd "$HOST" && bash .cpf/scripts/install-hooks.sh >/dev/null && git add -A \
    && git commit -q --no-verify -m "chore: merge upstream pre-commit")

printf 'docs\n' >"$HOST/NOTES.txt"
rc=0
(cd "$HOST" && git add NOTES.txt && git commit -q -m "docs: add notes") \
    >"$WORKDIR/git.log" 2>&1 || rc=$?
if [[ "$rc" -eq 0 ]] && grep -q 'Quality Gate (git)' "$WORKDIR/git.log"; then
    pass "git commit runs the installed hooks through the runtime"
else
    fail "commit through installed hooks (rc=$rc)"
    tail -8 "$WORKDIR/git.log" | sed 's/^/    /'
fi
rc=0
(cd "$HOST" && printf 'x\n' >>NOTES.txt && git add NOTES.txt && git commit -q -m "added notes") \
    >"$WORKDIR/git2.log" 2>&1 || rc=$?
if [[ "$rc" -ne 0 ]] && grep -q 'conventional commit format' "$WORKDIR/git2.log"; then
    pass "commit-msg hook rejects a non-conventional subject via the runtime"
else
    fail "commit-msg did not reject a bad subject (rc=$rc)"
fi

STOP_HOOK="$CPF/hooks/verify-quality.sh"
rc=0
out="$(printf '{"stop_hook_active":false}' | CLAUDE_PROJECT_DIR="$HOST" bash "$STOP_HOOK" 2>&1)" || rc=$?
if [[ "$rc" -eq 0 ]] && grep -q 'Quality Gate (agent)' <<<"$out" \
    && grep -q 'project lint ok' <<<"$out$(cat "$HOST/scripts/lint-changed.sh")" \
    && ! grep -q 'project checks runtime is' <<<"$out"; then
    pass "plugin Stop hook runs the project's runtime (custom orchestrator)"
else
    fail "Stop hook with the project's runtime (rc=$rc)"
    printf '%s\n' "$out" | tail -8 | sed 's/^/    /'
fi
printf '0.1.0-alpha.13\n' >"$HOST/.cpf/runtime/VERSION"
out="$(printf '{"stop_hook_active":false}' | CLAUDE_PROJECT_DIR="$HOST" bash "$STOP_HOOK" 2>&1)" || true
if grep -q 'project checks runtime is 0.1.0-alpha.13; plugin ships' <<<"$out"; then
    pass "a project on an older runtime keeps it and is told about the newer one"
else
    fail "no version note for an older project runtime"
fi

echo ""
echo "$PASSED of $TOTAL tests passed"
if [[ "$FAILED" -eq 0 ]]; then
    exit 0
else
    exit 1
fi
