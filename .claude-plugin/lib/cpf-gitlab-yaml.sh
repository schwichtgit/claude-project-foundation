# shellcheck shell=bash
# cpf-gitlab-yaml.sh -- awk functions to find one's way in a .gitlab-ci.yml.
# Sourced by cpf-gitlab-variant.sh and cpf-gitlab-host.sh, never executed.
#
# They rely on one YAML rule: a line that starts in column 0 and is not a
# comment, a list item ("- "), or a closing bracket starts the next
# top-level key. So a top-level block ends there, whatever its layout, and
# new keys are safe right after the last content line of the block. The
# lines of the file are in L[1..n].

# shellcheck disable=SC2034,SC2016  # read by the sourcing script; awk
CPF_GITLAB_AWK='
    function is_key(line, key) {
        return line ~ ("^[\"\047]?" key "[\"\047]?[ \t]*:([ \t\r]|$)")
    }
    function is_content(line) { return line !~ /^[ \t\r]*(#|$)/ }
    # Last content line of the top-level block that starts at line i.
    function block_end(i,   j, last) {
        last = i
        for (j = i + 1; j <= n; j++) {
            if (L[j] ~ /^[^] \t\r#}-]/ || L[j] ~ /^-[^ \t\r]/) break
            if (is_content(L[j])) last = j
        }
        return last
    }
    function uncomment(line) {
        if (line ~ /^[ \t]*#/) return ""
        sub(/[ \t]#.*$/, "", line)
        sub(/\r$/, "", line)
        return line
    }
    # Top-level keywords; everything else is a job.
    function is_reserved(key) {
        return key ~ /^(default|include|stages|types|variables|workflow|image|services|cache|before_script|after_script|spec|<<)$/
    }
'
