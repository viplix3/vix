#!/usr/bin/env bash
# Rule 05: Keep the secret-detection regex defined in exactly one place
# (lib/vix-common.sh as VIX_SECRET_PATTERN) so commit hooks, CI, checks, and
# memory guards never drift out of sync.
set -euo pipefail

unset CDPATH
ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
ROOT="$(cd -P "$ROOT" && pwd)"

list="$(mktemp)"
errs="$(mktemp)"
trap 'rm -f "$list" "$errs"' EXIT
use_git=0
if git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    use_git=1
    # git ls-files only warns (exit 0) on unreadable directories, so any stderr fails closed.
    if ! git -C "$ROOT" ls-files -z --cached --others --exclude-standard > "$list" 2> "$errs" || [ -s "$errs" ]; then
        echo "05-single-secret-pattern: git ls-files failed while scanning ${ROOT}" >&2
        cat "$errs" >&2
        exit 1
    fi
else
    if ! find "$ROOT" \( -path "$ROOT/.git" -o -path "$ROOT/.worktrees" \) -prune -o -type f -print0 > "$list"; then
        echo "05-single-secret-pattern: find failed while scanning ${ROOT}" >&2
        exit 1
    fi
fi

violations=()

while IFS= read -r -d '' entry; do
    if [ "$use_git" -eq 1 ]; then
        rel="$entry"
        f="${ROOT}/${rel}"
        [ ! -L "$f" ] && [ -f "$f" ] || continue
    else
        f="$entry"
        rel="${f#"$ROOT/"}"
    fi
    case "$rel" in
        lib/vix-common.sh|checks/rules/05-single-secret-pattern.sh|checks/repeat-mistakes.md|tests/*)
            continue
            ;;
    esac
    rc=0
    LC_ALL=C grep -qF \
        -e 'BEGIN ([A-Z]+ )?PRIVATE KEY' \
        -e 'gh[pousr]_' \
        -e 'github_pat_[' \
        -e 'sk-(ant|proj)-' \
        -e 'sk-ant-[' \
        -e 'AKIA[0-9A-Z]{16}' \
        -e 'glpat-[' \
        -e 'tskey-[' \
        -e 'xox[baprs]-' \
        -e 'AIza[0-9A-Za-z' \
        "$f" || rc=$?
    if [ "$rc" -eq 0 ]; then
        violations+=("$rel")
    elif [ "$rc" -ne 1 ]; then
        echo "05-single-secret-pattern: grep failed with exit status ${rc} on ${rel}" >&2
        exit 1
    fi
done < "$list"

if [ "${#violations[@]}" -gt 0 ]; then
    echo "05-single-secret-pattern: duplicate secret regex found outside lib/vix-common.sh (source VIX_SECRET_PATTERN instead):" >&2
    printf '  - %s\n' "${violations[@]}" >&2
    exit 1
fi
