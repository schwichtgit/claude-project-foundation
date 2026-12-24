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

WANT="$(jq -S --arg v "$VALUE" --arg c "$COMMAND" '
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

# A policy laid out differently (hand edited, no such key): take the plain
# rewrite, which is correct but may need the project formatter.
if [[ "$(jq -S . "$TMP" 2>/dev/null || true)" != "$WANT" ]]; then
    jq . <<<"$WANT" >"$TMP"
    echo "cpf-set-orchestrator: $FILE was rewritten; run the project's formatter on it" >&2
fi
cat "$TMP" >"$FILE"
