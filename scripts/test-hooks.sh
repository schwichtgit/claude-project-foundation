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
check "input cut off in the path"     2 bash -c "printf '%s' '{\"tool_input\":{\"file_path\":\"/x/.en' | bash $HOOKS/protect-files.sh"
check "input cut off before the path" 2 bash -c "printf '%s' '{\"tool_input\":{\"fi' | bash $HOOKS/protect-files.sh"
check "input cannot be read"          2 bash -c "bash $HOOKS/protect-files.sh <&-"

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
check "credential value containing s" 2 bash "$PF_HOOK" <<<"$(pf_write src/a.py "$PF_KW=\"sunshine2026\"")"
check "credential from \${VAR} allowed" 0 bash "$PF_HOOK" <<<"$(pf_write compose.yml "$PF_KW: \"\${DB_PASSWORD}\"")"
check "credential from \$VAR allowed" 0 bash "$PF_HOOK" <<<"$(pf_write ci.yml "TOKEN=\"\$GITHUB_TOKEN\"")"
check "sensitive dir beats .sample name" 2 bash "$PF_HOOK" <<<"$(pf_write "$HOME/.ssh/config.sample" 'Host x')"
# A grep error (exit 2) must block, not read as "no match".
PF_STUB="$(mktemp -d)"
printf '#!/bin/sh\nexit 2\n' >"$PF_STUB/grep"
chmod +x "$PF_STUB/grep"
check "fail-closed grep error"        2 env PATH="$PF_STUB:$PATH" bash "$PF_HOOK" <<<"$(pf_write src/a.py 'x = 1')"
rm -rf "$PF_STUB"

echo ""
echo "=== secret rules (lib/cpf-secrets.sh, shared with pre-commit) ==="
SECRETS=".claude-plugin/scaffold/common/.cpf/runtime/lib/cpf-secrets.sh"
r() {
    local i out=""
    for ((i = 0; i < $2; i++)); do out="$out$1"; done
    printf '%s' "$out"
}
# sec_c <kind or none> <label> <content as a printf format>
sec_c() {
    local want="$1" label="$2" got rc=0
    TOTAL=$((TOTAL + 1))
    # shellcheck disable=SC2059  # the content is a format: \\x and \\000
    got="$(
        # shellcheck source=../.claude-plugin/scaffold/common/.cpf/runtime/lib/cpf-secrets.sh
        # shellcheck disable=SC1091
        source "$SECRETS"
        printf -- "$3" | cpf_secret_scan
    )" || rc=$?
    if [[ "$want" == none && "$rc" -eq 1 && -z "$got" ]] || [[ "$rc" -eq 0 && "$got" == "$want" ]]; then
        echo "PASS: scan: $label"
        PASS=$((PASS + 1))
    else
        echo "FAIL: scan: $label (rc=$rc, got '$got', expected '$want')"
        FAIL=$((FAIL + 1))
    fi
}
P="pass""word"
T="to""ken"
C="Possible credential assignment"
A40="$(r aB3_x 8)"
A36="$(r aB3x 9)"
U16=ABCDEFGHIJKLMNOP
sec_c "AWS key pattern" akia "k=AKI""A$U16"
sec_c "AWS key pattern" asia "k=ASI""A$U16"
sec_c "AWS key pattern" latin1 "gr\xfcn k=AKI""A$U16"
sec_c "AWS key pattern" utf16 "$(printf '%s' "AKI""A$U16" | sed 's/./&\\000/g')"
sec_c "OpenAI key pattern" old "x sk""-$(r a1B2 12)"
sec_c "OpenAI key pattern" proj "K=sk""-proj-$A40"
sec_c "OpenAI key pattern" svc "K=sk""-svcacct-$A40"
sec_c "OpenAI key pattern" admin "K=sk""-admin-$A40"
sec_c "OpenAI key pattern" esc '"a\\nsk'"-proj-$A40\""
sec_c none disk-sha "disk-$(r a1b2 16)"
sec_c none task "task-admin-$(r 'a-long-name-' 5)"
sec_c none ph "sk""-proj-$(r x 48)"
sec_c "Anthropic key pattern" ant "sk""-ant-api03-$A40"
sec_c "Anthropic key pattern" oat "sk""-ant-oat01-$A40"
for p in ghp gho ghu ghs ghr; do
    sec_c "GitHub token pattern" $p "${p}_$A36"
done
sec_c "GitHub token pattern" ghsjwt "gh""s_12345_eyJ$A40"
sec_c "GitHub token pattern" pat "github""_pat_$(r aB3x 20)"
for p in glpat gloas gldt glrt glrtr glcbt gljsrt glptt glft glimt glagent glwt glsoat glffct glhcat; do
    sec_c "GitLab token pattern" $p "$p-$(r aB3_x 4)"
done
sec_c "Slack token pattern" xoxb "xox""b-1234567890-abc"
sec_c "Slack token pattern" xoxp "xox""p-111-222-333-$(r a1 16)"
sec_c "Slack token pattern" xoxe "xox""e-1-$(r A1 16)"
sec_c "Slack token pattern" xoxexoxp "xox""e.xox""p-1-$(r A1 16)"
sec_c "Slack token pattern" xapp "xa""pp-1-A012-345-$(r a1 16)"
sec_c "private key" pem "-----BEGIN RSA PRIV""ATE KEY-----"
sec_c "private key" pem2 "-----BEGIN PRIV""ATE KEY-----"
sec_c "private key" pgp "-----BEGIN PGP PRIV""ATE KEY BLOCK-----"
sec_c none pub "-----BEGIN PUBLIC KEY-----"
sec_c "$C" json "{\"$P\": \"hunter2hunter2\"}"
sec_c "$C" escjson "{\\\\\"$P\\\\\": \\\\\"hunter2hunter2\\\\\"}"
sec_c "$C" py "$P = 'mysecretpass'"
sec_c "$C" go "$P := \"sunshine2026\""
sec_c "$C" php "'$P' => 'hunter2hunter2'"
sec_c "$C" caps "DB_PASS""WORD='hunter2hunter2'"
sec_c "$C" utf8val "$P='h\xc3\xa4nter2hunter2'"
S="sec""ret"
SU="SEC""RET"
K="api_""key"
sec_c "$C" secret-key "${SU}_KEY = \"django-insecure-a8f3kd02\""
sec_c "$C" apiKey "api""Key: \"a8f3kd02mm\""
sec_c "$C" aws-secret "aws_${S}_access_key = \"wJalr""XUtnFEMI/K7MDENG/bPxRfiCYzz1\""
sec_c "$C" ts-type "$P: string = \"hunter2hunter2\""
sec_c "$C" py-type "$P: str = 'hunter2hunter2'"
sec_c "$C" go-type "var $P string = \"hunter2hunter2\""
sec_c "$C" short-name "pass""wd = 'hunter2hunter2'"
sec_c "$C" weak "$P = \"${P}1\""
sec_c "$C" symbols "$P = \"P@ssw0rd!\""
sec_c "$C" words-and-digit "$P = 'correct-horse7battery'"
sec_c "$C" random "$T = 'aBcDeFgHiJkL'"
sec_c "$C" uuid "{\"client_$S\":\"a1b2c3d4-e5f6\"}"
# The name in front of a random value does not make it a word.
sec_c "$C" name-prefix "$K = \"key-3ax6xnjp29jd6fds4gc373sgvjxteol0\""
sec_c "$C" name-live "$K = \"key_live_9f8d7f6g5h4j3k2l1m\""
sec_c "$C" name-token "$T = \"$T-9f8d7f6g5h4j3k2l\""
sec_c "$C" name-inside "$S = \"app-$S-9f8d7f6g5h4j3k2l\""
sec_c "$C" name-digit "$P = \"Passw0rd-2024\""
sec_c "$C" name-year "$P=\"myPassw_9981\""
sec_c "$C" name-letters "$K = \"key-aBcDeFgHiJkLmNoP\""
sec_c "GitHub token pattern" assigned "$T = \"ghp_$A36\""
# Ordinary code: words, labels, message keys, URLs, paths, templates.
sec_c none type-union "type $T = 'identifier' | 'number'"
sec_c none scope "{ $T: \"keyword.operator\", regex: /x/ }"
sec_c none required "{\"$P\": \"required\"}"
sec_c none rules "'$P' => 'required|min:8'"
sec_c none own-name "$P: \"$P\""
sec_c none k8s-name "$S: \"my-app-$S\""
sec_c none header "const $T = \"X-CSRF-Token\""
sec_c none message-key "\"auth.$P\": \"auth.$P.label\""
sec_c none url "\"$T\":\"https://x.example/$T\""
sec_c none placeholder "$K = \"your-api-key-123\""
sec_c none camel "$T: 'StringLiteral'"
sec_c none env-name "$SU = 'CLIENT_$SU'"
sec_c none numbered "$T = 'oauth2AccessToken'"
sec_c none path "$P: \"/run/${S}s/db_pw\""
sec_c none template "$P = \"a#{x}bcdefgh\""
sec_c none ui "const $P = \"Password is required\""
sec_c none i18n "{\"$P\": \"Passwort\"}"
sec_c none i18n2 "{\"$P\": \"Contrase\xc3\xb1a\"}"
sec_c none ru "{\"$P\": \"\xd0\x9f\xd0\xb0\xd1\x80\xd0\xbe\xd0\xbb\xd1\x8c\"}"
sec_c none var "$P: \"\${DB}aaaaaaaa\""
sec_c none tmpl "$T: '{{ x.y.zzzzzz }}'"
sec_c none name-version "$T = \"csrf-$T-v2\""
sec_c none name-short "$K = \"api-key-oauth2\""
sec_c none name-camel "${SU}_KEY = 'AWSSecretKey'"
sec_c none name-acronym "$P = 'ADPassword'"
sec_c none name-type "'$T': 'V1ServiceAccountTokenProjection'"
# A longer name is another name; a type needs a colon or a blank before it.
sec_c none tokenizer "${T}izer = \"cl100k_base\""
sec_c none tokenizer2 "${T}izer = \"bert-base-v2\""
sec_c none secret-name "${S}Name=\"db-creds-v2\""
sec_c none token-id "<x ${T}Id=\"a1b2c3d4\"/>"
sec_c none token-address "${T}Address = \"0xA0b86991c6218b36\""
sec_c none secret-arn "${S}Arn = \"arn:aws:secretsmanager:eu-1:123456789012:x\""
sec_c none plain "nothing"
sec_c none empty ""
sec_c "$C" second "{\"$P\": \"Passwort\", \"$T\": \"hunter2hunter2\"}"
check "write: JSON credential"         2 bash "$PF_HOOK" <<<"$(pf_write conf.json "{\"$P\": \"hunter2hunter2\"}")"
check "write: a token type in a parser" 0 bash "$PF_HOOK" <<<"$(pf_write lexer.ts "type $T = 'identifier' | 'number'")"
check "write: a form's error text"     0 bash "$PF_HOOK" <<<"$(pf_write form.json "{\"$P\": \"required\"}")"
check "write: UI text"                 0 bash "$PF_HOOK" <<<"$(pf_write ui.ts "const $P = \"Password is required\"")"
check "write: .env.production.example" 0 bash "$PF_HOOK" <<<"$(pf_write .env.production.example 'A=')"
check "write: gcloud-prod.json"        2 bash "$PF_HOOK" <<<"$(pf_write gcloud-prod.json '{}')"
# shellcheck disable=SC2016  # expanded by the inner shell
check "write: stderr closed still blocks" 2 bash -c 'bash "$1" 2>&- <<<"$2"' _ "$PF_HOOK" "$(pf_write .env 'A=1')"
check "write: lock file"               2 bash "$PF_HOOK" <<<"$(pf_write web/yarn.lock 'x')"
# Case does not hide a name, and no tool that fails does either.
check "write: .ENV"                    2 bash "$PF_HOOK" <<<"$(pf_write .ENV 'A=1')"
check "write: Server.PEM"              2 bash "$PF_HOOK" <<<"$(pf_write Server.PEM 'x')"
PF_STUB="$PF_TMP/stub"
mkdir -p "$PF_STUB"
for tool in basename tr dirname grep awk sed cat; do
    printf '#!/bin/sh\nexit 1\n' >"$PF_STUB/$tool"
    chmod +x "$PF_STUB/$tool"
    check "write: .env while $tool fails" 2 env PATH="$PF_STUB:$PATH" bash "$PF_HOOK" <<<"$(pf_write .env 'A=1')"
    rm "$PF_STUB/$tool"
done
# A project whose runtime is older than the shared rules: the plugin's copy.
OLD_PROJECT="$PF_TMP/old"
mkdir -p "$OLD_PROJECT/.cpf/runtime"
printf '#!/bin/bash\n' >"$OLD_PROJECT/.cpf/runtime/verify.sh"
check "write: runtime without the rules" 2 env CLAUDE_PROJECT_DIR="$OLD_PROJECT" bash "$PF_HOOK" <<<"$(pf_write "$OLD_PROJECT/a.txt" "$PF_PEM")"

# 200 KB of labels, and 200 KB in one line: under a second when idle.
START="$SECONDS"
yes "'$P' => 'required|min:8', \"$P\": \"Your $P\"," | head -n 4000 >"$PF_TMP/labels" || true
check "write: 200 KB of labels"        0 bash "$PF_HOOK" <<<"$(pf_write labels.php "$(cat "$PF_TMP/labels")")"
check "write: 200 KB of labels in one line" 0 bash "$PF_HOOK" <<<"$(pf_write labels.php "$(tr '\n' ' ' <"$PF_TMP/labels")")"
check "write: labels scanned in time"  0 test $((SECONDS - START)) -le 30

echo ""
echo "=== jq and python3 that exist but do not run ==="
# /usr/bin and the like stay on PATH for the other tools, so the working
# copies are hidden behind links to everything but jq and python3.
NOTOOLS="$PF_TMP/notools"
BROKEN="$PF_TMP/broken"
mkdir -p "$NOTOOLS" "$BROKEN"
for tool in bash sh git cat sed tr grep awk head tail wc od basename dirname mktemp rm cp env sort; do
    ln -s "$(command -v "$tool")" "$NOTOOLS/$tool"
done
for tool in jq python3; do
    printf '#!/bin/sh\necho "mise ERROR No version is set for shim" >&2\nexit 1\n' >"$BROKEN/$tool"
    chmod +x "$BROKEN/$tool"
done
ln -s "$(command -v python3)" "$PF_TMP/python3"
mkdir -p "$PF_TMP/py"
printf '#!/bin/sh\nexec "%s" "$@"\n' "$(python3 -c 'import sys; print(sys.executable)')" >"$PF_TMP/py/python3"
chmod +x "$PF_TMP/py/python3"
check "protect-files: jq shim fails, next copy used" 2 env PATH="$BROKEN:$PATH" bash "$PF_HOOK" <<<"$(pf_write .env 'A=1')"
check "protect-files: python3 instead of jq, name"  2 env PATH="$PF_TMP/py:$NOTOOLS" bash "$PF_HOOK" <<<"$(pf_write .env 'A=1')"
check "protect-files: python3 instead of jq, content" 2 env PATH="$PF_TMP/py:$NOTOOLS" bash "$PF_HOOK" <<<"$(pf_edit a.txt "$PF_PEM")"
check "protect-files: python3 instead of jq, clean" 0 env PATH="$PF_TMP/py:$NOTOOLS" bash "$PF_HOOK" <<<"$(pf_write a.txt 'hello')"
check "protect-files: neither runs, name"           2 env PATH="$BROKEN:$NOTOOLS" bash "$PF_HOOK" <<<"$(pf_write x/.env 'A=1')"
check "protect-files: neither runs, content"        2 env PATH="$BROKEN:$NOTOOLS" bash "$PF_HOOK" <<<"$(pf_write a.json "{\"$P\": \"hunter2hunter2\"}")"
check "protect-files: neither runs, clean"          0 env PATH="$BROKEN:$NOTOOLS" bash "$PF_HOOK" <<<"$(pf_write a.txt 'hello')"
NOTE_OUT="$(env PATH="$BROKEN:$NOTOOLS" bash "$PF_HOOK" <<<"$(pf_write a.txt 'hello')" 2>/dev/null)"
check "protect-files: neither runs, the user is told" 0 jq -e '.systemMessage | contains("no working jq")' <<<"$NOTE_OUT"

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
trap 'rm -rf "$PR_TMP" "$PF_TMP"' EXIT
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
# Multi-line commands, as written: scripts/fixtures-pr-commands.txt.
pr_file_case() {
    [[ -n "$CASE_LABEL" ]] || return 0
    printf '%s' "${CASE_CMD%$'\n'}" >"$PR_TMP/cmd"
    jq -n --rawfile c "$PR_TMP/cmd" '{tool_input: {command: $c}}' >"$PR_TMP/cmd.json"
    check "$CASE_LABEL" "$CASE_WANT" bash "$HOOKS/validate-pr.sh" <"$PR_TMP/cmd.json"
}
CASE_LABEL="" CASE_WANT="" CASE_CMD=""
while IFS= read -r line; do
    if [[ "$line" == "=== "* ]]; then
        pr_file_case
        CASE_LABEL="${line#=== ? }"
        CASE_WANT="${line:4:1}"
        CASE_CMD=""
        continue
    fi
    line="${line//@TMP@/$PR_TMP}"
    [[ "$line" == *'\CR' ]] && line="${line%CR}"$'\r'
    CASE_CMD="$CASE_CMD$line"$'\n'
done <"scripts/fixtures-pr-commands.txt"
pr_file_case
printf 'gh pr create --title "%s" \\\n  --body x' "I have fixed it" >"$PR_TMP/cmd"
jq -n --rawfile c "$PR_TMP/cmd" '{tool_input: {command: $c}}' >"$PR_TMP/bad.json"
printf 'gh pr create --title "fix: it" \\\n  --body x' >"$PR_TMP/cmd"
jq -n --rawfile c "$PR_TMP/cmd" '{tool_input: {command: $c}}' >"$PR_TMP/good.json"
for tools in "$BROKEN:$PATH" "$PF_TMP/py:$NOTOOLS" "$BROKEN:$NOTOOLS"; do
    check "broken tools, bad PR"          2 env PATH="$tools" bash "$HOOKS/validate-pr.sh" <"$PR_TMP/bad.json"
    check "broken tools, good PR"         0 env PATH="$tools" bash "$HOOKS/validate-pr.sh" <"$PR_TMP/good.json"
done
# No process left to start: bash gives up without its ERR trap. Root has no
# such limit.
if ! (ulimit -u 1 && /bin/echo x) >/dev/null 2>&1; then
    check "no more processes: validate-bash blocks" 2 bash -c 'ulimit -u 1; . "$1"' _ "$HOOKS/validate-bash.sh" <"$PR_TMP/bad.json"
    check "no more processes: protect-files blocks" 2 bash -c 'ulimit -u 1; . "$1"' _ "$PF_HOOK" <"$PR_TMP/bad.json"
    check "no more processes: validate-pr blocks" 2 bash -c 'ulimit -u 1; . "$1"' _ "$HOOKS/validate-pr.sh" <"$PR_TMP/bad.json"
fi
# A jq that succeeds and prints nothing.
SILENT="$PR_TMP/silent"
mkdir -p "$SILENT"
printf '#!/bin/sh\nexit 0\n' >"$SILENT/jq"
chmod +x "$SILENT/jq"
check "silent jq, bad PR"               2 env PATH="$SILENT:$PATH" bash "$HOOKS/validate-pr.sh" <"$PR_TMP/bad.json"
check "silent jq, no python3, bad PR"   2 env PATH="$SILENT:$BROKEN:$NOTOOLS" bash "$HOOKS/validate-pr.sh" <"$PR_TMP/bad.json"
check "silent jq, a forbidden name"     2 env PATH="$SILENT:$PATH" bash "$PF_HOOK" <<<"$(pf_write .env 'A=1')"
check "silent jq, a key in the content" 2 env PATH="$SILENT:$PATH" bash "$PF_HOOK" <<<"$(pf_write a.txt "$PF_PEM")"
# GitHub's limit for a PR body is 65536 characters.
START="$SECONDS"
printf "gh pr create --title 'feat: x' --body '%s'" "$(yes "漢字と仮名の文章です。" | head -n 5400 || true)" >"$PR_TMP/cmd"
jq -n --rawfile c "$PR_TMP/cmd" '{tool_input: {command: $c}}' >"$PR_TMP/cmd.json"
STOCK_BASH="$(command -v bash)"
STOCK_PATH="$PATH"
if [[ "$(uname -s)" == Darwin ]]; then
    STOCK_BASH=/bin/bash
    STOCK_PATH="/usr/bin:/bin:/usr/sbin:/sbin"
fi
check "a 65000 character PR body in Japanese" 0 env -u LC_ALL LANG=en_US.UTF-8 PATH="$STOCK_PATH" "$STOCK_BASH" "$HOOKS/validate-pr.sh" <"$PR_TMP/cmd.json"
check "and in time"                     0 test $((SECONDS - START)) -le 30
# jq works, python3 does not: the whole command is checked, and said so.
ln -s "$(command -v jq)" "$NOTOOLS/jq"
check "no python3, bad PR"               2 env PATH="$BROKEN/none:$NOTOOLS" bash "$HOOKS/validate-pr.sh" <"$PR_TMP/bad.json"
NOTE_OUT="$(env PATH="$NOTOOLS" bash "$HOOKS/validate-pr.sh" <"$PR_TMP/good.json" 2>/dev/null)"
check "no python3, the user is told"     0 jq -e '.systemMessage | contains("no working python3")' <<<"$NOTE_OUT"
check "internal error blocks"                   2 bash -c "jq -n --arg c \"\$1\" '{tool_input: {command: \$c}}' | TMPDIR=/nonexistent/cpf bash '$HOOKS/validate-pr.sh'" _ "$GHPR --body 'ok'"
check "fail-open bad JSON"                      0 bash -c "echo 'not-json' | bash $HOOKS/validate-pr.sh"
check "input cut off in a PR command"           2 bash -c "printf '%s' '{\"tool_input\":{\"command\":\"$GHPR --title x' | bash $HOOKS/validate-pr.sh"
check "input cannot be read"                    2 bash -c "bash $HOOKS/validate-pr.sh <&-"

# A tool that fails is no "not a PR command".
PR_STUB="$PR_TMP/stub"
mkdir -p "$PR_STUB"
for tool in grep sed tr cat; do
    printf '#!/bin/sh\nexit 1\n' >"$PR_STUB/$tool"
    chmod +x "$PR_STUB/$tool"
    check "a bad PR while $tool fails" 2 env PATH="$PR_STUB:$PATH" bash "$HOOKS/validate-pr.sh" \
        <<<'{"tool_input":{"command":"gh pr create --title \"Bad\" --body x"}}'
    rm "$PR_STUB/$tool"
done

echo ""
echo "=== post-edit.sh ==="
check "valid path exit 0"             0 bash -c "echo '{\"tool_input\":{\"file_path\":\"test.xyz\"}}' | bash $HOOKS/post-edit.sh"
check "empty path exit 0"             0 bash -c "echo '{\"tool_input\":{\"file_path\":\"\"}}' | bash $HOOKS/post-edit.sh"

echo ""
echo "=== format-changed.sh ==="
check "stop_hook_active true"         0 bash -c "echo '{\"stop_hook_active\": true}' | bash $HOOKS/format-changed.sh"

echo ""
echo "=== formatters: file names, relative paths, subprojects ==="
FMT="$(cd -P "$PR_TMP" && pwd -P)/fmt"
mkdir -p "$FMT/bin" "$FMT/repo/svc/.cpf" "$FMT/repo/.cpf" "$FMT/plain"
cat >"$FMT/bin/gofmt" <<'EOF'
#!/bin/bash
printf '%s\n' "${@: -1}" >>"$FMT_LOG"
EOF
chmod +x "$FMT/bin/gofmt"
export FMT_LOG="$FMT/log"
printf '{"hooks":{}}\n' >"$FMT/repo/.cpf/policy.json"
printf '{"shellcheck":{"exclude":[]},"hooks":{}}\n' >"$FMT/repo/svc/.cpf/policy.json"
FMT_NAMES=("a.go" "my file.go" "naïve.go" "R&D.go" "[id].go" "-dash.go" "svc/z.go")
for f in "${FMT_NAMES[@]}"; do echo x >"$FMT/repo/$f"; done
git -C "$FMT/repo" init -q -b feat
git -C "$FMT/repo" add -A
git -C "$FMT/repo" commit -q -m "chore: init"
for f in "${FMT_NAMES[@]}"; do echo y >>"$FMT/repo/$f"; done
# formatted <dir> <CLAUDE_PROJECT_DIR>: the Stop hook, run in <dir>
HOOKS_ABS="$(cd -P "$HOOKS" && pwd -P)"
formatted() {
    : >"$FMT_LOG"
    (cd "$1" && echo '{}' | CLAUDE_PROJECT_DIR="$2" PATH="$FMT/bin:$PATH" bash "$HOOKS_ABS/format-changed.sh") >/dev/null 2>&1
}
formatted "$FMT/repo" "$FMT/repo"
for f in "${FMT_NAMES[@]}"; do
    check "Stop formats $f"               0 grep -qxF -- "$FMT/repo/$f" "$FMT_LOG"
done
formatted "$FMT/repo/svc" "$FMT/repo/svc"
check "Stop in a subproject formats its files only" 0 test "$(cat "$FMT_LOG")" = "$FMT/repo/svc/z.go"
# What is staged stays; a file staged as a whole is named.
STG="$FMT/stg"
mkdir -p "$STG/.cpf"
printf '{"hooks":{}}\n' >"$STG/.cpf/policy.json"
cat >"$FMT/bin/gofmt" <<'EOF'
#!/bin/bash
printf 'formatted\n' >>"${@: -1}"
EOF
git -C "$STG" init -q -b feat
for f in whole.go "my part.go" "my whole.go" never.go clean.go; do echo a >"$STG/$f"; done
git -C "$STG" add -A
git -C "$STG" commit -q -m "chore: init"
for f in whole.go "my part.go" "my whole.go" never.go; do echo b >>"$STG/$f"; done
git -C "$STG" add whole.go "my part.go" "my whole.go"
echo c >>"$STG/my part.go"
INDEX="$(git -C "$STG" ls-files -s)"
stg_note() { (cd "$STG" && echo '{}' | CLAUDE_PROJECT_DIR="$STG" PATH="$FMT/bin:$PATH" bash "$HOOKS_ABS/format-changed.sh" 2>/dev/null); }
NOTE="$(stg_note)"
check "format-changed leaves the index alone" 0 test "$(git -C "$STG" ls-files -s)" = "$INDEX"
check "and names the files staged before they were formatted" 0 test \
    "$(jq -r '.systemMessage | sub(".*unformatted one: "; "")' <<<"$NOTE" 2>/dev/null)" \
    = "my whole.go, whole.go. To stage the formatted version: git add -- 'my whole.go' whole.go"
check "not again at the next stop" 0 test -z "$(stg_note)"
# shellcheck disable=SC2016  # the text of a script
printf '#!/bin/bash\nprintf "%%s\\n" "${@: -1}" >>"$FMT_LOG"\n' >"$FMT/bin/gofmt"
git -C "$STG" add -A
check "nothing when the formatter changes nothing" 0 test -z "$(stg_note)"
# A relative path with no package.json above it: the walk must end.
echo x >"$FMT/plain/q.md"
# shellcheck disable=SC2329  # called through check
relative_edit() {
    (
        cd "$FMT/plain" || exit 9
        echo '{"tool_input":{"file_path":"q.md"}}' >in.json
        bash "$HOOKS_ABS/post-edit.sh" <in.json >/dev/null 2>&1 &
        pid=$!
        for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
            kill -0 "$pid" 2>/dev/null || exit 0
            sleep 0.5
        done
        kill -9 "$pid"
        exit 1
    )
}
check "post-edit on a relative path ends" 0 relative_edit
# Prettier formats a YAML file, but not a package manager's lockfile.
LOCKS="$FMT/locks"
mkdir -p "$LOCKS/.cpf" "$LOCKS/sub" "$LOCKS/node_modules/.bin"
printf '{"hooks":{"prettier":{"include":["**/*.yaml","**/*.json"]}}}\n' >"$LOCKS/.cpf/policy.json"
printf '{"devDependencies":{"prettier":"3"}}\n' >"$LOCKS/package.json"
cp "$FMT/bin/gofmt" "$LOCKS/node_modules/.bin/prettier"
printf 'node_modules\n' >"$LOCKS/.gitignore"
LOCK_NAMES=("pnpm-lock.yaml" "sub/pnpm-lock.yaml" "package-lock.json" "npm-shrinkwrap.json")
for f in "${LOCK_NAMES[@]}" app.yaml; do echo 'a: 1' >"$LOCKS/$f"; done
git -C "$LOCKS" init -q -b feat
git -C "$LOCKS" add -A
git -C "$LOCKS" commit -q -m "chore: init"
for f in "${LOCK_NAMES[@]}" app.yaml; do echo 'b: 2' >>"$LOCKS/$f"; done
formatted "$LOCKS" "$LOCKS"
check "Stop formats app.yaml and no lockfile" 0 test "$(cat "$FMT_LOG")" = "$LOCKS/app.yaml"
: >"$FMT_LOG"
for f in "${LOCK_NAMES[@]}" app.yaml; do
    (cd "$LOCKS" && printf '{"tool_input":{"file_path":"%s"}}' "$LOCKS/$f" \
        | CLAUDE_PROJECT_DIR="$LOCKS" bash "$HOOKS_ABS/post-edit.sh") >/dev/null 2>&1
done
check "post-edit formats app.yaml and no lockfile" 0 test "$(cat "$FMT_LOG")" = "$LOCKS/app.yaml"
# A config above the repository does not count, as in the checks.
# shellcheck disable=SC2016  # expanded by the stub
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >>"$FMT_LOG"\n' >"$LOCKS/node_modules/.bin/prettier"
printf '{"tabWidth":8}\n' >"$FMT/.prettierrc"
args_for_app() {
    : >"$FMT_LOG"
    (cd "$LOCKS" && printf '{"tool_input":{"file_path":"%s"}}' "$LOCKS/app.yaml" \
        | CLAUDE_PROJECT_DIR="$LOCKS" bash "$HOOKS_ABS/post-edit.sh") >/dev/null 2>&1
    cat "$FMT_LOG"
}
check "config above the repository: defaults" 0 test "$(args_for_app)" = "--config /dev/null --write $LOCKS/app.yaml"
printf '{"tabWidth":4}\n' >"$LOCKS/.prettierrc"
check "config of the repository: used" 0 test "$(args_for_app)" = "--write $LOCKS/app.yaml"
rm "$FMT/.prettierrc"
# The nearest installed prettier: a workspace package has none of its own.
mkdir -p "$LOCKS/web/src"
echo '{"name":"web"}' >"$LOCKS/web/package.json"
echo '{"a":1}' >"$LOCKS/web/src/a.json"
args_for() { # <file> [<PATH prefix>]
    : >"$FMT_LOG"
    (cd "$LOCKS" && printf '{"tool_input":{"file_path":"%s"}}' "$LOCKS/$1" \
        | PATH="${2:+$2:}$PATH" CLAUDE_PROJECT_DIR="$LOCKS" bash "$HOOKS_ABS/post-edit.sh") >/dev/null 2>&1
    cat "$FMT_LOG"
}
check "workspace package: the root's prettier" 0 test "$(args_for web/src/a.json)" = "--write $LOCKS/web/src/a.json"
# cpf's own files stay as shipped, also those of a project below this one.
for f in .cpf/upstream-cache/a.json .cpf/scripts/b.json app/.cpf/runtime/c.json; do
    mkdir -p "$LOCKS/${f%/*}"
    echo '{"a":1}' >"$LOCKS/$f"
    check "not formatted: $f" 0 test -z "$(args_for "$f")"
done
check "the project's .cpf/policy.json is formatted" 0 test "$(args_for .cpf/policy.json)" = "--write $LOCKS/.cpf/policy.json"
# A jq that does not run first on PATH: the policy and package.json still count.
mkdir "$FMT/badjq"
printf '#!/bin/sh\nexit 126\n' >"$FMT/badjq/jq"
chmod +x "$FMT/badjq/jq"
echo x >"$LOCKS/a.ts"
rm "$LOCKS/.prettierrc"
printf '{"tabWidth":8}\n' >"$FMT/.prettierrc"
printf '{"devDependencies":{"prettier":"3"},"prettier":{"tabWidth":5}}\n' >"$LOCKS/package.json"
check "broken jq: package.json's prettier config counts" 0 test "$(args_for app.yaml "$FMT/badjq")" = "--write $LOCKS/app.yaml"
check "broken jq: the policy counts" 0 test -z "$(args_for a.ts "$FMT/badjq")"
printf '{"hooks":{}}\n' >"$LOCKS/.cpf/policy.json"
check "a policy without a prettier include formats nothing" 0 test -z "$(args_for app.yaml)"
rm "$FMT/.prettierrc"
# ruff and black: the project's settings, and the oldest Python it supports.
PYP="$FMT/py"
mkdir -p "$PYP/.cpf"
mkdir -p "$PYP/.venv/bin" "$PYP/svc" "$FMT/xdg/ruff"
# shellcheck disable=SC2016  # expanded by the stub
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >>"$FMT_LOG"\n' >"$PYP/.venv/bin/ruff"
chmod +x "$PYP/.venv/bin/ruff"
git -C "$PYP" init -q -b feat
echo .venv >"$PYP/.gitignore"
echo 'x = 1' >"$PYP/svc/a.py"
py_args() {
    : >"$FMT_LOG"
    (cd "$PYP" && printf '{"tool_input":{"file_path":"%s"}}' "$PYP/svc/a.py" \
        | HOME="$FMT/nohome" XDG_CONFIG_HOME="$FMT/xdg" CLAUDE_PROJECT_DIR="$PYP" bash "$HOOKS_ABS/post-edit.sh") >/dev/null 2>&1
    grep '^format' "$FMT_LOG"
}
printf '[project]\nrequires-python = ">=3.8"\n[tool.ruff]\nline-length = 60\n' >"$PYP/pyproject.toml"
echo 'line-length = 40' >"$FMT/xdg/ruff/ruff.toml"
check "[tool.ruff] of the project is used" 0 test "$(py_args)" = "format --force-exclude $PYP/svc/a.py"
printf '[project]\nrequires-python = ">=3.8"\n' >"$PYP/pyproject.toml"
check "user-wide ruff config: defaults, requires-python kept" 0 test "$(py_args)" = "format --isolated --target-version py38 --force-exclude $PYP/svc/a.py"
check "ruff: fixes before the format" 0 test "$(head -n 1 "$FMT_LOG" | cut -d ' ' -f 1)" = check
printf '[project]\nrequires-python = ">=3.6"\n' >"$PYP/pyproject.toml"
check "a Python older than ruff knows: its oldest" 0 test "$(py_args)" = "format --isolated --target-version py37 --force-exclude $PYP/svc/a.py"
rm "$FMT/xdg/ruff/ruff.toml"
check "no config anywhere: no extra arguments" 0 test "$(py_args)" = "format --force-exclude $PYP/svc/a.py"

# The formatters work on what the checks work on. This prettier reads
# .prettierignore from its working directory, as the real one does.
SCOPE="$FMT/scope"
mkdir -p "$SCOPE/.cpf" "$SCOPE/src" "$SCOPE/docs" "$SCOPE/ign" "$SCOPE/node_modules/.bin" \
    "$SCOPE/node_modules/p" "$FMT/outside" "$FMT/other"
cat >"$FMT/bin/prettier" <<'EOF'
#!/bin/bash
file="${*: -1}"
[[ ! -f .prettierignore ]] || ! grep -qxF -- "${file#"$PWD"/}" .prettierignore || exit 0
printf '%s\n' "$file" >>"$FMT_LOG"
EOF
chmod +x "$FMT/bin/prettier"
cp "$FMT/bin/gofmt" "$FMT/bin/shfmt"
cp "$FMT/bin/prettier" "$SCOPE/node_modules/.bin/prettier"
printf '%s\n' '{"hooks":{"prettier":{"include":["**/*.md","**/*.json"],"exclude":["docs/x.md"],"severity":"error"},
    "shellcheck":{"include":["src/*.sh"],"severity":"error"}}}' >"$SCOPE/.cpf/policy.json"
printf '{"devDependencies":{"prettier":"3"}}\n' >"$SCOPE/package.json"
printf 'node_modules\nign/\n' >"$SCOPE/.gitignore"
printf 'docs/b.md\n' >"$SCOPE/.prettierignore"
SCOPE_NAMES=(docs/a.md docs/b.md docs/x.md ign/a.md src/a.ts src/a.sh other.sh node_modules/p/README.md)
for f in "${SCOPE_NAMES[@]}"; do echo x >"$SCOPE/$f"; done
ln -s docs/a.md "$SCOPE/link.md"
git -C "$SCOPE" init -q -b feat
git -C "$SCOPE" add -A
git -C "$SCOPE" commit -q -m "chore: init"
echo x | tee "$FMT/outside/o.md" "$FMT/outside/o.sh" >"$FMT/other/x.md"
git -C "$FMT/other" init -q -b feat
ln -s "$SCOPE" "$FMT/scope-link"
# edited <dir> <CLAUDE_PROJECT_DIR> <file>: what post-edit formats
edited() {
    : >"$FMT_LOG"
    (cd "$1" && printf '{"tool_input":{"file_path":"%s"}}' "$3" \
        | CLAUDE_PROJECT_DIR="$2" PATH="$FMT/bin:$PATH" bash "$HOOKS_ABS/post-edit.sh") >/dev/null 2>&1
}
for dir in "$SCOPE" "$SCOPE/src"; do
    for f in "${SCOPE_NAMES[@]}" link.md; do
        case "$f" in docs/a.md | src/a.sh) want="$SCOPE/$f" ;; *) want="" ;; esac
        edited "$dir" "$SCOPE" "$SCOPE/$f"
        check "post-edit in ${dir##*/}/: $f is ${want:+not }left alone" 0 test "$(cat "$FMT_LOG")" = "$want"
    done
    for f in "${SCOPE_NAMES[@]:0:7}"; do echo y >>"$SCOPE/$f"; done
    formatted "$dir" "$SCOPE"
    check "Stop in ${dir##*/}/ formats what the policy selects" 0 \
        test "$(sort "$FMT_LOG")" = "$SCOPE/docs/a.md"$'\n'"$SCOPE/src/a.sh"
done
for f in "$FMT/outside/o.md" "$FMT/outside/o.sh" "$FMT/other/x.md"; do
    edited "$SCOPE" "$SCOPE" "$f"
    check "post-edit leaves ${f#"$FMT"/} alone" 0 test ! -s "$FMT_LOG"
done
edited "$SCOPE" "$FMT/scope-link" "$SCOPE/docs/a.md"
check "post-edit: the project is named by a symlink" 0 test "$(cat "$FMT_LOG")" = "$SCOPE/docs/a.md"
edited "$SCOPE" "$SCOPE" "$FMT/scope-link/docs/a.md"
check "post-edit: the file is named through a symlink" 0 test "$(cat "$FMT_LOG")" = "$SCOPE/docs/a.md"
edited "$SCOPE/src" "$SCOPE" "../docs/a.md"
check "post-edit: a relative path with .." 0 test "$(cat "$FMT_LOG")" = "$SCOPE/docs/a.md"

echo ""
echo "=== verify-quality.sh ==="
check "stop_hook_active true"         0 bash -c "echo '{\"stop_hook_active\": true}' | bash $HOOKS/verify-quality.sh"

# A project cpf was not set up in: nothing at the end of a turn, and no
# installs at the start of a session.
NS="$(mktemp -d)"
HOOKS_ABS="$(cd -P "$HOOKS" && pwd -P)"
git init -q "$NS/p"
git -C "$NS/p" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -q --allow-empty -m "chore: x"
mkdir "$NS/tmp"
printf '#!/bin/bash\ncd /x\nrm y\n' >"$NS/p/bad.sh"
printf '{"name": "p", "dependencies": {}}\n' >"$NS/p/package.json"
printf '{"lockfileVersion": 3, "packages": {"": {}}}\n' >"$NS/p/package-lock.json"
git -C "$NS/p" add -A
stop_in() { # <hook> <json>
    RC=0
    OUT="$(cd "$NS/p" && TMPDIR="$NS/tmp" CLAUDE_PROJECT_DIR="$NS/p" bash "$HOOKS_ABS/$1" <<<"$2" 2>/dev/null)" || RC=$?
}
stop_in verify-quality.sh '{"session_id":"s-1","stop_hook_active":false}'
check "no .cpf/: Stop passes" 0 test "$RC" -eq 0
check "and shows the user one message" 0 grep -qx '{"systemMessage": "cpf: this project has no .cpf/.*specforge init"}' <<<"$OUT"
stop_in verify-quality.sh '{"session_id":"s-1","stop_hook_active":false}'
check "once per session" 0 test "$RC:$OUT" = "0:"
stop_in verify-quality.sh '{"session_id":"s-2","stop_hook_active":true}'
check "not after a block of another hook" 0 test "$RC:$OUT" = "0:"
printf 'x\n' >"$NS/p/.specforge-version"
stop_in verify-quality.sh '{"session_id":"s-3"}'
check "a project of an old cpf: upgrade" 0 grep -q 'specforge upgrade' <<<"$OUT"
stop_in format-changed.sh '{"session_id":"s-1"}'
check "format-changed says and does nothing" 0 test "$RC:$OUT" = "0:"
stop_in toolchain-session.sh "{\"hook_event_name\":\"SessionStart\",\"cwd\":\"$NS/p\"}"
check "the start of a session installs nothing" 0 test "$RC:$OUT:$(ls -d "$NS/p/node_modules" 2>/dev/null)" = "0::"
# shellcheck disable=SC2016  # expanded by the stub
printf '#!/bin/bash\nprintf formatted >"${@: -1}"\n' >"$NS/gofmt"
chmod +x "$NS/gofmt"
echo x >"$NS/p/a.go"
edit_in() { # an edit of a.go
    (cd "$NS/p" && CLAUDE_PROJECT_DIR="$NS/p" PATH="$NS:$PATH" bash "$HOOKS_ABS/post-edit.sh" \
        <<<"{\"tool_input\":{\"file_path\":\"$NS/p/a.go\"}}") >/dev/null 2>&1
}
edit_in
check "an edited file is left as it is" 0 test "$(cat "$NS/p/a.go")" = x
mkdir "$NS/p/.cpf"
edit_in
check "with .cpf/ it is formatted" 0 test "$(cat "$NS/p/a.go")" = formatted
stop_in verify-quality.sh '{"session_id":"s-4","stop_hook_active":true}'
check "with .cpf/: a stop that is let through after a block says it was not checked" 0 grep -q 'systemMessage.*this stop was not checked' <<<"$OUT"
check "and passes" 0 test "$RC" -eq 0
# A plugin with files missing must not pass for a project without cpf.
mkdir -p "$NS/plugin/hooks" "$NS/p/sub"
cp "$HOOKS_ABS/verify-quality.sh" "$NS/plugin/hooks/"
broken_in() { # <directory>
    RC=0
    OUT="$(cd "$1" && env -u CLAUDE_PROJECT_DIR bash "$NS/plugin/hooks/verify-quality.sh" <<<"${2:-{\}}" 2>&1)" || RC=$?
}
broken_in "$NS/p"
check "no _runtime.sh: Stop blocks and says reinstall" 0 test "$RC:$(grep -c 'reinstall the cpf plugin' <<<"$OUT")" = 2:1
broken_in "$NS/p" '{"stop_hook_active":true}'
check "but only once" 0 test "$RC" -eq 0
mkdir "$NS/plain"
broken_in "$NS/plain"
check "and not in a project without .cpf/" 0 test "$RC" -eq 0
cp "$HOOKS_ABS/_runtime.sh" "$NS/plugin/hooks/"
broken_in "$NS/p/sub"
check "no bundled runtime, from a subdirectory: the same" 0 test "$RC:$(grep -c 'reinstall the cpf plugin' <<<"$OUT")" = 2:1
rm -rf "$NS/p/.cpf"
NS_OUT="$(cd "$NS/p" && TMPDIR="$NS/none" CLAUDE_PROJECT_DIR="$NS/p" bash "$HOOKS_ABS/verify-quality.sh" <<<'{"session_id":"s-9"}' 2>/dev/null)"
check "a TMPDIR that is not there: the message all the same" 0 grep -q 'has no .cpf/' <<<"$NS_OUT"
rm -rf "$NS"

# --- Summary ---
echo ""
echo "$PASS of $TOTAL tests passed."

if [[ "$FAIL" -gt 0 ]]; then
    exit 1
fi

exit 0
