#!/bin/bash
set -euo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# Projected files must be prettier-clean, or the host's post-edit
# formatter rewrites a cpf-owned file and the next upgrade reports it as
# locally modified.
# - Every scaffold file prettier handles (md, json, yml, yaml) passes the
#   repo's pinned prettier with the scaffold's own .prettierrc.json.
# - The cpf-owned (overwrite-tier) YAML also passes with proseWrap
#   "always" and with double quotes: hosts that keep their own prettier
#   config must not rewrite it either. Long commands go in block scalars,
#   and no scalar is quoted.

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$REPO_ROOT"
SCAFFOLD=.claude-plugin/scaffold
CONFIG="$SCAFFOLD/common/.prettierrc.json"
PRETTIER="$REPO_ROOT/node_modules/.bin/prettier"
TIERS=.claude-plugin/upgrade-tiers.json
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

if [[ ! -x "$PRETTIER" ]]; then
    echo "FAIL: $PRETTIER not found (run npm ci)"
    exit 1
fi
if [[ ! -f "$CONFIG" ]]; then
    echo "FAIL: $CONFIG not found"
    exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# The repo's .prettierignore is for this repo; check every scaffold file.
: >"$TMP/no-ignore"
jq '. + {proseWrap: "always"}' "$CONFIG" >"$TMP/prose-always.json"
jq '. + {singleQuote: false}' "$CONFIG" >"$TMP/double-quote.json"

# check <config> <label> <file>...
check() {
    local config="$1" label="$2" out
    shift 2
    if out="$("$PRETTIER" --config "$config" --ignore-path "$TMP/no-ignore" --check "$@" 2>&1)"; then
        pass "$label ($# files)"
    else
        fail "$label: $(grep '^\[warn\] [^C]' <<<"$out" | sed 's/^\[warn\] //' | tr '\n' ' ')"
    fi
}

# Tracked and new (not ignored) files, so a file not yet committed is
# checked too.
ALL=()
while IFS= read -r f; do
    ALL+=("$f")
done < <(git ls-files -co --exclude-standard -- "$SCAFFOLD" | grep -E '\.(md|json|ya?ml)$' | sort -u)

echo "=== scaffold files, scaffold .prettierrc.json ==="
if [[ "${#ALL[@]}" -gt 0 ]]; then
    check "$CONFIG" "scaffold md/json/yml/yaml are prettier-clean" "${ALL[@]}"
else
    fail "no scaffold files found"
fi

# cpf-owned YAML: overwrite-tier entries, located in the scaffold, plus
# every GitLab CI base variant at both feature levels.
OWNED=()
while IFS= read -r rel; do
    for src in common github gitlab jenkins; do
        [[ -f "$SCAFFOLD/$src/$rel" ]] && OWNED+=("$SCAFFOLD/$src/$rel")
    done
done < <(jq -r '.tiers.overwrite[] | select(test("\\.ya?ml$"))' "$TIERS")
for f in "$SCAFFOLD"/gitlab{,-current}/ci/gitlab/gitlab-ci-base*.yml; do
    [[ -f "$f" ]] && OWNED+=("$f")
done
OWNED_SORTED=()
while IFS= read -r f; do
    OWNED_SORTED+=("$f")
done < <(printf '%s\n' "${OWNED[@]}" | sort -u)

echo ""
echo "=== cpf-owned YAML under other host prettier configs ==="
if [[ "${#OWNED_SORTED[@]}" -gt 0 ]]; then
    check "$TMP/prose-always.json" "cpf-owned YAML is clean with proseWrap always" "${OWNED_SORTED[@]}"
    check "$TMP/double-quote.json" "cpf-owned YAML is clean with double quotes" "${OWNED_SORTED[@]}"
else
    fail "no cpf-owned YAML found"
fi

echo ""
echo "=== the check catches a long plain scalar ==="
cat >"$TMP/long.yml" <<'EOF'
job:
  script:
    - apt-get update -qq && apt-get install -y -qq --no-install-recommends bash git jq curl
EOF
if "$PRETTIER" --config "$CONFIG" --check "$TMP/long.yml" >/dev/null 2>&1 \
    && ! "$PRETTIER" --config "$TMP/prose-always.json" --check "$TMP/long.yml" >/dev/null 2>&1; then
    pass "a long plain scalar passes the scaffold config but fails proseWrap always"
else
    fail "the proseWrap always check does not catch a long plain scalar"
fi

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
