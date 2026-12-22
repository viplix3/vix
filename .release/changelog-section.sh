#!/usr/bin/env bash
# Prints the changelog section for version $1 from stdin, without its header.
set -euo pipefail

VERSION="${1:?usage: changelog-section.sh <X.Y.Z> < CHANGELOG.md}"
awk -v hdr="## [${VERSION}]" '
  index($0, hdr) == 1 { found = 1; next }
  found && /^## \[/   { exit }
  found               { print }
'
