#!/usr/bin/env bash
# TDD tests for .release/check-ci.sh and .release/check-base.sh.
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

# 12. .release/check-base.sh handles GitHub squash-merges where Co-authored-by sits in a second paragraph
CHECK_BASE="$REPO_DIR/.release/check-base.sh"
[ -x "$CHECK_BASE" ] || fail ".release/check-base.sh must exist and be executable"

REL_REPO="$TMP/rel-repo"
mkdir -p "$REL_REPO"
git -C "$REL_REPO" init -q -b main
git -C "$REL_REPO" config user.name tester
git -C "$REL_REPO" config user.email tester@example.invalid
printf '0.1.0\n' > "$REL_REPO/VERSION"
printf '## [0.1.0] - 2026-12-22\n\n- init\n' > "$REL_REPO/CHANGELOG.md"
git -C "$REL_REPO" add VERSION CHANGELOG.md
git -C "$REL_REPO" commit -qm "chore: init"
BASE_SHA="$(git -C "$REL_REPO" rev-parse HEAD)"

# 12a. GitHub squash-merge with blank line before Co-authored-by trailer -> PASS
printf '0.2.0\n' > "$REL_REPO/VERSION"
printf '## [0.2.0] - 2026-12-23\n\n- feat\n' > "$REL_REPO/CHANGELOG.md"
git -C "$REL_REPO" add VERSION CHANGELOG.md
git -C "$REL_REPO" commit -q -m "chore(release): v0.2.0 (#15)" \
    -m "Prepared-from: ${BASE_SHA}" \
    -m "Co-authored-by: github-actions[bot] <41898282+github-actions[bot]@users.noreply.github.com>"
(cd "$REL_REPO" && "$CHECK_BASE") || fail "check-base.sh failed on squash-merge with blank-line Co-authored-by"

# 12b. Stale Prepared-from SHA (main moved) -> FAIL
git -C "$REL_REPO" reset -q --hard "$BASE_SHA"
printf '0.2.0\n' > "$REL_REPO/VERSION"
git -C "$REL_REPO" add VERSION
git -C "$REL_REPO" commit -q -m "chore(release): v0.2.0" \
    -m "Prepared-from: 0000000000000000000000000000000000000000" \
    -m "Co-authored-by: github-actions[bot] <41898282+github-actions[bot]@users.noreply.github.com>"
if err="$(cd "$REL_REPO" && "$CHECK_BASE" 2>&1)"; then
    fail "check-base.sh must fail when Prepared-from does not match HEAD^1"
fi
[[ "$err" == *"main has moved from 0000000000000000000000000000000000000000 to ${BASE_SHA}"* ]] \
    || fail "unexpected stderr on stale Prepared-from: ${err}"

# 12c. Extra file beyond VERSION and CHANGELOG.md -> FAIL
git -C "$REL_REPO" reset -q --hard "$BASE_SHA"
printf '0.2.0\n' > "$REL_REPO/VERSION"
printf 'sneaky\n' > "$REL_REPO/extra.txt"
git -C "$REL_REPO" add VERSION extra.txt
git -C "$REL_REPO" commit -q -m "chore(release): v0.2.0" \
    -m "Prepared-from: ${BASE_SHA}"
if err="$(cd "$REL_REPO" && "$CHECK_BASE" 2>&1)"; then
    fail "check-base.sh must fail when release PR modifies files outside VERSION and CHANGELOG.md"
fi
[[ "$err" == *"may only change VERSION and CHANGELOG.md"* ]] \
    || fail "unexpected stderr on extra file: ${err}"

# 12d. Missing Prepared-from trailer -> FAIL
git -C "$REL_REPO" reset -q --hard "$BASE_SHA"
printf '0.2.0\n' > "$REL_REPO/VERSION"
git -C "$REL_REPO" add VERSION
git -C "$REL_REPO" commit -q -m "chore(release): v0.2.0"
if err="$(cd "$REL_REPO" && "$CHECK_BASE" 2>&1)"; then
    fail "check-base.sh must fail when Prepared-from trailer is missing"
fi
[[ "$err" == *"no Prepared-from trailer"* ]] \
    || fail "unexpected stderr on missing Prepared-from: ${err}"

# 12e. Standard --no-ff merge commit (single trailer paragraph on release branch) -> PASS
git -C "$REL_REPO" reset -q --hard "$BASE_SHA"
git -C "$REL_REPO" checkout -q -b chore/release-v0.2.0
printf '0.2.0\n' > "$REL_REPO/VERSION"
printf '## [0.2.0] - 2026-12-23\n\n- feat\n' > "$REL_REPO/CHANGELOG.md"
git -C "$REL_REPO" add VERSION CHANGELOG.md
git -C "$REL_REPO" commit -q -m "chore(release): v0.2.0" -m "Prepared-from: ${BASE_SHA}"
git -C "$REL_REPO" checkout -q main
git -C "$REL_REPO" merge -q --no-ff chore/release-v0.2.0 -m "Merge pull request #15 from viplix3/chore/release-v0.2.0"
(cd "$REL_REPO" && "$CHECK_BASE") || fail "check-base.sh failed on --no-ff merge commit"

# Release PRs opened with the default GITHUB_TOKEN start no pull_request runs (GitHub blocks
# token-triggered events except workflow_dispatch), so release-prepare must dispatch CI itself.
CI_YML="$REPO_DIR/.github/workflows/ci.yml"
PREP_YML="$REPO_DIR/.github/workflows/release-prepare.yml"
grep -qx '  workflow_dispatch:' "$CI_YML" || fail "ci.yml must allow workflow_dispatch so release-prepare can start it"
grep -qx '  actions: write' "$PREP_YML" || fail "release-prepare needs actions: write to dispatch CI"
grep -qF 'gh workflow run ci.yml --ref "$BRANCH"' "$PREP_YML" || fail "release-prepare must dispatch CI on the release branch"
grep -qF "startsWith(github.head_ref || github.ref_name, 'chore/release-v')" "$CI_YML" \
    || fail "the release-base check must also run on dispatched CI"
