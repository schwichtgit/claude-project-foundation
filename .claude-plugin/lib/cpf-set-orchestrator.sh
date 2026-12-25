#!/usr/bin/env bash
# shellcheck shell=bash
# cpf-set-orchestrator.sh -- set hooks.verify-quality.orchestrator in a
# project's .cpf/policy.json without reformatting the file.
#
#   cpf-set-orchestrator.sh <policy.json> none|task
#   cpf-set-orchestrator.sh <policy.json> custom <command>
#
# Init used a plain jq rewrite, which expands the short arrays prettier
# keeps on one line: a fresh project then failed its own prettier gate on
# the file cpf had just written. This edits only the affected lines and
# checks that the result means the same as the jq rewrite.

set -euo pipefail

# shellcheck source=cpf-policy-format.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/cpf-policy-format.sh"

usage() {
    echo "usage: cpf-set-orchestrator.sh <policy.json> none|task|custom [<command>]" >&2
    exit 2
}

[[ $# -ge 2 ]] || usage
FILE="$1"
VALUE="$2"
COMMAND="${3:-}"
case "$VALUE" in
    none | task) [[ $# -eq 2 ]] || usage ;;
    custom) [[ $# -eq 3 && -n "$COMMAND" ]] || usage ;;
    *) usage ;;
esac
[[ -f "$FILE" ]] || { echo "cpf-set-orchestrator: no such file: $FILE" >&2; exit 1; }

TMP="$(mktemp "$FILE.XXXXXX")"
trap 'rm -f "$TMP"' EXIT

WANT="$(jq --arg v "$VALUE" --arg c "$COMMAND" '
    .hooks["verify-quality"].orchestrator = $v
    | if $v == "custom" then .hooks["verify-quality"].custom_command = $c
      else del(.hooks["verify-quality"].custom_command) end' "$FILE")"

CMD_JSON="$(jq -n --arg c "$COMMAND" '$c')"
# The environment, not awk -v: -v would expand backslashes in the command.
VALUE="$VALUE" CMD_JSON="$CMD_JSON" awk '
    /^[[:space:]]*"verify-quality"[[:space:]]*:[[:space:]]*\{[[:space:]]*$/ { in_vq = 1; print; next }
    in_vq && /^[[:space:]]*\}/ { in_vq = 0 }
    in_vq && /^[[:space:]]*"custom_command"[[:space:]]*:/ { next }
    in_vq && /^[[:space:]]*"orchestrator"[[:space:]]*:/ {
        indent = $0
        sub(/".*/, "", indent)
        comma = ($0 ~ /,[[:space:]]*$/) ? "," : ""
        if (ENVIRON["VALUE"] == "custom") {
            print indent "\"orchestrator\": \"custom\","
            print indent "\"custom_command\": " ENVIRON["CMD_JSON"] comma
        } else {
            print indent "\"orchestrator\": \"" ENVIRON["VALUE"] "\"" comma
        }
        next
    }
    { print }
' "$FILE" >"$TMP"

# A policy laid out differently (hand edited, no such key) is written anew
# in the layout of the bundled prettier config.
if [[ "$(jq -S . "$TMP" 2>/dev/null || true)" != "$(jq -S . <<<"$WANT")" ]]; then
    cpf_policy_format <<<"$WANT" >"$TMP"
    echo "cpf-set-orchestrator: $FILE was rewritten; run the project's formatter on it" >&2
fi
cat "$TMP" >"$FILE"
