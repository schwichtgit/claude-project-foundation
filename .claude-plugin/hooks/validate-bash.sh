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
#     git submodule foreach, a heredoc, here-string or echo/printf fed to
#     a shell or to ssh.
#   - Wrappers are looked through: sudo doas env command exec nohup time
#     nice timeout xargs find -exec, docker/podman/kubectl exec and run,
#     mise exec, uv run, ... (tables at the end of the awk program).
#
# Policy (what is blocked):
#   rm         any argument that resolves to /, the home directory (~,
#              $HOME, ${HOME}, its literal path), a parent of it, a
#              top-level system directory (/usr, /etc, ...), or a bare
#              wildcard directly in one of these. A preceding literal
#              `cd` counts (cd / && rm -rf *).
#   git push   -f, --force, a short cluster with f (-uf), +refspec,
#              --mirror; deleting main, master, trunk or develop on the
#              remote (--delete, -d, :main). Allowed: --force-with-lease,
#              --force-if-includes, deleting any other branch.
#   git        reset --hard; clean with -f unless -n/--dry-run is given;
#              checkout -f; switch -f/--discard-changes; checkout or
#              restore of the whole tree (. ./ :/ *), with or without a
#              tree-ish. Allowed: restore --staged only, -p/--patch,
#              --ours/--theirs (conflict resolution), named paths.
#   chmod      777 (0777, 2777, 4777, ...) and symbolic modes that give
#              everyone rwx (a+rwx). Allowed: 1777 (sticky, as /tmp).
#   disks      mkfs on /dev/* or on a variable, dd of=, tee, cp and
#              redirects onto a raw disk. Allowed: plain image files.
#   PATH       unset PATH; PATH= or export PATH= (empty). Allowed: the
#              one-command form `PATH= cmd`.
#   curl|sh    a pipeline with curl or wget that ends in a shell reading
#              stdin; sh -c "$(curl ...)", eval, sh <(curl ...),
#              source <(curl ...).
#   fork bomb  a function that pipes itself into itself in the background.
#
# Limits (not seen, by design): deliberate obfuscation; values of
# variables ($DIR/* with DIR empty); aliases, git aliases and git config;
# scripts, including one written by a heredoc and run later; code in other
# languages (python -c, node -e, a python heredoc), and curl piped into
# those; find -delete; wrappers missing from the tables; a group or loop
# feeding a shell ({ curl x; } | sh). A container is judged like the host.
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
#     ("cpf: validate-bash internal error; blocking (line N)").

trap 'echo "cpf: validate-bash internal error; blocking (line $LINENO)" >&2; exit 2' ERR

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
    gsub(/\002/, "\\\\", s)
    print "." s
}'
}

unreadable() {
    echo "cpf: validate-bash: $1; blocking" >&2 || true
    exit 2
}

# With stdin closed, the pipe of $(cat) would become cat's own stdin, and it
# would wait for itself.
{ : 3<&0; } 2>/dev/null || unreadable "the hook input could not be read (stdin is closed)"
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
            if [[ "$INPUT" =~ ^[[:space:]]*\{ && ! "$INPUT" =~ \}[[:space:]]*$ ]]; then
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
function hit(r) { if (PROBE) { HITS = HITS r "/"; return }; print "block " r; exit 0 }
function remote() { hit("Pipe remote content to shell") }
function enqueue(s, mode) { if (!PROBE && s != "") { QT[++NQ] = s; QM[NQ] = mode } }

# --- tokens -----------------------------------------------------------
function load(    s) {
    s = L[LN]
    gsub(SPECIAL, "\001&\001", s)
    TN = split(s, T, "\001"); P = 1; LOADED = LN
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
function single_quote(f,    t) {
    IW[f] = 1; QF[f] = 1
    while ((t = tok()) != "" && t != "\047") {
        literal_start(f, t, "^[~$]"); ap(f, t)
        if (t == "\n") plain_lines(f, "\047")
    }
}
# Inside a quote, at the start of a line: take whole lines without any of
# the characters that matter there (a shortcut for long quoted text).
function plain_lines(f, re) {
    while (LN < NL && L[LN] !~ re) { ap(f, L[LN] "\n"); LN++ }
}
function ansi_quote(f,    t, c) {
    IW[f] = 1; QF[f] = 1
    while ((t = tok()) != "" && t != "\047") {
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
function double_quote(f,    t) {
    IW[f] = 1; QF[f] = 1
    while ((t = tok()) != "" && t != "\"") {
        if (t == "\\") {
            t = tok()
            if (t == "\n" || t == "") continue
            if (t == "$") literal_start(f, t, "^[$]")
            if (t ~ /^["\\$`]/) ap(f, t); else ap(f, "\\" t)
        } else if (t == "$") dollar(f, 1)
        else if (t == "`") substitution(f, "`")
        else {
            literal_start(f, t, "^~"); ap(f, t)
            if (t == "\n") plain_lines(f, "[\"\\\\$`]")
        }
    }
}
# After "$": $( ), $(( )), ${ }, $\047 \047, or a plain variable.
function dollar(f, quoted,    t, line, pos) {
    t = peek()
    if (t == "(") {
        tok()
        if (peek() == "(") {
            line = LN; pos = P
            tok()
            if (arith()) { ap(f, "$(())"); return }
            rewind(line, pos)
        }
        substitution(f, ")"); return
    }
    if (t == "{") { tok(); parameter(f, quoted); return }
    if (!quoted && t == "\047") { tok(); ansi_quote(f); return }
    if (!quoted && t == "\"") return
    if (t == "#") { tok(); ap(f, "$#"); return }
    ap(f, "$")
}
function substitution(f, term,    cwd) {
    IW[f] = 1
    cwd = CWD
    list(term)
    CWD = cwd
    if (OUTH) ap(f, body(OUTH))
    else ap(f, FETCHED ? "$(curl)" : "$()")
}
# Inside (( )) or $(( )), both opening parentheses consumed. Returns 0 if
# this is not arithmetic after all: $((cmd) | cmd).
function arith(    g, t, depth) {
    g = new_frame(); depth = 2
    while ((t = tok()) != "") {
        if (t == "$") dollar(g, 1)
        else if (t == "`") substitution(g, "`")
        else if (t == "(") depth++
        else if (t == ")") {
            if (--depth == 0) break
            if (depth == 1 && peek() != ")") break
        }
        clear_word(g)
    }
    NF_--
    return depth == 0
}
# ${...}; ${HOME}, ${HOME:?} and the like become $HOME.
function parameter(f, quoted,    g, t, v) {
    g = new_frame()
    while ((t = tok()) != "" && t != "}") {
        if (t == "\\") { t = tok(); ap(g, "\\" t) }
        else if (t == "$") dollar(g, quoted)
        else if (t == "`") substitution(g, "`")
        else if (t == "\"") double_quote(g)
        else if (t == "\047" && !quoted) single_quote(g)
        else ap(g, t)
    }
    v = WS[g] WB[g]
    NF_--
    if (v ~ /^HOME(:?[-=?].*|%%?\/)?$/) ap(f, "$HOME")
    else ap(f, "${" v "}")
}
# Parentheses that belong to a word: a=(...), extglob @(a|b).
function parens(f,    g, t, depth) {
    g = new_frame(); depth = 1
    while (depth > 0 && (t = tok()) != "") {
        if (t == "(") depth++
        else if (t == ")") depth--
        else if (t == "$") dollar(g, 0)
        else if (t == "`") substitution(g, "`")
        else if (t == "\"") double_quote(g)
        else if (t == "\047") single_quote(g)
        else if (t == "\\") escaped(g)
        else if (t == "#" && !IW[g]) P = TN + 1
        else if (t == " " || t == "\t" || t == "\n") clear_word(g)
        else ap(g, t)
    }
    NF_--
    ap(f, "()")
}
# An unquoted heredoc body: only substitutions run.
function expansions(    g, t) {
    g = new_frame()
    while ((t = tok()) != "") {
        if (t == "\\") { t = tok(); putback(substr(t, 2)) }
        else if (t == "$") dollar(g, 1)
        else if (t == "`") substitution(g, "`")
        clear_word(g)
    }
    NF_--
}

# --- heredocs ---------------------------------------------------------
function add_heredoc(f, delim, quoted, strip) {
    NH++
    HU[NH] = PU[f]; HD[NH] = delim; HQ[NH] = quoted; HT[NH] = strip
    HRUN[NH] = 0; HOWN[NH] = 0; HREAD[NH] = 0; HDONE[NH] = 0
}
# Called after a newline: read the bodies announced on that line.
function read_heredocs(term,    h, s) {
    while (HNEXT <= NH) {
        h = HNEXT++
        HB[h] = LN
        while (LN <= NL) {
            s = L[LN]
            if (HT[h]) sub(/^\t+/, "", s)
            if (s == HD[h]) break
            # $(cat <<EOF ... EOF): the ")" may follow the delimiter.
            if (term == ")" && index(s, HD[h] ")") == 1) {
                L[LN] = substr(s, length(HD[h]) + 1)
                break
            }
            LN++
        }
        HE[h] = LN - 1
        if (LN <= NL && s == HD[h]) LN++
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
function dispatch(h,    i) {
    if (HRUN[h]) { enqueue(body(h), "sh"); return }
    if (HQ[h]) return
    for (i = HB[h]; i <= HE[h]; i++)
        if (L[i] ~ /`|\$\(/) { enqueue(body(h), "text"); return }
}

# --- command lists ----------------------------------------------------
function new_frame(    f) {
    f = ++NF_
    clear_word(f)
    N[f] = 0; RD[f] = ""; DB[f] = 0; PAT[f] = 0; CASE[f] = 0
    LF[f] = 0; CNT[f] = 0; HO[f] = 0; PC[f] = ""
    reset_cmd(f); reset_pipe(f)
    return f
}
function reset_cmd(f) { N[f] = 0; RF[f] = 0; RO[f] = 0; HSF[f] = 0; HS[f] = "" }
function reset_pipe(f) {
    PU[f] = ++UID; PH[f] = NH + 1
    PF[f] = 0; SF[f] = 0; ET[f] = ""; OP[f] = 0; PC[f] = ""; BOMB[f] = 0
}
function endword(f,    w, lit, quoted, op) {
    if (!IW[f]) return
    w = WS[f] WB[f]; lit = LT[f]; quoted = QF[f]
    clear_word(f)
    if (PAT[f]) { if (w == "esac") { PAT[f] = 0; CASE[f]-- }; return }
    if (RD[f] != "") { op = RD[f]; RD[f] = ""; redirect(f, op, w, quoted); return }
    if (DB[f]) { if (w == "]]") DB[f] = 0; return }
    if (N[f] == 0 && !quoted) {
        if (w in RESERVED) { if (w == "esac" && CASE[f]) CASE[f]--; return }
        if (w == "[[") DB[f] = 1
    }
    N[f]++
    A[f, N[f]] = w; AL[f, N[f]] = lit
    if (N[f] == 2 && A[f, 1] == "function") { FN[w] = 1; N[f] = 0 }
    if (N[f] == 3 && w == "in" && A[f, 1] == "case") { CASE[f]++; PAT[f] = 1; N[f] = 0 }
}
function redirect(f, op, w, quoted) {
    if (op == ">") { RO[f] = 1; if (w ~ RAWDISK) hit("Write to raw disk device") }
    else if (op == "<") { if (index(w, "<(curl)") == 1) RF[f] = 1 }
    else if (op == "<<<") { HSF[f] = 1; HS[f] = w }
    else add_heredoc(f, w, quoted, op == "<<-")
}
# A digit word glued to a redirection operator (2>) is a descriptor.
function before_redirect(f) {
    if (IW[f] && !QF[f] && WB[f] ~ /^[0-9]+$/) clear_word(f); else endword(f)
}
function endcmd(f,    h) {
    endword(f)
    if (N[f] == 0) {
        if (SF[f]) { PF[f] = 1; LF[f] = 1; SF[f] = 0 }
        reset_cmd(f)
        return
    }
    CNT[f]++
    SHELL = 0; FETCH = 0; NAME = ""; TEXT = ""
    cmd(f, 1, N[f], 1)
    if (SHELL) {
        if (PF[f] || RF[f]) remote()
        for (h = PH[f]; h <= NH; h++) if (HU[h] == PU[f] && !HOWN[h]) HRUN[h] = 1
        if (HSF[f]) enqueue(HS[f], "sh")
        enqueue(ET[f], "sh")
    } else if (!(NAME in FILTER))
        # The heredoc is consumed here (python <<EOF | sh), not passed on.
        for (h = PH[f]; h <= NH; h++) if (HU[h] == PU[f]) HOWN[h] = 1
    if (FETCH) { PF[f] = 1; LF[f] = 1 }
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
    reset_pipe(f)
}
# Parses up to term. Sets FETCHED (a curl or wget ran in it) and OUTH (the
# heredoc it prints, if it is just "cat <<EOF").
function list(term,    f, t, p, cwd, line, pos) {
    f = new_frame()
    while ((t = tok()) != "") {
        if (!(t in SPEC)) { ap(f, t); continue }
        if (t == " " || t == "\t") { endword(f); continue }
        if (t == "\n") {
            endword(f)
            if (!DB[f] && !PAT[f] && !(OP[f] && N[f] == 0)) endpipe(f, 0)
            read_heredocs(term)
            continue
        }
        if (t == "\"") { double_quote(f); continue }
        if (t == "\047") { single_quote(f); continue }
        if (t == "\\") { escaped(f); continue }
        if (t == "$") { dollar(f, 0); continue }
        if (t == "`") { if (term == "`") break; substitution(f, "`"); continue }
        if (t == "#") { if (IW[f]) ap(f, t); else P = TN + 1; continue }
        if (t == "{" || t == "}") { ap(f, t); continue }
        if (t == ";") {
            endword(f); DB[f] = 0
            endpipe(f, 0)
            if (CASE[f] && (peek() == ";" || peek() == "&")) {
                while (peek() == ";" || peek() == "&") tok()
                PAT[f] = 1
            }
            continue
        }
        if (DB[f]) { ap(f, t); continue }
        p = peek()
        if (t == "|") {
            endword(f)
            if (PAT[f]) continue
            if (p == "|") { tok(); endpipe(f, 0); continue }
            if (p == "&") tok()
            endcmd(f); OP[f] = 1
        } else if (t == "&") {
            endword(f)
            if (p == ">") { tok(); if (peek() == ">") tok(); RD[f] = ">" }
            else if (p == "&") { tok(); endpipe(f, 0) }
            else endpipe(f, 1)
        } else if (t == ">") {
            if (p == "(") { tok(); list(")"); ap(f, ">()"); continue }
            before_redirect(f)
            if (p == ">" || p == "|" || p == "&") tok()
            RD[f] = ">"
        } else if (t == "<") {
            if (p == "(") { tok(); list(")"); ap(f, FETCHED ? "<(curl)" : "<()"); continue }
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
            if (!IW[f] && p == "(") {
                line = LN; pos = P
                tok()
                if (arith()) { ap(f, "(())"); continue }
                rewind(line, pos)
            }
            if (p == ")" && N[f] == 0 && IW[f]) { tok(); FN[WB[f]] = 1; clear_word(f); continue }
            if (p == ")" && N[f] == 1 && !IW[f]) { tok(); FN[A[f, 1]] = 1; N[f] = 0; continue }
            if (IW[f]) { parens(f); continue }
            if (N[f]) endcmd(f)
            cwd = CWD
            list(")")
            CWD = cwd
            CNT[f]++; OP[f] = 0; SF[f] = FETCHED
        } else if (t == ")") {
            endword(f)
            if (PAT[f]) { PAT[f] = 0; N[f] = 0; continue }
            if (term == ")") break
            endpipe(f, 0)
        }
    }
    endpipe(f, 0)
    FETCHED = LF[f]
    OUTH = (CNT[f] == 1 && HO[f] && HREAD[HO[f]]) ? HO[f] : 0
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
# Does the first word that is a -c style option have a value to run?
# Runs it and returns 1.
function run_option(f, i, e, re) {
    for (; i < e; i++) if (A[f, i] ~ re) { enqueue(A[f, i + 1], "sh"); return 1 }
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
            if (i > e) { if (b == "sudo" && OPTS ~ / (-[a-zA-Z]*[si]|--shell|--login) /) SHELL = 1; return }
            continue
        }
        if (ty == "xargs") { cmd(f, skip(b, f, i + 1, e), e, 0); SHELL = 0; return }
        if (ty == "join") {
            # watch, parallel: the words are joined and run by a shell.
            i = skip(b, f, i + 1, e)
            for (j = i; j <= e; j++) if (A[f, j] ~ /^:::/) break
            enqueue(join(f, i, j - 1), "sh"); return
        }
        if (ty == "optc") {
            # su, runuser, script, flock, nix-shell: a string after -c.
            if (run_option(f, i + 1, e, "^(-[a-z]*c|--command|--run)$")) return
            if (b == "su") { SHELL = 1; return }
            if (b != "flock" && b != "runuser") return
            i = skip(b, f, i + 1, e)
            if (b == "flock") i++
            continue
        }
        if (ty == "runner") {
            # Two-word wrappers: uv run, mise exec, direnv exec DIR, ...
            for (j = i + 1; j <= e && A[f, j] ~ /^-/; j++) if (takes(b, A[f, j])) j++
            if (j > e || !((b, A[f, j]) in RUNNER)) return
            k = RUNNER[b, A[f, j]]
            for (w = j + 1; w <= e; w++) if (A[f, w] == "--") break
            if (b == "mise" && run_option(f, j + 1, w <= e ? w : e, "^(-c|--command)$")) return
            if (w <= e) i = w + 1
            else if (k == "--") return
            else i = skip(b, f, j + 1, e) + k
            continue
        }
        if (ty == "nix") {
            for (j = i + 1; j <= e; j++) if (A[f, j] ~ /^(-c|--command)$/) break
            i = j + 1
            continue
        }
        if (ty == "kubectl") {
            for (j = i + 1; j <= e && A[f, j] !~ /^(exec|run|debug)$/; j++) if (A[f, j] == "--") return
            for (; j <= e; j++) if (A[f, j] == "--") break
            i = j + 1
            continue
        }
        if (ty == "docker") {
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
        if (ty == "find") {
            for (j = i + 1; j <= e; j++) if (A[f, j] ~ /^-(exec|ok)(dir)?$/) {
                for (k = j + 1; k <= e && A[f, k] != ";" && A[f, k] != "+"; k++) ;
                cmd(f, j + 1, k - 1, 0)
                j = k
            }
            SHELL = 0; NAME = "find"
            return
        }
        if (ty == "ssh") {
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
            if (i <= e && A[f, i] == "/dev/stdin") SHELL = 1
            return
        }
        if (ty == "eval") { if (A[f, i + 1] == "--") i++; enqueue(join(f, i + 1, e), "sh"); return }
        if (ty == "trap") {
            if (i < e && A[f, i + 1] == "--") i++
            if (i < e && A[f, i + 1] !~ /^-/) enqueue(A[f, i + 1], "sh")
            return
        }
        if (ty == "echo") {
            for (i++; i <= e && A[f, i] ~ /^-[neE]+$/; i++) ;
            TEXT = join(f, i, e)
            if (TEXT ~ /\\n/) gsub(/\\n/, "\n", TEXT)
            return
        }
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
function reads_stdin(s,    g, n, i, t, r) {
    g = new_frame()
    n = split(s, t, " ")
    for (i = 1; i <= n; i++) { A[g, i] = t[i]; AL[g, i] = 0 }
    PROBE = 1; SHELL = 0
    cmd(g, 1, n, 0)
    r = SHELL
    PROBE = 0; FETCH = 0; TEXT = ""; NF_--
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
    if (c) { if (i <= e) enqueue(A[f, i], "sh"); return }
    if (s || i > e || A[f, i] == "-" || A[f, i] == "/dev/stdin") { SHELL = 1; return }
    if (index(A[f, i], "<(curl)") == 1) remote()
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
function vital(p) {
    return p == "/" || p in SYSTEM || index(HOME "/", p "/") == 1
}
function check_rm(f, i, e,    p, last, up, opts) {
    opts = 1
    for (; i <= e; i++) {
        if (opts && A[f, i] == "--") { opts = 0; continue }
        if (opts && A[f, i] ~ /^-/) continue
        p = canon(A[f, i], AL[f, i])
        if (p == "") continue
        last = p; sub(/.*\//, "", last)
        # Only wildcards and dots: *, .*, ??*, .[!.]*, {*,.*}
        if (last ~ /[*?]/ && last ~ /^[][{}.,*?!^]+$/) {
            up = substr(p, 1, length(p) - length(last) - 1)
            p = up == "" ? "/" : up
        }
        if (vital(p)) hit("Destructive rm command targeting root, home, or a system directory")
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
function whole_tree(    k) {
    for (k = 1; k <= GN; k++) if (GA[k] in ALLPATHS) return 1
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
        i++
        while (i <= e && A[f, i] ~ /^-/) i++
        enqueue(join(f, i, e), "sh")
    } else if (s == "bisect" && A[f, i] == "run" && i < e) cmd(f, i + 1, e, 0)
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
    set(ALLPATHS, ". ./ ./. ./* * ** :/ :/. :/* : :. :(top) :(top). :(top)*")
    set(SYSTEM, "/bin /boot /dev /etc /home /lib /lib64 /opt /proc /root /sbin /sys /usr /var")
    set(SYSTEM, "/Users /System /Library /Applications /Volumes /private /private/etc /private/var")

    types("wrap", "sudo doas env command builtin exec nohup time gtime nice ionice timeout gtimeout")
    types("wrap", "stdbuf setsid chroot caffeinate arch strace unbuffer chronic busybox")
    types("xargs", "xargs gxargs")
    types("join", "watch parallel")
    types("optc", "su runuser script flock nix-shell")
    types("runner", "mise uv poetry pipenv bundle npm pnpm op doppler direnv aws-vault chamber")
    types("nix", "nix")
    types("kubectl", "kubectl oc")
    types("docker", "docker podman nerdctl docker-compose podman-compose")
    types("find", "find gfind")
    types("ssh", "ssh autossh")
    types("shell", "sh bash zsh dash ksh mksh ash $SHELL ${SHELL} $BASH")
    types("source", "source .")
    types("eval", "eval"); types("trap", "trap"); types("echo", "echo printf")
    types("fetch", "curl wget")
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
    OA["caffeinate"] = " -t -w "
    OA["strace"] = " -e -o -p -s -u -P "
    OA["xargs"] = " -I -n -L -P -s -E -d -a -J -R -S --max-args --max-procs --max-lines --max-chars --delimiter --arg-file "
    OA["gxargs"] = OA["xargs"]
    OA["watch"] = " -n --interval "
    OA["parallel"] = " -j -N -a -S -I --jobs --joblog --results --timeout --colsep "
    OA["flock"] = " -w -E --timeout --wait --conflict-exit-code "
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
    s = s "chmod u+x,a+rwx b\nrm -rf /tmp/../\na\n"
    PROBE = 1; HITS = ""
    NL = split(s, L, "\n")
    parse("sh")
    for (i = 1; i <= 14; i++) want = want "PATH destruction/"
    want = want "chmod 777 (u+x,a+rwx)/Destructive rm command targeting root, home, or a system directory/"
    n = (HITS == want && LN > NL)
    PROBE = 0; HITS = ""; NL = 0; NQ = 0
    split("", L); split("", FN)
    return n
}
# CR: a CRLF line end is a line end.
{ sub(/\r$/, ""); gsub(/\001/, ""); L[++NL] = $0 }
function parse(mode) {
    LN = 1; LOADED = 0; NF_ = 0; HNEXT = NH + 1; CWD = ""
    if (mode == "sh") list(""); else expansions()
}
END {
    # Allow only what was read and parsed to the end.
    if (BROKEN == "" && L[NL] != "cpf-end-of-command") BROKEN = "input cut short"
    if (BROKEN != "") { print "broken " BROKEN; exit 0 }
    NL--
    finish("sh")
    for (q = 1; q <= NQ; q++) {
        NL = split(QT[q], L, "\n")
        QT[q] = ""
        finish(QM[q])
    }
    print "ok"
}
function finish(mode) {
    parse(mode)
    if (LN <= NL) { print "broken stopped at line " LN " of " NL; exit 0 }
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
