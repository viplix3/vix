#!/usr/bin/env bash
# Writes a validated X.Y.Z version to VERSION and verifies it landed.
set -euo pipefail

VERSION="${1:?usage: write-version.sh <X.Y.Z>}"
if ! printf '%s\n' "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    echo "invalid semver version: '${VERSION}'" >&2
    exit 1
fi

printf '%s\n' "$VERSION" > VERSION.new
mv VERSION.new VERSION

ACTUAL="$(tr -d '[:space:]' < VERSION)"
[ "$ACTUAL" = "$VERSION" ] || { echo "VERSION did not pick up ${VERSION} (got ${ACTUAL})" >&2; exit 1; }
