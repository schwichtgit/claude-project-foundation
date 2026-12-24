# PR Gate

Every commit in the PR passes the commit gate, plus the following.

## Enforced by cpf

### 1. Commit Standards

CI runs `.cpf/runtime/commit-check.sh --range <base>..<head>` over every
non-merge commit in the PR.

### 2. PR Title and Description

The PR title becomes the squash-merge subject, so it must:

- Match the conventional commit format
- Fit in 72 characters including the " (#N)" suffix GitHub appends
  (a title over the limit is an error, not a warning)
- Pass the commit gate's prose rules

The description must pass the prose rules too. In Claude Code sessions
the `validate-pr` hook checks title and description on `gh pr create` and
`gh pr edit`; CI re-checks the title. The number of a new PR is not known
yet, so the hook reserves at least three digits for it (65 characters).

### 3. Static Linters

`.cpf/runtime/verify.sh --boundary ci` runs Prettier, markdownlint, and
ShellCheck over the file sets in `.cpf/policy.json`, then the language
lint of the [commit gate](commit-gate.md) over every tracked file. A linter
that has files in scope but is not installed fails the job.

### 4. Project Checks (Claude Code sessions)

The Stop hook runs `.cpf/runtime/verify.sh --boundary agent`, which adds
the `verify-quality` orchestrator set in `.cpf/policy.json`:

| `orchestrator` | Runs                                                                                                                           |
| -------------- | ------------------------------------------------------------------------------------------------------------------------------ |
| `none`         | Built-in walk, tests and type checks: `tsc --noEmit`, `npm test`; mypy, pytest; `cargo check`, Clippy, `cargo test`; `go test` |
| `task`         | `task lint` and `task test`                                                                                                    |
| `custom`       | `custom_command` via `sh -c`; `severity` decides block or warn                                                                 |

The linters are not part of the walk. They run separately, from the same
code at every boundary: with every orchestrator the hook runs the commit
gate's language lint on the files that differ from `HEAD`.

The built-in walk covers the project root and its direct subdirectories.
Deeper projects with tests of their own that no walked workspace covers are
named and handled as `on_missing_runner` says; include them with `task` or
`custom`.

A failure blocks the session from stopping until it is fixed. With
`"test_failures": "warn"` in the `verify-quality` section a failing test
run only warns. Tests that cannot run because their tool (npm, pytest,
cargo, go) is not installed fail too; `on_missing_runner` (`fail`, `warn`,
`skip`) changes that. Tests, type checks, and Clippy are not part of the CI
boundary: they run in CI only when the project's CI workflow adds them.

## Project Responsibility

cpf does not enforce the following. Add them to the project's CI
workflow:

- **Type checking:** `tsc --noEmit`, `mypy` or `pyright`, `cargo check`,
  `go build ./...`
- **Clippy** for Rust projects
- **Full test suite** with zero failures
- **Code coverage** against the threshold in the constitution
- **Format checks** for languages cpf does not format-check:
  `cargo fmt --check`, `shfmt`
- **Build** in a clean environment
- **No merge conflict markers** in any file
