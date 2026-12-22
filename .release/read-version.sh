#!/usr/bin/env bash
# Prints the current semver version declared in VERSION.
set -euo pipefail

[ -f VERSION ] || { echo "missing VERSION file" >&2; exit 1; }
ver="$(tr -d '[:space:]' < VERSION)"
if ! printf '%s\n' "$ver" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    echo "invalid version in VERSION: '${ver}'" >&2
    exit 1
fi
printf '%s\n' "$ver"
