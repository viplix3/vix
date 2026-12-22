#!/usr/bin/env bash
# Rule 04: Fail if Unicode em-dash (U+2014) appears in any non-binary text file
# under ROOT (respecting .gitignore when ROOT is a git worktree root).
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
REAL_ROOT="$(cd -P "$ROOT" && pwd)"
EM_DASH="$(printf '\342\200\224')"

list_file="$(mktemp)"
trap 'rm -f "$list_file"' EXIT

hits=()

record_file() {
    local file="$1" rel nul_count lines_out match lineno rc=0
    rel="${file#"$REAL_ROOT/"}"
    LC_ALL=C grep -q -I -F -- "$EM_DASH" "$file" || rc=$?
    if [ "$rc" -eq 1 ]; then
        return 0
    elif [ "$rc" -ne 0 ]; then
        echo "04-no-em-dash: grep failed with exit status ${rc} while scanning ${rel}" >&2
        exit 1
    fi
    # Confirm no NUL byte appears later in the file (grep -q -I stops at the first match).
    nul_count="$(LC_ALL=C tr -cd '\000' < "$file" | wc -c)"
    if [ "${nul_count//[[:space:]]/}" -gt 0 ]; then
        return 0
    fi
    rc=0
    lines_out="$(LC_ALL=C grep -n -F -- "$EM_DASH" "$file")" || rc=$?
    if [ "$rc" -eq 0 ]; then
        while IFS= read -r match; do
            [ -n "$match" ] || continue
            lineno="${match%%:*}"
            hits+=("${rel}:${lineno}")
        done <<< "$lines_out"
    elif [ "$rc" -ne 1 ]; then
        echo "04-no-em-dash: grep failed with exit status ${rc} while scanning ${rel}" >&2
        exit 1
    fi
}

scan_batch() {
    local rc=0 file
    LC_ALL=C grep -q -I -F -- "$EM_DASH" "$@" || rc=$?
    if [ "$rc" -eq 0 ]; then
        for file in "$@"; do
            record_file "$file"
        done
    elif [ "$rc" -ne 1 ]; then
        echo "04-no-em-dash: grep failed with exit status ${rc} while scanning ${REAL_ROOT}" >&2
        exit 1
    fi
}

top="$(git -C "$REAL_ROOT" rev-parse --show-toplevel 2>/dev/null || true)"
batch=()
if [ -n "$top" ] && [ "$top" = "$REAL_ROOT" ]; then
    if ! git -C "$REAL_ROOT" ls-files -z --cached --others --exclude-standard > "$list_file"; then
        echo "04-no-em-dash: git ls-files failed while scanning ${REAL_ROOT}" >&2
        exit 1
    fi
    while IFS= read -r -d '' rel; do
        full="${REAL_ROOT}/${rel}"
        [ -f "$full" ] && [ ! -L "$full" ] || continue
        batch+=("$full")
        if [ "${#batch[@]}" -ge 200 ]; then
            scan_batch "${batch[@]}"
            batch=()
        fi
    done < "$list_file"
else
    if ! find "$REAL_ROOT" -path "$REAL_ROOT/.git" -prune -o -type f -print0 > "$list_file"; then
        echo "04-no-em-dash: find failed while scanning ${REAL_ROOT}" >&2
        exit 1
    fi
    while IFS= read -r -d '' full; do
        [ -f "$full" ] && [ ! -L "$full" ] || continue
        batch+=("$full")
        if [ "${#batch[@]}" -ge 200 ]; then
            scan_batch "${batch[@]}"
            batch=()
        fi
    done < "$list_file"
fi

if [ "${#batch[@]}" -gt 0 ]; then
    scan_batch "${batch[@]}"
fi

if [ "${#hits[@]}" -gt 0 ]; then
    echo "04-no-em-dash: Unicode em-dash (U+2014) found in:" >&2
    printf '  - %s\n' "${hits[@]}" >&2
    exit 1
fi
