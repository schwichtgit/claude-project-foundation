#!/bin/bash
# shellcheck shell=bash
# cpf checks runtime: render the per-gate record that verify.sh writes.
#
#   report.sh github [<report.json>]   Markdown for $GITHUB_STEP_SUMMARY
#   report.sh junit  [<report.json>]   JUnit XML (GitLab artifacts:reports:junit,
#                                      Jenkins junit step)
#   report.sh text   [<report.json>]   one line per gate
#
# The report defaults to the git dir's cpf-verify-report.json, where
# verify.sh writes it unless given --report. A missing report renders a
# one-line notice and exits 0: rendering never decides a verdict.

set -euo pipefail

FORMAT="${1:-}"
REPORT="${2:-}"
if [[ -z "$REPORT" ]]; then
    gd="$(git rev-parse --absolute-git-dir 2>/dev/null || true)"
    REPORT="${gd:+$gd/}cpf-verify-report.json"
fi

if ! command -v jq >/dev/null 2>&1; then
    echo "cpf report: jq not found" >&2
    exit 0
fi

if [[ ! -s "$REPORT" ]]; then
    case "$FORMAT" in
        github) printf '### cpf checks\n\nNo report found (%s).\n' "$REPORT" ;;
        junit) printf '<?xml version="1.0" encoding="UTF-8"?>\n<testsuites/>\n' ;;
        *) echo "cpf report: no report at $REPORT" >&2 ;;
    esac
    exit 0
fi

case "$FORMAT" in
    github)
        jq -r '
          def mark: {"pass": "pass", "fail": "**FAIL**", "warn": "warn",
                     "skipped": "skipped"}[.] // .;
          def secs: (. / 1000 * 10 | round / 10 | tostring) + " s";
          "### cpf checks (\(.boundary)): \(.verdict | mark)",
          "",
          "Runtime \(.runtime_version), \(.duration_ms | secs), \(.failed) failed, \(.warnings) warnings.",
          "",
          "| Gate | Result | Time | Files | Tool source |",
          "| --- | --- | --- | --- | --- |",
          (.gates[] | "| \(.title) | \(.verdict | mark) | \(.duration_ms | secs) | \(.files // "-") | \(.tool_source // "-") |"),
          (.gates[] | select(.detail != null) |
            "", "<details><summary>\(.title): \(.verdict)</summary>", "",
            "```text", .detail, "```", "", "</details>")
        ' "$REPORT"
        ;;
    junit)
        jq -r '
          # XML 1.0 forbids most control characters; tool output can
          # carry them (colour codes), so drop them before escaping.
          def x: tostring | gsub("[\u0000-\u0008\u000b\u000c\u000e-\u001f]"; "") | @html;
          def secs: (. / 1000 | tostring);
          "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
          "<testsuites>",
          "  <testsuite name=\"\("cpf checks (" + .boundary + ")" | x)\"" +
            " tests=\"\(.gates | length)\"" +
            " failures=\"\([.gates[] | select(.verdict == "fail")] | length)\"" +
            " skipped=\"\([.gates[] | select(.verdict == "skipped")] | length)\"" +
            " time=\"\(.duration_ms | secs)\">",
          (.gates[] |
            "    <testcase classname=\"cpf\" name=\"\(.title | x)\" time=\"\(.duration_ms | secs)\">" +
            (if .verdict == "fail" then
               "<failure message=\"\(.failed) failed\">\((.detail // "") | x)</failure>"
             elif .verdict == "skipped" then "<skipped/>"
             elif .verdict == "warn" then "<system-out>\((.detail // "") | x)</system-out>"
             else "" end) +
            "</testcase>"),
          "  </testsuite>",
          "</testsuites>"
        ' "$REPORT"
        ;;
    text)
        jq -r '"cpf checks (\(.boundary)): \(.verdict)",
          (.gates[] | "  \(.verdict)\t\(.duration_ms) ms\t\(.title)")' "$REPORT"
        ;;
    *)
        echo "usage: report.sh github|junit|text [<report.json>]" >&2
        exit 2
        ;;
esac
