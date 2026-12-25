#!/usr/bin/env bash
# Rule 06: Serialize writers with vix_with_lock (lib/vix-common.sh), never a bare
# `flock`: stock macOS has no flock, and hand-rolled fallbacks either skipped the
# lock (vix account add) or raced on reclaim (PR #14). A line that must
# call flock directly (e.g. a remote sh script that cannot source vix-common.sh)
# carries a `# vix:allow-flock (<reason>)` marker.
set -euo pipefail

unset CDPATH
ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
ROOT="$(cd -P "$ROOT" && pwd)"

violations=()
while IFS= read -r -d '' f; do
    rel="${f#"$ROOT/"}"
    case "$rel" in
        lib/vix-common.sh|tests/*|checks/rules/06-flock-via-vix-with-lock.sh) continue ;;
    esac
    while IFS= read -r hit; do
        violations+=("${rel}:${hit}")
    done < <(awk '
        /vix:allow-flock/ || /^[[:space:]]*#/ { next }
        { line = $0; gsub(/"[^"]*"|\047[^\047]*\047|command -v flock/, "", line) }  # drop quoted text
        line ~ /(^|[^[:alnum:]_.-])flock([[:space:]]|$)/ { print FNR }' "$f")
    # shortcut: flock inside quoted text (an ssh or bash -c command string) is not flagged; reviews catch those.
done < <(find "$ROOT" \( -path "$ROOT/.git" -o -path "$ROOT/.worktrees" \) -prune -o -type f \( -name '*.sh' -o -path "$ROOT/bin/*" -o -path "$ROOT/hooks/*" \) -print0)

if [ "${#violations[@]}" -gt 0 ]; then
    echo "06-flock-via-vix-with-lock: bare flock found; use vix_with_lock (it falls back to a noclobber PID lock without flock):" >&2
    printf '  - %s\n' "${violations[@]}" >&2
    exit 1
fi
