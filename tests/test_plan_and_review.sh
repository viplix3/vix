#!/usr/bin/env bash
# TDD tests for lib/vix-plan.sh (shared plan board) and lib/vix-review.sh
# (read-only cross-model verifier). All verifier CLIs are stubs: no LLM is called.
set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
PLAN="$REPO_DIR/lib/vix-plan.sh"
REVIEW="$REPO_DIR/lib/vix-review.sh"

# Isolate from caller environment overrides
unset VIX_PLAN_FILE VIX_AUTO_PROFILE_DIR VIX_AUTO_PROFILE AGENT_CTL_WORK_DIR AGENT_CTL_WORK_ACCOUNT \
      CLAUDECODE ANTIGRAVITY_AGENT \
      VIX_CLAUDE_WORK_BIN VIX_CLAUDE_PERSONAL_BIN VIX_AGY_BIN \
      VIX_AGY_WORK_DATA_DIR VIX_ALLOW_DEFAULT_TOOLS \
      CLAUDE_CONFIG_DIR CLAUDE_SECURESTORAGE_CONFIG_DIR ANTIGRAVITY_DATA_DIR GIT_DIR GIT_WORK_TREE

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "ASSERT FAILED: $*" >&2; exit 1; }
assert_eq() {
    [ "$1" = "$2" ] || fail "$3 (got: '$1', want: '$2')"
}
assert_has() {
    case "$1" in *"$2"*) ;; *) fail "$3 (missing '$2' in: $1)" ;; esac
}
assert_lacks() {
    case "$1" in *"$2"*) fail "$3 (unexpected '$2' in: $1)" ;; esac
}
assert_rejects() {
    local msg="$1"
    shift
    if "$@" >/dev/null 2>&1; then fail "$msg"; fi
}

[ -x "$PLAN" ] || fail "lib/vix-plan.sh must exist and be executable"
[ -x "$REVIEW" ] || fail "lib/vix-review.sh must exist and be executable"

export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

new_repo() {
    mkdir -p "$1"
    git -C "$1" init -q
    git -C "$1" symbolic-ref HEAD refs/heads/main
    echo base > "$1/a.txt"
    git -C "$1" add a.txt
    git -C "$1" commit -qm base
}

# start_group <name>: own HOME, repo, and stub log, so groups can run in parallel.
start_group() {
    TMP="$TMP/$1"
    export HOME="$TMP/home"
    export XDG_CONFIG_HOME="$HOME/.config"
    export XDG_DATA_HOME="$HOME/.local/share"
    export XDG_STATE_HOME="$HOME/.local/state"
    export STUB_LOG="$TMP/stub.log"
    R="$HOME/oss/repo"
    new_repo "$R"
    mkdir -p "$TMP/nogit"
    cd "$R"
}

# start_review_group <name>: adds a feature branch with a commit and an untracked file.
start_review_group() {
    start_group "$1"
    stamp="$R/.git/vix-reviewed-sha"
    git checkout -qb feature
    echo change > b.txt
    git add b.txt
    git commit -qm change
    echo dirty > untracked.txt
}

# Verifier stubs record argv and print FAKE_OUT.
STUB_BIN="$TMP/bin"
mkdir -p "$STUB_BIN"
cat > "$STUB_BIN/claude-personal" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
{
    echo "BIN=$(basename "$0")"
    echo "CFG=${CLAUDE_CONFIG_DIR-unset}"
    echo "AGY_DATA=${ANTIGRAVITY_DATA_DIR-unset}"
    printf 'ARG=%s\n' "$@"
} > "$STUB_LOG"
if [ -n "${FAKE_HOOK:-}" ]; then eval "$FAKE_HOOK"; fi
printf '%s\n' "$FAKE_OUT"
exit "${FAKE_RC:-0}"
EOF
chmod +x "$STUB_BIN/claude-personal"
cp "$STUB_BIN/claude-personal" "$STUB_BIN/claude-work"
cp "$STUB_BIN/claude-personal" "$STUB_BIN/agy"
export PATH="$STUB_BIN:$PATH"
# shellcheck disable=SC2016
export FAKE_OUT='{"result":"VERDICT: PASS\n\n### Findings\nNone.","session_id":"sess-1","permission_denials":[]}'

used_bin() { sed -n 's/^BIN=//p' "$STUB_LOG"; }
# ---------------------------------------------------------------- vix-plan.sh
test_plan() {
start_group plan

# 1. No plan: friendly show, silent summary, mutations refused
assert_eq "$("$PLAN" show)" "(no active vix plan)" "show without plan"
assert_eq "$("$PLAN" summary)" "" "summary without plan"
assert_rejects "add without a plan must fail" "$PLAN" add x
assert_rejects "init requires a goal" "$PLAN" init
assert_rejects "unknown subcommand must fail" "$PLAN" bogus

# 2. init + add + metadata + ids
"$PLAN" init "Ship it" >/dev/null
assert_eq "$("$PLAN" summary)" "" "summary with zero steps"
json="$("$PLAN" show --json)"
jq -e '.goal == "Ship it" and (.created_at | type) == "number" and .steps == []' <<<"$json" >/dev/null || fail "init JSON: $json"
"$PLAN" add "Write tests" >/dev/null
"$PLAN" add "Build \"it\" \$HOME" --id 3 --brief "two files" --agent claude --branch feat/x --session s1 >/dev/null
"$PLAN" add "Third" >/dev/null
assert_eq "$("$PLAN" show --json | jq -r '[.steps[].id] | join(",")')" "1,3,4" "auto ids must skip taken ids"
assert_rejects "duplicate id must be rejected" "$PLAN" add dup --id 3
assert_rejects "invalid status must be rejected" "$PLAN" add bad --status nope
assert_rejects "flag without value must be rejected" "$PLAN" add bad --brief
assert_rejects "missing title must be rejected" "$PLAN" add --brief x
assert_rejects "unknown step must be rejected" "$PLAN" start 99
assert_rejects "done must reject --agent" "$PLAN" "done" 1 --agent x
assert_eq "$("$PLAN" show --json | jq '.steps | length')" "3" "rejected commands must not change the plan"
assert_eq "$("$PLAN" summary)" "0/3: Ship it" "summary falls back to goal"

# 3. Transitions, timestamps, and optional metadata
"$PLAN" start 1 --agent agy >/dev/null
"$PLAN" show --json | jq -e '.steps[0] | .status == "running" and (.started_at | type) == "number" and .agent == "agy"' >/dev/null || fail "start"
assert_eq "$("$PLAN" summary)" "0/3: Write tests" "summary shows running title"
"$PLAN" "done" 1 --brief "12 pass" >/dev/null
"$PLAN" show --json | jq -e '.steps[0] | .status == "done" and (.finished_at | type) == "number" and .brief == "12 pass" and .agent == "agy"' >/dev/null || fail "done"
"$PLAN" fail 3 >/dev/null
"$PLAN" show --json | jq -e '.steps[1] | .status == "failed" and (.finished_at | type) == "number" and .brief == "two files"' >/dev/null || fail "fail"
"$PLAN" start 3 >/dev/null
"$PLAN" show --json | jq -e '.steps[1] | .status == "running" and .finished_at == null' >/dev/null || fail "restart must clear finished_at"
"$PLAN" skip 4 >/dev/null
"$PLAN" show --json | jq -e '.steps[2] | .status == "skipped" and (.finished_at | type) == "number"' >/dev/null || fail "skip"

# 4. File mode, no temp leftovers, stored under XDG_STATE_HOME (outside bootstrap ~/.local/share/vix), worktrees share one board
plan_files=("$XDG_STATE_HOME"/vix/plans/*.json)
assert_eq "${#plan_files[@]}" "1" "one plan file per repo under XDG_STATE_HOME"
[ ! -d "$XDG_DATA_HOME/vix/plans" ] || fail "plans must not live under XDG_DATA_HOME/vix (bootstrap wipes that dir)"
assert_eq "$(find "${plan_files[0]}" -perm 600 | wc -l | tr -d ' ')" "1" "plan file must be mode 600"
assert_eq "$(find "$XDG_STATE_HOME/vix/plans" -type f ! -name '*.json' ! -name .plan.lock | wc -l | tr -d ' ')" "0" "temp files left behind"
git worktree add -q "$TMP/wt" -b wt
mkdir -p "$TMP/wt/sub"
assert_eq "$(cd "$TMP/wt/sub" && "$PLAN" show --json)" "$("$PLAN" show --json)" "worktree must share the plan"
new_repo "$TMP/other/repo"
assert_eq "$(cd "$TMP/other/repo" && "$PLAN" show)" "(no active vix plan)" "same-named repo must not share the plan"
(cd "$TMP/nogit" && "$PLAN" init "No git" >/dev/null && "$PLAN" show --json | jq -e '.goal == "No git"' >/dev/null) || fail "plan outside git"

# 5. Exact tree rendering (finished plan freezes elapsed at the last finish)
export VIX_PLAN_FILE="$TMP/fixture/plan.json"
mkdir -p "$TMP/fixture"
cat > "$VIX_PLAN_FILE" <<'EOF'
{"goal":"g","created_at":1000,"steps":[
 {"id":"1","title":"One","status":"done","brief":"line a\nline b","agent":"claude","branch":"feat/x","finished_at":1010},
 {"id":"2","title":"Two","status":"skipped","brief":"","agent":"","branch":"feat/y","finished_at":1075}]}
EOF
want='*  1/2 steps · Complete · 1m 15s
  ⎿  ✓ One  [claude · feat/x]
       line a line b
     - Two  [feat/y]'
assert_eq "$("$PLAN" show)" "$want" "complete tree"
"$PLAN" add "Three" --status failed >/dev/null
"$PLAN" add "Four" >/dev/null
out="$("$PLAN" show)"
assert_has "$out" "*  1/4 steps · Idle · " "idle header"
assert_has "$out" "     ✗ Three" "failed icon"
assert_has "$out" "     ○ Four" "pending icon"
"$PLAN" start 4 >/dev/null
out="$("$PLAN" show)"
assert_has "$out" "*  1/4 steps · Running: Four · " "running header"
assert_has "$out" "     ● Four" "running icon"

# 6. watch
assert_has "$("$PLAN" watch --once)" "● Four" "watch --once"
assert_rejects "zero interval would busy-loop" "$PLAN" watch --once --interval 0
"$PLAN" watch --until-done --interval 0.1 > "$TMP/watch.out" &
watch_pid=$!
sleep 0.4
kill -0 "$watch_pid" 2>/dev/null || fail "watch --until-done exited while a step was running"
"$PLAN" "done" 4 >/dev/null
wait "$watch_pid" || fail "watch --until-done must exit 0"
assert_has "$(cat "$TMP/watch.out")" "✓ Four" "watch must render the final state"

# 7. Corrupt or empty plan is reported and never overwritten by a mutation
for bad in '{broken' ''; do
    printf '%s' "$bad" > "$VIX_PLAN_FILE"
    assert_rejects "add on a corrupt plan must fail" "$PLAN" add x
    assert_eq "$(cat "$VIX_PLAN_FILE")" "$bad" "corrupt plan must be preserved"
done

# 8. Concurrent adds are serialized (both with flock and with portable mkdir fallback when flock is absent)
"$PLAN" init "Race" >/dev/null
if command -v flock >/dev/null 2>&1; then
    for i in 1 2 3 4 5 6 7 8; do "$PLAN" add "p$i" >/dev/null & done
    wait
    assert_eq "$("$PLAN" show --json | jq '[.steps[].id] | unique | length')" "8" "concurrent adds lost updates"
fi

NOFLOCK_BIN="$TMP/noflock-bin"
mkdir -p "$NOFLOCK_BIN"
for tool in bash git jq date mkdir rm rmdir chmod mktemp mv cat tr cut basename dirname cksum sleep; do
    tpath="$(type -P "$tool" || true)"
    [ -n "$tpath" ] && ln -s "$tpath" "$NOFLOCK_BIN/$tool"
done
"$PLAN" init "NoFlockRace" >/dev/null
# Seed a stale dead-PID lock file to verify serialized stale reclamation
(true) &
dead_pid=$!
wait "$dead_pid"
printf '%s\n' "$dead_pid" > "$(dirname "$VIX_PLAN_FILE")/.plan.lock.pid"
for i in 1 2 3 4 5 6; do PATH="$NOFLOCK_BIN" "$PLAN" add "nf$i" >/dev/null & done
wait
assert_eq "$("$PLAN" show --json | jq '[.steps[].id] | unique | length')" "6" "no-flock noclobber lock lost concurrent updates"
[ ! -e "$(dirname "$VIX_PLAN_FILE")/.plan.lock.pid" ] || fail "no-flock noclobber lock left .plan.lock.pid behind"

# ABA stale-lock protection: if a live writer acquires the lock between reading a dead PID and kill -0,
# the waiter must re-read the PID and must NOT delete the new writer's live lock.
SWAP_BIN="$TMP/swap-bin"
mkdir -p "$SWAP_BIN"
printf 'enable -n kill\n' > "$TMP/disable-kill.sh"
(true) &
aba_dead_pid=$!
wait "$aba_dead_pid"
sleep 10 &
aba_live_pid=$!
aba_lock_file="$(dirname "$VIX_PLAN_FILE")/.plan.lock.pid"
printf '%s\n' "$aba_dead_pid" > "$aba_lock_file"
cat > "$SWAP_BIN/kill" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "-0" ] && [ "${2:-}" = "$ABA_DEAD_PID" ] && [ ! -f "$ABA_SWAPPED" ]; then
    : > "$ABA_SWAPPED"
    printf '%s\n' "$ABA_LIVE_PID" > "$ABA_LOCK_FILE"
    exit 1
fi
exec /bin/kill "$@"
EOF
chmod +x "$SWAP_BIN/kill"
ABA_DEAD_PID="$aba_dead_pid" ABA_LIVE_PID="$aba_live_pid" ABA_LOCK_FILE="$aba_lock_file" \
    ABA_SWAPPED="$TMP/aba-swapped" BASH_ENV="$TMP/disable-kill.sh" PATH="$SWAP_BIN:$NOFLOCK_BIN" \
    "$PLAN" add "after-aba" >/dev/null &
aba_waiter_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    [ -f "$TMP/aba-swapped" ] && break
    sleep 0.05
done
[ -f "$TMP/aba-swapped" ] || { kill "$aba_live_pid" "$aba_waiter_pid" 2>/dev/null || true; fail "ABA kill hook did not trigger"; }
sleep 0.15
if [ ! -f "$aba_lock_file" ] || [ "$(tr -d '[:space:]' 2>/dev/null < "$aba_lock_file" || true)" != "$aba_live_pid" ]; then
    kill "$aba_live_pid" "$aba_waiter_pid" 2>/dev/null || true
    fail "ABA stale-lock check deleted live writer's lock"
fi
kill "$aba_live_pid" 2>/dev/null || true
wait "$aba_live_pid" 2>/dev/null || true
wait "$aba_waiter_pid" || fail "waiter failed after live holder exited"
assert_eq "$("$PLAN" show --json | jq '[.steps[] | select(.title == "after-aba")] | length')" "1" "ABA waiter did not add step after live holder finished"

# 9. clear
"$PLAN" clear >/dev/null
[ ! -e "$VIX_PLAN_FILE" ] || fail "clear must delete the plan"
"$PLAN" clear >/dev/null || fail "clear must be idempotent"
}

# -------------------------------------------------------------- vix-review.sh
test_verdicts() {
start_review_group verdicts

# 10. PASS: read-only flags, prompt contents, report, stamp
out="$(CLAUDE_CONFIG_DIR=/should/clear "$REVIEW" --by claude --base main --note "look at b" 2>/dev/null)" || fail "PASS must exit 0"
assert_eq "$(used_bin)" "claude-personal" "personal repo verifier"
log="$(cat "$STUB_LOG")"
assert_has "$log" "CFG=unset" "inherited CLAUDE_CONFIG_DIR must be cleared"
assert_has "$log" $'ARG=--permission-mode\nARG=plan\nARG=--output-format\nARG=json' "claude read-only flags"
for s in "$(pwd -P)" "b.txt" "untracked.txt" "look at b" "VERDICT: PASS" "VERDICT: CHANGES_REQUIRED"; do
    assert_has "$log" "$s" "prompt contents"
done
assert_lacks "$log" "$(printf '\342\200\224')" "prompt must not contain em-dashes"
for s in claude "PASS" "sess-1" "None."; do assert_has "$out" "$s" "report"; done
grep -qxF "sha=$(git rev-parse HEAD)" "$stamp" || fail "stamp sha"
grep -qxF "verifier=claude" "$stamp" || fail "stamp verifier"
grep -qxF "session=sess-1" "$stamp" || fail "stamp session"
grep -qxF "dirty=1" "$stamp" || fail "stamp must mark dirty=1 when untracked/uncommitted files exist"
grep -qE '^timestamp=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$' "$stamp" || fail "stamp timestamp"

# 11. The stamp names the commit that was reviewed, even if HEAD moves mid-review,
# and keeps dirty=1 if uncommitted changes were committed mid-review (so old_head lacks them)
old_head="$(git rev-parse HEAD)"
FAKE_HOOK='git add -A && git commit -q -m "commit dirty mid-review"' "$REVIEW" --by claude --base main >/dev/null 2>&1
grep -qxF "sha=$old_head" "$stamp" || fail "stamp must record the reviewed sha"
grep -qxF "dirty=1" "$stamp" || fail "stamp must preserve dirty=1 when dirty edits were committed mid-review"

# Clean tree after commit records dirty=0
"$REVIEW" --by claude --base main >/dev/null 2>&1
grep -qxF "sha=$(git rev-parse HEAD)" "$stamp" || fail "clean review stamp sha"
grep -qxF "dirty=0" "$stamp" || fail "clean review stamp must record dirty=0"

# 12. agy flags and response/conversation_id fields
out="$(FAKE_OUT='{"response":"VERDICT: PASS","conversation_id":"conv-9"}' "$REVIEW" --by agy --base main 2>/dev/null)" || fail "agy PASS"
assert_eq "$(used_bin)" "agy" "agy verifier"
assert_has "$(cat "$STUB_LOG")" $'ARG=--mode\nARG=plan\nARG=--output-format\nARG=json' "agy read-only flags"
assert_has "$out" "conv-9" "conversation id"

# 13. Verbose claude settings emit an event array: use its result event
FAKE_OUT='[{"type":"system"},{"type":"result","result":"VERDICT: PASS","session_id":"s"}]' \
    "$REVIEW" --by claude >/dev/null 2>&1 || fail "event array output"

# 14. Fail closed, never stamping
expect_fail() {
    rm -f "$stamp"
    assert_rejects "$1" env FAKE_OUT="$2" FAKE_RC="${3:-0}" "$REVIEW" --by claude --base main
    [ ! -e "$stamp" ] || fail "$1: stamp must not be written"
}
expect_fail "CHANGES_REQUIRED" '{"result":"VERDICT: CHANGES_REQUIRED"}'
expect_fail "contradictory verdicts" '{"result":"VERDICT: PASS\n**VERDICT: CHANGES_REQUIRED**"}'
expect_fail "missing verdict" '{"result":"looks fine"}'
expect_fail "template echo" '{"result":"VERDICT: PASS | CHANGES_REQUIRED"}'
expect_fail "non-first-line PASS" '{"result":"Preamble\nVERDICT: PASS"}'
expect_fail "inline mention" '{"result":"I would say VERDICT: PASS"}'
expect_fail "invalid JSON" 'VERDICT: PASS'
expect_fail "empty output" ''
expect_fail "no result field" '{"session_id":"x"}'
expect_fail "is_error" '{"result":"VERDICT: PASS","is_error":true}'
expect_fail "non-zero exit" '{"result":"VERDICT: PASS"}' 3

# 14b. A rejection revokes an earlier PASS stamp
"$REVIEW" --by claude >/dev/null 2>&1
[ -e "$stamp" ] || fail "expected stamp"
assert_rejects "rejection" env FAKE_OUT='{"result":"VERDICT: CHANGES_REQUIRED"}' "$REVIEW" --by claude
[ ! -e "$stamp" ] || fail "rejection must revoke the PASS stamp"

# 15. Dry run: no LLM, no stamp
rm -f "$STUB_LOG"
out="$("$REVIEW" --by claude --dry-run)"
assert_has "$out" "claude-personal" "dry-run binary"
assert_has "$out" "--permission-mode plan" "dry-run flags"
assert_has "$out" "Work repo: no" "dry-run work status"
[ ! -e "$STUB_LOG" ] && [ ! -e "$stamp" ] || fail "dry-run must have no side effects"

}

test_routing_and_steps() {
start_review_group routing

# 16. Auto-selection of the opposite verifier
assert_has "$("$REVIEW" --dry-run)" "Verifier: claude" "default verifier"
assert_has "$(CLAUDECODE=1 "$REVIEW" --dry-run)" "Verifier: agy" "from Claude"
assert_has "$(ANTIGRAVITY_AGENT=1 CLAUDECODE=1 "$REVIEW" --dry-run)" "Verifier: claude" "from Antigravity"

# 17. Work routing guardrail
dry_in() { (cd "$1" && shift && "$REVIEW" --by claude --dry-run "$@"); }
W="$HOME/dev/work/proj"
new_repo "$W"
mkdir -p "$HOME/dev/workshop"
ln -s "$W" "$HOME/link"
git -C "$W" worktree add -q "$HOME/outside-wt" -b outside
for d in "$W" "$HOME/link" "$HOME/outside-wt"; do
    out="$(dry_in "$d")"
    assert_has "$out" "claude-work" "work routing in $d"
    assert_lacks "$out" "claude-personal" "work routing in $d"
done
assert_has "$(dry_in "$HOME/dev/workshop")" "claude-personal" "sibling dir is not work"
assert_has "$(dry_in "$R" --work)" "claude-work" "--work forces work"
(cd "$W" && "$REVIEW" --by claude >/dev/null 2>&1) || fail "work review"
assert_eq "$(used_bin)" "claude-work" "real work run must use claude-work"
if (cd "$W" && VIX_CLAUDE_WORK_BIN=claude-personal "$REVIEW" --by claude --dry-run >/dev/null 2>&1); then
    fail "claude-personal must be refused as the work binary"
fi
# Custom dir from config.env applies when the script is run directly
mkdir -p "$XDG_CONFIG_HOME/vix"
echo "VIX_AUTO_PROFILE_DIR=\"$HOME/oss\"" > "$XDG_CONFIG_HOME/vix/config.env"
assert_has "$(dry_in "$R")" "claude-work" "config.env auto profile dir"
rm "$XDG_CONFIG_HOME/vix/config.env"

# 17b. Work routing guardrail for agy verifier (P0-1)
# Inside work dir (direct, symlink, external worktree) or --work without slot/env -> fail closed
for d in "$W" "$HOME/link" "$HOME/outside-wt"; do
    assert_rejects "agy review in $d without work data dir must fail closed" bash -c 'cd "$1" && "$2" --by agy --dry-run' _ "$d" "$REVIEW"
    assert_rejects "CLAUDECODE=1 auto-agy review in $d without work data dir must fail closed" bash -c 'cd "$1" && CLAUDECODE=1 "$2" --dry-run' _ "$d" "$REVIEW"
done
assert_rejects "--work --by agy without work data dir must fail closed" "$REVIEW" --by agy --work --dry-run

# Outside work dir: agy scrubs inherited ANTIGRAVITY_DATA_DIR and uses default
FAKE_OUT='{"response":"VERDICT: PASS","conversation_id":"conv-oss"}' ANTIGRAVITY_DATA_DIR=/leak/dir "$REVIEW" --by agy --base main >/dev/null 2>&1 || fail "oss agy review"
assert_has "$(cat "$STUB_LOG")" "AGY_DATA=unset" "oss agy review must scrub inherited ANTIGRAVITY_DATA_DIR"

# --allow-default and VIX_ALLOW_DEFAULT_TOOLS=agy permit default in work dir (while still scrubbing inherited ANTIGRAVITY_DATA_DIR)
out="$(cd "$W" && "$REVIEW" --by agy --allow-default --dry-run)"
assert_has "$out" "Data dir: default" "dry-run --allow-default shows default data dir"
(cd "$W" && FAKE_OUT='{"response":"VERDICT: PASS","conversation_id":"conv-def"}' ANTIGRAVITY_DATA_DIR=/leak/dir "$REVIEW" --by agy --allow-default >/dev/null 2>&1) || fail "work agy --allow-default"
assert_has "$(cat "$STUB_LOG")" "AGY_DATA=unset" "work agy --allow-default must scrub inherited ANTIGRAVITY_DATA_DIR"
(cd "$W" && VIX_ALLOW_DEFAULT_TOOLS=agy "$REVIEW" --by agy --dry-run >/dev/null) || fail "VIX_ALLOW_DEFAULT_TOOLS=agy must allow dry-run"
assert_rejects "invalid VIX_ALLOW_DEFAULT_TOOLS must fail closed" bash -c 'cd "$1" && VIX_ALLOW_DEFAULT_TOOLS=bogus "$2" --by agy --dry-run' _ "$W" "$REVIEW"

# [profiles.work.antigravity].data_dir in config.toml exports ANTIGRAVITY_DATA_DIR (tilde-expanded)
mkdir -p "$XDG_CONFIG_HOME/agent-deck"
cat > "$XDG_CONFIG_HOME/agent-deck/config.toml" <<'TOML'
[profiles.work.antigravity]
data_dir = "~/.gemini-work"
TOML
for d in "$W" "$HOME/link" "$HOME/outside-wt"; do
    out="$(cd "$d" && "$REVIEW" --by agy --dry-run)"
    assert_has "$out" "Data dir: $HOME/.gemini-work" "dry-run resolves config.toml work agy data_dir in $d"
done
(cd "$W" && FAKE_OUT='{"response":"VERDICT: PASS","conversation_id":"conv-work"}' ANTIGRAVITY_DATA_DIR=/leak/dir "$REVIEW" --by agy >/dev/null 2>&1) || fail "work agy with config.toml"
assert_has "$(cat "$STUB_LOG")" "AGY_DATA=$HOME/.gemini-work" "real work agy review must export ANTIGRAVITY_DATA_DIR from config.toml"

# VIX_AGY_WORK_DATA_DIR takes precedence over config.toml
# shellcheck disable=SC2088
(cd "$W" && FAKE_OUT='{"response":"VERDICT: PASS","conversation_id":"conv-env"}' VIX_AGY_WORK_DATA_DIR="~/gemini-override" "$REVIEW" --by agy >/dev/null 2>&1) || fail "work agy with VIX_AGY_WORK_DATA_DIR"
assert_has "$(cat "$STUB_LOG")" "AGY_DATA=$HOME/gemini-override" "VIX_AGY_WORK_DATA_DIR must override config.toml and expand tilde"

# Malformed config.toml fails closed even with --allow-default
printf '[broken\n' > "$XDG_CONFIG_HOME/agent-deck/config.toml"
assert_rejects "malformed config.toml must fail closed for work agy" bash -c 'cd "$1" && "$2" --by agy --allow-default --dry-run' _ "$W" "$REVIEW"
rm -f "$XDG_CONFIG_HOME/agent-deck/config.toml"

# 18. --step drives the plan board
"$PLAN" init "Review" >/dev/null
"$PLAN" add "Verify" >/dev/null
step_status() { "$PLAN" show --json | jq -r '.steps[0].status'; }
FAKE_HOOK="'$PLAN' show --json > '$TMP/during.json'" "$REVIEW" --by claude --step 1 >/dev/null 2>&1
assert_eq "$(jq -r '.steps[0].status' "$TMP/during.json")" "running" "step during review"
assert_eq "$(step_status)" "done" "step after PASS"
assert_rejects "non-PASS" env FAKE_OUT=junk "$REVIEW" --by claude --step 1
assert_eq "$(step_status)" "failed" "step after non-PASS"
"$REVIEW" --by claude --step 1 --dry-run >/dev/null
assert_eq "$(step_status)" "failed" "dry-run must not touch the plan"
rm -f "$STUB_LOG"
assert_rejects "unknown step" "$REVIEW" --by claude --step 99
[ ! -e "$STUB_LOG" ] || fail "unknown step must stop before calling the LLM"

# 19. Argument errors, help, and non-git directories
assert_rejects "bad --by" "$REVIEW" --by gpt
assert_rejects "bad --base" "$REVIEW" --by claude --base no-such-ref
assert_rejects "unknown option" "$REVIEW" --bogus
assert_rejects "missing binary" env VIX_AGY_BIN=/nonexistent/agy "$REVIEW" --by agy
assert_has "$("$REVIEW" --help)" "Usage:" "help"
(cd "$TMP/nogit" && "$REVIEW" --by claude >/dev/null 2>&1) || fail "review outside git"
}

pids=()
for group in test_plan test_verdicts test_routing_and_steps; do
    ( trap - EXIT; "$group" ) &
    pids+=("$!")
done
rc=0
for pid in "${pids[@]}"; do wait "$pid" || rc=1; done
[ "$rc" -eq 0 ] || exit 1
echo "test_plan_and_review.sh: all assertions passed"
