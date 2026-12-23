#!/usr/bin/env bash
# Rule 02: Fail if private key headers or common API/PAT tokens appear in any
# non-binary file under ROOT. Reports filenames only (never echoes secret values).
set -euo pipefail

unset CDPATH
RULE_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib/vix-common.sh
source "${RULE_DIR}/../../lib/vix-common.sh"

ROOT="${1:-$(cd "${RULE_DIR}/../.." && pwd)}"

rc=0
matches="$(grep -r -l -I -E --exclude-dir=.git "$VIX_SECRET_PATTERN" "$ROOT")" || rc=$?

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
