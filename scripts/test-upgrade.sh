#!/bin/bash
set -euo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# TEST-004: Upgrade Tier Test
# Validates the upgrade-tiers.json structure and coverage.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

PASSED=0
FAILED=0
TOTAL=0

assert_exit() {
  local name="$1" expected="$2" actual="$3"
  TOTAL=$((TOTAL + 1))
  if [[ "$actual" -eq "$expected" ]]; then
    echo "PASS: $name"
    PASSED=$((PASSED + 1))
  else
    echo "FAIL: $name (expected exit $expected, got $actual)"
    FAILED=$((FAILED + 1))
  fi
}

assert_contains() {
  local name="$1" haystack="$2" needle="$3"
  TOTAL=$((TOTAL + 1))
  if grep -qF "$needle" <<<"$haystack"; then
    echo "PASS: $name"
    PASSED=$((PASSED + 1))
  else
    echo "FAIL: $name (expected to contain '$needle')"
    FAILED=$((FAILED + 1))
  fi
}

assert_file_exists() {
  local name="$1" path="$2"
  TOTAL=$((TOTAL + 1))
  if [[ -f "$path" ]]; then
    echo "PASS: $name"
    PASSED=$((PASSED + 1))
  else
    echo "FAIL: $name (file not found: $path)"
    FAILED=$((FAILED + 1))
  fi
}

TIERS_FILE="$REPO_ROOT/.claude-plugin/upgrade-tiers.json"
SCAFFOLD="$REPO_ROOT/.claude-plugin/scaffold"

# --- 1: upgrade-tiers.json exists and is valid JSON ---
echo "=== upgrade-tiers.json structure ==="

assert_file_exists "upgrade-tiers.json exists" "$TIERS_FILE"

TOTAL=$((TOTAL + 1))
if jq empty "$TIERS_FILE" 2>/dev/null; then
  echo "PASS: upgrade-tiers.json is valid JSON"
  PASSED=$((PASSED + 1))
else
  echo "FAIL: upgrade-tiers.json is not valid JSON"
  FAILED=$((FAILED + 1))
fi

# --- 2: Has tiers top-level key with overwrite, review, skip arrays ---
TOTAL=$((TOTAL + 1))
if jq -e '.tiers | (has("overwrite") and has("review") and has("skip"))' "$TIERS_FILE" >/dev/null 2>&1; then
  echo "PASS: tiers has overwrite, review, skip keys"
  PASSED=$((PASSED + 1))
else
  echo "FAIL: tiers missing overwrite, review, or skip keys"
  FAILED=$((FAILED + 1))
fi

TOTAL=$((TOTAL + 1))
if jq -e '.tiers | (.overwrite | type == "array") and (.review | type == "array") and (.skip | type == "array")' "$TIERS_FILE" >/dev/null 2>&1; then
  echo "PASS: overwrite, review, skip are all arrays"
  PASSED=$((PASSED + 1))
else
  echo "FAIL: overwrite, review, or skip is not an array"
  FAILED=$((FAILED + 1))
fi

# Collect all tier entries (non-glob entries only for exact matching).
# plugin-cache entries are prefixes (trailing-slash dirs or bare files) and
# also count as "tiered" for coverage purposes -- those assets live in the
# plugin and are read via cpf_resolve_asset rather than projected.
ALL_TIER_ENTRIES=$(jq -r '.tiers | (.overwrite + .review + .skip + (.customizable // []) + (.["plugin-cache"] // []))[]' "$TIERS_FILE" 2>/dev/null)

# Helper: check if a scaffold-relative path matches any tier entry.
# Supports glob patterns in skip tier (e.g., ".specify/memory/*") and
# trailing-slash prefixes in the plugin-cache tier (e.g., "prompts/").
file_in_tiers() {
  local relpath="$1"
  local entry
  while IFS= read -r entry; do
    # Exact match
    if [[ "$relpath" == "$entry" ]]; then
      return 0
    fi
    # Trailing-slash prefix match (plugin-cache style)
    if [[ "$entry" == */ && "$relpath" == "$entry"* ]]; then
      return 0
    fi
    # Glob match (for patterns like ".specify/memory/*")
    # shellcheck disable=SC2254
    case "$relpath" in
      $entry) return 0 ;;
    esac
  done <<< "$ALL_TIER_ENTRIES"
  return 1
}

# --- 3: Every file in scaffold/common/ maps to a tier entry ---
echo ""
echo "=== Scaffold-to-tier coverage ==="

TOTAL=$((TOTAL + 1))
MISSING_COMMON=0
while IFS= read -r filepath; do
  relpath="${filepath#"$SCAFFOLD/common/"}"
  if ! file_in_tiers "$relpath"; then
    echo "  MISSING: common/$relpath not in any tier"
    MISSING_COMMON=$((MISSING_COMMON + 1))
  fi
done < <(find "$SCAFFOLD/common" -type f | sort)

if [[ "$MISSING_COMMON" -eq 0 ]]; then
  echo "PASS: all common/ files mapped to a tier"
  PASSED=$((PASSED + 1))
else
  echo "FAIL: $MISSING_COMMON common/ files not in any tier"
  FAILED=$((FAILED + 1))
fi

# --- 4: Every file in scaffold/github/ maps to a tier entry ---
TOTAL=$((TOTAL + 1))
MISSING_GITHUB=0
while IFS= read -r filepath; do
  relpath="${filepath#"$SCAFFOLD/github/"}"
  if ! file_in_tiers "$relpath"; then
    echo "  MISSING: github/$relpath not in any tier"
    MISSING_GITHUB=$((MISSING_GITHUB + 1))
  fi
done < <(find "$SCAFFOLD/github" -type f | sort)

if [[ "$MISSING_GITHUB" -eq 0 ]]; then
  echo "PASS: all github/ files mapped to a tier"
  PASSED=$((PASSED + 1))
else
  echo "FAIL: $MISSING_GITHUB github/ files not in any tier"
  FAILED=$((FAILED + 1))
fi

# --- 5: Every file in scaffold/gitlab/ maps to a tier entry ---
TOTAL=$((TOTAL + 1))
MISSING_GITLAB=0
while IFS= read -r filepath; do
  relpath="${filepath#"$SCAFFOLD/gitlab/"}"
  if ! file_in_tiers "$relpath"; then
    echo "  MISSING: gitlab/$relpath not in any tier"
    MISSING_GITLAB=$((MISSING_GITLAB + 1))
  fi
done < <(find "$SCAFFOLD/gitlab" -type f | sort)

if [[ "$MISSING_GITLAB" -eq 0 ]]; then
  echo "PASS: all gitlab/ files mapped to a tier"
  PASSED=$((PASSED + 1))
else
  echo "FAIL: $MISSING_GITLAB gitlab/ files not in any tier"
  FAILED=$((FAILED + 1))
fi

# --- 6: Every file in scaffold/jenkins/ maps to a tier entry ---
TOTAL=$((TOTAL + 1))
MISSING_JENKINS=0
while IFS= read -r filepath; do
  relpath="${filepath#"$SCAFFOLD/jenkins/"}"
  if ! file_in_tiers "$relpath"; then
    echo "  MISSING: jenkins/$relpath not in any tier"
    MISSING_JENKINS=$((MISSING_JENKINS + 1))
  fi
done < <(find "$SCAFFOLD/jenkins" -type f | sort)

if [[ "$MISSING_JENKINS" -eq 0 ]]; then
  echo "PASS: all jenkins/ files mapped to a tier"
  PASSED=$((PASSED + 1))
else
  echo "FAIL: $MISSING_JENKINS jenkins/ files not in any tier"
  FAILED=$((FAILED + 1))
fi

# --- 7: No file appears in multiple tiers ---
echo ""
echo "=== Tier uniqueness ==="

TOTAL=$((TOTAL + 1))
# Extract non-glob entries from each tier and check for duplicates
OVERWRITE_ENTRIES=$(jq -r '.tiers.overwrite[]' "$TIERS_FILE" 2>/dev/null)
REVIEW_ENTRIES=$(jq -r '.tiers.review[]' "$TIERS_FILE" 2>/dev/null)
SKIP_ENTRIES=$(jq -r '.tiers.skip[]' "$TIERS_FILE" 2>/dev/null)
PLUGIN_CACHE_ENTRIES=$(jq -r '.tiers["plugin-cache"] // [] | .[]' "$TIERS_FILE" 2>/dev/null)

DUPLICATES=0
while IFS= read -r entry; do
  COUNT=0
  grep -qFx "$entry" <<<"$OVERWRITE_ENTRIES" && COUNT=$((COUNT + 1))
  grep -qFx "$entry" <<<"$REVIEW_ENTRIES" && COUNT=$((COUNT + 1))
  grep -qFx "$entry" <<<"$SKIP_ENTRIES" && COUNT=$((COUNT + 1))
  grep -qFx "$entry" <<<"$PLUGIN_CACHE_ENTRIES" && COUNT=$((COUNT + 1))
  if [[ "$COUNT" -gt 1 ]]; then
    echo "  DUPLICATE: $entry appears in $COUNT tiers"
    DUPLICATES=$((DUPLICATES + 1))
  fi
done <<< "$ALL_TIER_ENTRIES"

if [[ "$DUPLICATES" -eq 0 ]]; then
  echo "PASS: no file appears in multiple tiers"
  PASSED=$((PASSED + 1))
else
  echo "FAIL: $DUPLICATES files appear in multiple tiers"
  FAILED=$((FAILED + 1))
fi

# --- 8: plugin-cache tier includes ci/principles/ ---
echo ""
echo "=== Tier content validation ==="

TOTAL=$((TOTAL + 1))
if grep -qFx "ci/principles/" <<<"$PLUGIN_CACHE_ENTRIES"; then
  echo "PASS: plugin-cache tier includes ci/principles/"
  PASSED=$((PASSED + 1))
else
  echo "FAIL: plugin-cache tier missing ci/principles/"
  FAILED=$((FAILED + 1))
fi

# --- 9: Review tier includes .github/workflows/*.yml ---
TOTAL=$((TOTAL + 1))
if grep -q '\.github/workflows/.*\.yml' <<<"$REVIEW_ENTRIES"; then
  echo "PASS: review tier includes .github/workflows/*.yml"
  PASSED=$((PASSED + 1))
else
  echo "FAIL: review tier missing .github/workflows/*.yml"
  FAILED=$((FAILED + 1))
fi

# --- 10: Skip tier includes CLAUDE.md and feature_list.json ---
TOTAL=$((TOTAL + 1))
SKIP_HAS_BOTH=true
if ! grep -qFx "CLAUDE.md" <<<"$SKIP_ENTRIES"; then
  echo "  MISSING from skip: CLAUDE.md"
  SKIP_HAS_BOTH=false
fi
if ! grep -qFx "feature_list.json" <<<"$SKIP_ENTRIES"; then
  echo "  MISSING from skip: feature_list.json"
  SKIP_HAS_BOTH=false
fi
if [[ "$SKIP_HAS_BOTH" == "true" ]]; then
  echo "PASS: skip tier includes CLAUDE.md and feature_list.json"
  PASSED=$((PASSED + 1))
else
  echo "FAIL: skip tier missing CLAUDE.md or feature_list.json"
  FAILED=$((FAILED + 1))
fi

# --- 11: Upgrade behavior: .specforge-version missing = ERROR documented in SKILL.md ---
echo ""
echo "=== Upgrade error behavior ==="

TOTAL=$((TOTAL + 1))
SKILL_FILE="$REPO_ROOT/.claude-plugin/skills/specforge/SKILL.md"
if [[ -f "$SKILL_FILE" ]] && grep -q "Run \`/cpf:specforge init\` first" "$SKILL_FILE"; then
  echo "PASS: SKILL.md documents error when .specforge-version missing"
  PASSED=$((PASSED + 1))
else
  echo "FAIL: SKILL.md does not document error for missing .specforge-version"
  FAILED=$((FAILED + 1))
fi

# --- 11b: review tier is limited to the chosen CI platform ---
TOTAL=$((TOTAL + 1))
if grep -q 'is skipped entirely. It is neither reviewed nor' "$SKILL_FILE" \
    && grep -q "is reviewed only for \`jenkins\`" "$SKILL_FILE"; then
  echo "PASS: SKILL.md limits review-tier files to the CI platform"
  PASSED=$((PASSED + 1))
else
  echo "FAIL: SKILL.md does not limit review-tier files to the CI platform"
  FAILED=$((FAILED + 1))
fi

# --- 12: overwrite tier is managed (never discards local edits) ---
echo ""
echo "=== Managed overwrite tier ==="

TOTAL=$((TOTAL + 1))
if grep -q 'cpf-managed-file.sh" apply' "$SKILL_FILE" \
  && grep -q 'seeds the upgrade baseline' "$SKILL_FILE"; then
  echo "PASS: init seeds .cpf/upstream-cache via cpf-managed-file.sh apply"
  PASSED=$((PASSED + 1))
else
  echo "FAIL: SKILL.md init does not seed the overwrite-tier baseline"
  FAILED=$((FAILED + 1))
fi

TOTAL=$((TOTAL + 1))
if grep -q 'Overwrite tier (never discards local edits)' "$SKILL_FILE" \
  && grep -q '\[merge/keep/replace\] (default keep)' "$SKILL_FILE" \
  && grep -q 'Never offer replace: it' "$SKILL_FILE"; then
  echo "PASS: upgrade overwrite tier keeps locally edited files by default"
  PASSED=$((PASSED + 1))
else
  echo "FAIL: SKILL.md upgrade overwrite tier does not protect local edits"
  FAILED=$((FAILED + 1))
fi

# --- 12b: what the prompts of upgrade say ---
# The text without its line breaks.
SKILL_TEXT="$(tr -s ' \n' ' ' <"$SKILL_FILE")"
says() { # <label> <text>...
  local label="$1" text
  shift
  TOTAL=$((TOTAL + 1))
  for text in "$@"; do
    if [[ "$SKILL_TEXT" != *"$text"* ]]; then
      echo "FAIL: SKILL.md: $label (no \"$text\")"
      FAILED=$((FAILED + 1))
      return
    fi
  done
  echo "PASS: SKILL.md: $label"
  PASSED=$((PASSED + 1))
}
# shellcheck disable=SC2016  # backticks of Markdown
says "an edited pre-commit: merge is recommended, and what keep means" \
  'For `pre-commit` recommend merge, and say what keep means' 'the upgrade commit included'
# shellcheck disable=SC2016
says "the default image is asked about for every replaced or merged GitLab base" \
  'or `modified`, `unknown` or `symlink` when the user wants it merged or replaced' \
  'before anybody merges a kept base by hand'
# shellcheck disable=SC2016
says "a review-tier file the project does not have is asked about once, default no" \
  '`missing:`: the project has no such file' '[y/N] (default no)' 'run the `decline` command'

# --- 13: no projected tier entry is also a plugin-cache path ---
echo ""
echo "=== Tier / plugin-cache overlap ==="

TOTAL=$((TOTAL + 1))
OVERLAP="$(jq -r '
  .tiers["plugin-cache"] as $pc
  | [.tiers.overwrite[], .tiers.review[], .tiers.customizable[]]
  | map(. as $p | select(any($pc[]; . as $x | ($p == $x) or (($x | endswith("/")) and ($p | startswith($x))))))
  | .[]' "$TIERS_FILE")"
if [[ -z "$OVERLAP" ]]; then
  echo "PASS: no overwrite/review/customizable path is under a plugin-cache prefix"
  PASSED=$((PASSED + 1))
else
  echo "FAIL: paths both projected and plugin-cache: $OVERLAP"
  FAILED=$((FAILED + 1))
fi

# --- 14: runtime VERSION matches the plugin version ---
echo ""
echo "=== Runtime version ==="

TOTAL=$((TOTAL + 1))
RUNTIME_VERSION="$(cat "$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/runtime/VERSION" 2>/dev/null)"
PLUGIN_VERSION="$(jq -r .version "$REPO_ROOT/.claude-plugin/plugin.json")"
if [[ "$RUNTIME_VERSION" == "$PLUGIN_VERSION" ]]; then
  echo "PASS: .cpf/runtime/VERSION ($RUNTIME_VERSION) matches plugin.json"
  PASSED=$((PASSED + 1))
else
  echo "FAIL: .cpf/runtime/VERSION ($RUNTIME_VERSION) != plugin.json ($PLUGIN_VERSION)"
  FAILED=$((FAILED + 1))
fi

echo ""
echo "$PASSED of $TOTAL tests passed"
[[ "$FAILED" -eq 0 ]] && exit 0 || exit 1
