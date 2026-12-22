#!/usr/bin/env bash
# Verifies that the latest GitHub Actions check run named $3 (default: ci) on
# commit $2 of repository $1 has completed with conclusion "success".
# Fails closed on missing, queued, in-progress, failed, or non-Actions runs.
set -euo pipefail

REPO="${1:?usage: check-ci.sh <owner/repo> <commit-sha> [check-name]}"
SHA="${2:?usage: check-ci.sh <owner/repo> <commit-sha> [check-name]}"
CHECK_NAME="${3:-ci}"

command -v gh >/dev/null 2>&1 || { echo "Error: gh CLI is required." >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "Error: jq is required." >&2; exit 1; }

if ! raw="$(gh api --paginate -X GET "repos/${REPO}/commits/${SHA}/check-runs" -f "check_name=${CHECK_NAME}" -F per_page=100)"; then
    echo "Error: failed to query check runs for ${REPO}@${SHA}." >&2
    exit 1
fi

latest="$(printf '%s\n' "$raw" | jq -sc --arg name "$CHECK_NAME" '
    [.[].check_runs[]? | select((.app.slug // "") == "github-actions" and .name == $name)]
    | sort_by(.id)
    | last // empty
')"

if [ -z "$latest" ]; then
    echo "CI check '${CHECK_NAME}' has not run for ${SHA}; wait for CI on main to pass and retry." >&2
    exit 1
fi

status="$(printf '%s\n' "$latest" | jq -r '.status // ""')"
conclusion="$(printf '%s\n' "$latest" | jq -r '.conclusion // ""')"

if [ "$status" != "completed" ]; then
    echo "CI check '${CHECK_NAME}' on ${SHA} is still '${status}'; wait for it to finish before preparing a release." >&2
    exit 1
fi

if [ "$conclusion" != "success" ]; then
    echo "CI check '${CHECK_NAME}' on ${SHA} concluded '${conclusion}'; fix main before preparing a release." >&2
    exit 1
fi

echo "CI check '${CHECK_NAME}' passed on ${SHA}."
