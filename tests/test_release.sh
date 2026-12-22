#!/usr/bin/env bash
# TDD tests for .release/check-ci.sh (release-prepare green-main CI gate).
set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
CHECK_CI="$REPO_DIR/.release/check-ci.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "ASSERT FAILED: $*" >&2; exit 1; }

[ -x "$CHECK_CI" ] || fail ".release/check-ci.sh must exist and be executable"

STUB_BIN="$TMP/bin"
mkdir -p "$STUB_BIN"
cat > "$STUB_BIN/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
args=" $* "
[[ "$args" == *" --paginate "* ]] || { echo "stub: missing --paginate: $*" >&2; exit 2; }
[[ "$args" == *" repos/${EXPECT_REPO}/commits/${EXPECT_SHA}/check-runs "* ]] \
    || { echo "stub: unexpected endpoint: $*" >&2; exit 2; }
[[ "$args" == *" check_name=${EXPECT_CHECK} "* ]] \
    || { echo "stub: missing check_name=${EXPECT_CHECK}: $*" >&2; exit 2; }
if [ "${FAKE_GH_RC:-0}" -ne 0 ]; then
    exit "$FAKE_GH_RC"
fi
printf '%s\n' "${FAKE_CHECK_RUNS}"
EOF
chmod +x "$STUB_BIN/gh"

run_gate() {
    PATH="$STUB_BIN:$PATH" \
        EXPECT_REPO="viplix3/vix" EXPECT_SHA="deadbeef1234" EXPECT_CHECK="${3:-ci}" \
        FAKE_CHECK_RUNS="$1" FAKE_GH_RC="${2:-0}" \
        "$CHECK_CI" "viplix3/vix" "deadbeef1234" "${3:-ci}"
}

assert_fails_with() {
    local expected_err="$1" payload="$2" rc="${3:-0}"
    local err
    if err="$(run_gate "$payload" "$rc" 2>&1)"; then
        fail "expected failure matching '${expected_err}', but passed"
    fi
    [[ "$err" == *"$expected_err"* ]] || fail "expected stderr '${expected_err}', got: ${err}"
}

# 1. Completed + success from github-actions -> PASS
run_gate '{"check_runs":[{"id":10,"name":"ci","status":"completed","conclusion":"success","app":{"slug":"github-actions"}}]}' >/dev/null \
    || fail "should pass when latest github-actions ci run succeeded"

# 2. Still in_progress -> FAIL
assert_fails_with "is still 'in_progress'" \
    '{"check_runs":[{"id":10,"name":"ci","status":"in_progress","conclusion":null,"app":{"slug":"github-actions"}}]}'

# 3. Queued -> FAIL
assert_fails_with "is still 'queued'" \
    '{"check_runs":[{"id":10,"name":"ci","status":"queued","conclusion":null,"app":{"slug":"github-actions"}}]}'

# 4. Completed + failure -> FAIL
assert_fails_with "concluded 'failure'" \
    '{"check_runs":[{"id":10,"name":"ci","status":"completed","conclusion":"failure","app":{"slug":"github-actions"}}]}'

# 5. No check runs yet -> FAIL
assert_fails_with "has not run" '{"check_runs":[]}'

# 6. Failed first run followed by successful re-run (higher id) -> PASS
run_gate '{"check_runs":[{"id":10,"name":"ci","status":"completed","conclusion":"failure","app":{"slug":"github-actions"}},{"id":20,"name":"ci","status":"completed","conclusion":"success","app":{"slug":"github-actions"}}]}' >/dev/null \
    || fail "should pass when a newer re-run succeeded"

# 7. Successful first run followed by failed re-run (higher id) -> FAIL
assert_fails_with "concluded 'failure'" \
    '{"check_runs":[{"id":10,"name":"ci","status":"completed","conclusion":"success","app":{"slug":"github-actions"}},{"id":20,"name":"ci","status":"completed","conclusion":"failure","app":{"slug":"github-actions"}}]}'

# 8. Successful first run followed by in_progress re-run (higher id) -> FAIL
assert_fails_with "is still 'in_progress'" \
    '{"check_runs":[{"id":10,"name":"ci","status":"completed","conclusion":"success","app":{"slug":"github-actions"}},{"id":20,"name":"ci","status":"in_progress","conclusion":null,"app":{"slug":"github-actions"}}]}'

# 9. Spoofed check named 'ci' from a non-github-actions app -> FAIL
assert_fails_with "has not run" \
    '{"check_runs":[{"id":99,"name":"ci","status":"completed","conclusion":"success","app":{"slug":"other-app"}}]}'

# 10. Multi-page paginated response (two JSON objects): newer page determines verdict
run_gate $'{"check_runs":[{"id":10,"name":"ci","status":"completed","conclusion":"failure","app":{"slug":"github-actions"}}]}\n{"check_runs":[{"id":20,"name":"ci","status":"completed","conclusion":"success","app":{"slug":"github-actions"}}]}' >/dev/null \
    || fail "should pass when newer paginated run succeeded"
assert_fails_with "concluded 'failure'" \
    $'{"check_runs":[{"id":10,"name":"ci","status":"completed","conclusion":"success","app":{"slug":"github-actions"}}]}\n{"check_runs":[{"id":20,"name":"ci","status":"completed","conclusion":"failure","app":{"slug":"github-actions"}}]}'

# 11. gh API error -> FAIL closed
assert_fails_with "failed to query check runs" '{}' 1
