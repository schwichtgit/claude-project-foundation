"""Find the PR titles and bodies that a shell command passes to gh.

Usage: _pr-texts.py <dir>

Used by validate-pr.sh. Reads <dir>/command and writes one file per text
that `gh pr create`, `gh pr new` or `gh pr edit` would send:

  title.N   a title that is known in full (number.N: the PR number, for
            `gh pr edit 12`)
  body.N    a body, or the known part of a title
  parsed    empty, written last: this script ran to its end

The command is parsed the way a shell reads it: quotes, line
continuations, comments, heredocs, $( ), backticks, pipes and
redirections. Nothing is executed. What the shell would compute is only
followed where that is plain: variables and arrays set in the same
command, echo, printf, cat, tee and files the command itself writes.
Anything else counts as unknown and is reported as not checked.

Text is only looked at when it reaches gh. A commit message, a document
or an echo that mentions `gh pr create` is not an invocation; the
argument of bash -c, eval and similar is, because a shell runs it.

A command that does not parse is written to body.0 as a whole.

Not followed: an unclosed $( inside "${ }", which only bash 3.2 accepts.

Standard library only; Python 3.6 or later.
"""

import os
import re
import sys

OPEN, CLOSE = "\ue000", "\ue001"
UNKNOWN_RE = re.compile(OPEN + "([^" + CLOSE + "]*)" + CLOSE)
NAME_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
ASSIGN_RE = re.compile(r"([A-Za-z_][A-Za-z0-9_]*)(\+?)=")
PLAIN_RE = re.compile(r"[^\s\\'\"`$;&|()<>*?+@!]+")
PARAM_PLAIN_RE = re.compile(r"[^\\'\"`$}]+")
# ${name/...}, ${name#...} and the like: the rest is a pattern.
PATTERN_OP_RE = re.compile(r"[!#]?(?:\w+|[@*])(?:\[[^\]]*\])?[/#%^,]")
DQ_PLAIN_RE = re.compile(r"[^\\\"`$]+")
MAX_DEPTH = 12

SKIPPED_WORDS = {
    "if", "then", "elif", "else", "fi", "while", "until", "do", "done",
    "!", "time", "coproc",
}
SHELLS = {"bash", "sh", "zsh", "dash", "ksh", "ash"}
# These run a command given as one string argument.
STRING_RUNNERS = {
    "ssh", "su", "script", "flock", "watch", "parallel", "trap", "tmux",
    "screen",
}
# These never run their arguments, so `echo gh pr create` is only text.
DATA_COMMANDS = {
    "echo", "printf", "grep", "egrep", "fgrep", "rg", "ag", "ack", "git",
    "cat", "tee", "sed", "awk", "man", "which", "type", "test", "[", "[[",
    "read", "export", "declare", "local", "readonly", "typeset", "alias",
    "for", "select", ":", "true", "false", "jq", "head", "tail", "wc",
}
FILTERS = {"sed", "envsubst", "fold", "fmt", "tr", "perl", "awk"}

SHORT_VALUES = "aBbFHlmpRrTt"
LONG_VALUES = {
    "assignee", "base", "body", "body-file", "head", "label", "milestone",
    "project", "repo", "recover", "reviewer", "template", "title",
    "add-assignee", "add-label", "add-project", "add-reviewer",
    "remove-assignee", "remove-label", "remove-project", "remove-reviewer",
}
KINDS = {
    "t": "title", "title": "title", "b": "body", "body": "body",
    "F": "file", "body-file": "file",
}


class Unparseable(Exception):
    pass


class Word:
    """parts: (kind, value) with kind lit, var, array, sub, proc, unknown."""

    def __init__(self):
        self.parts = []
        self.quoted = False

    def lit(self, text):
        self.parts.append(("lit", text))

    def bare(self):
        """The text of a word that is unquoted and literal, else None."""
        if self.quoted or any(k != "lit" for k, _ in self.parts):
            return None
        return "".join(v for _, v in self.parts)

    def raw(self):
        return "".join(v for k, v in self.parts if k == "lit")


class Heredoc:
    def __init__(self, delimiter, quoted, strip_tabs):
        self.delimiter = delimiter
        self.quoted = quoted
        self.strip_tabs = strip_tabs
        self.word = Word()


class Command:
    def __init__(self):
        self.assigns = []
        self.words = []
        self.redirects = []
        self.group = None
        self.piped = False


ANSI_C = {
    "n": "\n", "t": "\t", "r": "\r", "a": "\a", "b": "\b", "e": "\x1b",
    "E": "\x1b", "f": "\f", "v": "\v", "\\": "\\", "'": "'", '"': '"',
    "?": "?",
}


def ansi_c(text):
    def one(m):
        s = m.group(1)
        if s in ANSI_C:
            return ANSI_C[s]
        try:
            if s[0] == "x":
                return bytes([int(s[1:], 16)]).decode("latin-1")
            if s[0] in "uU":
                return chr(int(s[1:], 16))
            return chr(int(s, 8) & 0xFF)
        except (ValueError, OverflowError):
            return m.group(0)

    out = re.sub(
        r"\\(x[0-9a-fA-F]{1,2}|u[0-9a-fA-F]{1,4}|U[0-9a-fA-F]{1,8}"
        r"|[0-7]{1,3}|[abeEfnrtv\\'\"?])", one, text)
    # \xf0\x9f... is one UTF-8 character.
    if "\\x" in text or re.search(r"\\[0-7]", text):
        try:
            return out.encode("latin-1").decode("utf-8")
        except (UnicodeEncodeError, UnicodeDecodeError):
            pass
    return out


class Parser:
    # How a single quote inside "${ }" and $(( )) reads: see quote_inside.
    dialect = "bash"
    ambiguous = False

    def __init__(self, text, depth=0):
        if depth > MAX_DEPTH:
            raise Unparseable("nested too deeply")
        self.text = text
        self.pos = 0
        self.depth = depth
        self.nested = 0
        self.pending = []

    # --- characters ---

    def peek(self, n=1):
        return self.text[self.pos:self.pos + n]

    def skip_blanks(self):
        text = self.text
        while self.pos < len(text):
            c = text[self.pos]
            if c in " \t" or (c == "\r" and self.text[self.pos + 1:self.pos + 2] in ("\n", "")):
                self.pos += 1
            elif text.startswith("\\\n", self.pos):
                self.pos += 2
            elif text.startswith("\\\r\n", self.pos):
                self.pos += 3
            elif c == "#":
                end = text.find("\n", self.pos)
                self.pos = len(text) if end < 0 else end
            else:
                return

    def newline(self):
        self.pos += 1
        pending, self.pending = self.pending, []
        for n, doc in enumerate(pending):
            if n and self.peek() == "\n":
                self.pos += 1
            self.read_heredoc(doc)

    def read_heredoc(self, doc):
        text, start, cur = self.text, self.pos, self.pos
        loose = None
        end = None
        while cur <= len(text):
            e = text.find("\n", cur)
            line_end = len(text) if e < 0 else e
            line = text[cur:line_end].rstrip("\r")
            if doc.strip_tabs:
                line = line.lstrip("\t")
            if line == doc.delimiter:
                end, resume = cur, line_end
                break
            if self.nested and re.match(re.escape(doc.delimiter) + r"[ \t]*\)", line):
                end, resume = cur, text.index(doc.delimiter, cur) + len(doc.delimiter)
                break
            if loose is None and line.rstrip() == doc.delimiter:
                loose = (cur, line_end)
            if e < 0:
                break
            cur = e + 1
        if end is None:
            # The shell warns and reads to the end of the text.
            end, resume = loose if loose else (len(text), len(text))
        body = text[start:end]
        if doc.strip_tabs:
            body = re.sub(r"(?m)^\t+", "", body)
        # Leave the newline after the delimiter for the caller's list.
        self.pos = resume
        if doc.quoted:
            doc.word.lit(body)
        else:
            sub = Parser(body, self.depth + 1)
            sub.read_double(doc.word, heredoc=True)

    # --- words ---

    def balanced(self, opener, closer):
        """Skip to after the closer that matches an opener already read."""
        level, text = 1, self.text
        while self.pos < len(text):
            c = text[self.pos]
            self.pos += 1
            if c == "\\":
                self.pos += 1
            elif c == "'":
                e = text.find("'", self.pos)
                if e < 0:
                    raise Unparseable("unterminated quote")
                self.pos = e + 1
            elif c == '"':
                self.read_double(Word())
            elif c == opener:
                level += 1
            elif c == closer:
                level -= 1
                if level == 0:
                    return
        raise Unparseable("missing " + closer)

    def quote_inside(self, matters, pattern, ansi=False):
        """After a ' (ansi: a $') inside "${ }" or $(( )).

        bash reads it as a quote up to the next one whatever the operator
        ("${x:-it's}" is not closed there), zsh as a plain character
        ("${x//'"'/}" is not), a POSIX shell as a quote in patterns only.
        Where <matters>, characters that count in such an expansion, stand in
        the quote, the command is read in each way: see main().
        """
        text = self.text
        end = text.find("'", self.pos)
        if end >= 0 and not re.search(matters, text[self.pos:end]):
            self.pos = end + 1
            return
        Parser.ambiguous = True
        if self.dialect == "zsh" or (self.dialect == "posix" and not pattern):
            return
        m = re.compile(r"(?:[^'\\]|\\.)*'" if ansi else "[^']*'", re.S).match(text, self.pos)
        if not m:
            raise Unparseable("unterminated quote")
        self.pos = m.end()

    def read_parameter(self, quoted):
        """Skip to after the } that ends a ${ already read."""
        text, start = self.text, self.pos
        while self.pos < len(text):
            m = PARAM_PLAIN_RE.match(text, self.pos)
            if m:
                self.pos = m.end()
                continue
            c = text[self.pos]
            if c == "$":
                if quoted and self.peek(2) == "$'":
                    self.pos += 2
                    self.quote_inside(r'["$`}\\]', PATTERN_OP_RE.match(text, start, self.pos), True)
                else:
                    self.read_dollar(Word(), quoted)
                continue
            if c == "`":
                self.read_backtick(Word(), quoted)
                continue
            self.pos += 1
            if c == "}":
                return
            if c == "\\":
                self.pos += 1
            elif c == '"':
                self.read_double(Word())
            elif quoted:
                self.quote_inside('["$`}]', PATTERN_OP_RE.match(text, start, self.pos))
            else:
                e = text.find("'", self.pos)
                if e < 0:
                    raise Unparseable("unterminated quote")
                self.pos = e + 1
        raise Unparseable("missing }")

    def read_arithmetic(self):
        """Skip a (( )) at the current position; False if it is not one."""
        text, start, level = self.text, self.pos, 2
        self.pos += 2
        try:
            while self.pos < len(text):
                c = text[self.pos]
                if c == "$":
                    self.read_dollar(Word(), True)
                    continue
                if c == "`":
                    self.read_backtick(Word(), True)
                    continue
                self.pos += 1
                if c == "\\":
                    self.pos += 1
                elif c == '"':
                    self.read_double(Word())
                elif c == "'":
                    self.quote_inside('["$`()]', True)
                elif c == "(":
                    level += 1
                elif c == ")":
                    level -= 1
                    if level == 0:
                        return True
                    if level == 1 and self.peek() != ")":
                        break
        except Unparseable:
            pass
        self.pos = start
        return False

    def read_dollar(self, word, quoted):
        """An expansion; self.pos is at the $."""
        text, start = self.text, self.pos
        self.pos += 1
        c = self.peek()
        if c == "(":
            if self.peek(2) == "((" and self.read_arithmetic():
                word.parts.append(("unknown", "arithmetic"))
                return
            self.pos += 1
            word.parts.append(("sub", self.nested_list()))
        elif c == "{":
            self.pos += 1
            self.read_parameter(quoted)
            inner = text[start + 2:self.pos - 1]
            if NAME_RE.fullmatch(inner):
                word.parts.append(("var", inner))
            elif re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*\[[@*]\]", inner):
                word.parts.append(("array", inner[:-3]))
            else:
                word.parts.append(("unknown", "${" + inner + "}"))
        elif c == "'" and not quoted:
            m = re.compile(r"'((?:[^'\\]|\\.)*)'", re.S).match(text, self.pos)
            if not m:
                raise Unparseable("unterminated quote")
            self.pos = m.end()
            word.quoted = True
            word.lit(ansi_c(m.group(1)))
        elif c == '"' and not quoted:
            pass
        else:
            m = NAME_RE.match(text, self.pos)
            if m:
                self.pos = m.end()
                word.parts.append(("var", m.group(0)))
            elif c and c in "0123456789@*#?$!-":
                self.pos += 1
                word.parts.append(("unknown", "$" + c))
            else:
                word.lit("$")

    def read_backtick(self, word, quoted):
        m = re.compile(r"`((?:[^`\\]|\\.)*)`", re.S).match(self.text, self.pos)
        if not m:
            raise Unparseable("unterminated `")
        self.pos = m.end()
        inner = re.sub(r"\\([`$\\\"])" if quoted else r"\\([`$\\])", r"\1", m.group(1))
        try:
            word.parts.append(("sub", Parser(inner, self.depth + 1).parse()))
        except Unparseable:
            # The shell reports it when it gets there, and goes on.
            word.parts.append(("unknown", "` `"))

    def read_double(self, word, heredoc=False):
        """Text in double quotes, after the opening one; or a heredoc body."""
        text = self.text
        while self.pos < len(text):
            m = DQ_PLAIN_RE.match(text, self.pos)
            if m:
                word.lit(m.group(0))
                self.pos = m.end()
                continue
            c = text[self.pos]
            if c == '"':
                self.pos += 1
                if not heredoc:
                    return
                word.lit(c)
            elif c == "\\":
                n = text[self.pos + 1:self.pos + 2]
                self.pos += 2
                if n == "\n":
                    pass
                elif n and n in ("$`\\" if heredoc else '$`"\\'):
                    word.lit(n)
                else:
                    word.lit("\\" + n)
            elif c == "`":
                self.read_backtick(word, True)
            else:
                self.read_dollar(word, True)
        if not heredoc:
            raise Unparseable('unterminated "')

    def read_word(self, literal_operators=False):
        text, word, start = self.text, Word(), self.pos
        while self.pos < len(text):
            m = PLAIN_RE.match(text, self.pos)
            if m:
                word.lit(m.group(0))
                self.pos = m.end()
                continue
            c = text[self.pos]
            if c == "\\":
                n = text[self.pos + 1:self.pos + 2]
                if n == "\r" and text[self.pos + 2:self.pos + 3] == "\n":
                    self.pos += 3
                    continue
                self.pos += 2
                if n != "\n":
                    word.quoted = True
                    word.lit(n)
            elif c == "'":
                e = text.find("'", self.pos + 1)
                if e < 0:
                    raise Unparseable("unterminated '")
                word.quoted = True
                word.lit(text[self.pos + 1:e])
                self.pos = e + 1
            elif c == '"':
                self.pos += 1
                word.quoted = True
                self.read_double(word)
            elif c == "`":
                self.read_backtick(word, False)
            elif c == "$":
                self.read_dollar(word, False)
            elif c in "<>" and self.peek(2)[1:] == "(" and self.pos == start:
                self.pos += 2
                word.parts.append(("proc", self.nested_list()))
            elif c in "*?+@!":
                self.pos += 1
                word.lit(c)
                if self.peek() == "(" and self.pos - start >= 1 and c != "+":
                    self.pos += 1
                    self.balanced("(", ")")
                    word.lit("()")
            elif literal_operators and c in "()<>|&":
                # In [[ ]] an operator is a word of its own, ("]]&&"), except
                # in a regular expression, which may hold ( ) and |.
                if literal_operators == "regex" and c in "(|":
                    self.pos += 1
                    if c == "(":
                        self.balanced("(", ")")
                    word.lit(c)
                    continue
                if self.pos == start:
                    word.lit(c)
                    self.pos += 1
                break
            elif c == "(" and ASSIGN_RE.fullmatch(word.bare() or ""):
                # declare -a x=(...)
                self.read_array()
                word.parts.append(("unknown", "array"))
            else:
                break
        return word

    # --- commands ---

    def parse(self):
        commands = self.read_list(())
        if self.pos < len(self.text):
            raise Unparseable("unexpected " + self.peek())
        return commands

    def nested_list(self):
        """The list in ( ) or $( ), after the opening parenthesis."""
        self.nested += 1
        commands = self.read_list((")",))
        self.nested -= 1
        if self.peek() != ")":
            raise Unparseable("missing )")
        self.pos += 1
        return commands

    def next_bare(self):
        """The unquoted word at the current position, without reading it."""
        m = re.compile(r"[^\s;&|()<>\\'\"`$]+").match(self.text, self.pos)
        if not m or self.text[m.end():m.end() + 1] in ("\\", "'", '"', "`", "$"):
            return ""
        return m.group(0)

    def read_list(self, stops):
        """Commands up to one of <stops> (left unread) or the end."""
        commands = []
        while True:
            self.skip_blanks()
            if self.pos >= len(self.text):
                return commands
            c = self.peek()
            if c == "\n":
                self.newline()
                continue
            if ")" in stops and c == ")":
                return commands
            if ";;" in stops and self.peek(2) in (";;", ";&"):
                return commands
            if self.next_bare() in stops:
                return commands
            if c in ";&|":
                two = self.peek(2)
                if two[1:] == ">" and c == "&":
                    commands.append(self.read_command())
                    continue
                if c == "|" and two != "||" and commands:
                    commands[-1].piped = True
                self.pos += 2 if two in ("&&", "||", "|&", ";;", ";&") else 1
                continue
            if c == ")":
                raise Unparseable("unexpected )")
            start = self.pos
            commands.append(self.read_command())
            if self.pos == start:
                raise Unparseable("unexpected " + c)

    def read_case(self):
        """case WORD in PATTERN) LIST ;; ... esac, after the word case."""
        self.skip_blanks()
        words = [self.read_word()]
        while True:
            self.skip_blanks()
            if self.peek() != "\n":
                break
            self.newline()
        if self.next_bare() != "in":
            raise Unparseable("case without in")
        self.pos += 2
        group = []
        while True:
            self.skip_blanks()
            if self.peek() == "\n":
                self.newline()
                continue
            if self.pos >= len(self.text):
                raise Unparseable("missing esac")
            if self.next_bare() == "esac":
                self.pos += 4
                return words, group
            if self.peek() == "(":
                self.pos += 1
            while self.peek() != ")":
                self.skip_blanks()
                start = self.pos
                if self.peek() == "|":
                    self.pos += 1
                elif self.peek() != ")":
                    self.read_word()
                if self.pos == start and self.peek() != ")":
                    raise Unparseable("bad case pattern")
            self.pos += 1
            group += self.read_list((";;", "esac"))
            if self.peek(3) == ";;&":
                self.pos += 3
            elif self.peek(2) in (";;", ";&"):
                self.pos += 2

    def read_command(self):
        cmd = Command()
        text = self.text
        while True:
            self.skip_blanks()
            c = self.peek()
            if not c or c in "\n;|)":
                return cmd
            if c == "&" and self.peek(2) != "&>":
                return cmd
            if c == "(":
                if cmd.words and self.peek(2) == "()" and len(cmd.words) == 1:
                    # name() BODY: read the body as if it were called.
                    self.pos += 2
                    cmd.words = []
                    self.skip_newlines()
                    continue
                if self.peek(2) == "((" and len(cmd.words) == 1 and cmd.words[0].bare() == "for" \
                        and self.read_arithmetic():
                    # for ((a; b; c)); do ..., also without the ";".
                    return cmd
                if cmd.words or cmd.assigns or cmd.group is not None:
                    raise Unparseable("unexpected (")
                if self.peek(2) == "((" and self.read_arithmetic():
                    cmd.group = []
                    continue
                self.pos += 1
                cmd.group = self.nested_list()
                continue
            if (c in "<>" and self.peek(2)[1:] != "(") or self.peek(2) == "&>":
                self.read_redirect(cmd, "")
                continue
            if not cmd.words and cmd.group is None:
                bare = self.next_bare()
                if bare in SKIPPED_WORDS:
                    self.pos += len(bare)
                    if bare == "time":
                        m = re.compile(r"[ \t]+-p(?=[ \t])").match(text, self.pos)
                        self.pos = m.end() if m else self.pos
                    continue
                if bare == "{":
                    self.pos += 1
                    cmd.group = self.read_list(("}",))
                    if self.peek() != "}":
                        raise Unparseable("missing }")
                    self.pos += 1
                    continue
                if bare == "function":
                    self.pos += len(bare)
                    self.skip_blanks()
                    self.read_word()
                    if self.peek(2) == "()":
                        self.pos += 2
                    self.skip_newlines()
                    continue
                if bare == "case":
                    self.pos += 4
                    subject, cmd.group = self.read_case()
                    cmd.assigns.append(("_", False, subject[0]))
                    continue
                if bare == "[[":
                    self.read_condition(cmd)
                    continue
                m = ASSIGN_RE.match(text, self.pos)
                if m:
                    self.pos = m.end()
                    if self.peek() == "(":
                        value = self.read_array()
                    else:
                        value = self.read_word()
                    cmd.assigns.append((m.group(1), bool(m.group(2)), value))
                    continue
            start = self.pos
            word = self.read_word()
            if self.pos == start:
                raise Unparseable("unexpected " + c)
            if self.peek() and self.peek() in "<>" and re.fullmatch(r"[0-9]+|\{\w+\}", word.bare() or ""):
                self.read_redirect(cmd, word.bare())
                continue
            if word.parts or word.quoted:
                cmd.words.append(word)

    def skip_newlines(self):
        self.skip_blanks()
        while self.peek() == "\n":
            self.newline()
            self.skip_blanks()

    def read_array(self):
        self.pos += 1
        words = []
        while True:
            self.skip_blanks()
            c = self.peek()
            if c == "\n":
                self.newline()
            elif c == ")":
                self.pos += 1
                return words
            else:
                start = self.pos
                words.append(self.read_word())
                if self.pos == start:
                    raise Unparseable("bad array")

    def read_condition(self, cmd):
        word = Word()
        while True:
            self.skip_blanks()
            if self.pos >= len(self.text):
                raise Unparseable("missing ]]")
            if self.peek() == "\n":
                self.newline()
                continue
            start = self.pos
            word = self.read_word("regex" if word.bare() == "=~" else "words")
            if self.pos == start:
                raise Unparseable("bad [[ ]]")
            cmd.words.append(word)
            if word.bare() == "]]":
                return

    def delimiter(self, start):
        """The heredoc delimiter in the word from start on: the text without
        its quotes. Nothing is expanded in it: <<"E$x" ends at E$x."""
        def one(m):
            s = m.group(0)
            if s[0] == "\\":
                return s[1:].replace("\n", "")
            if s[0] == "'":
                return s[1:-1]
            if s[0] == "$":
                return ansi_c(s[2:-1])
            return re.sub(r'\\(["\\$`\n])', lambda e: e.group(1).strip("\n"), s[1:-1])
        return re.sub(r"""\\.|\$'(?:[^'\\]|\\.)*'|'[^']*'|"(?:[^"\\]|\\.)*\"""",
                      one, self.text[start:self.pos], flags=re.S)

    def read_redirect(self, cmd, fd):
        for op in ("<<<", "<<-", "&>>", "<<", "<&", "<>", ">>", ">&", ">|", "&>", "<", ">"):
            if self.text.startswith(op, self.pos):
                break
        self.pos += len(op)
        self.skip_blanks()
        start = self.pos
        word = self.read_word()
        if self.pos == start:
            raise Unparseable("redirection without a target")
        if op in ("<<", "<<-"):
            quoted = word.quoted or "\\" in self.text[start:self.pos]
            doc = Heredoc(self.delimiter(start), quoted, op == "<<-")
            self.pending.append(doc)
            word = doc.word
        cmd.redirects.append((op, fd, word))


def unknown(what):
    return OPEN + what.replace(OPEN, "").replace(CLOSE, "") + CLOSE


def is_known(text):
    return OPEN not in text


class Shell:
    """Follows a parsed command and collects what reaches gh."""

    def __init__(self):
        self.vars = {}
        self.files = {}
        self.cwd = os.getcwd()
        self.serial = 0
        self.depth = 0
        self.texts = []
        self.notes = []

    def note(self, text):
        if text not in self.notes:
            self.notes.append(text)

    # --- values ---

    def expand(self, word):
        out = []
        for kind, value in word.parts:
            if kind == "lit":
                out.append(value)
            elif kind == "var":
                known = self.vars.get(value)
                if isinstance(known, list):
                    known = known[0] if known else ""
                out.append(unknown("$" + value) if known is None else known)
            elif kind == "array":
                known = self.vars.get(value)
                if isinstance(known, str):
                    known = [known]
                out.append(unknown("$" + value) if known is None else " ".join(known))
            elif kind == "sub":
                saved_cwd, saved_vars = self.cwd, dict(self.vars)
                out.append(self.run(value).rstrip("\n"))
                self.cwd, self.vars = saved_cwd, saved_vars
            elif kind == "proc":
                self.serial += 1
                path = "/dev/fd/cpf-%d" % self.serial
                self.files[path] = self.run(value)
                out.append(path)
            else:
                out.append(unknown(value))
        text = "".join(out)
        first = word.parts[0] if word.parts else None
        if first and first[0] == "lit" and not word.quoted and first[1][:1] == "~":
            text = os.path.expanduser(text)
        return text

    def expand_words(self, words):
        argv = []
        for word in words:
            if len(word.parts) == 1:
                kind, value = word.parts[0]
                known = self.vars.get(value) if kind in ("var", "array") else None
                if kind == "array" and isinstance(known, list):
                    argv += known
                    continue
                if not word.quoted and isinstance(known, str) and is_known(known):
                    argv += known.split()
                    continue
            argv.append(self.expand(word))
        return argv

    def path(self, name):
        def env(m):
            return os.environ.get(m.group(1)[1:], m.group(0))
        name = UNKNOWN_RE.sub(env, name)
        return os.path.normpath(os.path.join(self.cwd, name))

    def read_file(self, name):
        path = self.path(name)
        if path in self.files:
            return self.files[path]
        try:
            if not os.path.isfile(path):
                return None
            with open(path, encoding="utf-8", errors="replace") as f:
                return f.read()
        except (OSError, ValueError):
            return None

    def write_file(self, name, text, append):
        path = self.path(name)
        if append:
            text = (self.read_file(name) or "") + text
        self.files[path] = text

    # --- commands ---

    def run_text(self, text, stdin=None):
        self.depth += 1
        try:
            return self.run(Parser(text, self.depth).parse(), stdin)
        finally:
            self.depth -= 1

    def run(self, commands, stdin=None):
        """Follow a list; returns what it prints, unknown parts marked."""
        out = []
        piped = None
        for cmd in commands:
            text = self.execute(cmd, stdin if piped is None else piped)
            if cmd.piped:
                piped = text
            else:
                piped = None
                out.append(text)
        return "".join(out)

    def execute(self, cmd, stdin):
        targets = []
        for op, fd, word in cmd.redirects:
            value = self.expand(word)
            if op in ("<<", "<<-"):
                stdin = value
            elif op == "<<<":
                stdin = value + "\n"
            elif op in ("<", "<>") and fd in ("", "0"):
                stdin = self.read_file(value)
                if stdin is None:
                    stdin = unknown("file " + value)
            elif op in (">", ">>", ">|", "&>", "&>>") and fd in ("", "1"):
                targets.append((value, op.endswith(">>")))
        for name, append, value in cmd.assigns:
            if isinstance(value, list):
                new = self.expand_words(value)
                if append and isinstance(self.vars.get(name), list):
                    new = self.vars[name] + new
            else:
                new = self.expand(value)
                if append and isinstance(self.vars.get(name), str):
                    new = self.vars[name] + new
            if not cmd.words:
                self.vars[name] = new
        if cmd.group is not None:
            out = self.run(cmd.group, stdin)
        elif cmd.words:
            out = self.call(self.expand_words(cmd.words), stdin)
        else:
            out = ""
        for path, append in targets:
            self.write_file(path, out, append)
        return "" if targets else out

    def call(self, argv, stdin):
        if not argv:
            return ""
        name = os.path.basename(argv[0])
        args = argv[1:]
        handler = getattr(self, "do_" + name, None) if name.isalpha() else None
        if handler:
            return handler(args, stdin)
        if name in FILTERS and stdin is not None:
            return stdin
        if name in DATA_COMMANDS:
            return unknown(name)
        if name in STRING_RUNNERS:
            for arg in args:
                if re.search(r"\s", arg) and "gh" in arg:
                    self.run_text(arg)
        for i, arg in enumerate(argv):
            base = os.path.basename(arg)
            if base == "gh" and self.gh(argv[i + 1:], stdin):
                break
            if base in SHELLS and self.shell(argv[i + 1:], stdin):
                break
            if base == "eval" and i:
                self.do_eval(argv[i + 1:], stdin)
                break
        return unknown(name)

    def shell(self, args, stdin):
        i = 0
        while i < len(args) and args[i][:1] in "-+" and args[i] not in ("-", "--"):
            if re.fullmatch(r"-[A-Za-z]*c[A-Za-z]*", args[i]):
                rest = [a for a in args[i + 1:] if not re.fullmatch(r"[-+][A-Za-z]+", a)]
                if rest:
                    self.run_text(rest[0], stdin)
                return True
            i += 2 if args[i] in ("-o", "+o", "-O", "+O", "--rcfile", "--init-file") else 1
        if i < len(args) and args[i] not in ("-", "--"):
            text = self.files.get(self.path(args[i]))
            if text is not None:
                self.run_text(text, stdin)
            return True
        if stdin is not None:
            self.run_text(stdin)
        return True

    def do_eval(self, args, stdin):
        return self.run_text(" ".join(args), stdin)

    def do_cat(self, args, stdin):
        out = []
        names = [a for a in args if a == "-" or not a.startswith("-")]
        for name in names or ["-"]:
            text = stdin if name == "-" else self.read_file(name)
            out.append(unknown("cat " + name) if text is None else text)
        return "".join(out)

    def do_tee(self, args, stdin):
        text = unknown("tee") if stdin is None else stdin
        append = any(a in ("-a", "--append") for a in args)
        for name in args:
            if not name.startswith("-"):
                self.write_file(name, text, append)
        return text

    def do_echo(self, args, _stdin):
        end, escapes = "\n", False
        while args and re.fullmatch(r"-[neE]+", args[0]):
            end = "" if "n" in args[0] else end
            escapes = escapes or "e" in args[0]
            args = args[1:]
        text = " ".join(args)
        return (ansi_c(text) if escapes else text) + end

    def do_printf(self, args, _stdin):
        if args[:1] == ["-v"] and len(args) > 2:
            self.vars[args[1]] = self.do_printf(args[2:], None)
            return ""
        if args[:1] == ["--"]:
            args = args[1:]
        if not args:
            return ""
        fmt, values, out = ansi_c(args[0]), list(args[1:]), []
        spec = re.compile(r"%(%|[-+ #0]*[0-9*]*(?:\.[0-9*]+)?[A-Za-z])")
        while True:
            before = len(values)

            def one(m):
                if m.group(1) == "%":
                    return "%"
                value = values.pop(0) if values else ""
                return ansi_c(value) if m.group(1)[-1] == "b" else value
            out.append(spec.sub(one, fmt))
            if not values or len(values) == before:
                return "".join(out)

    def do_read(self, args, stdin):
        i = 0
        names = []
        while i < len(args):
            if re.fullmatch(r"-[A-Za-z]*[dnNptui]", args[i]):
                i += 2
                continue
            if not args[i].startswith("-"):
                names.append(args[i])
            i += 1
        if names:
            self.vars[names[0]] = unknown("read") if stdin is None else stdin.strip()
        return ""

    def do_cd(self, args, _stdin):
        names = [a for a in args if not a.startswith("-")]
        if names:
            self.cwd = self.path(names[0])
        return ""

    def do_export(self, args, _stdin):
        for arg in args:
            m = ASSIGN_RE.match(arg)
            if m:
                self.vars[m.group(1)] = arg[m.end():]
        return ""

    do_local = do_declare = do_readonly = do_typeset = do_export

    def do_mktemp(self, _args, _stdin):
        self.serial += 1
        return unknown("mktemp %d" % self.serial)

    def do_cp(self, args, _stdin):
        names = [a for a in args if not a.startswith("-")]
        if len(names) == 2:
            text = self.read_file(names[0])
            if text is not None:
                self.write_file(names[1], text, False)
        return ""

    do_mv = do_cp

    # --- gh ---

    def gh(self, args, stdin):
        """Handle `gh ... pr ... create|new|edit ...`; False if it is not."""
        i = 0
        for want in (("pr",), ("create", "new", "edit")):
            while i < len(args) and args[i].startswith("-"):
                i += 2 if args[i] in ("-R", "--repo", "--hostname") else 1
            if i >= len(args) or args[i] not in want:
                return False
            i += 1
        verb = args[i - 1]
        flags, rest = self.gh_flags(args[i:])
        number = ""
        if verb == "edit" and rest:
            m = re.search(r"(?:^#?|/pull/)([0-9]+)/?$", rest[0])
            number = m.group(1) if m else ""
        for kind, value in flags:
            if kind == "help":
                return True
        for kind, value in flags:
            if kind == "title":
                self.title(value, number)
            elif kind == "body":
                self.body(value, "PR body")
            else:
                from_stdin = value in ("-", "/dev/stdin", "/dev/fd/0")
                text = stdin if from_stdin else self.read_file(value)
                shown = "stdin" if from_stdin else UNKNOWN_RE.sub(r"\1", value)
                if text is None:
                    self.note("could not read the PR body from " + shown)
                else:
                    self.body(text, "PR body from " + shown)
        return True

    @staticmethod
    def gh_flags(args):
        flags, rest, i = [], [], 0

        def add(name, value):
            if name in KINDS and value is not None:
                flags.append((KINDS[name], value))
        while i < len(args):
            arg = args[i]
            i += 1
            if arg == "--":
                rest += args[i:]
                break
            if arg in ("--help", "-h"):
                flags.append(("help", ""))
            elif arg.startswith("--"):
                name, eq, value = arg[2:].partition("=")
                if not eq and name in LONG_VALUES:
                    value = args[i] if i < len(args) else None
                    i += 1
                add(name, value)
            elif arg.startswith("-") and len(arg) > 1:
                # Clustered short flags: the first that takes a value takes
                # the rest of the word, or the next word.
                for j, letter in enumerate(arg[1:], 2):
                    if letter in SHORT_VALUES:
                        value = arg[j:]
                        if value.startswith("="):
                            value = value[1:]
                        elif not value:
                            value = args[i] if i < len(args) else None
                            i += 1
                        add(letter, value)
                        break
            else:
                rest.append(arg)
        return flags, rest

    def title(self, value, number):
        if is_known(value):
            self.texts.append(("title", value, number))
        else:
            self.body(value, "PR title")

    def body(self, value, what):
        if not is_known(value):
            self.note(what + " is computed by the command; only its literal text was checked")
            value = UNKNOWN_RE.sub(" ", value)
        self.texts.append(("body", value, ""))


def main():
    work = sys.argv[1]
    with open(os.path.join(work, "command"), encoding="utf-8", errors="replace") as f:
        command = f.read()
    command = command.replace(OPEN, "").replace(CLOSE, "")
    sys.setrecursionlimit(5000)
    # Each reading of the quotes that the shells read differently, if there
    # are any: a text that reaches gh in one of them is checked.
    texts, notes, error, parsed = [], [], None, False
    for Parser.dialect in ("bash", "zsh", "posix"):
        Parser.ambiguous = False
        shell = Shell()
        try:
            shell.run_text(command)
            texts += [t for t in shell.texts if t not in texts]
            notes += [n for n in shell.notes if n not in notes]
            parsed = True
        except (Unparseable, RecursionError) as e:
            error = error or e
        if not Parser.ambiguous:
            break
    if not parsed:
        notes = ["could not parse the gh pr command (%s); checking its whole text" % error]
        texts = [("body", command, "")]
    for note in notes:
        print("cpf: %s (CI still checks the PR's commits and title)" % note, file=sys.stderr)
    for n, (kind, text, number) in enumerate(texts):
        with open(os.path.join(work, "%s.%d" % (kind, n)), "w", encoding="utf-8",
                  errors="replace") as f:
            f.write(text)
        if number:
            with open(os.path.join(work, "number.%d" % n), "w") as f:
                f.write(number)
    open(os.path.join(work, "parsed"), "w").close()


if __name__ == "__main__":
    main()
