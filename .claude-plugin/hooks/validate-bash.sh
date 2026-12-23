#!/bin/bash
set -euo pipefail

# PreToolUse hook for Bash commands.
# Reads JSON from stdin, parses .tool_input.command, blocks destructive
# patterns. Exit 0 = allow, exit 2 = block (reason on stderr).
#
# Failure policy:
#   - Input that cannot be read (no jq, malformed JSON, empty command)
#     is allowed: there is no command to judge.
#   - Once a command has been read, any internal error blocks it
#     ("cpf: validate-bash internal error; blocking (line N)").
#
# git checks (push --force, reset --hard, clean -f, checkout ., restore .)
# are applied per simple command (segment): a flag counts only when it
# belongs to that git command. See git_checks below for the segmentation
# rules and their limits.
#
# git push policy:
#   blocked: -f, --force, a short-flag cluster containing f (-uf, -fu),
#            and any refspec with a leading + (origin +main,
#            +HEAD:refs/heads/x), which force-updates that ref.
#   allowed: --force-with-lease and --force-if-includes, the safe way to
#            update a rebased PR branch.
#
# The other checks (rm of root/home, chmod 777, raw disk writes, mkfs,
# dd, fork bomb, PATH destruction, curl|sh) run on the whole command
# text; curl|sh spans a pipe by design.

trap 'exit 0' ERR

if ! command -v jq >/dev/null 2>&1; then
    echo "cpf: jq not found, skipping hook" \
        "(run /cpf:specforge doctor)" >&2
    exit 0
fi

INPUT=$(cat /dev/stdin)
COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // empty' 2>/dev/null || echo "")

if [[ -z "$COMMAND" ]]; then
    exit 0
fi

# From here on a command exists: fail closed.
trap 'echo "cpf: validate-bash internal error; blocking (line $LINENO)" >&2; exit 2' ERR

# git_checks: reads the command on stdin and prints the reason for the
# first blocked git command, or nothing.
#
# Segmentation: one pass of a quote-aware scanner in awk (no per-character
# bash loop; the command arrives on stdin, never in argv).
#   - A segment ends at an unquoted ; & | or newline, so &&, ||, |& and
#     & all separate commands. An & right after > or < (2>&1, >&2) is
#     part of a redirection.
#   - ( ) and backticks: the text inside is its own segment. Inside a git
#     command the git command resumes after the closing ) or backtick
#     (`git push origin $(git branch --show-current) -f` is caught);
#     elsewhere ( and ) end the segment (subshells, f() {, case a)).
#   - Unquoted > and < end a word and the next word is the redirection
#     target, so -fd>/dev/null still reads as -fd; a digit word glued to
#     the operator (2>) is a file descriptor.
#   - '...' and "..." belong to one word; backslash escapes are honoured;
#     backslash-newline joins lines; an unquoted # at the start of a word
#     starts a comment.
#   - Text inside quotes is also scanned as a command line (nested up to
#     3 levels), because bash -c, sh -c, eval, ssh and "$( )" run it. So
#     `echo "git reset --hard" > notes.txt` is BLOCKED: the hook cannot
#     tell quoted data from a quoted command. A quoted string whose first
#     word is not git (a commit message such as "fix: drop git push -f")
#     is not affected.
#   - A segment is a git command when its command word is git or */git,
#     after skipping VAR=value assignments, the keywords
#     ! { then do else elif if while until, and the wrappers
#     sudo doas env command builtin exec nohup time nice timeout xargs
#     with their options. git global options (-C dir, -c k=v,
#     --git-dir x, ...) are skipped to find the subcommand.
#   - At the top level (not inside quotes) a later word that is git or
#     */git also starts a git command, which covers wrappers the list
#     does not know: eval git ..., ssh host git ..., docker exec c git ...
#     Inside quotes only the command-word rule applies, so a commit
#     message that mentions git push -f is not blocked.
# Limits: heredoc bodies are scanned as commands (conservative: a body fed
# to a shell runs), so a heredoc line or quoted string that starts with
# a blocked git command is blocked even as text. Aliases, functions, a
# variable or substitution holding git ($GIT push, $(which git) push), and
# git config such as remote.*.push are not resolved. Each word is capped
# at 512 characters.
git_checks() {
    LC_ALL=C awk '
function reset_ctx(k) {
    q[k] = ""; esc[k] = 0; cmt[k] = 0; prevc[k] = ""; sp[k] = 0; bt[k] = 0
    w[k] = ""; wl[k] = 0; inw[k] = 0
    seg_reset(k)
}
function seg_reset(k) {
    st[k] = 0; optarg[k] = 0; pm[k] = ""; tdur[k] = 0; redir[k] = 0
    gsub_[k] = ""; nargs[k] = 0; dotonly[k] = 1
}
function hit(r) { print r; found = 1; exit 0 }
function add(k, c) {
    inw[k] = 1
    if ((st[k] != 3 || k == 0) && wl[k] < 512) { w[k] = w[k] c; wl[k]++ }
}
# A word right after a redirection operator is its target, not an argument.
function end_word(k) {
    if (inw[k]) { if (redir[k]) redir[k] = 0; else word_done(k, w[k]) }
    w[k] = ""; wl[k] = 0; inw[k] = 0
}
# ( and an opening backtick inside a git command: keep that command (and
# its partial word) on a stack and resume it after ) or the closing
# backtick, so `git push origin $(git branch --show-current) -f` is still
# one git command. Anywhere else ( and ) just end the segment.
function open_sub(k,    d) {
    d = ++sp[k]
    if (st[k] == 1 || st[k] == 2) {
        sv[k, d] = 1
        s_st[k, d] = st[k]; s_oa[k, d] = optarg[k]; s_gs[k, d] = gsub_[k]
        s_na[k, d] = nargs[k]; s_do[k, d] = dotonly[k]
        s_w[k, d] = w[k]; s_wl[k, d] = wl[k]; s_iw[k, d] = inw[k]
        w[k] = ""; wl[k] = 0; inw[k] = 0
        seg_reset(k)
    } else {
        sv[k, d] = 0
        end_seg(k)
    }
}
function close_sub(k,    d) {
    end_seg(k)
    if (sp[k] < 1) return
    d = sp[k]--
    if (!sv[k, d]) return
    st[k] = s_st[k, d]; optarg[k] = s_oa[k, d]; gsub_[k] = s_gs[k, d]
    nargs[k] = s_na[k, d]; dotonly[k] = s_do[k, d]
    w[k] = s_w[k, d] "$()"; wl[k] = s_wl[k, d] + 3; inw[k] = 1
}
function end_seg(k) {
    end_word(k)
    if ((gsub_[k] == "checkout" || gsub_[k] == "restore") && nargs[k] > 0 && dotonly[k])
        hit("git " gsub_[k] " . (discards all changes)")
    seg_reset(k)
}
function takes_arg(p, x) {
    if (p == "sudo" || p == "doas") return x ~ /^-[ugCDhprtUTR]$/
    if (p == "env") return x ~ /^-[uCS]$/
    if (p == "nice") return x == "-n"
    if (p == "timeout") return x ~ /^-[sk]$/
    if (p == "xargs") return x ~ /^-[InLPdsEa]$/
    if (p == "time") return x ~ /^-[fo]$/
    return 0
}
function word_done(k, x,    base) {
    if (st[k] == 0) {
        if (optarg[k]) { optarg[k] = 0; return }
        if (pm[k] != "" && x ~ /^-/) { if (takes_arg(pm[k], x)) optarg[k] = 1; return }
        if (pm[k] == "timeout" && !tdur[k]) { tdur[k] = 1; return }
        if (x ~ /^[A-Za-z_][A-Za-z0-9_]*=/) return
        if (x in KEYWORD) { pm[k] = ""; return }
        base = x; sub(/.*\//, "", base)
        if (base in PREFIX) { pm[k] = base; tdur[k] = 0; return }
        if (base == "git") { st[k] = 1; return }
        st[k] = 3; return
    }
    # Top level only: git as a later word (eval git ..., ssh host git ...,
    # docker exec c git ...) starts a git command there.
    if (st[k] == 3) {
        if (k == 0) { base = x; sub(/.*\//, "", base); if (base == "git") { st[k] = 1; optarg[k] = 0 } }
        return
    }
    if (st[k] == 1) {
        if (optarg[k]) { optarg[k] = 0; return }
        if (x ~ /^-/) { if (x in GITOPT) optarg[k] = 1; return }
        gsub_[k] = x; st[k] = 2; return
    }
    if (st[k] != 2) return
    if (gsub_[k] == "push") {
        if (x == "--force" || x ~ /^-[A-Za-z0-9]*f[A-Za-z0-9]*$/) hit("git push --force")
        if (x ~ /^\+/) hit("git push +refspec (force update)")
    } else if (gsub_[k] == "reset") {
        if (x == "--hard") hit("git reset --hard")
    } else if (gsub_[k] == "clean") {
        if (x == "--force" || x ~ /^-[A-Za-z]*f[A-Za-z]*$/) hit("git clean -f")
    } else if (gsub_[k] == "checkout" || gsub_[k] == "restore") {
        if (x == "--") return
        nargs[k]++
        if (x != ".") dotonly[k] = 0
    }
}
# Text inside a quote of context k is also fed to context k+1.
function open_inner(k) { if (k < MAXD) reset_ctx(k + 1) }
function close_inner(k) { if (k < MAXD) end_seg(k + 1) }
function inner(k, c) { if (k < MAXD) feed(k + 1, c) }
function feed(k, c,    p) {
    if (cmt[k]) { if (c == "\n") { cmt[k] = 0; end_seg(k) }; return }
    if (q[k] == "\047") {
        if (c == "\047") { q[k] = ""; close_inner(k) } else { add(k, c); inner(k, c) }
        return
    }
    if (q[k] == "\"") {
        if (esc[k]) {
            esc[k] = 0
            if (c == "\n") return
            if (c !~ /["\\$`]/) { add(k, "\\"); inner(k, "\\") }
            add(k, c); inner(k, c); return
        }
        if (c == "\\") { esc[k] = 1; return }
        if (c == "\"") { q[k] = ""; close_inner(k); return }
        add(k, c); inner(k, c); return
    }
    p = prevc[k]; prevc[k] = c
    if (esc[k]) { esc[k] = 0; if (c != "\n") add(k, c); return }
    if (c == "\\") { esc[k] = 1; return }
    if (c == "\047" || c == "\"") { q[k] = c; inw[k] = 1; open_inner(k); return }
    if (c == " " || c == "\t") { end_word(k); return }
    if (c == "#" && !inw[k]) { cmt[k] = 1; return }
    if (c == ";" || c == "|" || c == "\n") { end_seg(k); return }
    if (c == "(") { open_sub(k); return }
    if (c == ")") { close_sub(k); return }
    if (c == "`") { if (bt[k]) { bt[k] = 0; close_sub(k) } else { bt[k] = 1; open_sub(k) }; return }
    if (c == ">" || c == "<") {
        # A digit word glued to the operator (2>) is a file descriptor.
        if (inw[k] && !redir[k] && w[k] ~ /^[0-9]+$/) { w[k] = ""; wl[k] = 0; inw[k] = 0 } else end_word(k)
        redir[k] = 1; return
    }
    if (c == "&") { if (p == ">" || p == "<") add(k, c); else end_seg(k); return }
    add(k, c)
}
BEGIN {
    MAXD = 3
    for (k = 0; k <= MAXD; k++) reset_ctx(k)
    n = split("! { then do else elif if while until", t, " ")
    for (i = 1; i <= n; i++) KEYWORD[t[i]] = 1
    n = split("sudo doas env command builtin exec nohup time nice timeout xargs", t, " ")
    for (i = 1; i <= n; i++) PREFIX[t[i]] = 1
    n = split("-C -c --git-dir --work-tree --namespace --config-env --super-prefix", t, " ")
    for (i = 1; i <= n; i++) GITOPT[t[i]] = 1
}
{
    n = split($0, ch, "")
    for (i = 1; i <= n; i++) feed(0, ch[i])
    feed(0, "\n")
}
END {
    if (found) exit 0
    for (k = MAXD; k >= 0; k--) end_seg(k)
}
'
}

# has <grep options and pattern>: 0 if the command matches, 1 if not.
# grep exits 2 on an error, which an `if` would read as "no match" (the
# ERR trap does not fire there), so an error blocks here instead.
has() {
    local rc=0
    grep -q "$@" <<<"$COMMAND" || rc=$?
    if [[ "$rc" -gt 1 ]]; then
        echo "cpf: validate-bash internal error; blocking (line ${BASH_LINENO[0]})" >&2
        exit 2
    fi
    return "$rc"
}

BLOCKED=""

# Destructive filesystem operations (matching literal $HOME in user commands)
# shellcheck disable=SC2016
# The target must end the argument (space, end of line, or a shell
# separator). A trailing \b after "/" never matches with GNU grep, which
# let the root case through on Linux, and matched /tmp/x targets with
# BSD grep.
if has -E 'rm[[:space:]]+(-[a-zA-Z]*[[:space:]]+)*(/|/\*|~|~/|~/\*|\$HOME|\$HOME/|\$HOME/\*)([[:space:];&|]|$)'; then
    BLOCKED="Destructive rm command targeting root, home, or wildcard"
fi

# git: force push, hard reset, clean -f, checkout ., restore ., each
# judged within its own segment.
GIT_BLOCKED=$(git_checks <<<"$COMMAND")
if [[ -n "$GIT_BLOCKED" ]]; then
    BLOCKED="$GIT_BLOCKED"
fi

# Dangerous permissions
if has -E 'chmod\s+(-R\s+)?777'; then
    BLOCKED="chmod 777"
fi

# Disk destruction
if has -E '>\s*/dev/sd'; then
    BLOCKED="Write to raw disk device"
fi
if has -E 'mkfs\.'; then
    BLOCKED="Format filesystem"
fi
if has -E 'dd\s+if=/dev/(zero|random)'; then
    BLOCKED="dd from zero/random device"
fi

# Fork bomb
if has -F ':(){ :|:& };:'; then
    BLOCKED="Fork bomb"
fi

# Environment destruction
if has -E '(unset\s+PATH|PATH=\s*$)'; then
    BLOCKED="PATH destruction"
fi

# Pipe to shell (spans a pipe, so it runs on the whole command text)
if has -E '(curl|wget)\s.*\|\s*(sh|bash)'; then
    BLOCKED="Pipe remote content to shell"
fi

if [[ -n "$BLOCKED" ]]; then
    echo "BLOCKED: $BLOCKED" >&2
    echo "Command: $COMMAND" >&2
    exit 2
fi

exit 0
