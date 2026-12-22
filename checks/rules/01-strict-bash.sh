#!/usr/bin/env bash
# Rule 01: Every bash script must enable `set -euo pipefail` as its first
# executable command unless explicitly exempted with `# vix:allow-non-strict`
# in its leading comment prologue (so heredoc contents cannot satisfy the rule).
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
violations=()

while IFS= read -r -d '' f; do
    first_line="$(head -n 1 "$f" 2>/dev/null || true)"
    case "$first_line" in
        '#!'*bash*) ;;
        *) continue ;;
    esac
    ok=0
    while IFS= read -r line; do
        # Strip leading whitespace
        trimmed="${line#"${line%%[![:space:]]*}"}"
        # Skip empty lines and comments (checking for explicit opt-out comment)
        if [ -z "$trimmed" ]; then
            continue
        fi
        case "$trimmed" in
            '#'*)
                case "$trimmed" in
                    *vix:allow-non-strict*) ok=1; break ;;
                esac
                continue
                ;;
        esac
        # First non-comment executable line must enable strict mode
        if grep -qE '^set[[:space:]]+-euo[[:space:]]+pipefail([[:space:]]|#|$)' <<<"$trimmed"; then
            ok=1
        fi
        break
    done < "$f"
    [ "$ok" -eq 1 ] || violations+=("${f#"$ROOT/"}")
done < <(find "$ROOT" \( -path "$ROOT/.git" -o -path "$ROOT/.worktrees" \) -prune -o -type f \( -name '*.sh' -o -path "$ROOT/bin/*" -o -path "$ROOT/hooks/*" \) -print0)

if [ "${#violations[@]}" -gt 0 ]; then
    echo "01-strict-bash: missing 'set -euo pipefail' prologue (or '# vix:allow-non-strict') in:" >&2
    printf '  - %s\n' "${violations[@]}" >&2
    exit 1
fi
