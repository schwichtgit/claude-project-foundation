#!/bin/bash
# shellcheck shell=bash
# cpf checks runtime: render the per-gate record that verify.sh writes.
#
#   report.sh github [<report.json>]   Markdown for $GITHUB_STEP_SUMMARY
#   report.sh junit  [<report.json>]   JUnit XML (GitLab artifacts:reports:junit,
#                                      Jenkins junit step)
#   report.sh text   [<report.json>]   one line per gate
#
# The report defaults to the project's cpf-verify-report.json in the git
# dir, where verify.sh writes it unless given --report. A missing, truncated, or
# otherwise unusable report renders a one-line notice and exits 0:
# rendering never decides a verdict.

set -euo pipefail

FORMAT="${1:-}"
REPORT="${2:-}"
if [[ -z "$REPORT" ]]; then
    gd="$(git rev-parse --absolute-git-dir 2>/dev/null || true)"
    # shellcheck source=lib/cpf-tools.sh
    # shellcheck disable=SC1091
    source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/cpf-tools.sh"
    cpf_project_suffix "${CLAUDE_PROJECT_DIR:-$(cpf_find_project "$PWD" "" "${BASH_SOURCE[0]%/*}")}"
    REPORT="${gd:+$gd/}cpf-verify-report$CPF_PROJECT_SUFFIX.json"
fi

case "$FORMAT" in
    github | junit | text) ;;
    *)
        echo "usage: report.sh github|junit|text [<report.json>]" >&2
        exit 2
        ;;
esac

if ! command -v jq >/dev/null 2>&1; then
    echo "cpf report: jq not found" >&2
    exit 0
fi

# notice <Markdown line> <stderr line>: what to render without a report.
notice() {
    case "$FORMAT" in
        github) printf '### cpf checks\n\n%s\n' "$1" ;;
        junit) printf '<?xml version="1.0" encoding="UTF-8"?>\n<testsuites/>\n' ;;
        text) echo "cpf report: $2" >&2 ;;
    esac
    exit 0
}

if [[ ! -s "$REPORT" ]]; then
    notice "No report found ($REPORT)." "no report at $REPORT"
fi

# One JSON object with a list of gate objects; verify.sh killed while
# writing (a timeout, a full disk) can leave less.
if ! jq -e -s 'length == 1 and (.[0] | type == "object"
        and (.boundary | type) == "string" and (.verdict | type) == "string"
        and (.gates | type) == "array" and ([.gates[] | type] | all(. == "object")))' \
    "$REPORT" >/dev/null 2>&1; then
    notice "No usable report ($REPORT is not a complete cpf report)." \
        "no usable report at $REPORT (not a complete cpf report)"
fi

# Titles, tool names, and tool output are data. In Markdown they are
# escaped, and a detail gets a code fence longer than any run of backticks
# in it; in XML the characters XML 1.0 forbids are dropped.
render() {
    case "$FORMAT" in
        github)
            jq -r '
          def line: tostring | gsub("[\r\n]+"; " ");
          def html: line | gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");
          def md: html | gsub("(?<c>[\\\\`*_|\\[\\]~])"; "\\\(.c)");
          def fence: ([scan("`+") | length] | max // 0) as $n
            | "`" * ([3, $n + 1] | max);
          def mark: {"pass": "pass", "fail": "**FAIL**", "warn": "warn",
                     "skipped": "skipped"}[.] // md;
          def secs: (. / 1000 * 10 | round / 10 | tostring) + " s";
          "### cpf checks (\(.boundary | md)): \(.verdict | mark)",
          "",
          "Runtime \(.runtime_version | md), \(.duration_ms | secs), \(.failed) failed, \(.warnings) warnings.",
          "",
          "| Gate | Result | Time | Files | Tool source |",
          "| --- | --- | --- | --- | --- |",
          (.gates[] | "| \(.title | md) | \(.verdict | mark) | \(.duration_ms | secs) | \(.files // "-" | md) | \(.tool_source // "-" | md) |"),
          (.gates[] | select(.detail != null) | (.detail | tostring) as $d |
            "", "<details><summary>\(.title | html): \(.verdict | html)</summary>", "",
            "\($d | fence)text", $d, ($d | fence), "", "</details>")
        ' "$REPORT"
            ;;
        junit)
            jq -r '
          # XML 1.0 forbids most control characters, U+FFFE, and U+FFFF;
          # tool output can carry them (colour codes), so drop them
          # before escaping.
          def x: tostring | gsub("[\u0000-\u0008\u000b\u000c\u000e-\u001f\ufffe\uffff]"; "") | @html;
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
    esac
}

# Rendered whole before it is printed: a field of the wrong type gives the
# notice, not half a table.
if ! out="$(render 2>/dev/null)"; then
    notice "No usable report ($REPORT has fields cpf cannot render)." \
        "no usable report at $REPORT (fields cpf cannot render)"
fi
printf '%s\n' "$out"
