#!/bin/bash
set -euo pipefail

# PreToolUse hook for Bash commands that run `gh pr create`.
# Checks PR title/body for AI-isms, emoji, Co-Authored-By.
# Exit 0 = allow or not a PR command, Exit 2 = block (Claude Code convention).
#
# Until the command is known to run `gh pr create`, any failure allows
# (no jq, malformed input). After that, an internal error blocks: a broken
# check must not let an unchecked PR through.

PR_COMMAND=0
WORK=""
_line=0
_rc=0

# LINENO is read on the trap's first line: later lines add their offset.
trap '_line=$LINENO
    if [[ "$PR_COMMAND" -eq 1 ]]; then
        echo "cpf: validate-pr internal error; blocking (line $_line)" >&2
        exit 2
    fi
    exit 0' ERR

# Also covers exits that bypass the ERR trap (set -u on an unset variable).
trap '
    _rc=$?
    if [[ -n "$WORK" ]]; then
        rm -rf "$WORK" || true
    fi
    if [[ "$_rc" -ne 0 && "$_rc" -ne 2 ]]; then
        if [[ "$PR_COMMAND" -eq 1 ]]; then
            echo "cpf: validate-pr internal error; blocking (exit $_rc)" >&2
            _rc=2
        else
            _rc=0
        fi
    fi
    exit "$_rc"' EXIT

if ! command -v jq >/dev/null 2>&1; then
    echo "cpf: jq not found, skipping hook" \
        "(run /cpf:specforge doctor)" >&2
    exit 0
fi

INPUT=$(cat /dev/stdin)
COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // empty' 2>/dev/null || echo "")

# Only check gh pr create commands
if ! grep -qE 'gh\s+pr\s+create' <<<"$COMMAND"; then
    exit 0
fi
PR_COMMAND=1

# Extract the titles and bodies from the command, then apply the shared
# commit/PR rules from the cpf checks runtime (the same rules commit-msg
# and CI enforce).
if ! command -v python3 >/dev/null 2>&1; then
    echo "cpf: python3 not found, skipping PR validation" \
        "(run /cpf:specforge doctor)" >&2
    exit 0
fi
WORK="$(mktemp -d)"
# The command goes through a file, not argv: Linux caps one argument at
# 128 KB.
printf '%s' "$COMMAND" >"$WORK/command"
# Writes title.N and body.N files into $WORK, one per text to check.
# Parsing rules:
# - heredoc bodies are cut out before tokenizing and put back into the
#   values they belong to; every heredoc is also checked as body text;
# - the command is tokenized with shlex (POSIX rules) and split into
#   simple commands at ; & && | || ( ) and newlines;
# - in each `gh pr create` invocation: --title/-t, --body/-b and
#   --body-file/-F, as separate words, --flag=value or -tvalue;
# - a word that itself contains `gh pr create` (bash -c '...') is parsed
#   the same way;
# - --body-file is read relative to the working directory; - (stdin) and
#   unreadable files are reported and not checked;
# - if the command cannot be tokenized, its whole text is checked as body.
python3 - "$WORK" <<'PYTHON_SCRIPT'
import os
import re
import shlex
import sys

work = sys.argv[1]
with open(os.path.join(work, "command"), encoding="utf-8", errors="replace") as f:
    command = f.read()

GH_RE = re.compile(r"gh\s+pr\s+create")
HEREDOC_RE = re.compile(
    r"(?<!<)<<(?!<)(-?)[ \t]*"
    r"(?:'([^'\n]+)'|\"([^\"\n]+)\"|\\?([A-Za-z_][A-Za-z0-9_]*))"
)
PLACEHOLDER_RE = re.compile(r"__CPF_HEREDOC_(\d+)__")
PUNCT = ";&|()<>\n"
FLAGS = {
    "--title": "title", "-t": "title",
    "--body": "body", "-b": "body",
    "--body-file": "file", "-F": "file",
}

heredocs = []
used = set()
titles = []
bodies = []
files = []


def note(msg):
    print(f"cpf: {msg}", file=sys.stderr)


def strip_heredocs(text):
    """Replace each heredoc body with a placeholder word."""
    out = []
    pos = 0
    while True:
        m = HEREDOC_RE.search(text, pos)
        if not m:
            out.append(text[pos:])
            break
        nl = text.find("\n", m.end())
        if nl < 0:
            out.append(text[pos:])
            break
        delim = m.group(2) or m.group(3) or m.group(4)
        strip_tabs = m.group(1) == "-"
        start = nl + 1
        end_body = resume = len(text)
        cur = start
        while cur < len(text):
            e = text.find("\n", cur)
            line_end = len(text) if e < 0 else e
            line = text[cur:line_end]
            if strip_tabs:
                line = line.lstrip("\t")
            if line.rstrip() == delim or re.match(re.escape(delim) + r"\s*\)", line):
                end_body = resume = cur
                break
            if e < 0:
                break
            cur = e + 1
        heredocs.append(text[start:end_body])
        out.append(text[pos:start])
        out.append(f"__CPF_HEREDOC_{len(heredocs) - 1}__\n")
        pos = resume
    return "".join(out)


def restore(value, mark=True):
    """Put heredoc bodies back; mark them as checked through this value."""
    def put_back(m):
        idx = int(m.group(1))
        if idx >= len(heredocs):
            return m.group(0)
        if mark:
            used.add(idx)
        return heredocs[idx]
    return PLACEHOLDER_RE.sub(put_back, value)


def tokenize(text):
    lex = shlex.shlex(text, posix=True, punctuation_chars=PUNCT)
    lex.whitespace = " \t\r"
    lex.whitespace_split = True
    lex.commenters = ""
    return list(lex)


def is_separator(tok):
    if not tok or any(c not in PUNCT for c in tok):
        return False
    return any(c in ";|()\n" for c in tok) or tok in ("&", "&&")


def handle_args(args):
    i = 0
    while i < len(args):
        arg = args[i]
        i += 1
        kind = value = None
        if arg.startswith("--") and "=" in arg:
            name, value = arg.split("=", 1)
            kind = FLAGS.get(name)
        elif arg in FLAGS:
            kind = FLAGS[arg]
            if i < len(args):
                value = args[i]
                i += 1
        elif len(arg) > 2 and not arg.startswith("--") and arg[:2] in FLAGS:
            kind = FLAGS[arg[:2]]
            value = arg[2:]
        if kind is None or value is None:
            continue
        value = restore(value)
        if kind == "title":
            titles.append(value)
        elif kind == "body":
            bodies.append(value)
        else:
            files.append(value)


def parse(text, depth=0):
    tokens = tokenize(strip_heredocs(text))
    segment = []
    for tok in tokens + ["\n"]:
        if not is_separator(tok):
            segment.append(tok)
            continue
        rest = segment
        for i in range(len(segment) - 2):
            if (os.path.basename(segment[i]) == "gh"
                    and segment[i + 1] == "pr" and segment[i + 2] == "create"):
                handle_args(segment[i + 3:])
                rest = segment[:i]
                break
        if depth < 3:
            for word in rest:
                word = restore(word, mark=False)
                if GH_RE.search(word):
                    parse(word, depth + 1)
        segment = []


try:
    parse(command)
except ValueError:
    note("could not parse the gh pr create command; checking its whole text")
    titles = []
    bodies = [command]
    files = []
else:
    for path in files:
        if path == "-":
            if not heredocs:
                note("PR body read from stdin was not checked"
                     " (CI commit-standards still checks the PR)")
            continue
        full = os.path.expandvars(os.path.expanduser(path))
        try:
            with open(full, encoding="utf-8", errors="replace") as f:
                bodies.append(f.read())
        except OSError as e:
            note(f"could not read PR body file {path} ({e.strerror});"
                 " body not checked (CI commit-standards still checks the PR)")
    # Every heredoc is checked: it may feed --body-file - or a body file
    # this same command writes before gh runs.
    for idx, text in enumerate(heredocs):
        if idx not in used:
            bodies.append(text)

for n, title in enumerate(titles):
    with open(os.path.join(work, f"title.{n}"), "w", encoding="utf-8") as f:
        f.write(title)
for n, body in enumerate(bodies):
    with open(os.path.join(work, f"body.{n}"), "w", encoding="utf-8") as f:
        f.write(body)
PYTHON_SCRIPT

# shellcheck source=_runtime.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/_runtime.sh"
PROJECT_ROOT="$(cpf_hook_project_root)"
CHECK="$(cpf_runtime_dir "$PROJECT_ROOT")/commit-check.sh"
if [[ ! -f "$CHECK" ]]; then
    echo "cpf: commit-check.sh not found at $CHECK; blocking" \
        "(run /cpf:specforge doctor)" >&2
    exit 2
fi

RC=0
for FILE in "$WORK"/title.*; do
    [[ -e "$FILE" ]] || continue
    TITLE="$(cat "$FILE")"
    [[ -n "$TITLE" ]] || continue
    OUT="$(bash "$CHECK" --title "$TITLE" 2>&1)" || { RC=1; echo "$OUT" >&2; }
done
for FILE in "$WORK"/body.*; do
    [[ -s "$FILE" ]] || continue
    OUT="$(bash "$CHECK" --text-file "$FILE" 2>&1)" || { RC=1; echo "$OUT" >&2; }
done
if [[ "$RC" -ne 0 ]]; then
    echo "PR validation failed." >&2
    exit 2
fi
exit 0
