#!/usr/bin/env bash
# Deterministic verification harness for vix.
# Runs every rule in checks/rules/*.sh, shell syntax/ShellCheck, JSON validation,
# and the TDD suite in tests/run.sh. Invoked by `vix verify` and CI.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FAST=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --fast) FAST=1 ;;
        -h|--help)
            echo "Usage: ./checks/run.sh [--fast]"
            exit 0
            ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
    shift
done

passed=0
failed=0

run_check() {
    local label="$1"
    shift
    if "$@"; then
        echo "PASS $label"
        passed=$((passed + 1))
    else
        echo "FAIL $label" >&2
        failed=$((failed + 1))
    fi
}

shopt -s nullglob
rules=("$REPO_DIR"/checks/rules/*.sh)
shopt -u nullglob

if [ "${#rules[@]}" -eq 0 ]; then
    echo "FAIL: no rules found in checks/rules/" >&2
    exit 1
fi

for rule in "${rules[@]}"; do
    name="$(basename "$rule")"
    if [ ! -x "$rule" ]; then
        echo "FAIL rule:${name} (not executable)" >&2
        failed=$((failed + 1))
        continue
    fi
    run_check "rule:${name}" "$rule" "$REPO_DIR"
done

check_bash_syntax() {
    local rc=0
    local scripts=()
    while IFS= read -r -d '' f; do
        local first_line=""
        IFS= read -r first_line < "$f" || true
        if [[ "$first_line" =~ ^#!.*(ba)?sh ]]; then
            scripts+=("$f")
        fi
    done < <(find "$REPO_DIR" \( -path "$REPO_DIR/.git" -o -path "$REPO_DIR/.worktrees" \) -prune -o -type f \( -name '*.sh' -o -path "$REPO_DIR/bin/*" -o -path "$REPO_DIR/hooks/*" \) -print0)
    [ "${#scripts[@]}" -gt 0 ] || return 0
    for f in "${scripts[@]}"; do
        bash -n "$f" || rc=1
    done
    if command -v shellcheck >/dev/null 2>&1; then
        shellcheck -S warning "${scripts[@]}" || rc=1
    elif [ "${CI:-}" = "true" ]; then
        echo "shellcheck is required in CI but not found on PATH" >&2
        rc=1
    else
        echo "SKIP syntax:shellcheck (shellcheck not installed locally)" >&2
    fi
    return "$rc"
}
run_check "syntax:bash" check_bash_syntax

check_json_files() {
    local rc=0
    local jsons=()
    while IFS= read -r -d '' f; do
        jsons+=("$f")
    done < <(find "$REPO_DIR" \( -path "$REPO_DIR/.git" -o -path "$REPO_DIR/.worktrees" \) -prune -o -type f -name '*.json' -print0)
    [ "${#jsons[@]}" -gt 0 ] || return 0
    if ! command -v jq >/dev/null 2>&1; then
        echo "jq is required to validate JSON files" >&2
        return 1
    fi
    for f in "${jsons[@]}"; do
        jq empty "$f" || rc=1
    done
    return "$rc"
}
run_check "syntax:json" check_json_files

if [ "$FAST" -eq 0 ]; then
    if [ -x "$REPO_DIR/tests/run.sh" ]; then
        run_check "tests:suite" "$REPO_DIR/tests/run.sh"
    else
        echo "FAIL tests:suite (missing or non-executable tests/run.sh)" >&2
        failed=$((failed + 1))
    fi
fi

echo "Checks: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
