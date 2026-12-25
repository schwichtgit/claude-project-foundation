# GitLab CI Guide

GitLab CI for a cpf project uses two files:

| File                                                                  | Upgrade tier | Owner                             |
| --------------------------------------------------------------------- | ------------ | --------------------------------- |
| `.gitlab-ci.yml`                                                      | skip         | Project; upgrade never touches    |
| `ci/gitlab/gitlab-ci-base.yml` or `ci/gitlab/gitlab-ci-base.mise.yml` | overwrite    | cpf; included by `.gitlab-ci.yml` |

A project gets one base. With a mise config (`mise.toml`, `.mise.toml`,
or one under `mise/`, `.mise/`, or `.config/`), init projects the mise
base (see [mise](#mise)); every other project gets
`ci/gitlab/gitlab-ci-base.yml`. mise is optional. Which version of the base
it gets depends on its GitLab version (see
[GitLab versions](#gitlab-versions)); GitLab 14.0 is the oldest one the
base is made for.

Every check runs through the cpf checks runtime in `.cpf/runtime/`,
the same code as the Claude Code Stop hook and the git pre-commit hook,
so a change that passes locally passes in CI. The files each linter
covers come from `.cpf/policy.json`; tool versions come from the
project's lockfile (prettier, markdownlint-cli2) and `.tool-versions`
(shellcheck). At the CI boundary a linter the policy needs but cannot
be found fails the job instead of being skipped.

## GitLab versions

cpf ships each base at two feature levels, for the same path in the
project. The header of the file names its level.

| Level     | GitLab         | Difference                                                                                   |
| --------- | -------------- | -------------------------------------------------------------------------------------------- |
| `safe`    | 14.0 or later  | Running `checks` of a merge request are never cancelled                                      |
| `current` | 16.10 or later | A newer push can cancel them (`rules:interruptible`); an older GitLab rejects the whole file |

Jobs, checks, history depth, and the meaning of `summary` are the same at
both levels, and neither lets running checks on the default branch be
cancelled. Init and upgrade pick the level, in this order:

1. `"level": "safe"` or `"level": "current"` in `.cpf/gitlab.json`, when
   the project sets it.
2. `gitlab.com` always gets `current`.
3. `glab`, when it is installed and signed in for the host of the
   project's git remote. cpf asks that host for its version and contacts
   no other one.
4. The version recorded in `.cpf/gitlab.json`.
5. The user. The version is on the Help page of the instance
   (`https://<host>/help`, signed in).

Without an answer the level is `safe`. A project that is pushed to several
GitLab instances (every fetch and push address of its remotes counts) gets
`current` only when each of them is known to be 16.10 or later: they all
read the same file, and the older one would reject it. The version found is
recorded:

```json
{
  "version": "14.10.5",
  "host": "gitlab.example.com"
}
```

Further instances go under `"others"`, for example
`"others": { "git14.example.com": "14.10.5" }`; `"none"` as the version
says that a remote is no GitLab. Commit this file. `"version": "unknown"`
means that somebody was asked and did not know. Upgrade keeps the file,
and updates the version when `glab` reports a newer one.

After an upgrade of GitLab itself, the `summary` job prints a note, and
never fails for it, when the project could use the `current` level or the
recorded major version is not the one it runs on. Run
`/cpf:specforge upgrade` then, also when cpf is up to date: it replaces the
base like any other cpf-owned file, so local edits are kept and the new
version goes to `.cpf/pending/`. Before moving a project to an older GitLab,
set `"level": "safe"` and run upgrade first.

## Pipeline

Stages: `lint -> test -> release`. The default base pins its images by
tag and multi-arch digest: `node:22.24.0-slim@sha256:...` for `checks`
and `summary`, `alpine:3.25.1@sha256:...` for `commit-standards` and
`release`. cpf upgrades bump these pins. To run a job in another image,
set that job's `image:` in `.gitlab-ci.yml`, for example
`checks: image:`.

The base sets no `default:` and no top-level `image:`, `services:`,
`cache:`, or scripts: GitLab rejects a file in which both places name the
same keyword, so yours can be in either. Jobs of your own that name no
image run in your default image, or else in the runner's. (Up to alpha.14
the default base set the node image for them; upgrade offers to put it into
your `.gitlab-ci.yml`.)

Your own `default:` settings do not break the cpf jobs: each names its
`before_script`, `after_script`, and `interruptible`, and in the default
base its `image`. Other keywords, such as `tags`, `retry`, `timeout`, and
`services`, are inherited. In the mise base the jobs run in your
`default: image:` on purpose.

In merge requests `commit-standards` is `interruptible`, and at the
`current` level `checks` is too: with auto-cancel redundant pipelines, a
newer push stops them, unless one of your own jobs prevents it (see
[Cancelling outdated pipelines](#cancelling-outdated-pipelines)). At the
`safe` level a merge request pipeline runs to the end once its `checks` job
has started. On the default branch and for tags nothing is interruptible:
checks that have started run to the end. GitLab can still cancel a
default-branch pipeline whose jobs are all waiting for a runner; to rule
that out, switch "Auto-cancel redundant pipelines" off in the project's
CI/CD settings.

When a job fails, GitLab skips `summary` (it runs only after every job in
its `needs` has passed) and the pipeline fails. So "skipped" there is not a
pass: look at the job that failed.

`checks` shows its results in the merge request (JUnit), and keeps them as
artifacts for 30 days: `cpf-verify-report.json` and `cpf-verify-junit.xml`.
When the results cannot be read, the JUnit report has one failing test case
that says why; the job's own result does not change.

The default base still defines `NODE_VERSION`, the node version of its
image, for host jobs that read it. Changing it does not change the image.
The mise base does not define it.

Without lifecycle scripts, `checks` installs the node linters from the
project's lockfile with its own package manager: npm, pnpm, yarn, or
bun, at the version `packageManager` (or `devEngines.packageManager`) in
`package.json` declares. The lockfile is in the node root (policy
`"node": {"root": "<dir>"}`, default the project root) or, for a
workspace, in the project root. A Yarn 2 or later project must declare
its version or have a `yarnPath`; it is installed with `node_modules`,
which the runtime needs, not PnP. Without a declared version, pnpm, yarn
1, and bun run at the major version that reads the lockfile.

| Job                | Stage   | Runs on                   | Does                                                                                                                                                                |
| ------------------ | ------- | ------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `checks`           | lint    | MRs, default branch, tags | Installs the node linters (unpinned `prettier@3 markdownlint-cli2` without any lockfile), then runs `bash .cpf/runtime/verify.sh --boundary ci` and `pins.sh check` |
| `commit-standards` | lint    | MRs only                  | Clones the full history (`GIT_DEPTH: 0`), runs `commit-check.sh --range` over the commits the MR adds and `--title` on the MR title                                 |
| `summary`          | test    | MRs, default branch, tags | Runs last, when the lint jobs in its `needs` (`optional: true`) have passed; skipped when one fails                                                                 |
| `release`          | release | tags matching `v*`        | Compares the tag with `.claude-plugin/plugin.json`; skips when no plugin manifest exists                                                                            |

A `GIT_DEPTH` set in the project's CI/CD variables overrides the job's.
When it leaves a clone that ends inside the MR's commits,
`commit-standards` fails and says so instead of checking only some of
them.

The commits an MR adds are those from `CI_MERGE_REQUEST_DIFF_BASE_SHA` to
the head of the source branch. That holds for forks too, whose pipelines
run in the fork, and for merged results and merge train pipelines: GitLab's
own merge commit and the commits of the target branch are not judged. When
GitLab names no diff base, the job compares with the target branch of the
MR's project, and fails when it cannot read it.

The MR title is validated because GitLab uses it as the squash commit
message. Draft prefixes (`Draft:`, `[Draft]`, `(Draft)`, `WIP:`, `[WIP]`)
are left out first, also several of them. **GitLab starts no pipeline when
only the title is edited**, so a title changed after a green pipeline is not
checked again. After editing it, select "Run pipeline" in the Pipelines tab
of the merge request.

`release` only checks the version; it does not create a
GitLab release.

### Languages

At the CI boundary the runtime also runs the commit hook's language
lint over all tracked files: ESLint, ruff, black, gofmt and go vet, and
YAML syntax. Python tools come from the project's uv
environments: with a `uv.lock`, `checks` installs a pinned uv and runs
`uv sync --frozen` with each extra and dependency group that holds ruff,
black, mypy, pytest, or shellcheck-py. When the lock declares conflicts
between extras or groups, only the default groups are installed: name the
ones with the tools in `[tool.uv] default-groups`. CI never runs
`toolchain.sync_command` from the policy, which may run install scripts.

The default base's image has node but no go. For a Go project, use the
mise base with go in the mise config (recommended: the version is then
pinned), or set `image:` for `checks` in `.gitlab-ci.yml` to a
Debian-based image with node, npm, and go. Otherwise
`hooks.verify-quality.on_missing_runner` in `.cpf/policy.json` decides:
`fail` (new projects) fails the job, `warn` or `skip` lets it pass
without the go checks.

### Python tools without a uv.lock

`checks` installs Python linters from a `uv.lock` or the mise config only.
Requirements files, extras, Poetry, PDM and Pipenv are not installed, and
the runtime takes no linter from `PATH`: with `fail` the job fails with
"ruff not found", whatever a local `.venv` has. Commit a `uv.lock` that
lists the linters (recommended), pin them with mise, or create the
project's `.venv` in a job of your own. `checks` gets the artifacts of all
earlier stages, so a job in `.pre` can hand it over. Use the image of
`checks`, so that both have the same Python:

```yaml
python-tools:
  stage: .pre
  image: node:22.24.0-slim@sha256:c88745c2d38bc82ba20d2bdfdb18423b1d2b8968dbcfc6dbae140044ed14b31e
  script:
    - apt-get update -qq && apt-get install -y -qq python3-venv
    - python3 -m venv .venv
    - .venv/bin/pip install -r requirements-dev.txt
  artifacts:
    paths: [.venv]
    expire_in: 1 day
  rules:
    - if: $CI_MERGE_REQUEST_IID
    - if: $CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH
    - if: $CI_COMMIT_TAG
```

`.venv` must be in `.gitignore`.

## Project-Specific Jobs

Add jobs to `.gitlab-ci.yml` below the `PROJECT-SPECIFIC JOBS` marker.
Never edit `ci/gitlab/gitlab-ci-base.yml`: upgrade manages it. If it
has local edits, upgrade keeps the local file and writes the new
version to `.cpf/pending/ci/gitlab/gitlab-ci-base.yml` for a manual
merge, and the pipeline stays on the old version until then.

```yaml
unit-tests:
  stage: test
  image: node:22-slim
  script:
    - npm ci
    - npm test
  rules:
    - if: $CI_MERGE_REQUEST_IID
    - if: $CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH
```

The rules matter: a job without `rules:` does not run in merge request
pipelines, and "Pipelines must succeed" looks at the merge request
pipeline, so such a job blocks no merge.

A `.gitlab-ci.yml` that existed before cpf needs more than the `include:`:
its `stages:` must have `lint`, `test`, and `release` (in this order), its
`workflow:` rules must let merge request pipelines and pipelines of the
default branch run, and it must have no job named `checks`,
`commit-standards`, `summary`, or `release`. Init and upgrade examine the
file and show the complete change before they write it.

A job defined in `.gitlab-ci.yml` with the same name as a base job is
merged over it, key by key. Use this to extend a base job without
editing the base file, for example to make `summary` wait for project
jobs:

```yaml
summary:
  needs:
    - job: checks
      optional: true
    - job: commit-standards
      optional: true
    - job: unit-tests
      optional: true
```

Jobs in the same stage as `summary` can be in its `needs` since GitLab
14.2; on 14.0 and 14.1 put them in an earlier stage. An override replaces
the whole `needs` list; re-check it after an upgrade adds jobs to the base.
Do not give `summary` a `when: always`: it would then pass although one of
those jobs failed.
To add a stage, redefine the full `stages:` list in `.gitlab-ci.yml` (for
example `lint, test, build, release`).

### Cancelling outdated pipelines

At the `current` level a newer push cancels the merge request pipeline that
is still running, but only while no job that is not interruptible has
started. That is GitLab's default (`workflow: auto_cancel: on_new_commit:
conservative`), and it counts your jobs too: one started job without
`interruptible: true` lets the old pipeline run to the end. Nothing is lost
then but runner time. Upgrade names such jobs. Where a job may be stopped
halfway (a deployment may not), say so for merge requests:

```yaml
lint:
  stage: lint
  script:
    - make lint
  rules:
    - if: $CI_MERGE_REQUEST_IID
      interruptible: true
    - if: $CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH
```

`rules: interruptible` needs GitLab 16.10. The base does not set
`on_new_commit: interruptible` for you: GitLab then cancels every
interruptible job of an older pipeline on the default branch as well, also
one of yours that is protected today because `checks` has started. If none
of your jobs is interruptible there, you can set it in your own `workflow:`.

Projects that author their own Claude Code plugin can uncomment the
`plugin-validation` example in `.gitlab-ci.yml`, and can extend
`release` with a `release:` keyword to publish a GitLab release.

## mise

`ci/gitlab/gitlab-ci-base.mise.yml` runs the same jobs with the same
rules, but takes every tool from the project's mise config. It names
no image and installs nothing from apt, apk, or an unpinned npm. Each
job runs `mise trust . && mise install` and
`eval "$(mise env -s bash)"`; `checks` then installs the node linters
from the project's lockfile as described above, and runs
`uv sync --frozen` when there is a `uv.lock`. It has no unpinned
fallback: without a node lockfile the mise config must provide prettier
and markdownlint-cli2 when the policy has them.

- The jobs run in the host file's `default: image:`. Use a
  `jdxcode/mise` `-debian` tag pinned by digest; the plain tag holds
  only the mise binary. Init sets it:

  ```yaml
  default:
    image: jdxcode/mise:2026.12.11-debian@sha256:9ff8707494aa2a3d718488d7a61f6329a2d21d6aad9681d5a16b43ed719e190e
  ```

- The mise config must provide node, jq, and shellcheck, uv when there is
  a `uv.lock`, and go for a Go project. The image has bash, git, and
  curl. A tool that your machine has by other means is still missing in
  the pipeline, and `checks` fails and names it. Init, upgrade, and doctor
  check the config (all but go) and print the lines to add.
- A project that adds a mise config later keeps its base. Upgrade asks
  whether to switch, shows the `.gitlab-ci.yml` change, and on yes
  projects the mise base; the old base stays until you remove it. A
  `.gitlab-ci.yml` that sets its own `image:` or `default: image:` keeps
  it (GitLab rejects both together): change it to a `jdxcode/mise` image.
  A file that cannot be switched safely is refused with the reason;
  change the include and the image by hand.
- A `.gitlab-ci.yml` without the include gets it together with one image for
  the cpf jobs, unless your default image is one of mise already: the mise
  image that one of your jobs names, or else cpf's. It is written once, in
  `.cpf-mise-image`.

## Renovate

Renovate follows `include: local:` into the cpf-owned base, even when
the base is in `ignorePaths`, and opens digest bumps against it. The
next upgrade then reports the base as locally modified. Freeze both
bases with a packageRule; cpf upgrades bump their pins, and Renovate
still bumps the image in `.gitlab-ci.yml`:

```json
{
  "packageRules": [
    {
      "matchFileNames": [
        "ci/gitlab/gitlab-ci-base.yml",
        "ci/gitlab/gitlab-ci-base.mise.yml"
      ],
      "enabled": false
    }
  ]
}
```

## Merge Request Settings

GitLab has no per-job required check: the merge gate is the pipeline
result, and cannot be a single job. `summary` marks the end of a passing
pipeline and is skipped in a failing one, so do not build an approval rule
or a script on `summary` alone. Your own jobs count as well, with or without
an entry in its `needs`. Configure under **Settings > Merge requests**:

- Pipelines must succeed: enabled; "Skipped pipelines are considered
  successful": disabled
- Squash commits when merging: encourage or require
- Delete source branch: enabled by default
- Approvals: at least 1 (for multi-maintainer projects)

```bash
glab api "projects/${PROJECT_PATH}" --method PUT \
  -f "only_allow_merge_if_pipeline_succeeds=true" \
  -f "allow_merge_on_skipped_pipeline=false" \
  -f "remove_source_branch_after_merge=true" \
  -f "squash_option=default_on"
```

`PROJECT_PATH` is the URL-encoded project path (`group%2Fproject`) or
the numeric project ID. Use `squash_option=always` to enforce squash.

GitLab CODEOWNERS uses the same syntax as GitHub; place the file at
`CODEOWNERS`, `.gitlab/CODEOWNERS`, or `docs/CODEOWNERS` and enable
code-owner approval on the protected branch if required. The
projected `.gitlab/merge_request_templates/Default.md` is the default
MR description.
