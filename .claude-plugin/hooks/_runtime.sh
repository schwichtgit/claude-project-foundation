#!/bin/bash
# shellcheck shell=bash
# Sourced by the plugin hooks. Resolves which cpf checks runtime to run:
# the project's projected .cpf/runtime/ (the version the project committed),
# else the copy bundled with the plugin (projects set up before alpha.14).
#
#   cpf_runtime_dir <project_root>   prints the runtime directory
#   cpf_runtime_version_note <project_root>
#                                    one stderr line when the project's
#                                    runtime differs from the plugin's
#   cpf_hook_project_root [dir]      prints the checkout a hook works on
#   cpf_runtime_file <project_root> <relative path>
#                                    a runtime file, from the bundled copy
#                                    when the project's runtime lacks it
#   cpf_working_tool <jq|python3>    prints the first copy on PATH that runs
#   cpf_hook_fields <file> <field>   prints a field of the hook's JSON input

_CPF_HOOK_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
CPF_BUNDLED_RUNTIME="$_CPF_HOOK_DIR/../scaffold/common/.cpf/runtime"

# The checkout a hook works on: the git toplevel of <dir> (default: the
# hook's working directory, which is the session's shell directory).
# CLAUDE_PROJECT_DIR names the checkout the session started in; when the
# shell is in another worktree of the same repository, that worktree is
# the one with the changes, so it wins. A directory in an unrelated
# repository, or outside any repository, falls back to CLAUDE_PROJECT_DIR.
#
# CLAUDE_PROJECT_DIR can also be a directory below the toplevel with its
# own .cpf (a project inside a monorepo). It is the project then, for a
# <dir> inside it; in another worktree, the same directory there is.
# Callers export the result as CLAUDE_PROJECT_DIR so the policy loader,
# formatter dispatch and runtime all resolve the same checkout.
cpf_hook_project_root() {
    local dir="${1:-$PWD}" top project common_top common_project
    local top_p project_p project_top dir_p sub=""
    top="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null || true)"
    project="${CLAUDE_PROJECT_DIR:-}"
    if [[ -z "$project" ]]; then
        printf '%s\n' "${top:-$dir}"
        return 0
    fi
    if [[ -n "$top" ]]; then
        # Same checkout: keep CLAUDE_PROJECT_DIR's spelling. git prints the
        # physical path; a project reached through a symlink must keep
        # matching edited file paths and root-relative exclude globs.
        top_p="$(cd -P "$top" && pwd -P)"
        project_p="$(cd -P "$project" 2>/dev/null && pwd -P || true)"
        if [[ "$project_p" == "$top_p" ]]; then
            printf '%s\n' "$project"
            return 0
        fi
        # The project's place in its own checkout, when it has a .cpf of
        # its own. Compared by toplevel, not by path alone: a worktree
        # under <project>/.claude/worktrees/ is inside the project's path
        # but is another checkout.
        if [[ -n "$project_p" && -d "$project_p/.cpf" ]]; then
            project_top="$(git -C "$project_p" rev-parse --show-toplevel 2>/dev/null || true)"
            [[ -n "$project_top" ]] && project_top="$(cd -P "$project_top" && pwd -P)"
            if [[ -n "$project_top" && "$project_p" == "$project_top"/* ]]; then
                sub="${project_p#"$project_top"/}"
            fi
        fi
        if [[ -n "$sub" ]]; then
            dir_p="$(cd -P "$dir" 2>/dev/null && pwd -P || true)"
            if [[ -d "$top_p/$sub/.cpf" && "$dir_p/" == "$top_p/$sub"/* ]]; then
                if [[ "$project_top" == "$top_p" ]]; then
                    printf '%s\n' "$project"
                    return 0
                fi
            else
                sub=""
            fi
        fi
        common_top="$(cd "$top" && cd -P "$(git rev-parse --git-common-dir)" 2>/dev/null && pwd -P || true)"
        common_project="$(cd "$project" 2>/dev/null && cd -P "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null && pwd -P || true)"
        if [[ -n "$common_top" && "$common_top" == "$common_project" ]]; then
            printf '%s\n' "$top${sub:+/$sub}"
            return 0
        fi
    fi
    printf '%s\n' "$project"
}

cpf_runtime_dir() {
    local project_root="$1"
    if [[ -f "$project_root/.cpf/runtime/verify.sh" ]]; then
        printf '%s\n' "$project_root/.cpf/runtime"
    else
        printf '%s\n' "$CPF_BUNDLED_RUNTIME"
    fi
}

cpf_runtime_version_note() {
    local project_root="$1" project_version bundled_version
    [[ -f "$project_root/.cpf/runtime/verify.sh" ]] || return 0
    project_version="$(cat "$project_root/.cpf/runtime/VERSION" 2>/dev/null || echo unknown)"
    bundled_version="$(cat "$CPF_BUNDLED_RUNTIME/VERSION" 2>/dev/null || echo unknown)"
    if [[ "$project_version" != "$bundled_version" ]]; then
        echo "cpf: project checks runtime is $project_version; plugin ships" \
            "$bundled_version (run /cpf:specforge upgrade to adopt it)" >&2
    fi
}

# A project's runtime can be older than the plugin and lack a file that a
# hook needs.
cpf_runtime_file() {
    local file
    file="$(cpf_runtime_dir "$1")/$2"
    [[ -f "$file" ]] || file="$CPF_BUNDLED_RUNTIME/$2"
    printf '%s\n' "$file"
}

# A tool can be on PATH and still not run: a mise or asdf shim fails when
# the current directory pins no version. Each copy on PATH is tried.
cpf_working_tool() {
    local tool="$1" candidate probe
    case "$tool" in
        jq) probe=(-n 1) ;;
        python3) probe=(-c 'print(1)') ;;
        *) return 1 ;;
    esac
    while IFS= read -r candidate; do
        if [[ "$("$candidate" "${probe[@]}" 2>/dev/null </dev/null || true)" == 1 ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done < <(type -ap "$tool" 2>/dev/null || true)
    return 1
}

# cpf_hook_fields <file> <field>: a field of the hook input in <file>.
#   file_path | command | stop_hook_active | content (every text the tool
#   writes, joined by newlines)
# Exit 0 printed (empty when absent), 1 the input is not valid JSON,
# 3 neither jq nor python3 runs. The tools are only probed after a
# failure, so the usual case costs one jq process.
cpf_hook_fields() {
    local file="$1" field="$2" filter jq_bin py out
    case "$field" in
        file_path | command) filter=".tool_input.$field // empty" ;;
        stop_hook_active) filter='.stop_hook_active // false' ;;
        content)
            filter='[.tool_input.content, .tool_input.new_string,
                (.tool_input.edits // [] | .[]? | .new_string)]
                | map(select(type == "string")) | join("\n")'
            ;;
        *) return 1 ;;
    esac
    # Held back until jq has succeeded: a jq that dies halfway must not
    # leave half a value in front of the next reader's.
    # And a jq that prints nothing may be one that does nothing.
    if { out="$(jq -r "$filter" "$file")"; } 2>/dev/null \
        && [[ -n "$out" || "$(jq -n 1 2>/dev/null </dev/null || true)" == 1 ]]; then
        printf '%s\n' "$out"
        return 0
    fi
    if jq_bin="$(cpf_working_tool jq)"; then
        "$jq_bin" -r "$filter" "$file" 2>/dev/null || return 1
        return 0
    fi
    py="$(cpf_working_tool python3)" || return 3
    "$py" - "$file" "$field" <<'PYTHON' 2>/dev/null || return 1
import json
import sys

path, field = sys.argv[1:3]
with open(path, encoding="utf-8", errors="replace") as f:
    data = json.load(f)
tool = data.get("tool_input") or {}
if field == "stop_hook_active":
    out = "true" if data.get(field) else "false"
elif field == "content":
    texts = [tool.get("content"), tool.get("new_string")]
    texts += [e.get("new_string") for e in tool.get("edits") or []]
    out = "\n".join(t for t in texts if isinstance(t, str))
else:
    out = tool.get(field) or ""
sys.stdout.buffer.write((out + "\n").encode("utf-8", "surrogatepass"))
PYTHON
}

# Shown to the user (a hook's stderr is not, when it exits 0). Print at
# most one per run: Claude Code reads the hook's stdout as one JSON object.
# Through tr, not ${1//...}: bash 3.2 takes minutes for that on a long text.
cpf_hook_user_note() {
    local text
    text="$(printf '%s' "$1" | LC_ALL=C tr -d '"\134' | LC_ALL=C tr '\000-\037\177' ' ')"
    if [[ "${#text}" -gt 1000 ]]; then
        text="$(printf '%s' "$text" | LC_ALL=C tr -d '\200-\377')"
        text="${text:0:1000} ..."
    fi
    echo "cpf: $text" >&2 || true
    printf '{"systemMessage": "cpf: %s"}\n' "$text"
}
