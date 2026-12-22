#!/usr/bin/env bash
# Zero-dependency TDD test runner for vix.
# Runs every tests/test_*.sh script in an isolated subshell and summarizes results.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export REPO_DIR

passed=0
failed=0

shopt -s nullglob
test_files=("$REPO_DIR"/tests/test_*.sh)
shopt -u nullglob

if [ "${#test_files[@]}" -eq 0 ]; then
    echo "FAIL: no tests/test_*.sh files found" >&2
    exit 1
fi

for tf in "${test_files[@]}"; do
    name="$(basename "$tf")"
    if output="$(bash "$tf" 2>&1)"; then
        echo "PASS $name"
        passed=$((passed + 1))
    else
        echo "FAIL $name"
        printf '%s\n' "$output" | sed 's/^/  | /'
        failed=$((failed + 1))
    fi
done

echo "Tests: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
