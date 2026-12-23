#!/usr/bin/env bash
# Rule 05: Keep the secret-detection regex defined in exactly one place
# (lib/vix-common.sh as VIX_SECRET_PATTERN) so commit hooks, CI, checks, and
# memory guards never drift out of sync.
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
ROOT="$(cd -P "$ROOT" && pwd)"

SIG='BEGIN \(\[A-Z\]\+ \)\?PRIVATE KEY\|gh\[pousr\]_\|github_pat_\[A-Za-z0-9_\]\|sk-\(ant\|proj\)-\[A-Za-z0-9_-\]'
violations=()

while IFS= read -r -d '' f; do
    rel="${f#"$ROOT/"}"
    case "$rel" in
        lib/vix-common.sh|checks/rules/05-single-secret-pattern.sh|checks/repeat-mistakes.md|tests/*)
            continue
            ;;
    esac
    rc=0
    LC_ALL=C grep -q "$SIG" "$f" || rc=$?
    if [ "$rc" -eq 0 ]; then
        violations+=("$rel")
    elif [ "$rc" -ne 1 ]; then
        echo "05-single-secret-pattern: grep failed with exit status ${rc} on ${rel}" >&2
        exit 1
    fi
done < <(find "$ROOT" \( -path "$ROOT/.git" -o -path "$ROOT/.worktrees" \) -prune -o -type f -print0)

if [ "${#violations[@]}" -gt 0 ]; then
    echo "05-single-secret-pattern: duplicate secret regex found outside lib/vix-common.sh (source VIX_SECRET_PATTERN instead):" >&2
    printf '  - %s\n' "${violations[@]}" >&2
    exit 1
fi
