# shellcheck shell=bash
# cpf-ignore-lists.sh -- read the ignore lists of a project's lint configs,
# one entry per line on stdout. Sourced, never executed.
#
# cpf-policy-infer.sh (which turns the lists into a policy) and
# cpf-generate-configs.sh (which rewrites them from the policy) share these
# readers: a layout only one of them understood would lose the entries.

# .prettierignore and .cpf/shellcheck-excludes.txt: comments and blank
# lines out, trailing white space off.
cpf_ignore_lines() {
    [[ -f "$1" ]] || return 0
    awk '{ sub(/[ \t\r]+$/, "") } /^[ \t]*#/ || /^[ \t]*$/ { next } { print }' "$1"
}

# .markdownlintignore (markdownlint-cli, gitignore syntax) as globs for
# markdownlint-cli2. Returns 3 for a negated entry, which has no equivalent.
cpf_ignore_markdownlintignore() {
    cpf_ignore_lines "$1" | awk '
        /^!/ { exit 3 }
        {
            dir = sub(/\/$/, "")
            root = sub(/^\//, "")
            pre = (root || index($0, "/")) ? "" : "**/"
            if (!dir) print pre $0
            if (dir || $0 !~ /[*.][^\/]*$/) print pre $0 "/**"
        }'
}

# The top-level "ignores:" list of a .markdownlint-cli2.yaml.
#   cpf_ignore_markdownlint <file>          the entries
#   cpf_ignore_markdownlint <file> lines    "<first> <last>" line number of
#                                           the key and its value; nothing
#                                           when there is no such key
# Reads what people write: block lists (indented or not) and flow lists on
# one or several lines, plain and quoted entries, a quoted key, an anchor
# on the list, comments. Returns 3 for anything else (an alias, a nested
# value, a second key): the caller must stop, not go on with an empty list.
cpf_ignore_markdownlint() {
    [[ -f "$1" ]] || return 0
    awk -v MODE="${2:-entries}" -v SQ="'" '
        function bad() { failed = 1; exit 3 }
        function item(v) { out = out v "\n" }
        # Read one scalar from the start of s; the rest is left in REST.
        function scalar(s, flow,   q, i, c, v) {
            q = substr(s, 1, 1)
            v = ""
            if (q == SQ || q == "\"") {
                for (i = 2; i <= length(s); i++) {
                    c = substr(s, i, 1)
                    if (q == SQ && c == SQ) {
                        if (substr(s, i + 1, 1) != SQ) break
                        i++
                    } else if (q == "\"" && c == "\"") {
                        break
                    } else if (q == "\"" && c == "\\") {
                        i++
                        c = substr(s, i, 1)
                        if (c != "\"" && c != "\\" && c != "/") bad()
                    }
                    v = v c
                }
                if (i > length(s)) bad()
                REST = substr(s, i + 1)
                return v
            }
            if (index("&*!|>{}[]%@`,", q)) bad()
            for (i = 1; i <= length(s); i++) {
                c = substr(s, i, 1)
                if (flow && index(",[]{}", c)) break
                if (c == "#" && substr(s, i - 1, 1) ~ /[ \t]/) break
                if (c == ":" && substr(s, i + 1, 1) ~ /^[ \t]?$/) bad()
                v = v c
            }
            REST = substr(s, i)
            sub(/[ \t]+$/, "", v)
            return v
        }
        # Read a flow list from s, as far as this line goes.
        function flow_line(s) {
            while (1) {
                sub(/^[ \t]+/, "", s)
                if (s == "" || substr(s, 1, 1) == "#") return
                if (substr(s, 1, 1) == "]") {
                    s = substr(s, 2)
                    if (s !~ /^[ \t]*(#.*)?$/) bad()
                    state = "done"
                    last = NR
                    return
                }
                if (substr(s, 1, 1) == ",") {
                    if (!after) bad()
                    after = 0
                    s = substr(s, 2)
                    continue
                }
                if (after) bad()
                item(scalar(s, 1))
                after = 1
                s = REST
            }
        }
        { sub(/\r$/, "") }
        !content && !/^[ \t]*(#.*)?$/ && !/^(---|%)/ {
            content = 1
            # The whole document indented or in braces: the key is not at
            # the start of a line.
            if ($0 ~ /^[ \t{]/) bad()
        }
        state == "flow" { flow_line($0); next }
        state == "block" {
            if ($0 ~ /^[ \t]*(#.*)?$/) next
            if ($0 ~ /^[ \t]*-([ \t]|$)/) {
                s = $0
                sub(/^[ \t]*-[ \t]*/, "", s)
                if (s == "") bad()
                item(scalar(s, 0))
                if (REST !~ /^[ \t]*(#.*)?$/) bad()
                last = NR
                next
            }
            if ($0 ~ /^[ \t]/) bad()
            state = "done"
        }
        /^(ignores|"ignores")[ \t]*:([ \t]|$)/ || index($0, SQ "ignores" SQ ":") == 1 {
            if (first) bad()
            first = last = NR
            s = $0
            sub(/^[^:]*:[ \t]*/, "", s)
            if (s ~ /^&/) sub(/^&[^ \t]+[ \t]*/, "", s)
            if (s == "" || s ~ /^#/) { state = "block"; next }
            if (substr(s, 1, 1) != "[") bad()
            state = "flow"
            flow_line(substr(s, 2))
        }
        END {
            if (failed) exit 3
            if (state == "flow") exit 3
            if (MODE == "lines") {
                if (first) print first, last
            } else {
                printf "%s", out
            }
        }
    ' "$1"
}

# A markdownlint-cli2 config in another format than the .yaml cpf writes;
# prints its name, returns 1 when there is none.
cpf_other_markdownlint_config() {
    local f
    for f in .markdownlint-cli2.jsonc .markdownlint-cli2.cjs .markdownlint-cli2.mjs; do
        if [[ -e "$1/$f" ]]; then
            printf '%s\n' "$f"
            return 0
        fi
    done
    return 1
}
