#!/bin/bash
set -euo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# Smoke tests for all 6 Claude Code hooks.
# Pipes JSON payloads to stdin and asserts exit codes.

HOOKS=".claude/hooks"
PASS=0
FAIL=0
TOTAL=0

check() {
    local name="$1" expected_exit="$2"
    shift 2
    TOTAL=$((TOTAL + 1))
    "$@" >/dev/null 2>&1 && actual_exit=0 || actual_exit=$?
    if [[ "$actual_exit" == "$expected_exit" ]]; then
        echo "PASS: $name"
        PASS=$((PASS + 1))
    else
        echo "FAIL: $name (exit=$actual_exit, expect=$expected_exit)"
        FAIL=$((FAIL + 1))
    fi
}

# --- protect-files.sh ---
echo "=== protect-files.sh ==="
check "allowed file (src/main.ts)"    0 bash -c "echo '{\"tool_input\":{\"file_path\":\"src/main.ts\"}}' | bash $HOOKS/protect-files.sh"
check "blocked .env"                  2 bash -c "echo '{\"tool_input\":{\"file_path\":\".env\"}}' | bash $HOOKS/protect-files.sh"
check "blocked id_rsa"                2 bash -c "echo '{\"tool_input\":{\"file_path\":\"config/id_rsa\"}}' | bash $HOOKS/protect-files.sh"
check "allowed .env.example"          0 bash -c "echo '{\"tool_input\":{\"file_path\":\".env.example\"}}' | bash $HOOKS/protect-files.sh"
check "blocked .env.local"            2 bash -c "echo '{\"tool_input\":{\"file_path\":\".env.local\"}}' | bash $HOOKS/protect-files.sh"
check "fail-open bad JSON"            0 bash -c "echo 'not-json' | bash $HOOKS/protect-files.sh"

echo ""
echo "=== protect-files names and content ==="
# Payloads built with jq. Fake secrets are assembled from parts so the
# literal patterns never appear in this file (the pre-commit secret scan
# and the protect-files content check would block it).
PF_HOOK="$HOOKS/protect-files.sh"
# Content goes through a file: Linux caps one argument at 128 KB, so
# `jq --arg` with the 200 KB cases fails there and sends the hook nothing.
PF_TMP="$(mktemp -d)"
pf_write() {
    printf '%s' "$2" >"$PF_TMP/content"
    jq -cn --arg p "$1" --rawfile c "$PF_TMP/content" '{tool_input:{file_path:$p,content:$c}}'
}
pf_edit() {
    printf '%s' "$2" >"$PF_TMP/content"
    jq -cn --arg p "$1" --rawfile c "$PF_TMP/content" '{tool_input:{file_path:$p,old_string:"x",new_string:$c}}'
}
PF_AWS="AKIA""ABCDEFGHIJKLMNOP"
PF_PEM="-----BEGIN RSA ""PRIVATE KEY-----"
PF_PW="pass""word = \"hunter2hunter2\""
PF_BIG="$(head -c 200000 /dev/zero | tr '\0' 'x' | fold -w 100)"
check "weak name test_reset_password.py" 0 bash "$PF_HOOK" <<<"$(pf_write src/test_reset_password.py 'def test_reset(): assert reset("a") is None')"
check "weak name token_bucket.py"     0 bash "$PF_HOOK" <<<"$(pf_write src/token_bucket.py 'class TokenBucket: pass')"
check "weak name tokenizer.ts"        0 bash "$PF_HOOK" <<<"$(pf_write src/tokenizer.ts 'export const tokenize = (s: string) => s.split(" ");')"
check "weak name secret_santa.md"     0 bash "$PF_HOOK" <<<"$(pf_write docs/secret_santa.md '# Secret Santa rules')"
check "content AWS key in settings.py" 2 bash "$PF_HOOK" <<<"$(pf_write config/settings.py "KEY = '$PF_AWS'")"
check "edit new_string private key"   2 bash "$PF_HOOK" <<<"$(pf_edit src/app.py "$PF_PEM")"
check "content key on line 1 of 200KB" 2 bash "$PF_HOOK" <<<"$(pf_write src/big.txt "$PF_AWS"$'\n'"$PF_BIG")"
check "ordinary 200KB content"        0 bash "$PF_HOOK" <<<"$(pf_write src/big.txt "$PF_BIG")"
check "blocked .env (Write)"          2 bash "$PF_HOOK" <<<"$(pf_write .env 'A=1')"
check "blocked .env.local (Write)"    2 bash "$PF_HOOK" <<<"$(pf_write .env.local 'A=1')"
check "allowed .env.example placeholders" 0 bash "$PF_HOOK" <<<"$(pf_write .env.example 'DB_PASSWORD=changeme')"
check "allowed .env.template"         0 bash "$PF_HOOK" <<<"$(pf_write .env.template 'API_KEY=')"
check ".env.example with real-looking value" 2 bash "$PF_HOOK" <<<"$(pf_write .env.example "$PF_PW")"
check "blocked config/id_rsa"         2 bash "$PF_HOOK" <<<"$(pf_write config/id_rsa 'x')"
check "blocked certs/server.pem"      2 bash "$PF_HOOK" <<<"$(pf_write certs/server.pem 'x')"
check "blocked ~/.ssh/config"         2 bash "$PF_HOOK" <<<"$(pf_write "$HOME/.ssh/config" 'Host x')"
check "blocked relative .aws/config"  2 bash "$PF_HOOK" <<<"$(pf_write .aws/config 'x')"
check "blocked credentials.json"      2 bash "$PF_HOOK" <<<"$(pf_write credentials.json '{}')"
check "fail-open no file_path"        0 bash "$PF_HOOK" <<<'{"tool_input":{}}'
check "fail-closed internal error"    2 env TMPDIR=/nonexistent-cpf-dir bash "$PF_HOOK" <<<"$(pf_write src/a.py 'x = 1')"
# Credential assignments: both quote styles, values containing "s", and
# variable references (not literals) pass.
PF_KW="pass""word"
check "single-quoted credential value" 2 bash "$PF_HOOK" <<<"$(pf_write src/a.py "$PF_KW = 'mysecretpass'")"
check "credential value containing s" 2 bash "$PF_HOOK" <<<"$(pf_write src/a.py "$PF_KW=\"testpassword\"")"
check "credential from \${VAR} allowed" 0 bash "$PF_HOOK" <<<"$(pf_write compose.yml "$PF_KW: \"\${DB_PASSWORD}\"")"
check "credential from \$VAR allowed" 0 bash "$PF_HOOK" <<<"$(pf_write ci.yml "TOKEN=\"\$GITHUB_TOKEN\"")"
check "sensitive dir beats .sample name" 2 bash "$PF_HOOK" <<<"$(pf_write "$HOME/.ssh/config.sample" 'Host x')"
# A grep error (exit 2) must block, not read as "no match".
PF_STUB="$(mktemp -d)"
printf '#!/bin/sh\nexit 2\n' >"$PF_STUB/grep"
chmod +x "$PF_STUB/grep"
check "fail-closed grep error"        2 env PATH="$PF_STUB:$PATH" bash "$PF_HOOK" <<<"$(pf_write src/a.py 'x = 1')"
rm -rf "$PF_STUB" "$PF_TMP"

echo ""
echo "=== validate-bash.sh ==="
check "allowed ls"                    0 bash -c "echo '{\"tool_input\":{\"command\":\"ls -la\"}}' | bash $HOOKS/validate-bash.sh"
check "blocked rm -rf /"              2 bash -c 'echo '"'"'{"tool_input":{"command":"rm -rf /"}}'"'"' | bash '"$HOOKS"'/validate-bash.sh'
# rm guard: root, home, and wildcard targets are blocked; ordinary paths
# are not. Built with jq so quoting cannot hide a case (GNU and BSD grep
# must agree; CI runs GNU).
rm_case() {
    local label="$1" want="$2" cmd="$3"
    check "$label" "$want" bash -c "jq -n --arg c \"\$1\" '{tool_input: {command: \$c}}' | bash '$HOOKS/validate-bash.sh'" _ "$cmd"
}
rm_case "blocked rm root wildcard"      2 'rm -rf /*'
rm_case "blocked rm home"               2 'rm -rf ~'
rm_case "blocked rm home slash"         2 'rm -fr ~/'
rm_case "blocked rm split flags"        2 'rm -r -f /'
# shellcheck disable=SC2016  # literal $HOME is the command under test
rm_case "blocked rm \$HOME"             2 'rm -rf $HOME'
rm_case "blocked rm root then ;"        2 'sudo rm -rf / ; ls'
rm_case "allowed rm /tmp path"          0 'rm -rf /tmp/build'
rm_case "allowed rm relative dir"       0 'rm -rf ./dist'
rm_case "allowed rm path under home"    0 'rm -rf ~/projects/x/node_modules'
rm_case "allowed rm single file"        0 'rm file.txt'
check "blocked git push --force"      2 bash -c 'echo '"'"'{"tool_input":{"command":"git push --force origin main"}}'"'"' | bash '"$HOOKS"'/validate-bash.sh'
check "blocked fork bomb"             2 bash -c 'echo '"'"'{"tool_input":{"command":":(){ :|:& };:"}}'"'"' | bash '"$HOOKS"'/validate-bash.sh'
check "fail-open bad JSON"            0 bash -c "echo 'not-json' | bash $HOOKS/validate-bash.sh"

echo ""
echo "=== validate-bash segments ==="
# git checks apply to each simple command on its own: a flag belongs to
# the git command only if it is in the same segment.
rm_case "push then tail -f"                     0 'git push origin feat && tail -f app.log'
rm_case "push then rm -f file"                  0 'git push origin feat; rm -f /tmp/x'
rm_case "push piped to grep -f"                 0 'git push origin feat 2>&1 | grep -f pats'
rm_case "push in background then -f"            0 'git push origin feat & tail -f log'
rm_case "blocked push -f"                       2 'git push -f origin feat'
rm_case "blocked push --force"                  2 'git push --force'
rm_case "blocked push -uf"                      2 'git push -uf origin x'
rm_case "blocked push -fu"                      2 'git push -fu origin x'
rm_case "blocked push +main"                    2 'git push origin +main'
rm_case "blocked push +HEAD:refs/heads/x"       2 'git push origin +HEAD:refs/heads/x'
rm_case "blocked push quoted +main"             2 'git push origin "+main"'
rm_case "blocked push after git -C"             2 'git -C /tmp/r push -f'
rm_case "blocked push via sudo env"             2 'sudo -u me env A=1 git push --force'
rm_case "blocked push in second segment"        2 'ls && git push -f origin x'
rm_case "blocked push in \$( )"                 2 "echo \$(git push --force)"
rm_case "blocked push in bash -c"               2 'bash -c "git push -f origin x"'
rm_case "allowed push --force-with-lease"       0 'git push --force-with-lease origin feat'
rm_case "allowed push --force-if-includes"      0 'git push --force-with-lease --force-if-includes origin feat'
rm_case "allowed push -u"                       0 'git push -u origin feat'
rm_case "allowed commit message naming push -f" 0 'git commit -m "fix: stop using git push -f; tail -f log"'
rm_case "allowed comment after push"            0 'git push origin feat # not -f'
rm_case "blocked reset --hard own segment"      2 'git status && git reset --hard HEAD'
rm_case "allowed reset then tail"               0 'git reset HEAD~1 && tail -f log'
rm_case "blocked clean -fd"                     2 'git clean -fd'
rm_case "allowed clean -n then rm -f"           0 'git clean -n; rm -f x'
rm_case "blocked checkout ."                    2 'git checkout .'
rm_case "blocked checkout -- ."                 2 'cd x && git checkout -- .'
rm_case "allowed checkout branch"               0 'git checkout main && ls .'
rm_case "blocked restore ."                     2 'git restore .'
rm_case "allowed restore --staged ."            0 'git restore --staged .'
# Quoted text is scanned as a command (bash -c, eval, ssh run it), so a
# quoted git command is blocked even when it is only echoed.
rm_case "blocked quoted reset --hard (echo)"    2 'echo "git reset --hard" > notes.txt'
rm_case "allowed echo of a non-git string"      0 'echo "tail -f log; rm -f x"'
rm_case "existing checks still on full text"    2 'git push origin feat && chmod 777 x'
# A substitution inside a git command does not end that command.
rm_case "blocked push \$( ) then --force"        2 "git push origin \$(git branch --show-current) --force"
rm_case "blocked push backticks then -f"        2 "git push origin \`git branch --show-current\` -f"
rm_case "blocked reset \$( ) then --hard"        2 "git reset \$(git merge-base a b) --hard"
rm_case "allowed push \$( ) branch"              0 "git push origin \$(git branch --show-current) && tail -f log"
# git as a later word at the top level (wrappers not in the list).
rm_case "blocked eval git push -f"              2 'eval git push -f'
rm_case "blocked ssh host git reset --hard"     2 'ssh host git reset --hard'
rm_case "blocked docker exec git clean -fd"     2 'docker exec c git clean -fd'
rm_case "blocked sudo --user git push -f"       2 'sudo --user me git push -f'
# Redirections glued to a flag.
rm_case "blocked reset --hard>/dev/null"        2 'git reset --hard>/dev/null'
rm_case "blocked clean -fd>/dev/null"           2 'git clean -fd>/dev/null'
rm_case "blocked checkout . >/dev/null"         2 'git checkout . >/dev/null 2>&1'
rm_case "allowed push 2>&1 redirect"            0 'git push origin feat 2>&1 >log'
rm_case "blocked push redirect first"           2 '>log git push -f'
# An internal error after the command is read blocks; awk that fails
# stands in for any internal failure.
VB_FAKE="$(mktemp -d)"
printf '#!/bin/sh\nexit 3\n' >"$VB_FAKE/awk"
chmod +x "$VB_FAKE/awk"
check "fail-closed internal error"      2 env PATH="$VB_FAKE:$PATH" bash "$HOOKS/validate-bash.sh" <<<'{"tool_input":{"command":"ls"}}'
VB_ERR="$(env PATH="$VB_FAKE:$PATH" bash "$HOOKS/validate-bash.sh" <<<'{"tool_input":{"command":"ls"}}' 2>&1 >/dev/null || true)"
check "fail-closed message"             0 grep -qE '^cpf: validate-bash internal error; blocking \(line [0-9]+\)$' <<<"$VB_ERR"
rm "$VB_FAKE/awk"
# A grep error (exit 2) must block, not read as "no match".
printf '#!/bin/sh\nexit 2\n' >"$VB_FAKE/grep"
chmod +x "$VB_FAKE/grep"
check "fail-closed grep error"          2 env PATH="$VB_FAKE:$PATH" bash "$HOOKS/validate-bash.sh" <<<'{"tool_input":{"command":"ls"}}'
rm -rf "$VB_FAKE"
check "fail-open empty command"         0 bash "$HOOKS/validate-bash.sh" <<<'{"tool_input":{"command":""}}'

echo ""
echo "=== validate-pr.sh ==="
check "clean PR"                      0 bash -c 'echo '"'"'{"tool_input":{"command":"gh pr create --title \"feat: add auth\" --body \"Adds JWT\""}}'"'"' | bash '"$HOOKS"'/validate-pr.sh'
check "AI-ism blocked"                2 bash -c 'echo '"'"'{"tool_input":{"command":"gh pr create --title \"I have fixed it\" --body \"desc\""}}'"'"' | bash '"$HOOKS"'/validate-pr.sh'
check "non-PR skipped"                0 bash -c 'echo '"'"'{"tool_input":{"command":"npm install"}}'"'"' | bash '"$HOOKS"'/validate-pr.sh'

echo ""
echo "=== validate-pr parsing ==="
# Commands are built here and passed to jq, so no quoting layer can hide
# a case. The emoji is built with printf so no literal one is in the file.
pr_case() {
    local label="$1" want="$2" cmd="$3"
    check "$label" "$want" bash -c "jq -n --arg c \"\$1\" '{tool_input: {command: \$c}}' | bash '$HOOKS/validate-pr.sh'" _ "$cmd"
}
PR_TMP="$(mktemp -d)"
trap 'rm -rf "$PR_TMP"' EXIT
ROCKET="$(printf '\xf0\x9f\x9a\x80')"
GHPR="gh pr create --title 'fix: add check'"
printf 'It is a seamless change.\n' >"$PR_TMP/bad.md"
printf 'Adds a check.\n' >"$PR_TMP/good.md"
pr_case "apostrophe body, banned word after it" 2 "$GHPR --body \"It's done. A seamless change.\""
pr_case "apostrophe body, clean"                0 "$GHPR --body \"It's done.\""
pr_case "single-quoted body, banned word"       2 "$GHPR --body 'A seamless change.'"
pr_case "--title= with emoji"                   2 "gh pr create --title='feat: add $ROCKET' --body 'ok'"
pr_case "-t with emoji"                         2 "gh pr create -t 'feat: add $ROCKET' -b 'ok'"
pr_case "-b banned word"                        2 "gh pr create -t 'fix: add check' -b 'A seamless change.'"
pr_case "--body= banned word"                   2 "$GHPR --body='A seamless change.'"
pr_case "clean -t and --body="                  0 "gh pr create -t 'fix: add check' --body='Adds a check.'"
pr_case "--body-file banned"                    2 "$GHPR --body-file '$PR_TMP/bad.md'"
pr_case "--body-file= banned"                   2 "$GHPR --body-file='$PR_TMP/bad.md'"
pr_case "-F banned"                             2 "$GHPR -F '$PR_TMP/bad.md'"
pr_case "--body-file clean"                     0 "$GHPR --body-file '$PR_TMP/good.md'"
pr_case "--body-file unreadable allowed"        0 "$GHPR --body-file '$PR_TMP/missing.md'"
pr_case "--body-file - (stdin) allowed"         0 "$GHPR --body-file -"
pr_case "heredoc body banned"                   2 "$GHPR --body \"\$(cat <<'EOF'
It's a seamless change.
EOF
)\""
pr_case "heredoc body clean"                    0 "$GHPR --body \"\$(cat <<'EOF'
It's a \"quoted\" change.
EOF
)\""
pr_case "stdin heredoc banned"                  2 "$GHPR --body-file - <<'EOF'
It's a seamless change.
EOF"
pr_case "unbalanced quotes, banned (fallback)"  2 "$GHPR --body \"A seamless change"
pr_case "chained commands, banned"              2 "git push -u origin HEAD && $GHPR --body 'A seamless change.'"
pr_case "newline-separated, clean"              0 "git push
$GHPR --body 'Adds a check.'"
pr_case "nested bash -c, banned"                2 "bash -c \"$GHPR --body 'A seamless change.'\""
pr_case "non-PR command"                        0 "echo 'A seamless change.'"
check "internal error blocks"                   2 bash -c "jq -n --arg c \"\$1\" '{tool_input: {command: \$c}}' | TMPDIR=/nonexistent/cpf bash '$HOOKS/validate-pr.sh'" _ "$GHPR --body 'ok'"
check "fail-open bad JSON"                      0 bash -c "echo 'not-json' | bash $HOOKS/validate-pr.sh"

echo ""
echo "=== post-edit.sh ==="
check "valid path exit 0"             0 bash -c "echo '{\"tool_input\":{\"file_path\":\"test.xyz\"}}' | bash $HOOKS/post-edit.sh"
check "empty path exit 0"             0 bash -c "echo '{\"tool_input\":{\"file_path\":\"\"}}' | bash $HOOKS/post-edit.sh"

echo ""
echo "=== format-changed.sh ==="
check "stop_hook_active true"         0 bash -c "echo '{\"stop_hook_active\": true}' | bash $HOOKS/format-changed.sh"

echo ""
echo "=== verify-quality.sh ==="
check "stop_hook_active true"         0 bash -c "echo '{\"stop_hook_active\": true}' | bash $HOOKS/verify-quality.sh"

# --- Summary ---
echo ""
echo "$PASS of $TOTAL tests passed."

if [[ "$FAIL" -gt 0 ]]; then
    exit 1
fi

exit 0
