# Commit Gate

Requirements every commit must satisfy, regardless of CI platform.

cpf enforces this gate with two git hooks installed by
`.cpf/scripts/install-hooks.sh`:

- `pre-commit`: branch rule, forbidden files, secrets, then
  `.cpf/runtime/verify.sh --boundary git --staged`
- `commit-msg`: `.cpf/runtime/commit-check.sh --message-file <file>`

CI re-runs the same runtime (`--boundary ci`) and commit-check over the
branch's commits.

## 1. No Commits to Main

Commits on `main` or `master` are blocked. Work on a feature branch.
`CPF_ALLOW_MAIN_COMMIT=1` overrides the check for release automation and
the initial project commit only.

## 2. Lint Staged Files

Only staged files are checked, not the whole project, and as they are
staged: unstaged edits and untracked files do not count.

| Files                   | Check                                                                  |
| ----------------------- | ---------------------------------------------------------------------- |
| Policy-scoped file sets | Prettier, markdownlint, ShellCheck (globs in `.cpf/policy.json`)       |
| JS/TS                   | ESLint, in packages that have an ESLint config                         |
| Python                  | `ruff check` + `ruff format --check` (`.venv`, else `uv run --frozen`) |
| Go                      | `gofmt -l`, then `golangci-lint` where configured, else `go vet`       |
| YAML                    | Syntax check (PyYAML, else Prettier's parser)                          |

A project with `[tool.black]` is format-checked with Black instead of Ruff.
A finding fails the commit. A section named `eslint`, `ruff`, `black`, `go`,
or `yaml` in `.cpf/policy.json` narrows the files (`include`, `exclude`) or
sets `severity`. A linter that has files to check but is not installed fails
the commit; for the language tools `verify-quality.on_missing_runner`
(`fail`, `warn`, `skip`) changes that.

Other languages are not linted by cpf; add them to the project's own
tooling.

## 3. No Secrets in Staged Content

The rules are in `.cpf/runtime/lib/cpf-secrets.sh`, shared with the
`protect-files` hook in Claude Code. Blocked:

- AWS keys: `AKIA`, `ASIA`
- OpenAI keys: `sk-`, `sk-proj-`, `sk-svcacct-`, `sk-admin-`
- Anthropic keys: `sk-ant-`
- GitHub tokens: `ghp_`, `gho_`, `ghu_`, `ghs_`, `ghr_`, `github_pat_`
- GitLab tokens: `glpat-`, `gldt-`, `glrt-`, `glcbt-`, and the other
  documented `gl*-` prefixes
- Slack tokens: `xoxb-`, `xoxp-`, `xoxe-`, `xapp-`, `xwfp-`
- PEM and PGP private key headers
- A quoted value of 8+ characters without spaces assigned to `password`,
  `secret`, `api_key`, or `token`, also as a JSON key

References (`$VAR`, `{{ x }}`, `<name>`), runs of `x` or `*`, and a value
that is one capitalized word (`"Password"`) pass.

## 4. No Forbidden Files

Blocked by file name:

- `.env`, `.env.*` (allowed: names ending in `.sample`, `.example`,
  `.template`, or `.dist`, such as `.env.production.example`)
- `id_rsa*`, `id_ed25519*`, `id_ecdsa*`, `authorized_keys`, `known_hosts`
- `*.pem`, `*.key`, `*.crt`, `*.p12`, `*.pfx`, `*.keystore`
- `credentials.json`, `service-account*.json`, `gcloud-*.json`,
  `aws-credentials`
- Anything under `.ssh/`, `.gnupg/`, `.aws/`, or `.gcloud/`

## 5. Conventional Commit Format

The subject line must match:

```text
^(feat|fix|docs|style|refactor|perf|test|build|ci|chore|revert)(\(.+\))?!?: .+
```

Git's own `Revert "..."` and `Reapply "..."` pass. `fixup!`, `squash!` and
`amend!` commits pass locally and fail in CI: squash them before merging.
The hook checks the message git will store: comment lines count when no
editor was used (`git commit -m`), as git keeps them.

Subjects over 72 characters and body lines over 100 characters warn.

## 6. Prose Rules

Errors (case-insensitive):

- **Emoji** anywhere in the message, including flags and keycaps. Plain
  symbols such as a check mark (U+2713) or an arrow are not emoji
- **Self-references:** "I have", "I've", "I updated", "I fixed",
  "I added", "I removed", "I refactored"
- **Filler:** "Certainly", "I'd be happy to", "As an AI", "Happy to help"
- **Marketing adjectives:** "seamless", "robust", "powerful", "elegant",
  "streamlined", "polished", "enhanced", "refined"
- **AI branding:** "Anthropic", "GPT", "ChatGPT", "OpenAI", "Copilot".
  Identifiers, paths and URLs, the package name in a dependency bump, and
  GPT as a disk partition table are fine
- **Standalone "Claude":** allowed only as "Claude Code"; identifiers and
  paths such as `CLAUDE_PROJECT_DIR` or `.claude/` are fine
- **Attribution lines:** "Generated with ..." an AI tool, Claude Code
  included
- **`Co-Authored-By:` trailers**

## 7. Draft Markers

`WIP`, `FIXME`, `TODO`, `XXX`, and `DO NOT MERGE` warn but do not block.
