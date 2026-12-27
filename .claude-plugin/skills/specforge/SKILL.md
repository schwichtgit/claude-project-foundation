---
description: >-
  Spec-driven development skill for autonomous Claude Code projects. Guides
  collaborative specification authoring and scaffold projection through a
  structured workflow that produces machine-readable artifacts.
argument-hint: init | upgrade | constitution | spec | clarify | plan | features | analyze | setup | doctor | help
---

# specforge

Spec-driven development skill for autonomous Claude Code
projects. Guides collaborative specification authoring through
a structured workflow that produces machine-readable artifacts.

## Plugin Paths

- Plugin files: `${CLAUDE_PLUGIN_ROOT}/.claude-plugin/`, which holds `lib/`,
  `scaffold/`, `plugin.json`, and `upgrade-tiers.json`.
- Project: `${CLAUDE_PROJECT_DIR}`

Claude Code filled in both paths, here and in every command below, when it
loaded this skill. Rules for the commands:

- Run each one as it is written, with only the `<placeholders>` replaced.
  Keep the quotes: paths can contain spaces.
- Do not move a path into a shell variable. Variables, functions, and the
  current directory are not kept from one Bash call to the next, and
  neither path is in the environment of a Bash call.
- A helper that says the project directory is empty or not found has
  written nothing. Correct the path; do not work around it.
- If the first path above starts with a dollar sign, this copy of the skill
  was loaded from a project and not from the plugin. Then use
  `${CLAUDE_SKILL_DIR}/../../..` in every command instead of the variable
  that is left there.

**Plugin-provided files.** Paths under the `plugin-cache` tier of
`upgrade-tiers.json` (`.specify/templates/`, `.specify/WORKFLOW.md`,
`.specify/doctor-registry.json`, `prompts/`, `ci/principles/`,
`ci/gitlab/gitlab-ci-guide.md`, `ci/jenkins/`, `CLAUDE.md.template`) exist
only in the plugin; host projects do not have them. Never Read such a path
relative to the host. Resolve it first and Read the printed path:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-resolve-asset.sh" "<relpath>" "${CLAUDE_PROJECT_DIR}"
```

The resolver returns `.cpf/overrides/<relpath>` from the host when that
file exists, else the bundled copy. Every "Template" or "Schema" path below
is such a plugin-provided path.

## Mandatory Workflow Order

The spec workflow has a fixed sequence. Each step produces an
artifact that the next step requires. **Do NOT skip steps or
reorder them.** Every sub-command with a "Required artifacts"
section enforces an artifact gate -- if a prerequisite is
missing, STOP and direct the user to the correct prior step.

```text
constitution -> spec -> clarify -> plan -> features -> analyze
```

- `constitution` -- no prerequisites (first step)
- `spec` -- requires constitution.md
- `clarify` -- requires constitution.md + spec.md
- `plan` -- requires constitution.md + spec.md + clarify done
- `features` -- requires constitution.md + spec.md + plan.md
- `analyze` -- requires all four artifacts
- `setup` -- optional, can run after plan

The `init`, `upgrade`, `doctor`, and `help` sub-commands are
independent of this sequence: `init` and `upgrade` manage scaffold
projection, `doctor` checks the environment, and `help` only prints.

## Sub-Commands

### /cpf:specforge constitution

**Purpose:** Define immutable project principles that govern all development
activity, including autonomous Claude Code sessions.

**Template:** `.specify/templates/constitution-template.md` (plugin-provided)

**Output artifact:** `.specify/memory/constitution.md`

**Workflow:**

1. Check if `.specify/memory/constitution.md` already exists. If so, ask the
   user whether to start fresh or revise the existing constitution.
2. Resolve the template path
   `.specify/templates/constitution-template.md` with the resolver (see Plugin Paths)
   first, then Read the returned path.
3. Present each section to the user one at a time, in order:
   - **Project Identity** -- name, description, languages, platforms
   - **Non-Negotiable Principles** -- 3-7 principles that must never be violated
   - **Quality Standards** -- testing thresholds, linters, formatters, type
     checkers, commit standards, communication style
   - **Architectural Constraints** -- hard boundaries on technology choices,
     patterns, or dependencies
   - **Security Requirements** -- authentication, authorization, data handling,
     secrets management
   - **Out of Scope** -- explicitly excluded features or capabilities
4. For each section, show the template placeholders and ask the user to provide
   values. Use sensible defaults where the template suggests them (e.g., 85%
   coverage threshold).
5. Assemble all responses into `.specify/memory/constitution.md` using the
   template structure. Replace all `[PLACEHOLDER]` tokens with user values.
6. Show the completed constitution to the user for final approval before
   writing.

**Notes:**

- The constitution is the foundation for all subsequent specforge sub-commands.
- Once written, changes require explicit human approval.
- The `/cpf:specforge spec` sub-command reads the constitution as input.
- No cpf check enforces code coverage. A coverage threshold in the
  constitution is a project rule; it is enforced only if the project's own
  test command or CI enforces it.

### /cpf:specforge init

**Purpose:** Project the specforge scaffold into a host project: the hook
policy (`.cpf/policy.json`), the checks runtime (`.cpf/runtime/`), the git
hook sources and helper scripts (`.cpf/scripts/`), and the CI files for the
selected platform. Plugin-provided files (templates, prompts, principles,
guides) are not projected.

**Scaffold source:** `scaffold/common/` and `scaffold/<platform>/` in the
plugin files (`github`, `gitlab`, or `jenkins`).

**Checks runtime:** `.cpf/runtime/` (`verify.sh`, `commit-check.sh`,
`lib/`, `VERSION`) holds every cpf quality check and is in the overwrite
tier. The plugin's Claude Code hooks, the git hooks, and the projected CI
files only call it; the Claude Code hooks fall back to the plugin's bundled
copy when the project has no `.cpf/runtime/verify.sh`.

**Version tracking:** `.specforge-version`, `.specforge-ci-platform`

**Workflow:**

1. **Self-detection blocking:** Check if `.claude-plugin/plugin.json` exists
   in the target directory AND its `name` field equals `"cpf"`. If so,
   exit with error: "Cannot scaffold into the plugin source repo."
2. **Git init:** If the target directory is not a git repository, run:

   ```bash
   git -C "${CLAUDE_PROJECT_DIR}" init -b main
   ```

3. **CI platform auto-detection:** Check for CI platform indicators in the
   target repo:
   - `.github/` directory -> GitHub
   - `.gitlab-ci.yml` file -> GitLab
   - `Jenkinsfile` -> Jenkins

   If exactly one indicator is found, default to that platform. If none or
   multiple are found, prompt without a default.

4. **CI platform selection prompt:** Ask the user to confirm or choose a CI
   platform: github, gitlab, or jenkins. When a default is detected, prompt
   as: "Detected GitHub. Use GitHub? [Y/n/gitlab/jenkins]". When no default,
   prompt as: "Which CI platform? [github/gitlab/jenkins]". Re-prompt on
   invalid input.
5. **Load plugin-cache prefixes:** Read the plugin-cache tier from
   `upgrade-tiers.json`:

   ```bash
   jq -r '.tiers["plugin-cache"][]' "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/upgrade-tiers.json"
   ```

   Any path in the scaffold that begins with one of these prefixes is
   authoritative in the plugin and must NOT be projected. Hosts read
   these via `cpf_resolve_asset`, shadowable via `.cpf/overrides/`.

6. **Scaffold projection (common files):** First take over what the
   project has already decided, then copy.
   1. **Hook policy.** An existing `.cpf/policy.json` is never replaced. If
      there is none, seed it before anything else is copied:

      ```bash
      bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-policy-infer.sh" "${CLAUDE_PROJECT_DIR}" "${CLAUDE_PROJECT_DIR}/.cpf/policy.json"
      ```

      It takes the ignore lists from `.prettierignore`,
      `.markdownlint-cli2.yaml` (or `.markdownlintignore`), and
      `.cpf/shellcheck-excludes.txt` when they exist, and the bundled
      defaults for the rest. Show the user which list came from where. On
      a nonzero exit nothing was written: relay the message, let the user
      fix the file, and run it again. Never go on with the defaults
      instead; the project's ignore lists would be lost.

   2. **Prettier config.** Ask the helper whose config applies:

      ```bash
      bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-prettier-config.sh" find "${CLAUDE_PROJECT_DIR}"
      ```

      Copy the bundled `.prettierrc.json` only when it prints `none`. With
      `own <file>` or `defaults` (prettier without a config of its own) do
      not copy it and do not offer it: prettier would prefer it to the
      project's config. Tell the user which config stays in effect.

   3. **Copy** the other files of `scaffold/common/` to the project,
      preserving the directory structure. Skip any scaffold-relative path
      that begins with a plugin-cache prefix loaded in step 5. Never
      overwrite here: a file that exists waits for step 10. Install the
      paths in the `overwrite` list of `upgrade-tiers.json` with:

      ```bash
      bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-managed-file.sh" apply "${CLAUDE_PROJECT_DIR}" "<path>" "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold/<src>/<path>"
      ```

      `<src>` is `common`, or the platform directory in step 7 (for the
      GitLab CI base, the one its feature level names). This also
      seeds the upgrade baseline in `.cpf/upstream-cache/<path>`, so the
      first upgrade can tell untouched files from edited ones. Install the
      `Jenkinsfile` with the same command. The GitHub workflows with a
      branch name in them have a command of their own (step 7). Copy
      every other file with:

      ```bash
      mkdir -p "${CLAUDE_PROJECT_DIR}/<directory of path>"
      cp -n "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold/<src>/<path>" "${CLAUDE_PROJECT_DIR}/<path>"
      ```

      With `-n` an existing file is left alone; some versions of `cp` then
      exit 1.

      Per ADR-002 (INFRA-031), `.prettierignore` and
      `.markdownlint-cli2.yaml` are NOT shipped in the scaffold; they
      are produced by the generator in step 9. Also create the proposals
      directory (no `.gitkeep` is projected):

      ```bash
      mkdir -p "${CLAUDE_PROJECT_DIR}/.specify/proposals"
      ```

7. **Scaffold projection (platform files):** Copy all files from
   `scaffold/<platform>/` in the same way, where `<platform>` is the
   selected CI platform, with the same plugin-cache-prefix skip filter.

   **GitHub default branch:** the workflow templates start only for pushes
   and pull requests to `main`. In a repository with another default branch
   they never run, and nothing says so. Run:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-default-branch.sh" detect "${CLAUDE_PROJECT_DIR}"
   ```

   It prints the name and, on stderr, how it knows. Exit 4 means it is not
   known: ask the user which branch pull requests go to. Then write
   `.github/workflows/ci.yml`, `.github/workflows/codeql.yml`, and
   `ci/github/workflows/commit-standards.yml` with that name instead of
   copying them. An existing file is left alone:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-default-branch.sh" add "${CLAUDE_PROJECT_DIR}" "<default branch>" "<workflow path>" "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold/github/<workflow path>"
   ```

   **GitLab base variant:** the GitLab scaffold has two CI bases and a
   project gets exactly one. Run:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-variant.sh" detect "${CLAUDE_PROJECT_DIR}"
   ```

   It prints `mise` when the project has a mise config (`mise.toml`,
   `.mise.toml`, or one under `mise/`, `.mise/`, `.config/`), otherwise
   `default`. mise is optional; without a mise config nothing below
   changes.
   - `default`: project `ci/gitlab/gitlab-ci-base.yml` and the
     `.gitlab-ci.yml` template unchanged. Do not project
     `ci/gitlab/gitlab-ci-base.mise.yml`.
   - `mise`: project `ci/gitlab/gitlab-ci-base.mise.yml`, not
     `ci/gitlab/gitlab-ci-base.yml`. If the project has no
     `.gitlab-ci.yml` yet, write it with the command below instead of
     copying the template: the include names the mise base, and
     `default: image:` is a `jdxcode/mise` image pinned by tag and digest.

     ```bash
     bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-variant.sh" host-ci "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold/gitlab/.gitlab-ci.yml" >"${CLAUDE_PROJECT_DIR}/.gitlab-ci.yml"
     ```

     The jobs take every tool from the mise config: node, jq, and
     shellcheck, uv when there is a `uv.lock`, and go when there is a
     `go.mod`. This checks all but go, and writes nothing:

     ```bash
     bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-variant.sh" tools "${CLAUDE_PROJECT_DIR}"
     ```

     Exit 1 means that a tool is missing: show the lines it prints, and
     offer to add them to the mise config. Without them the pipeline fails,
     also when the checks pass on this machine. Say so in the summary when
     they are not added.

   **GitLab feature level:** each base comes in two versions for the same
   path in the project: `safe`, for GitLab 14.0 or later, and `current`,
   for 16.10 or later. An older GitLab rejects the `current` file, and with
   it every pipeline. Before projecting the base, run:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-level.sh" detect "${CLAUDE_PROJECT_DIR}"
   ```

   It prints the level and, on stderr, the reason; relay the reason. It
   uses what the project set in `.cpf/gitlab.json`, else what `glab`
   reports when it is signed in for the project's own GitLab, else the
   version recorded there. Never sign in to anything for this, and contact
   no other host. For the base, `<src>` is:
   - `safe`: `gitlab`
   - `current`: `gitlab-current`

   When the remotes name several GitLab instances, the level is `current`
   only when each is known to be new enough: the project's one file goes to
   all of them.

   Exit 4 means a version is not known: ask the user the question it
   prints, with "I do not know" as a possible answer, then record the
   answer. This prints the level again:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-level.sh" record "${CLAUDE_PROJECT_DIR}" "<version|unknown>"
   ```

   With several instances, answer for each one it asks about, with its host.
   `none` means that this remote is no GitLab:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-level.sh" record "${CLAUDE_PROJECT_DIR}" "<version|unknown|none>" "<host>"
   ```

   Without an answer, or after any other nonzero exit, use `safe`, record
   nothing, and say so in the summary. Never guess a version.
   `.cpf/gitlab.json` belongs in the project's repository: the pipeline
   reads it.

   **GitLab, default base, Go:** when the variant is `default` and this
   finds a file:

   ```bash
   git -C "${CLAUDE_PROJECT_DIR}" ls-files --cached --others --exclude-standard go.mod '*/go.mod'
   ```

   say that the base's node image has no go, so the `checks` job fails on
   the go checks (`on_missing_runner` is `fail` in new projects).
   Recommend a mise config with go and the mise base; else a
   `checks: image:` with node and go in `.gitlab-ci.yml`, or
   `on_missing_runner: "warn"` in `.cpf/policy.json`. Do not change any of
   them without asking.

   **Python linters (every platform):** CI installs them only from a
   `uv.lock` or the mise config. Run:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-python-tools.sh" "${CLAUDE_PROJECT_DIR}"
   ```

   Exit 1 means the project uses linters that CI cannot find: show the user
   its output, which has the ways out. Recommend a `uv.lock`; until there is
   one, `"on_missing_runner": "warn"`, since the new policy has `fail` and
   the first pipeline would be red. Change that value only on the user's
   yes.

8. **Discover orchestrators and confirm policy:** The
   `.cpf/policy.json` from step 6 already names a likely orchestrator.
   Before the generator step runs, confirm the orchestrator choice for
   `verify-quality` against signals discovered in the host project,
   and present a numbered summary the user can accept with one
   keystroke.
   1. **Discover signals.** Run:

      ```bash
      bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-taskfile-detect.sh" has-lint-test "${CLAUDE_PROJECT_DIR}"
      ```

      Exit 0 means the host has both `lint:` and `test:` top-level
      Taskfile targets and is a `task` candidate for `verify-quality`;
      exit 1 means it has not. (TODO: add Makefile and Justfile detection
      here as a future extension; out of scope today.)

   2. **Build the numbered summary** of the recommended strategy
      and present it. With a Taskfile match the rendering is:

      ```text
      Discovered orchestrators:
        1. Taskfile.yml (lint, test targets) -> verify-quality.orchestrator = "task"
        2. Inline file hooks (prettier, markdownlint, shellcheck) -> "none"
      Accept all? [Y / drill in / n]
      ```

      Without a Taskfile match line 1 becomes
      `verify-quality.orchestrator = "none"` and the prompt is
      still presented (for visibility) with the same options.

   3. **Default path (Y).** Write the recommended value, `none` or
      `task`, or the command from the drill-in path. Single keystroke is
      enough. Do not rewrite the file with `jq`: its layout fails the
      project's prettier gate.

      ```bash
      bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-set-orchestrator.sh" "${CLAUDE_PROJECT_DIR}/.cpf/policy.json" <none|task>
      ```

      ```bash
      bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-set-orchestrator.sh" "${CLAUDE_PROJECT_DIR}/.cpf/policy.json" custom "<command>"
      ```

   4. **Drill-in path.** Walk each tool one at a time. For
      `verify-quality` offer `none | task | custom`. If the user
      picks `custom`, prompt for the `custom_command` string and
      validate it is non-empty before writing. Format and lint
      hooks (prettier, markdownlint, shellcheck) are NOT
      drilled into; they stay on `none` by design (they operate on
      individual changed files, not the whole project).
   5. **Manual edit path (n).** Leave the policy as it is and inform the
      user they can edit `.cpf/policy.json` directly later (or re-run init's
      discovery step).
   6. **Validate.** After any write, run the validator. A nonzero exit
      aborts init with the validator's stderr message; do not proceed to
      the generator step if validation failed.

      ```bash
      bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-policy.sh" validate "${CLAUDE_PROJECT_DIR}/.cpf/policy.json"
      ```

9. **Generate platform configs from policy:** The generator reads
   `.cpf/policy.json` (present since step 6) and writes one file per tool
   section present in the policy's `hooks`: `.prettierignore`
   (`prettier`), `.markdownlint-cli2.yaml` (`markdownlint`), and
   `.cpf/shellcheck-excludes.txt` (`shellcheck`). A tool with no policy
   section keeps the host's config file untouched. A file that already has
   the policy's entries is not touched either. For
   `.markdownlint-cli2.yaml` only the top-level `ignores:` list is
   managed; an existing file keeps its `config:` block, other keys, and
   comments. First show what would change:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-generate-configs.sh" --project-dir "${CLAUDE_PROJECT_DIR}" --diff
   ```

   When the diff changes a file the project already had, show it and ask
   before writing. Then write:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-generate-configs.sh" --project-dir "${CLAUDE_PROJECT_DIR}"
   ```

   Exit 6 means a file ignores something the policy does not; the entries
   are listed and nothing was written. Ask the user: add them to
   `hooks.<tool>.exclude` in `.cpf/policy.json` (default), or drop them by
   repeating the command with `--drop-ignores`. Any other nonzero exit
   aborts init with the generator's stderr message; do not proceed to
   conflict resolution if generation failed. Then run:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-coverage-report.sh" "${CLAUDE_PROJECT_DIR}"
   ```

   Show its output: tracked files prettier or markdownlint support that
   the policy neither includes nor excludes. Ask whether an earlier CI
   job or hook checked them; if so, offer to add the suggested globs to
   the tool's `include` (or to `exclude` to leave them out on purpose).

10. **Conflict resolution via diffs:** For each file that existed in the
    target project before init:
    - Never overwrite, and do not offer to: `.cpf/policy.json`,
      `.prettierrc.json`, and the project's CI file
      (`.github/workflows/ci.yml`, `.gitlab-ci.yml`, or `Jenkinsfile`):
      - GitHub: show the `base` job of the template, which adds the cpf
        checks, and let the user decide. Then run the `check` command of
        upgrade step 10 and relay what it finds.
      - GitLab: use the helper below, not an `include:` line of your own.
      - Jenkins: run `keep` (below) and show the user the Install, Lint and
        Commit Standards stages to take over from
        `.cpf/pending/Jenkinsfile`.
    - **An existing `.gitlab-ci.yml`.** The include alone can make the whole
      file invalid, or leave the cpf jobs out of merge requests: the
      project's `stages:`, `workflow:` rules, job names, and images all
      count. The helper examines them and shows the complete change. It
      writes nothing:

      ```bash
      bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-host.sh" diff "${CLAUDE_PROJECT_DIR}" "<default|mise>"
      ```

      Show the user everything it found and the diff, and ask "Change
      .gitlab-ci.yml like this? [y/N]". On yes:

      ```bash
      bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-host.sh" write "${CLAUDE_PROJECT_DIR}" "<default|mise>"
      ```

      Exit 1 means it cannot be done safely, and nothing was written: relay
      each problem. The user solves them (a job of the same name must be
      renamed by the project), then run `diff` again. Until the include is
      there, no cpf check runs in CI: say so in the summary. For `mise`,
      both commands also print what the mise config lacks: offer to add it.
      Then relay what this prints, if anything:

      ```bash
      bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-host.sh" interruptible "${CLAUDE_PROJECT_DIR}"
      ```

    - If the existing file is identical to the scaffold version, skip it
      silently. For the workflows with a branch name (step 7), compare and
      write with the `diff` and `write` commands of upgrade step 10b.
    - If the existing file differs, show the diff below and ask
      "Overwrite <file>? [y/n/d(iff)]". On `y`, overwrite. On `n`, skip.
      On `d`, show the diff again.

      ```bash
      diff -u "${CLAUDE_PROJECT_DIR}/<path>" "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold/<src>/<path>"
      ```

    - Overwrite-tier files (see `upgrade-tiers.json`) go through the
      helper: `accept` on `y`, `keep` on `n` (`apply` in step 6 refused
      them with exit 3 and changed nothing). `keep` puts the cpf version in
      `.cpf/pending/<path>` and records it in `.cpf/kept-files.txt`, so
      that upgrade and doctor name the file until it is merged.

      ```bash
      bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-managed-file.sh" accept "${CLAUDE_PROJECT_DIR}" "<path>" "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold/<src>/<path>"
      ```

      ```bash
      bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-managed-file.sh" keep "${CLAUDE_PROJECT_DIR}" "<path>" "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold/<src>/<path>"
      ```

11. **CLAUDE.md parameterization:** If `CLAUDE.md` does not exist, create
    it from the plugin-provided `CLAUDE.md.template` (use the
    resolver, see Plugin Paths; the template itself is not projected). The
    template uses `[PLACEHOLDER]` tokens. Replace the ones init can derive:
    - `[PRIMARY_LANGUAGE]` -- auto-detected from config files
      (package.json, Cargo.toml, pyproject.toml, go.mod, etc.) at the root
      and one directory level down; comma-separated if multiple (e.g.,
      "JavaScript, Go"); "Unknown" if none detected
    - `[REPO_URL]` -- from `git remote get-url origin`, if a remote exists
    - `[PROJECT_DESCRIPTION]` -- ask the user for one sentence

    Leave every other token (for example `[FRAMEWORK]`, `[DATABASE]`,
    `[UNIT_TEST_COMMAND]`, `[LINT_COMMAND]`, `[COVERAGE_THRESHOLD]`,
    `[STATUS]`) in place for the user to fill in later, and list them in
    the summary.

12. **Project's own prettier style, executable files:** When step 6 found
    `own` or `defaults`, the files cpf wrote are not in the project's
    style yet. Format all of them that prettier handles and that are not
    in the overwrite tier (`.cpf/policy.json`, `.markdownlint-cli2.yaml`
    if init created it, `.cpf/gitlab.json` if there is one, the workflow,
    template, and Markdown files). The
    overwrite-tier YAML files are excluded in the policy instead, since a
    reformatted copy would count as locally edited at every upgrade.

    ```bash
    bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-prettier-config.sh" format "${CLAUDE_PROJECT_DIR}" ".cpf/policy.json" "<path>"
    ```

    The `apply` command of step 6 sets the executable bit itself. Run
    `chmod +x` only on another copied file whose scaffold copy has it:
    libraries that are only sourced ship without. When the command says that
    prettier is not installed, run it again after the toolchain is synced.

13. **Auto-run install-hooks.sh:**

    ```bash
    cd "${CLAUDE_PROJECT_DIR}" && bash .cpf/scripts/install-hooks.sh
    ```

    It copies the git hook sources in
    `.cpf/scripts/hooks/` into `.git/hooks/`: `pre-commit` and
    `commit-msg` call the checks runtime in `.cpf/runtime/`;
    `post-checkout`, `post-merge`, and `post-rewrite` keep each worktree
    on its pinned toolchain (`.cpf/runtime/pins.sh trigger`). A hook
    another tool installed (git-lfs, pre-commit) is kept as
    `<hook>.cpf-chained` and runs first. Where a hook manager owns the
    hooks (husky, lefthook), the script changes nothing, prints the lines
    to add to that manager's files, and exits 3 ("NOT ACTIVE"): show the
    lines, add them only after a yes, and run it again with `--check`. It
    also records `.cpf/runtime/` as the trusted runtime
    (`cpf-runtime-trusted` in the shared git dir): the automatic
    toolchain triggers (those three hooks and the session hook) run the
    runtime only when the checked-out copy matches, so a fetched branch
    cannot get its own runtime run by a checkout. The script also copies
    `cpf-trigger.sh` into the shared git dir. With it, and with git alone,
    the three hooks sync only a trusted branch: every commit that is not on
    the default branch was made in this repository or synced here before.
    For any other branch they print one line with `pins.sh ensure`, which
    the user runs after a look at the branch. Relay what the script reports.

14. **Doctor check:** Validate the prerequisites:

    ```bash
    CLAUDE_PLUGIN_ROOT="${CLAUDE_PLUGIN_ROOT}" bash "${CLAUDE_PROJECT_DIR}/.cpf/scripts/doctor.sh" --project-dir "${CLAUDE_PROJECT_DIR}"
    ```

    Display the compliance report. Doctor
    failures do not block init -- the report is
    informational. Visually separate doctor output from
    file counts with a blank line and header. Doctor ends with
    the pin report from `.cpf/runtime/pins.sh report`: show it
    and relay each finding's fix. Do not create or edit
    `package.json`, lockfiles, `.tool-versions`, or `uv.lock`
    yourself; the project chooses its pins.

    A fix that begins with `set "node": {"root": "<dir>"}` means that the
    node linters are pinned in that directory and the policy does not say
    so. Ask the user, and on yes add the setting to `.cpf/policy.json` and
    run `pins.sh report` again.

    A project with a node lockfile (npm, pnpm, yarn, or bun) must
    declare the node linters its policy uses, `prettier` and
    `markdownlint-cli2`, in `package.json`: CI installs what the
    lockfile lists and nothing else, and fails without them. When
    they are missing there, say so and give the command, for npm
    `npm install -D prettier markdownlint-cli2`.

    Existing files can fail the new checks. Run them as CI does:

    ```bash
    cd "${CLAUDE_PROJECT_DIR}" && bash .cpf/runtime/verify.sh --boundary ci
    ```

    Exit 2 means that the first pull request would fail: give the number of
    findings per tool, name the files and offer to fix their format. That may
    change the layout of `package.json`, not its pins. For a tool with many
    findings that the project never used before, offer `"severity": "warning"`
    in its section of `.cpf/policy.json` as the start. On no, list them in the
    summary. Say that these fixes belong in the same commit as the files of
    init: the commit hook checks every file of a linter whose policy changed.

15. **Version tracking:** Write the plugin version, which this
    prints, to `.specforge-version` at the project root. Write the selected
    CI platform to `.specforge-ci-platform`.

    ```bash
    jq -r .version "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/plugin.json"
    ```

16. **Summary:** Name old copies of cpf that the project still has and
    nothing uses any more (`scripts/hooks/`, `scripts/install-hooks.sh`,
    `scripts/doctor.sh`, `prompts/`, `ci/principles/`, `CLAUDE.md.template`),
    if there are any. Say that the old `scripts/install-hooks.sh` would replace
    the new git hooks; delete nothing. Print file counts (copied, skipped), the
    selected CI platform, and next steps including:
    "Run `/cpf:specforge constitution` to define your
    project principles."
    "Run `/cpf:specforge doctor` or `.cpf/scripts/doctor.sh`
    to recheck prerequisites at any time."

**Notes:**

- Init is a skill sub-command executed by the LLM, not a standalone bash
  script. Claude Code reads these instructions and uses Write/Edit/Bash tools
  to project files. User interaction (CI selection, conflict prompts) happens
  via the conversation.
- Idempotent: running init a second time and answering "no" to all conflict
  prompts copies 0 files.
- `.specforge-version` is always written (overwritten, not skipped) even if
  it already exists.
- `CLAUDE.md.template` stays in the plugin (plugin-cache tier) and is never
  copied to the host; `CLAUDE.md` is only created from it when `CLAUDE.md`
  does not already exist.
- The `/cpf:specforge upgrade` sub-command handles version migration after initial
  installation.

### /cpf:specforge spec

**Purpose:** Document features and acceptance criteria through interactive
conversation, producing a structured specification.

**Prerequisites:** Read `.specify/memory/constitution.md` before starting.

**Template:** `.specify/templates/spec-template.md` (plugin-provided)

**Output artifact:** `.specify/specs/spec.md`

**Workflow:**

1. Read the constitution from `.specify/memory/constitution.md`. Verify it
   exists; if not, prompt the user to run `/cpf:specforge constitution` first.
2. Resolve the spec template
   `.specify/templates/spec-template.md` with the resolver (see Plugin Paths)
   first, then Read the returned path.
3. Ask the user to describe the project features at a high level.
4. For each feature described, collaborate with the user to define:
   - A title and description
   - Acceptance criteria (specific, measurable outcomes)
   - Dependencies on other features
5. Group features into categories with ID prefixes:
   - `INFRA-001`, `INFRA-002`, ... -- infrastructure features (no dependencies)
   - `FUNC-001`, `FUNC-002`, ... -- functional features
   - `STYLE-001`, ... -- style/UI features
   - `TEST-001`, ... -- testing features
6. Assemble the spec using the template structure and write to
   `.specify/specs/spec.md`.
7. Present the completed spec for user review.

**Notes:**

- Feature IDs use category prefix + sequential number (e.g., INFRA-001, FUNC-001).
- Infrastructure features must have no dependencies.
- The spec feeds into `/cpf:specforge plan` and `/cpf:specforge features`.

### /cpf:specforge clarify

**Purpose:** Surface ambiguities, contradictions, and gaps in the spec,
presenting each as a numbered question with suggested resolutions.

**Required artifacts:** `.specify/memory/constitution.md`,
`.specify/specs/spec.md`

**Workflow:**

1. **Artifact gate:** Verify that `.specify/memory/constitution.md` and
   `.specify/specs/spec.md` both exist. If either is missing, STOP.
   Tell the user which artifact is missing and which `/cpf:specforge`
   sub-command to run first. Do NOT proceed without both artifacts.
2. Read the constitution and spec thoroughly.
3. Identify issues in these categories:
   - **Ambiguous requirements** -- vague language, undefined terms, multiple
     possible interpretations
   - **Missing error handling** -- no defined behavior for failure cases
   - **Undefined edge cases** -- boundary conditions not addressed
   - **Contradictions** -- conflicting requirements between features or with
     the constitution
   - **Unstated assumptions** -- implicit expectations not documented
   - **Single-platform CI scope** -- features that target one CI
     platform (GitHub, GitLab, or Jenkins) but could apply to all.
     When detected, ask the user whether the scope should expand
     to all supported platforms.
4. Present each issue as a numbered question with:
   - The source (which feature or section)
   - The issue type
   - A suggested resolution
5. For each resolved issue, update `.specify/specs/spec.md` with the
   clarified requirement.

**Notes:**

- This is a **mandatory** step between `spec` and `plan`.
  The `/cpf:specforge plan` sub-command will ask the user to
  confirm that clarify has been run. Do NOT skip this step.
- Multiple rounds of clarification may be needed.

### /cpf:specforge plan

**Purpose:** Make and record technical architecture decisions, producing a
structured implementation plan.

**Required artifacts:** `.specify/memory/constitution.md`,
`.specify/specs/spec.md`

**Template:** `.specify/templates/plan-template.md` (plugin-provided)

**Output artifact:** `.specify/specs/plan.md`

**Workflow:**

1. **Artifact gate:** Verify that `.specify/memory/constitution.md` and
   `.specify/specs/spec.md` both exist. If either is missing, STOP.
   Tell the user which artifact is missing and which `/cpf:specforge`
   sub-command to run first. Do NOT proceed without both artifacts.
2. **Clarify gate:** Ask the user whether they have run
   `/cpf:specforge clarify` on the current spec. If not,
   STOP and tell them to run `/cpf:specforge clarify` first.
   Clarify is a mandatory step -- do NOT skip it.
3. Read the constitution and spec.
4. For each decision area, propose a recommendation with alternatives:
   - **Project structure** -- directory layout, module organization
   - **Tech stack** -- frameworks, libraries, build tools
   - **Testing strategy** -- frameworks, coverage targets, test types
   - **CI/CD pipeline** -- workflow structure, quality gates
   - **Deployment strategy** -- hosting, infrastructure
   - **Security approach** -- authentication, authorization, secrets
5. Record each decision as an Architecture Decision Record (ADR) with:
   status, context, decision, alternatives considered, consequences.
6. Define implementation phases with dependency ordering.
7. Resolve the plan template
   `.specify/templates/plan-template.md` with the resolver (see Plugin Paths)
   first, Read the returned path, then write the plan to
   `.specify/specs/plan.md` using that template.

**Notes:**

- Each decision should reference specific spec features it enables.
- The plan feeds into `/cpf:specforge features` for feature_list.json generation.

### /cpf:specforge features

**Purpose:** Generate `feature_list.json` from the spec and plan with
machine-readable feature definitions for autonomous execution.

**Required artifacts:** `.specify/memory/constitution.md`,
`.specify/specs/spec.md`, `.specify/specs/plan.md`

**Output artifact:** `feature_list.json`

**Schema:** `.specify/templates/feature-list-schema.json` (plugin-provided)

**Workflow:**

1. **Artifact gate:** Verify that `.specify/memory/constitution.md`,
   `.specify/specs/spec.md`, and `.specify/specs/plan.md` all exist.
   If any is missing, STOP. Tell the user which artifact is missing
   and which `/cpf:specforge` sub-command to run first. Do NOT
   proceed without all three artifacts.
2. Read the constitution, spec, and plan.
3. **ID uniqueness check:** Read the existing `feature_list.json`
   if it exists. Record all current feature IDs. New feature IDs
   must not duplicate any existing ID. There is exactly one
   `feature_list.json` -- never create separate feature list files
   (e.g., `feature_list_doctor.json`). Always append to the
   existing file.
4. For each feature in the spec, create a JSON entry with:
   - `id`: kebab-case identifier (e.g., `plugin-directory-structure`)
   - `category`: one of `infrastructure`, `functional`, `style`, `testing`
   - `title`: human-readable title
   - `description`: what the feature does and why
   - `testing_steps`: array of concrete, executable test commands
   - `passes`: `false` (all features start as not passing)
   - `dependencies`: array of feature IDs this feature depends on
5. Resolve `.specify/templates/feature-list-schema.json` with the
   resolver (see Plugin Paths) first, then validate the output
   against the returned path.
6. Run dependency cycle detection to ensure no circular references.
7. Verify constraints:
   - All `passes` fields are `false` initially
   - Every feature has at least 3 testing steps
   - At least 20% of features have 10+ testing steps
8. Write `feature_list.json` to the project root.

**Notes:**

- `feature_list.json` IDs must be kebab-case and unique.
- Dependencies reference other feature IDs by their `id` field.
- The coding agent uses this file to select and track features.
- Spec feature IDs (INFRA-NNN, FUNC-NNN, STYLE-NNN, TEST-NNN) must be globally
  unique across all spec files in the project. Read existing specs in
  `.specify/specs/` to find the highest used number before assigning
  new IDs. Do not restart numbering at 001 per document.

### /cpf:specforge analyze

**Purpose:** Score spec artifacts for autonomous-readiness on a 0-100 scale
across five weighted dimensions.

**Required artifacts:** `.specify/memory/constitution.md`,
`.specify/specs/spec.md`, `.specify/specs/plan.md`,
`feature_list.json`

**Scoring dimensions:**

| Dimension              | Weight | What it measures                                    |
| ---------------------- | ------ | --------------------------------------------------- |
| Completeness           | 25%    | All features have descriptions and testing steps    |
| Testability            | 25%    | Testing steps are concrete, executable commands     |
| Dependency Quality     | 15%    | No cycles, infrastructure has no deps, DAG is valid |
| Ambiguity              | 20%    | No vague language, all edge cases addressed         |
| Autonomous Feasibility | 15%    | Features can be implemented without human input     |

**Workflow:**

1. **Artifact gate:** Verify that `.specify/memory/constitution.md`,
   `.specify/specs/spec.md`, `.specify/specs/plan.md`, and
   `feature_list.json` all exist. If any is missing, STOP. Tell the
   user which artifact is missing and which `/cpf:specforge`
   sub-command to run first. Do NOT proceed without all four
   artifacts.
2. Read `feature_list.json` and all spec artifacts.
3. Score each dimension 0-100 based on the criteria above.
4. Compute weighted total.
5. Report:
   - **READY** (>= 80): artifacts are sufficient for autonomous execution.
   - **NEEDS WORK** (< 80): list specific remediation steps for any
     dimension scoring below 70.
6. For each dimension below 70, provide concrete remediation steps
   (e.g., "Add testing steps to features X, Y, Z").

### /cpf:specforge setup

**Purpose:** Generate a platform-specific project setup checklist with
executable commands.

**Recommended artifacts:** `.specify/specs/plan.md` (for CI
platform preference). Defaults to GitHub if no plan exists.

**Workflow:**

1. Read `plan.md` if it exists to determine the CI platform.
   Default to GitHub.
2. Generate a numbered checklist covering:
   - **Repository settings** -- default branch, merge strategy
   - **Branch protection** -- required checks, review requirements
   - **CODEOWNERS** -- file ownership mapping
   - **Dependabot** -- dependency update configuration
   - **Secret scanning** -- push protection enablement
   - **PR templates** -- pull request template installation
3. For GitHub, include `gh api` commands for branch protection configuration
   and `gh` CLI commands for other settings.
4. Present the checklist to the user. Offer to execute commands
   automatically with confirmation.

**Notes:**

- GitHub is the default CI platform.
- GitLab and Jenkins ship full CI templates (`.gitlab-ci.yml` with
  `ci/gitlab/gitlab-ci-base.yml`, or `ci/gitlab/gitlab-ci-base.mise.yml`
  in a project with a mise config, and `Jenkinsfile`), projected by
  `init`.
  Their guides (`ci/gitlab/gitlab-ci-guide.md`, `ci/jenkins/`) are
  plugin-provided, not projected; use the resolver (see Plugin Paths).

### /cpf:specforge doctor

**Purpose:** Validate the local development environment
against the scaffold's tool requirements. Reports which
required, recommended, and optional tools are installed,
with platform-specific install instructions for missing
tools.

**Standalone script:** `.cpf/scripts/doctor.sh` (projected by `init`,
overwrite tier)

**Registry:** `.specify/doctor-registry.json`, resolved through
`cpf-resolve-asset.sh` (INFRA-031). The bundled copy lives at the
plugin install dir; hosts that need a custom registry drop a file
at `.cpf/overrides/.specify/doctor-registry.json` and the resolver
returns the override before the bundled default. doctor.sh does
not require a host-projected copy.

**Workflow:**

1. Run via the Bash tool:

   ```bash
   CLAUDE_PLUGIN_ROOT="${CLAUDE_PLUGIN_ROOT}" bash "${CLAUDE_PROJECT_DIR}/.cpf/scripts/doctor.sh" --project-dir "${CLAUDE_PROJECT_DIR}" --output=text
   ```

2. Display the script's stdout output to the user.
3. If the script exits with code 1 (missing required
   tools), summarize which required tools are missing
   and provide the install commands from the output.
   With "Status: UNKNOWN" the list of tools was not found:
   relay the reason in the "tools not checked" line.
4. If the script exits with code 0, confirm the
   environment is ready.
5. List the cpf files that are still on an older version because the
   project has edited them. It also puts back a missing copy of the new
   version in `.cpf/pending/`, which is not committed:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-managed-file.sh" kept "${CLAUDE_PROJECT_DIR}" "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold"
   ```

   Relay every `kept:` line, and offer to merge the file (upgrade step 9:
   `preview`, then `merge` or, after a merge by hand, `resolved`).

6. When `.specforge-ci-platform` says `gitlab`, check the feature level of
   the CI base. This writes nothing:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-level.sh" check "${CLAUDE_PROJECT_DIR}"
   ```

   Relay what it says on stderr. When the level it prints is not the level
   of the project's CI base, recommend `/cpf:specforge upgrade`, which
   changes the base also when the cpf version is the same. Exit 4 means the
   GitLab version is not known: ask the question it prints, and record the
   answer with the `record` command of init step 7.

   Then, when this prints `mise`:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-variant.sh" active "${CLAUDE_PROJECT_DIR}"
   ```

   check that the mise config has the tools the pipeline needs. Exit 1:
   relay the lines to add. A tool that is on this machine by other means is
   still missing in the pipeline.

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-variant.sh" tools "${CLAUDE_PROJECT_DIR}"
   ```

**Notes:**

- Doctor can also be run directly from the terminal:
  `./.cpf/scripts/doctor.sh`
- For machine-parseable output:
  `./.cpf/scripts/doctor.sh --output=json`
- The registry at `.specify/doctor-registry.json` defines
  all tool entries. Adding a tool requires editing the
  bundled copy at the plugin install dir (or dropping a
  host override at
  `.cpf/overrides/.specify/doctor-registry.json`).
- Doctor does not install tools automatically. It reports
  what is missing and how to install it.

### /cpf:specforge upgrade

**Purpose:** Update scaffold files in a host project, using the tier
assignments in `upgrade-tiers.json` to preserve project-specific changes.

**Tier definitions:** `upgrade-tiers.json` in the plugin files (`.tiers`,
plus the top-level `relocations` map).

**Tiers:**

- **overwrite** -- cpf-owned files, including the git hook sources and
  scripts under `.cpf/scripts/`, the checks runtime under `.cpf/runtime/`,
  and the CI base files. A file is replaced without prompting only when it
  is unchanged since cpf projected it (its baseline is cached at
  `.cpf/upstream-cache/<path>`) or, without a baseline, matches a released
  cpf version. A locally edited file is merged or kept, as the user chooses;
  kept, the new version is written to `.cpf/pending/<path>` (step 9).
- **review** -- Commonly customized files. Changes are shown as `diff -u`
  output for the user to accept or reject per file (step 10).
- **customizable** -- User-owned configuration files (e.g.,
  `.cpf/policy.json`, `.prettierrc.json`) that `init` seeds. Upgrade adds
  one only when it is missing and otherwise leaves it untouched (step 12).
- **skip** -- Project-specific files that upgrade never modifies.
- **plugin-cache** -- Subtrees authoritative in the plugin and never
  projected to hosts (see "Plugin-provided files" above). See ADR-003 in
  the plan document.
- **`relocations`** (not a tier) -- maps an overwrite-tier path to the path
  the same file had in older releases, so step 9 can adopt the host's copy
  from the old location.

**Namespace discipline (ADR-002):** Per ADR-002 (clarified by
INFRA-031), every entry in the overwrite, review, and customizable
tiers must classify into exactly one of:

- **`.cpf/`-prefixed** -- plugin-internal artifacts on the host.
- **Listed in `_third_party_tool_config`** at the top of
  `upgrade-tiers.json` -- third-party tool config files
  (`.prettierignore`, `.markdownlint-cli2.yaml`, `.prettierrc.json`,
  `.gitignore`) that live at host root because the tools
  default-discover from cwd.
- **External-platform path** -- `.github/...`, `.gitlab/...`,
  `.gitlab-ci.yml`, `Jenkinsfile`, `ci/{github,gitlab,jenkins,
principles}/...` -- governed by the platform, not by the plugin.

The `scripts/check-namespace-discipline.sh` lint enforces this in
CI. Adding a new host-root projection requires either updating
`_third_party_tool_config` (with rationale) and ADR-002, or
extending the external-platform glob list inside the lint. Skip
and plugin-cache tiers are not scanned (neither projects to the
host).

**Version tracking:** `.specforge-version`, `.specforge-ci-platform`

**Workflow:**

1. **Self-detection blocking:** Check if `.claude-plugin/plugin.json` exists
   in the target directory AND its `name` field equals `"cpf"`. If so,
   exit with error: "Cannot upgrade the plugin source repo."
2. **Version check:** Read `.specforge-version` from the host project root.
   If the file does not exist, exit with error: "No specforge installation
   found. Run `/cpf:specforge init` first." (Do NOT fall back to init.)
3. **Same version:** Compare `.specforge-version` to the plugin version
   from `plugin.json` (the command in init step 15). If they match, print
   "Already at version X.Y.Z.", go only through what can still be open, and
   exit:
   - for `gitlab` (`.specforge-ci-platform`), the feature level (step 9a),
     and the active CI base as in step 9: the GitLab instance may have been
     upgraded since;
   - the questions of step 10b and of step 12 (`on_missing_runner`) that
     have no recorded answer; nothing else is asked again. Format what was
     accepted (step 16);
   - the `kept` command of step 19: relay its lines.

   If none of these had anything, add "Nothing to upgrade."

4. **Print version transition:** Print "Upgrading from <old> to <new>."
5. **Migration guide (INFRA-029):** Iterate the `migrations` map in
   `upgrade-tiers.json`. For each target-version key that is
   less-than-or-equal-to the plugin version (semver compare) AND is not
   already listed in the host's `.specforge-migrations-applied` file,
   invoke the matching script from the plugin's `lib/` directory. The
   alpha.12 guide (key `0.1.0-alpha.12`) is `cpf-migrate-alpha12.sh`,
   without a dot; future versions get their own scripts named the same
   way. A project set up at or after that version needs no migration:
   the script records it and prints one line, or nothing. Run:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-migrate-alpha12.sh" --project-dir "${CLAUDE_PROJECT_DIR}"
   ```

   Run without a TTY (as here), the script never picks an answer itself:
   when it needs the policy-seed answer it prints the question with a
   recommendation and exits 4 without marking the migration applied. Relay
   the question and the recommendation to the user (`infer` when the
   project already has `.prettierignore`, `.markdownlint-cli2.yaml`,
   `.markdownlintignore`, or `.cpf/shellcheck-excludes.txt`: `defaults`
   does not take over their excludes), then rerun with the answer:

   ```bash
   CPF_MIGRATE_ANSWER=<defaults|infer|skip> bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-migrate-alpha12.sh" --project-dir "${CLAUDE_PROJECT_DIR}"
   ```

   `skip` holds for the whole upgrade and for later ones: no policy is
   created in step 12, and step 13 generates nothing.

   The migration script handles its own idempotence (appends to
   `.specforge-migrations-applied` on success) and belt-and-suspenders
   suppresses itself on the cpf source repo (complementing step 1). A
   user can re-display a guide without mutating already-accepted files
   via direct lib invocation with the `--rerun-migration <ver>` flag;
   the upgrade skill itself does not surface that flag.

6. **CI platform re-selection:** Read `.specforge-ci-platform`. Ask the user
   if they want to change platforms: "Current CI: <platform>. Change?
   [Y to keep/gitlab/jenkins]". If the user selects a different platform,
   project the new platform's scaffold files (for `gitlab`, only one
   CI base: apply the init step 7 variant and feature level rules). Do NOT
   delete old platform files; instead, list them with: "Previous <platform>
   CI files remain. Remove manually if no longer needed: <file list>".
7. **Read tier definitions:** Read
   `${CLAUDE_PLUGIN_ROOT}/.claude-plugin/upgrade-tiers.json` for file tier
   assignments.
8. **Plugin-cache tier:** Skip every scaffold-relative path beginning
   with a plugin-cache prefix. These subtrees are authoritative in
   the plugin and are never projected or reviewed; hosts read them
   via `cpf_resolve_asset` and shadow them with `.cpf/overrides/`.
   Migration messaging for the reorg lives in INFRA-029 (step 5).
9. **Overwrite tier (never discards local edits):** For each file in the
   "overwrite" list, `<src>` below is `common` or the CI platform,
   whichever scaffold directory has the file; a file of another platform
   is skipped. For `gitlab`, first do step 9a: it says which CI base this
   step manages, and its `<src>`.

   First handle files that moved: if `upgrade-tiers.json` has
   `.relocations["<path>"]` (e.g. `.cpf/scripts/hooks/pre-commit` was
   `scripts/hooks/pre-commit` before alpha.12), run:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-managed-file.sh" adopt "${CLAUDE_PROJECT_DIR}" "<path>" "<legacy-path>"
   ```

   It copies the host's legacy file to the new path when the new path is
   missing, so local edits are kept. Relay every line it prints in the
   summary. `adopted:` and `leftover:` name an old copy that is dead and
   still fails the project's linters; `own:` names a file of the project
   that only has the same name, and nothing was done with it. Never delete
   any of them yourself. Then run:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-managed-file.sh" status "${CLAUDE_PROJECT_DIR}" "<path>" "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold/<src>/<path>"
   ```

   Without a cached baseline, a file that matches any released cpf version
   (`lib/cpf-known-upstream.json`) reports `clean`. Act on the word it
   prints:
   - `missing`, `current`, `clean` (not edited), `merged` (edited, and has
     every change of the new version), or `unchanged` (edited, and cpf has
     nothing new): apply without prompting. It never touches local edits.

     ```bash
     bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-managed-file.sh" apply "${CLAUDE_PROJECT_DIR}" "<path>" "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold/<src>/<path>"
     ```

   - `kept`: the user has already chosen to keep the file instead of this
     version. Do not ask again; step 19 lists it.
   - `modified` (edited since cpf projected it), `unknown` (no cached
     baseline, e.g. a project set up before alpha.13, and the file
     differs), or `symlink` (the project links to a file of its own): show
     what is at stake. This writes nothing:

     ```bash
     bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-managed-file.sh" preview "${CLAUDE_PROJECT_DIR}" "<path>" "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold/<src>/<path>"
     ```

     When it says `merge: possible`, ask "<path> has local changes.
     [merge/keep/replace] (default keep)", else "[keep/replace] (default
     keep)". Say that replace discards the project's own changes, and name
     them. For `pre-commit` recommend merge, and say what keep means: step 17
     installs the kept file, so every commit goes on running the old hook.
     Its older secret rules can refuse a file that cpf's checks accept, the
     upgrade commit included, and a hook from alpha.13 or older runs its own
     linter calls instead of `.cpf/runtime/`. When merge is not possible,
     offer to put the project's lines into the new version by hand, before
     the upgrade is committed. On merge:

     ```bash
     bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-managed-file.sh" merge "${CLAUDE_PROJECT_DIR}" "<path>" "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold/<src>/<path>"
     ```

     On keep (or no answer) the host file stays, and the new version goes
     to `.cpf/pending/<path>`:

     ```bash
     bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-managed-file.sh" keep "${CLAUDE_PROJECT_DIR}" "<path>" "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold/<src>/<path>"
     ```

     On replace; a symlink becomes a regular file:

     ```bash
     bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-managed-file.sh" accept "${CLAUDE_PROJECT_DIR}" "<path>" "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold/<src>/<path>"
     ```

     When the user has merged a kept file by hand, or says that it is to
     stay as it is, end the reminder:

     ```bash
     bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-managed-file.sh" resolved "${CLAUDE_PROJECT_DIR}" "<path>" "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold/<src>/<path>"
     ```

   - `blocked` (a directory is in the way, or the path leads out of the
     project): write nothing. Relay the reason and list the file in the
     summary as not upgraded.

   9a. **GitLab base variant (platform `gitlab` only).** Of
   `ci/gitlab/gitlab-ci-base.yml` and `ci/gitlab/gitlab-ci-base.mise.yml`,
   step 9 manages only the active one: the base the host `.gitlab-ci.yml`
   includes; else the one on disk; else the `detect` result. These print
   `default` or `mise`:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-variant.sh" active "${CLAUDE_PROJECT_DIR}"
   ```

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-variant.sh" detect "${CLAUDE_PROJECT_DIR}"
   ```

   Then determine the feature level:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-level.sh" detect "${CLAUDE_PROJECT_DIR}"
   ```

   Its output, exit codes, question, `record` command, and the `<src>` that
   follows from the level are those of init step 7. Use that `<src>` for the
   base in every command of step 9, also when only the level changes: an
   unedited base is replaced, an edited one is merged or kept. When it
   relies on a recorded version that `glab` could not confirm, say which
   one, and that the user can name a newer one (then run `record` with
   it); do not ask otherwise. When a kept base has the line
   `# Feature level: current` and the level is `safe`, say that GitLab
   rejects that file until the pending version is merged. List the level,
   the reason, and an unanswered question in the summary.

   **A `.gitlab-ci.yml` without the include** (a project that is only now
   moving to GitLab, or never added it, or removed it): offer the change as
   in init step 10, with its `cpf-gitlab-host.sh` commands. The variant is
   what `detect` prints, and the base of that variant is the one step 9
   manages. Do not ask about a switch of the base as well.

   The other base is not installed, not treated as a new file in step 14,
   and not reported as deprecated. A project without a mise config stays
   on the default base. When `active` is `default` and `detect` is `mise`,
   never switch silently. Show the change:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-variant.sh" diff "${CLAUDE_PROJECT_DIR}/.gitlab-ci.yml"
   ```

   and ask "This project has a mise config. Switch the GitLab CI base to
   ci/gitlab/gitlab-ci-base.mise.yml? [y/N] (default no)". On no (or no
   answer), change nothing. On yes, run the `apply` command of step 9 for
   the mise base, with the `<src>` of the feature level, then:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-variant.sh" switch "${CLAUDE_PROJECT_DIR}/.gitlab-ci.yml"
   ```

   (the user accepted that diff; `.gitlab-ci.yml` is otherwise skip tier).
   Relay any note it prints on stderr (the host already sets `image:`
   or `default: image:`, which must then be a `jdxcode/mise` image; or the
   mise config lacks a tool: offer to add the lines it prints), and list
   `ci/gitlab/gitlab-ci-base.yml` in the summary as "no longer included;
   remove after checking nothing else includes it". Do not delete it.
   Exit 1 means it cannot switch this file safely and has written nothing:
   stay on the current base, and relay its message, which gives the reason
   and the change to make by hand.

   **After step 9**, for a project on the mise base, run the `tools` command
   of init step 7 and offer to add the lines it prints: without them the
   pipeline fails. At both variants run this too, and relay what it prints,
   if anything. It names the project's own jobs that keep GitLab from
   cancelling an outdated merge request pipeline; change none of them
   without asking:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-host.sh" interruptible "${CLAUDE_PROJECT_DIR}"
   ```

   **Host jobs without an image.** Up to alpha.14 the default base set
   `default: image:` for the whole pipeline; it no longer does, since GitLab
   rejects a project file with an `image:` beside it. Unless the
   project has just switched to the mise base, run this before step 9
   changes the default base: status `clean`, or `modified`, `unknown` or
   `symlink` when the user wants it merged or replaced. Run it too before
   anybody merges a kept base by hand; afterwards the old image can no longer
   be read from it.

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-host.sh" image-diff "${CLAUDE_PROJECT_DIR}"
   ```

   When it prints a diff, jobs of the project ran in that image and would
   now run in the runner's default one: show the message and the diff, and
   ask "Add the same default image to .gitlab-ci.yml? [Y/n]". On yes:

   ```bash
   bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-gitlab-host.sh" image-write "${CLAUDE_PROJECT_DIR}"
   ```

   On no, or after exit 1, name those jobs in the summary. It exits 1, too,
   when jobs take settings from another file or in a way that cpf does not
   follow, so that it cannot tell whether they have an image: relay that line.

10. **Review tier:** For each file in the "review" list, handle upgrade
    review. The `Jenkinsfile` entry has a dedicated flow (step 10a);
    every other review-tier entry uses the generic flow (step 10b).
    Platform files belong to one CI platform: an entry that exists only
    under `scaffold/<other>/`, where `<other>` is not the platform
    chosen in step 6, is skipped entirely. It is neither reviewed nor
    added; the `Jenkinsfile` is reviewed only for `jenkins`, and
    `.gitlab/...` files only for `gitlab`. Entries under
    `scaffold/common/` apply to every platform.

    For `github`, first find the default branch (`detect`, init step 7; on
    exit 4 ask), then check the project's workflows. This writes nothing:

    ```bash
    bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-default-branch.sh" check "${CLAUDE_PROJECT_DIR}" "<default branch>"
    ```

    Exit 1 means that there is something to look at; relay each line.
    "never starts": pull requests to that branch are not checked at all.
    Offer to change the branch name in that file; do not change it without a
    yes. "cannot tell": the script does not read that kind of filter. Read
    the `on:` block of the file yourself and say what you find.

    10a. **Jenkinsfile (ADR-008).** It is handled like a file of step 9,
    with `<path>` `Jenkinsfile` and `<src>` `jenkins`, because the project
    adds its own stages to it. Two differences:
    - `clean`: show `preview` and ask "Take the new Jenkinsfile? [y/n]"
      first. On `y` run `apply`, on `n` run `keep`.
    - `modified`, `unknown`, and `symlink`: offer `merge` when `preview`
      says it is possible, else `keep`. Never offer replace: it would
      delete the project's stages.

    10b. **Generic review flow.** Compare every other review-tier entry with
    the commands below. The output says what to do:
    - nothing, or `declined:`: ask nothing. The file is up to date, also
      when only the project's prettier style differs, or the user has said
      no to this version before.
    - `missing:`: the project has no such file; it may have been deleted on
      purpose. Ask once "Add <path>? [y/N] (default no)".
    - a diff: show it and ask "Accept this change? [y/n]". Without an answer
      change and record nothing, and list the file in the summary as
      undecided: the next upgrade asks again, also at the same version.

    On yes, write the file. On no, and for `missing:` also without an answer,
    run the `decline` command: the question comes back only when cpf changes
    the file. The record is in `.cpf/kept-files.txt`.

    For the workflows with a branch name (init step 7) compare and write with
    the default branch in place, or the template's `main` would show up as a
    change every time:

    ```bash
    bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-default-branch.sh" diff "${CLAUDE_PROJECT_DIR}" "<default branch>" "<workflow path>" "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold/github/<workflow path>"
    ```

    ```bash
    bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-default-branch.sh" write "${CLAUDE_PROJECT_DIR}" "<default branch>" "<workflow path>" "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold/github/<workflow path>"
    ```

    ```bash
    bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-default-branch.sh" decline "${CLAUDE_PROJECT_DIR}" "<default branch>" "<workflow path>" "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold/github/<workflow path>"
    ```

    For the other files (copy the template on yes). `review` and `diff` exit
    1 when there is a difference or the file is missing: that is no error.

    ```bash
    bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-managed-file.sh" review "${CLAUDE_PROJECT_DIR}" "<path>" "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold/<src>/<path>"
    ```

    ```bash
    bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-managed-file.sh" decline "${CLAUDE_PROJECT_DIR}" "<path>" "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold/<src>/<path>"
    ```

11. **Skip tier:** Do nothing for files in the "skip" list.
12. **Customizable tier:** For each file in the "customizable" list,
    add it only if it is missing in the host project. If present, leave it
    untouched and do not offer a diff.
    - `.cpf/policy.json`: when it is missing, seed it from the project's
      own ignore lists. The command creates nothing when the project has
      answered `skip` (step 5, now or at an earlier upgrade), and says so:

      ```bash
      bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-policy-infer.sh" "${CLAUDE_PROJECT_DIR}" "${CLAUDE_PROJECT_DIR}/.cpf/policy.json" --upgrade
      ```

    - `.prettierrc.json`: copy it only when the `find` command of init
      step 6.2 prints `none`. A project with another prettier config, or
      one that uses prettier without a config, keeps its style.
    - **Missing tools (`on_missing_runner`).** Policies written by alpha.14
      and older have `"on_missing_runner": "warn"`: ruff, black, mypy,
      pytest, npm and similar tools that the checks need but cannot find
      only warn, at Stop and in CI. New projects get `"fail"`. Run this
      after step 9; it can take as long as the project's tests:

      ```bash
      bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-missing-runner.sh" "${CLAUDE_PROJECT_DIR}"
      ```

      Exit 0 means there is nothing to ask; relay its line. Exit 4 means it
      needs an answer: show the user what it prints and ask "Change
      on_missing_runner to fail? [fail/warn]" with the recommendation it
      gives. That is `warn` when the project has Python linters that CI
      cannot install, also because it keeps an older CI file; show the ways
      out too. Never say that nothing would fail: this machine is not CI. Then
      rerun with the answer. It changes only that value, and records either
      answer, so that later upgrades do not ask again:

      ```bash
      CPF_MISSING_RUNNER_ANSWER=<fail|warn> bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-missing-runner.sh" "${CLAUDE_PROJECT_DIR}"
      ```

      The recommendation is for the user, not an answer: without one do not
      rerun it, and the policy stays at `warn`. Say so in the summary, with
      the missing tools; the next upgrade asks again.

13. **Generate platform configs from policy:** Regenerate the
    policy-derived lint configs. Without a policy because of `skip` it says
    so, writes nothing, and exits 0: go on. Otherwise the generator behaves as
    in init step 9: it writes `.prettierignore`, `.markdownlint-cli2.yaml`,
    and `.cpf/shellcheck-excludes.txt` only for tools with a section in
    the policy's `hooks`, only when their entries change, and manages only
    the `ignores:` list of `.markdownlint-cli2.yaml`. Show what would
    change, and ask before writing when it changes a file that exists; a new
    file needs no question:

    ```bash
    bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-generate-configs.sh" --project-dir "${CLAUDE_PROJECT_DIR}" --diff
    ```

    Then write:

    ```bash
    bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-generate-configs.sh" --project-dir "${CLAUDE_PROJECT_DIR}"
    ```

    Exit 6 means a file ignores something the policy does not, for example
    a line added by hand to `.prettierignore`; the entries are listed and
    nothing was written. Ask the user: add them to `hooks.<tool>.exclude`
    in `.cpf/policy.json` (default), or drop them by repeating the command
    with `--drop-ignores`. Never change the policy without the user's
    answer. Any other nonzero exit aborts upgrade with the generator's
    stderr message; do not proceed to "new files" if generation failed.
    Then run:

    ```bash
    bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-coverage-report.sh" "${CLAUDE_PROJECT_DIR}"
    ```

    Show its output: tracked files prettier or markdownlint support that
    the policy neither includes nor excludes. Ask whether an earlier CI
    job or hook checked them; if so, offer to add the suggested globs to
    the tool's `include` (or to `exclude` to leave them out on purpose).

14. **New files:** Files present in the scaffold but not listed in any
    tier in `upgrade-tiers.json` (and not under a plugin-cache prefix)
    are handled like the overwrite tier (step 9): installed without
    prompting when missing, never replacing local edits. The inactive
    GitLab base (step 9a) is never a new file.
15. **Deprecated files:** Files of the project that are listed in
    `upgrade-tiers.json` but no longer present in the scaffold are logged
    as: "Deprecated: <file> (no longer in plugin, can be manually removed)".
    They are NOT deleted from the host project.
16. **Prettier style, executable files:** When the `find` command of init
    step 6.2 prints `own` or `defaults`, format the files this run
    accepted or added outside the overwrite tier, as in init step 12. When
    prettier is not installed yet, do it after the sync of step 17.
    The commands of step 9 set the executable bit themselves; run
    `chmod +x` only on another copied file whose scaffold copy has it.
17. **Re-run install-hooks.sh** to copy the current
    `.cpf/scripts/hooks/` sources into `.git/hooks/` (it chains hooks
    other tools installed instead of overwriting them, and records the
    upgraded `.cpf/runtime/` as trusted, with the `cpf-trigger.sh` that
    decides which branches sync by themselves; init step 13 explains both
    and what exit 3 with a hook manager means). Then ask for the toolchain
    state:

    ```bash
    cd "${CLAUDE_PROJECT_DIR}" && bash .cpf/scripts/install-hooks.sh
    ```

    ```bash
    cd "${CLAUDE_PROJECT_DIR}" && bash .cpf/runtime/pins.sh status
    ```

    When it reports the toolchain stale, run the report of step 20 first: a
    `node.root` that is still to be set changes what a sync installs. Then
    tell the user the Stop hook and
    pre-commit stop with one line until it is synced, and that the command is
    `bash .cpf/runtime/pins.sh ensure` (inside Claude Code it runs the
    sync in the background and waits; never run `npm ci`, `uv sync`, or
    `mise install` inline yourself). A project that carried a local mise
    patch in `.cpf/runtime/` gets the new runtime in `.cpf/pending/`:
    say to take the new version and drop the patch.

18. **Update version tracking:** Write the new plugin version to
    `.specforge-version`. Update `.specforge-ci-platform` if the user
    switched platforms.
19. **Summary:** Say whether `on_missing_runner` is still `warn` (step 12)
    and, for GitLab, the feature level (step 9a). Print counts of
    overwritten, merged, reviewed
    (accepted/rejected), skipped, new, and deprecated files, and every
    adopted legacy file (for example `scripts/hooks/pre-commit`) as "no
    longer used by cpf; remove after checking nothing else references it".
    Then run this and relay every line, also for files kept at an earlier
    upgrade:

    ```bash
    bash "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/lib/cpf-managed-file.sh" kept "${CLAUDE_PROJECT_DIR}" "${CLAUDE_PLUGIN_ROOT}/.claude-plugin/scaffold"
    ```

    It names each cpf file that is still on an older version and its merge
    target. The record behind it, `.cpf/kept-files.txt`, belongs in the
    project's repository. If a kept file
    is `pre-commit`, `commit-msg`, or a CI base file, say that the old
    version goes on running (one from alpha.13 or older does not call the
    checks runtime in `.cpf/runtime/` at all) until the user merges the new
    version from `.cpf/pending/` and re-runs
    `.cpf/scripts/install-hooks.sh`.
    For GitLab, also say: the GitLab base is cpf-owned, so a Renovate
    digest bump in it shows up as a local change. If the project uses
    Renovate, recommend this packageRule, which freezes both bases (cpf
    upgrades bump their pins):

    ```json
    {
      "matchFileNames": [
        "ci/gitlab/gitlab-ci-base.yml",
        "ci/gitlab/gitlab-ci-base.mise.yml"
      ],
      "enabled": false
    }
    ```

    With the default base, a `default: image:` or `image:` in the host
    `.gitlab-ci.yml` does not change the image of the cpf jobs: if the
    project relied on that, the image goes in `checks: image:`.
    If the host `.gitlab-ci.yml` sets or references `NODE_VERSION`, say
    the default base still defines it for host jobs, but it does not
    select an image (those are pinned by digest). The mise base does not define
    it; a host job there must set it itself.
    For GitHub, compare the host `ci.yml` (skip tier, never updated) with
    the template: when its `concurrency.group` ends in `github.ref`, say
    that GitHub then cancels a waiting run on the default branch when a
    newer push arrives, and recommend
    `ci-${{ github.event.pull_request.number || github.run_id }}`. When it
    has no `merge_group` trigger, say that a repository with a merge queue
    must add `merge_group:` under `on:`.

20. **Pin report:** Run this and show it: which linters are pinned and by
    what, which are not, and linter installs in the project's own CI files
    that bypass the pins. Relay each finding's fix. Do not pin anything
    yourself. Say that CI fails on `broken` findings (a declared pin that
    is not honored) and reports `unpinned` findings as warnings until the
    project sets `"pins": {"severity": "error"}` in `.cpf/policy.json`.

    ```bash
    cd "${CLAUDE_PROJECT_DIR}" && bash .cpf/runtime/pins.sh report
    ```

    For a fix that begins with `set "node": {"root": "<dir>"}`, ask the user
    and on yes add the setting to `.cpf/policy.json`, as in init step 14.
    Then run the report and `pins.sh status` (step 17) again: the toolchain
    then includes that directory.

21. **Project checks:** Run the doctor command of init step 14 and relay
    its "Checks" section. In particular, when a project Stop hook in
    `.claude/settings*.json` also runs `task lint`/`task test` while the
    policy's `verify-quality` orchestrator is `task`, both run on every
    stop at the same time and concurrent `npm ci` runs corrupt
    `node_modules`: offer to retire the project hook or to set the
    orchestrator to `none`. Change neither without the user's answer.

**Notes:**

- Upgrade is a skill sub-command executed by the LLM, not a standalone bash
  script. The agent reads these instructions and uses Read/Write/Edit/Bash
  tools. User interaction happens via the conversation.
- The tier classification is defined in `upgrade-tiers.json`, not hardcoded.
- Running upgrade is safe to abort mid-way; already-overwritten files are at
  the new version, unapplied files remain at the old version.
- The diff display uses `diff -u` (unified format) for readability.
- **Orchestrator preservation (INFRA-024):** Upgrade does NOT
  re-prompt for the `verify-quality.orchestrator` choice or any
  other policy field, except once for `on_missing_runner` (step 12).
  The host's existing `.cpf/policy.json` is in the customizable tier
  and is otherwise left untouched. To switch
  orchestrator post-init, the user edits `.cpf/policy.json`
  directly, or re-runs the init flow's discovery step. (Future
  work: a `doctor` check that re-runs Taskfile detection without
  writing, so the user can audit drift between the host's signals
  and the recorded policy choice.)

### /cpf:specforge help

**Purpose:** Print a concise reference card showing all
sub-commands, their purpose, and the mandatory workflow order.

**Workflow:**

1. `.specify/WORKFLOW.md` is plugin-provided. Resolve its path with the
   resolver (see Plugin Paths) and put the printed path in place of
   `<WORKFLOW.md path>` in the card's last line.
2. Print the following reference card to the user:

```text
specforge workflow (init once, then steps 2-7 in mandatory order):

  1. /cpf:specforge init          -- Scaffold project
  2. /cpf:specforge constitution  -- Project principles
  3. /cpf:specforge spec          -- Document features
  4. /cpf:specforge clarify       -- Resolve ambiguities
  5. /cpf:specforge plan          -- Architecture decisions
  6. /cpf:specforge features      -- Generate feature_list
  7. /cpf:specforge analyze       -- Score readiness (80+)

Utility commands (run anytime):

  /cpf:specforge doctor   -- Check dev prerequisites
  /cpf:specforge setup    -- Platform repo settings
  /cpf:specforge upgrade  -- Update scaffold files
  /cpf:specforge help     -- This reference card

Full documentation: <WORKFLOW.md path>
```

**Notes:**

- No prerequisites or artifact gates.
- This sub-command has no side effects -- it only prints
  information to the conversation.
- If the resolver fails, print the card with the last line
  "Full documentation: .specify/WORKFLOW.md in the cpf plugin".
