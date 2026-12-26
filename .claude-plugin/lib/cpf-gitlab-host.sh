#!/usr/bin/env bash
# shellcheck shell=bash
# cpf-gitlab-host.sh -- add the cpf CI base to a .gitlab-ci.yml the project
# already has, and nothing that breaks it.
#
# An `include:` line alone is not enough. GitLab merges the base into the
# project's file, so what is already there can make the whole file invalid
# or leave cpf's jobs out of the pipelines that matter:
#   stages     the project's `stages:` replaces the base's: lint, test and
#              release must be in it. Without one, the base's replaces
#              GitLab's build, test, deploy, which the project's jobs may use.
#   workflow   rules that let no merge request pipeline or no pipeline of
#              the default branch run leave cpf's jobs out
#   job names  a job checks, commit-standards, summary or release is merged
#              with cpf's, key by key
#   image      the mise base names no image: cpf's jobs run in the default
#              image of the project's file when that is one of mise. If not,
#              they get one, written once: the mise image that a job of the
#              file names, or else cpf's.
#   default    a keyword at the top level and in `default:` is an error.
#              The base sets neither; the project's own file may.
#
# Usage:
#   cpf-gitlab-host.sh diff  <project_dir> <default|mise>
#       everything found, and the complete change as a unified diff.
#       Writes nothing.
#   cpf-gitlab-host.sh write <project_dir> <default|mise>
#       write that change
#   cpf-gitlab-host.sh image-diff|image-write <project_dir>
#       for a project whose installed base still sets `default: image:`
#       (alpha.10 to alpha.14), before upgrade replaces it: jobs of the
#       project that name no image lose that one. The change gives the
#       project's file the same default image.
#   cpf-gitlab-host.sh interruptible <project_dir>
#       for a project on the current feature level: names the jobs of its
#       file that keep GitLab from cancelling a merge request pipeline when a
#       newer commit is pushed. Writes nothing; prints nothing when there is
#       none.
#
# Exit codes: 0 done, or nothing to change (it says so); 1 the change
# cannot be made safely: every reason, and what to do by hand, is on
# stderr; nothing was written; 2 usage error.
#
# Plain awk, no YAML parser (the plugin depends on bash, git and jq only):
# a layout it does not understand is refused, not guessed.

set -euo pipefail

CPF_GH_LIB_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=cpf-project-dir.sh
# shellcheck disable=SC1091
source "$CPF_GH_LIB_DIR/cpf-project-dir.sh"
# shellcheck source=cpf-gitlab-yaml.sh
# shellcheck disable=SC1091
source "$CPF_GH_LIB_DIR/cpf-gitlab-yaml.sh"

usage() {
    echo "usage: cpf-gitlab-host.sh diff|write <project_dir> <default|mise> | image-diff|image-write|interruptible <project_dir>" >&2
    exit 2
}

say() { echo "cpf-gitlab-host.sh: $*" >&2; }

# awk functions: scalars, and what the rules: of a workflow or a job decide.
# shellcheck disable=SC2016  # awk, and GitLab variables
RULES_AWK='
    function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
    function unquote(s) {
        s = trim(s)
        if (s ~ /^".*"$/ || s ~ /^\047.*\047$/) s = substr(s, 2, length(s) - 2)
        return s
    }
    # --- workflow rules: T, F or ? (cannot tell) for one kind of pipeline ---
    # A value: "=text", "null", or "?".
    function value(t, kind) {
        t = trim(t)
        if (t == "null") return "null"
        if (t ~ /^"[^"]*"$/ || t ~ /^\047[^\047]*\047$/) return "=" substr(t, 2, length(t) - 2)
        if (t !~ /^[$][A-Za-z_][A-Za-z0-9_]*$/) return "?"
        t = substr(t, 2)
        if (t == "CI_PIPELINE_SOURCE") return kind == "mr" ? "=merge_request_event" : "=push"
        if (t == "CI_MERGE_REQUEST_IID" || t == "CI_MERGE_REQUEST_ID") return kind == "mr" ? "=1" : "null"
        if (t == "CI_COMMIT_BRANCH") return kind == "mr" ? "null" : (branch != "" ? "=" branch : "=\001default")
        if (t == "CI_DEFAULT_BRANCH") return branch != "" ? "=" branch : "=\001default"
        if (t == "CI_COMMIT_TAG") return "null"
        return "?"
    }
    function atom(a, kind,   op, l, r) {
        a = trim(a)
        if (a ~ /^[$][A-Za-z_][A-Za-z0-9_]*$/) {
            l = value(a, kind)
            return l == "?" ? "?" : (l == "null" || l == "=") ? "F" : "T"
        }
        if (!match(a, /==|!=|=~|!~/)) return "?"
        op = substr(a, RSTART, 2)
        l = value(substr(a, 1, RSTART - 1), kind)
        r = trim(substr(a, RSTART + 2))
        if (l == "?") return "?"
        if (op == "=~" || op == "!~") return l != "null" ? "?" : (op == "=~" ? "F" : "T")
        r = value(r, kind)
        if (r == "?") return "?"
        # The name of the default branch is not known: only equal to itself.
        if (l != r && (l == "=\001default" || r == "=\001default") && l != "null" && r != "null") return "?"
        if (op == "==") return l == r ? "T" : "F"
        return l == r ? "F" : "T"
    }
    function expression(e, kind,   ors, ands, no, na, x, y, one, all) {
        no = split(e, ors, /[|][|]/)
        one = "F"
        for (x = 1; x <= no; x++) {
            na = split(ors[x], ands, /&&/)
            all = "T"
            for (y = 1; y <= na; y++) {
                r1 = atom(ands[y], kind)
                if (r1 == "F") all = "F"
                else if (r1 == "?" && all == "T") all = "?"
            }
            if (all == "T") return "T"
            if (all == "?") one = "?"
        }
        return one
    }
    # yes, no or ?; before = the rule in front of which one is missing (0:
    # at the end of the list).
    function runs(kind,   x, v, maybe) {
        before = 0
        for (x = 1; x <= nr; x++) {
            v = R_if[x] == "" ? "T" : expression(R_if[x], kind)
            if (v == "T" && R_other[x]) v = "?"
            if (v == "T" && R_when[x] != "never") { decided = x; return "yes" }
            if (v == "T") { before = x; break }
            # A guard ("never" for a commit message, for example) is the
            # choice of the project; what comes after it counts.
            if (v == "?" && R_when[x] != "never") maybe = 1
        }
        return maybe ? "?" : "no"
    }
    function read_rules(i, last,   j, k, line, ind, item, rest, key) {
        # i: the line of "rules:", below workflow: or a job
        nr = 0
        match(L[i], /^[ \t]*/)
        ind = RLENGTH
        rest = uncomment(L[i])
        sub(/^[^:]*:[ \t]*/, "", rest)
        if (trim(rest) != "") return 0
        item = -1
        rules_end = i
        for (j = i + 1; j <= last; j++) {
            if (!is_content(L[j])) continue
            line = uncomment(L[j])
            match(line, /^[ \t]*/)
            k = RLENGTH
            if (k < ind || (k == ind && line !~ /^[ \t]*-([ \t]|$)/)) break
            rules_end = j
            line = substr(line, k + 1)
            if (item < 0) item = k
            if (k == item) {
                if (line !~ /^-[ \t]+[a-z_]+[ \t]*:/) return 0
                nr++
                R_line[nr] = j
                R_if[nr] = ""
                R_when[nr] = ""
                R_other[nr] = 0
                match(line, /^-[ \t]+/)
                keycol = k + RLENGTH
                line = substr(line, RLENGTH + 1)
            } else if (k != keycol) {
                continue # below changes:, variables:, ...
            }
            key = line
            sub(/[ \t]*:.*$/, "", key)
            sub(/^[^:]*:[ \t]*/, "", line)
            if (key == "if") {
                line = unquote(line)
                if (line == "" || line ~ /^[>|*&!]/) line = "?"
                R_if[nr] = line
            } else if (key == "when") {
                R_when[nr] = unquote(line)
            } else if (key == "changes" || key == "exists") {
                R_other[nr] = 1
            }
        }
        rule_indent = item < 0 ? ind + 2 : item
        return nr > 0
    }
'

# The awk programs print "note: ..." and "problem: ..." lines, a line
# "==text==", and the new file.
# shellcheck disable=SC2016  # awk, and GitLab variables
MERGE_AWK='
    function problem(s) { print "problem: " s; bad = 1 }
    function note(s) { print "note: " s }

    function add_before(i, text) { before_line[i] = before_line[i] text eol "\n" }
    function add_after(i, text) { after_line[i] = after_line[i] text eol "\n" }
    function spaces(n1,   s) { s = ""; while (length(s) < n1) s = s " "; return s }

    { L[++n] = $0 }
    END {
        eol = (L[1] ~ /\r$/) ? "\r" : ""
        first = 1
        for (i = 1; i <= n; i++) if (L[i] ~ /^---([ \t\r]|$)/) first = i + 1
        if (L[1] ~ /^\357\273\277/) problem("it starts with a byte order mark; save it without one")
        for (i = first; i <= n; i++) {
            if (L[i] ~ /^[ \t]*\t/) { problem("line " i " is indented with a tab"); break }
        }
        for (i = first; i <= n; i++) {
            if (!is_content(L[i])) continue
            if (!started && L[i] ~ /^[ \t]/) { problem("the file is indented as a whole"); break }
            started = 1
            if (L[i] ~ /^[{[]/) { problem("the file is written in flow style"); break }
            if (L[i] ~ /^<</) note("it merges an anchor at the top level; cpf does not see what that sets")
            key = L[i]
            if (L[i] ~ /^["\047A-Za-z_.][^:]*:([ \t\r]|$)/) {
                sub(/:([ \t\r].*)?$/, "", key)
                key = unquote(key)
                if (key in at) problem("it has more than one top-level " key ":")
                at[key] = i
                stop[key] = block_end(i)
                order[++nkeys] = key
            }
        }
        if ("types" in at) problem("it uses types:, the old name of stages:; rename it")

        # --- jobs with the names of cpf jobs
        split("checks commit-standards summary release", own, " ")
        for (x = 1; x <= 4; x++) {
            if (own[x] in at)
                problem("it has a job \"" own[x] "\"; cpf has one of that name, and GitLab would mix the two. Rename yours (and what needs:, dependencies:, extends: or !reference say about it)")
        }

        # --- the same keyword twice
        split("image services cache before_script after_script", kw, " ")
        for (x = 1; x <= 5; x++) {
            if (!(kw[x] in at) || !("default" in at)) continue
            for (i = at["default"]; i <= stop["default"]; i++) {
                if (uncomment(L[i]) ~ ("^([ \t]+|default[ \t]*:[ \t]*[{].*)[\"\047]?" kw[x] "[\"\047]?[ \t]*:")) {
                    problem(kw[x] ": is at the top level and in default:; GitLab rejects the file for that already. Keep one of them")
                    break
                }
            }
        }

        # --- stages
        others = 0
        if (!("stages" in at)) {
            for (i = first; i <= n; i++) {
                line = uncomment(L[i])
                if (line !~ /^[ \t]+["\047]?stage["\047]?[ \t]*:/) continue
                sub(/^[^:]*:/, "", line)
                line = unquote(line)
                if (line == "build" || line == "deploy") defaults = 1
                else if (line !~ /^(lint|test|release|[.]pre|[.]post)$/) unknown_stage = line
            }
            if (unknown_stage != "") {
                note("it has no stages:, but a job uses the stage \"" unknown_stage "\", which must come from another include. The last include with a stages: list wins: that list needs lint, test and release")
            } else if (defaults) {
                note("without stages: its jobs use the stages build, test and deploy of GitLab, which the base replaces: a complete list is added")
                new_stages = "stages: [lint, build, test, deploy, release]"
            }
        } else {
            i = at["stages"]
            line = uncomment(L[i])
            sub(/^[^:]*:[ \t]*/, "", line)
            line = trim(line)
            ns = 0
            if (line ~ /^\[.*\]$/) {
                flow = 1
                ns = split(substr(line, 2, length(line) - 2), S, ",")
                for (x = 1; x <= ns; x++) S[x] = unquote(S[x])
                if (ns > 0 && S[ns] == "") ns--
            } else if (line == "") {
                for (j = i + 1; j <= stop["stages"]; j++) {
                    if (!is_content(L[j])) continue
                    line = uncomment(L[j])
                    if (line !~ /^[ \t]*-[ \t]+[^ \t]/ || line ~ /^[ \t]*-[ \t]+[*!&{[]/) { ns = -1; break }
                    S_line[++ns] = j
                    match(line, /^[ \t]*-[ \t]+/)
                    S_pre = substr(line, 1, RLENGTH)
                    S[ns] = unquote(substr(line, RLENGTH + 1))
                }
            } else ns = -1
            if (ns < 1) {
                problem("its stages: is not a plain list, so cpf cannot tell whether lint, test and release are in it")
            } else {
                for (x = 1; x <= ns; x++) pos[S[x]] = x
                if (("lint" in pos) && ("test" in pos) && pos["test"] < pos["lint"])
                    problem("in its stages: test comes before lint; the summary job in test needs the jobs in lint, so lint must come first")
                miss = ""
                for (x = 1; x <= 3; x++) {
                    split("lint test release", need, " ")
                    if (!(need[x] in pos)) miss = miss (miss == "" ? "" : ", ") need[x]
                }
                if (miss != "") note("its stages: replaces the one of the base and lacks " miss ": added")
                # lint first, test right after lint, release last.
                if (flow && miss != "") {
                    out = ""
                    if (!("lint" in pos)) { out = "lint"; if (!("test" in pos)) out = out ", test" }
                    for (x = 1; x <= ns; x++) {
                        out = out (out == "" ? "" : ", ") S[x]
                        if (S[x] == "lint" && !("test" in pos)) out = out ", test"
                    }
                    if (!("release" in pos)) out = out ", release"
                    tail = L[i]
                    sub(/\r$/, "", tail)
                    comment = match(tail, /[ \t]#.*$/) ? substr(tail, RSTART) : ""
                    L[i] = "stages: [" out "]" comment eol
                } else if (miss != "") {
                    if (!("lint" in pos)) add_before(S_line[1], S_pre "lint")
                    if (!("test" in pos)) {
                        if ("lint" in pos) add_after(S_line[pos["lint"]], S_pre "test")
                        else add_before(S_line[1], S_pre "test")
                    }
                    if (!("release" in pos)) add_after(S_line[ns], S_pre "release")
                }
            }
        }

        # --- workflow rules
        if ("workflow" in at) {
            readable = 0
            has_rules = 0
            for (i = at["workflow"]; i <= stop["workflow"]; i++) {
                line = uncomment(L[i])
                if (line ~ /["\047 \t{]rules["\047]?[ \t]*:/) {
                    has_rules = 1
                    if (line ~ /^[ \t]+rules[ \t]*:/) readable = read_rules(i, stop["workflow"])
                    break
                }
            }
            rest = uncomment(L[at["workflow"]])
            sub(/^[^:]*:[ \t]*/, "", rest)
            if (rest != "" && !has_rules) readable = 0
            if (has_rules || rest != "") {
                mr = readable ? runs("mr") : "?"
                mr_before = before
                br = readable ? runs("branch") : "?"
                br_before = before
                if (mr == "?" || br == "?")
                    note("cpf cannot tell from its workflow: rules whether " (mr == "?" ? "merge request pipelines" : "") (mr == "?" && br == "?" ? " and " : "") (br == "?" ? "pipelines of the default branch" : "") " run. Both must: otherwise the cpf jobs never start")
                if (mr == "no") {
                    note("its workflow: rules let no merge request pipeline run, so cpf would check no merge request: a rule is added")
                    add_rule(mr_before, "$CI_MERGE_REQUEST_IID")
                    note("a push to a branch with an open merge request may then start two pipelines, one for the branch and one for the merge request")
                }
                if (br == "no") {
                    note("its workflow: rules let no pipeline of the default branch run: a rule is added")
                    add_rule(br_before, "$CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH")
                }
            }
        }

        # --- jobs that a merge request pipeline leaves out
        only_branch = ""
        for (x = 1; x <= nkeys; x++) {
            key = order[x]
            if (is_reserved(key) || key ~ /^[.]/) continue
            has = 0
            job = 0
            for (i = at[key]; i <= stop[key]; i++) {
                if (L[i] ~ /^[ \t]+["\047]?(script|trigger|run|extends)["\047]?[ \t]*:/) job = 1
                if (L[i] ~ /^[ \t]+["\047]?(rules|only|except|extends|<<)["\047]?[ \t]*:/) has = 1
            }
            if (job && !has) only_branch = only_branch (only_branch == "" ? "" : ", ") key
        }
        if (only_branch != "")
            note("these jobs have no rules:, so GitLab leaves them out of merge request pipelines, and \"Pipelines must succeed\" looks at the merge request pipeline: " only_branch ". To make a merge request wait for them, give them the rule \"if: $CI_MERGE_REQUEST_IID\" (and the ones they need besides)")

        # --- the image of the mise base
        if (variant == "mise") {
            has_image = default_image()
            if (is_mise(has_image)) {
                if (!is_mise_debian(has_image) || image_value(has_image) !~ /@sha256:/)
                    note("the cpf jobs run in its default image, " has_image ". It must have mise, bash, git and curl (a jdxcode/mise *-debian image, or a copy of one), and should be pinned by tag and digest")
            } else {
                own_image = job_mise_image()
                if (own_image != "") {
                    img = own_image
                    note("the mise base names no image: the cpf jobs get the mise image that a job of this file names, your jobs keep theirs")
                } else note("the mise base names no image: the cpf jobs get a pinned jdxcode/mise image, your jobs keep theirs")
                if (has_image != "" && own_image == "")
                    note("if its default image, " has_image ", has mise, bash, git and curl, the .cpf-mise-image block and the four jobs that extend it are not needed: remove them")
                tail_text = eol "\n# The cpf jobs take every tool from the mise config: they need an image" eol "\n# with mise, bash, git and curl, pinned by tag and digest." eol "\n.cpf-mise-image:" eol "\n  image: " img eol "\n"
                for (x = 1; x <= 4; x++) tail_text = tail_text eol "\n" own[x] ":" eol "\n  extends: .cpf-mise-image" eol "\n"
            }
        }

        # --- the include, in front of the others: what they set goes first
        entry = "- local: /" base
        if (!("include" in at)) {
            top_text = "include:" eol "\n  " entry eol "\n" eol "\n"
            if (new_stages != "") top_text = top_text new_stages eol "\n" eol "\n"
        } else {
            i = at["include"]
            line = uncomment(L[i])
            sub(/^[^:]*:[ \t]*/, "", line)
            line = trim(line)
            note("it includes other files, which cpf does not look into: their stages:, workflow: and job names count too")
            if (line == "") {
                for (j = i + 1; j <= stop["include"]; j++) if (is_content(L[j])) break
                if (j > stop["include"]) {
                    add_after(i, "  " entry)
                } else if (L[j] ~ /^[ \t]*-([ \t]|$)/) {
                    match(L[j], /^[ \t]*/)
                    add_before(j, substr(L[j], 1, RLENGTH) entry)
                } else if (L[j] ~ /^[ \t]+[a-z]+[ \t]*:/) {
                    # One mapping: it becomes the second item of a list.
                    match(L[j], /^[ \t]*/)
                    add_before(j, substr(L[j], 1, RLENGTH) entry)
                    L[j] = substr(L[j], 1, RLENGTH) "- " substr(L[j], RLENGTH + 1)
                    for (m = j + 1; m <= stop["include"]; m++)
                        if (L[m] !~ /^[ \t\r]*$/) L[m] = "  " L[m]
                } else problem("its include: is written in a way cpf does not change")
            } else if (line ~ /^\[.*\]$/) {
                match(L[i], /\[/)
                L[i] = substr(L[i], 1, RSTART) "{ local: /" base " }, " substr(L[i], RSTART + 1)
            } else if (line ~ /^["\047A-Za-z\/][^{[]*$/) {
                L[i] = "include:" eol "\n  " entry eol "\n  - " line eol
            } else problem("its include: is written in a way cpf does not change")
            if (new_stages != "") add_after(stop["include"], eol "\n" new_stages)
        }

        print "==text=="
        for (i = 1; i <= n; i++) {
            if (i == first) printf "%s", top_text
            printf "%s", before_line[i]
            print L[i]
            printf "%s", after_line[i]
        }
        if (first > n) printf "%s", top_text
        printf "%s", tail_text
    }
    function add_rule(x, text) {
        if (x) add_before(R_line[x], spaces(rule_indent) "- if: " text)
        else add_after(rules_end, spaces(rule_indent) "- if: " text)
    }
'

# awk functions: where a job gets a key from, itself or through extends: and
# anchors.
# shellcheck disable=SC2016  # awk
RESOLVE_AWK='
    # The key of a top-level line ("" for none); a job name can hold a colon.
    function top_key(s) {
        if (s !~ /^[^ \t\r#{}[-]/ || !match(s, /:([ \t\r]|$)/)) return ""
        return unquote(substr(s, 1, RSTART - 1))
    }
    # The keys of the block of top-level key k into K[k, name] = line.
    function read_block(k,   j, line, ind, name) {
        ind = -1
        for (j = at[k] + 1; j <= stop[k]; j++) {
            if (!is_content(L[j])) continue
            line = uncomment(L[j])
            match(line, /^[ \t]*/)
            if (ind < 0) ind = RLENGTH
            if (RLENGTH != ind) continue
            line = substr(line, ind + 1)
            if (line !~ /^["\047]?[a-z_<]+["\047]?[ \t]*:/) continue
            name = line
            sub(/[ \t]*:.*$/, "", name)
            name = unquote(name)
            if (name == "<<" && (k, name) in K) twice[k] = 1
            K[k, name] = j
        }
    }
    function rest_of(j,   line) {
        line = uncomment(L[j])
        sub(/^[^:]*:[ \t]*/, "", line)
        return line
    }
    # The value of a key as a list: a scalar, [a, b], or one item per line.
    # "?" for what goes on over several lines.
    function items(k, name,   j, m, line, ind, list) {
        list = ""
        if ((k, name) in K) {
            j = K[k, name]
            list = rest_of(j)
            if (list ~ /^\[/ && list !~ /\]/) return "?"
            match(L[j], /^[ \t]*/)
            ind = RLENGTH
            for (m = j + 1; list == "" || m > j + 1; m++) {
                if (m > stop[k]) break
                if (!is_content(L[m])) continue
                line = uncomment(L[m])
                match(line, /^[ \t]*/)
                if (RLENGTH < ind || line !~ /^[ \t]*-[ \t]/) break
                sub(/^[ \t]*-[ \t]+/, "", line)
                list = list "," line
            }
        }
        return list
    }
    # The blocks that k takes keys from, last one first, into P[k, 1..].
    function parents(k,   m, list, a, x) {
        if (k in NP) return NP[k]
        NP[k] = 0
        list = items(k, "extends") "," items(k, "<<") (k in twice ? ",?" : "")
        gsub(/[][ \t"\047]/, "", list)
        m = split(list, a, ",")
        for (x = m; x >= 1; x--) if (a[x] != "") P[k, ++NP[k]] = a[x]
        return NP[k]
    }
    # The block that sets one of the names (a|b|c) for k: k itself, or what it
    # extends. "" for none, "?" when that is not in this file.
    function setter(k, names, depth,   a, x, np, r, p) {
        if (depth > 9) return "?"
        np = split(names, a, "|")
        for (x = 1; x <= np; x++) if ((k, a[x]) in K) return k
        np = parents(k)
        for (x = 1; x <= np; x++) {
            p = P[k, x]
            if (p ~ /^[*]/) p = (substr(p, 2) in anchor) ? anchor[substr(p, 2)] : "?"
            r = (p in at) ? setter(p, names, depth + 1) : "?"
            if (r != "") return r
        }
        return ""
    }
    # Every top-level block of L[1..n], for the functions above.
    function read_file(   i, x, key) {
        for (i = 1; i <= n; i++) {
            key = top_key(L[i])
            if (key == "") continue
            at[key] = i
            stop[key] = block_end(i)
            order[++nkeys] = key
            if (match(uncomment(L[i]), /:[ \t]+&[^ \t]+/)) {
                key = substr(L[i], RSTART, RLENGTH)
                sub(/^.*&/, "", key)
                anchor[key] = order[nkeys]
            }
        }
        for (x = 1; x <= nkeys; x++) read_block(order[x])
    }
'

# The jobs of the host file that name no image; then the text with a
# default image. Refuses what it cannot change.
# shellcheck disable=SC2016  # awk
IMAGE_AWK='
    { L[++n] = $0 }
    END {
        eol = (L[1] ~ /\r$/) ? "\r" : ""
        read_file()
        for (i = 1; i <= n; i++) {
            key = top_key(L[i])
            if (key == "") continue
            last = block_end(i)
            if (key == "image") has = 1
            if (key == "include") inc = last
            if (key == "default") { def = i; def_end = last }
            if (is_reserved(key) || key ~ /^([.]|checks$|commit-standards$|summary$|release$)/) continue
            line = uncomment(L[i])
            match(line, /:([ \t\r]|$)/)
            line = substr(line, RSTART + 1)
            # A job on one line, or an alias of one.
            if (line ~ /^[ \t]*[{*]/) from = line ~ /(^|[ \t{,])["\047]?(image|trigger)["\047]?[ \t]*:/ ? key : "?"
            else if (setter(key, "script|run|extends|<<", 0) == "") continue
            else from = setter(key, "image|trigger", 0)
            if (from == "") jobs = jobs (jobs == "" ? "" : ", ") key
            if (from == "?") unsure = unsure (unsure == "" ? "" : ", ") key
        }
        if (def) {
            rest = uncomment(L[def])
            sub(/^[^:]*:[ \t]*/, "", rest)
            for (j = def; j <= def_end; j++) if (uncomment(L[j]) ~ /(^|[ \t{,])["\047]?image["\047]?[ \t]*:/) has = 1
            ind = ""
            for (j = def + 1; j <= def_end; j++) {
                if (!is_content(L[j])) continue
                match(L[j], /^[ \t]*/)
                ind = substr(L[j], 1, RLENGTH)
                child = substr(L[j], RLENGTH + 1)
                break
            }
            if (rest != "" || (ind != "" && child !~ /^["\047]?[A-Za-z_]+["\047]?[ \t]*:/)) unclear = 1
            if (ind == "") ind = "  "
        }
        if (has || jobs unsure == "") { print "nothing"; exit }
        if (unsure != "") print (jobs == "" ? "problem" : "note") ": cpf cannot tell whether these jobs name an image, they take settings from another file, or are written in a way cpf does not follow: " unsure ". The new CI base no longer sets a default image (it was `" img "`): give them one if they have none"
        if (jobs == "") { print "==text=="; exit }
        print "note: the new CI base no longer sets a default image. These jobs name none and ran in that one: " jobs
        if (unclear || !inc) print "problem: cpf cannot add it safely; add `default: image: " img "`, or an image: to those jobs"
        print "==text=="
        for (i = 1; i <= n; i++) {
            print L[i]
            if (def && i == def) print ind "image: " img eol
            if (!def && i == inc) {
                print eol
                print "default:" eol
                print "  image: " img eol
                if (i < n && L[i + 1] !~ /^[ \t\r]*$/) print eol
            }
        }
    }
'

# Which jobs of the file keep a merge request pipeline from being cancelled:
# GitLab cancels it (auto_cancel: on_new_commit: conservative, the default)
# only while no job that is not interruptible has started. Trigger jobs do not
# count, nor do jobs a merge request pipeline leaves out or that wait for a
# click. "?": an extends: or an anchor leads out of the file.
# shellcheck disable=SC2016  # awk
INTERRUPTIBLE_AWK='
    { L[++n] = $0 }
    END {
        read_file()
        # The project has decided about it, for the whole pipeline.
        if ("workflow" in at)
            for (i = at["workflow"]; i <= stop["workflow"]; i++)
                if (uncomment(L[i]) ~ /on_new_commit["\047]?[ \t]*:[ \t]*["\047]?(interruptible|none)/) exit
        if (("default", "interruptible") in K && rest_of(K["default", "interruptible"]) ~ /^true/) all = 1
        for (x = 1; x <= nkeys; x++) {
            key = order[x]
            if (is_reserved(key) || key ~ /^([.]|checks$|commit-standards$|summary$|release$)/) continue
            if (setter(key, "trigger", 0) != "" && setter(key, "trigger", 0) != "?") continue
            if (setter(key, "script|run|extends", 0) == "") continue
            # Is it in a merge request pipeline, and does it start by itself?
            unsure = 0
            from = setter(key, "rules|only|except", 0)
            if (from == "") continue
            if (from == "?") unsure = 1
            else if ((from, "rules") in K) {
                i = K[from, "rules"]
                decided = 0
                if (read_rules(i, stop[from])) {
                    r = runs("mr")
                    if (r == "no") continue
                    if (r == "yes" && R_when[decided] == "manual") continue
                }
                yes = 0
                for (; i <= stop[from]; i++) if (uncomment(L[i]) ~ /^[ \t-]+interruptible[ \t]*:[ \t]*true/) yes = 1
                if (yes) continue
            } else {
                mr = 0
                if ((from, "only") in K)
                    for (i = K[from, "only"]; i <= stop[from]; i++) if (uncomment(L[i]) ~ /merge_requests/) mr = 1
                if (!mr) continue
            }
            from = setter(key, "when", 0)
            if (from != "" && from != "?" && rest_of(K[from, "when"]) ~ /^["\047]?manual/) continue
            from = setter(key, "interruptible", 0)
            if (from == "?") unsure = 1
            else if (from != "" ? rest_of(K[from, "interruptible"]) ~ /^true/ : all) continue
            jobs = jobs (jobs == "" ? "" : ", ") key (unsure ? " (?)" : "")
        }
        print jobs
    }
'

HOST=""
TEXT=""
# compute <awk program> <awk -v options...>: messages to stderr, the new
# file in TEXT. Returns 1 on a problem.
compute() {
    local prog="$1" out messages
    shift
    out="$(LC_ALL=C awk "$@" "$CPF_GITLAB_AWK$RULES_AWK$prog" "$HOST" && echo x)" || {
        say "cannot read $HOST"
        return 1
    }
    out="${out%x}"
    [[ "$out" == *"==text=="* ]] || return 0
    messages="${out%%"==text=="*}"
    TEXT="${out#*"==text=="$'\n'}"
    if [[ -n "$messages" ]]; then
        sed -e 's/^problem: /  - PROBLEM: /' -e 's/^note: /  - /' <<<"${messages%$'\n'}" >&2
    fi
    ! grep -q '^problem: ' <<<"$messages"
}

finish() { # <diff|write>
    if [[ "$1" == diff ]]; then
        printf '%s' "$TEXT" | diff -u "$HOST" - || [[ $? -eq 1 ]]
        return
    fi
    if ! cpf_file_in_project "$DIR" .gitlab-ci.yml; then
        say "$HOST is a symlink or not inside the project; not written"
        exit 1
    fi
    printf '%s' "$TEXT" >"$HOST"
    say "$HOST changed"
}

includes_base() {
    local code
    code="$(grep -vE '^[[:space:]]*#' "$HOST" || true)"
    grep -qE '(^|[^A-Za-z0-9_.-])ci/gitlab/gitlab-ci-base(\.mise)?\.yml' <<<"$code"
}

[[ $# -ge 2 ]] || usage
CMD="$1"
case "$CMD" in
    diff | write)
        [[ $# -eq 3 ]] || usage
        case "$3" in default | mise) ;; *) usage ;; esac
        ;;
    image-diff | image-write | interruptible) [[ $# -eq 2 ]] || usage ;;
    *) usage ;;
esac
cpf_require_project_dir cpf-gitlab-host.sh "$2" || exit 2
DIR="$(cd -P -- "$2" && pwd -P)"
HOST="$DIR/.gitlab-ci.yml"
if [[ ! -f "$HOST" ]]; then
    [[ "$CMD" != interruptible ]] || exit 0
    say "no .gitlab-ci.yml in the project: nothing to change"
    exit 0
fi
variant() { "${BASH:-bash}" "$CPF_GH_LIB_DIR/cpf-gitlab-variant.sh" "$@"; }

case "$CMD" in
    diff | write)
        if includes_base; then
            say "it already includes the cpf base: nothing to add"
            exit 0
        fi
        # Without asking anybody: only to read rules such as
        # $CI_COMMIT_BRANCH == "main".
        branch="$(git -C "$DIR" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null || true)"
        echo "What cpf found in .gitlab-ci.yml:" >&2
        if ! compute "$MERGE_AWK" -v variant="$3" -v base="$(variant base "$3")" \
            -v img="$(variant image)" -v branch="${branch#origin/}"; then
            say "nothing was changed. Solve the problems above, then run this again; or add the include (/$(variant base "$3")) by hand and check the result with the pipeline editor's validation"
            exit 1
        fi
        finish "$CMD"
        # What the mise config lacks: the cpf jobs would fail without it.
        if [[ "$3" == mise ]]; then variant tools "$DIR" >&2 || true; fi
        ;;
    interruptible)
        includes_base || exit 0
        base="$DIR/$(variant base "$(variant active "$DIR")")"
        grep -qs '^# Feature level: current' "$base" || exit 0
        jobs="$(LC_ALL=C awk "$CPF_GITLAB_AWK$RULES_AWK$RESOLVE_AWK$INTERRUPTIBLE_AWK" "$HOST")"
        [[ -n "$jobs" ]] || exit 0
        echo "These jobs of .gitlab-ci.yml are not interruptible: $jobs. Once one of them has started, a newer push does not cancel the merge request pipeline any more: it runs to the end. No check is lost, only runner time. If a job may be stopped halfway (a deployment may not), add \"interruptible: true\" to its rule for merge requests."
        if [[ "$jobs" == *"(?)"* ]]; then
            echo "(?): it takes settings from another file, or in a way that cpf does not follow."
        fi
        ;;
    *)
        installed="$DIR/$(variant base default)"
        image=""
        if [[ "$(variant active "$DIR")" == mise ]]; then
            say "the project is on the mise base, whose image .gitlab-ci.yml names itself: nothing to change"
            exit 0
        fi
        if ! includes_base; then
            say "$HOST does not include the cpf base, so none of its jobs gets an image from there: nothing to change"
            exit 0
        fi
        if [[ -f "$installed" ]]; then
            image="$(awk '/^default:/ { on = 1; next } /^[^ #]/ { on = 0 } on && /^  image: / { print $2 }' "$installed")"
        fi
        if [[ -z "$image" ]]; then
            say "the installed base sets no default image: nothing to change"
            exit 0
        fi
        if ! compute "$RESOLVE_AWK$IMAGE_AWK" -v img="$image"; then
            exit 1
        fi
        if [[ -z "$TEXT" ]]; then
            say "every job names its image, or the file has a default: nothing to change"
            exit 0
        fi
        finish "${CMD#image-}"
        ;;
esac
