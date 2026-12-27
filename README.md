# Claude Project Foundation (cpf)

A Claude Code plugin for spec-driven projects: guided spec authoring
(`/cpf:specforge`) and one set of quality checks enforced by Claude Code
hooks, git hooks, and CI.

[![CI](https://github.com/schwichtgit/claude-project-foundation/actions/workflows/ci.yml/badge.svg)](https://github.com/schwichtgit/claude-project-foundation/actions/workflows/ci.yml)

## Status: maintenance

cpf is being sunset. Its successor is
[spec-gates](https://github.com/schwichtgit/spec-gates), a
[Spec Kit](https://github.com/github/spec-kit) extension with the same
one-policy, every-boundary design.

- Existing projects can stay on the latest cpf release; only critical
  and security fixes land here. 0.1.0-alpha.15 is the exception: it adds
  the pinned toolchain for every worktree and mise and GitLab support.
- New projects should start with spec-gates.

## Install

Requires [Claude Code](https://docs.anthropic.com/en/docs/claude-code),
`git`, and `jq`. [mise](https://mise.jdx.dev) is optional; see
[Toolchain](#toolchain).

```bash
/plugin marketplace add schwichtgit/claude-project-foundation
/plugin install cpf@specforge
```

Update later with `claude plugin update cpf@specforge`, then
`/reload-plugins`.

## Use

In a project, run `/cpf:specforge init` once. It projects the quality
gates and asks for the CI platform (GitHub, GitLab, or Jenkins). Then
write the spec:

| Sub-command    | Produces                                        |
| -------------- | ----------------------------------------------- |
| `constitution` | `.specify/memory/constitution.md` (principles)  |
| `spec`         | `.specify/specs/spec.md` (features, criteria)   |
| `clarify`      | resolved ambiguities in `spec.md`               |
| `plan`         | `.specify/specs/plan.md` (architecture)         |
| `features`     | `feature_list.json` (machine-readable features) |
| `analyze`      | readiness score (target 80+)                    |

Also available: `setup` (platform checklist), `upgrade`, `doctor`
(prerequisites), and `help`. The spec artifacts drive autonomous
execution with the bundled initializer and coder agents
(`.claude-plugin/agents/`) or any two-agent harness.

## Quality gates

Every check lives in one checks runtime that `init` projects into the
project at `.cpf/runtime/`:

- `verify.sh --boundary agent|git|ci` runs the checks.
- `commit-check.sh` holds the commit and PR rules.

Three boundaries call the same code, so a change that passes at one
passes at the next:

| Boundary | Caller                                                                                                          |
| -------- | --------------------------------------------------------------------------------------------------------------- |
| agent    | Claude Code Stop hook; PR hook on `gh pr create`                                                                |
| git      | `pre-commit` (staged content; blocks commits to `main`), `commit-msg`                                           |
| ci       | GitHub `ci-base.yml` (require `summary`), GitLab `gitlab-ci-base.yml` ("Pipelines must succeed"), `Jenkinsfile` |

What runs:

- **Static linters:** prettier, markdownlint, and shellcheck, scoped
  by `.cpf/policy.json`.
- **Language lint:** eslint, ruff, gofmt/go vet, YAML; files that differ
  from `HEAD` at Stop, staged files on commit, all tracked files in CI.
  A changed linter config, policy section or pinned version checks all
  files of that linter at Stop and commit too. CI can still be the first
  to report a change that breaks a file nobody touched, or a changed
  config whose name does not contain the linter's.
- **Agent project checks:** the policy's orchestrator: a built-in walk
  that runs tests and type checks per language, `task lint` /
  `task test`, or a custom command. They run at Stop only. A failing test
  blocks Stop, not the commit, and cpf's CI job runs no tests: keep a test
  job of your own in CI. To only warn, set `"test_failures": "warn"` under
  `hooks.verify-quality` in the policy.
- **Commit rules:** conventional commits; no emoji, AI-isms, or
  Co-Authored-By trailers.

Other hooks block destructive shell commands and edits to sensitive
files, format files on save, and point out a pending upgrade.

Without a `.cpf/` directory cpf checks, formats and installs nothing, and a
message says so once per session. Only the guards against dangerous commands
and edits of sensitive files and the pull request rules work there. After Stop
has blocked once, Claude Code's next stop goes through unchecked, which a
message says too.

### Toolchain

Checks use the tool versions the project pins:

- **Pins:** the npm, pnpm, yarn or bun lockfile, every `uv.lock` in the
  repository, `.tool-versions`, and the mise config if there is one. A tool
  declared in the mise config always runs as the mise copy, and `.venv` is
  made with its Python; without a mise config, cpf never calls mise.
- **Missing or outdated tools fail.** A linter that has files to check but
  is not installed fails at every boundary. So do installed tools that no
  longer match the pins, at Stop and commit. The message names the fix.
- **Worktrees:** a new worktree installs its pinned tools by itself if its
  commits are on the remote's default branch, were made in this clone, or
  were synced here before. For any other branch cpf installs nothing and
  prints the command to run.

```bash
bash .cpf/runtime/pins.sh status   # do the installed tools match the pins?
bash .cpf/runtime/pins.sh ensure   # install what the pins ask for
bash .cpf/runtime/pins.sh report   # how each linter is pinned
```

### GitLab versions

GitLab projects get one of two CI base versions: `current` for GitLab 16.10
and later, `safe` for 14.0 and later or when the version is unknown.
`.cpf/gitlab.json` records the choice. Merge request titles are checked in CI
only; the hook for pull request titles knows `gh`, not `glab`.

### Project layout

| Path                                                                         | Owner     | Purpose                                                        |
| ---------------------------------------------------------------------------- | --------- | -------------------------------------------------------------- |
| `.cpf/policy.json`                                                           | project   | per-tool include/exclude/severity; verify-quality orchestrator |
| `.cpf/gitlab.json` (GitLab only)                                             | project   | GitLab version or level; which CI base version it gets         |
| `.cpf/runtime/`                                                              | cpf       | the checks runtime                                             |
| `.cpf/scripts/`                                                              | cpf       | git hooks, `install-hooks.sh`, `doctor.sh`                     |
| `.prettierignore`, `.markdownlint-cli2.yaml`, `.cpf/shellcheck-excludes.txt` | generated | from the policy (markdownlint: only `ignores:`)                |
| `.cpf/overrides/<path>`                                                      | project   | replaces a plugin-provided template or prompt                  |
| `.cpf/upstream-cache/`, `.cpf/pending/`                                      | cpf       | upgrade baselines; upstream versions of files you edited       |
| `.cpf/kept-files.txt`                                                        | cpf       | files you kept, and suggestions you declined; commit it        |

Put project-specific CI jobs in the host file (`ci.yml`,
`.gitlab-ci.yml`, or the Jenkinsfile below its project marker), not in
the managed base file.

## Upgrade

```bash
claude plugin update cpf@specforge   # then, on a branch:
/cpf:specforge upgrade
```

Each project keeps running the runtime it committed until it upgrades.
Upgrade replaces cpf-owned files only if they are unchanged, or match a
released version. For a file you edited it offers a merge, or keeps yours
and writes the new version to `.cpf/pending/<path>`; every later upgrade
lists that file until it is merged. Re-run
`.cpf/scripts/install-hooks.sh` if a hook changed.
[CHANGELOG.md](CHANGELOG.md) lists behavior changes per release.

## Troubleshooting

- **Hooks do nothing.** They need `jq`; run `/cpf:specforge doctor`.
- **Stop is blocked by existing lint debt.** Set `"severity": "warning"`
  on that tool's section in `.cpf/policy.json` while you fix it.
- **"toolchain is stale".** Run `bash .cpf/runtime/pins.sh ensure`.
- **The mise config is not trusted.** Read it, then run `mise trust`.
- **A plugin update changed nothing.** Expected: the project's committed
  runtime is used until `/cpf:specforge upgrade`.

## Developing cpf

See [CONTRIBUTING.md](CONTRIBUTING.md). In short: `npm ci`, then
`npm run lint`, which runs the same runtime at the ci boundary. Also
run `scripts/test-*.sh` (CI runs every one).

## License

Copyright 2026 Frank Schwichtenberg. [MIT](LICENSE)
