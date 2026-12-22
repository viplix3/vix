#!/usr/bin/env bash
# Rule 04: Fail if Unicode em-dash (U+2014) appears in any non-binary text file
# under ROOT (respecting .gitignore when ROOT is a git worktree root).
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
REAL_ROOT="$(cd -P "$ROOT" && pwd)"
EM_DASH="$(printf '\342\200\224')"

hits=()

record_file_hits() {
    local files_out="$1" file rel lines_out match lineno rc
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        rel="${file#"$REAL_ROOT/"}"
        rc=0
        lines_out="$(LC_ALL=C grep -n -a -F -- "$EM_DASH" "$file")" || rc=$?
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
    done <<< "$files_out"
}

scan_batch() {
    local out="" rc=0
    out="$(LC_ALL=C grep -l -I -F -- "$EM_DASH" "$@")" || rc=$?
    if [ "$rc" -eq 0 ]; then
        record_file_hits "$out"
    elif [ "$rc" -ne 1 ]; then
        echo "04-no-em-dash: grep failed with exit status ${rc} while scanning ${REAL_ROOT}" >&2
        exit 1
    fi
}

top="$(git -C "$REAL_ROOT" rev-parse --show-toplevel 2>/dev/null || true)"
if [ -n "$top" ] && [ "$top" = "$REAL_ROOT" ]; then
    list_file="$(mktemp)"
    trap 'rm -f "$list_file"' EXIT
    if ! git -C "$REAL_ROOT" ls-files -z --cached --others --exclude-standard > "$list_file"; then
        echo "04-no-em-dash: git ls-files failed while scanning ${REAL_ROOT}" >&2
        exit 1
    fi
    batch=()
    while IFS= read -r -d '' rel; do
        full="${REAL_ROOT}/${rel}"
        [ -f "$full" ] && [ ! -L "$full" ] || continue
        batch+=("$full")
        if [ "${#batch[@]}" -ge 200 ]; then
            scan_batch "${batch[@]}"
            batch=()
        fi
    done < "$list_file"
    if [ "${#batch[@]}" -gt 0 ]; then
        scan_batch "${batch[@]}"
    fi
else
    out=""
    rc=0
    out="$(LC_ALL=C grep -r -l -I -F --exclude-dir=.git -- "$EM_DASH" "$REAL_ROOT")" || rc=$?
    if [ "$rc" -eq 0 ]; then
        record_file_hits "$out"
    elif [ "$rc" -ne 1 ]; then
        echo "04-no-em-dash: grep failed with exit status ${rc} while scanning ${REAL_ROOT}" >&2
        exit 1
    fi
fi

if [ "${#hits[@]}" -gt 0 ]; then
    echo "04-no-em-dash: Unicode em-dash (U+2014) found in:" >&2
    printf '  - %s\n' "${hits[@]}" >&2
    exit 1
fi
