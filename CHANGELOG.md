# Changelog

All notable changes to the specforge plugin are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0-alpha.15] - 2026-12-26

A pinned toolchain for every worktree and branch, optional mise support, and
GitLab CI for versions from 14.0. Several checks are stricter than in
alpha.14: read "Changed" and "Upgrading" first.

### Added

- Every project-level mise config location counts (`mise.toml`,
  `.mise.toml`, `mise/`, `.mise/`, `.config/mise/`, and their `conf.d`
  directories), and ruff, black, mypy and pytest come from mise when
  declared there.
- pnpm, yarn and bun lockfiles count as pins for the node linters. Yarn
  Plug'n'Play needs `nodeLinker: node-modules`.
- `pins.sh` reports more unpinned tools in a project's CI: linter actions
  that bundle their own copy, setup actions without a version, and
  unversioned npm installs.
- `.cpf/runtime/lib/cpf-secrets.sh`: one set of secret rules for the
  pre-commit and `protect-files` hooks. New: JSON keys
  (`"password": "..."`), current AWS, GitHub, GitLab, Slack, OpenAI and
  Anthropic token formats, PEM and PGP private keys, and more names
  (`SECRET_KEY`, `apiKey`, `passwd`, typed declarations). The credential
  rule judges the value: words, labels, message keys, URLs and paths pass,
  and so do other names such as `tokenizer` or `secretName` and values such
  as `test-token-12345`.
- Pinned toolchain per worktree and branch. cpf checks in milliseconds
  whether the installed tools match the project's pins; Stop and commit
  fail with the one command to run when they do not.
  - `.cpf/runtime/pins.sh status|ensure|wait`. `ensure` runs what applies
    of `mise install`, `npm ci`, `pnpm`, `yarn` or `bun` with a frozen
    lockfile, and `uv sync --frozen`, or `toolchain.sync_command` from
    `.cpf/policy.json`.
  - A new worktree syncs by itself (git post-checkout, SessionStart and
    SubagentStart hooks), in the background inside Claude Code. A branch
    switch, pull or rebase that changes the pins is reported;
    `toolchain.sync_on_switch` makes it sync.
  - When the mise config pins Python, `.venv` is made with that Python, and
    one made with another is stale and replaced. uv would prefer a Python of
    its own. If `requires-python` or `.python-version` rules the pinned one
    out, uv chooses. cpf does not apply the `[env]` section of a mise config.
    A uv too old for `uv sync --check` makes `.venv` with the pinned Python,
    but cpf cannot tell with it that an existing one has another.
  - Every uv project of the repository belongs to it, not only one at the
    root, each with its own extras and groups. Left out are dependencies,
    fixtures, ignored directories, projects below another cpf project, and
    those whose `[tool.cpf.hooks] skip` names every tool cpf would run.
  - `ensure` keeps a uv project's extras and dependency groups and installs
    those that hold linters. Pin files that change during a sync leave the
    toolchain stale. A stopped `ensure` stops its install, and a lock left
    by a dead process never blocks.
  - Automatic syncs run only when every commit that is not on the remote's
    default branch was made in this repository, by its reflogs, or was
    synced here before, and the same holds for a checkout around this one.
    For any other branch, or with uncommitted changes, cpf prints
    one line with the reason and `pins.sh ensure`, and runs nothing of the
    checkout. The hooks run a project's `.cpf/runtime/` only when it matches
    the copy `install-hooks.sh` recorded.
- Optional mise support. When the project root has `mise.toml` or
  `.mise.toml`, the tools it pins run as the mise copy in every check at
  every boundary (agent, git, ci) and in the formatter hooks; a declared
  tool that is not installed fails the run ("run: mise install").
  `pins.sh` reads `mise.toml` and `mise.lock` as pin sources and reports
  every declared tool with its pin and resolved version. cpf only asks
  mise (`which`, `bin-paths`, `ls`); it never installs during a gate.
  Without a mise config nothing calls mise and nothing changes; with a
  config but no mise, one warning and the PATH tools (unpinned).
- `ci/gitlab/gitlab-ci-base.mise.yml`, projected instead of the default
  GitLab base when the project has a mise config: no images or package
  installs of its own, jobs inherit the host's pinned default image.
  Upgrade offers the switch with a diff; it is never applied silently.
- `commit-check.sh --title ... --gitlab-draft` strips GitLab draft prefixes
  (`Draft:`, `[Draft]`, `(Draft)`, `WIP:`, `[WIP]`), also several; the
  GitLab templates pass it. GitHub titles are checked as they are.
- Per-gate record. `verify.sh` writes one JSON record per run, at every
  boundary, to the git dir's `cpf-verify-report.json` (or
  `--report <file>`, env `CPF_VERIFY_REPORT`). It holds each gate's
  verdict, duration, file count, tool source, and the tail of a failing
  tool's output. Writing it never changes a verdict.
- CI rendering through `.cpf/runtime/report.sh github|junit|text`:
  - GitHub: a per-gate table in the job summary, and each gate as a
    collapsible log group.
  - GitLab: each gate as a collapsible log section, JUnit XML in
    `artifacts:reports:junit` (MR test widget), the JSON record as an
    artifact.
    Upgrade brings both to `ci-base.yml` and `gitlab-ci-base.yml`
    (overwrite tier). Jenkins follows in a later release.
- Pin compliance: `.cpf/runtime/pins.sh report [--json]` and
  `pins.sh check`. cpf reports how each linter is pinned and how to pin
  the rest; it never creates pins itself.
  - Pins recognized: shellcheck in `.tool-versions` with a checksum, or
    `shellcheck-py` in `uv.lock`; prettier and markdownlint-cli2 as
    exact versions in `package.json` and `package-lock.json`, installed
    in `node_modules`. The running version must match the pin.
  - Named as not pinned: the npm `shellcheck` package (it downloads the
    latest release at install time), version ranges, tools from `$PATH`.
  - The project's CI files are scanned for linter installs that bypass
    the pins (`apt-get`, `brew`, `npm -g`, `pkg@^N`).
  - `check` warns by default. With `"pins": {"severity": "error"}` in
    `.cpf/policy.json` it fails.
  - The GitHub, GitLab, and Jenkins templates run `pins.sh check` after
    `verify.sh`. Doctor and upgrade show the report.
- Built-in checksums for shellcheck 0.12.0 (the `.tar.xz` release
  assets, from GitHub's published digests; one re-hashed after download).
- A project can pin a shellcheck version cpf has no checksum for by
  adding the release checksums to `.cpf/shellcheck-checksums`.
- `lib/cpf-coverage-report.sh`: init and upgrade list tracked files that
  prettier or markdownlint support but the policy neither includes nor
  excludes, counted per extension. A CPF downstream project's policy
  seed had silently dropped 99 tsx/ts/css files that its earlier
  `prettier --check .` job covered.
- Doctor warns when a project Stop hook in `.claude/settings*.json` also
  runs `task lint`/`task test` while the policy's `verify-quality`
  orchestrator is `task`: both ran on every stop, and their concurrent
  `npm ci` runs corrupted `node_modules`. Upgrade relays the warning.
  Reported by a CPF downstream project.
- `"node": {"root": "<dir>"}` in `.cpf/policy.json` names where the node
  linters are pinned and installed, for monorepos whose tooling lives in
  a subdirectory such as `frontend/`. The runtime, `pins.sh`, and the CI
  templates' `npm ci` use it. Reported by a CPF downstream project.

### Changed

- A mise config that mise refuses (untrusted, invalid, or a failing
  command) fails at every boundary; tools used to come from `PATH`
  instead. So does a pinned tool that `mise.local.toml` or an environment
  variable moves to another version.
- With the `task` orchestrator, a failing `task test` or a missing `task`
  binary fails the gate. `test_failures: "warn"` opts out of the former.
- CI runs ESLint, ruff, black, gofmt, go vet and the YAML check over all
  tracked files, as the commit hook does for staged ones. Existing findings
  will fail. Narrow them with an `eslint`, `ruff`, `black`, `go` or `yaml`
  section in the policy.
- Linters run from one place, with the policy's files, excludes and
  severity, at Stop, commit and CI and with every orchestrator. Stop lints
  the files that differ from HEAD instead of the whole project.
- When a linter's configuration, its part of `.cpf/policy.json` or its
  pinned version differs from HEAD, Stop and commit check all of its files,
  as CI does. Findings in unchanged files show up locally then, and such a
  commit takes longer. Deleting a Go file vets all packages.
- A linter's severity comes from its own section; the severity of
  `verify-quality` is the default without one. In existing projects
  `shellcheck` set to `warning` now warns where it failed, and set to
  `error` it now fails where it only warned.
- ruff, black, mypy and pytest run through uv only when `uv.lock` lists
  them, never from `PATH`. Services with only a `requirements.txt`, and
  projects whose linter is installed in a parent project, are linted at
  commit and CI too, so new findings can appear.
- Linter configuration above the repository and in the user's home does not
  count, for checks and formatters alike, since CI does not have it. Files
  that were checked with such a config can show new findings.
- ESLint and TypeScript can be pinned with mise, and TypeScript follows
  `on_missing_runner`.
- mypy, pytest and cargo run in the service's directory, so its own
  configuration applies. ESLint configs in a directory without a
  `package.json` are used.
- `src/**/*.js` in a policy selects `src/a.js` too. Files directly in `src/`
  were skipped without a word, so new findings can show up.
- ESLint runs with its own default settings: a suppressions file counts only
  where ESLint looks for it by itself. Exclude files with old findings in the
  `eslint` section of the policy.
- Policy globs accept `{a,b}`; they matched nothing before. A range or an
  unclosed brace is refused.
- The built-in walk names nested projects whose tests it does not run, and
  fails per `on_missing_runner`. Use the `task` or `custom` orchestrator to
  include them. So does a Python project that has tests but no pytest;
  projects with only a `requirements.txt` run pytest from their `.venv`.
- Stop fails, as commit and CI do, when jq is missing or does not run; it
  let the stop through unchecked. The message names the cause: `mise trust`,
  a shim without a version, or how to install jq.
- A linter that cannot start (no node, a broken environment) is reported as
  a missing tool, not as findings.
- The Stop formatter never changes the index. It names files that were
  staged before they were formatted.
- Toolchain messages at session start are shown to the user, too.
- A long output of a failing check shows its first errors as well as its end,
  and where the full output is.
- The message for a missing Python tool names the cause and the command.
- `pins.sh report` scans only the CI files of the project's platform
  (`.specforge-ci-platform`), and names the directory to set as `node.root`
  when the node linters are pinned below the root.
- `golangci-lint` runs only where the project configures it (`.golangci.*` or
  mise, not `.tool-versions`), and fails per `on_missing_runner` when it is
  configured but missing. Otherwise `go vet` runs.
- Lockfiles written by npm, pnpm, yarn and bun are no longer
  format-checked, formatted, or parsed as YAML, unless a policy include
  names them.
- CI installs the node linters with the project's own package manager
  (npm, pnpm, yarn or bun) from its lockfile, without lifecycle scripts. A
  project with a lockfile must declare `prettier` and `markdownlint-cli2`;
  Yarn 2 or later needs `packageManager` or `yarnPath`.
- The default GitLab base no longer sets `default: image:`, which clashed
  with a top-level `image:` in the project's file. Upgrade offers to put
  the image into that file when jobs of the project relied on it.
- A file you keep during an upgrade is listed by every upgrade and by doctor
  until it is merged. The record is `.cpf/kept-files.txt`. For the files
  that upgrade only suggests, a "no" holds until their template changes.
- cpf's own files in a project (`.cpf/runtime`, `scripts`, `upstream-cache`,
  `pending`) are never linted or formatted. A script of your own belongs
  outside these directories.
- GitLab: cpf picks the CI base by the version of the project's GitLab.
  - 16.10 or later gets the `current` level, where a newer push also
    cancels the running checks of a merge request, unless a job of the
    project that is not `interruptible` has started; upgrade names those
    jobs. Every other version from 14.0 gets the `safe` level, with the
    same checks.
  - The version comes from `.cpf/gitlab.json`, from `glab` when it is signed
    in for the project's GitLab, or from the user. When it is not known, the
    level is `safe`. The `summary` job notes when a project could move up.
- GitLab with mise: init, upgrade and doctor check that the mise config
  provides node, jq, shellcheck and uv, and print the lines to add. The job
  names the config when one is missing. A project gets one mise image pin.
- GitLab: before upgrade offers a default image for the project's own jobs, it
  follows their `extends:` and anchors, and it never offers one on the mise
  base.
- GitLab: checks that have started on the default branch are not
  cancelled. The cpf jobs ignore the host's
  default `before_script` and `after_script`, and in the default base its
  `image`: set `checks: image:` instead.
- With a `uv.lock`, the GitHub, Jenkins and default GitLab templates run
  `uv sync --frozen`. A project whose dependencies do not build in CI
  fails there.
- The GitHub and Jenkins templates install the tools of a mise config when
  the project has one.
- The GitHub templates pin every action by commit and run on
  `ubuntu-26.04`, with node from the project's version file. checkout and
  setup-node move from v6 to v7, attest-build-provenance from v2 to v4:
  check that self-hosted runners and GitHub Enterprise Server support them.
  In the release workflow only the release job can write.
- ESLint and formatter findings are errors at every boundary. ESLint runs
  only where the project has a config for it.
- Commit rules reject `Claude's`, `**Claude**` and "Generated with ..."
  lines, stars and flag emoji; a plain check mark is allowed. New PR titles
  on GitHub may have 65 characters, which leaves room for "(#N)". GitLab adds
  no number: merge request titles may have 72.
- In a project without a `.cpf/` directory the plugin checks, formats and
  installs nothing any more: not after an edit, not at the end of a turn, not
  at the start of a session. One message per session says so. Before, it linted
  the whole repository and reformatted edited files, also in a project with
  another quality gate. Run `/cpf:specforge init` to get the checks, or
  `upgrade` in a project set up before alpha.12. The guards against dangerous
  commands and edits of sensitive files, and the pull request rules, work
  everywhere.
- After a Stop hook has blocked, the next stop is let through unchecked, as
  before; a message now says so.
- `cpf-policy.sh validate` rejects unknown top-level keys and wrong types,
  and accepts `test_failures`. The checks warn about unknown fields and wrong
  values in the policy: a misspelled `include` could turn a linter off.
- On main, commits with only deletions or renames are blocked too.
- A linter that `.cpf/policy.json` turns on, with files to check but no
  installed copy, fails at Stop and commit as it already did in CI. Before,
  those files went unchecked with a warning. Install and pin the tool, or
  remove the hook from the policy. An installed but unpinned copy still
  only warns.
- `hooks.verify-quality.on_missing_runner` accepts `fail`, the default when
  the key is absent and the value in new projects. alpha.14 wrote `warn`
  into every policy: upgrade shows which tools are missing and offers to
  change it. Without an answer it stays. It recommends `warn` when CI cannot
  install the project's Python linters, because they are declared without
  `uv.lock` or mise, or because the project keeps an older CI file.
- The GitLab base pins every image by tag and digest instead of
  `node:22-slim` and `alpine:latest`. `NODE_VERSION` stays as a variable
  for host jobs but no longer selects the image.
- `validate-bash` parses the command instead of matching text in it.
  - It no longer blocks text that only mentions a command (commit
    messages, heredocs, grep patterns, PR bodies), `curl ... | shasum`,
    `docker run --rm /`, `git clean -ndf`, or `dd` to an image file.
  - It now catches quoted and `${HOME}` targets of `rm`, targets after
    the first, `curl` piped to `sudo bash`, `zsh` or `/bin/bash`,
    `bash -c "$(curl ...)"`, whole-tree `git checkout HEAD .` and
    `git restore --worktree .`, `git checkout -f`,
    `git switch --discard-changes`, `mkfs -t`, and `dd` or redirects to
    raw disks.
  - Force pushes: `-f`, `--force`, short clusters containing `f`, and
    `+refspec` are blocked; `--force-with-lease` and
    `--force-if-includes` are allowed. `--mirror` and remote deletion of
    main, master, trunk or develop are blocked too.
  - A missing or broken `jq` no longer turns the guard off.
  - A download piped into a shell inside `( )`, `{ }`, `if` or a loop,
    `cd / && sh -c '...'`, `find` deleting from a system directory or home,
    brace and wildcard forms of `rm` targets, and `git rebase --exec` are
    caught. So are commands that reach a shell through a printf format, a
    group, `<( )`, `>( )`, an escaped heredoc, tmux, screen, systemd-run,
    `npx -c` or `npm exec -c`.
  - Quotes inside `"${...}"` are read as bash, zsh and POSIX shells each do.
  - A command that ends inside an open quote or group is judged line by
    line.
  - It is a safety net against accidents, not a sandbox; the limits are
    in the file header.
- `protect-files` blocks secret-file names (`.env`, keys, certificates,
  credential files, `.ssh`/`.gnupg`/`.aws`/`.gcloud`) and scans the
  content of every write for secret material. Names that only contain a
  word such as password or token (`test_reset_password.py`,
  `token_bucket.py`) are no longer blocked. `.env.example`,
  `.env.sample`, `.env.template`, `.env.dist` are allowed; their content
  is still scanned.
- The guard hooks (`validate-bash`, `validate-pr`, `protect-files`) block
  when their input is cut off, cannot be read, or names a command or file
  that cannot be read to its end, and on any internal error; before,
  `trap 'exit 0' ERR` allowed on any error. Input that names neither is
  still allowed.
- The formatter hooks run the project's installed prettier
  (`node_modules/.bin`), never `npx`, which can download the newest
  version. They run from the project root and format only files that the
  policy's include and exclude select: with the default policy no longer
  `.ts`, `.js`, `.css` or `.html`. Ignored files, symlinks,
  `node_modules/` and files outside the project are left alone. A policy
  without an `include` for prettier turns it off.
- `verify.sh` reports an unpinned linter as a warning at every boundary
  instead of a note. Warnings never block a stop, a commit, or CI.
- A declared pin that is not honored is a broken pin, distinct from no
  pin: the `.tool-versions` shellcheck cannot be installed, a locked
  `shellcheck-py` has no environment, or `package.json` pins a node
  linter that is not installed. `verify.sh` fails at every boundary and
  never runs an unpinned fallback: a fresh worktree without
  `node_modules` used to pass the agent and git boundaries with "files
  not checked", or with a different globally installed version. The
  failure names the install command. `pins.sh check` fails on broken pins
  whatever `pins.severity` says; `severity` governs undeclared pins
  only. Reported by a CPF downstream project.
- A node linter in `node_modules` that `package.json` does not declare
  (for example a CI fallback install) counts as unpinned.
- Dependabot PR titles fit the 72-character squash subject. Dependabot
  cannot template titles, and a group with one update is titled "bump
  <dep> from <a> to <b> in the <group> group". The scaffold's
  `dependabot.yml` files drop the `(deps)` scope and use short group
  names (`gha`, `js`, `py`, `rs`, `go`). As a safety net,
  `commit-check.sh --title-length warn` reports an over-long title as a
  warning, and the GitHub commit-standards job passes it for PRs opened
  by `dependabot[bot]`; every other title rule still applies.
- The default policy for new projects excludes OpenTofu/Terraform
  provider caches (`.terraform/**`, `**/.terraform/**`) from prettier
  and markdownlint. Existing projects add the globs to their own
  `.cpf/policy.json`, which upgrade never overwrites. Reported by a CPF
  downstream project.
- shellcheck resolves `shellcheck-py` from `.venv` or `uv run --frozen`
  when `uv.lock` lists it.
- Doctor install hints for prettier, markdownlint-cli2, and shellcheck
  describe how to pin them instead of `npm install -g`, brew, or apt.

### Security

- A shellcheck version in `.tool-versions` must be `X.Y.Z`. A path in it
  could run a program from the checkout, also in an automatic sync of a
  branch nobody had reviewed.
- Automatic toolchain syncs decide with git alone whether a branch is
  trusted, before any tool runs that could read or be part of the checkout.
- The pre-commit secret scan skipped files with a space or a non-ASCII
  character in their name, and renamed files. It covers them now, and a
  file it cannot read blocks the commit.
- Guard checks missed matches near the start of large inputs. Under
  `set -o pipefail`, `echo "$x" | grep -q PAT` exits on the first match,
  `echo` then dies of SIGPIPE, and the check reads "no match"
  (shellcheck SC2337). Affected, now fixed:
  - the pre-commit secret scan (AWS, OpenAI, GitHub, GitLab, Slack keys,
    password/token assignments, credential paths): a key on line 1 of a
    400 KB file was missed in every run;
  - `validate-bash` (13 dangerous-command checks), `protect-files` (3),
    `validate-pr` (recognising `gh pr create`). On Linux, `validate-pr`
    also passed a command over 128 KB to python3 as one argument; the
    call failed and the hook allowed the PR unchecked. The command now
    goes through a file;
  - commit-check's standalone "Claude" rule on long texts, the CI-file
    scan in `pins.sh`, the per-service opt-out in `verify.sh`, and a
    doctor helper.
- The guards now use `grep -q PAT <<<"$x"`.
  `scripts/test-pipefail-guards.sh` checks each with a match on line 1 of
  400 KB and rejects new pipes into `grep -q`.

### Fixed

- `commit-check.sh --range` passed when git could not read the range, and
  GitLab's shallow clone held only the last 20 commits of a merge request.
  An unreadable or incomplete range fails now, and the GitLab bases
  fetch the full history. `--text-file` fails on a file it cannot read.
- The GitLab `host-ci` conversion wrote broken YAML for some layouts. It
  now handles them or refuses the file and says why.
- Tool output with special characters could break the GitHub job summary or
  the JUnit report.
- Hooks waited forever when they were started with stdin closed.
- `doctor.sh` without an enabled cpf plugin stopped with an error. It says
  so and still runs the checks that need no plugin.
- The shellcheck download left a temporary directory behind.
- uv projects without ruff or pytest failed at Stop and CI.
- black's own excludes and `hooks.black.exclude` were ignored at commit and
  CI.
- Stop ran the tests of git-ignored directories, `vendor/` and fixtures.
- Broken YAML listed in `.prettierignore` passed without PyYAML.
- A background process that a test left running held the gate.
- `pins.sh ensure` finds npm, node, uv, Python and others that exist only as
  mise shims, and does not pass the shell's `VIRTUAL_ENV` to uv.
- The git hooks, which all worktrees share, run a branch's own hook when that
  branch has an older cpf release. They refused every commit there.
- A missing mise tool gives one line instead of two, and a Stop that waits for
  a sync uses the tools it installed.
- `install-hooks.sh` printed a bogus hook name in a terminal.
- `pins.sh report` ignores GitLab files that are not included any more, and
  doctor finds linters installed in the project.
- `install-hooks.sh` switched off the hooks of husky, and husky removed
  cpf's. It leaves the hooks of husky and lefthook alone now, prints the
  lines to add, and exits 3 until they are there. `--check` reports missing
  hooks; doctor and the session start show it.
- A project below the top of the repository stayed "stale" for good and
  could not commit. One repository can hold several cpf projects.
- A plain hook that `install-hooks.sh` had chained in a committed hooks
  directory stays active, and the script exits 3 when no hook runs.
- The toolchain check is right for yarn 1 peer dependencies, npm packages
  that are also optional, and yarn 4 without `node_modules`.
- A dependency missing from the lockfile read as "current" (npm workspaces,
  pnpm), and any edit of `package.json` as stale (yarn, bun).
- A partly staged commit downloaded Git LFS files. They are not linted any
  more.
- Go modules that `go.work` does not list were skipped without a word.
- A service with its own `[tool.ruff]` did not find the ruff at the root.
- `diff.relative`, black's `include`, YAML that prettier skips, and
  git-ignored links gave wrong verdicts.
- Stopping a check left its processes running.
- `install-hooks.sh` stopped at a hook that is a symlink to the cpf source.
  It replaces the link with a copy.
- On macOS with the system bash (3.2), committing a correctly formatted
  file always failed.
- Commits are checked as staged: unstaged edits and untracked files no
  longer change the result, and renamed or deleted-on-disk files are
  checked.
- A broken `.cpf/policy.json`, a git error, or an internal error passed
  with nothing checked. Each fails now and says why.
- A failing tool whose output was not valid UTF-8 let the Stop gate pass.
- `validate-pr` checks multi-line `gh pr create` commands, all title and
  body flags (`-t`, `-b`, `--body-file`, `=` forms, heredocs), `gh pr new`
  and `gh pr edit`, and text after an apostrophe. It ignores text that
  only mentions these commands.
- Commit rules accept `feat!:`, git's Revert subjects, leading blank lines,
  `git commit -v`, and dependency bumps of packages with an AI vendor's
  name. `fixup!`, `squash!` and `amend!` pass locally and fail in CI.
- False failures: a Go file at the root of a nested module, ESLint 9 in a
  monorepo, multi-document YAML and GitLab `!reference` tags, symlinked
  Markdown files, and very large repositories.
- The formatter hooks looped on a relative path, skipped non-ASCII file
  names, and ignored the `.cpf` of a project inside a monorepo.
- A `jq` or `python3` that exists but does not run no longer switches a
  hook off silently.
- `git merge` and `git pull` with git's own message ("Merge branch ...")
  were rejected by the commit-msg hook. They pass now, only while a merge
  is in progress. CI's `--range` check exempts only real merge commits with
  such a subject; before, any body line starting with "Merge " was enough,
  and an ordinary commit titled "Merge branch ..." passed.
- On macOS with Apple's tools, pre-commit rejected every binary or
  non-UTF-8 file, and commit and PR checks took minutes on long or
  non-Latin texts.
- Package names (`enhanced-resolve`, `polished`, `gpt-tokenizer`), paths and
  code spans no longer count as marketing adjectives or AI branding.
- Amending a merge commit gives the same verdict as CI.
- pre-commit scans 1,000 small files in about a second instead of twenty.
- The guard hooks block when no new process can be started; the call was
  allowed.
- A fresh `/cpf:specforge init` wrote a `.cpf/policy.json` that failed the
  project's own prettier gate. The orchestrator choice is now set with
  `lib/cpf-set-orchestrator.sh`, which keeps the file's layout.
- A project set up at alpha.12 or later was shown the alpha.12 migration
  guide on its first upgrade. The migration is recorded instead.
- `doctor.sh` mangled a project path containing `&` on bash 5.2 or later.
- The pre-commit credential rule missed single-quoted values and any
  value containing an "s" on macOS (BSD grep reads `\s` inside brackets
  literally). It uses POSIX classes now and skips variable references
  such as `"$TOKEN"`.
- Run bare from a terminal, `doctor.sh` could not find
  `doctor-registry.json`. It asks `claude plugin list --json` which cpf
  install is enabled for the project.
- The required `summary` job in the GitHub CI template passed when a
  check job was cancelled or timed out: it runs under `always()` and
  failed only on `failure`. It now fails on any result but `success`.
  Upgrade brings this to `ci-base.yml` (overwrite tier).
- GitHub CI runs for the same PR could overlap (PR `edited` events re-run
  CI on the same commit), and the last to finish set the status. The
  scaffold `ci.yml` now has a concurrency group that cancels superseded
  PR runs; every other run has a group of its own, since GitHub cancels a
  waiting run in a shared group. `ci.yml` is project owned (skip tier):
  existing projects set the group by hand to
  `ci-${{ github.event.pull_request.number || github.run_id }}`.
  GitLab lint jobs are `interruptible`, so auto-cancel can stop redundant
  MR pipelines; the release job is not.
- Go checks in the built-in verify walk never failed the run. `go vet`
  and `go test` ran in a subshell, so a failure printed FAIL but the
  count was lost and `verify.sh` passed. They now run in the parent
  shell (`run_check --in <dir>`). Behaviour change: existing `go vet`
  findings and failing Go tests now fail the Stop gate where they used
  to pass.
- Test runs in the built-in walk fail the gate: `go test`, `cargo test`
  (which now runs the tests, not only compiles them), `npm test`, and
  pytest. A project can opt out with
  `"hooks": {"verify-quality": {"test_failures": "warn"}}` in
  `.cpf/policy.json`, which counts a failing test run as a warning.
  Missing tests still follow `on_missing_tests`; lint and
  type checks are not affected.
- A Go module with no packages (a `go.mod` that only pins tools) is
  skipped instead of failing `go vet ./...` with "matched no packages".
  Only a successful, empty `go list` counts: a broken `go.mod` is still
  vetted and fails.
- In a git worktree, the Stop hook `format-changed` rewrote files in the
  primary checkout. It listed changed files in the worktree the shell was
  in, then formatted the same paths under `CLAUDE_PROJECT_DIR`, another
  branch's working copy. The plugin hooks now resolve one checkout: the
  shell's, when it is a worktree of the project, else
  `CLAUDE_PROJECT_DIR`. `format-changed` takes its file list from that
  checkout; `verify-quality` and `validate-pr` run its runtime;
  `post-edit` reads policy and tool pins from the edited file's checkout.
- A `.tool-versions` shellcheck version without a checksum, or a failed
  download, silently fell back to the shellcheck on `$PATH`. The reason
  is now shown on the warning.
- The runtime's `lib/` was not committed in projects whose `.gitignore`
  has a bare `lib/` line (the GitHub Python template), so CI and fresh
  clones ran `verify.sh` without its libraries. The scaffold now ships
  `.cpf/.gitignore`, which keeps `runtime/lib/` in.
  Reported by a CPF downstream project.
- The Jenkins template installs `curl` and `xz`, which the pinned
  shellcheck download needs.
- The policy migration (`cpf-migrate-alpha12.sh`) no longer picks
  `skip` without a terminal, which is how upgrade runs it, and records
  the migration as applied. Without `CPF_MIGRATE_ANSWER`, or with an
  unrecognized answer, it prints the question and exits 4 unmarked;
  upgrade relays the question. It recommends `infer` when the project
  has lint configs, since `defaults` does not carry over their excludes.
  Reported by a CPF downstream project.
- New and upgraded projects failed their first commit and CI when their
  shellcheck was not the version cpf is developed with.
- Questions that nobody answered during an upgrade come up again at the next
  one, also at the same version.
- An upgrade from alpha.10 to alpha.14 that kept an edited `pre-commit`
  could not be committed.
- The policy migration stopped halfway with the bash of macOS (3.2), and the
  policy it wrote failed the project's own prettier gate.
- The commands of `/cpf:specforge` relied on environment variables that
  Claude's shell calls do not have. They carry the full paths now, and the
  helpers refuse an empty project directory.
- Init and upgrade keep a project's own ignore lists and prettier config,
  and show what changes before writing.
- `report.sh` wrote an empty JUnit report without jq or without a usable
  record. It has one failing case with the reason now, and no report holds
  terminal codes.
- Upgrade no longer removes the executable bit of a file, and a
  `.cpf/pending/` copy left from another branch no longer counts as a kept
  file. A file kept with alpha.14 is asked about once more.
- Upgrade reports a directory or symlink in the way of a file, restores a
  lost executable bit, and leaves a project's own `scripts/doctor.sh`
  alone.
- GitLab: `commit-standards` checks exactly the commits a merge request
  adds, also from a fork's own default branch, from an outdated fork, and in
  merged results and merge train pipelines. Jenkins: the same for Bitbucket
  Cloud pull requests from forks.
- Init adds the GitLab base to an existing `.gitlab-ci.yml` only after
  checking its stages, workflow rules, job names and images, and shows the
  whole change first.
- Upgrade no longer deletes a project's own stages from its `Jenkinsfile`.
  It offers a merge or keeps the file.
- The GitHub workflows get the repository's default branch instead of
  `main`. Upgrade reports workflows that leave it out.
- Answering `skip` to the policy question holds for the whole upgrade.
- A project with several GitLab instances gets the `current` level only when
  all of them are 16.10 or later.
- GitHub: a manual run checks the branch's commits instead of passing
  without a check; `merge_group` is supported; a `packageManager` field
  without a root lockfile no longer fails the job.
- CI installs the uv extras and dependency groups that hold linters or
  pytest, and handles bun with `ignore-scripts=true`, non-ASCII `uv.lock`
  paths, and `devEngines` without a lockfile.
- Upgrade reviews CI files only for the project's CI platform. A GitHub
  project was offered a Jenkinsfile. Reported by a CPF downstream
  project.
- The commit and PR prose rules block "my changes", "beautified", and
  "improved efficiency". Reported by a CPF downstream project.
- The Taskfile orchestrator puts `~/.cargo/bin` on `PATH`, as the legacy
  checks did. Without it, `task lint` and `task test` failed with exit
  127 in the Claude Code Stop hook for Rust projects. Reported by a CPF
  downstream project.
- On a branch cut before `.cpf/runtime/` existed, the shared git hooks
  skipped lint (`pre-commit`) and every commit rule (`commit-msg`) and
  suggested re-running upgrade. Both now fail and say to rebase onto the
  default branch, or to commit with `--no-verify`. The forbidden-file
  and secret checks still run first. Reported by a CPF downstream
  project.

### Upgrading

- After upgrading, Stop and commit can be blocked where they passed
  before: a configured but missing linter, or tools that do not match the
  lockfile. Failing tests block Stop only; neither the commit hook nor cpf's
  CI job runs them. Each message names the fix.
- `install-hooks.sh` keeps hooks other tools installed (git-lfs) and runs
  them first; it no longer overwrites them. A cpf hook it replaces is kept as
  `<hook>.cpf-previous`: move rules of your own out of it.
- Projects that came from alpha.10 may still have the old copies
  `scripts/hooks/`, `scripts/install-hooks.sh` and `scripts/doctor.sh`.
  cpf no longer uses them, and shellcheck 0.12 reports the old
  `doctor.sh`. Every upgrade now names them; delete them unless something
  of yours still calls them.
- Rerun `.cpf/scripts/install-hooks.sh` after upgrading: the copies in
  `.git/hooks` keep the old secret scan until they are reinstalled.
- Projects that kept a local here-string fix for the secret scan, or a
  local mise patch in `.cpf/runtime/`, get the new upstream files in
  `.cpf/pending/`: take them and drop the local patch.
- `.cpf/.gitignore` and `.cpf/runtime/pins.sh` arrive as new files.
- GitLab: upgrade may ask for the version of your instance (Help page).
  Commit `.cpf/gitlab.json`, and move an image meant for cpf's checks from
  `default:` to `checks: image:`.
- GitHub with a default branch other than `main`: correct `ci.yml` and
  `codeql.yml`; until then they never run.
- Commit `.cpf/kept-files.txt` when upgrade writes it.
- GitLab and Jenkins do not check a title edited after the pipeline ran:
  run the pipeline again before merging.
- GitHub with a merge queue: add `merge_group:` under `on:` in `ci.yml`.
- If upgrade lists ignore entries that the policy lacks, add them to the
  policy or confirm dropping them.
- Automatic toolchain syncs need the hooks of this version: rerun
  `install-hooks.sh`.
- `.cpf/scripts/install-hooks.sh` writes `.git/hooks`, which every
  worktree of the repository shares. Run it after the upgrade is merged,
  or other worktrees' branches get hooks that need `.cpf/runtime/`.
- Until the new `commit-msg` hook is installed, an alpha.10 hook rejects
  commit messages that mention `.claude-plugin/` or `CLAUDE.md`,
  including the upgrade's own commits.

## [0.1.0-alpha.14] - 2026-09-27

One checks runtime for every boundary, and a safe upgrade path from
alpha.10. Upgrade to this release rather than alpha.12 or alpha.13.

cpf's checks used to be implemented separately in the Claude Code hooks,
the git hooks, and each CI template (shellcheck in six places, prettier
in five, the commit rules in four), and the copies had drifted. They
now live once, in a runtime projected into each project at
`.cpf/runtime/`:

- `verify.sh --boundary agent|git|ci [--staged]` runs every check.
- `commit-check.sh` holds the commit and PR rules.

The Claude Code Stop and PR hooks, the git `pre-commit` and
`commit-msg` hooks, and the GitHub, GitLab, and Jenkins templates only
call these, so a change that passes at one boundary passes at the next
(tested per boundary).

### Behavior changes (read before upgrading)

- **Each project runs the runtime it committed.** The plugin hooks use
  the project's `.cpf/runtime/`. A plugin update changes nothing in a
  project until that project runs `/cpf:specforge upgrade` and merges
  the result; the Stop hook prints a one-line note when the plugin
  ships a newer runtime. Projects without `.cpf/runtime/` use the copy
  bundled with the plugin.
- **The Stop hook and `pre-commit` also run prettier and markdownlint**
  when `.cpf/policy.json` has a section for them, as CI always did.
  Without a section, the tool is not run. A project with existing
  markdown or formatting debt will have Stop blocked until it is fixed;
  set `"severity": "warning"` on that tool's policy section to report
  instead of block while the debt is paid down. The Stop hook checks
  tracked and untracked (not ignored) files, so a stray scratch file
  can block too; `pre-commit` checks only staged content.
- **CI fails when a linter the policy needs is not installed** instead of
  passing by skipping it. Locally (Stop, `pre-commit`) a missing tool is
  a warning.
- **CI templates** have one `checks` job instead of separate
  markdownlint, prettier, and shellcheck jobs; `summary` is still the
  only job to require. Node linters come from `package-lock.json` when
  present. Put project-specific jobs in the host `ci.yml` /
  `.gitlab-ci.yml` / Jenkinsfile stage marker, not in the managed base
  file.
- **Release templates** check the tag against `.claude-plugin/plugin.json`
  and attach a plugin tarball only when that manifest exists; other
  projects no longer fail every tag build.
- **Scaffold CODEOWNERS and issue templates** are project-neutral
  (`@OWNER` placeholder) instead of copies of this repository's own.
- The runtime never lints its own files under `.cpf/runtime/`.

### Upgrading from 0.1.0-alpha.10, alpha.12, or alpha.13

1. Update the plugin: `claude plugin update cpf@specforge`, then
   `/reload-plugins` in open sessions.
2. On a clean branch, run `/cpf:specforge upgrade`.
   - The runtime arrives as new files under `.cpf/runtime/`.
   - Git hooks from alpha.10 at `scripts/hooks/`,
     `scripts/install-hooks.sh`, and `scripts/doctor.sh` are adopted
     to their `.cpf/scripts/` paths, local edits included. The old
     files are listed as no longer used.
   - Managed files that match any released cpf version are upgraded
     without a prompt. Files with local edits show the diff and
     `[keep/replace]`, defaulting to keep. The new version goes to
     `.cpf/pending/<path>`.
   - Answer the CI platform prompt, and accept or reject each
     review-tier diff.
3. Merge what you want from `.cpf/pending/` by hand, then delete it.
   A kept `pre-commit`, `commit-msg`, or CI base file does not call the
   runtime until you merge the new version; for alpha.10 projects the
   new `pre-commit` already includes the `.env` template and ruff
   fixes. Re-run `.cpf/scripts/install-hooks.sh` after changing a hook.
4. Review `git diff`, run lint and tests, commit, and open a PR.

### Fixed

- Upgrade adopts files that moved between releases
  (`upgrade-tiers.json` `relocations`). A project's edited
  `scripts/hooks/pre-commit` is no longer silently replaced by a fresh
  `.cpf/scripts/hooks/pre-commit`.
- Without a cached baseline, a managed file that matches a released cpf
  version is treated as untouched and upgraded without prompting
  (`lib/cpf-known-upstream.json`, generated from the release tags by
  `scripts/gen-known-upstream.sh`; CI fails when it is stale).
- Scaffold `pre-commit`:
  - `.env.sample`, `.env.example`, `.env.template`, and `.env.dist`
    can be committed.
  - The YAML check prefers the project's `.venv` python and skips when
    PyYAML is unavailable instead of failing every YAML file.
  - ruff resolves the project's pinned copy (`.venv`, else
    `uv run --frozen`), never `$PATH`, and runs `format --check` as CI
    does.

  Reported by a CPF downstream project.

- The per-edit formatter resolves ruff, black, and autopep8 the same
  way instead of using `$PATH`.
- `ci/gitlab/gitlab-ci-base.yml` is upgraded again. It was also
  covered by the plugin-cache prefix `ci/gitlab/`, which upgrade skips.
- The `commit-msg` emoji check never ran: its argument was parsed as a
  separate command after the heredoc. Identifiers and paths that
  contain the product name (`CLAUDE_PROJECT_DIR`, `.claude/`) no
  longer count as a standalone mention.
- The Bash guard (`validate-bash.sh`) did not block `rm -rf /` on Linux:
  its pattern ended in `\b` right after `/`, which GNU grep never
  matches, while other greps also blocked ordinary paths such as
  `/tmp/build`. Targets must now end the argument.
- The scaffold GitHub CI never started in repositories with GitHub's
  restricted default token: `ci-base.yml` asked for `pull-requests:
read`, more than the calling `ci.yml` granted, so every run ended in
  `startup_failure`. The base now asks only for `contents: read`, and
  the host `ci.yml` grants it explicitly. Projects that keep a local
  `ci-base.yml` should drop that line too.
- Scaffold `codeql.yml` grants `actions: read`; without it the analyze
  step failed in private repositories.
- Scaffold `dependabot.yml` enables only GitHub Actions by default; npm,
  pip, cargo, and gomod are opt-in (an ecosystem without its manifest
  failed every Dependabot run).
- The scaffold host `ci.yml` re-runs on PR title edits, so a corrected
  title clears commit-standards.
- At the ci boundary the runtime lints committed files only; installed
  dependencies (`node_modules/`) and build output are never in scope.
- Commit-standards jobs run both the commit and the PR-title check and
  report every problem before failing.
- The upgrade migration no longer reports untouched copies of
  `prompts/`, `.specify/WORKFLOW.md`, or `ci/principles/` as customized
  when they match a released version.
- `install-hooks.sh` works in git worktrees and honors `core.hooksPath`
  (it assumed `.git/` is a directory).
- `.cpf/pending/` ignores itself (`.cpf/pending/.gitignore`), so merge
  aids never reach commits or lint scope.
- The asset resolver, `doctor.sh`, and the skill's commands resolve
  plugin files from the install root that Claude Code sets.
  `cpf_resolve_asset` previously failed for every template when the
  variable was set.

## [0.1.0-alpha.13] - 2026-09-27

Upgrade safety: `/cpf:specforge upgrade` no longer discards local
edits or rewrites lint configs the policy does not own. Projects on
alpha.10 should upgrade to this release rather than alpha.12.

### Upgrading from 0.1.0-alpha.10 or alpha.12

1. Update the plugin: `claude plugin update cpf@specforge` (or
   `/plugin`, Installed, cpf, Update now), then `/reload-plugins` in
   open sessions. Check that
   `~/.claude/plugins/cache/specforge/cpf/0.1.0-alpha.13/` exists.
2. On a clean branch, run `/cpf:specforge upgrade`.
   - A project without `.cpf/policy.json` is asked
     `[defaults/infer/skip]`. `infer` builds the policy from the
     existing `.prettierignore` and `.markdownlint-cli2.yaml`.
   - Answer the CI platform prompt (`Y` keeps the current one).
   - For each overwrite-tier file with local changes (or no cached
     baseline, which is every file from alpha.10), you see the diff
     and `[keep/replace]`. The default is keep: your file stays and
     the new version is written to `.cpf/pending/<path>`.
   - Review-tier files show a diff; accept or reject each one.
3. Merge anything you want from `.cpf/pending/` by hand
   (`diff -u <path> .cpf/pending/<path>`), then delete `.cpf/pending/`.
4. Review `git diff`, run your lint and tests, commit, and open a PR.

Lint configs: a tool whose section is missing from
`.cpf/policy.json` keeps its config file untouched. For
markdownlint, only the `ignores:` list is managed; your rule block is
kept.

### Fixed

- Upgrade never silently overwrites a locally edited overwrite-tier
  file (git hooks, `install-hooks.sh`, `doctor.sh`, `ci-base`
  workflows). The last projected version is cached at
  `.cpf/upstream-cache/<path>`; edited files, and files with no
  cached baseline, are kept, and the new version goes to
  `.cpf/pending/<path>` (new `lib/cpf-managed-file.sh`).
- Config generation no longer empties `.prettierignore` or the
  markdownlint ignores when the policy has no section for that tool,
  and no longer replaces the host's markdownlint `config:` rules.
  Only the `ignores:` block is regenerated.
- The migration guide's `infer` option reads double-quoted, plain,
  and flow-form markdownlint ignores. It previously dropped them.
- `verify-quality` runs shellcheck's `find` from the project root, so
  exclude globs match root-relative paths as in `ci-base`. A project
  inside an in-tree worktree directory is no longer excluded
  wholesale. A pass that matches no files now prints
  `Shellcheck (0 files; ...)` instead of nothing. The per-edit
  formatter matches excludes the same way.
- Commit standards now check the PR title, which becomes the
  squash-merge subject on main. Same rules as commits, with the
  length budget reduced by the "(#N)" suffix GitHub appends; a
  title that is too long fails instead of warning. The check
  re-runs when the title is edited. Applies to this repo's CI and
  the scaffold `commit-standards.yml`.

## [0.1.0-alpha.12] - 2026-09-27

Hook policy, orchestrator dispatch, per-service Python runner
resolution, scaffold reorganization (Spec A), plus the ci-base
polyglot fixes. There is no alpha.11 release: the alpha.11 content
(#47) was never tagged and ships here. The version is alpha.12
because the Spec A migration guide is keyed to
`migrations["0.1.0-alpha.12"]` and only runs when the plugin
version is at or above that key.

### Behavior changes (read before upgrading)

The `verify-quality` Stop hook no longer runs Python tools from
`$PATH`. It resolves each tool per service from
`<service>/.venv/bin/<tool>`, falling back to
`uv run --frozen --project <service> <tool>` when a `uv.lock`
exists. Before this release, tools not on `$PATH` were silently
skipped. On upgrade, a Python service may start running:

- **pytest** on every Stop, over the whole suite. This is always
  attempted for a service with `pyproject.toml`. Cost scales with
  the suite.
- **mypy** as a blocking check when `[tool.mypy]` is present in
  `pyproject.toml`.
- **black** `--check` as a warning when `[tool.black]` is present.
- **ruff** from the lock-pinned version rather than whatever is
  on `$PATH`, so results can differ from before (and now match
  CI).

Opt out per service in `pyproject.toml`:

```toml
[tool.cpf.hooks]
skip = ["pytest", "mypy"]
```

Or replace the built-in Python walk with a project script that CI
also runs, in `.cpf/policy.json`:

```json
{
  "hooks": {
    "verify-quality": {
      "orchestrator": "custom",
      "custom_command": "scripts/lint-changed.sh",
      "severity": "error"
    }
  }
}
```

A service with no `.venv` and no `uv.lock` is reported as
`WARN: no resolver` (or `SKIP` with `on_missing_runner: skip`)
instead of running anything.

### Added

- `.cpf/policy.json` with schema and jq loader; per-hook
  include/exclude, orchestrator binding, and severity (#49,
  INFRA-017)
- `verify-quality` orchestrator dispatch: `none` (built-in walk),
  `task` (`task lint` = error, `task test` = warning), `custom`
  (#49, INFRA-024)
- Generated `.prettierignore`, `.markdownlint-cli2.yaml`, and
  `.cpf/shellcheck-excludes.txt` from policy (#49, INFRA-018,
  INFRA-019)
- Per-service Python runner resolution with
  `[tool.cpf.hooks] skip` opt-out (#49, INFRA-025)
- pytest exit-code classification with
  `on_missing_tests: skip|warn` (#49, INFRA-026)
- alpha.12 upgrade migration guide (policy seed: defaults, infer,
  or skip) tracked in `.specforge-migrations-applied` (#49,
  INFRA-029)
- `verify-quality` prints the last 20 lines of a failing tool's
  output under each FAIL/WARN line (file, rule, test name) instead
  of discarding it. Applies to the built-in walk, `task`, `custom`,
  and shellcheck. Tunable via `CPF_OUTPUT_TAIL_LINES`.

### Fixed

- `verify-quality` uv fallback passes `--frozen`, so the Stop hook
  never re-locks or rewrites `uv.lock`
- Scaffold CI shellcheck excludes `.venv`, `node_modules`,
  `target`, `dist`; prettier job works without a root
  `package.json`; plugin-validation removed from the scaffold base
  (#47)
- `test-ci-parity.sh`, `test-scaffold.sh`, and `test-upgrade.sh`
  updated for the base/host CI split, generated lint configs, and
  skill path; now run in CI

### Changed

- Read-only scaffold assets moved to the plugin cache and resolved
  via `cpf_resolve_asset`, with `.cpf/overrides/` shadowing (#49,
  INFRA-027)
- Jenkinsfile moved to a review-with-upstream-cache flow (#49,
  INFRA-028)
- cpf source repo lint (CI, release, `npm run lint`) runs through
  one `scripts/lint.sh`: exact prettier and markdownlint-cli2 pins
  from `package-lock.json`, shellcheck from `.tool-versions`
  (upstream release, not apt), file sets from the repo's own
  `.cpf/policy.json`, and a drift check on pins and generated
  configs. Downstream scaffold behavior is unchanged.

## [0.1.0-alpha.10] - 2026-04-10

Pre-commit staged content fix, CI base/host split, and
workflow documentation.

### Added

- GitLab CI base/host file split via `include: local` --
  plugin jobs in overwrite-tier base file, host
  `.gitlab-ci.yml` in skip tier (#45)
- GitHub Actions base/host workflow split via
  `workflow_call` -- same pattern as GitLab (#45)
- Jenkins CI split documentation in Jenkinsfile and
  jenkinsfile-guide.md (#45)
- Error handling section in CLAUDE.md.template (#45)
- MR/PR state check (verify not already merged) in
  WORKFLOW.md and CLAUDE.md.template (#45)
- GitLab `only_allow_merge_if_pipeline_succeeds` setting
  in gitlab-ci-guide.md setup checklist (#45)

### Fixed

- Pre-commit md and yml handlers now lint staged content
  via `git show ":$file"` instead of working copy (#45)

### Changed

- `.gitlab-ci.yml` and `.github/workflows/ci.yml` moved
  from review tier to skip tier (host-owned after split)
- `ci/gitlab/gitlab-ci-base.yml` and
  `.github/workflows/ci-base.yml` added as overwrite tier

### Breaking

- Existing GitLab/GitHub projects must manually add the
  `include:` / `uses:` reference to their CI host file
  after upgrade. See migration notes in CHANGELOG.

## [0.1.0-alpha.9] - 2026-04-10

Pre-commit lint handlers, CI extension points, and workflow
improvements.

### Added

- Pre-commit markdown lint handler via markdownlint-cli2,
  conditional on node_modules (#43)
- Pre-commit YAML syntax validation via python3
  yaml.safe_load, conditional on python3 (#43)
- CI extension point markers in all three platforms (GitLab,
  Jenkins, GitHub) preventing upgrade from dropping
  host-project jobs (#43)
- MR/PR rebase workflow documentation in WORKFLOW.md and
  CLAUDE.md.template (#43)
- GitLab MR template with delete-source-branch reminder and
  branch auto-deletion setup in gitlab-ci-guide.md (#43)
- Specforge clarify sub-command now prompts about
  single-platform CI scope expansion (#43)

### Changed

- Specforge features sub-command now requires globally
  unique feature IDs and prohibits separate feature list
  files (#43)
- Merged 10 doctor features from feature_list_doctor.json
  into main feature_list.json (#43)

## [0.1.0-alpha.8] - 2026-04-09

Multi-ecosystem dependabot template.

### Added

- Commented-out pip, cargo, and gomod ecosystem blocks in
  scaffold `.github/dependabot.yml` for downstream projects
  to uncomment as needed (#41)
- Gomod ecosystem block in `ci/github/dependabot.yml` for
  parity with the live config template (#41)

## [0.1.0-alpha.7] - 2026-04-09

Upstream scaffold improvements from ai-resume field testing.

### Added

- Conditional CI job execution via `dorny/paths-filter@v4`
  in scaffold `ci.yml` -- markdownlint, prettier, and
  shellcheck only run when relevant files change (#38, #39)
- Specforge workflow tracking table in CLAUDE.md.template
  replacing the text-block diagram (#38)
- Scanner separation best practice in repo-settings.md (#39)
- Three optional CLAUDE.md.template sections: API Endpoints,
  Container Deployment, Service Environment (#39)
- `.specify/proposals/` directory in scaffold for pre-spec
  planning documents (#38)
- Directory semantics section in WORKFLOW.md documenting
  `.claude/` vs `.specify/` boundaries (#38)
- Structured delegation policy (mandatory, parallelization,
  main-only) in CLAUDE.md.template (#38)
- Structured unit/E2E testing subsections in
  CLAUDE.md.template (#38)
- Hooks table and commit strategy section in
  CLAUDE.md.template (#38)

### Changed

- `actions/checkout` bumped from v4 to v6 in scaffold
  `commit-standards.yml` (#38)
- Dependabot configs now include `commit-message` with
  `build` prefix for valid conventional commits (#38)
- Default markdownlint ignores added for `node_modules`,
  `.venv`, and `target` directories (#38)

## [0.1.0-alpha.6] - 2026-04-09

Dev environment validation, workflow enforcement, hook
resilience, and branch-based development.

### Added

- `/cpf:specforge doctor` sub-command for dev environment
  validation with three-tier tool checks (required,
  recommended, optional), platform-specific install hints,
  and text/JSON output formats (#32)
- `scripts/doctor.sh` standalone script invoked by the
  skill sub-command, also usable directly from terminal
- `.specify/doctor-registry.json` tool registry defining
  all checked tools with install commands per platform
- Doctor integration in `/cpf:specforge init` -- runs
  automatically after scaffold projection
- `/cpf:specforge help` sub-command for quick reference
  card showing all sub-commands and workflow order (#34)
- Upgrade notification on session start when scaffold
  version is behind plugin version (once per session,
  non-blocking) (#35)
- Branch enforcement in pre-commit hook -- blocks commits
  to `main`/`master` with `CPF_ALLOW_MAIN_COMMIT=1`
  opt-out (#33)
- Troubleshooting section in README (#36)

### Fixed

- Rewrap all scaffold markdown files to 80 characters,
  fixing MD013 violations in downstream projects with
  strict markdownlint configs (#31)
- Migrate from `.markdownlint.json` + `.markdownlintignore`
  to `.markdownlint-cli2.yaml` with 80-char enforcement
  (#31)
- Add mandatory artifact gates to specforge sub-commands
  (clarify, plan, features, analyze) -- missing
  prerequisites now STOP execution instead of being
  silently skipped (#31)
- Add visible `jq` guard to all 6 hooks (warn to stderr,
  fail-open) instead of silent no-op (#33)
- Add `python3` guard in `validate-pr.sh` and `npx` guard
  in `_formatter-dispatch.sh` (#33)

### Changed

- DavidAnson/markdownlint-cli2-action bumped from v22
  to v23 (#30)

## [0.1.0-alpha.5] - 2026-03-21

Fix `/specforge` slash command prefix across all skill output and
documentation to use the correct `/cpf:specforge` prefix after the
plugin rename in alpha.3.

### Fixed

- **Slash command prefix** -- all 12 files referencing `/specforge`
  sub-commands updated to `/cpf:specforge`. Affected: SKILL.md (both
  copies), initializer agent, WORKFLOW.md, issue templates (scaffold
  and repo), CLAUDE.md, README.md, feature_list.json, test-upgrade.sh.

## [0.1.0-alpha.4] - 2026-03-21

Hook reliability fixes for cross-project portability: prevents a prettier
fork bomb when projects lack `package.json`, guards Rust checks behind
toolchain availability, and fixes Node.js quality check pathing.

### Fixed

- **Prettier fork bomb** -- `find_prettier_root()` in
  `_formatter-dispatch.sh` walked past the git root to `$HOME` when no
  `package.json` existed in the project. If `~/package.json` was present,
  `npx --prefix $HOME prettier` spawned thousands of processes. Now
  bounded to the git root. Also removes a redundant `git rev-parse` call.
- **Rust quality checks without toolchain** -- `verify-quality.sh` failed
  on projects with `Cargo.toml` but no Rust toolchain installed. Now
  guards behind `command -v cargo` and adds `~/.cargo/bin` to PATH.
- **Node.js quality check pathing** -- quality checks used
  `npx --prefix` which resolved binaries incorrectly in some
  environments. Changed to `cd` into the project directory instead
  (backported from #26).

### Changed

- **actions/attest-build-provenance** -- bumped from v2 to v4 in the
  release workflow (#25).

## [0.1.0-alpha.3] - 2026-03-03

Rename plugin from "specforge" to "cpf" (claude-project-foundation) so
the skill invocation becomes `/cpf:specforge` instead of the redundant
`/specforge:specforge`. Fixes plugin manifest and hooks schema for
marketplace installation.

### Changed

- **Plugin name** -- renamed from `specforge` to `cpf` in plugin.json
  and marketplace.json. The marketplace name remains `specforge`.
  Install command is now `/plugin install cpf@specforge`.
- **Release tarball** -- renamed from `specforge-{version}.tar.gz` to
  `cpf-{version}.tar.gz`.
- **Self-detection** -- SKILL.md init/upgrade self-detection checks
  for plugin name `"cpf"` instead of `"specforge"`.

### Fixed

- **plugin.json schema** -- `author` changed to object, `hooks`/`skills`/
  `agents` paths prefixed with `./`, removed unsupported `blockedCommands`
  and `protectedFiles` fields.
- **hooks.json schema** -- wrapped event types in required top-level
  `hooks` object.
- **hooks.json paths** -- script paths updated from
  `${CLAUDE_PLUGIN_ROOT}/hooks/` to `${CLAUDE_PLUGIN_ROOT}/.claude-plugin/hooks/`.
- **marketplace.json schema** -- added required `owner` field, fixed
  `source` format to `{source, repo}`.
- **agents field** -- changed from directory path to array of file paths.

## [0.1.0-alpha.2] - 2026-03-02

All 42 tracked features pass. This release adds scaffold bundling,
multi-platform CI parity, and init/upgrade sub-commands.

### Added

- **Scaffold bundle directory** -- `.claude-plugin/scaffold/` with `common/`,
  `github/`, `gitlab/`, `jenkins/` subdirectories. All projectable files
  consolidated under scaffold as the single source of truth. Top-level
  duplicates (`ci/`, `prompts/`, `.specify/templates/`, `scripts/hooks/`,
  `CLAUDE.md.template`, `scripts/bootstrap.sh`) removed.
- **GitLab CI full parity** -- `.gitlab-ci.yml` with shellcheck, markdownlint,
  prettier lint jobs, path-based filtering via `rules: changes:`, merge
  request pipelines, summary gate job, and tag-triggered release stage with
  version validation.
- **Jenkins CI full parity** -- `Jenkinsfile` with parallel lint stages
  (shellcheck, markdownlint, prettier), commit standards validation,
  plugin validation, and tagged release stage with version validation.
- **SKILL.md init sub-command** -- CI platform auto-detection, interactive
  platform selection, scaffold projection from common + platform dirs,
  diff-based conflict resolution, CLAUDE.md parameterization, git init,
  auto-run install-hooks.sh, self-detection blocking, version tracking.
- **SKILL.md upgrade sub-command** -- three-tier file system
  (overwrite/review/skip) from upgrade-tiers.json, version gating (error
  if .specforge-version missing), CI platform re-selection, deprecated
  file logging, self-detection blocking.
- **Scaffold projection test** (`scripts/test-scaffold.sh`) -- 48 assertions
  validating scaffold structure for all 3 platforms, file existence, install
  script properties, self-detection, and top-level duplicate removal.
- **Upgrade tier test** (`scripts/test-upgrade.sh`) -- 13 assertions
  validating tiers.json structure, scaffold-to-tier coverage, uniqueness,
  and upgrade error behavior.
- **Scaffold quality gate test** (`scripts/test-scaffold-quality.sh`) -- bash
  syntax, shellcheck, YAML validation, markdown content, JSON validity.
- **CI platform parity test** (`scripts/test-ci-parity.sh`) -- 15 assertions
  verifying all 3 platforms implement shellcheck, markdownlint, prettier,
  and release/tag validation.

### Changed

- **upgrade-tiers.json** -- restructured with `tiers` wrapper object, added
  GitLab and Jenkins entries, expanded to cover all 37 scaffold files.
- **install-hooks.sh** (scaffold copy) -- updated to use BASH_SOURCE-relative
  paths for portability when projected into host projects.

### Fixed

- **CI shellcheck path** -- updated `.github/workflows/ci.yml` to reference
  the scaffold location after `scripts/hooks/` was moved.
- **Release shellcheck path** -- same fix applied to
  `.github/workflows/release.yml` which runs its own shellcheck inline.
- **test-commit-msg.sh path** -- updated hook path reference after the
  commit-msg hook moved into the scaffold.

## [0.1.0-alpha.1] - 2026-03-02

All 35 tracked features pass across 7 implementation phases: plugin
infrastructure, CI/release workflows, functional hooks, skill
sub-commands, agent definitions, git hooks/scripts, and test suites.

### Added

- **Plugin directory structure** -- `.claude-plugin/` root with `plugin.json`
  manifest (name, version, description, author, skills, agents, hooks path)
  and `marketplace.json` for distribution.
- **Plugin hooks manifest** -- `hooks/hooks.json` declaring all 6 Claude Code
  hooks across three event types: PreToolUse (`protect-files.sh` on Write|Edit,
  `validate-bash.sh` on Bash, `validate-pr.sh` on Bash), PostToolUse
  (`post-edit.sh` on Write|Edit), and Stop (`format-changed.sh`,
  `verify-quality.sh`). All script paths use `${CLAUDE_PLUGIN_ROOT}`.
- **Settings safety block** -- `blockedCommands` and `protectedFiles`
  arrays in `plugin.json` providing defense-in-depth enforcement independent
  of hook execution. Blocked commands include 14 destructive patterns (forced
  pushes, recursive deletions, filesystem wipes, fork bombs). Protected files
  cover 21 glob patterns for environment files, SSH keys, certificates,
  credentials, and cloud configs.
- **Shared formatter dispatch library** -- `hooks/_formatter-dispatch.sh`
  providing `format_file()` and `find_prettier_root()` functions sourced by
  both `post-edit.sh` and `format-changed.sh`. Covers Prettier
  (ts/tsx/js/jsx/json/css/html/md/yaml/yml), ruff/black/autopep8 (py),
  rustfmt (rs), shfmt (sh), gofmt (go), rubocop (rb), and
  google-java-format (java/kt). Prettier root discovery walks up from the
  target file and falls back to scanning immediate subdirectories of the
  git root.
- **CI pipeline with plugin validation** -- `plugin-validation` job in
  `.github/workflows/ci.yml` that checks `plugin.json` integrity, validates
  all referenced file paths resolve to existing files, and verifies
  `hooks.json` structure and script existence.
- **Tag-triggered release workflow** -- `.github/workflows/release.yml`
  triggered on `v*` tags. Extracts tag version, compares against
  `plugin.json` version (fails on mismatch), runs shellcheck/markdownlint/
  prettier/plugin-validation gates, creates a tarball of `.claude-plugin/`,
  attests build provenance via `actions/attest-build-provenance@v2`, and
  publishes a GitHub release with auto-generated notes.
- **Agent definitions** -- `agents/initializer.md` (first-session scaffold
  setup) and `agents/coder.md` (subsequent-session feature implementation)
  under `.claude-plugin/agents/`.
- **Skill definition** -- `skills/specforge/SKILL.md` with 9 sub-commands:
  `/specforge constitution`, `spec`, `clarify`, `plan`, `features`,
  `analyze`, `setup`, `init`, `upgrade`.
- **protect-files.sh PreToolUse hook** -- Blocks modification of sensitive
  files (environment files, SSH keys, certificates, credentials, cloud
  configs, lock files). Allowlist for `.example` and `.sample` suffixed
  files. Exit code 2 for blocks, fail-open on parse errors.
- **validate-bash.sh PreToolUse hook** -- Blocks destructive Bash commands
  (forced pushes, hard resets, recursive deletions, disk wipes, fork bombs,
  piped remote execution). Exit code 2 for blocks, fail-open on parse errors.
- **validate-pr.sh PreToolUse hook** -- Validates `gh pr create` commands
  for AI-isms, emoji, marketing adjectives, AI branding, and Co-Authored-By
  trailers. Allows "Claude Code" as product name.
- **post-edit.sh PostToolUse hook** -- Auto-formats edited files via shared
  formatter dispatch library. Best-effort, fail-open.
- **format-changed.sh Stop hook** -- Batch-formats all git-changed files
  before session stop. Checks `stop_hook_active` recursion guard.
- **verify-quality.sh Stop hook** -- Runs quality checks (lint, type check,
  tests) before allowing Claude Code to stop. Auto-detects Node.js, Python,
  Rust, and Go project types with monorepo support.
- **Upgrade tiers** -- `.claude-plugin/upgrade-tiers.json` defining three-tier
  file classification (overwrite, review, skip) for `/specforge upgrade`.
- **Initializer agent** -- `agents/initializer.md` for first-session scaffold
  setup: validates spec artifacts, creates init.sh, initializes project
  structure, writes claude-progress.txt.
- **Coder agent** -- `agents/coder.md` for subsequent-session 10-step coding
  loop: orient, start servers, verify existing, select feature, implement,
  test, update tracking, commit, document, clean shutdown.
- **Git hooks** -- `scripts/hooks/pre-commit` (forbidden files, secret
  scanning, linting) and `scripts/hooks/commit-msg` (conventional commits,
  AI-ism blocking, Co-Authored-By rejection). Source files now live in
  `.claude-plugin/scaffold/common/scripts/hooks/`.
- **Test suites** -- `scripts/validate-plugin.sh` (16 plugin structure
  checks), `scripts/test-hooks.sh` (18 hook smoke tests),
  `scripts/test-json-keys.sh` (tool_input verification),
  `scripts/test-commit-msg.sh` (12 commit message cases),
  `scripts/test-scaffold.sh` (scaffold projection checks),
  `scripts/test-upgrade.sh` (upgrade tier checks).

### Changed

- **Hook JSON key standardized to `tool_input`** -- All Claude Code hook
  scripts updated from `.input` to `.tool_input` jq accessor to match the
  Claude Code protocol. A `trap 'exit 0' ERR` ensures fail-open behavior
  on parse errors.

### Fixed

- **Shebang corruption in protect-files.sh** -- Corrected first line from
  `cl#!/bin/bash` to `#!/bin/bash` in both `.claude/hooks/protect-files.sh`
  and the plugin copy.
- **WORKFLOW.md corruption** -- Corrected first line of `.specify/WORKFLOW.md`
  from `claude# Workflow Documentation` to `# Workflow Documentation`.

[0.1.0-alpha.6]: https://github.com/schwichtgit/claude-project-foundation/releases/tag/v0.1.0-alpha.6
[0.1.0-alpha.5]: https://github.com/schwichtgit/claude-project-foundation/releases/tag/v0.1.0-alpha.5
[0.1.0-alpha.4]: https://github.com/schwichtgit/claude-project-foundation/releases/tag/v0.1.0-alpha.4
[0.1.0-alpha.3]: https://github.com/schwichtgit/claude-project-foundation/releases/tag/v0.1.0-alpha.3
[0.1.0-alpha.2]: https://github.com/schwichtgit/claude-project-foundation/releases/tag/v0.1.0-alpha.2
[0.1.0-alpha.1]: https://github.com/schwichtgit/claude-project-foundation/releases/tag/v0.1.0-alpha.1
