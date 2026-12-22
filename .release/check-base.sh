#!/usr/bin/env bash
# Fails if the release PR merged by HEAD contains changes not listed in its
# changelog (e.g. main moved after prepare-release ran, or extra files were
# added to the release branch).
# Works for GitHub synthetic PR merge commits (pull_request), merge commits,
# squash merges, and rebase merges on main.
set -euo pipefail

ONTO="$(git rev-parse 'HEAD^1')"
RELEASE="$(git log --format=%H --grep='^Prepared-from: ' "${ONTO}..HEAD" | tail -1)"
[ -n "$RELEASE" ] || {
    echo "no Prepared-from trailer in the release commit; only release-prepare can open a release PR" >&2
    exit 1
}

PREPARED="$(git log -1 --format='%(trailers:key=Prepared-from,valueonly)' "$RELEASE" | head -1 | tr -d '[:space:]')"
if [ "$PREPARED" != "$ONTO" ]; then
    echo "main has moved from ${PREPARED} to ${ONTO} since this release was prepared." >&2
    echo "Close the release PR, delete its branch, and run Prepare Release again." >&2
    exit 1
fi

EXTRA="$(git diff --name-only "$ONTO" HEAD | grep -Evx 'VERSION|CHANGELOG\.md' || true)"
if [ -n "$EXTRA" ]; then
    printf 'the release PR may only change VERSION and CHANGELOG.md, not:\n%s\n' "$EXTRA" >&2
    exit 1
fi
