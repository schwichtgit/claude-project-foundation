#!/bin/bash
set -euo pipefail

# PreToolUse hook for Write/Edit.
# Reads JSON from stdin: .tool_input.file_path plus the text being
# written (.tool_input.content for Write, .tool_input.new_string for
# Edit, .tool_input.edits[].new_string for multi-edits).
# Exit 0 = allow, Exit 2 = block (message on stderr).
#
# Two checks, modelled on the git pre-commit hook:
#  1. Name: strong-signal secret files are blocked outright (.env and
#     .env.* except committed templates, SSH keys, key/cert extensions,
#     credentials.json, service-account*.json, aws-credentials,
#     gcloud-*.json, lock files). Paths under .ssh/.gnupg/.aws/.gcloud
#     are blocked whatever the name. A name that merely contains
#     "password", "token", "secret" ... (test_reset_password.py,
#     tokenizer.ts) is not blocked by name.
#  2. Content: every write, whatever its name, is scanned for secret
#     material: the pre-commit's provider key formats, PEM private key
#     headers, and credential assignments (password/secret/api_key/token
#     = or : followed by a single- or double-quoted literal of 8+
#     non-space characters that does not start with $, { or <, so
#     "${DB_PASSWORD}" passes). Test fixtures with real-looking fake keys
#     are blocked too; build them from concatenated parts.
#
# Input that cannot be parsed (no jq, malformed JSON, no file_path) is
# allowed. Once file_path is known, an internal error blocks.

trap 'exit 0' ERR

if ! command -v jq >/dev/null 2>&1; then
    echo "cpf: jq not found, skipping hook" \
        "(run /cpf:specforge doctor)" >&2
    exit 0
fi

INPUT=$(cat /dev/stdin)
FILE_PATH=$(jq -r '.tool_input.file_path // empty' <<<"$INPUT" 2>/dev/null || echo "")

if [[ -z "$FILE_PATH" ]]; then
    exit 0
fi

# From here on, fail closed.
trap 'echo "cpf: protect-files internal error; blocking (line $LINENO)" >&2; exit 2' ERR

block() {
    echo "BLOCKED: $1" >&2
    echo "File: $FILE_PATH" >&2
    exit 2
}

# has <grep args...>: grep -q that blocks on grep errors (exit >1)
# instead of reading them as "no match".
has() {
    local rc=0
    grep -q "$@" || rc=$?
    if [[ "$rc" -gt 1 ]]; then
        echo "cpf: protect-files internal error; blocking (grep exit $rc)" >&2
        exit 2
    fi
    return "$rc"
}

BASENAME=$(basename "$FILE_PATH")

# --- Name check (strong signals only) ---
NAME_CHECK=1

# Committed templates: name is safe, content is still scanned.
case "$BASENAME" in
    .env.sample | .env.example | .env.template | .env.dist | *.example | *.sample)
        NAME_CHECK=0
        ;;
esac

if [[ "$NAME_CHECK" == 1 ]]; then
    case "$BASENAME" in
        .env | .env.*)
            block "Environment file"
            ;;
        id_rsa* | id_ed25519* | id_ecdsa* | authorized_keys | known_hosts)
            block "SSH key/config file"
            ;;
        *.pem | *.key | *.crt | *.p12 | *.pfx | *.keystore)
            block "Certificate/key file"
            ;;
        credentials.json | service-account*.json | aws-credentials | gcloud-*.json)
            block "Cloud credentials file"
            ;;
        package-lock.json | yarn.lock | pnpm-lock.yaml | Cargo.lock | poetry.lock)
            block "Lock file (auto-generated)"
            ;;
    esac
fi

if has -E '(^|/)(\.ssh|\.gnupg|\.aws|\.gcloud)/' <<<"$FILE_PATH"; then
    block "File in sensitive directory"
fi

# --- Content check (every write) ---
# Written to a temp file: content can exceed the per-argument limit and
# grep on a file has no pipefail/SIGPIPE race.
CONTENT_FILE=$(mktemp "${TMPDIR:-/tmp}/cpf-protect.XXXXXX")
trap 'rm -f "$CONTENT_FILE"' EXIT
jq -r '[.tool_input.content, .tool_input.new_string,
        (.tool_input.edits // [] | .[]? | .new_string)]
       | map(select(type == "string")) | join("\n")' \
    <<<"$INPUT" >"$CONTENT_FILE"

if [[ -s "$CONTENT_FILE" ]]; then
    if has -E 'AKIA[0-9A-Z]{16}' "$CONTENT_FILE"; then
        block "Content contains an AWS key pattern"
    fi
    if has -E 'sk-[a-zA-Z0-9]{48}' "$CONTENT_FILE"; then
        block "Content contains an OpenAI key pattern"
    fi
    if has -E '(ghp_|gho_)[a-zA-Z0-9]{36}' "$CONTENT_FILE"; then
        block "Content contains a GitHub token pattern"
    fi
    if has -E 'glpat-[a-zA-Z0-9_-]{20}' "$CONTENT_FILE"; then
        block "Content contains a GitLab token pattern"
    fi
    if has -E 'xoxb-[0-9]{10,}' "$CONTENT_FILE"; then
        block "Content contains a Slack token pattern"
    fi
    if has -E -- '-----BEGIN ([A-Z0-9]+ )*PRIVATE KEY-----' "$CONTENT_FILE"; then
        block "Content contains a private key"
    fi
    # The pre-commit's rule in POSIX classes (its \s and \x27 inside
    # brackets are literal on BSD grep), minus $VAR/{{ }}/<...> values.
    if has -iE '(password|secret|api_key|token)[[:space:]]*[=:][[:space:]]*["'\''][^[:space:]"'\''$<{][^[:space:]"'\'']{7,}' "$CONTENT_FILE"; then
        block "Content contains a possible credential assignment"
    fi
fi

exit 0
