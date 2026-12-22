#!/usr/bin/env bash
# Rule 03: Enforce repo structural hygiene:
#   - AGENTS.md and rules/AGENTS.md exist
#   - CLAUDE.md is a symlink to AGENTS.md (single source of truth)
#   - Every skills/*/*/SKILL.md has valid YAML frontmatter with name & description
#   - Every checks/rules/*.sh is executable
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
errors=()

[ -f "$ROOT/AGENTS.md" ] || errors+=("missing AGENTS.md")
[ -f "$ROOT/rules/AGENTS.md" ] || errors+=("missing rules/AGENTS.md")

if [ ! -L "$ROOT/CLAUDE.md" ]; then
    errors+=("CLAUDE.md must be a symlink to AGENTS.md")
elif [ "$(readlink "$ROOT/CLAUDE.md")" != "AGENTS.md" ]; then
    errors+=("CLAUDE.md must point to AGENTS.md (got '$(readlink "$ROOT/CLAUDE.md")')")
fi

while IFS= read -r -d '' skill; do
    rel="${skill#"$ROOT/"}"
    first="$(head -n 1 "$skill" 2>/dev/null || true)"
    if [ "$first" != "---" ]; then
        errors+=("${rel}: missing YAML frontmatter opening '---'")
        continue
    fi
    frontmatter="$(awk 'NR==1 {next} /^---$/ {found=1; exit} {print} END {if (!found) exit 2}' "$skill" 2>/dev/null)" || {
        errors+=("${rel}: unterminated YAML frontmatter")
        continue
    }
    if ! printf '%s\n' "$frontmatter" | grep -qE '^name:[[:space:]]*[^[:space:]]'; then
        errors+=("${rel}: frontmatter missing 'name:'")
    fi
    if ! printf '%s\n' "$frontmatter" | grep -qE '^description:[[:space:]]*[^[:space:]]'; then
        errors+=("${rel}: frontmatter missing 'description:'")
    fi
done < <(find "$ROOT/skills" -maxdepth 3 -name 'SKILL.md' -type f -print0 2>/dev/null || true)

if [ -d "$ROOT/checks/rules" ]; then
    while IFS= read -r -d '' rule; do
        [ -x "$rule" ] || errors+=("${rule#"$ROOT/"}: rule script is not executable")
    done < <(find "$ROOT/checks/rules" -maxdepth 1 -name '*.sh' -type f -print0)
fi

if [ "${#errors[@]}" -gt 0 ]; then
    echo "03-repo-hygiene: structural violations found:" >&2
    printf '  - %s\n' "${errors[@]}" >&2
    exit 1
fi
