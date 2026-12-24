#!/bin/bash
# shellcheck shell=bash
# Secret rules: the single implementation used by the git pre-commit hook
# and the Claude Code protect-files hook. Sourced; bash 3.2, POSIX tools.
#
#   cpf_secret_forbidden_name <path>
#       A file that is a secret by its name or directory. Exit 0 and the
#       kind on stdout when forbidden, 1 when not.
#   cpf_secret_scan < <content>
#       Secret material in the content on stdin. Exit 0 and the kind on
#       stdout when found (never the secret), 1 when none, 2 when the scan
#       itself failed: callers must treat 2 as an error, not as "none".
#
# Rules are about content, not about classes of files: a template, a test
# or a document is scanned like any other file. Tests build fake secrets
# from concatenated parts.
#
# Token formats (checked 2026-12):
#   AWS        AKIA, ASIA + 16: "Understanding unique ID prefixes",
#              docs.aws.amazon.com/IAM/latest/UserGuide/reference_identifiers.html
#   GitHub     ghp_, gho_, ghu_, ghs_, ghr_, github_pat_, and the 2026
#              ghs_<app id>_<JWT>: "About authentication to GitHub",
#              docs.github.com
#   GitLab     "Token prefixes", docs.gitlab.com/security/tokens/
#   Slack      xoxb-, xoxp-, xapp-, xwfp- and the rotated xoxe- forms:
#              docs.slack.dev/authentication/tokens and
#              .../using-token-rotation
#   Anthropic  sk-ant-admin01-, sk-ant-api01-: "Admin API keys and tokens",
#              platform.claude.com/docs/en/manage-claude/admin-api-keys;
#              sk-ant-api03- as in the gitleaks rules
#   OpenAI     no published format; prefixes as in the gitleaks rules and
#              OpenAI's developer forum
# Where a vendor publishes no length, the length is a lower bound.

cpf_secret_forbidden_name() {
    local path="$1" name
    name="$(basename -- "$path" | tr '[:upper:]' '[:lower:]')"
    if grep -qE '(^|/)(\.ssh|\.gnupg|\.aws|\.gcloud)/' <<<"$path"; then
        echo "File in sensitive directory"
        return 0
    fi
    case "$name" in
        # Committed templates: the name is fine, the content is scanned.
        *.example | *.sample | .env.template | .env.dist | .env.*.template | .env.*.dist)
            return 1
            ;;
        .env | .env.*) echo "Environment file" ;;
        id_rsa* | id_ed25519* | id_ecdsa* | authorized_keys | known_hosts)
            echo "SSH key/config file"
            ;;
        *.pem | *.key | *.crt | *.p12 | *.pfx | *.keystore)
            echo "Certificate/key file"
            ;;
        credentials.json | service-account*.json | aws-credentials | gcloud-*.json)
            echo "Cloud credentials file"
            ;;
        *) return 1 ;;
    esac
    return 0
}

cpf_secret_scan() {
    local b="[A-Za-z0-9_-]" re kind i hits hit status=0
    local kinds=("AWS key pattern" "Anthropic key pattern" "OpenAI key pattern"
        "GitHub token pattern" "GitLab token pattern" "Slack token pattern" "private key")
    # sk- needs a boundary: "disk-<sha256>" is no key. \n, \r and \t are
    # escapes inside a string.
    local start="(^|[^A-Za-z0-9]|\\\\[nrt])"
    local forms=(
        "(AKIA|ASIA)[0-9A-Z]{16}"
        "${start}sk-ant-[a-z]+[0-9]+-$b{40}"
        "${start}sk-([A-Za-z0-9]{48}|(proj|svcacct|admin|None)-$b{40})"
        "gh[pousr]_[A-Za-z0-9]{36}|ghs_[0-9]+_eyJ[A-Za-z0-9_-]{10}|github_pat_[A-Za-z0-9_]{36}"
        "gl(pat|oas|dt|rt|rtr|cbt|jsrt|ptt|ft|imt|agent|wt|soat|ffct|hcat)-$b{20}"
        "xoxb-[0-9]{10}|xox[abeoprs]-([0-9]+-)+[A-Za-z0-9]{20}|xapp-[0-9]+-[A-Z0-9]+-[0-9]+-[A-Za-z0-9]{20}|xwfp-[A-Za-z0-9-]{20}"
        "-----BEGIN ([A-Z0-9]+ )*PRIVATE KEY( BLOCK)?-----"
    )
    re=""
    for ((i = 0; i < ${#forms[@]}; i++)); do
        re="$re${forms[i]}|"
    done
    # A credential assignment: the name (optionally quoted, as in JSON),
    # = : := or =>, and one quoted word of 8 or more characters. The
    # closing quote is part of the rule: "Password is required" is text for
    # people. A value that starts with $, < or { is a reference or a
    # placeholder.
    re="$re([Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Aa][Pp][Ii]_[Kk][Ee][Yy]|[Tt][Oo][Kk][Ee][Nn])"
    re="$re\\\\?[\"']?[[:space:]]*(:=|=>|[=:])[[:space:]]*\\\\?[\"'][^[:space:]\"'\$<{\\\\][^[:space:]\"']{7,}[\"']"

    # NUL bytes go first, so that UTF-16 text reads as ASCII. Bytes above
    # 127 become "?": BSD and busybox grep stop at an invalid UTF-8 byte
    # and miss what follows it on the line.
    hits="$(
        set +e +o pipefail
        trap - ERR
        LC_ALL=C tr -d '\000' | LC_ALL=C tr '\200-\377' '?' | LC_ALL=C grep -oE -e "$re"
        rcs=("${PIPESTATUS[@]}")
        [[ "${rcs[0]}" -eq 0 && "${rcs[1]}" -eq 0 && "${rcs[2]}" -le 1 ]] || exit 2
        exit "${rcs[2]}"
    )" || status=$?
    [[ "$status" -eq 0 ]] || return "$status"

    # Not secrets: a placeholder (a run of x or *), and a label: one
    # capitalised word, or a word in another script.
    local filler='xxxxxxxx|XXXXXXXX|[*]{8}'
    local label="[\"'][A-Z?][a-z?-]+[.:!*]?[\"']\$"
    while IFS= read -r hit; do
        [[ "$hit" =~ $filler ]] && continue
        kind=""
        for ((i = 0; i < ${#forms[@]}; i++)); do
            if [[ "$hit" =~ ${forms[i]} ]]; then
                kind="${kinds[i]}"
                break
            fi
        done
        if [[ -z "$kind" ]]; then
            [[ "$hit" =~ $label ]] && continue
            kind="Possible credential assignment"
        fi
        printf '%s\n' "$kind"
        return 0
    done <<<"$hits"
    return 1
}
