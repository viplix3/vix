#!/usr/bin/env bash
# Rule 02: Fail if private key headers or common API/PAT tokens appear in any
# non-binary file under ROOT. Reports filenames only (never echoes secret values).
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
PATTERN='BEGIN ([A-Z]+ )?PRIVATE KEY|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-ant-[A-Za-z0-9_-]{20,}|AKIA[0-9A-Z]{16}'

rc=0
matches="$(grep -r -l -I -E --exclude-dir=.git "$PATTERN" "$ROOT")" || rc=$?

if [ "$rc" -eq 0 ]; then
    echo "02-no-secrets: potential secret or private key detected in:" >&2
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        printf '  - %s\n' "${f#"$ROOT/"}" >&2
    done <<< "$matches"
    exit 1
elif [ "$rc" -ne 1 ]; then
    echo "02-no-secrets: grep failed with exit status ${rc} while scanning ${ROOT}" >&2
    exit 1
fi
