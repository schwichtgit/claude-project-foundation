# Jenkins Pipeline Guide

`/cpf:specforge init` projects a declarative `Jenkinsfile` at the
project root. It runs the same checks as the GitHub and GitLab
templates through the cpf checks runtime in `.cpf/runtime/`, the same
code as the Claude Code Stop hook and the git pre-commit hook. The
files each linter covers come from `.cpf/policy.json`; tool versions
come from the project's lockfile (prettier, markdownlint-cli2),
`.tool-versions` (shellcheck), and an optional mise config. At the CI
boundary a linter the policy needs but cannot be found fails the build
instead of being skipped.

## Stages

| Stage             | Runs                                         | Does                                                                                                                                                                       |
| ----------------- | -------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Install           | Always                                       | `apt-get` for `jq`/`curl`/`xz`/`shellcheck` if missing; `mise install` with a mise config; the node linters (unpinned `prettier@3 markdownlint-cli2` without any lockfile) |
| Lint              | Always                                       | `bash .cpf/runtime/verify.sh --boundary ci`, then `pins.sh check`                                                                                                          |
| _marker_          |                                              | `PROJECT-SPECIFIC STAGES`; everything below is project-editable                                                                                                            |
| Commit Standards  | Change requests (`changeRequest()`)          | Fetches the target branch; `commit-check.sh --range` over the commits that are not on it, and `--title "$CHANGE_TITLE"`                                                    |
| Test              | Always                                       | Placeholder; replace with the test command                                                                                                                                 |
| Build             | Always                                       | Placeholder; replace with the build command                                                                                                                                |
| Plugin Validation | Commented out                                | Opt-in for projects that author their own Claude Code plugin                                                                                                               |
| Release           | Tag builds with `.claude-plugin/plugin.json` | Tag/manifest version check, tarball, `archiveArtifacts`                                                                                                                    |

## Prerequisites

- **Multibranch Pipeline job** with script path `Jenkinsfile`.
  `changeRequest()`, `CHANGE_TARGET`, and `CHANGE_TITLE` exist only in
  multibranch builds of pull/merge requests. The Commit Standards stage
  fetches the target branch with plain `git fetch`; where that has no
  credentials (a private repository over HTTPS), the checkout must
  include `origin/<target branch>`: enable fetching it in the branch
  source. The stage fails when the target branch is missing or a shallow
  clone ends inside the change, so do not enable shallow clones.
  Bitbucket Cloud builds a fork's pull request in a clone of the fork,
  whose copy of the target branch says nothing about the change. The stage
  then uses the target repository: the `upstream` remote, which exists when
  forks are built with the strategy "merging the pull request with the
  current target branch revision" (use it for a private repository), else
  the address in `CHANGE_URL`.
- **An edited title is not checked again.** A pull or merge request whose
  title changes after a green build gets no new build, and the new title
  becomes the squash subject. Run "Scan Repository Now" on the multibranch
  project, then "Build Now" on the pull request.
- **Jenkins plugins:** Pipeline, NodeJS (a NodeJS 22 installation named
  `NodeJS-22` under global tool configuration), Timestamper
  (`timestamps()`), Workspace Cleanup (`cleanWs()`).
- **Agent tools:** `bash`, `git`, `jq`, `curl`. The runtime downloads
  and checksum-verifies the shellcheck version pinned in
  `.tool-versions`; the Install stage's `apt-get` fallback only covers
  unpinned projects and needs a Debian-based agent with root.
- **Language tools:** At the CI boundary the runtime also runs the
  commit hook's language lint over all tracked files: ESLint, ruff,
  black, gofmt and go vet, and YAML syntax. The agent, or the mise
  config, must have go for a Go project; otherwise
  `hooks.verify-quality.on_missing_runner` in `.cpf/policy.json` decides
  (`fail` in new projects). With a `uv.lock` the Install stage runs
  `uv sync --frozen` (with the extras and groups that hold a linter or
  pytest), with a pinned uv when the agent has none. YAML is
  checked with PyYAML (in the project's `.venv`, or the agent's
  `python3`); without it, Prettier must cover the YAML files, as the
  default policy does.

## Python Tools Without a uv.lock

The Install stage installs Python linters from a `uv.lock` or the mise
config only. Requirements files, extras, Poetry, PDM and Pipenv are not
installed, and the runtime takes no linter from `PATH`: with
`on_missing_runner: "fail"` the Lint stage fails with "ruff not found".
Commit a `uv.lock` that lists the linters (recommended), pin them with
mise, or add a stage between Install and Lint that creates the project's
`.venv`:

```groovy
stage('Python tools') {
    steps {
        sh 'python3 -m venv .venv'
        sh '.venv/bin/pip install -r requirements-dev.txt'
    }
}
```

## Node Linters

Without lifecycle scripts, the Install stage installs the node linters
from the project's lockfile with its own package manager: npm, pnpm, yarn, or
bun, at the version `packageManager` (or `devEngines.packageManager`) in
`package.json` declares. The lockfile is in the node root (policy
`"node": {"root": "<dir>"}`, default the project root) or, for a
workspace, in the project root. A Yarn 2 or later project must declare
its version or have a `yarnPath`; it is installed with `node_modules`,
which the runtime needs, not PnP. Without a declared version, pnpm, yarn
1, and bun run at the major version that reads the lockfile.

## mise

mise is optional. With a mise config in the project, the Install stage
runs `mise trust . && mise install` and writes the environment to
`.git/cpf-ci-env`; the cpf stages load it, so the pinned tools (node
included) come first on `PATH`. An agent without mise gets a pinned,
checksum-verified copy in `~/.cache/cpf-dev-tools/` (Linux x64 and
arm64; install mise on other agents). Project stages that need the
tools start with:

```bash
if [ -f .git/cpf-ci-env ]; then . .git/cpf-ci-env; fi
```

## Project-Specific Stages

Replace the Test and Build placeholders and add stages below the
`PROJECT-SPECIFIC STAGES` marker. Keep Install and Lint as shipped so
the CI boundary stays identical to the local hooks.

```groovy
stage('Test') {
    steps {
        sh 'npm test'
    }
    post {
        always { junit 'test-results/**/*.xml' }
    }
}
```

## Upgrades

`Jenkinsfile` is in the review tier. `/cpf:specforge upgrade` compares
three versions: your file, the version it was made from (kept at
`.cpf/upstream-cache/Jenkinsfile`), and the new one. It shows your own
changes and the ones it would make, and asks:

- **Merge** puts cpf's changes into your file and keeps your stages. It is
  offered only when the two do not touch the same lines.
- **Keep** leaves the file alone and puts the new version at
  `.cpf/pending/Jenkinsfile`. Every upgrade and `/cpf:specforge doctor`
  name the file until the changes are merged or you say that it is done.

Upgrade never discards your stages and never writes through a symlink. A
Jenkinsfile that was not made from cpf's, or whose original version is not
known, can only be kept and merged by hand.

## Splitting Base and Project Stages

A declarative pipeline cannot include a second `pipeline {}` block.
Projects that want the cpf stages in a separate file can switch to a
scripted pipeline and `load` them:

```groovy
node {
    checkout scm
    def base = load 'ci/jenkins/base.groovy'
    base()
    stage('Project Tests') { sh 'make test' }
}
```

`ci/jenkins/base.groovy` is project-owned (cpf does not ship or
upgrade it) and must return a closure that runs the Install, Lint, and
Commit Standards steps. For pipelines shared across repositories, see
[Pipeline: Shared Libraries](https://www.jenkins.io/doc/book/pipeline/shared-libraries/).

## Release

The Release stage runs only on tag builds (`buildingTag()`) in
projects that ship their own Claude Code plugin manifest. It fails when
the tag (without the `v` prefix) differs from the `version` in
`.claude-plugin/plugin.json`, then archives a tarball of
`.claude-plugin/`. Other projects never run it.

## Parity with GitHub Actions

| Check                | GitHub (`ci-base.yml`) | GitLab (`gitlab-ci-base.yml`) | Jenkins          |
| -------------------- | ---------------------- | ----------------------------- | ---------------- |
| Linters (policy)     | `checks`               | `checks`                      | Install, Lint    |
| Commits and PR title | `commit-standards`     | `commit-standards`            | Commit Standards |
| Merge gate           | `summary`              | Pipeline result               | Build result     |
| Tag/manifest version | `release.yml`          | `release`                     | Release          |
