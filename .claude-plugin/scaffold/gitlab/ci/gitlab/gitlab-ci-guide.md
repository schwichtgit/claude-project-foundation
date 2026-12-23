# GitLab CI Guide

GitLab CI for a cpf project uses two files:

| File                                                                  | Upgrade tier | Owner                             |
| --------------------------------------------------------------------- | ------------ | --------------------------------- |
| `.gitlab-ci.yml`                                                      | skip         | Project; upgrade never touches    |
| `ci/gitlab/gitlab-ci-base.yml` or `ci/gitlab/gitlab-ci-base.mise.yml` | overwrite    | cpf; included by `.gitlab-ci.yml` |

A project gets one base. With a `mise.toml` or `.mise.toml` at the
project root, init projects the mise base (see [mise](#mise)); every
other project gets `ci/gitlab/gitlab-ci-base.yml`. mise is optional.

Every check runs through the cpf checks runtime in `.cpf/runtime/`,
the same code as the Claude Code Stop hook and the git pre-commit hook,
so a change that passes locally passes in CI. The files each linter
covers come from `.cpf/policy.json`; tool versions come from
`package-lock.json` (prettier, markdownlint-cli2) and `.tool-versions`
(shellcheck). At the CI boundary a linter the policy needs but cannot
be found fails the job instead of being skipped.

## Pipeline

Stages: `lint -> test -> release`. The default base pins its images by
tag and multi-arch digest: `node:22.24.0-slim@sha256:...` for `checks`
and `summary`, `alpine:3.25.1@sha256:...` for `commit-standards` and
`release`. cpf upgrades bump these pins. To run the jobs in another
image, set `default: image:` (or a job's `image:`) in `.gitlab-ci.yml`.
The base no longer defines or reads `NODE_VERSION`; a host job that
uses it must set it.

| Job                | Stage   | Runs on                   | Does                                                                                                                       |
| ------------------ | ------- | ------------------------- | -------------------------------------------------------------------------------------------------------------------------- |
| `checks`           | lint    | MRs, default branch, tags | `npm ci` (or unpinned `prettier@3 markdownlint-cli2` without a lockfile), then `bash .cpf/runtime/verify.sh --boundary ci` |
| `commit-standards` | lint    | MRs only                  | Fetches the target branch, runs `commit-check.sh --range` over the MR commits and `--title` on the MR title                |
| `summary`          | test    | MRs, default branch, tags | Terminal merge-gate job; `needs` the lint jobs (`optional: true`)                                                          |
| `release`          | release | tags matching `v*`        | Compares the tag with `.claude-plugin/plugin.json`; skips when no plugin manifest exists                                   |

The MR title is validated because GitLab uses it as the squash commit
message. `release` only checks the version; it does not create a
GitLab release.

## Project-Specific Jobs

Add jobs to `.gitlab-ci.yml` below the `PROJECT-SPECIFIC JOBS` marker.
Never edit `ci/gitlab/gitlab-ci-base.yml`: upgrade manages it. If it
has local edits, upgrade keeps the local file and writes the new
version to `.cpf/pending/ci/gitlab/gitlab-ci-base.yml` for a manual
merge, and the pipeline stays on the old version until then.

```yaml
unit-tests:
  stage: test
  script:
    - npm ci
    - npm test
  rules:
    - if: $CI_MERGE_REQUEST_IID
    - if: $CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH
```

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

An override replaces the whole `needs` list; re-check it after an
upgrade adds jobs to the base. To add a stage, redefine the full
`stages:` list in `.gitlab-ci.yml` (for example
`lint, test, build, release`).

Projects that author their own Claude Code plugin can uncomment the
`plugin-validation` example in `.gitlab-ci.yml`, and can extend
`release` with a `release:` keyword to publish a GitLab release.

## mise

`ci/gitlab/gitlab-ci-base.mise.yml` runs the same jobs with the same
rules, but takes every tool from the project's mise config. It names
no image and installs nothing from apt, apk, or an unpinned npm. Each
job runs `mise trust . && mise install` and
`eval "$(mise env -s bash)"`; `checks` then runs
`npm ci --ignore-scripts` in the node root when it has a
`package-lock.json`, and `uv sync --frozen` when there is a `uv.lock`.

- The jobs run in the host file's `default: image:`. Use a
  `jdxcode/mise` `-debian` tag pinned by digest; the plain tag holds
  only the mise binary. Init sets it:

  ```yaml
  default:
    image: jdxcode/mise:2026.12.16-debian@sha256:dec4e9f65533b5d5c5ade66799c8fdb88cc338e781d28cef3322f345b6925e9a
  ```

- The mise config must provide node, jq, shellcheck, and python (and uv
  when there is a `uv.lock`). The image has bash, git, and curl.
- A project that adds a mise config later keeps its base. Upgrade asks
  whether to switch, shows the `.gitlab-ci.yml` change, and on yes
  projects the mise base; the old base stays until you remove it.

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
result, and `summary` is its last job. Configure under **Settings >
Merge requests**:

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
