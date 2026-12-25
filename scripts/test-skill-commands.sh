#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# The commands in SKILL.md, taken out of the file and run.
#
# When Claude Code loads a plugin skill it replaces ${CLAUDE_PLUGIN_ROOT},
# ${CLAUDE_PROJECT_DIR} and ${CLAUDE_SKILL_DIR} with absolute paths. It
# leaves $CLAUDE_PLUGIN_ROOT and any other variable alone, neither variable
# is in the environment of a Bash call, and nothing a call sets survives it.
# So: only the braced names, one self-contained command per block, no
# relative path. Every command runs here as Claude would run it: substituted
# text, a fresh shell, both variables unset, a foreign working directory,
# spaces in every path.
#
# The helpers run with /bin/bash (3.2 on macOS). An empty or wrong project
# directory must stop each of them before it writes anything.

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CPF="$REPO_ROOT/.claude-plugin"
SKILL="${CPF_TEST_SKILL:-$CPF/skills/specforge/SKILL.md}"
PASS=0
FAIL=0
pass() {
    echo "PASS: $1"
    PASS=$((PASS + 1))
}
fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
}
WORK="$(mktemp -d)"
WORK="$(cd -P "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
unset CLAUDE_PROJECT_DIR CLAUDE_PLUGIN_ROOT CPF_POLICY_FILE CPF_MIGRATE_ANSWER

echo "=== the text of SKILL.md ==="
# shellcheck disable=SC2016  # patterns, not expansions
bad="$(grep -nE '\$[A-Za-z_]' "$SKILL" || true)"
if [[ -z "$bad" ]]; then
    pass "no unbraced variable"
else
    fail "unbraced variables: $(head -n 5 <<<"$bad" | cut -c1-90 | tr '\n' '|')"
fi
# shellcheck disable=SC2016
bad="$(grep -noE '\$\{[^{}]*\}' "$SKILL" \
    | grep -vE ':\$\{CLAUDE_(PLUGIN_ROOT|PROJECT_DIR|SKILL_DIR)\}$' || true)"
if [[ -z "$bad" ]]; then pass "no variable that Claude Code does not replace"; else fail "other variables: $bad"; fi
bad="$(grep -nF 'cpf-' "$SKILL" | grep -oE '[a-z0-9-]*cpf-[a-z0-9-]+[.]sh' | sort -u \
    | while IFS= read -r f; do [[ -f "$CPF/lib/$f" || -f "$CPF/scaffold/common/.cpf/runtime/lib/$f" ]] || echo "$f"; done)"
if [[ -z "$bad" ]]; then pass "every helper it names exists"; else fail "no such helper: $bad"; fi

# Options named in running text ("--drop-ignores") exist somewhere.
# shellcheck disable=SC2016
bad="$(awk '/^ *```/ { on = !on; next } !on' "$SKILL" | grep -oE '`[^`]*--[a-z][a-z-]+[^`]*`' | grep -oE -- '--[a-z][a-z-]+' | sort -u \
    | while IFS= read -r f; do grep -rqF -- "$f" "$CPF/lib" "$CPF/scaffold/common/.cpf/scripts" || echo "$f"; done)"
if [[ -z "$bad" ]]; then pass "every option it names exists"; else fail "no such option: $bad"; fi

# One line per command: the bash blocks, with their indentation removed.
awk '
    /^ *```bash$/ { on = 1; n = index($0, "`"); next }
    on && /^ *```$/ { on = 0; if (more) print "---"; more = 0; next }
    on { print substr($0, n); more = 1 }
' "$SKILL" >"$WORK/commands"
total="$(grep -vc '^---$' "$WORK/commands")"
if [[ "$total" -ge 20 ]]; then pass "$total commands in bash blocks"; else fail "only $total commands in bash blocks"; fi
# A helper named in running text with arguments would escape this suite.
# shellcheck disable=SC2016
bad="$(awk '/^ *```/ { on = !on; next } !on' "$SKILL" | grep -nE '`[^`]*(bash|jq|diff|git -C) [^`]*(\$|cpf-)[^`]*`' || true)"
if [[ -z "$bad" ]]; then pass "no command with a path outside a bash block"; else fail "commands in running text: $bad"; fi

echo ""
echo "=== every command runs as written ==="
PLUGIN="$WORK/plugin cache/cpf 1"
mkdir -p "$PLUGIN" "$WORK/else where" "$WORK/home"
cp -R "$CPF" "$PLUGIN/.claude-plugin"
H=""
new_project() { # <name>
    H="$WORK/my projects/$1"
    mkdir -p "$H/scripts"
    git init -q -b main "$H"
    printf '{"name": "x"}\n' >"$H/package.json"
    printf 'include:\n  - local: /ci/gitlab/gitlab-ci-base.yml\n' >"$H/.gitlab-ci.yml"
    printf '#!/bin/bash\nset -euo pipefail\n\n# Install git hooks and make Claude Code hooks executable.\n' \
        >"$H/scripts/install-hooks.sh"
}
# seed: what the commands of the later steps find in a project.
seed() {
    cp -R "$CPF/scaffold/common/.cpf" "$H/"
    printf 'pipeline {}\n' >"$H/Jenkinsfile"
}
# run <command line>: rc in RC, output in OUT. A fresh /bin/bash stands in
# for the Bash tool; "bash" inside a command is /bin/bash as well.
mkdir -p "$WORK/bin"
ln -s /bin/bash "$WORK/bin/bash"
run() {
    RC=0
    OUT="$(cd "$WORK/else where" && HOME="$WORK/home" PATH="$WORK/bin:$PATH" \
        /bin/bash -c "$1" 2>&1 </dev/null)" || RC=$?
}
# bash 5.2 gives "&" in a replacement a meaning.
shopt -u patsub_replacement 2>/dev/null || true
# fill <line>: placeholders and the paths Claude Code puts in.
fill() {
    local l="$1" root="$PLUGIN" dir="$H"
    l="${l//<none|task>/task}"
    l="${l//<command>/npm test && echo \\\"ok\\\"}"
    l="${l//<defaults|infer|skip>/infer}"
    l="${l//<fail|warn>/fail}"
    l="${l//<version|unknown|none>/17.2}"
    l="${l//<version|unknown>/14.10.5}"
    l="${l//<host>/git14.example.invalid}"
    l="${l//<default branch>/master}"
    l="${l//<workflow path>/.github/workflows/ci.yml}"
    l="${l//<default|mise>/default}"
    l="${l//<relpath>/.specify/WORKFLOW.md}"
    l="${l//<directory of path>/.cpf/scripts}"
    l="${l//<legacy-path>/scripts/install-hooks.sh}"
    l="${l//<src>/common}"
    l="${l//<path>/.cpf/scripts/install-hooks.sh}"
    l="${l//\$\{CLAUDE_PLUGIN_ROOT\}/$root}"
    l="${l//\$\{CLAUDE_PROJECT_DIR\}/$dir}"
    printf '%s\n' "$l"
}
snapshot() {
    (cd "$WORK" && find . \( -path './my projects' -o -path ./commands -o -path './snap*' \) -prune -o -type f -exec cksum {} + \
        | LC_ALL=C sort -k3)
}
snapshot >"$WORK/snap.before"
n=0
while IFS= read -r line; do
    [[ "$line" == "---" ]] && continue
    n=$((n + 1))
    new_project "p $n"
    label="${line//\$\{CLAUDE_PLUGIN_ROOT\}\/.claude-plugin\//}"
    label="$(cut -c1-110 <<<"${label//\$\{CLAUDE_PROJECT_DIR\}/P}")"
    want="0"
    # What each command needs, and the exit codes that are answers.
    case "$line" in
        "CPF_MIGRATE_ANSWER="* | *cpf-policy-infer.sh*) ;;
        *cpf-missing-runner.sh*) # the question, for the user
            seed
            sed -i.bak 's/"on_missing_runner": "fail"/"on_missing_runner": "warn"/' "$H/.cpf/policy.json"
            [[ "$line" == "CPF_MISSING_RUNNER_ANSWER="* ]] || want="4"
            ;;
        *'cpf-gitlab-level.sh" detect '* | *'cpf-gitlab-level.sh" check '*) want="4" ;; # no remote: ask
        *cpf-migrate-*) want="4" ;; # the question, for the user
        "cp -n "*) mkdir -p "$H/.cpf/scripts" ;;
        *cpf-managed-file.sh*" apply "* | *cpf-managed-file.sh*" adopt "*) ;;
        *cpf-managed-file.sh*" merge "*) # an edited file with its baseline
            seed
            mkdir -p "$H/.cpf/upstream-cache/.cpf/scripts"
            sed 1d "$H/.cpf/scripts/install-hooks.sh" >"$H/.cpf/upstream-cache/.cpf/scripts/install-hooks.sh"
            { sed 1d "$H/.cpf/scripts/install-hooks.sh"; echo "# ours"; } >"$H/x"
            mv "$H/x" "$H/.cpf/scripts/install-hooks.sh"
            ;;
        *cpf-default-branch.sh*" check "*) # the template says main
            mkdir -p "$H/.github/workflows"
            cp "$CPF/scaffold/github/.github/workflows/ci.yml" "$H/.github/workflows/"
            want="1"
            ;;
        *cpf-default-branch.sh*" diff "*) want="1" ;; # no such file yet
        *cpf-default-branch.sh*) ;;
        *cpf-gitlab-host.sh*" diff "* | *cpf-gitlab-host.sh*" write "*) # no include yet
            printf 'unit:\n  script: [make]\n' >"$H/.gitlab-ci.yml"
            ;;
        *cpf-python-tools.sh*)
            touch "$H/x.py"
            echo ruff >"$H/requirements.txt"
            want="1"
            ;;
        *'cpf-gitlab-level.sh" record '*'<host>'*)
            git -C "$H" remote add origin git@gitlab.com:g/p.git
            git -C "$H" remote add old git@git14.example.invalid:g/p.git
            ;;
        *cpf-taskfile-detect.sh*) want="1" ;;
        *'cpf-gitlab-variant.sh" tools '*) want="1" ;; # no mise config: every tool is missing
        *doctor.sh*) seed; want="0 1" ;; # 1: a required tool is missing here
        *) seed ;;
    esac
    filled="$(fill "$line")"
    # shellcheck disable=SC2016
    case "$filled" in
        *'<'[a-z]* | *'${'*)
            fail "$label: a placeholder this suite does not know"
            continue
            ;;
    esac
    run "$filled"
    if [[ " $want " != *" $RC "* ]]; then
        fail "$label: rc $RC, want $want: $(head -n 3 <<<"$OUT")"
    elif grep -qiE '(usage:|unknown (argument|option|command)|no such file|command not found|unbound variable)' <<<"$OUT" \
        && [[ "$line" != *doctor.sh* ]]; then
        fail "$label: $(head -n 3 <<<"$OUT")"
    else
        pass "$label"
    fi
    if [[ "$line" == *doctor.sh* ]]; then
        if grep -q 'cannot locate\|Unknown argument' <<<"$OUT"; then
            fail "doctor finds its registry: $OUT"
        else
            pass "doctor finds its registry"
        fi
    fi
done <"$WORK/commands"
snapshot >"$WORK/snap.after"
if diff "$WORK/snap.before" "$WORK/snap.after" >"$WORK/snap.diff"; then
    pass "no command wrote outside its project"
else
    fail "written outside the project: $(cut -c1-120 "$WORK/snap.diff" | head -n 5)"
fi

echo ""
echo "=== loaded as a project skill (no plugin root) ==="
# This repository loads the skill through .claude/skills/specforge, a
# symlink; only the skill's own directory is known then.
link="$REPO_ROOT/.claude/skills/specforge"
if [[ -L "$link" ]]; then
    for d in "$link" "$(cd -P "$link" && pwd -P)"; do
        if [[ -f "$d/../../../.claude-plugin/lib/cpf-resolve-asset.sh" ]]; then
            pass "three levels above the skill directory is the plugin root (${d#"$REPO_ROOT"/})"
        else
            fail "no plugin three levels above $d"
        fi
    done
else
    fail ".claude/skills/specforge is not a symlink"
fi
# shellcheck disable=SC2016
if grep -qF '`${CLAUDE_SKILL_DIR}/../../..`' "$SKILL"; then
    pass "SKILL.md says what to use then"
else
    fail "SKILL.md does not cover a missing plugin root"
fi

echo ""
echo "=== an empty or wrong project directory stops every helper ==="
# With no project directory the paths become "/.cpf/...": as root the old
# helpers wrote there. Each command runs with the empty string, with a path
# that does not exist, and unreplaced, as in a skill without a plugin.
snapshot >"$WORK/snap.before"
new_project guard
seed
GUARD="$H"
stopped() { # <label> <command line>
    run "$2"
    if [[ "$RC" -ne 0 && "$RC" -ne 1 && "$RC" -ne 127 ]] && [[ -n "$OUT" ]]; then
        pass "$1: rc $RC"
    else
        fail "$1: rc $RC, output [$(head -n 2 <<<"$OUT")]"
    fi
}
# From inside another project: falling back to it would be as wrong.
run_in_guard() { (cd "$GUARD" && find . -type f -not -path './.git/*' -exec cksum {} + | LC_ALL=C sort -k3); }
run_in_guard >"$WORK/snap.guard"
mv "$WORK/else where" "$WORK/else where.old"
ln -s "$GUARD" "$WORK/else where"
while IFS= read -r line; do
    # shellcheck disable=SC2016
    case "$line" in
        *'/lib/cpf-'*'${CLAUDE_PROJECT_DIR}'*) ;;
        *) continue ;;
    esac
    # These two take only a file: a missing one is an error of its own.
    [[ "$line" == *cpf-set-orchestrator.sh* || "$line" == *"host-ci"* ]] && continue
    [[ "$line" == *'cpf-gitlab-variant.sh" diff'* || "$line" == *'cpf-gitlab-variant.sh" switch'* ]] && continue
    label="$(sed -E 's/.*lib\/(cpf-[a-z0-9-]+\.sh)" ?([a-z-]*).*/\1 \2/' <<<"$line")"
    H=""
    stopped "$label, empty" "$(fill "$line")"
    H="$WORK/no such project"
    stopped "$label, missing" "$(fill "$line")"
done <"$WORK/commands"
rm "$WORK/else where"
mv "$WORK/else where.old" "$WORK/else where"
if diff "$WORK/snap.guard" <(run_in_guard) >/dev/null; then
    pass "none of them fell back to the project of the current directory"
else
    fail "the project of the current directory changed"
fi
snapshot >"$WORK/snap.after"
if diff "$WORK/snap.before" "$WORK/snap.after" >/dev/null && [[ ! -e "$WORK/no such project" && ! -e /.cpf && ! -e /Jenkinsfile ]]; then
    pass "none of them wrote anything"
else
    fail "a stopped helper wrote something"
fi

echo ""
echo "=== no bash 4 feature in the plugin's scripts ==="
# macOS ships bash 3.2. A run under /bin/bash proves the lines it reaches,
# this list the rest. (EPOCHREALTIME is used with a fallback.)
B4='(^|[^A-Za-z0-9_-])(mapfile|readarray|coproc)([^A-Za-z0-9_.-]|$)'
B4+='|(declare|local|typeset|readonly) -[a-zA-Z]*[Agnlu]'
B4+='|\$\{[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?(\^|,|@[A-Za-z]\})'
B4+='|\$\{[A-Za-z_][A-Za-z0-9_]*\[-[0-9]'
B4+='|\$\{[A-Za-z_][A-Za-z0-9_]*:[^}:]*:-[0-9]'
B4+='|\[\[ -v |;;&|;&[[:space:]]*$|&>>| \|& |globstar|lastpipe|wait -n|printf .%\('
hits="$(find "$CPF" -type f \( -name '*.sh' -o -path '*/scripts/hooks/*' \) -exec grep -nHE "$B4" {} + \
    | grep -vE ':[0-9]+:[[:space:]]*#' || true)"
# validate-bash.sh has parsers (Python, awk) that name shell keywords.
hits="$(grep -vE 'validate-bash[.]sh:.*(RESERVED|coproc)' <<<"$hits" || true)"
if [[ -z "$hits" ]]; then pass "none found"; else fail "bash 4 or later: $hits"; fi

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
