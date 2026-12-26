#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# Commit-rule parity: one table of subjects, checked through every entry
# point that enforces cpf's commit and PR rules:
#   git      the projected commit-msg hook, in a downstream-style repo
#   agent    the Claude Code PR hook (validate-pr.sh) on `gh pr create`
#   ci       commit-check.sh --range over a real commit (CI jobs)
#   title    commit-check.sh --title (CI PR-title check)
# Every entry point must reach the same verdict for every subject.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCAFFOLD="$REPO_ROOT/.claude-plugin/scaffold/common/.cpf"
PR_HOOK="$REPO_ROOT/.claude-plugin/hooks/validate-pr.sh"

PASSED=0
FAILED=0
TOTAL=0

pass() {
    echo "PASS: $1"
    PASSED=$((PASSED + 1))
    TOTAL=$((TOTAL + 1))
}

fail() {
    echo "FAIL: $1"
    FAILED=$((FAILED + 1))
    TOTAL=$((TOTAL + 1))
}

WORKDIR=""
trap '[[ -n "$WORKDIR" && -d "$WORKDIR" ]] && rm -rf "$WORKDIR"' EXIT
WORKDIR="$(mktemp -d 2>/dev/null || mktemp -d -t 'cpf-rules')"

# Downstream-style repo: projected runtime and installed git hooks.
REPO="$WORKDIR/repo"
mkdir -p "$REPO/.cpf"
cp -R "$SCAFFOLD/runtime" "$REPO/.cpf/runtime"
cp -R "$SCAFFOLD/scripts" "$REPO/.cpf/scripts"
(
    cd "$REPO" || exit 1
    git init -q
    git config user.email t@e
    git config user.name t
    git checkout -q -b feat/test
    bash .cpf/scripts/install-hooks.sh >/dev/null
    git commit -q --allow-empty --no-verify -m "chore: base"
)
BASE="$(git -C "$REPO" rev-parse HEAD)"

# verdict: 0 accepted, 1 rejected
v_git() {
    printf 'x\n' >>"$REPO/f.txt"
    git -C "$REPO" add f.txt
    if git -C "$REPO" commit -q -m "$1" >/dev/null 2>&1; then
        git -C "$REPO" reset -q --soft HEAD~1
        echo 0
    else
        echo 1
    fi
}

v_agent() {
    local json rc=0
    json="$(jq -n --arg t "$1" '{tool_input: {command: ("gh pr create --title \"" + $t + "\" --body \"Details.\"")}}')"
    printf '%s' "$json" | CLAUDE_PROJECT_DIR="$REPO" bash "$PR_HOOK" >/dev/null 2>&1 || rc=$?
    [[ "$rc" -eq 0 ]] && echo 0 || echo 1
}

v_ci() {
    local head rc=0
    git -C "$REPO" commit -q --allow-empty --no-verify -m "$1"
    head="$(git -C "$REPO" rev-parse HEAD)"
    (cd "$REPO" && bash .cpf/runtime/commit-check.sh --range "$BASE..$head") >/dev/null 2>&1 || rc=$?
    git -C "$REPO" reset -q --hard "$BASE"
    [[ "$rc" -eq 0 ]] && echo 0 || echo 1
}

v_title() {
    local rc=0
    (cd "$REPO" && bash .cpf/runtime/commit-check.sh --title "$1") >/dev/null 2>&1 || rc=$?
    [[ "$rc" -eq 0 ]] && echo 0 || echo 1
}

check() {
    local want="$1" subject="$2" got
    got="$(v_git "$subject") $(v_agent "$subject") $(v_ci "$subject") $(v_title "$subject")"
    if [[ "$got" == "$want $want $want $want" ]]; then
        pass "[$want] git/agent/ci/title agree: $subject"
    else
        fail "expected $want at every entry point, got git/agent/ci/title = $got: $subject"
    fi
}

echo "=== accepted everywhere ==="
check 0 "feat: add login"
check 0 "fix(auth): resolve token expiry"
check 0 "docs: update Claude Code usage"
check 0 "fix: read CLAUDE_PROJECT_DIR in .claude/settings.json"
check 0 "feat!: drop node 18"
check 0 "feat(api)!: drop v1"
check 0 "chore: bump openai from 1.0 to 1.1"
check 0 "chore: bump @anthropic-ai/sdk to 1.2"
check 0 "fix: read GPT partition tables"
check 0 "docs: mark finished steps with ✓"
check 0 "chore(deps): bump enhanced-resolve from 5.17.0 to 5.18.0"
check 0 "chore(deps): bump polished from 4.1.0 to 4.2.0"
check 0 "fix: refined types in zod"
check 0 "chore(deps): bump gpt-tokenizer from 2.1.0 to 2.2.0"
check 0 "chore(deps): bump gpt-3-encoder from 1.1.3 to 1.1.4"
check 0 "chore(deps): update dependency gpt-tokenizer to v3"
check 0 "chore(deps): bump chatgpt from 5.0.0 to 5.1.0"
check 0 "chore: bump claude from 1.0.0 to 1.1.0"
check 0 "chore(deps): bump OpenAI from 2.0.0 to 2.1.0"

echo ""
echo "=== rejected everywhere ==="
check 1 "added login"
check 1 "feat: I have added login"
check 1 "feat: seamless integration"
check 1 "fix: update Claude integration"
check 1 "feat: add rocket 🚀"
check 1 "chore: Certainly, done"
check 1 "feat: switch to OpenAI"
check 1 "fix: beautified the parser"
check 1 "perf: improved efficiency of the parser"
check 1 "fix: apply my changes to the parser"
check 1 "feat: add star ⭐"
check 1 "docs: add flag 🇩🇪"
check 1 "docs: show Claude's output"
check 1 "docs: by **Claude**"
check 1 "docs: see [Claude](https://claude.ai)"
check 1 "feat: switch to openai"
check 1 "feat: use GPT-4 for summaries"
check 1 "feat: update GPT-4 to GPT-4.1"
check 1 "feat: bump gpt-4 to gpt-4.1"
check 1 "feat: update Claude to version 5"
check 1 "docs: update the ChatGPT guide"
check 1 "feat drop the colon"
check 1 "Merge branch 'x' into y"
check 1 "Merge pull request #1 from a/b"
check 1 "chore: bump robust handling of retries"

echo ""
echo "=== names, branding, emoji: commit-check.sh --title in two locales ==="
# One "<expected exit> <title>" per line.
title_table() {
    local want title lc rc bad=0
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        want="${line%% *}"
        title="${line#* }"
        for lc in C en_US.UTF-8; do
            rc=0
            LC_ALL="$lc" bash "$REPO/.cpf/runtime/commit-check.sh" --title "$title" >/dev/null 2>&1 || rc=$?
            if [[ "$rc" -ne "$want" ]]; then
                fail "LC_ALL=$lc: expected $want, got $rc: $title"
                bad=1
            fi
        done
    done
    [[ "$bad" -eq 0 ]] && pass "$1"
}
title_table "Claude: the word, identifiers, the product name" <<'EOF'
0 docs: see Claude Code
1 docs: Claude's output
1 docs: by **Claude**
1 docs: by _Claude_
1 docs: [Claude](https://claude.ai)
1 docs: Claude-generated text
1 docs: Claude: does it
1 docs: ask Claude.
1 docs: Claude’s output
0 docs: claude-code and claude.ai and /claude and ~/.claude/x
0 docs: use claude_x, CLAUDE.md, .claude/settings.json, $CLAUDE
0 docs: Works in [Claude Code](https://claude.com/claude-code)
0 docs: run `claude --version`
1 docs: Claude Codex
1 docs: Claude Opus
0 docs: Claude Code's hooks
1 docs: "Claude" quoted
1 docs: update claude integration
EOF
title_table "vendors: branding fails; packages, identifiers, GPT disks pass" <<'EOF'
0 chore: bump openai from 1.0 to 1.1
0 chore: bump @anthropic-ai/sdk to 1.2
0 chore(deps): bump openai
0 chore(deps): bump openai and anthropic
0 chore(deps): bump openai, anthropic, and gitpython from 1 to 2
0 chore(deps): update dependency openai to v4.5.0
0 chore: update openai requirement from ~=1.0 to ~=1.1
0 chore: Bump OpenAI from 2.0 to 2.1
0 chore: Bump Azure.AI.OpenAI from 2.0 to 2.1
0 fix: read GPT partition tables
0 fix: convert MBR to GPT
0 fix: reset the GPT timer
0 docs: call api.openai.com via langchain-openai
0 fix: read OPENAI_API_KEY and src/OpenAI/Client.php
1 feat: switch to OpenAI
1 feat: switch to openai
1 feat: use GPT-4 for it
1 feat: use gpt-4.1 for it
1 feat: ChatGPT export
1 feat: GPT summaries
1 feat: Anthropic/OpenAI support
1 docs: by GitHub Copilot
1 chore: bump GPT to 5
1 docs: ask OpenAI's API
0 docs: edit .github/copilot-instructions.md
1 docs: Claude/Copilot support
0 docs: edit App/Http/OpenAI.php
EOF
title_table "emoji: pictures fail, plain symbols and other scripts pass" <<'EOF'
1 docs: ⭐ new
1 docs: 🇩🇪
1 docs: 1️⃣ x
1 docs: ✅
1 docs: ⚠ x
1 docs: ✔ x
0 docs: ✓ ✗ ★ → ➜ ™ © ♠ é ü 漢字 … –
0 docs: क्‍ष zwj
1 docs: 🚀
1 docs: 🫠
EOF
title_table "git's own subjects and autosquash commits in a title" <<'EOF'
0 Revert "feat: a robust thing"
0 Revert "feat: x (#12)" (#13)
0 Reapply "feat: x"
1 Revert the thing
1 fixup! feat: x
1 squash! feat: x
1 amend! feat: x
EOF

title_table "adjectives: prose fails; packages, paths, options and code spans pass" <<'EOF'
0 chore: bump polished from 4.1.0 to 4.2.0 in the js group
0 chore(deps): bump polished in the js group
0 chore(deps): bump polished and enhanced-resolve
0 chore(deps): bump polished
0 fix(deps): update dependency polished to v4.2.0
0 chore: update polished requirement from ~4.1 to ~4.2
0 chore: upgrade streamlined-x
0 chore: add polished 4.2.0
0 fix: read src/robust/index.js and robust.config.js
0 docs: describe `robust` mode
0 feat: accept --enhanced and mode=robust
0 docs: Do I have to upgrade?
0 docs: drop the `Co-Authored-By:` rule text
1 feat: robust parser
1 feat: a robust, fast parser
1 feat: **robust** parser
1 feat: _robust_ parser
1 feat: the parser is robust.
1 feat: Enhanced logging
1 feat: "powerful" search
1 feat: refined the layout
1 feat: upgrade to polished UI
1 fix: update robust handling
1 docs: I have to say
EOF

echo ""
echo "=== PR title length: error by default, warning on request (bot PRs) ==="
LONG_TITLE="chore: bump markdownlint-cli2 from 0.23.10 to 0.23.11 in the js group"
CC="$REPO/.cpf/runtime/commit-check.sh"
if ! bash "$CC" --title "$LONG_TITLE" --pr 62 >/dev/null 2>&1; then
    pass "over-long PR title fails by default"
else
    fail "over-long PR title passed by default"
fi
if OUT="$(bash "$CC" --title "$LONG_TITLE" --pr 62 --title-length warn 2>&1)" \
    && grep -q 'WARN: PR title is' <<<"$OUT"; then
    pass "--title-length warn: over-long title warns and passes"
else
    fail "--title-length warn did not downgrade the length error"
fi
if ! bash "$CC" --title "bump prettier" --title-length warn >/dev/null 2>&1; then
    pass "--title-length warn keeps the conventional format rule"
else
    fail "--title-length warn skipped the format rule"
fi

# Characters, not bytes, whatever the locale.
UMLAUTS="fix: $(printf 'ü%.0s' 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 \
    31 32 33 34 35 36 37 38 39 40 41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59 60 61 62 63 64 65 66 67)"
for lc in C en_US.UTF-8; do
    if LC_ALL="$lc" bash "$CC" --title "$UMLAUTS" >/dev/null 2>&1 \
        && ! LC_ALL="$lc" bash "$CC" --title "${UMLAUTS}x" >/dev/null 2>&1; then
        pass "title length counts characters with LC_ALL=$lc"
    else
        fail "title length is wrong with LC_ALL=$lc"
    fi
done
if OUT="$(bash "$CC" --title "Revert \"$LONG_TITLE\"" --pr 62 2>&1)" && grep -q 'WARN: PR title is' <<<"$OUT"; then
    pass "a Revert title over the limit warns: GitHub wrote it"
else
    fail "a long Revert title: $OUT"
fi

echo ""
echo "=== prose over line breaks, attribution, no python3 needed ==="
TEXT="$WORKDIR/text.md"
text_rc() {
    printf '%s\n' "$1" >"$TEXT"
    local rc=0
    bash "$CC" --text-file "$TEXT" >/dev/null 2>&1 || rc=$?
    echo "$rc"
}
expect_text() {
    if [[ "$(text_rc "$3")" == "$1" ]]; then pass "$2"; else fail "$2"; fi
}
expect_text 0 "Claude Code wrapped over a line break" $'This documents how Claude\nCode runs hooks.'
expect_text 0 "Claude Code wrapped in a list item and a quote" $'- see Claude\n  Code\n\n> with Claude\n> Code'
expect_text 1 "Claude at the end of a paragraph, Code in the next" $'Written by Claude\n\nCode follows.'
expect_text 1 "a banned phrase wrapped over a line break" $'It shows improved\nefficiency.'
expect_text 0 "words of two paragraphs are no phrase" $'For users I\n\nhave been told'
expect_text 1 "Generated with Claude" 'Generated with [Claude](https://claude.ai)'
expect_text 1 "Generated with Claude Code" 'Generated with [Claude Code](https://claude.com/claude-code)'
expect_text 0 "a link to Claude Code" 'Works in [Claude Code](https://claude.com/claude-code)'
expect_text 0 "generated files are no attribution" 'The files are generated by the build.'
expect_text 1 "typographic apostrophe" $'I\xe2\x80\x99ve done it.'
# shellcheck disable=SC2016  # Markdown code spans
DEPENDABOT='chore(deps): bump openai

Bumps the ai group with 2 updates: [openai](https://github.com/openai/openai-python) and [anthropic](https://github.com/anthropics/anthropic-sdk-python).


Updates `openai` from 3.59.0 to 3.62.2
- [Release notes](https://github.com/openai/openai-python/releases)
- [Commits](https://github.com/openai/openai-python/compare/v3.59.0...v3.62.2)

---
updated-dependencies:
- dependency-name: openai
  dependency-version: 3.62.2
  dependency-type: direct:production
- dependency-name: "@anthropic-ai/sdk"
  dependency-version: 1.2.0
...

Signed-off-by: dependabot[bot] <support@github.com>'
expect_text 0 "the body of a Dependabot commit" "$DEPENDABOT"
# shellcheck disable=SC2016  # Markdown code spans
DEPENDABOT_JS='Bumps the js group with 2 updates: [polished](https://github.com/styled-components/polished) and [enhanced-resolve](https://github.com/webpack/enhanced-resolve).

Updates `polished` from 4.1.0 to 4.2.0
- [Release notes](https://github.com/styled-components/polished/releases)

---
updated-dependencies:
- dependency-name: polished
  dependency-version: 4.2.0'
expect_text 0 "a Dependabot body with an adjective for a name" "$DEPENDABOT_JS"
# shellcheck disable=SC2016  # Markdown code spans
{
    expect_text 0 "an adjective in a code span" 'See `robust-predicates` and `robust`.'
    expect_text 0 "a trailer as a code span" 'Removes the `Co-Authored-By: X <a@b>` example'
}
expect_text 1 "an adjective as a link text" 'A [robust](https://x.example/z) thing'
expect_text 1 "an adjective wrapped over a line break" $'A thing that is\nrobust.'
expect_text 0 "a trailer by name" 'The Co-Authored-By: trailer is rejected.'
expect_text 1 "a trailer after another" $'x\n\nSigned-off-by: B <b@b>\nco-authored-by: A <a@b.c>'
expect_text 1 "a trailer after a literal backslash-n" 'x\n\nCo-Authored-By: A <a@b.c>'
expect_text 0 "AI-free is no attribution" 'Made by AI-free tooling'
expect_text 0 "a directory named ai" 'assisted by ai/ directory'
expect_text 1 "Made by AI" 'Made by AI.'
expect_text 1 "Made by an AI-powered tool" 'Made by an AI-powered tool'

echo ""
echo "=== any bytes, any size: what the hooks run on a stock Mac ==="
# The macOS tools and /bin/bash 3.2, in a UTF-8 locale.
STOCK_BASH="$(command -v bash)"
STOCK_PATH="$PATH"
if [[ "$(uname -s)" == Darwin ]]; then
    STOCK_BASH=/bin/bash
    STOCK_PATH="/usr/bin:/bin:/usr/sbin:/sbin"
fi
# stock_text <limit in seconds> <mode>: checks $TEXT, prints the exit code,
# or "slow". The time on an idle machine is under half a second.
stock_text() {
    local pid i=0 rc=0
    env -u LC_ALL LANG=en_US.UTF-8 PATH="$STOCK_PATH" "$STOCK_BASH" "$CC" "$2" "$TEXT" >"$WORKDIR/stock.out" 2>&1 &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        i=$((i + 1))
        if [[ "$i" -gt $(($1 * 5)) ]]; then
            kill -9 "$pid" 2>/dev/null
            wait "$pid" 2>/dev/null
            echo slow
            return 0
        fi
        sleep 0.2
    done
    wait "$pid" || rc=$?
    echo "$rc"
}
stock_case() {
    local want="$1" label="$2" mode="$3" got
    got="$(stock_text 20 "$mode")"
    if [[ "$got" == "$want" ]]; then pass "$label"; else fail "$label: $got, expected $want: $(head -c 300 "$WORKDIR/stock.out")"; fi
}
printf 'Caf\351 opened.\n' >"$TEXT"
stock_case 0 "a Latin-1 byte in a PR text" --text-file
printf 'Caf\351 opened, a robust one.\n' >"$TEXT"
stock_case 1 "a word after a Latin-1 byte" --text-file
if grep -q 'Marketing adjective' "$WORKDIR/stock.out"; then
    pass "and the rule is named"
else
    fail "the rule is not named: $(cat "$WORKDIR/stock.out")"
fi
printf 'fix: caf\351\n\nBody.\n' >"$TEXT"
stock_case 0 "a Latin-1 byte in a subject" --message-file
{ echo "feat: x" && echo && yes "the parser reads each line and checks it against the rules" | head -n 340; } >"$TEXT"
stock_case 0 "a 20 KB commit message" --message-file
yes "漢字と仮名の文章です。" | head -n 2000 >"$TEXT"
stock_case 0 "a 65 KB PR text in Japanese" --text-file
yes "漢字と仮名の文章です。" | head -n 2000 | tr -d '\n' >"$TEXT"
printf '\360\237\232\200' >>"$TEXT"
stock_case 1 "an emoji at the end of 65 KB in one line" --text-file
yes "Foo/Bar x-robust [a](b/c) openai/x" | head -n 2000 | tr '\n' ' ' >"$TEXT"
stock_case 0 "65 KB of paths and links in one line" --text-file

STUB="$WORKDIR/stub"
mkdir -p "$STUB"
printf '#!/bin/sh\necho "No version is set for shim" >&2\nexit 1\n' >"$STUB/python3"
chmod +x "$STUB/python3"
if PATH="$STUB:$PATH" bash "$CC" --title "feat: rocket 🚀" >/dev/null 2>&1; then
    fail "an emoji passes when python3 does not run"
else
    pass "emoji are found when python3 does not run"
fi

# A python3 that does nothing and reports success finds no title either:
# another copy, or the whole text, is checked. A mention stays a mention.
# silent_python <expected exit> <label> <PATH> <command>
silent_python() {
    local rc=0
    jq -n --arg c "$4" '{tool_input: {command: $c}}' >"$WORKDIR/silent.json"
    (cd "$REPO" && PATH="$3" bash "$PR_HOOK" <"$WORKDIR/silent.json") >/dev/null 2>&1 || rc=$?
    if [[ "$rc" -eq "$1" ]]; then pass "$2"; else fail "$2 (exit $rc)"; fi
}
SILENT="$WORKDIR/silent"
mkdir -p "$SILENT"
printf '#!/bin/sh\nexit 0\n' >"$SILENT/python3"
chmod +x "$SILENT/python3"
# Every tool but a python3 that works.
ONLY="$WORKDIR/only"
mkdir -p "$ONLY"
for tool in awk bash basename cat cp dirname env git grep head jq mktemp rm sed sort tail tr uname wc; do
    ln -sf "$(type -P "$tool")" "$ONLY/$tool"
done
silent_python 2 "silent python3, another copy works: a bad title blocks" "$SILENT:$PATH" 'gh pr create --title "Added stuff" --body x'
silent_python 0 "silent python3, another copy works: a good title passes" "$SILENT:$PATH" 'gh pr create --title "feat: add x" --body x'
silent_python 0 "silent python3, another copy works: a mention passes" "$SILENT:$PATH" 'grep -rn "gh pr create --title Added" docs'
silent_python 2 "only a silent python3: a bad body blocks" "$SILENT:$ONLY" 'gh pr create --title "feat: add x" --body "Written by Claude."'
silent_python 0 "only a silent python3: a good text passes" "$SILENT:$ONLY" 'gh pr create --title "feat: add x" --body x'

# A long line full of names is judged in pieces: every part of it counts.
# --text-file <expected exit> <label> <text>
long_line() {
    local rc=0 start="$SECONDS"
    printf '%s\n' "$3" >"$WORKDIR/long"
    bash "$REPO/.cpf/runtime/commit-check.sh" --text-file "$WORKDIR/long" >/dev/null 2>&1 || rc=$?
    if [[ "$rc" -eq "$1" && $((SECONDS - start)) -le 10 ]]; then
        pass "$2"
    else
        fail "$2 (exit $rc, $((SECONDS - start)) s)"
    fi
}
# shellcheck disable=SC2016  # Markdown code spans
FILL="$(yes 'set openai_key and x-claude-y in `a claude b`, Claude Code and polished-x.' | head -n 4000 | tr '\n' ' ' || true)"
long_line 0 "300 KB of names in one line pass" "$FILL"
long_line 0 "760 KB of short names in one line pass in time" \
    "$(yes 'a_gpt b_claude c_robust' | head -n 33000 | tr '\n' ' ' || true)"
long_line 1 "a brand at the end of them is found" "$FILL ask ChatGPT"
long_line 1 "a brand in the middle is found" "${FILL:0:150000} ask Claude now $FILL"
long_line 1 "an adjective before them is found" "a robust thing $FILL"

echo ""
echo "=== the message git will store: hook and CI agree ==="
CM="$WORKDIR/cm"
git init -q -b feat/x "$CM"
mkdir -p "$CM/.cpf"
cp -R "$SCAFFOLD/runtime" "$CM/.cpf/runtime"
cp "$SCAFFOLD/scripts/hooks/commit-msg" "$CM/.git/hooks/commit-msg"
chmod +x "$CM/.git/hooks/commit-msg"
git -C "$CM" commit -q --allow-empty --no-verify -m "chore: base"
# An editor that puts $EDIT_TEXT before what git wrote.
cat >"$WORKDIR/editor" <<'EOF'
#!/bin/bash
{ printf '%b' "$EDIT_TEXT"; cat "$1"; } >"$1.new" && mv "$1.new" "$1"
EOF
chmod +x "$WORKDIR/editor"
# commit_case <hook verdict> <label> <git commit args...>: the verdict of the
# hook, and the same from --range on what git stored.
commit_case() {
    local want="$1" label="$2" rc=0 ci=0 head
    shift 2
    git -C "$CM" reset -q --hard
    head="$(git -C "$CM" rev-parse HEAD)"
    # In a tracked file: only commit -v shows these words.
    echo "robust, I have it, Claude $RANDOM" >>"$CM/f.txt"
    git -C "$CM" add f.txt
    (cd "$CM" && GIT_EDITOR="${CASE_EDITOR-$WORKDIR/editor}" git "$@") >"$WORKDIR/cm.log" 2>&1 || rc=1
    if [[ "$rc" -ne "$want" ]]; then
        fail "$label: hook verdict $rc, expected $want: $(tr '\n' ';' <"$WORKDIR/cm.log")"
        return
    fi
    if [[ "$rc" -eq 1 ]]; then
        (cd "$CM" && GIT_EDITOR="${CASE_EDITOR-$WORKDIR/editor}" git "$1" --no-verify "${@:2}") >/dev/null 2>&1
    fi
    if [[ "$(git -C "$CM" rev-parse HEAD)" == "$head" ]]; then
        fail "$label: nothing was committed"
        return
    fi
    (cd "$CM" && bash .cpf/runtime/commit-check.sh --range "$head..HEAD") >/dev/null 2>&1 || ci=1
    if [[ "$ci" -eq "$want" ]]; then
        pass "$label: hook and CI say $want"
    else
        fail "$label: hook says $want, CI says $ci"
    fi
}
export EDIT_TEXT=""
commit_case 1 "commit -m keeps a # line" commit -m "feat: x" -m "# I have done it"
commit_case 0 "commit -m with a harmless # line" commit -m "feat: x" -m "# Heading"
EDIT_TEXT='feat: x\n\n# I have a comment\n' commit_case 0 "an editor's # lines are comments" commit
EDIT_TEXT='feat: x\n' commit_case 0 "commit -v: the diff is not the message" commit -v
EDIT_TEXT='\n\nfeat: x\n' commit_case 0 "leading blank lines" commit
CASE_EDITOR=: commit_case 1 "GIT_EDITOR=: from the user, comments stripped" commit -e -m "feat: I have x"
CASE_EDITOR=: commit_case 0 "GIT_EDITOR=: from the user, git's template" commit -e -v -m "feat: x"
git -C "$CM" config commit.verbose true
EDIT_TEXT='feat: x\n' commit_case 0 "commit.verbose" commit
git -C "$CM" config --unset commit.verbose
git -C "$CM" config commit.cleanup whitespace
EDIT_TEXT='feat: x\n\n# I have a line\n' commit_case 1 "commit.cleanup=whitespace keeps # lines" commit
git -C "$CM" config commit.cleanup scissors
EDIT_TEXT='feat: x\n\n# I have a line\n' commit_case 1 "commit.cleanup=scissors keeps # lines" commit
EDIT_TEXT='feat: x\n' commit_case 0 "commit.cleanup=scissors cuts at the scissors" commit
git -C "$CM" config commit.cleanup strip
commit_case 0 "commit.cleanup=strip drops # lines of -m" commit -m "feat: x" -m "# I have done it"
git -C "$CM" config --unset commit.cleanup
git -C "$CM" config core.commentChar ";"
EDIT_TEXT='feat: x\n\n; I have a comment\n' commit_case 0 "core.commentChar: its lines are comments" commit
EDIT_TEXT='feat: x\n\n# I have a line\n' commit_case 1 "core.commentChar: # lines are text" commit
git -C "$CM" config --unset core.commentChar
printf 'feat: gr\374n, Claude did\n' >"$WORKDIR/latin1"
git -C "$CM" config i18n.commitEncoding ISO-8859-1
commit_case 1 "a Latin-1 message" commit -F "$WORKDIR/latin1"
git -C "$CM" config --unset i18n.commitEncoding

# Allowed in the hook, not in CI.
hook_only() {
    local label="$1" rc=0
    shift
    echo "$RANDOM" >>"$CM/f.txt"
    git -C "$CM" add f.txt
    (cd "$CM" && GIT_EDITOR=true git "$@") >/dev/null 2>&1 || rc=1
    if [[ "$rc" -eq 0 ]] && ! (cd "$CM" && bash .cpf/runtime/commit-check.sh --range HEAD~1..HEAD) >/dev/null 2>&1; then
        pass "$label: accepted locally, rejected in CI"
    else
        fail "$label: hook verdict $rc, or CI accepts it"
    fi
}
git -C "$CM" commit -q --allow-empty --no-verify -m "feat: target"
TARGET="$(git -C "$CM" rev-parse HEAD)"
hook_only "fixup!" commit --fixup "$TARGET"
hook_only "squash!" commit --squash "$TARGET" -m "more"
hook_only "amend!" commit --fixup "amend:$TARGET"
echo "more" >>"$CM/f.txt"
git -C "$CM" commit -q -a --no-verify -m "feat: a robust thing"
if (cd "$CM" && git revert --no-edit HEAD) >/dev/null 2>&1 \
    && (cd "$CM" && git revert --no-edit HEAD) >/dev/null 2>&1 \
    && (cd "$CM" && bash .cpf/runtime/commit-check.sh --range HEAD~2..HEAD) >/dev/null 2>&1; then
    pass "git revert, and the revert of a revert, pass the hook and CI"
else
    fail "git revert is rejected: $(git -C "$CM" log -2 --format=%s | tr '\n' ';')"
fi

echo ""
echo "=== PR title: --gitlab-draft strips a GitLab draft prefix before the rules ==="
title_rc() {
    local rc=0
    bash "$CC" --title "$1" --gitlab-draft >/dev/null 2>&1 || rc=$?
    echo "$rc"
}
GL_OUT="$(bash "$CC" --title "no type" --gitlab-draft 2>&1)" || true
GH_OUT="$(bash "$CC" --title "no type" 2>&1)" || true
if [[ "$GL_OUT" == *"Merge request title"* && "$GH_OUT" == *"PR title"* ]]; then
    pass "GitLab says merge request title, GitHub PR title"
else
    fail "the name of the title: $GL_OUT; $GH_OUT"
fi
for t in "Draft: feat: add login" "[Draft] fix: token expiry" \
    "(Draft) docs: usage" "draft:feat: lower case" "DRAFT: ci: upper case" \
    "WIP: chore: old marker" "[WIP] test: old marker" "  Draft:   refactor: spaces" \
    "Draft: Draft: feat: two prefixes" "Draft:Draft:feat: no spaces" \
    "[Draft] WIP: (draft) DRAFT:  [wip] fix: any mix"; do
    if [[ "$(title_rc "$t")" -eq 0 ]]; then
        pass "draft title accepted: $t"
    else
        fail "draft title rejected: $t"
    fi
done
for t in "Draft: Draft: added login" "Draft: Draft:" "Draft feat: no colon" \
    "Drafty: feat: not a prefix" "(WIP) feat: not a GitLab prefix" \
    "Draft: added login" "Draft: feat: seamless login"; do
    if [[ "$(title_rc "$t")" -ne 0 ]]; then
        pass "title still rejected: $t"
    else
        fail "title accepted: $t"
    fi
done
# 68 characters once "Draft: " (7) is stripped; 75 with it.
DRAFT_LONG="Draft: chore: bump markdownlint-cli2 from 0.23.10 to 0.23.11 in the js deps"
if [[ "$(title_rc "$DRAFT_LONG")" -eq 0 ]]; then
    pass "length is checked on the title without the draft prefix"
else
    fail "draft prefix counted toward the title length"
fi
if bash "$CC" --title "[Draft] $DRAFT_LONG" --gitlab-draft >/dev/null 2>&1; then
    pass "length is checked without any of several prefixes"
else
    fail "a second draft prefix counted toward the title length"
fi
if ! bash "$CC" --title "Draft: $LONG_TITLE" --pr 62 --gitlab-draft >/dev/null 2>&1; then
    pass "over-long title still fails behind a draft prefix"
else
    fail "draft prefix hid an over-long title"
fi
MSG_FILE="$(mktemp)"
printf 'Draft: feat: add login\n' >"$MSG_FILE"
if ! bash "$CC" --message-file "$MSG_FILE" >/dev/null 2>&1; then
    pass "commit messages keep the prefix (only --title strips it)"
else
    fail "--message-file stripped a draft prefix"
fi
rm -f "$MSG_FILE"
# Without --gitlab-draft (GitHub, the PR hook) a draft prefix is not
# stripped: on GitHub it would become the squash-merge subject.
if ! bash "$CC" --title "Draft: feat: add login" >/dev/null 2>&1; then
    pass "without --gitlab-draft a Draft: title is rejected"
else
    fail "Draft: title accepted without --gitlab-draft"
fi
GL_CALL="commit-check.sh --title \"\$CI_MERGE_REQUEST_TITLE\" --gitlab-draft"
if grep -qF -- "$GL_CALL" "$REPO_ROOT/.claude-plugin/scaffold/gitlab/ci/gitlab/gitlab-ci-base.yml" \
    && grep -qF -- "$GL_CALL" "$REPO_ROOT/.claude-plugin/scaffold/gitlab/ci/gitlab/gitlab-ci-base.mise.yml" \
    && ! grep -rq -- '--gitlab-draft' "$REPO_ROOT/.claude-plugin/scaffold/github"; then
    pass "only the GitLab templates pass --gitlab-draft"
else
    fail "--gitlab-draft wiring in the CI templates is wrong"
fi

echo ""
echo "=== merges: git's own message passes, nothing else gets the exemption ==="
MR="$(mktemp -d)"
git -C "$MR" init -q -b main
mkdir -p "$MR/.cpf"
cp -R "$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/runtime" "$MR/.cpf/runtime"
git -C "$MR" commit -q --allow-empty -m "chore: base"
git -C "$MR" switch -q -c side
echo side >"$MR/side.txt" && git -C "$MR" add side.txt && git -C "$MR" commit -q -m "feat: side"
git -C "$MR" switch -q main
echo main >"$MR/main.txt" && git -C "$MR" add main.txt && git -C "$MR" commit -q -m "feat: main"
cp "$REPO_ROOT/.claude-plugin/scaffold/common/.cpf/scripts/hooks/commit-msg" "$MR/.git/hooks/commit-msg"
chmod +x "$MR/.git/hooks/commit-msg"
if (cd "$MR" && git merge -q --no-ff --no-edit side) >/dev/null 2>&1; then
    pass "git merge with the default message passes commit-msg"
else
    fail "git merge with the default message is rejected"
fi
if (cd "$MR" && git commit -q --allow-empty -m "Merge my things") >/dev/null 2>&1; then
    fail "a normal commit used the merge exemption"
else
    pass "a normal commit titled 'Merge ...' is still checked"
fi
BASE_SHA="$(git -C "$MR" rev-parse HEAD)"
git -C "$MR" commit -q --no-verify --allow-empty -m "Added stuff" -m "Merge notes: see above"
if (cd "$MR" && bash .cpf/runtime/commit-check.sh --range "$BASE_SHA..HEAD") >/dev/null 2>&1; then
    fail "--range: a body line starting with 'Merge ' switched the rules off"
else
    pass "--range: a body line starting with 'Merge ' does not exempt a commit"
fi
git -C "$MR" commit -q --no-verify --allow-empty -m "Merge robust things"
if (cd "$MR" && bash .cpf/runtime/commit-check.sh --range "HEAD~1..HEAD") >/dev/null 2>&1; then
    fail "--range: any subject starting with 'Merge ' is exempt"
else
    pass "--range: only git's and GitHub's merge subjects are exempt"
fi
git -C "$MR" commit -q --no-verify --allow-empty -m "Merge branch 'main' into feat/x"
if (cd "$MR" && bash .cpf/runtime/commit-check.sh --range "HEAD~1..HEAD") >/dev/null 2>&1; then
    fail "--range: an ordinary commit titled 'Merge branch ...' is exempt, commit-msg rejects it"
else
    pass "--range: an ordinary commit titled 'Merge branch ...' is judged, as in commit-msg"
fi
# Real merges: with git's subject nobody judges them; with another subject
# both the hook and CI do.
git -C "$MR" switch -q -c side2 HEAD~1
git -C "$MR" commit -q --no-verify --allow-empty -m "feat: side two"
git -C "$MR" switch -q -c target HEAD~1
git -C "$MR" commit -q --no-verify --allow-empty -m "feat: target"
MR_BASE="$(git -C "$MR" rev-parse HEAD)"
merge_case() {
    local want="$1" label="$2" hook=0 ci=0
    shift 2
    git -C "$MR" switch -q -C try "$MR_BASE"
    (cd "$MR" && git merge -q --no-ff "$@" side2) >/dev/null 2>&1 || hook=1
    git -C "$MR" merge --abort 2>/dev/null
    git -C "$MR" switch -q -C try "$MR_BASE"
    (cd "$MR" && git merge -q --no-ff --no-verify "$@" side2) >/dev/null 2>&1
    (cd "$MR" && bash .cpf/runtime/commit-check.sh --range "$MR_BASE..HEAD") >/dev/null 2>&1 || ci=1
    if [[ "$hook $ci" == "$want $want" ]]; then pass "$label"; else fail "$label: hook $hook, CI $ci, expected $want"; fi
}
merge_case 0 "a merge with git's subject passes the hook and CI" --no-edit
merge_case 0 "a merge with a conventional subject passes the hook and CI" -m "chore: sync with side"
merge_case 1 "a merge with another subject fails in the hook and in CI" -m "Synced everything"
# git commit --amend on a merge: the verdict of --range.
amend_case() {
    local want="$1" label="$2" hook=0 ci=0
    shift 2
    git -C "$MR" switch -q -C try "$MR_BASE"
    (cd "$MR" && git merge -q --no-ff --no-verify --no-edit side2) >/dev/null 2>&1
    (cd "$MR" && git commit -q --allow-empty --amend "$@") >/dev/null 2>&1 || hook=1
    (cd "$MR" && git commit -q --allow-empty --amend --no-verify "$@") >/dev/null 2>&1
    (cd "$MR" && bash .cpf/runtime/commit-check.sh --range "$MR_BASE..HEAD") >/dev/null 2>&1 || ci=1
    if [[ "$hook $ci" == "$want $want" ]]; then pass "$label"; else fail "$label: hook $hook, CI $ci, expected $want"; fi
}
amend_case 0 "an amended merge passes the hook and CI" --no-edit
amend_case 0 "an amended merge with a body passes the hook and CI" -m "Merge branch 'side2' into try" -m "I have resolved it"
amend_case 1 "a merge amended to another subject fails in the hook and in CI" -m "Synced everything"
# A commit after the merge is no merge, whatever HEAD is.
git -C "$MR" switch -q -C try "$MR_BASE"
(cd "$MR" && git merge -q --no-ff --no-verify --no-edit side2) >/dev/null 2>&1
if (cd "$MR" && git commit -q --allow-empty -m "Merge my things") >/dev/null 2>&1; then
    fail "a commit on top of a merge used its exemption"
else
    pass "a commit 'Merge ...' on top of a merge is still checked"
fi
rm -rf "$MR"

echo ""
echo "$PASSED of $TOTAL tests passed"
if [[ "$FAILED" -eq 0 ]]; then
    exit 0
else
    exit 1
fi
