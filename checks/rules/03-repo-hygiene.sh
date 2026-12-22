#!/usr/bin/env bash
# Rule 03: Enforce repo structural hygiene:
#   - AGENTS.md and rules/AGENTS.md exist
#   - CLAUDE.md is a symlink to AGENTS.md (single source of truth)
#   - Every skills/*/*/SKILL.md has valid YAML frontmatter with non-empty string name & description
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

HAS_PYYAML=0
if command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' 2>/dev/null; then
    HAS_PYYAML=1
fi

validate_frontmatter() {
    local fm="$1" rel="$2"
    if [ "$HAS_PYYAML" -eq 1 ]; then
        local err
        if ! err="$(printf '%s\n' "$fm" | python3 -c '
import sys, yaml
try:
    data = yaml.safe_load(sys.stdin.read())
except Exception as exc:
    print(f"invalid YAML frontmatter: {exc}")
    sys.exit(1)
if not isinstance(data, dict):
    print("frontmatter must be a YAML mapping")
    sys.exit(1)
for key in ("name", "description"):
    val = data.get(key)
    if not isinstance(val, str) or not val.strip():
        print(f"frontmatter '\''{key}'\'' must be a non-empty string")
        sys.exit(1)
' 2>&1)"; then
            errors+=("${rel}: ${err}")
        fi
        return 0
    fi

    local key val
    for key in name description; do
        val="$(printf '%s\n' "$fm" | sed -nE "s/^${key}:[[:space:]]*(.*)$/\1/p" | head -1)"
        # Strip inline YAML comments for unquoted scalars
        case "$val" in
            \"*\"|\'*\') ;;
            *) val="${val%%#*}" ;;
        esac
        val="$(printf '%s' "$val" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
        if [ -z "$val" ] || [ "$val" = "null" ] || [ "$val" = "~" ]; then
            errors+=("${rel}: frontmatter '${key}' must be a non-empty string")
        else
            case "$val" in
                \[*\]) ;;
                \[*)   errors+=("${rel}: frontmatter '${key}' has malformed YAML syntax") ;;
                \{*\}) ;;
                \{*)   errors+=("${rel}: frontmatter '${key}' has malformed YAML syntax") ;;
            esac
        fi
    done
}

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
    validate_frontmatter "$frontmatter" "$rel"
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
