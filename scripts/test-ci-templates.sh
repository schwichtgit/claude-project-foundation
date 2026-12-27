#!/bin/bash
set -uo pipefail

# shellcheck source=lib/test-env.sh
# shellcheck disable=SC1091
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/test-env.sh"

# What the CI templates do, tested on the templates themselves: every file
# is parsed (js-yaml, from node_modules), and the scripts under test are
# taken out of it and run against fixtures with stub tools. No network.
# - the install step: one implementation in every template; the project's
#   own package manager at its declared version, frozen lockfile;
# - mise: only with a mise config, one version everywhere, the pinned node
#   first;
# - commit standards: full history, the target branch fetched;
# - workflow rules: actions pinned by commit, permissions, concurrency,
#   the summary verdict, no untrusted value inside a script.

REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SCAFFOLD="$REPO_ROOT/.claude-plugin/scaffold"
GH="$SCAFFOLD/github/.github/workflows"
GH_COMMITS="$SCAFFOLD/github/ci/github/workflows/commit-standards.yml"
GL="$SCAFFOLD/gitlab/ci/gitlab/gitlab-ci-base.yml"
GL_MISE="$SCAFFOLD/gitlab/ci/gitlab/gitlab-ci-base.mise.yml"
# The same two at the current feature level, generated from them:
# test-gitlab-level.sh shows that only the MR rule and a note differ.
GL_CURRENT="$SCAFFOLD/gitlab-current/ci/gitlab"
JENKINS="$SCAFFOLD/jenkins/Jenkinsfile"
RUNTIME="$SCAFFOLD/common/.cpf/runtime"
OWN_CI="$REPO_ROOT/.github/workflows/ci.yml"
OWN_RELEASE="$REPO_ROOT/.github/workflows/release.yml"
JSYAML="$REPO_ROOT/node_modules/js-yaml"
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
expect() {
    if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (got [$2], expected [$3])"; fi
}

[[ -d "$JSYAML" ]] || cpf_test_skip "node_modules/js-yaml not found (run npm ci)"
command -v node >/dev/null 2>&1 || cpf_test_skip "node not found"

WORK="$(mktemp -d)"
WORK="$(cd -P "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

# yget <file> <JavaScript expression over the parsed document d>
yget() {
    node -e '
      const d = require(process.argv[1]).load(require("fs").readFileSync(process.argv[2], "utf8"));
      const v = eval(process.argv[3]);
      process.stdout.write(v === undefined ? "" : typeof v === "string" ? v : JSON.stringify(v));
    ' "$JSYAML" "$1" "$2"
}
# jenkins_sh <text>: the sh step body of the Jenkinsfile that contains it.
jenkins_sh() {
    node -e '
      const s = require("fs").readFileSync(process.argv[1], "utf8");
      const blocks = [...s.matchAll(/^[ ]*sh \x27\x27\x27\n([\s\S]*?)\n[ ]*\x27\x27\x27/gm)].map((m) => m[1]);
      const hit = blocks.filter((b) => b.includes(process.argv[2]));
      if (hit.length !== 1) process.exit(1);
      const pad = /^[ ]*/.exec(hit[0])[0].length;
      process.stdout.write(hit[0].split("\n").map((l) => l.slice(pad)).join("\n"));
    ' "$JENKINS" "$1"
}

echo "=== every template parses ==="
for f in "$GH"/*.yml "$GH_COMMITS" "$OWN_CI" "$OWN_RELEASE" "$GL" "$GL_MISE" "$GL_CURRENT"/*.yml \
    "$SCAFFOLD/gitlab/.gitlab-ci.yml"; do
    if [[ -n "$(yget "$f" 'Object.keys(d).length' 2>/dev/null)" ]]; then
        pass "${f#"$REPO_ROOT"/} parses"
    else
        fail "${f#"$REPO_ROOT"/} does not parse"
    fi
done

echo ""
echo "=== one install step in every template ==="
INSTALL_STEP='d.jobs.checks.steps.find((s) => s.name === "Install node linters").run'
yget "$GH/ci-base.yml" "$INSTALL_STEP" >"$WORK/install.sh"
yget "$GH/release.yml" "$INSTALL_STEP" >"$WORK/release.sh"
yget "$GL" 'd.checks.before_script.flat().find((s) => s.includes("package-lock.json"))' >"$WORK/gitlab.sh"
yget "$GL_MISE" 'd.checks.before_script.flat().find((s) => s.includes("package-lock.json"))' >"$WORK/gitlab-mise.sh"
jenkins_sh "package-lock.json" >"$WORK/jenkins.sh"
# Comments, blank lines, indentation, and the two Jenkins lines that load
# the mise environment are not part of the comparison.
body() { grep -vE '^[[:space:]]*(#|$)|cpf-ci-env|^set \+x$' "$1" | sed 's/^ *//'; }
if [[ -s "$WORK/install.sh" ]]; then pass "ci-base.yml has the install step"; else fail "ci-base.yml: no install step"; fi
for f in release gitlab jenkins; do
    if diff <(body "$WORK/install.sh") <(body "$WORK/$f.sh") >"$WORK/diff"; then
        pass "$f: the same install step as ci-base.yml"
    else
        fail "$f: install step differs: $(head -5 "$WORK/diff" | tr '\n' '|')"
    fi
done
# The mise base has no unpinned fallback; the rest is the same.
if diff <(body "$WORK/install.sh" | sed '/^if \[ -z "\$lock" \]; then$/,$d') \
    <(body "$WORK/gitlab-mise.sh" | sed '/^if \[ -f uv.lock \]/,$d') >"$WORK/diff" \
    && ! grep -q 'unpinned fallback' "$WORK/gitlab-mise.sh"; then
    pass "gitlab mise: the same install step without the unpinned fallback"
else
    fail "gitlab mise: install step differs: $(head -5 "$WORK/diff" | tr '\n' '|')"
fi
# Groovy ''' strings process backslashes, so the shared step has none.
if grep -qF "\\" "$WORK/install.sh"; then
    fail "the install step has a backslash, which the Jenkinsfile would eat"
else
    pass "the install step has no backslash (Groovy string)"
fi

echo ""
echo "=== the install step uses the project's own package manager ==="
# Stub npm: logs its arguments; an install of a package manager puts a stub
# of it in the prefix. PATH holds only the stubs and the system tools.
STUBS="$WORK/stubs"
mkdir -p "$STUBS" "$WORK/sys"
for t in bash sh dash jq sed tr grep cat cp mkdir mktemp dirname basename chmod env sort ls rm; do
    p="$(type -P "$t" 2>/dev/null)" && ln -sf "$p" "$WORK/sys/$t"
done
cat >"$STUBS/npm" <<'EOF'
#!/bin/sh
echo "npm $*" >>"$LOG"
prefix=""
last=""
scripts=""
force=""
while [ $# -gt 0 ]; do
    case "$1" in
        --prefix) prefix="$2" ;;
        --ignore-scripts=false) scripts=yes ;;
        --force) force=yes ;;
    esac
    last="$1"
    shift
done
# npm refuses a project whose devEngines names another package manager.
if [ -z "$force" ] && other="$(jq -er '.devEngines.packageManager.name' "$prefix/package.json" 2>/dev/null)" && [ "$other" != npm ]; then
    echo "npm error EBADDEVENGINES"
    exit 1
fi
case "$last" in
    pnpm@* | yarn@* | bun@* | @yarnpkg/cli-dist@*)
        [ -f "$prefix/.npmrc" ] && echo "npmrc copied" >>"$LOG"
        # bun's binary comes from its install script.
        case "$last" in
            bun@*) [ -z "$scripts" ] && grep -qs '^ignore-scripts=true' "$prefix/.npmrc" && { echo "bun without its binary" >>"$LOG"; } ;;
        esac
        name="${last%@*}"
        [ "$name" = @yarnpkg/cli-dist ] && name=yarn
        mkdir -p "$prefix/node_modules/.bin"
        printf '#!/bin/sh\necho "%s in $(basename "$PWD"): $* linker=${YARN_NODE_LINKER:-}" >>"$LOG"\n' "$last" \
            >"$prefix/node_modules/.bin/$name"
        chmod +x "$prefix/node_modules/.bin/$name"
        ;;
esac
EOF
chmod +x "$STUBS/npm"
SHELLS=(sh)
command -v dash >/dev/null 2>&1 && SHELLS+=(dash)
P=""
new_fixture() {
    P="$WORK/fx/$1"
    rm -rf "$P"
    mkdir -p "$P/.cpf"
    cp -R "$RUNTIME" "$P/.cpf/runtime"
    echo '{}' >"$P/.cpf/policy.json"
    echo '{"name": "x"}' >"$P/package.json"
}
# install_log [extra PATH dir]: run the step in every shell; prints the log
# without temp paths, or "rc N: output" when it fails.
install_log() {
    local s rc out first="" got
    for s in "${SHELLS[@]}"; do
        : >"$WORK/log"
        rc=0
        out="$(cd "$P" && env -i HOME="$WORK" TMPDIR="$WORK" LOG="$WORK/log" \
            PATH="${1:+$1:}$STUBS:$WORK/sys" "$s" -e "$WORK/install.sh" 2>&1)" || rc=$?
        if [[ "$rc" -ne 0 ]]; then
            got="rc $rc: $out"
        else
            got="$(sed -E "s#--prefix /[^ ]*#--prefix TOOLS#; s# --ignore-scripts=false##; s# --no-audit --no-fund##" "$WORK/log")"
        fi
        if [[ -n "$first" && "$got" != "$first" ]]; then
            echo "shells differ: [$first] [$got]"
            return
        fi
        first="$got"
    done
    printf '%s' "$got"
}

new_fixture npm
touch "$P/package-lock.json"
expect "package-lock.json: npm ci" "$(install_log)" "npm ci --ignore-scripts --prefix ."
new_fixture noderoot
mkdir "$P/frontend"
echo '{"node": {"root": "frontend"}}' >"$P/.cpf/policy.json"
touch "$P/frontend/package-lock.json"
expect "package-lock.json in the node root" "$(install_log)" "npm ci --ignore-scripts --prefix frontend"
new_fixture pnpm
echo '{"packageManager": "pnpm@9.15.0+sha512.0a1b"}' >"$P/package.json"
echo "lockfileVersion: '9.0'" >"$P/pnpm-lock.yaml"
expect "pnpm: the declared version, frozen lockfile" "$(install_log)" \
    "npm install --prefix TOOLS pnpm@9.15.0
pnpm@9.15.0 in pnpm: install --frozen-lockfile --ignore-scripts linker="
echo 'registry=https://npm.example/' >"$P/.npmrc"
expect "pnpm: fetched through the project's registry" "$(install_log | sed -n 2p)" "npmrc copied"
new_fixture pnpm-workspace
mkdir "$P/web"
echo '{"node": {"root": "web"}}' >"$P/.cpf/policy.json"
echo '{"packageManager": "pnpm@10.4.1"}' >"$P/package.json"
touch "$P/pnpm-lock.yaml" "$P/web/package.json"
expect "pnpm: node root inside a workspace uses the root lockfile" "$(install_log | sed -n 2p)" \
    "pnpm@10.4.1 in pnpm-workspace: install --frozen-lockfile --ignore-scripts linker="
new_fixture devengines
echo '{"devEngines": {"packageManager": {"name": "pnpm", "version": "9.12.3"}}}' >"$P/package.json"
touch "$P/pnpm-lock.yaml"
expect "pnpm: version from devEngines" "$(install_log | sed -n 1p)" "npm install --prefix TOOLS pnpm@9.12.3"
for v in "5.4:7" "'6.0':8" "'9.0':10"; do
    new_fixture "pnpm-none"
    echo "lockfileVersion: ${v%:*}" >"$P/pnpm-lock.yaml"
    expect "pnpm: no declared version, lockfile ${v%:*}" "$(install_log | sed -n 1p)" \
        "npm install --prefix TOOLS pnpm@${v##*:}"
done
new_fixture yarn1
echo '# yarn lockfile v1' >"$P/yarn.lock"
echo '{"packageManager": "yarn@1.22.22"}' >"$P/package.json"
expect "yarn 1" "$(install_log)" "npm install --prefix TOOLS yarn@1.22.22
yarn@1.22.22 in yarn1: install --frozen-lockfile --ignore-scripts linker="
new_fixture yarn4
printf '__metadata:\n  version: 8\n' >"$P/yarn.lock"
echo '{"packageManager": "yarn@4.5.0"}' >"$P/package.json"
expect "yarn 4: immutable, with node_modules" "$(install_log)" "npm install --prefix TOOLS @yarnpkg/cli-dist@4.5.0
@yarnpkg/cli-dist@4.5.0 in yarn4: install --immutable linker=node-modules"
# The images carry yarn 1, which cannot read a yarn 2+ lockfile.
mkdir -p "$WORK/yarn1-bin"
printf '#!/bin/sh\necho 1.22.22\n' >"$WORK/yarn1-bin/yarn"
chmod +x "$WORK/yarn1-bin/yarn"
echo '{}' >"$P/package.json"
OUT="$(install_log "$WORK/yarn1-bin")"
if [[ "$OUT" == "rc 1:"* && "$OUT" == *packageManager* ]]; then
    pass "yarn 4 without a declared version: fails and names packageManager"
else
    fail "yarn 4 without a declared version: $OUT"
fi
echo 'yarnPath: .yarn/releases/yarn-4.5.0.cjs' >"$P/.yarnrc.yml"
expect "yarn 4 with yarnPath: any yarn hands over to it" "$(install_log | sed -n 1p)" \
    "npm install --prefix TOOLS @yarnpkg/cli-dist@4"
new_fixture bun
touch "$P/bun.lock"
echo '{"packageManager": "bun@1.2.20"}' >"$P/package.json"
expect "bun" "$(install_log | sed -n 2p)" "bun@1.2.20 in bun: install --frozen-lockfile --ignore-scripts linker="
echo 'ignore-scripts=true' >"$P/.npmrc"
if grep -q 'without its binary' <<<"$(install_log)"; then
    fail "bun: ignore-scripts=true in the project's .npmrc leaves bun without its binary"
else
    pass "bun: installed with its install script, whatever the project's .npmrc says"
fi
# A package manager on PATH (mise, a prepared agent) is used when the
# project declares no version.
mkdir -p "$WORK/pnpm-bin"
cat >"$WORK/pnpm-bin/pnpm" <<'EOF'
#!/bin/sh
[ "$1" = --version ] && { echo 9.1.0; exit 0; }
echo "path pnpm: $*" >>"$LOG"
EOF
chmod +x "$WORK/pnpm-bin/pnpm"
new_fixture pnpm-path
touch "$P/pnpm-lock.yaml"
expect "pnpm on PATH, no declared version" "$(install_log "$WORK/pnpm-bin")" \
    "path pnpm: install --frozen-lockfile --ignore-scripts"
new_fixture failing
touch "$P/pnpm-lock.yaml"
mkdir -p "$WORK/bad-bin"
cat >"$WORK/bad-bin/pnpm" <<'EOF'
#!/bin/sh
[ "$1" = --version ] && { echo 9.1.0; exit 0; }
exit 7
EOF
chmod +x "$WORK/bad-bin/pnpm"
expect "a failing install fails the step" "$(install_log "$WORK/bad-bin")" "rc 7: "
new_fixture none
expect "no lockfile at all: the unpinned fallback" "$(install_log)" \
    "npm install --ignore-scripts --no-save --no-package-lock --prefix . prettier@3 markdownlint-cli2"
echo '{"devEngines": {"packageManager": {"name": "pnpm", "version": "9.12.3"}}}' >"$P/package.json"
expect "no lockfile, devEngines names pnpm: the fallback still installs" "$(install_log)" \
    "npm install --force --ignore-scripts --no-save --no-package-lock --prefix . prettier@3 markdownlint-cli2"

echo ""
echo "=== mise: only with a config, and its tools win ==="
mkdir -p "$WORK/mise-bin"
cat >"$WORK/mise-bin/mise" <<EOF
#!/bin/sh
echo "mise \$*" >>"\$LOG"
case "\$1" in
    env) echo "export PATH='$WORK/mise-node:\$PATH'" ;;
    which) case " \${MISE_HAS:-prettier} " in *" \$2 "*) echo "/x/\$2" ;; *) exit 1 ;; esac ;;
esac
EOF
chmod +x "$WORK/mise-bin/mise"
mkdir -p "$WORK/mise-node"
cat >"$WORK/mise-node/npm" <<'EOF'
#!/bin/sh
echo "mise npm $*" >>"$LOG"
EOF
chmod +x "$WORK/mise-node/npm"
new_fixture mise-none
touch "$P/package-lock.json"
expect "mise on PATH, no config: mise is not called" "$(install_log "$WORK/mise-bin")" \
    "npm ci --ignore-scripts --prefix ."
new_fixture mise
touch "$P/package-lock.json"
mkdir -p "$P/.config/mise"
touch "$P/.config/mise/config.toml"
expect "mise config: npm runs from the node mise pins" "$(install_log "$WORK/mise-bin")" "mise env -s bash
mise npm ci --ignore-scripts --prefix ."
new_fixture mise-linters
touch "$P/mise.toml"
expect "no lockfile: the fallback skips a linter mise provides" "$(install_log "$WORK/mise-bin" | tail -n 1)" \
    "mise npm install --ignore-scripts --no-save --no-package-lock --prefix . markdownlint-cli2"

MISE_STEP='(d.jobs.checks.steps.find((s) => (s.uses || "").startsWith("jdx/mise-action@")) || {})'
MISE_VERSION="$(sed -nE 's/^MISE_IMAGE="jdxcode\/mise:([0-9.]+)-debian@.*/\1/p' "$REPO_ROOT/.claude-plugin/lib/cpf-gitlab-variant.sh")"
for f in ci-base release; do
    order="$(yget "$GH/$f.yml" 'd.jobs.checks.steps.map((s) => (s.uses || s.name).split("@")[0]).join(" ")')"
    if [[ "$order" == *"actions/setup-node jdx/mise-action Install node linters"* ]]; then
        pass "$f.yml: mise after setup-node (its node comes first on PATH), before the install"
    else
        fail "$f.yml: step order: $order"
    fi
    expect "$f.yml: the mise version of the GitLab image" "$(yget "$GH/$f.yml" "$MISE_STEP.with.version")" "$MISE_VERSION"
    expect "$f.yml: the mise checksum of the Jenkinsfile (linux-x64)" "$(yget "$GH/$f.yml" "$MISE_STEP.with.sha256")" \
        "$(grep -A1 'arch=x64' "$JENKINS" | sed -nE 's/^ *sha=([0-9a-f]{64})$/\1/p')"
    # The condition is a bare expression: a braced one inside a block scalar
    # would make it a non-empty string, which is always true.
    cond="$(yget "$GH/$f.yml" "$MISE_STEP.if")"
    if [[ "$cond" == hashFiles\(* && "$cond" != *"{{"* ]]; then
        pass "$f.yml: the mise step depends on hashFiles"
    else
        fail "$f.yml: mise step condition: $cond"
    fi
    # The names in hashFiles are the runtime's list: each one alone makes
    # the runtime see a mise project.
    bad=""
    n=0
    while IFS= read -r pat; do
        [[ -n "$pat" && "$pat" != '!'* ]] || continue
        n=$((n + 1))
        new_fixture "hash"
        name="${pat//\*/go}"
        mkdir -p "$(dirname "$P/$name")"
        touch "$P/$name"
        [[ -n "$(CPF_PROJECT_ROOT="$P" bash -c '. "$1"; cpf_mise_configs' _ "$RUNTIME/lib/cpf-mise.sh")" ]] || bad+=" $pat"
        expected_names="$(tr -d ' \n' <<<"$cond")"
    done < <(grep -oE "'[^']+'" <<<"$cond" | tr -d "'")
    if [[ -z "$bad" && "$n" -eq 13 ]]; then
        pass "$f.yml: hashFiles names the $n config names the runtime knows"
    else
        fail "$f.yml: hashFiles has $n names; not known to the runtime:$bad (${expected_names:-})"
    fi
done
expect "release.yml: no cache in a workflow that publishes" "$(yget "$GH/release.yml" "$MISE_STEP.with.cache")" "false"
if grep -qF "mise_version=$MISE_VERSION" "$JENKINS"; then
    pass "Jenkinsfile: the same mise version"
else
    fail "Jenkinsfile does not install mise $MISE_VERSION"
fi

echo ""
echo "=== Jenkins: mise ==="
jenkins_sh "mise_version=" >"$WORK/jmise.sh"
# Stub download: curl writes a mise stub; sha256sum accepts or refuses.
JB="$WORK/jbin"
mkdir -p "$JB"
cat >"$JB/curl" <<EOF
#!/bin/sh
echo "curl \$*" >>"\$LOG"
while [ \$# -gt 0 ]; do [ "\$1" = -o ] && cp "$WORK/mise-bin/mise" "\$2"; shift; done
EOF
cat >"$JB/sha256sum" <<'EOF'
#!/bin/sh
read -r sum file
[ -f "$file" ] || exit 1
echo "$sum  $file" >>"$LOG"
exit "${SHA_RC:-0}"
EOF
cat >"$JB/uname" <<'EOF'
#!/bin/sh
[ "$1" = -m ] && echo x86_64 || echo Linux
EOF
chmod +x "$JB"/*
for t in git mv head cut; do ln -sf "$(type -P "$t")" "$WORK/sys/$t"; done
jenkins_mise() {
    local s=sh
    command -v dash >/dev/null 2>&1 && s=dash
    : >"$WORK/log"
    [[ -n "${KEEP_HOME:-}" ]] || rm -rf "$WORK/jhome"
    mkdir -p "$WORK/jhome"
    RC=0
    OUT="$(cd "$P" && env -i HOME="$WORK/jhome" LOG="$WORK/log" "$@" "$s" -xe "$WORK/jmise.sh" 2>&1)" || RC=$?
}
new_fixture jenkins-none
git init -q "$P"
jenkins_mise PATH="$JB:$STUBS:$WORK/sys"
if [[ "$RC" -eq 0 && ! -s "$WORK/log" && -f "$P/.git/cpf-ci-env" && ! -s "$P/.git/cpf-ci-env" ]]; then
    pass "no config: nothing is downloaded, the environment file is empty"
else
    fail "no config: rc $RC, log $(cat "$WORK/log"), $OUT"
fi
new_fixture jenkins-mise
git init -q "$P"
touch "$P/mise.toml"
jenkins_mise PATH="$JB:$STUBS:$WORK/sys"
if [[ "$RC" -eq 0 ]] && grep -q "mise-v$MISE_VERSION-linux-x64" "$WORK/log" \
    && grep -qE '^[0-9a-f]{64}  ' "$WORK/log" && grep -q '^mise trust \.$' "$WORK/log" \
    && grep -q '^mise install$' "$WORK/log"; then
    pass "config, no mise on the agent: the pinned mise is downloaded, checked, and used"
else
    fail "config, no mise on the agent: rc $RC, log $(cat "$WORK/log"), $OUT"
fi
got="$(cd "$P" && env -i PATH="$WORK/sys" sh -c '. .git/cpf-ci-env; command -v npm; command -v mise')"
if [[ "$got" == "$WORK/mise-node/npm"$'\n'"$WORK/jhome/"*"/mise" ]]; then
    pass "later stages load the environment: mise's node first, mise on PATH"
else
    fail "later stages: $got"
fi
KEEP_HOME=1 jenkins_mise PATH="$JB:$STUBS:$WORK/sys"
if [[ "$RC" -eq 0 ]] && ! grep -q '^curl' "$WORK/log" && grep -q '^mise install$' "$WORK/log"; then
    pass "a second build reuses the verified download"
else
    fail "a second build: rc $RC, log $(cat "$WORK/log")"
fi
jenkins_mise PATH="$JB:$STUBS:$WORK/sys" SHA_RC=1
if [[ "$RC" -ne 0 ]] && ! grep -q '^mise' "$WORK/log"; then
    pass "a wrong checksum stops the build before mise runs"
else
    fail "a wrong checksum: rc $RC, log $(cat "$WORK/log")"
fi
jenkins_mise PATH="$WORK/mise-bin:$JB:$STUBS:$WORK/sys"
if [[ "$RC" -eq 0 ]] && ! grep -q '^curl' "$WORK/log"; then
    pass "mise on the agent: no download"
else
    fail "mise on the agent: rc $RC, log $(cat "$WORK/log")"
fi
for want in 'verify.sh --boundary ci' 'pins.sh check' 'commit-check.sh --range' 'package-lock.json'; do
    if grep -q '\. \.git/cpf-ci-env' <<<"$(jenkins_sh "$want")"; then
        pass "Jenkinsfile: the '$want' step loads the mise environment"
    else
        fail "Jenkinsfile: the '$want' step does not load the mise environment"
    fi
done

echo ""
echo "=== uv: only with a uv.lock ==="
for t in git dirname awk cat; do ln -sf "$(type -P "$t")" "$WORK/sys/$t"; done
UVB="$WORK/uvbin"
mkdir -p "$UVB"
cat >"$UVB/uv" <<'EOF'
#!/bin/sh
echo "uv $*" >>"$LOG"
EOF
chmod +x "$UVB/uv"
yget "$GL" 'd.checks.before_script.flat().find((s) => s.includes("uv sync"))' >"$WORK/uv-gitlab.sh"
yget "$GL_MISE" 'd.checks.before_script.flat().find((s) => s.includes("uv sync"))' >"$WORK/uv-gitlab-mise.sh"
jenkins_sh "uv sync" >"$WORK/uv-jenkins.sh"
for f in ci-base release; do
    yget "$GH/$f.yml" 'd.jobs.checks.steps.find((s) => (s.run || "").includes("uv sync")).run' >"$WORK/uv-$f.sh"
done
uv_log() { # <script> <PATH prefix>
    : >"$WORK/log"
    RC=0
    OUT="$(cd "$P" && env -i HOME="$WORK/jhome" LOG="$WORK/log" SHA_RC="${SHA_RC:-0}" PATH="$2:$WORK/sys" sh -e "$WORK/$1.sh" 2>&1)" || RC=$?
    [[ "$RC" -eq 0 ]] || echo "rc $RC: $OUT"
    cat "$WORK/log"
}
new_fixture uv
mkdir "$P/svc"
touch "$P/uv.lock" "$P/svc/uv.lock" "$P/not-uv.lock"
git init -q "$P"
git -C "$P" add -A
new_fixture uv-names
mkdir "$P/café" "$P/a b"
touch "$P/café/uv.lock" "$P/a b/uv.lock"
git init -q "$P"
git -C "$P" add -A
# uv_lock <file>: linters in a group and an extra, others beside them.
uv_lock() {
    cat >"$1" <<'EOF'
version = 1

[[package]]
name = "app"
source = { virtual = "." }

[package.optional-dependencies]
docs = [
    { name = "sphinx" },
]
test = [
    { name = "pytest" },
]

[package.dev-dependencies]
lint = [
    { name = "mypy" },
    { name = "ruff" },
]
notebook = [
    { name = "jupyter" },
]
EOF
}
new_fixture uv-groups
mkdir "$P/svc"
uv_lock "$P/uv.lock"
{
    echo 'conflicts = [[{ package = "app", extra = "docs" }, { package = "app", extra = "test" }]]'
    cat "$P/uv.lock"
} >"$P/svc/uv.lock"
git init -q "$P"
git -C "$P" add -A
new_fixture nouv
touch "$P/not-uv.lock"
git init -q "$P"
git -C "$P" add -A
for f in gitlab gitlab-mise jenkins ci-base release; do
    P="$WORK/fx/uv"
    expect "$f: every uv project is synced from its lockfile" "$(uv_log "uv-$f" "$UVB" | sort)" \
        "uv sync --frozen --project .
uv sync --frozen --project svc"
    P="$WORK/fx/uv-names"
    expect "$f: non-ASCII directory and one with a space" "$(uv_log "uv-$f" "$UVB" | LC_ALL=C sort)" \
        "uv sync --frozen --project a b
uv sync --frozen --project café"
    P="$WORK/fx/uv-groups"
    expect "$f: extras and groups with a linter are installed, none where the lock declares conflicts" \
        "$(uv_log "uv-$f" "$UVB" | LC_ALL=C sort)" \
        "uv sync --frozen --extra test --group lint --project .
uv sync --frozen --project svc"
    # The runtime chooses the flags: the same ones as for a local sync, and
    # none with an older runtime the project has kept.
    expect "$f: the flags of pins.sh ensure" "$(uv_log "uv-$f" "$UVB" | sed -n 's/^uv sync --frozen \(.*\) --project [.]$/\1/p')" \
        "$(CPF_PROJECT_ROOT="$P" bash -c '. "$1/lib/cpf-tools.sh"; . "$1/lib/cpf-toolchain.sh"; cpf_toolchain_init; cpf_toolchain_step_cmd uv' _ "$P/.cpf/runtime" \
            | sed 's/^uv sync --frozen --inexact //')"
    mv "$P/.cpf/runtime/lib/cpf-toolchain.sh" "$WORK/toolchain.kept"
    expect "$f: a runtime without the function still syncs" "$(uv_log "uv-$f" "$UVB" | LC_ALL=C sort)" \
        "uv sync --frozen --project .
uv sync --frozen --project svc"
    mv "$WORK/toolchain.kept" "$P/.cpf/runtime/lib/cpf-toolchain.sh"
    P="$WORK/fx/nouv"
    expect "$f: no uv.lock, uv is neither run nor installed" "$(uv_log "uv-$f" "$JB:$UVB")" ""
done
P="$WORK/fx/uv"
for f in gitlab jenkins; do
    OUT="$(SHA_RC=1 uv_log "uv-$f" "$JB")"
    if grep -q 'curl .*releases/download/0\.14\.0/uv-x86_64-unknown-linux-gnu.tar.gz' <<<"$OUT" \
        && grep -q '^rc 1:' <<<"$OUT" && ! grep -q 'tar\b.*not found' <<<"$OUT"; then
        pass "$f: no uv: a pinned one is downloaded; a wrong checksum stops the job before it is unpacked"
    else
        fail "$f: uv download: $OUT"
    fi
done
yget "$GH/ci-base.yml" 'd.jobs.checks.steps.find((s) => s.id === "uv").run' >"$WORK/uv-look.sh"
expect "release.yml: the same uv lookup" "$(yget "$GH/release.yml" 'd.jobs.checks.steps.find((s) => s.id === "uv").run')" "$(cat "$WORK/uv-look.sh")"
uv_look() { # [PATH prefix]
    : >"$WORK/gh-out"
    (cd "$P" && env -i MISE_HAS=uv LOG="$WORK/log" GITHUB_OUTPUT="$WORK/gh-out" PATH="${1:+$1:}$WORK/sys" bash -e "$WORK/uv-look.sh") >/dev/null 2>&1 || echo "failed"
    tr '\n' ' ' <"$WORK/gh-out"
}
expect "GitHub: uv.lock, no mise uv: the action installs the pinned uv" "$(uv_look)" "sync=true install=true version=0.14.0 "
expect "GitHub: uv from mise: the action does not run" "$(uv_look "$WORK/mise-bin")" "sync=true version=0.14.0 "
printf '[tool.black]\nrequired-version = "25"\n' >"$P/pyproject.toml"
expect "GitHub: another tool's required-version is not uv's" "$(uv_look)" "sync=true install=true version=0.14.0 "
printf '[tool.uv]\nrequired-version = "==0.9.1"\n' >>"$P/pyproject.toml"
expect "GitHub: the uv version the project requires" "$(uv_look)" "sync=true install=true "
P="$WORK/fx/nouv"
expect "GitHub: no uv.lock: neither step runs" "$(uv_look)" "version=0.14.0 "

echo ""
echo "=== GitLab, mise base: a mise config without what the job needs ==="
yget "$GL_MISE" 'd.checks.before_script.flat().find((s) => s.includes("does not provide"))' >"$WORK/need.sh"
expect "it runs right after the mise setup" \
    "$(yget "$GL_MISE" 'd.checks.before_script.flat().findIndex((s) => s.includes("does not provide"))')" \
    "$(yget "$GL_MISE" 'd[".cpf-mise"].before_script.length')"
expect "the default base, which installs them, does not have it" \
    "$(yget "$SCAFFOLD/gitlab/ci/gitlab/gitlab-ci-base.yml" 'd.checks.before_script.flat().filter((s) => s.includes("does not provide")).length')" 0
mkdir -p "$WORK/need-git" "$WORK/need-tools" "$WORK/need/apps/a"
ln -s "$(command -v git)" "$WORK/need-git/git"
for t in node jq uv; do printf '#!/bin/sh\n' >"$WORK/need-tools/$t"; done
chmod +x "$WORK"/need-tools/*
git init -q "$WORK/need"
# needs <label> <tools that are there> <what the message names, or ->
needs() {
    local t rc=0 out got
    rm -rf "$WORK/need-bin"
    cp -R "$WORK/need-git" "$WORK/need-bin"
    for t in $2; do cp "$WORK/need-tools/$t" "$WORK/need-bin/"; done
    out="$(cd "$WORK/need" && env -i PATH="$WORK/need-bin" "$BASH" -eo pipefail "$WORK/need.sh" 2>&1)" || rc=$?
    got="$(sed -n "s/^cpf: the project's mise config does not provide: \\([a-z ]*\\)[.] Add each.*mise.toml.*/\\1/p" <<<"$out")"
    [[ "$rc" -eq 0 && -z "$out" ]] && got=-
    [[ "$rc" -eq 1 || "$got" == - ]] || got="rc $rc: $out"
    expect "$1" "$got" "$3"
}
needs "node and jq are there" "node jq" -
needs "no jq: the job fails and names the configuration" node jq
needs "neither" "" "node jq"
touch "$WORK/need/apps/a/uv.lock"
git -C "$WORK/need" add -A
needs "a uv.lock and no uv" "node jq" uv
needs "a uv.lock and uv" "node jq uv" -

echo ""
echo "=== GitLab: results, and what a failure does to the summary ==="
for f in "$SCAFFOLD"/gitlab/ci/gitlab/*.yml "$SCAFFOLD"/gitlab-current/ci/gitlab/*.yml; do
    n="${f#"$SCAFFOLD"/}"
    expect "$n: JSON and JUnit can be downloaded" "$(yget "$f" 'd.checks.artifacts.paths.join() + " " + d.checks.artifacts.when')" \
        "cpf-verify-report.json,cpf-verify-junit.xml always"
    # A summary that always runs would be green although a job that the
    # project added to its needs: failed.
    expect "$n: the summary runs on success only" "$(yget "$f" '[d.summary.when || "on_success", ...d.summary.rules.map((x) => x.when || "on_success")].filter((x) => x !== "on_success").length')" 0
    # It would replace or join the project's own workflow:, and cancel
    # interruptible jobs of the project on the default branch.
    expect "$n: no workflow:" "$(yget "$f" 'typeof d.workflow')" undefined
    if grep -qi 'require only' "$f"; then fail "$n: says that GitLab can require one job"; else pass "$n: does not say that GitLab can require one job"; fi
done
# shellcheck disable=SC2016  # Markdown
if grep -q 'GitLab skips `summary`' <<<"$(tr '\n' ' ' <"$SCAFFOLD/gitlab/ci/gitlab/gitlab-ci-guide.md")"; then
    pass "the guide says that summary is skipped after a failure"
else
    fail "the guide does not say that summary is skipped after a failure"
fi

echo ""
echo "=== commit standards see every commit ==="
# A branch of 25 commits whose first one is invalid, checked by the script
# each template runs, in the clone the platform would make.
ORIGIN="$WORK/origin"
git init -q -b main "$ORIGIN"
mkdir -p "$ORIGIN/.cpf"
cp -R "$RUNTIME" "$ORIGIN/.cpf/runtime"
git -C "$ORIGIN" add -A
git -C "$ORIGIN" commit -q -m "chore: base"
git -C "$ORIGIN" switch -q -c 'feat/long'
git -C "$ORIGIN" commit -q --allow-empty -m "Added stuff"
for i in $(seq 2 25); do git -C "$ORIGIN" commit -q --allow-empty -m "feat: step $i"; done
git -C "$ORIGIN" branch 'feat/good' main
git -C "$ORIGIN" switch -q 'feat/good'
git -C "$ORIGIN" commit -q --allow-empty -m "feat: good"
git -C "$ORIGIN" switch -q -c feat/queue main
git -C "$ORIGIN" commit -q --allow-empty -m "feat: add a thing whose title uses all of the sixty-five columns (#1234)"
git -C "$ORIGIN" merge -q --no-ff -m "Merge pull request #12 from a/feat-good" feat/good
git -C "$ORIGIN" switch -q feat/good
# GitLab. A fork's merge request pipeline runs in the fork: origin is the
# fork there, and only the SHAs GitLab passes say what the merge request adds.
FORK="$WORK/fork"
git init -q -b main "$FORK"
git -C "$FORK" fetch -q "$ORIGIN" main:refs/cpf/x
git -C "$FORK" reset -q --hard refs/cpf/x
# The parent moves on, with a commit that no longer meets the rules; the
# fork's main stays behind.
git -C "$ORIGIN" switch -q main
git -C "$ORIGIN" commit -q --allow-empty -m "Legacy import, before the rules"
git -C "$ORIGIN" switch -q feat/good
PARENT_NEW="$(git -C "$ORIGIN" rev-parse main)"
git -C "$FORK" fetch -q "$ORIGIN" main:from-new-main
git -C "$FORK" switch -q from-new-main
git -C "$FORK" commit -q --allow-empty -m "feat: from the parent's newest commit"
git -C "$FORK" switch -q -c own-main main
git -C "$FORK" commit -q --allow-empty -m "Awesome stuff WIP"
git -C "$FORK" switch -q main
git -C "$FORK" merge -q own-main
# The parent, as in a merged results pipeline: GitLab's merge commit, with a
# subject from the project's own template, on the target's newest commit.
MERGED="$WORK/merged"
git clone -q "file://$ORIGIN" "$MERGED"
for b in good long; do
    git -C "$MERGED" switch -q --detach origin/main
    git -C "$MERGED" merge -q --no-ff -m "Integrate feat/$b (!7)" "origin/feat/$b"
    git -C "$MERGED" branch "result-$b"
done
# A merge train that rebases: the train holds copies of the commits only.
git -C "$ORIGIN" update-ref refs/merge-requests/7/head feat/good
git -C "$ORIGIN" update-ref refs/merge-requests/8/head feat/long
TRAIN="$WORK/train"
git clone -q --single-branch --branch main "file://$ORIGIN" "$TRAIN"
git -C "$TRAIN" commit -q --allow-empty -m "Another merge request of the train, squashed"
gl_commits() { # <clone> <shell> [variables...]: RC, OUT
    local dir="$1" shell="$2"
    shift 2
    RC=0
    # shellcheck disable=SC2086  # a shell and its options
    OUT="$(cd "$dir" && env CI_PROJECT_ID=1 CI_MERGE_REQUEST_PROJECT_ID=1 CI_MERGE_REQUEST_IID=7 \
        CI_MERGE_REQUEST_PROJECT_URL="file://$ORIGIN-gone" \
        CI_MERGE_REQUEST_TARGET_BRANCH_NAME=main CI_MERGE_REQUEST_TITLE="feat: x" \
        "$@" $shell "$WORK/gl-commits.sh" 2>&1)" || RC=$?
}
gl_expect() { # <label> <pass|text of the failure>
    if [[ "$2" == pass ]]; then
        if [[ "$RC" -eq 0 ]]; then pass "$1"; else fail "$1: rc $RC, $OUT"; fi
    elif [[ "$RC" -ne 0 ]] && grep -qF -- "$2" <<<"$OUT"; then
        pass "$1"
    else
        fail "$1: rc $RC, $OUT"
    fi
}
BASE_SHA="$(git -C "$ORIGIN" merge-base main feat/good)"
GLSH=("bash -eo pipefail" "sh -e")
command -v dash >/dev/null 2>&1 && GLSH+=("dash -e")
command -v busybox >/dev/null 2>&1 && GLSH+=("busybox sh -e")
BADC="conventional commit format"
for g in "$GL" "$GL_MISE"; do
    n="${g##*/}"
    expect "$n: commit-standards clones the full history" "$(yget "$g" 'd["commit-standards"].variables.GIT_DEPTH')" "0"
    yget "$g" 'd["commit-standards"].script.flat().filter((s) => !s.startsWith("apk ")).join("\n")' >"$WORK/gl-commits.sh"
    # The mise base has the same script: one shell is enough there.
    [[ "$g" == "$GL" ]] || GLSH=("sh -e")
    for s in "${GLSH[@]}"; do
        for b in long good; do
            rm -rf "$WORK/clone"
            # The source branch only, no remote-tracking target.
            git clone -q --single-branch --branch "feat/$b" "file://$ORIGIN" "$WORK/clone"
            git -C "$WORK/clone" config --unset-all remote.origin.fetch
            gl_commits "$WORK/clone" "$s" CI_MERGE_REQUEST_DIFF_BASE_SHA="$BASE_SHA"
            if [[ "$b" == long ]]; then
                gl_expect "$n ($s): the invalid first of 25 commits fails" "$BADC"
            else
                gl_expect "$n ($s): a valid branch passes" pass
            fi
        done
        # Forks: CI_PROJECT_ID is the fork, the parent cannot be read.
        for b in main from-new-main; do
            rm -rf "$WORK/clone"
            git clone -q --branch "$b" "file://$FORK" "$WORK/clone"
            [[ "$b" == main ]] && base="$BASE_SHA" || base="$PARENT_NEW"
            gl_commits "$WORK/clone" "$s" CI_PROJECT_ID=2 CI_MERGE_REQUEST_DIFF_BASE_SHA="$base"
            if [[ "$b" == main ]]; then
                gl_expect "$n ($s): a merge request from a fork's own main is judged" "$BADC"
            else
                gl_expect "$n ($s): a fork with an old main: the parent's own commits are not judged" pass
            fi
        done
        git -C "$WORK/clone" remote set-url origin "file://$WORK/gone"
        git -C "$WORK/clone" update-ref -d refs/remotes/origin/main
        gl_commits "$WORK/clone" "$s" CI_PROJECT_ID=2 CI_MERGE_REQUEST_DIFF_BASE_SHA="$PARENT_NEW"
        gl_expect "$n ($s): a fork without the target branch needs none" pass
        for b in good long; do
            git -C "$MERGED" switch -q "result-$b"
            gl_commits "$MERGED" "$s" CI_MERGE_REQUEST_DIFF_BASE_SHA="$BASE_SHA" \
                CI_MERGE_REQUEST_SOURCE_BRANCH_SHA="$(git -C "$ORIGIN" rev-parse "feat/$b")"
            if [[ "$b" == good ]]; then
                gl_expect "$n ($s): merged results: GitLab's merge commit and the target's commits are not judged" pass
            else
                gl_expect "$n ($s): merged results: the author's commits are judged" "$BADC"
            fi
            git -C "$TRAIN" update-ref -d refs/cpf/head
            iid=7
            [[ "$b" == long ]] && iid=8
            gl_commits "$TRAIN" "$s" CI_MERGE_REQUEST_IID="$iid" CI_MERGE_REQUEST_DIFF_BASE_SHA="$BASE_SHA" \
                CI_MERGE_REQUEST_SOURCE_BRANCH_SHA="$(git -C "$ORIGIN" rev-parse "feat/$b")"
            if [[ "$b" == good ]]; then
                gl_expect "$n ($s): a train of rebased copies: the source branch is fetched and judged" pass
            else
                gl_expect "$n ($s): a train of rebased copies: an invalid source commit fails" "$BADC"
            fi
        done
        git -C "$TRAIN" update-ref -d refs/cpf/head
        gl_commits "$TRAIN" "$s" CI_MERGE_REQUEST_IID=99 CI_MERGE_REQUEST_DIFF_BASE_SHA="$BASE_SHA" \
            CI_MERGE_REQUEST_SOURCE_BRANCH_SHA="$(git -C "$ORIGIN" rev-parse feat/queue)"
        gl_expect "$n ($s): a source branch that cannot be fetched fails" "were not checked"
        # No diff base: the target branch of the merge request's own project.
        rm -rf "$WORK/clone"
        git clone -q --single-branch --branch feat/long "file://$ORIGIN" "$WORK/clone"
        gl_commits "$WORK/clone" "$s"
        gl_expect "$n ($s): no diff base: compared with the target branch" "$BADC"
        rm -rf "$WORK/clone"
        git clone -q "file://$FORK" "$WORK/clone"
        gl_commits "$WORK/clone" "$s" CI_PROJECT_ID=2
        gl_expect "$n ($s): no diff base and an unreadable parent: fails" "were not checked"
        ln -s "$ORIGIN" "$ORIGIN.git" 2>/dev/null || true
        gl_commits "$WORK/clone" "$s" CI_PROJECT_ID=2 CI_MERGE_REQUEST_PROJECT_URL="file://$ORIGIN"
        rm "$ORIGIN.git"
        gl_expect "$n ($s): no diff base in a fork: compared with the parent, not with the fork" "$BADC"
        rm -rf "$WORK/clone"
        git clone -q --depth 3 --branch feat/long "file://$ORIGIN" "$WORK/clone"
        gl_commits "$WORK/clone" "$s" CI_MERGE_REQUEST_DIFF_BASE_SHA="$BASE_SHA"
        gl_expect "$n ($s): a shallow clone fails and names GIT_DEPTH" "GIT_DEPTH"
    done
done
jenkins_sh "commit-check.sh --range" >"$WORK/j-commits.sh"
jenkins_commits() {
    RC=0
    OUT="$(cd "$WORK/clone" && CHANGE_TARGET="$1" CHANGE_TITLE="feat: x" sh -e "$WORK/j-commits.sh" 2>&1)" || RC=$?
}
rm -rf "$WORK/clone"
git clone -q --single-branch --branch "feat/good" "file://$ORIGIN" "$WORK/clone"
jenkins_commits main
expect "Jenkins: the stage fetches the target branch itself" "$RC" 0
git -C "$WORK/clone" remote set-url origin "file://$WORK/gone"
jenkins_commits main
expect "Jenkins: no access to the remote, the checkout's target branch is used" "$RC" 0
git -C "$WORK/clone" update-ref -d refs/remotes/origin/main
jenkins_commits main
if [[ "$RC" -ne 0 ]]; then pass "Jenkins: no target branch at all fails"; else fail "Jenkins: no target branch passes: $OUT"; fi
rm -rf "$WORK/clone"
git clone -q --single-branch --branch "feat/long" "file://$ORIGIN" "$WORK/clone"
jenkins_commits main
if [[ "$RC" -ne 0 ]]; then pass "Jenkins: the invalid first of 25 commits fails"; else fail "Jenkins: 25 commits pass"; fi
# Bitbucket Cloud builds a fork's pull request in a clone of the fork.
mkdir -p "$WORK/bb/team" "$WORK/bb/dev"
git clone -q --bare "$ORIGIN" "$WORK/bb/team/app.git"
git clone -q --bare "$FORK" "$WORK/bb/dev/app.git"
bb() { # <fork name> <branch> [upstream]: RC, OUT
    rm -rf "$WORK/clone"
    git clone -q --branch "$2" "file://$WORK/bb/dev/app.git" "$WORK/clone"
    [[ -z "${3:-}" ]] || git -C "$WORK/clone" remote add upstream "$3"
    RC=0
    OUT="$(cd "$WORK/clone" && CHANGE_FORK="$1" CHANGE_TARGET=main CHANGE_TITLE="feat: x" \
        CHANGE_URL="file://$WORK/bb/team/app/pull-requests/5" sh -e "$WORK/j-commits.sh" 2>&1)" || RC=$?
}
for f in dev Dev dev/app; do
    bb "$f" main
    gl_expect "Jenkins: origin is the fork ($f): a pull request from its own main is judged" "$BADC"
done
bb dev from-new-main
gl_expect "Jenkins: origin is the fork: the target's own commits are not judged" pass
bb dev main "file://$WORK/bb/team/app.git"
gl_expect "Jenkins: origin is the fork: the upstream remote of the merge strategy" "$BADC"
mv "$WORK/bb/team" "$WORK/bb/private"
bb dev main
gl_expect "Jenkins: origin is the fork and the target cannot be read: fails" "Cannot fetch main"
# GitHub and GitLab branch sources clone the target; the fork is only a name.
rm -rf "$WORK/clone"
git clone -q --branch feat/good "file://$ORIGIN" "$WORK/clone"
RC=0
OUT="$(cd "$WORK/clone" && CHANGE_FORK=dev CHANGE_TARGET=main CHANGE_TITLE="feat: x" sh -e "$WORK/j-commits.sh" 2>&1)" || RC=$?
gl_expect "Jenkins: a fork's pull request in a clone of the target passes" pass
COMMIT_STEP='.steps.find((s) => /^Validate commits/.test(s.name || ""))'
for spec in "$GH/ci-base.yml commit-standards" "$OWN_CI commit-standards" "$GH_COMMITS validate"; do
    f="${spec% *}"
    j="${spec##* }"
    n="${f#"$REPO_ROOT"/}"
    expect "$n: checks out the full history" \
        "$(yget "$f" "d.jobs['$j'].steps.find((s) => (s.uses || '').startsWith('actions/checkout@')).with['fetch-depth']")" "0"
    yget "$f" "d.jobs['$j']$COMMIT_STEP.run" >"$WORK/gh-commits.sh"
    long="$(printf 'build: bump a-long-dependency-name from 10.11.12 to 10.11.13 in the g%.0s' 1)"
    gh_commits() { # <base> <head> <author> <title> [event] [ref]
        RC=0
        OUT="$(cd "${GH_CLONE:-$ORIGIN}" && EVENT="${5:-pull_request}" REF="${6:-}" DEFAULT_BRANCH=main \
            QUEUE_BASE="${QUEUE_BASE:-}" QUEUE_HEAD="${QUEUE_HEAD:-}" BASE="$1" HEAD="$2" AUTHOR="$3" TITLE="$4" PR_NUMBER=62 \
            bash -e "$WORK/gh-commits.sh" 2>&1)" || RC=$?
    }
    gh_commits main feat/good someone "feat: x"
    expect "$n: a valid PR passes" "$RC" 0
    gh_commits main feat/long someone "feat: x"
    if [[ "$RC" -ne 0 ]]; then pass "$n: an invalid commit fails"; else fail "$n: an invalid commit passes"; fi
    gh_commits main feat/good someone "$long"
    if [[ "$RC" -ne 0 ]]; then pass "$n: an over-long title fails"; else fail "$n: an over-long title passes"; fi
    gh_commits main feat/good 'dependabot[bot]' "$long"
    expect "$n: an over-long Dependabot title only warns" "$RC" 0
    gh_commits "" feat/good someone "feat: x"
    if [[ "$RC" -ne 0 ]]; then pass "$n: a head without a base fails"; else fail "$n: a head without a base passes"; fi
    # The standalone workflow runs only for pull requests.
    [[ "$f" != "$GH_COMMITS" ]] || continue
    # Runs without a pull request, in the clone actions/checkout makes with
    # fetch-depth 0: every branch as origin/<name>, a detached HEAD.
    for b in good long; do
        rm -rf "$WORK/clone"
        git clone -q "file://$ORIGIN" "$WORK/clone"
        git -C "$WORK/clone" checkout -q --detach "origin/feat/$b"
        for ev in workflow_dispatch push; do
            GH_CLONE="$WORK/clone" gh_commits "" "" "" "" "$ev" "refs/heads/feat/$b"
            if [[ "$b" == good ]]; then
                expect "$n: $ev on a branch with valid commits" "$RC" 0
            elif [[ "$RC" -ne 0 ]] && grep -q 'conventional commit format' <<<"$OUT"; then
                pass "$n: $ev on a branch with an invalid commit fails"
            else
                fail "$n: $ev on a branch with an invalid commit: rc $RC, $OUT"
            fi
        done
    done
    for ev in workflow_dispatch push schedule; do
        GH_CLONE="$WORK/clone" gh_commits "" "" "" "" "$ev" refs/heads/main
        expect "$n: $ev on the default branch has nothing to compare" "$RC" 0
    done
    git -C "$WORK/clone" update-ref -d refs/remotes/origin/main
    GH_CLONE="$WORK/clone" gh_commits "" "" "" "" workflow_dispatch refs/heads/feat/good
    if [[ "$RC" -ne 0 ]]; then pass "$n: a manual run that cannot compare fails"; else fail "$n: a manual run that cannot compare passes"; fi
    # A merge group: squash commits with their PR number, no title.
    QUEUE_BASE=main QUEUE_HEAD=feat/queue gh_commits "" "" "" "" merge_group refs/heads/gh-readonly-queue/main/pr-1
    expect "$n: a merge group with squash and merge commits passes" "$RC" 0
    QUEUE_BASE=main QUEUE_HEAD=feat/long gh_commits "" "" "" "" merge_group refs/heads/gh-readonly-queue/main/pr-1
    if [[ "$RC" -ne 0 ]]; then pass "$n: a merge group with an invalid commit fails"; else fail "$n: a merge group with an invalid commit passes"; fi
    # shellcheck disable=SC2016  # characters to delete
    expect "$n: base and head come from the pull request or the merge group" \
        "$(yget "$f" "((e) => [e.BASE, e.HEAD, e.QUEUE_BASE, e.QUEUE_HEAD].join())(d.jobs['$j']$COMMIT_STEP.env)" | tr -d '${} ')" \
        "github.event.pull_request.base.sha,github.event.pull_request.head.sha,github.event.merge_group.base_sha,github.event.merge_group.head_sha"
done

echo ""
echo "=== the summary job accepts only success ==="
# summary <file> <env...>: exit code of the summary script.
summary() {
    local f="$1"
    shift
    yget "$f" 'd.jobs.summary.steps[0].run' >"$WORK/summary.sh"
    env "$@" bash -e "$WORK/summary.sh" >/dev/null 2>&1 && echo pass || echo fail
}
B="$GH/ci-base.yml"
expect "ci-base: all success" "$(summary "$B" CHECKS=success COMMITS=success)" pass
for r in skipped cancelled failure ""; do
    expect "ci-base: checks '$r'" "$(summary "$B" CHECKS="$r" COMMITS=success)" fail
    expect "ci-base: commit-standards '$r'" "$(summary "$B" CHECKS=success COMMITS="$r")" fail
done
O=(LINT=success TESTS=success PLUGIN=success)
expect "own ci.yml: all success" "$(summary "$OWN_CI" "${O[@]}" COMMITS=success)" pass
for r in skipped cancelled failure ""; do
    # EVENT: an older version of the script let a push skip the commit check.
    expect "own ci.yml: commit-standards '$r'" "$(summary "$OWN_CI" EVENT=workflow_dispatch "${O[@]}" COMMITS="$r")" fail
    expect "own ci.yml: tests '$r'" "$(summary "$OWN_CI" "${O[@]}" TESTS="$r" COMMITS=success)" fail
done
for f in "$B" "$OWN_CI"; do
    expect "${f#"$REPO_ROOT"/}: no job the summary needs has a condition" \
        "$(yget "$f" 'd.jobs.summary.needs.filter((j) => d.jobs[j].if !== undefined).join()')" ""
done
for f in "$B" "$OWN_CI"; do
    expect "${f#"$REPO_ROOT"/}: summary needs every other job and always runs" \
        "$(yget "$f" 'JSON.stringify([Object.keys(d.jobs).filter((j) => j !== "summary").sort().join(), d.jobs.summary.if])')" \
        "$(yget "$f" 'JSON.stringify([d.jobs.summary.needs.slice().sort().join(), "always()"])')"
    expect "${f#"$REPO_ROOT"/}: summary reads the result of every job it needs" \
        "$(yget "$f" 'Object.values(d.jobs.summary.steps[0].env).filter((v) => v.includes("needs.")).map((v) => v.replace(/[^a-z.-]|needs\.|\.result/g, "")).sort().join()')" \
        "$(yget "$f" 'd.jobs.summary.needs.slice().sort().join()')"
done

echo ""
echo "=== this repository's CI runs every test suite ==="
SUITE_RUNS="$(yget "$OWN_CI" 'd.jobs.tests.steps.map((s) => s.run || "").join("\n")')"
missing=""
for f in "$REPO_ROOT"/scripts/test-*.sh; do
    grep -qxF "bash scripts/${f##*/}" <<<"$SUITE_RUNS" || missing+=" ${f##*/}"
done
if [[ -z "$missing" ]]; then
    pass "every scripts/test-*.sh has a step in the tests job"
else
    fail "suites without a step in .github/workflows/ci.yml:$missing"
fi
gone=""
while IFS= read -r f; do
    [[ -z "$f" || -f "$REPO_ROOT/$f" ]] || gone+=" $f"
done < <(sed -nE 's/^bash (scripts\/[^ ]+[.]sh).*/\1/p' <<<"$SUITE_RUNS")
if [[ -z "$gone" ]]; then pass "every script the tests job runs exists"; else fail "ci.yml runs missing scripts:$gone"; fi

echo ""
echo "=== workflow rules ==="
WORKFLOWS=("$GH"/*.yml "$GH_COMMITS" "$REPO_ROOT"/.github/workflows/*.yml)
for f in "${WORKFLOWS[@]}"; do
    n="${f#"$REPO_ROOT"/}"
    # Commented examples count: people uncomment them.
    bad="$(grep -nE '^[[:space:]#-]*uses:' "$f" | grep -vE 'uses: (\./|[A-Za-z0-9_./-]+@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+$)' || true)"
    if [[ -z "$bad" ]]; then pass "$n: actions pinned by commit SHA with a version comment"; else fail "$n: unpinned action: $bad"; fi
    # A PR title or branch name inside a script is code; it goes through env.
    bad="$(yget "$f" 'Object.entries(d.jobs).flatMap(([j, v]) => (v.steps || []).filter((s) => (s.run || "").includes("{{")).map((s) => j + "/" + s.name)).join()')"
    if [[ -z "$bad" ]]; then pass "$n: no expression inside a run script"; else fail "$n: expression inside run: $bad"; fi
    bad="$(yget "$f" 'Object.entries(d.permissions || {none: "write"}).filter(([k, v]) => v !== "read" && k !== "security-events").map(([k]) => k).join()')"
    if [[ -z "$bad" ]]; then pass "$n: top-level permissions are read-only"; else fail "$n: top-level write permissions: $bad"; fi
done
# One pin per action across all workflows.
dups="$(grep -hoE '[A-Za-z0-9_./-]+@[0-9a-f]{40} # v[0-9.]+' "${WORKFLOWS[@]}" | sort -u \
    | sed -E 's#^github/codeql-action/[a-z]+#github/codeql-action#' | sort -u | cut -d@ -f1 | sort | uniq -d)"
if [[ -z "$dups" ]]; then pass "each action has one pin"; else fail "actions pinned to different commits: $dups"; fi
for f in "${GH}"/{ci-base,release,codeql}.yml "$GH_COMMITS"; do
    bad="$(yget "$f" 'Object.values(d.jobs).map((j) => j["runs-on"]).filter((r) => r && r !== "ubuntu-26.04").join()')"
    if [[ -z "$bad" ]]; then pass "${f##*/}: pinned runner image"; else fail "${f##*/}: runner $bad"; fi
done
for f in "$GH/ci.yml" "$OWN_CI"; do
    n="${f#"$REPO_ROOT"/}"
    expect "$n: runs for a merge queue" "$(yget "$f" '"merge_group" in d.on')" true
    # shellcheck disable=SC2016  # GitHub expressions, not shell
    expect "$n: a group per PR, and one per run for everything else" "$(yget "$f" 'd.concurrency.group')" \
        'ci-${{ github.event.pull_request.number || github.run_id }}'
    # shellcheck disable=SC2016
    expect "$n: only superseded PR runs are cancelled" "$(yget "$f" 'd.concurrency["cancel-in-progress"]')" \
        '${{ github.event_name == '"'pull_request'"' }}'
done
expect "release.yml: only the release job can write" \
    "$(yget "$GH/release.yml" 'JSON.stringify([d.jobs.checks.permissions, Object.keys(d.jobs.release.permissions).sort().join()])')" \
    '[null,"attestations,contents,id-token"]'

echo ""
echo "=== the pin scan finds nothing in the templates ==="
# In a project that pins its linters; without pins the marked fallback
# lines are reported on purpose.
new_fixture scan
echo "shellcheck 0.12.0" >"$P/.tool-versions"
cp -R "$SCAFFOLD/github/." "$SCAFFOLD/gitlab/." "$P/"
cp "$JENKINS" "$P/Jenkinsfile"
git init -q "$P"
bad="$(cd "$P" && CLAUDE_PROJECT_DIR="$P" bash .cpf/runtime/pins.sh report --json 2>/dev/null \
    | jq -r '.findings[] | select(.subject | test("[.]yml|Jenkinsfile")) | .subject + ": " + .message')" || bad="pins.sh failed"
if [[ -z "$bad" ]]; then pass "pins.sh reports no install around the pins"; else fail "pins.sh reports the templates: $bad"; fi

echo ""
echo "=== the node version comes from the project ==="
yget "$GH/ci-base.yml" 'd.jobs.checks.steps.find((s) => s.id === "node").run' >"$WORK/node.sh"
expect "release.yml: the same node version step" \
    "$(yget "$GH/release.yml" 'd.jobs.checks.steps.find((s) => s.id === "node").run')" "$(cat "$WORK/node.sh")"
node_version() {
    : >"$WORK/gh-out"
    (cd "$P" && GITHUB_OUTPUT="$WORK/gh-out" bash -e "$WORK/node.sh" >/dev/null) && cat "$WORK/gh-out"
}
NODE_PIN="$(sed -nE 's/^  image: node:([0-9.]+)-slim@.*/\1/p' "$GL" | sort -u)"
# With "packageManager": "npm@..." setup-node caches by itself, and then
# fails when the project root has no lockfile.
for f in ci-base release; do
    expect "$f.yml: setup-node's automatic cache is off" \
        "$(yget "$GH/$f.yml" 'd.jobs.checks.steps.find((s) => (s.uses || "").startsWith("actions/setup-node@")).with["package-manager-cache"]')" false
done
new_fixture node
expect "no version file: the node version of the GitLab image" "$(node_version)" "version=$NODE_PIN"
echo "nodejs 20.11.1" >"$P/.tool-versions"
expect ".tool-versions with nodejs" "$(node_version)" "file=.tool-versions"
echo "shellcheck 0.12.0" >"$P/.tool-versions"
expect ".tool-versions without node" "$(node_version)" "version=$NODE_PIN"
echo 20 >"$P/.node-version"
expect ".node-version" "$(node_version)" "file=.node-version"
echo 22.1.0 >"$P/.nvmrc"
expect ".nvmrc" "$(node_version)" "file=.nvmrc"
mkdir "$P/web"
echo 24 >"$P/web/.nvmrc"
echo '{"node": {"root": "web"}}' >"$P/.cpf/policy.json"
expect "the node root's file comes first" "$(node_version)" "file=web/.nvmrc"

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
