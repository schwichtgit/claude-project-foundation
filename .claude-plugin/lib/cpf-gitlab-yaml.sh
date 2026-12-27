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
    # --- images: the text of an image: value as the file has it, "" for none
    # The scalar at the front of s: without anchor, quotes, blanks.
    function scalar(s) {
        sub(/^[ \t]+/, "", s)
        sub(/^&[^ \t]+[ \t]*/, "", s)
        sub(/[ \t]+$/, "", s)
        if (s ~ /^"[^"]*"/ || s ~ /^\047[^\047]*\047/)
            return substr(s, 2, index(substr(s, 2), substr(s, 1, 1)) - 1)
        return s
    }
    # The image that the key in line j names: a scalar, or the name: of a
    # mapping on the same line or below it, up to line last.
    function image_at(j, last,   line, ind, k) {
        line = uncomment(L[j])
        match(line, /^[ \t]*/)
        ind = RLENGTH
        match(line, /(^|[ \t{,"\047])image["\047]?[ \t]*:/)
        line = substr(line, RSTART + RLENGTH)
        sub(/^[ \t]*(&[^ \t]+[ \t]*)?/, "", line)
        if (line ~ /^[{]/) {
            if (!match(line, /[{, \t"\047]name["\047]?[ \t]*:/)) return ""
            line = substr(line, RSTART + RLENGTH)
        }
        if (line != "") {
            if (line !~ /^[ \t]*["\047]/) sub(/[,}].*$/, "", line)
            else sub(/["\047][ \t]*[,}].*$/, "&", line)
            return scalar(line)
        }
        for (k = j + 1; k <= last; k++) {
            if (!is_content(L[k])) continue
            line = uncomment(L[k])
            match(line, /^[ \t]*/)
            if (RLENGTH <= ind) break
            if (substr(line, RLENGTH + 1) ~ /^["\047]?name["\047]?[ \t]*:/) {
                sub(/^[^:]*:/, "", line)
                return scalar(line)
            }
        }
        return ""
    }
    # What an image text stands for: an alias of an anchor in this file, or a
    # variable that its top-level variables: sets.
    function image_value(v,   k, line, name, on) {
        if (v ~ /^[*]/) {
            name = substr(v, 2)
            for (k = 1; k <= n; k++) {
                line = uncomment(L[k])
                if (match(line, "&" name "[ \t]+")) return scalar(substr(line, RSTART + RLENGTH))
            }
        } else if (v ~ /^[$]([{][A-Za-z0-9_]+[}]|[A-Za-z0-9_]+)$/) {
            name = v
            gsub(/[${}]/, "", name)
            for (k = 1; k <= n; k++) {
                line = uncomment(L[k])
                if (line ~ /^[^ \t]/) on = is_key(line, "variables")
                if (on && line ~ ("^[ \t]+[\"\047]?" name "[\"\047]?[ \t]*:[ \t]*[^ \t]")) {
                    sub(/^[^:]*:/, "", line)
                    return scalar(line)
                }
            }
        }
        return v
    }
    # Does the text name an image of mise, from any registry?
    function is_mise(v) { return image_value(v) ~ /(^|\/)mise([:@]|$)/ }
    # One that the cpf jobs can run in: with bash, git and curl.
    function is_mise_debian(v) { return is_mise(v) && image_value(v) ~ /-debian/ }
    # The default image of the file (image:, default: image:).
    function default_image(   i, j, last, line) {
        for (i = 1; i <= n; i++) {
            if (is_key(L[i], "image")) return image_at(i, block_end(i))
            if (!is_key(L[i], "default")) continue
            last = block_end(i)
            for (j = i; j <= last; j++) {
                line = uncomment(L[j])
                if (line ~ /^([ \t]+|default["\047]?[ \t]*:[ \t]*[{](.*[ \t,])?)["\047]?image["\047]?[ \t]*:/) return image_at(j, last)
            }
        }
        return ""
    }
    # The first mise image that a job of the file names, so that a project
    # has one mise version to bump and not two.
    function job_mise_image(   i, j, last, v) {
        for (i = 1; i <= n; i++) {
            if (L[i] !~ /^["\047A-Za-z_.][^:]*:([ \t\r]|$)/) continue
            last = block_end(i)
            for (j = i + 1; j <= last; j++) {
                if (uncomment(L[j]) !~ /^[ \t]+["\047]?image["\047]?[ \t]*:/) continue
                v = image_at(j, last)
                # An alias stays inside its file, but the text is clearer.
                if (is_mise_debian(v)) return v ~ /^[*]/ ? image_value(v) : v
            }
        }
        return ""
    }
'
