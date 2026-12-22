#!/usr/bin/env bash
# Rule 01: Every bash script must enable `set -euo pipefail` near the top
# unless explicitly exempted with `# vix:allow-non-strict`.
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
violations=()

while IFS= read -r -d '' f; do
    first_line="$(head -n 1 "$f" 2>/dev/null || true)"
    case "$first_line" in
        '#!'*bash*) ;;
        *) continue ;;
    esac
    header="$(head -n 25 "$f")"
    if printf '%s\n' "$header" | grep -qE '^[[:space:]]*set[[:space:]]+-euo[[:space:]]+pipefail([[:space:]]|$)|vix:allow-non-strict'; then
        continue
    fi
    violations+=("${f#"$ROOT/"}")
done < <(find "$ROOT" -path "$ROOT/.git" -prune -o -type f \( -name '*.sh' -o -path "$ROOT/bin/*" \) -print0)

if [ "${#violations[@]}" -gt 0 ]; then
    echo "01-strict-bash: missing 'set -euo pipefail' (or '# vix:allow-non-strict') in:" >&2
    printf '  - %s\n' "${violations[@]}" >&2
    exit 1
fi
