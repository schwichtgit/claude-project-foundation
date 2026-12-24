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

Every command below that reads a plugin file uses `$CPF`, the
directory that holds `lib/`, `scaffold/`, and `upgrade-tiers.json`.
Claude Code sets `CLAUDE_PLUGIN_ROOT` to the plugin's install root,
which contains `.claude-plugin/`; resolve `$CPF` once per session:

```bash
CPF="$CLAUDE_PLUGIN_ROOT/.claude-plugin"
[ -d "$CPF" ] || CPF="$CLAUDE_PLUGIN_ROOT"
```

**Plugin-provided files.** Paths under the `plugin-cache` tier of
`$CPF/upgrade-tiers.json` (`.specify/templates/`, `.specify/WORKFLOW.md`,
`.specify/doctor-registry.json`, `prompts/`, `ci/principles/`,
`ci/gitlab/gitlab-ci-guide.md`, `ci/jenkins/`, `CLAUDE.md.template`) exist
only in the plugin; host projects do not have them. Never Read such a path
relative to the host. Resolve it first and Read the printed path:

```bash
bash "$CPF/lib/cpf-resolve-asset.sh" <relpath>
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
2. Resolve the template path via
   `bash "$CPF/lib/cpf-resolve-asset.sh" .specify/templates/constitution-template.md`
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

**Scaffold source:** `$CPF/scaffold/common/` and
`$CPF/scaffold/<platform>/` (`github`, `gitlab`, or `jenkins`).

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
2. **Git init:** If the target directory is not a git repository, run
   `git init -b main`.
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
   `upgrade-tiers.json` at the plugin root via
   `jq -r '.tiers["plugin-cache"][]' "$CPF/upgrade-tiers.json"`.
   Any path in the scaffold that begins with one of these prefixes is
   authoritative in the plugin and must NOT be projected. Hosts read
   these via `cpf_resolve_asset`, shadowable via `.cpf/overrides/`.
6. **Scaffold projection (common files):** Copy all files from
   `scaffold/common/` under the plugin root to the target project
   root, preserving directory structure. Skip any scaffold-relative
   path that begins with a plugin-cache prefix loaded in step 5.
   Per ADR-002 (INFRA-031), `.prettierignore` and
   `.markdownlint-cli2.yaml` are NOT shipped in the scaffold; they
   are produced by the generator in step 9.
   Also create `.specify/proposals/` on the host with
   `mkdir -p "$CLAUDE_PROJECT_DIR/.specify/proposals"` (no
   `.gitkeep` is projected; the directory is plugin-internal
   structure, not content).
7. **Scaffold projection (platform files):** Copy all files from
   `scaffold/<platform>/` under the plugin root to the target project
   root, where `<platform>` is the selected CI platform. Apply the
   same plugin-cache-prefix skip filter.
   **GitLab base variant:** the GitLab scaffold has two CI bases and a
   project gets exactly one. Run
   `V="$(bash "$CPF/lib/cpf-gitlab-variant.sh" detect "$CLAUDE_PROJECT_DIR")"`:
   `mise` when the project has a mise config (`mise.toml`,
   `.mise.toml`, or one under `mise/`, `.mise/`, `.config/`), otherwise
   `default`. mise is optional; without a mise config nothing
   below changes. Do not project
   `$(bash "$CPF/lib/cpf-gitlab-variant.sh" other "$V")`. For `default`,
   project `ci/gitlab/gitlab-ci-base.yml` and the `.gitlab-ci.yml`
   template unchanged. For `mise`, project
   `ci/gitlab/gitlab-ci-base.mise.yml`, and write `.gitlab-ci.yml` from
   `bash "$CPF/lib/cpf-gitlab-variant.sh" host-ci "$CPF/scaffold/gitlab/.gitlab-ci.yml"`
   instead of the template: the include names the mise base, and
   `default: image:` is a `jdxcode/mise` image pinned by tag and
   digest. Tell the user the mise config must provide node, jq, and
   shellcheck (and uv when there is a `uv.lock`, go when there is a
   `go.mod`).
   **GitLab, default base, Go:** when `V` is `default` and
   `git ls-files go.mod '*/go.mod'` finds one, say that the base's node
   image has no go, so the `checks` job fails on the go checks
   (`on_missing_runner` is `fail` in new projects). Recommend a mise
   config with go and the mise base; else a `checks: image:` with node
   and go in `.gitlab-ci.yml`, or `on_missing_runner: "warn"` in
   `.cpf/policy.json`. Do not change any of them without asking.
   After steps 6 and 7, seed the upgrade baseline for every
   overwrite-tier path in `upgrade-tiers.json` that was projected
   (`<src>` is `common` or the platform directory the file came from):

   ```bash
   bash "$CPF/lib/cpf-managed-file.sh" apply \
     "$CLAUDE_PROJECT_DIR" <path> "$CPF/scaffold/<src>/<path>"
   ```

   `apply` installs missing files and records
   `.cpf/upstream-cache/<path>`, so the first upgrade can tell untouched
   files from edited ones.

8. **Discover orchestrators and confirm policy:** The bundled
   `.cpf/policy.json` from step 6 ships sane defaults. Before the
   generator step runs, confirm the orchestrator choice for
   `verify-quality` against signals discovered in the host project,
   and present a numbered summary the user can accept with one
   keystroke.
   1. **Discover signals.** Source the detect helper resolved via
      `bash "$CPF/lib/cpf-resolve-asset.sh" lib/cpf-taskfile-detect.sh`
      and call `has_taskfile_lint_test "$CLAUDE_PROJECT_DIR"`. A
      zero exit means the host has both `lint:` and `test:`
      top-level Taskfile targets and is a `task` candidate for
      `verify-quality`. (TODO: add Makefile and Justfile detection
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

   3. **Default path (Y).** All recommended values are written
      to `.cpf/policy.json` with
      `bash "$CPF/lib/cpf-set-orchestrator.sh" .cpf/policy.json
<none|task>` (or `custom "<command>"` from the drill-in
      path). Do not rewrite the file with `jq`: its layout fails
      the project's prettier gate. Single keystroke is enough.
   4. **Drill-in path.** Walk each tool one at a time. For
      `verify-quality` offer `none | task | custom`. If the user
      picks `custom`, prompt for the `custom_command` string and
      validate it is non-empty before writing. Format and lint
      hooks (prettier, markdownlint, shellcheck) are NOT
      drilled into; they stay on `none` by design (they operate on
      individual changed files, not the whole project).
   5. **Manual edit path (n).** Leave the bundled defaults in
      place and inform the user they can edit
      `.cpf/policy.json` directly later (or re-run init's
      discovery step).
   6. **Validate.** After any write, call the validator
      (`cpf-policy.sh validate <path>`) on the resulting
      `.cpf/policy.json`. A nonzero exit aborts init with the
      validator's stderr message; do not proceed to the generator
      step if validation failed.

9. **Generate platform configs from policy:** Resolve the generator with
   `bash "$CPF/lib/cpf-resolve-asset.sh" lib/cpf-generate-configs.sh`
   and run it as
   `bash "$GEN" --project-dir "$CLAUDE_PROJECT_DIR"`. The script reads
   `.cpf/policy.json` (present since step 6) and writes, with
   write-if-different semantics, one file per tool section present in
   the policy's `hooks`: `.prettierignore` (`prettier`),
   `.markdownlint-cli2.yaml` (`markdownlint`), and
   `.cpf/shellcheck-excludes.txt` (`shellcheck`). A tool with no policy
   section keeps the host's config file untouched. For
   `.markdownlint-cli2.yaml` only the top-level `ignores:` list is
   managed; an existing file keeps its `config:` block, other keys, and
   comments. A nonzero exit aborts init with the generator's stderr
   message; do not proceed to conflict resolution if generation failed.
   Then run
   `bash "$CPF/lib/cpf-coverage-report.sh" "$CLAUDE_PROJECT_DIR"` and
   show its output: tracked files prettier or markdownlint support that
   the policy neither includes nor excludes. Ask whether an earlier CI
   job or hook checked them; if so, offer to add the suggested globs to
   the tool's `include` (or to `exclude` to leave them out on purpose).
10. **Conflict resolution via diffs:** For each file that already exists in
    the target project:
    - If the existing file is identical to the scaffold version, skip it
      silently.
    - If the existing file differs, show `diff -u <existing> <scaffold>` and
      ask "Overwrite <file>? [y/n/d(iff)]". On `y`, overwrite. On `n`, skip.
      On `d`, show the diff again.
    - Overwrite-tier files (see `upgrade-tiers.json`) go through
      `$CPF/lib/cpf-managed-file.sh` so the projected
      version is cached at `.cpf/upstream-cache/<path>`: `apply` for new
      or identical files, `accept` on `y`, `keep` on `n`. Upgrade uses
      that baseline to tell untouched files from locally edited ones.
11. **CLAUDE.md parameterization:** If `CLAUDE.md` does not exist, create
    it from the plugin-provided `CLAUDE.md.template` (resolve with
    `bash "$CPF/lib/cpf-resolve-asset.sh" CLAUDE.md.template`; the
    template itself is not projected). The template uses `[PLACEHOLDER]`
    tokens. Replace the ones init can derive:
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

12. **Make .sh files executable:** Run `chmod +x` on all copied `.sh` files.
13. **Auto-run install-hooks.sh:** Execute
    `.cpf/scripts/install-hooks.sh`. It copies the git hook sources in
    `.cpf/scripts/hooks/` into `.git/hooks/`: `pre-commit` and
    `commit-msg` call the checks runtime in `.cpf/runtime/`;
    `post-checkout`, `post-merge`, and `post-rewrite` keep each worktree
    on its pinned toolchain (`.cpf/runtime/pins.sh trigger`). A hook
    another tool installed (git-lfs) is kept as `<hook>.cpf-chained` and
    runs first. It also records `.cpf/runtime/` as the trusted runtime
    (`cpf-runtime-trusted` in the shared git dir): the automatic
    toolchain triggers (those three hooks and the session hook) run the
    runtime only when the checked-out copy matches, so a fetched branch
    cannot get its own runtime run by a checkout. Relay what the script
    reports.
14. **Doctor check:** Run `.cpf/scripts/doctor.sh` to validate
    prerequisites. Display the compliance report. Doctor
    failures do not block init -- the report is
    informational. Visually separate doctor output from
    file counts with a blank line and header. Doctor ends with
    the pin report from `.cpf/runtime/pins.sh report`: show it
    and relay each finding's fix. Do not create or edit
    `package.json`, lockfiles, `.tool-versions`, or `uv.lock`
    yourself; the project chooses its pins.
15. **Version tracking:** Write the plugin version (from
    `plugin.json`) to `.specforge-version` at the project
    root. Write the selected CI platform to
    `.specforge-ci-platform`.
16. **Summary:** Print file counts (copied, skipped), the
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
2. Resolve the spec template via
   `bash "$CPF/lib/cpf-resolve-asset.sh" .specify/templates/spec-template.md`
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
7. Resolve the plan template via
   `bash "$CPF/lib/cpf-resolve-asset.sh" .specify/templates/plan-template.md`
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
5. Resolve the schema via
   `bash "$CPF/lib/cpf-resolve-asset.sh" .specify/templates/feature-list-schema.json`
   first, then validate the output against the returned path.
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
  plugin-provided, not projected; resolve them with
  `bash "$CPF/lib/cpf-resolve-asset.sh" <relpath>`.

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

1. Run `.cpf/scripts/doctor.sh` from the project root via the
   Bash tool. Use `--output=text` for display.
2. Display the script's stdout output to the user.
3. If the script exits with code 1 (missing required
   tools), summarize which required tools are missing
   and provide the install commands from the output.
4. If the script exits with code 0, confirm the
   environment is ready.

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

**Tier definitions:** `$CPF/upgrade-tiers.json` (`.tiers`, plus the
top-level `relocations` map).

**Tiers:**

- **overwrite** -- cpf-owned files, including the git hook sources and
  scripts under `.cpf/scripts/`, the checks runtime under `.cpf/runtime/`,
  and the CI base files. A file is replaced without prompting only when it
  is unchanged since cpf projected it (its baseline is cached at
  `.cpf/upstream-cache/<path>`) or, without a baseline, matches a released
  cpf version. A locally edited file is kept by default and the new version
  is written to `.cpf/pending/<path>` for a manual merge (step 9).
- **review** -- Commonly customized files. Changes are shown as `diff -u`
  output for the user to accept or reject per file (step 10).
- **customizable** -- User-owned configuration files (e.g.,
  `.cpf/policy.json`) that `init` seeds from the bundled default. Upgrade
  copies the bundled default only when the file is missing and otherwise
  leaves it untouched (step 12).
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
3. **Same-version skip:** Compare `.specforge-version` to the plugin version
   from `plugin.json`. If they match, print "Already at version X.Y.Z.
   Nothing to upgrade." and exit.
4. **Print version transition:** Print "Upgrading from <old> to <new>."
5. **Migration guide (INFRA-029):** Iterate the `migrations` map in
   `upgrade-tiers.json`. For each target-version key that is
   less-than-or-equal-to the plugin version (semver compare) AND is not
   already listed in the host's `.specforge-migrations-applied` file,
   invoke the matching script from the plugin's `lib/` directory. The
   alpha.12 guide (key `0.1.0-alpha.12`) is `cpf-migrate-alpha12.sh`,
   without a dot; future versions get their own scripts named the same
   way. A project set up at or after that version needs no migration:
   the script records it and prints one line. Run as
   `bash "$CPF/lib/cpf-migrate-alpha12.sh"`. Run without a TTY (as
   here), the script never picks an answer itself: when it needs the
   policy-seed answer it prints the question with a recommendation and
   exits 4 without marking the migration applied. Relay the question
   and the recommendation to the user (`infer` when the project already
   has `.prettierignore`, `.markdownlint-cli2.yaml`, or
   `.cpf/shellcheck-excludes.txt`: `defaults` would replace their
   excludes), then rerun with
   `CPF_MIGRATE_ANSWER=<defaults|infer|skip>`. The
   migration script handles its own idempotence (appends to
   `.specforge-migrations-applied` on success) and belt-and-suspenders
   suppresses itself on the cpf source repo (complementing step 1). A
   user can re-display a guide without mutating already-accepted files
   via direct lib invocation with the `--rerun-migration <ver>` flag;
   the upgrade skill itself does not surface that flag.
6. **CI platform re-selection:** Read `.specforge-ci-platform`. Ask the user
   if they want to change platforms: "Current CI: <platform>. Change?
   [Y to keep/gitlab/jenkins]". If the user selects a different platform,
   project the new platform's scaffold files (for `gitlab`, only one
   CI base: apply the init step 7 variant rule). Do NOT delete old platform
   files; instead, list them with: "Previous <platform> CI files remain.
   Remove manually if no longer needed: <file list>".
7. **Read tier definitions:** Read `upgrade-tiers.json` at the plugin
   root for file tier assignments.
8. **Plugin-cache tier:** Skip every scaffold-relative path beginning
   with a plugin-cache prefix. These subtrees are authoritative in
   the plugin and are never projected or reviewed; hosts read them
   via `cpf_resolve_asset` and shadow them with `.cpf/overrides/`.
   Migration messaging for the reorg lives in INFRA-029 (step 5).
9. **Overwrite tier (never discards local edits):** For each file in the
   "overwrite" list, resolve the helper once with
   `MF="$CPF/lib/cpf-managed-file.sh"` and the new version
   `NEW="$CPF/scaffold/<platform-or-common>/<path>"`, then
   first handle files that moved: if `upgrade-tiers.json` has
   `.relocations["<path>"]` (e.g. `.cpf/scripts/hooks/pre-commit` was
   `scripts/hooks/pre-commit` before alpha.12), run
   `bash "$MF" adopt "$CLAUDE_PROJECT_DIR" <path> <legacy-path>`. It copies
   the host's legacy file to the new path when the new path is missing,
   so local edits are kept. Relay every `adopted:` and `leftover:`
   line it prints in the summary: the old copy is dead and still fails
   the project's linters. Never delete it yourself. Then run
   `bash "$MF" status "$CLAUDE_PROJECT_DIR" <path> "$NEW"`. Without a
   cached baseline, a file that matches any released cpf version
   (`lib/cpf-known-upstream.json`) reports `clean`:
   - `missing`, `current`, or `clean` (host still equals the version cpf
     last projected, cached at `.cpf/upstream-cache/<path>`): run
     `bash "$MF" apply ...` without prompting.
   - `unchanged` (edited locally, but upstream has not changed since the
     cached baseline): nothing to do; do not prompt.
   - `modified` (edited since cpf projected it) or `unknown` (no cached
     baseline, e.g. a project set up before alpha.13, and the file
     differs): do NOT overwrite. Show `diff -u <path> "$NEW"` and ask
     "<path> has local changes. [keep/replace] (default keep)". On keep
     (or no answer), run `bash "$MF" keep ...`: the host file stays, the
     new version is written to `.cpf/pending/<path>` for a manual merge.
     On replace, run `bash "$MF" accept ...`.
     List every kept file in the summary with its `.cpf/pending/` path.

   9a. **GitLab base variant (platform `gitlab` only).** Of
   `ci/gitlab/gitlab-ci-base.yml` and `ci/gitlab/gitlab-ci-base.mise.yml`,
   step 9 manages only the active one,
   `A="$(bash "$CPF/lib/cpf-gitlab-variant.sh" active "$CLAUDE_PROJECT_DIR")"`
   (the base the host `.gitlab-ci.yml` includes; else the one on disk;
   else the `detect` result). The other is not installed, not treated as
   a new file in step 14, and not reported as deprecated. A project
   without a mise config stays on the default base. When `A` is
   `default` and
   `bash "$CPF/lib/cpf-gitlab-variant.sh" detect "$CLAUDE_PROJECT_DIR"`
   prints `mise`, never switch silently. Show
   `diff -u .gitlab-ci.yml <(bash "$CPF/lib/cpf-gitlab-variant.sh" host-ci .gitlab-ci.yml)`
   and ask "This project has a mise config. Switch the GitLab CI base to
   ci/gitlab/gitlab-ci-base.mise.yml? [y/N] (default no)". On no (or no
   answer), change nothing. On yes, run `bash "$MF" apply` for the mise
   base, write the `host-ci` output to `.gitlab-ci.yml` (the user
   accepted that diff; `.gitlab-ci.yml` is otherwise skip tier), relay
   any note `host-ci` prints on stderr (the host already sets `image:`
   or `default: image:`, which must then be a `jdxcode/mise` image), and
   list `ci/gitlab/gitlab-ci-base.yml` in the summary as "no longer
   included; remove after checking nothing else includes it". Do not
   delete it. When `host-ci` exits 1, it cannot switch this file safely:
   write nothing, stay on the current base, and relay its message, which
   gives the reason and the change to make by hand.

10. **Review tier:** For each file in the "review" list, handle upgrade
    review. The `Jenkinsfile` entry has a dedicated flow (step 10a);
    every other review-tier entry uses the generic flow (step 10b).
    Platform files belong to one CI platform: an entry that exists only
    under `$CPF/scaffold/<other>/`, where `<other>` is not the platform
    chosen in step 6, is skipped entirely. It is neither reviewed nor
    added; the `Jenkinsfile` is reviewed only for `jenkins`, and
    `.gitlab/...` files only for `gitlab`. Entries under
    `$CPF/scaffold/common/` apply to every platform.

    10a. **Jenkinsfile upstream-cache flow (ADR-008).** The baseline is
    the previously shipped plugin copy cached at
    `.cpf/upstream-cache/Jenkinsfile`, so the diff shows
    upstream-vs-upstream and host-local edits (for example, uncommented
    optional stages) stay invisible. Use the helper rather than inline
    `diff`:
    1. Resolve paths:

       ```bash
       HOST="$CLAUDE_PROJECT_DIR/Jenkinsfile"
       CACHE="$CLAUDE_PROJECT_DIR/.cpf/upstream-cache/Jenkinsfile"
       NEW="$CPF/scaffold/jenkins/Jenkinsfile"
       HELPER="$CPF/lib/cpf-jenkinsfile-upgrade.sh"
       ```

    2. Run `bash "$HELPER" diff "$HOST" "$CACHE" "$NEW"` and capture the
       exit code and stdout.
    3. Exit 0 (baseline and new are identical): skip silently.
    4. Exit 1 (differences): show the captured diff and ask "Accept
       upstream Jenkinsfile changes? [y/n]". On accept, run
       `bash "$HELPER" accept "$HOST" "$CACHE" "$NEW"`. On decline, run
       `bash "$HELPER" decline "$HOST" "$CACHE" "$NEW"`. Both paths
       refresh the cache so the same diff will not reappear next run.
    5. Exit 2 (fresh install -- neither cache nor host exists): only
       when the platform is `jenkins` (step 10 already skips this flow
       otherwise), run `bash "$HELPER" first-run "$HOST" "$CACHE" "$NEW"`
       without prompting, seeding both the host copy and the cache.
    6. Any other exit code: stop the review tier with an error and
       surface stderr from the helper.

    10b. **Generic review flow.** For every other review-tier entry that
    differs from the plugin version, show `diff -u <existing> <plugin>`
    output and ask "Accept this change? [y/n]". Skip files that are
    identical.

11. **Skip tier:** Do nothing for files in the "skip" list.
12. **Customizable tier:** For each file in the "customizable" list, copy
    the bundled default from the scaffold only if the file is missing in
    the host project. If present, leave it untouched.
13. **Generate platform configs from policy:** After the customizable
    tier has guaranteed `.cpf/policy.json` is present on the host,
    regenerate the policy-derived lint configs. Resolve the generator
    with
    `bash "$CPF/lib/cpf-resolve-asset.sh" lib/cpf-generate-configs.sh`
    and run it as `bash "$GEN" --project-dir "$CLAUDE_PROJECT_DIR"`. The
    generator behaves as in init step 9: it writes `.prettierignore`,
    `.markdownlint-cli2.yaml`, and `.cpf/shellcheck-excludes.txt` with
    write-if-different semantics, only for tools with a section in the
    policy's `hooks`, and manages only the `ignores:` list of
    `.markdownlint-cli2.yaml`. A nonzero exit aborts upgrade with the
    generator's stderr message; do not proceed to "new files" if
    generation failed. Then run
    `bash "$CPF/lib/cpf-coverage-report.sh" "$CLAUDE_PROJECT_DIR"` and
    show its output: tracked files prettier or markdownlint support that
    the policy neither includes nor excludes. Ask whether an earlier CI
    job or hook checked them; if so, offer to add the suggested globs to
    the tool's `include` (or to `exclude` to leave them out on purpose).
14. **New files:** Files present in the scaffold but not listed in any
    tier in `upgrade-tiers.json` (and not under a plugin-cache prefix)
    are handled like the overwrite tier (step 9): installed without
    prompting when missing, never replacing local edits. The inactive
    GitLab base (step 9a) is never a new file.
15. **Deprecated files:** Files listed in `upgrade-tiers.json` but no
    longer present in the scaffold are logged as: "Deprecated: <file>
    (no longer in plugin, can be manually removed)". They are NOT
    deleted from the host project.
16. **Make .sh files executable:** Run `chmod +x` on all copied `.sh`
    files.
17. **Re-run install-hooks.sh:** Execute `.cpf/scripts/install-hooks.sh`
    to copy the current `.cpf/scripts/hooks/` sources into `.git/hooks/`
    (it chains hooks other tools installed instead of overwriting them,
    and records the upgraded `.cpf/runtime/` as trusted).
    Then run `bash .cpf/runtime/pins.sh status`. When it reports the
    toolchain stale, tell the user the Stop hook and pre-commit stop
    with one line until it is synced, and that the command is
    `bash .cpf/runtime/pins.sh ensure` (inside Claude Code it runs the
    sync in the background and waits; never run `npm ci`, `uv sync`, or
    `mise install` inline yourself). A project that carried a local mise
    patch in `.cpf/runtime/` gets the new runtime in `.cpf/pending/`:
    say to take the new version and drop the patch.
18. **Update version tracking:** Write the new plugin version to
    `.specforge-version`. Update `.specforge-ci-platform` if the user
    switched platforms.
19. **Summary:** Print counts of overwritten, reviewed
    (accepted/rejected), skipped, new, and deprecated files, and list
    overwrite-tier files kept because of local changes, each with its
    `.cpf/pending/<path>` merge target, and every adopted legacy file
    (for example `scripts/hooks/pre-commit`) as "no longer used by cpf;
    remove after checking nothing else references it". If a kept file
    is `pre-commit`, `commit-msg`, or a CI base file, say that it does
    not call the checks runtime (`.cpf/runtime/`) until the user merges
    the new version from `.cpf/pending/` and re-runs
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

    If the host `.gitlab-ci.yml` sets or references `NODE_VERSION`, say
    the default base still defines it for host jobs, but it no longer
    selects the image (pinned by digest): a different node image goes in
    `default: image:` in `.gitlab-ci.yml`. The mise base does not define
    it; a host job there must set it itself.
    For GitHub, compare the host `ci.yml` (skip tier, never updated) with
    the template: when its `concurrency.group` ends in `github.ref`, say
    that GitHub then cancels a waiting run on the default branch when a
    newer push arrives, and recommend
    `ci-${{ github.event.pull_request.number || github.run_id }}`.

20. **Pin report:** Run `bash .cpf/runtime/pins.sh report` and show
    it: which linters are pinned and by what, which are not, and linter
    installs in the project's own CI files that bypass the pins. Relay
    each finding's fix. Do not pin anything yourself. Say that CI fails
    on `broken` findings (a declared pin that is not honored) and
    reports `unpinned` findings as warnings until the project sets
    `"pins": {"severity": "error"}` in `.cpf/policy.json`.
21. **Project checks:** Run `bash .cpf/scripts/doctor.sh` and relay its
    "Checks" section. In particular, when a project Stop hook in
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
  other policy field. The host's existing `.cpf/policy.json` is in
  the customizable tier and stays untouched (step 12 only seeds
  the bundled default when the file is missing). To switch
  orchestrator post-init, the user edits `.cpf/policy.json`
  directly, or re-runs the init flow's discovery step. (Future
  work: a `doctor` check that re-runs Taskfile detection without
  writing, so the user can audit drift between the host's signals
  and the recorded policy choice.)

### /cpf:specforge help

**Purpose:** Print a concise reference card showing all
sub-commands, their purpose, and the mandatory workflow order.

**Workflow:**

1. `.specify/WORKFLOW.md` is plugin-provided. Resolve its path with
   `bash "$CPF/lib/cpf-resolve-asset.sh" .specify/WORKFLOW.md` and put the
   printed path in place of `<WORKFLOW.md path>` in the card's last line.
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
