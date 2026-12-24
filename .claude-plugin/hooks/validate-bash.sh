#!/bin/bash
set -euo pipefail

# PreToolUse hook for Bash commands.
# Reads JSON from stdin, takes .tool_input.command, blocks destructive
# commands. Exit 0 = allow, exit 2 = block (reason on stderr).
#
# A safety net against accidents by a cooperative agent, not a sandbox.
# Missing an ordinary dangerous command and blocking ordinary work are
# equally bad: a guard that blocks normal work gets switched off.
#
# How it works: one awk pass splits the command line into simple commands
# the way a shell does (quotes, escapes, comments, heredocs, $( ),
# backticks, <( ), subshells, case, [[ ]], (( )), functions) and the
# checks look at the resulting words. Text is judged only if it runs:
#   - '...' and "..." are data, except $( ) and backticks inside "...".
#   - A heredoc body is data; with an unquoted delimiter its $( ) and
#     backticks run.
#   - Text handed to something that runs it is parsed as a command line:
#     sh/bash/zsh/dash/ksh -c, eval, trap, ssh host "...", su -c, watch,
#     git submodule foreach, tmux new and send-keys (Enter and C-m end a
#     line), npx -c, npm exec -c, a heredoc, here-string
#     or echo/printf fed to a shell or to ssh, also from ( ), { }, $( ) or
#     <( ).
#   - Wrappers are looked through: sudo doas env command exec nohup time
#     nice timeout xargs find -exec, docker/podman/kubectl exec and run,
#     mise exec, uv run, ... (tables at the end of the awk program).
#
# Policy (what is blocked):
#   rm         any argument that resolves to /, the home directory (~,
#              $HOME, ${HOME}, its literal path), a parent of it, a system
#              directory (/usr, /etc, /srv, /usr/bin, /var/lib, ...: the
#              SYSTEM table), or only wildcards in one of these (/*, /**/*,
#              ~/.*, /[a-z]*, ~/*(D)). {a,b} is expanded. A preceding
#              literal `cd` counts, also for sh -c (cd / && rm -rf *).
#   find       -exec rm {} and -delete from such a directory, when no test
#              but -type f, -type d and depth narrows the choice; also as
#              find ~ | xargs rm, also with sort, uniq, tac or cat between
#              them; with xargs -I{} only for {} itself, not for {}/name.
#              A path that cannot be known ($DIR) passes.
#   git push   -f, --force, a short cluster with f (-uf), +refspec,
#              --mirror; deleting main, master, trunk or develop on the
#              remote (--delete, -d, :main). Allowed: --force-with-lease,
#              --force-if-includes, deleting any other branch.
#   git        reset --hard; clean with -f unless -n/--dry-run is given;
#              checkout -f; switch -f/--discard-changes; checkout or
#              restore of the whole tree or a parent (. ./ .. :/ * $PWD,
#              $(git rev-parse --show-toplevel)), with or without a
#              tree-ish; what rebase --exec runs. Allowed: restore --staged only, -p/--patch,
#              --ours/--theirs (conflict resolution), named paths.
#   chmod      777 (0777, 2777, 4777, ...) and symbolic modes that give
#              everyone rwx (a+rwx). Allowed: 1777 (sticky, as /tmp).
#   disks      mkfs on /dev/* or on a variable, dd of=, tee, cp and
#              redirects onto a raw disk. Allowed: plain image files.
#   PATH       unset PATH; PATH= or export PATH= (empty). Allowed: the
#              one-command form `PATH= cmd`.
#   curl|sh    a pipeline with curl or wget and, later in it, a shell
#              reading stdin, also inside ( ), { }, if or a loop; sh -c "$(curl ...)", eval, sh <(curl ...),
#              source <(curl ...).
#   fork bomb  a function that pipes itself into itself in the background.
#
# Quotes inside "${ }" and $(( )): bash reads ' there as a quote, zsh (the
# shell of the Bash tool on macOS) as a plain character, bash as sh and dash
# as a quote only in a pattern. Where that makes a difference the text is
# read in each way, and a dangerous command in any complete reading blocks.
#
# Safety net: a parser that disagrees with the shell about where a quote or
# a group ends does not see the commands after it. The one here is tested
# against bash -n (scripts/test-validate-bash.sh, "Complete commands"). If it
# still ends inside a quote, ${, $(, backtick, heredoc, group, [[ ]] or
# compound command, or meets a closing word without its opening one, then
# either it is out of step, or the shell will reject the text (or, for a
# heredoc, warn). Then each line from there on is judged as a command of its
# own, and a line that is itself unclosed once more with the quotes removed.
# Only a dangerous command found that way blocks, and the message says so:
# blocking every unclosed text would stop typos that do no harm.
# A parser can also fall out of step and back in again, and end balanced. So
# a line that starts inside "${ }" is judged as a command as well: that is
# what such a parser shows, and commit messages, heredocs, grep patterns and
# PR texts are not written there. The price: where bash reads a quoted text
# as part of an expansion, a line in it that starts with a dangerous command
# blocks although zsh takes it as data. That needs an apostrophe in a
# default, as in "${1:-it's}", on both sides of the text.
#
# Limits (not seen, by design):
#   - deliberate obfuscation; abbreviated git options (--forc);
#   - values of variables ($DIR/* with DIR empty) and what commands print
#     (ls / | xargs rm), except echo, printf, cat <<EOF, a find that lists
#     a vital directory and ls in one; the arguments of a script in
#     find -exec sh -c;
#   - text that passes through a program that changes it (base64 -d | sh);
#   - aliases, git aliases and git config;
#   - scripts, including one written by a heredoc and run later;
#   - code in other languages (python -c, node -e, a python heredoc), and
#     curl piped into those, into pwsh, or into xargs sh -c;
#   - wrappers missing from the tables (retry, npx without -c, cross-env,
#     at, cron);
#   - tmux commands after the first (tmux new -d \; send-keys ...), tmux
#     run-shell, screen -X stuff;
#   - names that pass through any other filter (find ~ | grep x | xargs rm),
#     which is taken to choose some of them;
#   - a heredoc or echo that feeds a group whose shell reads it;
#   - short loops of zsh (for x (a b) cmd), and an unclosed $( inside
#     "${ }", which only bash 3.2 accepts.
# A container is judged like the host.
# Size: the awk of macOS gives up on some 2000 or more quotes in "${ }" that
# the shells read differently ("${y//'"'/}"); that is an internal error
# and blocks.
#
# Failure policy:
#   - Input without a command is allowed: there is nothing to judge.
#   - Input that is cut off, or names a command that cannot be read to its
#     end, is blocked.
#   - jq missing or not working (for example a version-manager shim with no
#     version set): says so, and an awk reader takes the command instead.
#     The guard stays on.
#   - awk is tested on a fixed text on every run, and must read and parse
#     the command to the end; otherwise that is an internal error.
#   - Once a command has been read, any internal error blocks it
#     ("cpf: validate-bash internal error; blocking (line N)"). So does a
#     failure that ends bash itself, such as no process left to start.

trap 'echo "cpf: validate-bash internal error; blocking (line $LINENO)" >&2; exit 2' ERR
# When it cannot start a process, bash exits with 128 or 254 without the ERR
# trap, and Claude Code lets a command pass on any code but 2.
_rc=0
trap '_rc=$?
    [[ "$_rc" -eq 0 || "$_rc" -eq 2 ]] && exit "$_rc"
    echo "cpf: validate-bash internal error; blocking (exit $_rc)" >&2 || true
    exit 2' EXIT

# Prints .tool_input.command from the JSON on stdin without jq: the first
# "command" key with a string value, unescaped. Non-ASCII \u escapes
# become "?". The first character tells the results apart: "." and the
# command, "-" no such key, "!" a command without an end. Nothing at all
# means that awk failed.
read_command_without_jq() {
    LC_ALL=C awk '
{ s = s $0 "\n" }
END {
    gsub(/[\002\003]/, "", s)
    if (!match(s, /(^|[^\\])"command"[ \t\r\n]*:[ \t\r\n]*"/)) { print "-"; exit 0 }
    s = substr(s, RSTART + RLENGTH)
    gsub(/\\\\/, "\002", s)
    gsub(/\\"/, "\003", s)
    i = index(s, "\"")
    if (!i) { print "!"; exit 0 }
    s = substr(s, 1, i - 1)
    gsub(/\\n/, "\n", s); gsub(/\\t/, "\t", s); gsub(/\\r/, "\r", s)
    gsub(/\\\//, "/", s)
    if (s ~ /\\u/) {
        gsub(/\\u000[aA]/, "\n", s); gsub(/\\u0009/, "\t", s)
        gsub(/\\u005[cC]/, "\002", s)
        for (i = 32; i < 127; i++) {
            c = sprintf("%c", i)
            if (c == "\\") continue
            if (c == "&") c = "\\&"
            h = sprintf("%x", i)
            l = substr(h, 2)
            if (l ~ /[a-f]/) l = "[" l toupper(l) "]"
            gsub("\\\\u00" substr(h, 1, 1) l, c, s)
        }
        gsub(/\\u[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]/, "?", s)
    }
    gsub(/\003/, "\"", s)
    # Not with gsub, which gives two backslashes in most awks.
    n = split(s, q, "[\002]")
    printf ".%s", q[1]
    for (i = 2; i <= n; i++) printf "%s", "\\" q[i]
    print ""
}'
}

unreadable() {
    echo "cpf: validate-bash: $1; blocking" >&2 || true
    exit 2
}

# With stdin closed, the pipe of $(cat) would become cat's own stdin, and it
# would wait for itself.
{ : 3<&0; } 2>/dev/null || unreadable "the hook input could not be read (stdin is closed)"
# Starts like a JSON object and does not end like one.
cut_off() (
    LC_ALL=C
    n=${#1}
    [[ "${1:0:100}" =~ ^[[:space:]]*\{ && ! "${1:$((n > 100 ? n - 100 : 0))}" =~ \}[[:space:]]*$ ]]
)
INPUT=$(cat) || unreadable "the hook input could not be read"

# Judge jq by whether it works, not by whether it exists: what it printed
# counts only if it succeeded. The extra probe runs only after a failure,
# to tell a broken jq from malformed JSON.
JQ_RC=0
COMMAND=$(jq -r '.tool_input.command // empty' 2>/dev/null <<<"$INPUT") || JQ_RC=$?
if [[ "$JQ_RC" -ne 0 ]]; then
    JQ_RC=0
    JQ_PROBE=$(jq -n 1 2>&1) || JQ_RC=$?
    if [[ "$JQ_RC" -ne 0 || "$JQ_PROBE" != 1 ]]; then
        echo "cpf: validate-bash: jq does not work (exit $JQ_RC: ${JQ_PROBE%%$'\n'*});" \
            "using the built-in reader (run /cpf:specforge doctor)" >&2
    fi
    COMMAND=""
fi
if [[ -z "$COMMAND" ]]; then
    COMMAND=$(read_command_without_jq <<<"$INPUT")
    case "$COMMAND" in
        .*) COMMAND="${COMMAND#.}" ;;
        -)
            # No command, or cut off before it.
            if cut_off "$INPUT"; then
                unreadable "the hook input is cut off"
            fi
            COMMAND=""
            ;;
        *) unreadable "the command in the hook input could not be read" ;;
    esac
fi

if [[ -z "$COMMAND" ]]; then
    exit 0
fi

# Reads the command on stdin, followed by a marker line. Prints "ok",
# "block <reason>" for the first blocked command, or "broken <why>" if
# awk failed the self-test or did not get through the whole text.
#
# Structure of the awk program:
#   tok/peek     tokens of the current line; a token is one special
#                character or a run of ordinary ones. Lines are split when
#                reached, so heredoc bodies cost one comparison per line.
#   list         recursive-descent parser for a command list up to ")", a
#                backtick or the end. Each nesting level has a frame f; all
#                per-level state is in arrays indexed by f. A[f,1..N[f]]
#                are the words of the current simple command.
#   endcmd/cmd   one simple command is complete: resolve wrappers, check.
#   enqueue      text that something will run; parsed after the main text.
# A substitution leaves "$()" in its word, or "$(curl)" if it downloads,
# so remote code shows up as a command word starting with "$(curl)".
# $(cat <<EOF ...) leaves the heredoc body. Words are built in chunks:
# appending token by token to a long string is quadratic in most awks.
scan_command() {
    LC_ALL=C awk '
# AMBIG: a quote was met that the shells read differently, so what follows
# counts only if this reading holds: see finish().
function hit(r) {
    if (PROBE) { HITS = HITS r "/"; return }
    if (AMBIG) { if (HELD == "") { HELD = r SUFFIX; HELDL = ATLINE ? ATLINE : LN }; return }
    print "block " r SUFFIX; exit 0
}
function remote() { hit("Pipe remote content to shell") }
# AWAY: the text runs on another host or in a container, where a `cd` on
# this side does not count.
function enqueue(s, mode) { enqueue_at(s, mode, AWAY ? "" : CWD) }
function enqueue_at(s, mode, cwd) {
    if (PROBE || s == "" || ((s, mode, cwd) in QUEUED)) return
    QUEUED[s, mode, cwd] = 1
    QT[++NQ] = s; QM[NQ] = mode; QC[NQ] = cwd
    QL[NQ] = !AMBIG ? 0 : ATLINE ? ATLINE : LN
}
# The text ended inside something that began on this line, or (bad) holds
# something bash would reject: see "Safety net" in the header. ATLINE: the
# line of the outermost backtick, whose content has line numbers of its own.
function open_at(line) { if (ATLINE) line = ATLINE; if (!OPENL || line < OPENL) OPENL = line }
function bad() { OPENL = 1 }

# --- tokens -----------------------------------------------------------
# TOFF: where the tokens of the current text start in T. The content of
# backticks is a text of its own, on top of the one around it (subtext).
function load(    s, q, n, i) {
    s = L[LN]
    gsub(SPECIAL, "\001&\001", s)
    if (!TOFF) TN = split(s, T, "\001")
    else {
        n = split(s, q, "\001")
        for (i = 1; i <= n; i++) T[TOFF + i] = q[i]
        TN = TOFF + n
    }
    P = TOFF + 1; LOADED = LN
}
function tok(    t) {
    if (LOADED != LN) { if (LN > NL) return ""; load() }
    while (P <= TN) { t = T[P++]; if (t != "") return t }
    if (LN > NL) return ""
    LN++
    return LN > NL ? "" : "\n"
}
function peek() {
    if (LOADED != LN) { if (LN > NL) return ""; load() }
    while (P <= TN && T[P] == "") P++
    if (P <= TN) return T[P]
    return LN < NL ? "\n" : ""
}
function putback(s) { if (s != "") T[--P] = s }
function rewind(line, pos) { LN = line; load(); P = pos }
# Is the next thing on this line, after blanks, a ")"? Then take it.
function take_close(    j) {
    for (j = P; j <= TN && (T[j] == "" || T[j] == " " || T[j] == "\t"); j++) ;
    if (j > TN || T[j] != ")") return 0
    P = j + 1
    return 1
}
# Is there a closing single quote on this line, with nothing before it that
# matches re, a token that matters where a quote is a plain character?
function plain_quote(re,    j) {
    for (j = P; j <= TN; j++) {
        if (T[j] == "\047") return 1
        if (T[j] ~ re) return 0
    }
    return 0
}

# --- words ------------------------------------------------------------
function ap(f, s) {
    IW[f] = 1
    WB[f] = WB[f] s
    if (length(WB[f]) > 1024) { WS[f] = WS[f] WB[f]; WB[f] = "" }
}
function clear_word(f) { IW[f] = 0; WS[f] = ""; WB[f] = ""; QF[f] = 0; LT[f] = 0 }
# A quoted or escaped ~ or $ at the start of a word is not expanded.
function literal_start(f, s, re) { if (WB[f] == "" && WS[f] == "" && s ~ re) LT[f] = 1 }
function escaped(f,    t) {
    t = tok()
    if (t == "\n" || t == "") return
    QF[f] = 1
    literal_start(f, t, "^[~$]")
    ap(f, substr(t, 1, 1)); putback(substr(t, 2))
}
function single_quote(f,    t, at) {
    at = LN; IW[f] = 1; QF[f] = 1
    while ((t = tok()) != "\047") {
        if (t == "") { open_at(at); return }
        literal_start(f, t, "^[~$]"); ap(f, t)
        if (t == "\n") { inner_line(); plain_lines(f, "\047") }
    }
}
# Inside a quote, at the start of a line: take whole lines without any of
# the characters that matter there (a shortcut for long quoted text).
function plain_lines(f, re) {
    while (LN < NL && L[LN] !~ re) { ap(f, L[LN] "\n"); LN++; inner_line() }
}
# A new line inside ${ } is judged as a command as well: see "Safety net".
function inner_line() { if (INPAR && !ATLINE && !PROBE) INNER[LN] = 1 }
function ansi_quote(f,    t, c, at) {
    at = LN; IW[f] = 1; QF[f] = 1
    while ((t = tok()) != "\047") {
        if (t == "") { open_at(at); return }
        if (t == "\\") {
            t = tok(); c = substr(t, 1, 1)
            if (c == "n") ap(f, "\n")
            else if (c == "t") ap(f, "\t")
            else if (c ~ /["\\\047]/) ap(f, c)
            else ap(f, "\\" c)
            putback(substr(t, 2))
        } else ap(f, t)
    }
}
function double_quote(f,    t, at) {
    at = LN; IW[f] = 1; QF[f] = 1
    while ((t = tok()) != "\"") {
        if (t == "") { open_at(at); return }
        if (t == "\\") {
            t = tok()
            if (t == "\n" || t == "") continue
            if (t == "$") literal_start(f, t, "^[$]")
            if (t ~ /^["\\$`]/) ap(f, t); else ap(f, "\\" t)
        } else if (t == "$") dollar(f, 1)
        else if (t == "`") backtick(f, 1)
        else {
            literal_start(f, t, "^~"); ap(f, t)
            if (t == "\n") { inner_line(); plain_lines(f, "[\"\\\\$`]") }
        }
    }
}
# After "$": $( ), $(( )), $[ ], ${ }, $\047 \047, or a plain variable.
function dollar(f, quoted,    t) {
    t = peek()
    if (t == "(") {
        tok()
        if (peek() == "(" && arith()) { ap(f, "$(())"); return }
        substitution(f); return
    }
    if (t == "{") { tok(); parameter(f, quoted); return }
    if (!quoted && t == "\047") { tok(); ansi_quote(f); return }
    if (!quoted && t == "\"") return
    if (t == "#") { tok(); ap(f, "$#"); return }
    if (substr(t, 1, 1) == "[") { brackets(); ap(f, "$(())"); return }
    ap(f, "$")
}
# $( ), after the "(". A heredoc announced before it on the same line
# starts after the line that ends the command, not inside.
function substitution(f,    cwd, next_h) {
    IW[f] = 1
    cwd = CWD; next_h = HNEXT; HNEXT = NH + 1
    list(")", 0)
    CWD = cwd; HNEXT = next_h
    ap(f, printed())
    own_heredocs(H0)
}
# Heredocs from number h on belong to a command inside a substitution: a
# shell around it does not read them.
function own_heredocs(h) { for (; h <= NH; h++) HOWN[h] = 1 }
# What the list just parsed leaves in the word.
function printed() {
    if (OUTH) return shell_body(OUTH)
    return FETCHED ? "$(curl)" : WHERE != "" ? WHERE : OUTALL ? OUTTEXT : "$()"
}
# <( ), after the "(": the word is <(curl), or <(N) with what it prints in
# PT[N].
function process_input(    s) {
    list(")", 0)
    s = OUTH ? shell_body(OUTH) : OUTTEXT
    own_heredocs(H0)
    if (FETCHED) return "<(curl)"
    if (s == "") return "<()"
    PT[++NPT] = s
    return "<(" NPT ")"
}
# ` `, after the first one. The shell takes the text up to the next
# unescaped backtick, whatever quotes or comments are in it, removes one
# level of backslashes, and parses the rest on its own.
function backtick(f, quoted,    t, c, s, b, at) {
    at = LN; IW[f] = 1
    while ((t = tok()) != "`") {
        if (t == "") { open_at(at); break }
        if (t == "\\") {
            t = tok(); c = substr(t, 1, 1)
            b = b (c == "`" || c == "\\" || c == "$" || (quoted && c == "\"") ? "" : "\\") c
            putback(substr(t, 2))
            if (t == "\n" || t == "") continue
        } else b = b t
        if (length(b) > 1024) { s = s b; b = "" }
    }
    subtext(s b, at)
    ap(f, printed())
}
function subtext(s, at,    q, n, i, ln, nl, p, tn, toff, loaded, cwd, next_h, atline) {
    ln = LN; nl = NL; p = P; tn = TN; toff = TOFF; loaded = LOADED
    cwd = CWD; next_h = HNEXT; atline = ATLINE
    n = split(s, q, "\n")
    for (i = 1; i <= n; i++) L[LTOP + i] = q[i]
    if (!ATLINE) ATLINE = at
    LN = LTOP + 1; NL = LTOP = LTOP + n; LOADED = 0; TOFF = TN; HNEXT = NH + 1
    list("", 0)
    LN = ln; NL = nl; P = p; TN = tn; TOFF = toff; LOADED = loaded
    CWD = cwd; HNEXT = next_h; ATLINE = atline
}
# (( )) or $(( )), at the second "(". Returns 0, with nothing taken, if
# this is not arithmetic after all: $((cmd) | cmd).
function arith(    g, t, depth, line, pos, nh, next_h, opened) {
    # Each failed attempt can cost a scan to the end of the text.
    if (NOARITH > 10) return 0
    line = LN; pos = P; nh = NH; next_h = HNEXT; opened = OPENL
    tok()
    g = new_frame(0); depth = 2
    while ((t = tok()) != "") {
        if (t == "$") dollar(g, 1)
        else if (t == "`") backtick(g, 1)
        else if (t == "\"") double_quote(g)
        else if (t == "\047") inner_quote(g, 1, 0, "[\"$`()]", 1)
        else if (t == "\\") escaped(g)
        else if (t == "(") depth++
        else if (t == ")") {
            if (--depth == 0) break
            if (depth == 1 && peek() != ")") break
        }
        clear_word(g)
    }
    NF_--
    if (depth == 0) return 1
    if (t == "") NOARITH++
    NH = nh; HNEXT = next_h; OPENL = opened
    rewind(line, pos)
    return 0
}
# $[ ], the old form of $(( )), at the "[".
function brackets(    g, t, i, c, depth, at) {
    at = LN; g = new_frame(0)
    while ((t = tok()) != "") {
        if (t == "$") dollar(g, 1)
        else if (t == "`") backtick(g, 1)
        else if (t == "\"") double_quote(g)
        else if (t == "\047") inner_quote(g, 1, 0, "[][\"$`]", 1)
        else if (t == "\\") escaped(g)
        else if (t ~ /[][]/) for (i = 1; i <= length(t); i++) {
            c = substr(t, i, 1)
            if (c == "[") depth++
            else if (c == "]" && --depth == 0) { putback(substr(t, i + 1)); NF_--; return }
        }
        clear_word(g)
    }
    NF_--
    open_at(at)
}
# ${...}; ${HOME}, ${HOME:?} and the like become $HOME, ${PWD} $PWD.
function parameter(f, quoted,    g, t, v, at) {
    at = LN; g = new_frame(0); INPAR++
    while ((t = tok()) != "}") {
        if (t == "") { open_at(at); break }
        if (t == "\\") { t = tok(); ap(g, "\\" t) }
        else if (t == "$" && peek() == "\047") { tok(); inner_quote(g, quoted, 1, "[\"$`}\\\\]", takes_pattern(g)) }
        else if (t == "$") dollar(g, quoted)
        else if (t == "`") backtick(g, quoted)
        else if (t == "\"") double_quote(g)
        else if (t == "\047") inner_quote(g, quoted, 0, "[\"$`}]", takes_pattern(g))
        else { ap(g, t); if (t == "\n") inner_line() }
    }
    INPAR--
    v = WS[g] WB[g]
    NF_--
    # ${ cmd; } and ${| cmd; } (bash 5.3, ksh, zsh) run a command.
    if (v ~ /^[\n \t|]/) enqueue(substr(v, 2), "sh")
    if (v ~ /^HOME(:?[-=?].*|%%?\/)?$/) ap(f, "$HOME")
    else if (v ~ /^PWD(:?[-=?].*|%%?\/)?$/) ap(f, "$PWD")
    else ap(f, "${" v "}")
}
# Is g, the start of a ${...}, one with an operator that takes a pattern?
function takes_pattern(g) {
    return (WS[g] WB[g]) ~ /^[!#]?([A-Za-z0-9_]+|[@*])(\[.*\])?[\/#%^,]/
}
# At a single quote (ansi: of $\047) inside "${ }" (quoted) or an arithmetic
# expression, which the shells read differently:
#   DIALECT 1  bash: a quote up to the next one, whatever the operator, so
#              "${x:-it\047s}" is not closed there;
#   DIALECT 2  zsh: a plain character, so "${x//\047"\047/}" is not;
#   DIALECT 3  POSIX (bash as sh, dash): a quote only in a pattern.
# matters: the tokens that make a difference inside the quote. Without one
# of them the readings end in the same place, and there is no choice to make.
# $( ) in the quote can run in all of them, except in some patterns.
function inner_quote(g, quoted, ansi, matters, pattern,    h, s) {
    if (quoted && !plain_quote(matters)) {
        AMBIG = 1
        if (DIALECT == 2 || (DIALECT == 3 && !pattern)) { ap(g, ansi ? "$\047" : "\047"); return }
    }
    if (!quoted) { if (ansi) ansi_quote(g); else single_quote(g); return }
    h = new_frame(0)
    if (ansi) ansi_quote(h); else single_quote(h)
    s = WS[h] WB[h]
    NF_--
    ap(g, "\047" s "\047")
    if (s ~ /`|\$[({[]/) enqueue_at(s, "text", "")
}
# Parentheses that belong to a word: a=(...), extglob @(a|b), a group in a
# regular expression, a zsh glob qualifier, and =(cmd) in zsh.
function parens(f,    g, t, depth, at) {
    if (WS[f] WB[f] == "=" && !QF[f]) { list(")", 0); own_heredocs(H0); ap(f, "()"); return }
    at = LN; g = new_frame(0); depth = 1
    while (depth > 0) {
        t = tok()
        if (t == "") { open_at(at); break }
        if (t == "(") depth++
        else if (t == ")") depth--
        else if (t == "$") dollar(g, 0)
        else if (t == "`") backtick(g, 0)
        else if (t == "\"") double_quote(g)
        else if (t == "\047") single_quote(g)
        else if (t == "\\") escaped(g)
        else if ((t == "<" || t == ">") && peek() == "(") { tok(); list(")", 0); own_heredocs(H0); IW[g] = 1 }
        else if (t == "#" && !IW[g]) P = TN + 1
        else if (t == " " || t == "\t" || t == "\n") clear_word(g)
        else ap(g, t)
    }
    NF_--
    ap(f, "()")
}
# An unquoted heredoc body: only substitutions run.
function expansions(    g, t) {
    g = new_frame(0)
    while ((t = tok()) != "") {
        if (t == "\\") { t = tok(); putback(substr(t, 2)) }
        else if (t == "$") dollar(g, 1)
        else if (t == "`") backtick(g, 0)
        clear_word(g)
    }
    NF_--
}

# --- heredocs ---------------------------------------------------------
function add_heredoc(f, delim, quoted, strip) {
    NH++
    HU[NH] = PU[f]; HD[NH] = delim; HQ[NH] = quoted; HT[NH] = strip
    HRUN[NH] = 0; HOWN[NH] = 0; HREAD[NH] = 0; HDONE[NH] = 0; HC[NH] = ""
}
# Called after a newline: read the bodies announced on that line. In an
# unquoted body a line that ends in a backslash continues on the next one,
# which is then no delimiter.
function read_heredocs(term,    h, s, joined, found) {
    while (HNEXT <= NH) {
        h = HNEXT++
        if (HREAD[h]) continue
        HB[h] = LN; joined = 0; found = 0
        for (; LN <= NL; LN++) {
            s = L[LN]
            if (!joined) {
                if (HT[h]) sub(/^\t+/, "", s)
                if (s == HD[h]) { found = 1; break }
                # $(cat <<EOF ... EOF): the ")" may follow the delimiter.
                if (term == ")" && index(s, HD[h] ")") == 1) {
                    CHANGED[++NCH] = LN; CHANGEDTO[NCH] = L[LN]
                    L[LN] = substr(s, length(HD[h]) + 1)
                    found = 2
                    break
                }
            }
            joined = !HQ[h] && match(s, /\\+$/) && RLENGTH % 2
        }
        HE[h] = LN - 1
        if (found == 1) LN++
        if (!found) open_at(HB[h] > NL ? NL : HB[h])
        HREAD[h] = 1
        if (HDONE[h]) dispatch(h)
    }
}
function body(h,    i, s, b) {
    for (i = HB[h]; i <= HE[h]; i++) {
        b = b L[i] "\n"
        if (length(b) > 4096) { s = s b; b = "" }
    }
    return s b
}
# The body as a shell gets it that reads the heredoc: without quotes around
# the delimiter, one level of backslashes is gone.
function shell_body(h,    s) {
    s = body(h)
    if (HQ[h] || s !~ /\\/) return s
    gsub(/\\\\/, "\001", s)
    gsub(/\\\n/, "", s)
    gsub(/\\[$]/, "$", s)
    gsub(/\\`/, "`", s)
    return backslashes(s)
}
# s with a backslash for each \001. Not with gsub: how many backslashes a
# replacement gives depends on the awk.
function backslashes(s,    n, i, q, b) {
    n = split(s, q, "[\001]")
    s = ""; b = q[1]
    for (i = 2; i <= n; i++) {
        b = b "\\" q[i]
        if (length(b) > 4096) { s = s b; b = "" }
    }
    return s b
}
function dispatch(h,    i) {
    if (HRUN[h]) { enqueue_at(shell_body(h), "sh", HC[h]); return }
    if (HQ[h]) return
    for (i = HB[h]; i <= HE[h]; i++)
        if (L[i] ~ /`|\$[({[]/) { enqueue_at(body(h), "text", ""); return }
}

# --- command lists ----------------------------------------------------
# piped: the commands in the frame read what a download prints.
function new_frame(piped,    f) {
    f = ++NF_
    clear_word(f)
    N[f] = 0; RD[f] = ""; DB[f] = 0; RX[f] = 0; PAT[f] = 0; D[f] = 0
    LF[f] = 0; CNT[f] = 0; HO[f] = 0; PC[f] = ""; BF[f] = piped; WH[f] = ""
    GT[f] = ""; GTN[f] = 0; SI[f] = 0
    reset_cmd(f); reset_pipe(f)
    return f
}
function reset_cmd(f) { N[f] = 0; RF[f] = 0; RO[f] = 0; HSF[f] = 0; HS[f] = ""; COP[f] = 0; SO[f] = 0; OS[f] = 0 }
function reset_pipe(f) {
    PU[f] = ++UID; PH[f] = NH + 1
    PF[f] = BF[f]; SF[f] = 0; ET[f] = ""; OP[f] = 0; PC[f] = ""; BOMB[f] = 0
    CO[f] = ""; PV[f] = 0
}
# Compound commands inside a frame, innermost last: D[f] is how many are
# open, K the word that closes one ("do" and "for": a loop before its
# body), KL its line, KF whether something in it downloads. KB and KP hold
# the state of the pipeline around it.
function innermost(f) { return D[f] ? K[f, D[f]] : "" }
function opens(f, closer,    d) {
    d = ++D[f]
    K[f, d] = closer; KL[f, d] = LN; KF[f, d] = 0
    KB[f, d] = BF[f]; KP[f, d] = PF[f]
    KG[f, d] = GT[f]; KH[f, d] = NH + 1; GT[f] = ""
    if (PF[f]) BF[f] = 1
    OP[f] = 0
}
function closes(f, closer,    d) {
    if (innermost(f) != closer) { bad(); return }
    d = D[f]--
    BF[f] = KB[f, d]; PF[f] = KP[f, d]; SF[f] = KF[f, d]
    group_output(f, GT[f], KH[f, d])
    GT[f] = KG[f, d]
}
# A group ended: what it printed (s, and the heredocs from number h on that
# no command in it has read) goes to the next command of the pipeline.
function group_output(f, s, h) {
    ET[f] = CO[f] = s
    if (h < PH[f]) PH[f] = h
    for (; h <= NH; h++) if (!HOWN[h]) HU[h] = PU[f]
}
function reserved(f, w,    k) {
    OP[f] = 0
    k = innermost(f)
    if (w == "if") opens(f, "fi")
    else if (w == "while" || w == "until") opens(f, "do")
    else if (w == "do") { if (k == "do" || k == "for") K[f, D[f]] = "done"; else opens(f, "done") }
    else if (w == "{") { if (k == "for") K[f, D[f]] = "}"; else opens(f, "}") }
    else if (w == "fi" || w == "done" || w == "}" || w == "esac") closes(f, w)
    else if (w == "coproc") COP[f] = 1
}
# Can the next word be a reserved word? Also after `time`, `time -p` and
# `coproc NAME`, for the words that start a compound command.
function at_start(f, w) {
    if (N[f] == 0) return 1
    if (!(w in STARTER)) return 0
    return (N[f] == 1 && (COP[f] || A[f, 1] == "time")) || (N[f] == 2 && A[f, 1] == "time" && A[f, 2] == "-p")
}
function endword(f,    w, lit, quoted, op) {
    if (!IW[f]) return
    w = WS[f] WB[f]; lit = LT[f]; quoted = QF[f]
    clear_word(f)
    if (PAT[f]) { if (w == "esac" && !quoted) { PAT[f] = 0; closes(f, w) }; return }
    if (RD[f] != "") { op = RD[f]; RD[f] = ""; redirect(f, op, w, quoted); return }
    if (DB[f]) {
        RX[f] = (w == "=~")
        # The command ends here: `if [[ a ]] then` needs no separator.
        if (w == "]]" && !quoted) { DB[f] = 0; endcmd(f); OP[f] = 0 }
        return
    }
    if (!quoted && CRUDE) { if (N[f] == 0 && (w in RESERVED)) return }
    else if (!quoted) {
        if (at_start(f, w)) {
            if (N[f] && (w in STARTER)) N[f] = 0
            if (w in RESERVED) { reserved(f, w); return }
            if (w == "[[") DB[f] = LN
            if (w == "for" || w == "select") opens(f, "for")
        } else if (N[f] == 2 && (w == "do" || w == "{") && (A[f, 1] == "for" || A[f, 1] == "select")) {
            # for x do ...; for ((;;)) do ...
            N[f] = 0; reserved(f, w); return
        }
    }
    N[f]++
    A[f, N[f]] = w; AL[f, N[f]] = lit
    if (CRUDE) return
    if (N[f] == 2 && A[f, 1] == "function") { FN[w] = 1; N[f] = 0 }
    if (N[f] == 3 && w == "in" && A[f, 1] == "case") { opens(f, "esac"); PAT[f] = 1; N[f] = 0 }
}
function redirect(f, op, w, quoted) {
    if (op == ">") { RO[f] = 1; if (w ~ RAWDISK) hit("Write to raw disk device") }
    else if (op == "<") { if (index(w, "<(curl)") == 1) RF[f] = 1 }
    else if (op == "<<<") { HSF[f] = 1; HS[f] = w }
    else add_heredoc(f, w, quoted, op == "<<-")
}
# A digit word or {name} glued to a redirection operator (2>) is a
# descriptor.
function before_redirect(f) {
    if (IW[f] && !QF[f] && WB[f] ~ /^([0-9]+|[{][A-Za-z_][A-Za-z0-9_]*[}])$/) clear_word(f); else endword(f)
}
function endcmd(f,    h, d) {
    endword(f)
    if (RD[f] != "") { RD[f] = ""; bad() }
    if (N[f] == 0) {
        if (SF[f]) { PF[f] = 1; LF[f] = 1; SF[f] = 0; if (D[f]) KF[f, D[f]] = 1 }
        reset_cmd(f)
        return
    }
    CNT[f]++
    SHELL = 0; FETCH = 0; NAME = ""; TEXT = ""; AWAY = 0; WHERE = ""; VOUT = 0
    cmd(f, 1, N[f], 1)
    WH[f] = WHERE
    SI[f] = SI[f] || SHELL
    if (NAME in FILTER) for (d = 2; d <= N[f]; d++) {
        # cat <(...) | sh
        if (index(A[f, d], "<(curl)") == 1) FETCH = 1
        else if (A[f, d] ~ /^<\([0-9]+\)$/) TEXT = TEXT PT[substr(A[f, d], 3) + 0]
    }
    if (OS[f]) {
        # ... > >(sh)
        if (FETCH || PF[f]) remote()
        enqueue(TEXT != "" ? TEXT : ET[f], "sh")
    }
    if (SHELL) {
        if (PF[f] || RF[f]) remote()
        for (h = PH[f]; h <= NH; h++) if (HU[h] == PU[f] && !HOWN[h]) { HRUN[h] = 1; HC[h] = AWAY ? "" : CWD }
        if (HSF[f]) enqueue(HS[f], "sh")
        enqueue(ET[f], "sh")
    } else if (!(NAME in FILTER))
        # The heredoc is consumed here (python <<EOF | sh), not passed on.
        for (h = PH[f]; h <= NH; h++) if (HU[h] == PU[f]) HOWN[h] = 1
    if (SO[f] && NAME != "tee") {
        # Printed into a file, not into the pipe.
        for (h = PH[f]; h <= NH; h++) if (HU[h] == PU[f] && !HRUN[h]) HOWN[h] = 1
        TEXT = ET[f] = ""
    }
    CO[f] = TEXT != "" ? TEXT : (NAME in FILTER) ? ET[f] : ""
    if (TEXT != "" && CO[f] == TEXT && PC[f] == "") GTN[f]++
    # sort and the like pass all names on; grep and head choose some.
    PV[f] = VOUT || (PV[f] && NAME ~ /^(sort|uniq|tac|cat)$/ && (A[f, N[f]] == NAME || A[f, N[f]] ~ /^-./))
    if (FETCH) { PF[f] = 1; LF[f] = 1; if (D[f]) KF[f, D[f]] = 1 }
    if (TEXT != "") ET[f] = TEXT
    if (NAME == "cat" && N[f] == 1 && !RO[f] && NH >= PH[f] && HU[NH] == PU[f]) HO[f] = NH
    if (NAME != "" && NAME == PC[f] && NAME in FN) BOMB[f] = 1
    PC[f] = NAME
    reset_cmd(f)
}
function endpipe(f, background,    h) {
    endcmd(f)
    if (BOMB[f] && background) hit("Fork bomb")
    for (h = PH[f]; h <= NH; h++) if (HU[h] == PU[f]) {
        HDONE[h] = 1
        if (HREAD[h]) dispatch(h)
    }
    if (CO[f] != "" && (D[f] || NF_ > 1) && length(GT[f]) < 100000) GT[f] = GT[f] CO[f] "\n"
    reset_pipe(f)
}
# Parses up to term: ")" or the end of the text. Sets FETCHED (a curl or
# wget ran in it), OUTH (the heredoc it prints, if it is just "cat <<EOF")
# WHERE ("$(top)" or "$(pwd)" if it only prints that directory), OUTTEXT
# (what echo and printf in it print; OUTALL: and nothing else ran), STDINSH
# (a shell in it reads stdin) and H0 (the number of its first heredoc).
function list(term, piped,    f, t, p, cwd, at, h0, inpar) {
    at = LN; h0 = NH + 1; f = new_frame(piped)
    inpar = INPAR; INPAR = 0
    while ((t = tok()) != "") {
        if (!(t in SPEC)) { ap(f, t); continue }
        if (t == " " || t == "\t") { endword(f); continue }
        if (t == "\n") {
            endword(f)
            # `case x` may be followed by newlines before its `in`.
            if (!DB[f] && !PAT[f] && !(OP[f] && N[f] == 0) && !(N[f] == 2 && A[f, 1] == "case")) endpipe(f, 0)
            read_heredocs(term)
            continue
        }
        if (t == "\"") { double_quote(f); continue }
        if (t == "\047") { single_quote(f); continue }
        if (t == "\\") { escaped(f); continue }
        if (t == "$") { dollar(f, 0); continue }
        if (t == "`") { backtick(f, 0); continue }
        if (t == "#") { if (IW[f]) ap(f, t); else P = TN + 1; continue }
        if (t == "{" || t == "}") { ap(f, t); continue }
        if (t == ";") {
            endword(f)
            if (DB[f]) { DB[f] = 0; bad() }
            endpipe(f, 0)
            p = peek()
            if (p == ";" || (p == "&" && innermost(f) == "esac")) {
                while (peek() == ";" || peek() == "&") tok()
                if (innermost(f) == "esac") PAT[f] = 1; else bad()
            }
            continue
        }
        p = peek()
        if (DB[f] && !((t == "<" || t == ">") && p == "(")) {
            # Operators separate words here as elsewhere (]]&&), except in
            # the word after =~, which may hold ( ) and |.
            if (t == "(" && (RX[f] || (IW[f] && WB[f] ~ /[@!*+?]$/))) { parens(f); continue }
            if (t == "|" && RX[f]) { ap(f, t); continue }
            endword(f)
            if (DB[f]) continue
        }
        if (t == "|") {
            endword(f)
            if (PAT[f]) continue
            if (p == "|") { tok(); endpipe(f, 0); OP[f] = 1; continue }
            if (p == "&") tok()
            endcmd(f); OP[f] = 1
        } else if (t == "&") {
            endword(f)
            if (p == ">") { tok(); if (peek() == ">") tok(); RD[f] = ">"; SO[f] = 1 }
            else if (p == "&") { tok(); endpipe(f, 0); OP[f] = 1 }
            else endpipe(f, 1)
        } else if (t == ">") {
            if (p == "(") {
                tok(); list(")", PF[f]); own_heredocs(H0)
                if (STDINSH) OS[f] = 1
                ap(f, ">()"); continue
            }
            if (!IW[f] || QF[f] || WB[f] !~ /^([02-9]|[1-9][0-9]+|[{].*[}])$/) SO[f] = 1
            before_redirect(f)
            if (p == ">" || p == "|" || p == "&") tok()
            RD[f] = ">"
        } else if (t == "<") {
            if (p == "(") { tok(); ap(f, process_input()); continue }
            before_redirect(f)
            RD[f] = "<"
            if (p == ">" || p == "&") tok()
            else if (p == "<") {
                tok(); p = peek()
                if (p == "<") { tok(); RD[f] = "<<<" }
                else if (substr(p, 1, 1) == "-") { T[P] = substr(p, 2); RD[f] = "<<-" }
                else RD[f] = "<<"
            }
        } else if (t == "(") {
            if (PAT[f] && !IW[f]) continue
            # "if(", "!(", "for((": the word ends here.
            if (!PAT[f] && IW[f] && !QF[f] && RD[f] == "" && (WB[f] in BEFORE_PAREN) && at_start(f, WB[f])) endword(f)
            if (!IW[f] && p == "(" && arith()) {
                if (N[f]) ap(f, "(())"); else { CNT[f]++; OP[f] = 0; WH[f] = "" }
                continue
            }
            if (RD[f] == "" && (IW[f] ? (N[f] == 0 || (N[f] == 1 && A[f, 1] ~ /^(function|time)$/)) : N[f] == 1) && take_close()) {
                # f(), f (), function f(); also an empty array a=().
                if (!IW[f]) FN[A[f, 1]] = 1
                else if (WB[f] ~ /=$/) { ap(f, "()"); continue }
                else FN[WB[f]] = 1
                clear_word(f); N[f] = 0; OP[f] = 0
                continue
            }
            if (IW[f]) { parens(f); continue }
            p = PF[f]
            if (N[f]) { endcmd(f); p = 0 }
            cwd = CWD
            list(")", p)
            CWD = cwd
            CNT[f]++; OP[f] = 0; SF[f] = FETCHED; WH[f] = ""
            if (STDINSH) SI[f] = 1
            group_output(f, OUTTEXT, H0)
        } else if (t == ")") {
            endword(f)
            if (PAT[f]) { PAT[f] = 0; N[f] = 0; continue }
            if (term == ")") break
            bad(); endpipe(f, 0)
        }
    }
    endword(f)
    if (t == "" && term == ")") open_at(at)
    if (DB[f]) open_at(DB[f])
    if (D[f]) open_at(KL[f, 1])
    # Not a trailing && or |: nothing after it could be hidden.
    endpipe(f, 0)
    FETCHED = LF[f]
    OUTH = (CNT[f] == 1 && HO[f] && HREAD[HO[f]]) ? HO[f] : 0
    WHERE = CNT[f] == 1 ? WH[f] : ""
    OUTTEXT = GT[f]; sub(/\n+$/, "", OUTTEXT)
    OUTALL = OUTTEXT != "" && GTN[f] == CNT[f]
    STDINSH = SI[f]; H0 = h0; INPAR = inpar
    NF_--
}

# --- one simple command -----------------------------------------------
function join(f, i, e,    s) {
    for (; i <= e; i++) s = s (s == "" ? "" : " ") A[f, i]
    return s
}
# Does option x of command b take its value from the next word? In a short
# cluster the first letter that takes a value ends it (-uroot, -it -u x).
function takes(b, x,    i, c) {
    if (x ~ /^--/) {
        if (index(x, "=")) return 0
        if (b == "run") return !index(RUNFLAG, " " x " ")
        return index(OA[b], " " x " ") > 0
    }
    for (i = 2; i <= length(x); i++) {
        c = substr(x, i, 1)
        if (index(OA[b], " -" c " ")) return i == length(x)
    }
    return 0
}
# Index of the first word that is not an option of b. OPTS gets the options.
function skip(b, f, i, e) {
    OPTS = " "
    while (i <= e && A[f, i] ~ /^-./) {
        if (A[f, i] == "--") return i + 1
        OPTS = OPTS A[f, i] " "
        if (A[f, i] ~ /^--entrypoint=/) ENTRY = substr(A[f, i], 14)
        if (takes(b, A[f, i])) { i++; if (A[f, i - 1] == "--entrypoint") ENTRY = A[f, i] }
        i++
    }
    return i
}
# Does the first word that is a -c style option have a value to run, in the
# next word or after "="?
# Runs it and returns 1.
function run_option(f, i, e, re,    x, o) {
    for (; i <= e; i++) {
        x = o = A[f, i]
        if (sub(/^--[a-z]+=/, "", x)) sub(/=.*/, "", o); else x = A[f, i + 1]
        if (o !~ re || (o == A[f, i] && i == e)) continue
        enqueue(x, "sh")
        SHELL = reads_stdin(x)
        return 1
    }
    return 0
}
# What -I (or -i, --replace) among the options i..e of xargs replaces.
function replaced(f, i, e,    x, r) {
    for (; i <= e; i++) {
        x = A[f, i]
        if (sub(/^-[0oprtx]*I/, "", x)) r = x != "" ? x : A[f, ++i]
        else if (sub(/^(-[0prtx]*i|--replace=?)/, "", x)) r = x != "" ? x : "{}"
    }
    return r
}
# Is one of the words i..e the replaced name r itself, in a vital directory
# or with only wildcards after it? Not {}/name, a file below it.
function whole_name(f, i, e, r,    p, n) {
    for (; i <= e; i++) {
        p = A[f, i]; sub(/(\/+[.]?)+$/, "", p)
        p = bare(p); n = length(p) - length(r)
        if (n < 0 || substr(p, n + 1) != r) continue
        p = substr(p, 1, n)
        if (p ~ /^(\.?\/+)?$/ || vital(canon(p, AL[f, i]))) return 1
    }
    return 0
}
# Checks words i..e of frame f as one command. Sets SHELL if it is a shell
# that reads commands from stdin, FETCH if it downloads, NAME, and TEXT
# (what echo or printf prints). top: assignments here outlive the command.
function cmd(f, i, e, top,    x, b, ty, j, k, w) {
    for (;;) {
        w = 0
        while (i <= e && A[f, i] ~ /^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?[+]?=/) {
            if (A[f, i] == "PATH=") w = 1
            i++
        }
        if (i > e) { if (w && top) hit("PATH destruction"); return }
        top = 0
        x = A[f, i]
        if (index(x, "$(curl)") == 1) remote()
        b = x
        if (b ~ /\//) sub(/.*\//, "", b)
        sub(/\.exe$/, "", b)
        NAME = b
        if (b ~ /^(mkfs(\..*)?|newfs(_.*)?)$/) { check_mkfs(f, i + 1, e); return }
        if (!(b in TYPE)) return
        ty = TYPE[b]

        if (ty == "wrap") {
            i = skip(b, f, i + 1, e)
            if (b == "command" && OPTS ~ / -[pvV]*[vV]/) return
            if (b == "env") {
                if (A[f, i] == "-" && i <= e) i++
                if (OPTS ~ / (-[a-z0]*S|--split-string)/) { enqueue(split_string(f, i, e), "sh"); return }
            }
            if (b == "time") while (i <= e && A[f, i] in RESERVED) i++
            if (b == "timeout" || b == "gtimeout" || b == "chroot") i++
            if (b == "chroot" || (b == "sudo" && OPTS ~ / (-[a-zA-Z]*i|--login) /)) AWAY = 1
            if (i > e) { if (b == "sudo" && OPTS ~ / (-[a-zA-Z]*[si]|--shell|--login) /) SHELL = 1; return }
            continue
        }
        if (ty == "xargs") {
            NAME = ""; j = skip(b, f, i + 1, e)
            x = replaced(f, i + 1, j - 1)
            cmd(f, j, e, 0); SHELL = 0
            if (PV[f] && (NAME in TYPE) && TYPE[NAME] == "rm" && (x == "" || whole_name(f, j, e, x))) hit("Destructive rm command targeting root, home, or a system directory")
            return
        }
        if (ty == "ls") {
            for (j = i + 1; j <= e && A[f, j] ~ /^-/; j++) ;
            VOUT = j > e && vital(CWD)
            return
        }
        if (ty == "tmux") {
            # new-session and the like run a command, send-keys types one.
            i = skip(b, f, i + 1, e)
            if (i > e || A[f, i] !~ /^(new(-session|-window|w)?|split-window|splitw|respawn-(pane|window)|send(-keys)?)$/) return
            if (A[f, i] !~ /^send/) { enqueue(join(f, skip("tmux new", f, i + 1, e), e), "sh"); return }
            # The keys that end a line, between the texts of several lines.
            for (j = skip("tmux send", f, i + 1, e); j <= e; j++) if (A[f, j] ~ /^(Enter|KPEnter|C-[mj]|\^[MJ])$/) A[f, j] = "\n"
            enqueue(join(f, skip("tmux send", f, i + 1, e), e), "sh")
            return
        }
        if (ty == "join") {
            # watch, parallel: the words are joined and run by a shell.
            i = skip(b, f, i + 1, e)
            for (j = i; j <= e; j++) if (A[f, j] ~ /^:::/) break
            enqueue(join(f, i, j - 1), "sh"); return
        }
        if (ty == "optc") {
            # su, runuser, script, flock, nix-shell: a string after -c.
            if (b == "su" || b == "runuser") for (j = i + 1; j <= e; j++) if (A[f, j] ~ /^(-|-l|--login)$/) AWAY = 1
            if (run_option(f, i + 1, e, "^(-[a-z]*c|--command|--run)$")) return
            if (b == "su") { SHELL = 1; return }
            if (b == "nix-shell") return
            i = skip(b, f, i + 1, e)
            # flock FILE cmd, and script FILE cmd (BSD).
            if (b != "runuser") i++
            if (i > e) return
            continue
        }
        if (ty == "runner") {
            # Two-word wrappers: uv run, mise exec, direnv exec DIR, ...
            for (j = i + 1; j <= e && A[f, j] ~ /^-/; j++) if (takes(b, A[f, j])) j++
            if (j > e || !((b, A[f, j]) in RUNNER)) return
            k = RUNNER[b, A[f, j]]
            for (w = j + 1; w <= e; w++) if (A[f, w] == "--") break
            if ((b == "mise" || b == "npm") && run_option(f, j + 1, w <= e ? w : e, "^(-c|--command|--call)$")) return
            if (w <= e) i = w + 1
            else if (k == "--") return
            else i = skip(b, f, j + 1, e) + k
            continue
        }
        if (ty == "npx") {
            # Only -c among the options of npx itself: see "Limits".
            j = skip(b, f, i + 1, e) - 1
            run_option(f, i + 1, j < e ? j : e, "^(-c|--call)$")
            return
        }
        if (ty == "nix") {
            for (j = i + 1; j <= e; j++) if (A[f, j] ~ /^(-c|--command)$/) break
            i = j + 1
            continue
        }
        if (ty == "kubectl") {
            AWAY = 1
            for (j = i + 1; j <= e && A[f, j] !~ /^(exec|run|debug)$/; j++) if (A[f, j] == "--") return
            for (; j <= e; j++) if (A[f, j] == "--") break
            i = j + 1
            continue
        }
        if (ty == "docker") {
            AWAY = 1
            if (b !~ /compose/) i = skip("docker", f, i + 1, e)
            if (A[f, i] == "container" && i < e) i++
            w = 0
            if (A[f, i] ~ /compose$/) { i = skip("compose", f, i + 1, e); w = 1 }
            if (i > e) return
            ENTRY = ""
            if (A[f, i] == "exec") i = skip("dexec", f, i + 1, e) + 1
            else if (A[f, i] == "run" || A[f, i] == "create") {
                i = skip("run", f, i + 1, e)
                # The entrypoint takes the place of the image name.
                if (ENTRY != "" && i <= e) A[f, i] = ENTRY; else i++
            } else return
            continue
        }
        if (ty == "find") { check_find(f, i + 1, e); SHELL = 0; NAME = "find"; return }
        if (ty == "ssh") {
            AWAY = 1
            i = skip(b, f, i + 1, e) + 1
            w = OPTS
            i = skip(b, f, i, e)
            if (i > e) { SHELL = (w OPTS) !~ / -[a-zA-Z]*N/; return }
            x = join(f, i, e)
            enqueue(x, "sh")
            SHELL = reads_stdin(x)
            return
        }
        if (ty == "shell") { check_shell(f, i + 1, e); return }
        if (ty == "source") {
            i++
            if (index(A[f, i], "<(curl)") == 1 && i <= e) remote()
            if (i <= e) run_input(A[f, i])
            if (i <= e && A[f, i] == "/dev/stdin") SHELL = 1
            return
        }
        if (ty == "eval") { if (A[f, i + 1] == "--") i++; enqueue(join(f, i + 1, e), "sh"); return }
        if (ty == "trap") {
            if (i < e && A[f, i + 1] == "--") i++
            if (i < e && A[f, i + 1] !~ /^-/) enqueue(A[f, i + 1], "sh")
            return
        }
        if (ty == "printf") {
            if (A[f, i + 1] == "--") i++
            if (i < e && A[f, i + 1] != "-v") TEXT = format_text(f, i + 1, e)
            return
        }
        if (ty == "echo") {
            for (i++; i <= e && A[f, i] ~ /^-[neE]+$/; i++) ;
            TEXT = join(f, i, e)
            if (TEXT ~ /\\n/) gsub(/\\n/, "\n", TEXT)
            return
        }
        if (ty == "pwd") { WHERE = "$(pwd)"; return }
        if (ty == "fetch") { FETCH = 1; return }
        if (ty == "git") { check_git(f, skip("git", f, i + 1, e), e); return }
        if (ty == "rm") { check_rm(f, i + 1, e); return }
        if (ty == "chmod") { check_chmod(f, i + 1, e); return }
        if (ty == "cd") { change_dir(f, i + 1, e, b); return }
        if (ty == "write") {
            for (j = (b == "cp" ? e : i + 1); j <= e && j > i; j++) {
                x = A[f, j]
                if (b == "dd") { if (index(x, "of=") != 1) continue; x = substr(x, 4) }
                if (x ~ RAWDISK) hit(b == "dd" ? "dd to raw disk device" : "Write to raw disk device")
            }
            return
        }
        if (ty == "export") {
            for (j = i + 1; j <= e; j++) {
                if (b == "unset" && A[f, j] ~ /^-[a-z]*f/) return
                if (A[f, j] == (b == "unset" ? "PATH" : "PATH=")) hit("PATH destruction")
            }
            return
        }
        return
    }
}
# What printf prints: words i+1..e in the format in word i, which is used
# again while words are left.
function format_text(f, i, e,    fmt, s, out, c, used) {
    fmt = A[f, i]; gsub(/\\n/, "\n", fmt)
    do {
        used = 0; s = fmt
        while (match(s, /%[-+ #0-9.*]*[A-Za-z%]/)) {
            c = substr(s, RSTART + RLENGTH - 1, 1)
            out = out substr(s, 1, RSTART - 1)
            if (c == "%") out = out "%"
            else if (i < e) { out = out A[f, ++i]; used = 1 }
            s = substr(s, RSTART + RLENGTH)
        }
        out = out s
    } while (i < e && used && length(out) < 100000)
    return out
}
# Runs what <( ) prints, for the shell that got it as a file.
function run_input(w) { if (w ~ /^<\([0-9]+\)$/) enqueue(PT[substr(w, 3) + 0], "sh") }
# env -S "cmd args" rest: the string and the remaining words.
function split_string(f, i, e,    j, s) {
    for (j = i - 1; j > 0; j--) {
        if (A[f, j] ~ /^(-[a-z0]*S|--split-string)$/) return join(f, j + 1, e)
        if (A[f, j] ~ /^(-[a-z0]*S|--split-string=)/) {
            s = A[f, j]; sub(/^(-[a-z0]*S|--split-string=)/, "", s)
            return s " " join(f, j + 1, e)
        }
    }
    return ""
}
# Is this command line a shell reading stdin (ssh host "sudo bash -s")?
# Split on blanks only, and without reporting anything.
function reads_stdin(s,    g, n, i, t, r, probe) {
    g = new_frame(0)
    probe = PROBE
    n = split(s, t, " ")
    for (i = 1; i <= n; i++) { A[g, i] = t[i]; AL[g, i] = 0 }
    PROBE = 1; SHELL = 0
    cmd(g, 1, n, 0)
    r = SHELL
    PROBE = probe; FETCH = 0; TEXT = ""; NF_--
    return r
}
function check_shell(f, i, e,    c, s, x) {
    for (; i <= e; i++) {
        x = A[f, i]
        if (x == "--") { i++; break }
        if (x !~ /^[-+]./) break
        if (x == "--version" || x == "--help") return
        if (x ~ /^-[a-zA-Z]*n/) return
        if (x ~ /^-[a-zA-Z]*c/) c = 1
        if (x ~ /^-[a-zA-Z]*s/) s = 1
        if (x ~ /^[-+][a-zA-Z]*[oO]$/ || x == "--rcfile" || x == "--init-file") i++
    }
    if (c) { if (i <= e) { enqueue(A[f, i], "sh"); SHELL = reads_stdin(A[f, i]) }; return }
    if (s || i > e || A[f, i] == "-" || A[f, i] == "/dev/stdin") { SHELL = 1; return }
    if (index(A[f, i], "<(curl)") == 1) remote()
    run_input(A[f, i])
}
# find START... TESTS -exec CMD {} or -delete. With no test that narrows
# the choice, {} is everything below the start: judged like the start.
function check_find(f, i, e,    j, k, w, x, s, first, last, all, found, lit, acts) {
    while (i <= e && A[f, i] ~ /^-([HLPEXdsx]+|O[0-9]|-)$/) i++
    first = i
    while (i <= e && A[f, i] !~ /^([-(!]|$)/) i++
    last = i - 1; all = 1
    for (j = i; j <= e; j++) {
        x = A[f, j]
        if (x ~ /^-(exec|ok)(dir)?$/) {
            for (k = j + 1; k <= e && A[f, k] != ";" && A[f, k] != "+"; k++) ;
            NAME = ""
            cmd(f, j + 1, k - 1, 0)
            found = all && (NAME in TYPE) && TYPE[NAME] == "rm"
            for (w = j + 1; found && w < k; w++) if (A[f, w] == "{}") {
                for (s = first; s <= last || s == first; s++) {
                    lit = AL[f, w]
                    if (last < first) A[f, w] = "."; else { A[f, w] = A[f, s]; AL[f, w] = AL[f, s] }
                    check_rm(f, w, w)
                    A[f, w] = "{}"; AL[f, w] = lit
                }
            }
            j = k; acts = 1
        } else if (x == "-delete" && all) {
            acts = 1
            for (s = first; s <= last || s == first; s++)
                if (start_vital(f, s, last))
                    hit("Destructive find -delete targeting root, home, or a system directory")
        } else if (x == "-maxdepth" || x == "-mindepth" || (x == "-type" && A[f, j + 1] ~ /^[fd]$/)) j++
        else if (x ~ /^-i?(name|path)$/ && A[f, j + 1] ~ /^[*]+$/) j++
        else if (x !~ /^(-(mount|xdev|depth|d|print|print0|ls|follow|noleaf|a|and|delete)|[()])$/) all = 0
    }
    # Printed names: for find ~ | xargs rm.
    if (all && !acts) for (s = first; s <= last || s == first; s++) if (start_vital(f, s, last)) VOUT = 1
}
# Is start directory s of a find a vital one? Without any, it is ".".
function start_vital(f, s, last) {
    return s > last ? vital(bare(canon(".", 0))) : vital(bare(canon(A[f, s], AL[f, s])))
}
function check_mkfs(f, i, e,    x) {
    for (; i <= e; i++) {
        x = A[f, i]
        if ((x ~ /^\/dev\// && x !~ /^\/dev\/shm\//) || x ~ /^\$/) hit("Format filesystem")
    }
}
function check_chmod(f, i, e,    n, j, m, c, who) {
    while (i <= e && (A[f, i] ~ /^-[RvfcHLPh]+$/ || A[f, i] ~ /^--/)) {
        if (A[f, i] ~ /^--reference/) return
        i++
    }
    if (i > e) return
    m = A[f, i]
    if (m ~ /^0*[24-6]?777$/) hit("chmod 777")
    n = split(m, c, "[,]")
    for (j = 1; j <= n; j++) {
        if (c[j] !~ /^[ugoa]*[+=][rwxXst]+$/) continue
        who = c[j]; sub(/[+=].*/, "", who)
        if (who ~ /[ao]/ && c[j] ~ /[+=].*r/ && c[j] ~ /[+=].*w/ && c[j] ~ /[+=].*x/) hit("chmod 777 (" m ")")
    }
}

# --- paths ------------------------------------------------------------
# Absolute, normalised form of a path word, or "" if it cannot be known.
function canon(v, lit,    c, n, i, out, k, u) {
    if (v == "" || length(v) > 4096) return ""
    if (!lit && v ~ /^(\$PWD|\$\(pwd\))(\/|$)/) {
        if (CWD == "") return ""
        u = v; sub(/^[^\/]*/, "", u)
        v = CWD u
    }
    if (!lit && v ~ /^~/) {
        u = v; sub(/\/.*/, "", u)
        if (u != "~" && u != "~" USER) return ""
        v = HOME substr(v, length(u) + 1)
    } else if (!lit && (v == "$HOME" || index(v, "$HOME/") == 1)) v = HOME substr(v, 6)
    else if (v !~ /^\//) {
        if (CWD == "" || v ~ /^[$<]/) return ""
        v = CWD "/" v
    }
    n = split(v, c, "[/]")
    for (i = 1; i <= n; i++) {
        if (c[i] == "" || c[i] == ".") continue
        if (c[i] == "..") { if (k > 0) k--; continue }
        c[++k] = c[i]
    }
    for (i = 1; i <= k; i++) out = out "/" c[i]
    return out == "" ? "/" : out
}
# An unknown path ("") is not a vital one.
function vital(p) {
    if (p == "") return 0
    return p == "/" || p in SYSTEM || index(HOME "/", p "/") == 1
}
# p without trailing parts that are only wildcards: *, .*, ??*, .[!.]*,
# [a-z]*, **/*, !(keep), and zsh qualifiers as in *(D).
function bare(p,    last, n) {
    while (p != "" && p != "/") {
        last = p; sub(/.*\//, "", last); n = length(last)
        gsub(/\[[^]]*\]/, "?", last)
        if (last !~ /[*?]|!\(\)/ || last !~ /^[*?.,!^(){}]+$/) return p
        p = substr(p, 1, length(p) - n - 1)
        if (p == "") p = "/"
    }
    return p
}
# {a,b} in v: the resulting words go to BR[1..BN], at most 64.
function braces(v,    a, i, j, n, c, depth, alt, from, len) {
    len = length(v)
    if (len <= 1024 && v ~ /[{].*,.*[}]/) for (a = 1; a < len; a++) {
        if (substr(v, a, 1) != "{" || (a > 1 && substr(v, a - 1, 1) == "$")) continue
        depth = 0; n = 0; from = a + 1
        for (i = a; i <= len; i++) {
            c = substr(v, i, 1)
            if (c == "{") depth++
            else if (c == "," && depth == 1) { alt[++n] = substr(v, from, i - from); from = i + 1 }
            else if (c == "}" && --depth == 0) break
        }
        if (depth || !n) continue
        alt[++n] = substr(v, from, i - from)
        for (j = 1; j <= n && BN < 64; j++) braces(substr(v, 1, a - 1) alt[j] substr(v, i + 1))
        return
    }
    BR[++BN] = v
}
function check_rm(f, i, e,    p, k, opts) {
    opts = 1
    for (; i <= e; i++) {
        if (opts && A[f, i] == "--") { opts = 0; continue }
        if (opts && A[f, i] ~ /^-/) continue
        BN = 0; braces(A[f, i])
        for (k = 1; k <= BN; k++) {
            p = canon(BR[k], AL[f, i])
            if (vital(bare(p))) hit("Destructive rm command targeting root, home, or a system directory")
        }
    }
}
function change_dir(f, i, e, b) {
    if (PROBE) return
    while (i <= e && A[f, i] ~ /^-[LPe@-]+$/) i++
    if (b == "popd" || (i > e && b != "cd") || A[f, i] == "-" && i <= e) { CWD = ""; return }
    CWD = i > e ? HOME : canon(A[f, i], AL[f, i])
}

# --- git --------------------------------------------------------------
# Reads the options of a git subcommand from words i..e into G: short and
# long names set G[name]; other words go to GA[1..GN], GD is how many came
# before "--". valued: options that take a value.
function git_args(f, i, e, valued,    x, k, c, only) {
    split("", G); GN = 0; GD = -1
    for (; i <= e; i++) {
        x = A[f, i]
        if (only || x !~ /^-./) { GA[++GN] = x; continue }
        if (x == "--") { only = 1; GD = GN; continue }
        if (x ~ /^--/) {
            c = x; sub(/=.*/, "", c); G[c] = 1
            if (c == x && index(valued, " " x " ")) i++
            continue
        }
        for (k = 2; k <= length(x); k++) {
            c = "-" substr(x, k, 1); G[c] = 1
            if (index(valued, " " c " ")) { if (k == length(x)) i++; break }
        }
    }
}
# . ./ .. ../.. * :/ and the like, $PWD, $(pwd), and
# $(git rev-parse --show-toplevel), written $(top) here.
function whole_tree(    k, w) {
    for (k = 1; k <= GN; k++) {
        w = GA[k]
        if (sub(/^(\$PWD|\$\((pwd|top)\))\/*/, "", w) && w == "") return 1
        if (w ~ /^(\.\.?\/+)*(\.\.?|[*]+)?\/*$/ || w in ALLPATHS) return 1
    }
    return 0
}
function check_git(f, i, e,    s, k, r) {
    if (i > e) return
    s = A[f, i]; i++
    if (s == "push") {
        git_args(f, i, e, " -o --push-option --repo --receive-pack --exec --recurse-submodules ")
        if (("--force" in G) || ("-f" in G)) hit("git push --force")
        if ("--mirror" in G) hit("git push --mirror (force-updates and deletes remote refs)")
        for (k = 1; k <= GN; k++) {
            r = GA[k]
            if (r ~ /^\+/) hit("git push +refspec (force update)")
            if (r ~ /^:/) r = substr(r, 2)
            else if (k == 1 || !(("--delete" in G) || ("-d" in G))) continue
            sub(/^refs\/heads\//, "", r)
            if (r ~ /^(main|master|trunk|develop)$/) hit("git push deletes the remote branch " r)
        }
    } else if (s == "reset") {
        git_args(f, i, e, "")
        if ("--hard" in G) hit("git reset --hard")
    } else if (s == "clean") {
        git_args(f, i, e, " -e --exclude ")
        if (("-n" in G) || ("--dry-run" in G)) return
        if (("-f" in G) || ("--force" in G)) hit("git clean -f")
    } else if (s == "checkout") {
        git_args(f, i, e, " -b -B --orphan --conflict --pathspec-from-file ")
        if (("-p" in G) || ("--patch" in G)) return
        if (("-f" in G) || ("--force" in G)) hit("git checkout -f (discards all changes)")
        if (("--ours" in G) || ("--theirs" in G)) return
        if (whole_tree()) hit("git checkout . (discards all changes)")
    } else if (s == "switch") {
        git_args(f, i, e, " -c -C --create --force-create --orphan --conflict ")
        if (("-f" in G) || ("--force" in G) || ("--discard-changes" in G)) hit("git switch --discard-changes")
    } else if (s == "restore") {
        git_args(f, i, e, " -s --source --conflict --pathspec-from-file ")
        if (("-p" in G) || ("--patch" in G) || ("--ours" in G) || ("--theirs" in G)) return
        if ((("-S" in G) || ("--staged" in G)) && !(("-W" in G) || ("--worktree" in G))) return
        if (whole_tree()) hit("git restore . (discards all changes)")
    } else if (s == "submodule") {
        while (i <= e && A[f, i] ~ /^-/) i++
        if (i > e || A[f, i] != "foreach") return
        AWAY = 1
        i++
        while (i <= e && A[f, i] ~ /^-/) i++
        enqueue(join(f, i, e), "sh")
    } else if (s == "rebase") {
        AWAY = 1
        for (; i <= e; i++) {
            r = A[f, i]
            if (r == "--exec" || r ~ /^-[a-z]*x$/) enqueue(A[f, ++i], "sh")
            else if (sub(/^(--exec=|-x)/, "", r)) enqueue(r, "sh")
        }
    } else if (s == "rev-parse" && A[f, i] == "--show-toplevel" && i == e) WHERE = "$(top)"
    else if (s == "bisect" && A[f, i] == "run" && i < e) cmd(f, i + 1, e, 0)
}

# --- tables -----------------------------------------------------------
function set(arr, words,    n, i, t) { n = split(words, t, " "); for (i = 1; i <= n; i++) arr[t[i]] = 1 }
function types(ty, words,    n, i, t) { n = split(words, t, " "); for (i = 1; i <= n; i++) TYPE[t[i]] = ty }
BEGIN {
    SPECIAL = "[ \t\"\047\\\\$`()<>;&|#{}]"
    # Not split(): with a one-character separator, the awk on macOS also
    # splits at every newline, which would lose the newline entry.
    s = " \t\n\"\047\\$`()<>;&|#{}"
    for (i = 1; i <= length(s); i++) SPEC[substr(s, i, 1)] = 1
    RAWDISK = "^/dev/r?(disk|sd|nvme|hd|vd|xvd|mmcblk|md|dm-|mapper/)"
    set(RESERVED, "! { } if then elif else fi while until do done esac coproc")
    set(FILTER, "cat tee sed envsubst tr grep head tail")
    set(STARTER, "{ if while until for select case [[ ! coproc")
    set(BEFORE_PAREN, "! { if then elif else while until do time for select coproc")
    set(ALLPATHS, ":/ :/. :/* : :. :(top) :(top). :(top)*")
    set(SYSTEM, "/bin /boot /dev /etc /home /lib /lib64 /opt /proc /root /sbin /sys /usr /var")
    set(SYSTEM, "/media /mnt /nix /run /srv /opt/homebrew /var/lib")
    set(SYSTEM, "/usr/bin /usr/include /usr/lib /usr/lib64 /usr/libexec /usr/local /usr/local/bin /usr/local/lib /usr/sbin /usr/share")
    set(SYSTEM, "/Users /System /Library /Applications /Volumes /private /private/etc /private/var")

    types("wrap", "sudo doas env command builtin exec nohup time gtime nice ionice timeout gtimeout")
    types("wrap", "stdbuf setsid chroot caffeinate arch strace unbuffer chronic busybox")
    types("wrap", "noglob nocorrect systemd-run screen")
    types("tmux", "tmux"); types("ls", "ls gls")
    types("xargs", "xargs gxargs")
    types("join", "watch parallel")
    types("optc", "su runuser script flock nix-shell")
    types("runner", "mise uv poetry pipenv bundle npm pnpm op doppler direnv aws-vault chamber")
    types("nix", "nix"); types("npx", "npx")
    types("kubectl", "kubectl oc")
    types("docker", "docker podman nerdctl docker-compose podman-compose")
    types("find", "find gfind")
    types("ssh", "ssh autossh")
    types("shell", "sh bash zsh dash ksh mksh ash fish csh tcsh $SHELL ${SHELL} $BASH")
    types("source", "source .")
    types("eval", "eval"); types("trap", "trap"); types("echo", "echo"); types("printf", "printf")
    types("fetch", "curl wget"); types("pwd", "pwd")
    types("git", "git"); types("rm", "rm grm"); types("chmod", "chmod gchmod")
    types("cd", "cd pushd popd")
    types("write", "dd tee cp")
    types("export", "export unset declare typeset readonly local")

    # Two-word wrappers: how many words precede the command, or "--" if
    # the command always follows a "--".
    RUNNER["mise", "exec"] = "--"; RUNNER["mise", "x"] = "--"
    RUNNER["uv", "run"] = 0; RUNNER["poetry", "run"] = 0; RUNNER["pipenv", "run"] = 0
    RUNNER["bundle", "exec"] = 0; RUNNER["npm", "exec"] = 0; RUNNER["pnpm", "exec"] = 0
    RUNNER["op", "run"] = "--"; RUNNER["doppler", "run"] = "--"
    RUNNER["direnv", "exec"] = 1; RUNNER["aws-vault", "exec"] = 1; RUNNER["chamber", "exec"] = 1

    # Options whose value is the next word.
    OA["sudo"] = " -u -g -C -h -p -r -t -U -T -R -D --user --group --host --prompt --role --type --other-user --chdir --chroot --close-from --command-timeout "
    OA["doas"] = " -u -C "
    OA["env"] = " -u -C -P --unset --chdir "
    OA["exec"] = " -a "
    OA["time"] = " -f -o --format --output "; OA["gtime"] = OA["time"]
    OA["nice"] = " -n --adjustment "
    OA["ionice"] = " -c -n -p --class --classdata "
    OA["timeout"] = " -s -k --signal --kill-after "; OA["gtimeout"] = OA["timeout"]
    OA["stdbuf"] = " -i -o -e --input --output --error "
    OA["systemd-run"] = " -p -u -H -M -E --property --unit --uid --gid --slice --working-directory --setenv --description --host --machine --nice --on-active --on-boot --on-calendar --service-type "
    OA["screen"] = " -S -c -e -h -p -s -t -T "
    OA["tmux"] = " -c -f -L -S -T "
    OA["tmux new"] = " -c -e -F -f -l -n -p -s -t -x -y -N "
    OA["tmux send"] = " -c -N -t "
    OA["npx"] = " -c -p -w --call --package --workspace "
    OA["caffeinate"] = " -t -w "
    OA["strace"] = " -e -o -p -s -u -P "
    OA["xargs"] = " -I -n -L -P -s -E -d -a -J -R -S --max-args --max-procs --max-lines --max-chars --delimiter --arg-file "
    OA["gxargs"] = OA["xargs"]
    OA["watch"] = " -n --interval "
    OA["parallel"] = " -j -N -a -S -I --jobs --joblog --results --timeout --colsep "
    OA["flock"] = " -w -E --timeout --wait --conflict-exit-code "
    OA["script"] = " -t -T -E -I -O -B -m "
    OA["runuser"] = " -u -g -G --user --group "
    OA["mise"] = " -C -E -j --cd --env --jobs "
    OA["uv"] = " -p --python --with --with-requirements --with-editable --extra --group --directory --project --env-file --package --index-url "
    OA["poetry"] = " -C -P --directory --project "
    OA["npm"] = " -w -p --workspace --package --prefix "
    OA["pnpm"] = " -C -F --dir --filter "
    OA["aws-vault"] = " -d --duration --region "
    OA["docker"] = " -H -c -l --host --context --config --log-level --connection --url "
    OA["compose"] = " -f -p --file --project-name --profile --env-file --project-directory --ansi --progress --parallel "
    OA["dexec"] = " -e -u -w --env --user --workdir --env-file --detach-keys --index "
    OA["run"] = " -a -c -e -h -l -m -p -u -v -w "
    RUNFLAG = " --rm --init --privileged --read-only --interactive --tty --detach --publish-all --no-healthcheck --sig-proxy --oom-kill-disable --quiet --replace --tls-verify --build --no-deps --service-ports --use-aliases --remove-orphans --quiet-pull --no-TTY --rmi --no-hosts --env-host --http-proxy "
    OA["ssh"] = " -b -B -c -D -E -e -F -I -i -J -L -l -m -O -o -p -Q -R -S -W -w "; OA["autossh"] = OA["ssh"] " -M "
    OA["git"] = " -C -c --git-dir --work-tree --namespace --config-env --super-prefix "

    HOME = ENVIRON["HOME"]
    if (HOME !~ /^\/./) HOME = "/~home"
    HOME = canon(HOME, 1)
    USER = HOME; sub(/.*\//, "", USER)

    if (!self_test()) { BROKEN = "self-test"; exit 0 }
}
# Parses a fixed text in which each kind of separator and quote stands
# right before a command that must be reported. An awk that splits,
# matches or counts differently fails here instead of allowing commands.
function self_test(    s, n, i, want) {
    s = "a \047b\n;\047 \"c\nd\"\nunset PATH\nb # it\047s\nunset PATH;unset PATH\n"
    s = s "a|unset\tPATH\na&unset PATH\na&&unset PATH\n(unset PATH)\n{ unset PATH; }\n"
    s = s "a $(unset PATH) `unset PATH` \"$(unset PATH)\"\nunset \\\nPATH\n"
    s = s "cat <<\047X\047 >b\nit\047s $(unset PATH)\nunset PATH\nX\nunset PATH>b\nunset \047PATH\047\n"
    s = s "[[ a ]]&&unset PATH\n([[ a =~ (b|c) ]])\nunset PATH\nb=\"${a//\047\"\047/}\"\nunset PATH\n"
    s = s "b=`a # it\047s`;unset PATH\nfor ((;;)) do unset PATH; done\n"
    s = s "chmod u+x,a+rwx b\nrm -rf /tmp/../\na\n"
    PROBE = 1; HITS = ""; OPENL = 0; DIALECT = 1
    NL = split(s, L, "\n")
    parse("sh", "")
    for (i = 1; i <= 19; i++) want = want "PATH destruction/"
    want = want "chmod 777 (u+x,a+rwx)/Destructive rm command targeting root, home, or a system directory/"
    n = (HITS == want && LN > NL && !OPENL)
    PROBE = 0; HITS = ""; NL = 0; NQ = 0
    split("", L); split("", FN)
    AMBIG = 0; NCH = 0
    return n
}
# CR: a CRLF line end is a line end.
{ sub(/\r$/, ""); gsub(/\001/, ""); L[++NL] = $0 }
function parse(mode, cwd) {
    LN = 1; LOADED = 0; TOFF = 0; LTOP = NL; NF_ = 0; HNEXT = NH + 1
    CWD = cwd; ATLINE = 0; NOARITH = 0; AWAY = 0; INPAR = 0
    if (mode == "text") expansions(); else list("", 0)
}
END {
    # Allow only what was read and parsed to the end.
    if (BROKEN == "" && L[NL] != "cpf-end-of-command") BROKEN = "input cut short"
    if (BROKEN != "") { print "broken " BROKEN; exit 0 }
    NL--
    finish("sh", "")
    for (q = 1; q <= NQ; q++) {
        NL = split(QT[q], L, "\n")
        QT[q] = ""
        finish(QM[q], QC[q])
    }
    print "ok"
}
# Judges the text in L. Quotes that the shells read differently (AMBIG, see
# inner_quote) are read in each way, and a dangerous command in any reading
# counts, but only what the shell with that reading would run: everything
# if the text is closed in it, else the lines before the unclosed part.
function finish(mode, cwd,    i, n, from, closed, held, maybe, first) {
    CRUDE = (mode == "crude")
    SUFFIX = (CRUDE || mode == "line") ? " (unclosed quote or group in the command, so each line was judged on its own)" : ""
    if (mode == "inner") SUFFIX = " (a line inside ${ }, judged on its own)"
    split("", MARKED)
    for (DIALECT = 1; DIALECT <= 3; DIALECT++) {
        OPENL = 0; AMBIG = 0; HELD = ""; NCH = 0; first = NQ + 1
        split("", INNER)
        parse(mode, cwd)
        if (LN <= NL) { print "broken stopped at line " LN " of " NL; exit 0 }
        while (NCH) { L[CHANGED[NCH]] = CHANGEDTO[NCH]; NCH-- }
        if (HELD != "" && (!OPENL || HELDL < OPENL)) { print "block " HELD; exit 0 }
        if (OPENL) {
            if (!from || OPENL < from) from = OPENL
            if (HELD != "" && held == "") held = HELD
            # What the unclosed part would run: set aside.
            n = first - 1
            for (i = first; i <= NQ; i++) {
                if (QL[i] < OPENL) { QT[++n] = QT[i]; QM[n] = QM[i]; QC[n] = QC[i]; QL[n] = QL[i]; continue }
                delete QUEUED[QT[i], QM[i], QC[i]]
                MT[++maybe] = QT[i]; MM[maybe] = QM[i]; MC[maybe] = QC[i]
            }
            NQ = n
        } else {
            closed = 1
            for (i in INNER) MARKED[i] = 1
        }
        if (!AMBIG) break
    }
    AMBIG = 0
    if (!closed) {
        if (held != "") { print "block " held; exit 0 }
        for (i = 1; i <= maybe; i++) enqueue_at(MT[i], MM[i], MC[i])
        if (!CRUDE) rescan(mode, from)
    }
    if (mode == "sh" || mode == "text") for (i in MARKED) enqueue_at(L[i], "inner", "")
}
# The safety net: see the header. Lines first as they are; a line that is
# itself unclosed again without quotes, with every bracket as a separator.
function rescan(mode, from,    i, s) {
    if (mode == "line" || mode == "inner") {
        s = L[1]
        gsub(/\$\{HOME\}/, "$HOME", s)
        gsub(/["\047\\]/, "", s)
        gsub(/\[\[|\]\]|<<|#/, " ", s)
        gsub(/[`(){}]/, ";", s)
        enqueue_at(s, "crude", "")
        return
    }
    for (i = from; i <= NL; i++) {
        s = L[i]
        while (i < NL && match(s, /\\+$/) && RLENGTH % 2) s = substr(s, 1, length(s) - 1) " " L[++i]
        enqueue_at(s, "line", "")
    }
}
'
}

# The last line is a marker: awk allows nothing unless it has seen it.
VERDICT=$(scan_command <<<"$COMMAND"$'\n'"cpf-end-of-command")

case "$VERDICT" in
    ok) exit 0 ;;
    "block "*)
        echo "BLOCKED: ${VERDICT#block }" >&2
        echo "Command: $COMMAND" >&2
        exit 2
        ;;
    *)
        [[ -z "$VERDICT" ]] || echo "cpf: validate-bash: awk ($(command -v awk)): ${VERDICT#broken }" >&2
        echo "cpf: validate-bash internal error; blocking (line $LINENO)" >&2
        exit 2
        ;;
esac
