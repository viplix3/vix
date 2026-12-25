#!/usr/bin/env bash
# TDD tests for lib/vix-dispatch.sh (worktree worker launcher) and lib/vix-fleet.sh
# (multi-PC runs through the hub).
set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

# Isolate from caller environment overrides
unset VIX_AUTO_PROFILE_DIR VIX_AUTO_PROFILE VIX_BIN \
      AGENT_CTL_WORK_DIR AGENT_CTL_WORK_ACCOUNT \
      VIX_ALLOW_DEFAULT_TOOLS \
      VIX_HUB_SSH VIX_HUB_USER AGENT_CTL_HUB_SSH HUB_SSH \
      AGENTDECK_INSTANCE_ID \
      GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

TMP="$(cd -P "$(mktemp -d)" && pwd)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "ASSERT FAILED: $*" >&2; exit 1; }
has() { grep -qF -- "$2" <<<"$1" || fail "$3 (missing '$2' in: $1)"; }
lacks() { if grep -qF -- "$2" <<<"$1"; then fail "$3 (unexpected '$2' in: $1)"; fi; }
# rejects <description> <expected error text> <command...>
rejects() {
    local desc="$1" want="$2" got
    shift 2
    if got="$("$@" 2>&1)"; then fail "$desc must fail (got: $got)"; fi
    has "$got" "$want" "$desc error text"
}

for s in vix-dispatch.sh vix-fleet.sh; do
    [ -x "$REPO_DIR/lib/$s" ] || fail "lib/$s must exist and be executable"
done

# Run copies so a stub vix-plan.sh can sit beside them.
mkdir -p "$TMP/lib" "$TMP/bin"
cp "$REPO_DIR/lib/vix-common.sh" "$REPO_DIR/lib/vix-dispatch.sh" "$REPO_DIR/lib/vix-fleet.sh" "$TMP/lib/"
DISPATCH="$TMP/lib/vix-dispatch.sh"
FLEET="$TMP/lib/vix-fleet.sh"

export TMP
export LOG="$TMP/calls.log"
export HOME="$TMP/home"
export XDG_CONFIG_HOME="$HOME/.config"
export PATH="$TMP/bin:$PATH"
export USER="tester"
mkdir -p "$HOME/dev/work/proj" "$HOME/dev/workshop" "$HOME/oss" "$XDG_CONFIG_HOME/vix"

cat > "$TMP/bin/fake-vix" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'VIX' >> "$LOG"
printf ' <%s>' "$@" >> "$LOG"
printf '\n' >> "$LOG"
if [ -n "${FAKE_LAUNCH_JSON:-}" ]; then
    printf '%s\n' "$FAKE_LAUNCH_JSON"
fi
exit "${FAKE_VIX_RC:-0}"
EOF
# Statuses are consumed one per poll from $TMP/statuses; an empty file is a lookup failure.
cat > "$TMP/bin/agent-deck" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
    "accounts --harness codex --json")
        [ -z "${FAKE_ACCOUNTS_RC:-}" ] || { echo "Error: load config: parse error" >&2; exit "$FAKE_ACCOUNTS_RC"; }
        printf '%s\n' "${FAKE_CODEX_ACCOUNTS:-[]}" ;;
    "session show --json") [ -n "${FAKE_SELF:-}" ] || exit 2; printf '{"id":"%s"}\n' "$FAKE_SELF" ;;
    "session show "*)
        printf 'AD_SHOW %s\n' "$3" >> "$LOG"
        if [ -n "${REQUIRE_SESSION_ID:-}" ] && [ "$3" != "$REQUIRE_SESSION_ID" ]; then
            echo '{"error":"ambiguous title"}' >&2
            exit 2
        fi
        st="$(head -n 1 "$TMP/statuses")"
        sed 1d "$TMP/statuses" > "$TMP/statuses.next"
        mv "$TMP/statuses.next" "$TMP/statuses"
        [ -n "$st" ] || { echo '{"error":"not found"}'; exit 2; }
        printf '{"status":"%s"}\n' "$st" ;;
    "session output "*)
        printf 'AD_OUT %s\n' "$3" >> "$LOG"
        if [ -n "${REQUIRE_SESSION_ID:-}" ] && [ "$3" != "$REQUIRE_SESSION_ID" ]; then
            echo '{"error":"ambiguous title"}' >&2
            exit 2
        fi
        default_out=$'worker says hi\n===AGENTDECK_DONE=== status=ok summary=done'
        jq -n --arg c "${FAKE_OUTPUT:-$default_out}" '{content:$c}'
        exit "${FAKE_OUTPUT_RC:-0}" ;;
    *) echo "unexpected agent-deck call: $*" >&2; exit 9 ;;
esac
EOF
chmod +x "$TMP/bin/fake-vix" "$TMP/bin/agent-deck"
export VIX_BIN="$TMP/bin/fake-vix"

add_plan_stub() {
    cat > "$TMP/lib/vix-plan.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'PLAN' >> "$LOG"
printf ' <%s>' "$@" >> "$LOG"
printf '\n' >> "$LOG"
[ "$1" != "${FAKE_PLAN_FAIL:-}" ]
EOF
    chmod +x "$TMP/lib/vix-plan.sh"
}

# ---------------------------------------------------------------- vix-dispatch
CONTRACT='You are a dispatched worker; do not run /vix-workflow or /vixify or spawn sub-workers. Follow strict TDD (Red -> Green -> Refactor) and return an Empirical Proof Block.'
cd "$HOME/oss"

# 1. Usage and argument validation
has "$("$DISPATCH" --help)" "Usage:" "dispatch --help"
: > "$LOG"
rejects "no args" "tool" "$DISPATCH"
rejects "unknown tool" "gemini" "$DISPATCH" gemini -w b -t t -m hi
rejects "missing branch" "-w" "$DISPATCH" claude -t t -m hi
rejects "missing title" "-t" "$DISPATCH" claude -w b -m hi
rejects "missing message" "-m" "$DISPATCH" claude -w b -t t
rejects "blank message" "message" "$DISPATCH" claude -w b -t t -m "  "
rejects "empty branch" "-w" "$DISPATCH" claude -w "" -t t -m hi
rejects "empty title" "-t" "$DISPATCH" claude -w b -t "" -m hi
rejects "invalid branch" "branch" "$DISPATCH" claude -w "bad..name" -t t -m hi
rejects "flag as branch" "branch" "$DISPATCH" claude -w --wait -t t -m hi
rejects "flag as title" "title" "$DISPATCH" claude -w b -t --wait -m hi
rejects "multi-line title" "title" "$DISPATCH" claude -w b -t "a
b" -m hi
rejects "both message forms" "--message-file" "$DISPATCH" claude -w b -t t -m hi --message-file "$LOG"
rejects "missing message file" "nope.md" "$DISPATCH" claude -w b -t t --message-file "$TMP/nope.md"
rejects "bad poll" "--poll" "$DISPATCH" claude -w b -t t -m hi --poll soon
rejects "unknown option" "--bogus" "$DISPATCH" claude -w b -t t -m hi --bogus
[ ! -s "$LOG" ] || fail "rejected arguments must never launch: $(cat "$LOG")"

# 2. Launch arguments: contract header first, worktree and trust flags, no empty --parent
: > "$LOG"
"$DISPATCH" codex -w feat/x -t my-title -m "do the thing" -g grp -p alt >/dev/null
got="$(cat "$LOG")"
has "$got" "VIX <codex> <--bg>" "launch prefix"
has "$got" "<--trust-folder> <--assert-done> <-w> <feat/x> <-b> <-t> <my-title> <-m> <$CONTRACT" "launch flags and contract"
has "$got" "do the thing>" "message body"
has "$got" "<-p> <alt>" "profile"
has "$got" "<-g> <grp>" "group"
lacks "$got" "parent" "no parent when unresolved"

# 3. --message-file content is forwarded unchanged (quotes, dollars, newlines)
printf 'line "one" $HOME\nline `two`\n' > "$TMP/msg.md"
: > "$LOG"
"$DISPATCH" agy -w b -t t --message-file "$TMP/msg.md" >/dev/null
# shellcheck disable=SC2016
has "$(cat "$LOG")" 'line "one" $HOME' "message-file content"
# shellcheck disable=SC2016
has "$(cat "$LOG")" 'line `two`' "message-file second line"

# 4. Parent resolution: env, then the current session; --no-parent also disables agent-deck auto-linking
: > "$LOG"
AGENTDECK_INSTANCE_ID=env-id FAKE_SELF=self-id "$DISPATCH" claude -w b -t t -m hi >/dev/null
has "$(cat "$LOG")" "<--parent> <env-id>" "parent from env"
: > "$LOG"
FAKE_SELF=self-id "$DISPATCH" claude -w b -t t -m hi >/dev/null
has "$(cat "$LOG")" "<--parent> <self-id>" "parent from session show"
: > "$LOG"
AGENTDECK_INSTANCE_ID=env-id "$DISPATCH" claude -w b -t t -m hi --no-parent >/dev/null
has "$(cat "$LOG")" "<--no-parent>" "--no-parent forwarded"
lacks "$(cat "$LOG")" "env-id" "--no-parent drops the id"

# 5. Profile guardrail inside the auto-profile directory
cd "$HOME/dev/work/proj"
: > "$LOG"
rejects "personal in work dir" "--allow-personal" "$DISPATCH" claude -w b -t t -m hi -p personal
[ ! -s "$LOG" ] || fail "guardrail must block the launch"
"$DISPATCH" claude -w b -t t -m hi >/dev/null
has "$(cat "$LOG")" "<-p> <work>" "default profile in work dir"
: > "$LOG"
"$DISPATCH" claude -w b -t t -m hi -p personal --allow-personal >/dev/null
has "$(cat "$LOG")" "<-p> <personal>" "--allow-personal override"

ln -s "$HOME/dev/work/proj" "$HOME/oss/link"
cd "$HOME/oss/link"
rejects "personal through symlink" "--allow-personal" "$DISPATCH" claude -w b -t t -m hi -p personal
# Outside linked worktree of a repo inside AUTO_DIR must STILL enforce work guardrail
git -C "$HOME/dev/work/proj" init -q
git -C "$HOME/dev/work/proj" config user.name t
git -C "$HOME/dev/work/proj" config user.email t@example.com
touch "$HOME/dev/work/proj/f"
git -C "$HOME/dev/work/proj" add f
git -C "$HOME/dev/work/proj" commit -qm init
git -C "$HOME/dev/work/proj" worktree add -q "$HOME/oss/work-wt" -b wt-work
cd "$HOME/oss/work-wt"
rejects "personal from outside worktree of work repo" "--allow-personal" "$DISPATCH" claude -w b -t t -m hi -p personal
: > "$LOG"
"$DISPATCH" claude -w b -t t -m hi >/dev/null
has "$(cat "$LOG")" "<-p> <work>" "outside worktree of work repo defaults to work profile"
has "$(cat "$LOG")" "<--assert-done>" "dispatch passes --assert-done"
cd "$HOME/dev/workshop"
: > "$LOG"
"$DISPATCH" claude -w b -t t -m hi -p personal >/dev/null
has "$(cat "$LOG")" "<-p> <personal>" "sibling dir is not the work dir"
: > "$LOG"
"$DISPATCH" claude -w b -t t -m hi >/dev/null
lacks "$(cat "$LOG")" "<-p>" "no default profile outside the work dir"

mkdir -p "$HOME/corp/repo"
printf 'VIX_AUTO_PROFILE_DIR="%s"\nVIX_AUTO_PROFILE=corp\n' "$HOME/corp" > "$XDG_CONFIG_HOME/vix/config.env"
cd "$HOME/corp/repo"
: > "$LOG"
"$DISPATCH" claude -w b -t t -m hi >/dev/null
has "$(cat "$LOG")" "<-p> <corp>" "config.env directory and profile"
rm "$XDG_CONFIG_HOME/vix/config.env"

# 5b. All-tool work-profile guardrails in vix-dispatch (agy, antigravity, codex)
add_plan_stub
cd "$HOME/dev/work/proj"
for t in agy antigravity codex; do
    : > "$LOG"
    rejects "$t -p personal in work dir" "--allow-personal" "$DISPATCH" "$t" -w b -t t -m hi -p personal --step S1
    [ ! -s "$LOG" ] || fail "$t -p personal block must not call vix or start plan step: $(cat "$LOG")"
    rejects "unconfigured $t in work dir" "--allow-default" "$DISPATCH" "$t" -w b -t t -m hi --step S1
    [ ! -s "$LOG" ] || fail "unconfigured $t block must not call vix or start plan step: $(cat "$LOG")"
done
# --allow-default and VIX_ALLOW_DEFAULT_TOOLS permit default login and forward --allow-default to vix
: > "$LOG"
"$DISPATCH" agy -w b -t t -m hi --allow-default >/dev/null
has "$(cat "$LOG")" "VIX <agy> <--bg> <--allow-default>" "--allow-default must be forwarded to vix"
lacks "$(cat "$LOG")" "<-p>" "--allow-default must not inject -p"
: > "$LOG"
VIX_ALLOW_DEFAULT_TOOLS=codex "$DISPATCH" codex -w b -t t -m hi >/dev/null
has "$(cat "$LOG")" "VIX <codex> <--bg>" "VIX_ALLOW_DEFAULT_TOOLS=codex allows dispatch"
lacks "$(cat "$LOG")" "<-p>" "VIX_ALLOW_DEFAULT_TOOLS must not inject -p"
: > "$LOG"
"$DISPATCH" codex -w b -t t -m hi -p personal --allow-personal >/dev/null
has "$(cat "$LOG")" "<-p> <personal>" "--allow-personal override for codex"

# When agent-deck lists [profiles.work.codex] -> auto-selects -p work (agent-deck is the parser, not vix)
export FAKE_CODEX_ACCOUNTS='[{"name":"work","config_dir":"/x/.codex-work","exists":true}]'
: > "$LOG"
"$DISPATCH" codex -w b -t t -m hi >/dev/null
has "$(cat "$LOG")" "<-p> <work>" "codex slot listed by agent-deck must auto-select -p work"
# agy ignores ANTIGRAVITY_DATA_DIR, so no profile (auto or explicit -p) isolates it: fail closed without an opt-in
add_plan_stub
for t in agy antigravity; do
    for pargs in "" "-p work" "-p personal --allow-personal"; do
        : > "$LOG"
        # shellcheck disable=SC2086
        rejects "$t ${pargs:-(no -p)} in work dir" "--allow-default" "$DISPATCH" "$t" -w b -t t -m hi $pargs --step S1
        [ ! -s "$LOG" ] || fail "$t ${pargs} must not launch or touch plan"
    done
done
: > "$LOG"
"$DISPATCH" agy -w b -t t -m hi -p work --allow-default >/dev/null
has "$(cat "$LOG")" "<--allow-default> <-p> <work>" "agy -p work --allow-default forwards both"
unset FAKE_CODEX_ACCOUNTS
: > "$LOG"
rejects "invalid VIX_ALLOW_DEFAULT_TOOLS in dispatch" "VIX_ALLOW_DEFAULT_TOOLS" env VIX_ALLOW_DEFAULT_TOOLS=bogus "$DISPATCH" agy -w b -t t -m hi --step S1
[ ! -s "$LOG" ] || fail "invalid VIX_ALLOW_DEFAULT_TOOLS must not launch or touch plan"
# agent-deck unable to read its config fails closed before touching plan (even with --allow-default)
: > "$LOG"
rejects "agent-deck config error in dispatch" "agent-deck accounts" env FAKE_ACCOUNTS_RC=1 "$DISPATCH" codex -w b -t t -m hi --allow-default --step S1
[ ! -s "$LOG" ] || fail "agent-deck config error must not launch or touch plan"
rm -f "$TMP/lib/vix-plan.sh"
cd "$HOME/oss"

# 6. --dry-run prints the command and launches nothing
add_plan_stub
: > "$LOG"
out="$("$DISPATCH" claude -w feat/x -t t -m hi --dry-run --step S1 --wait)"
has "$out" "fake-vix claude --bg" "dry-run command"
has "$out" "-w feat/x -b -t t" "dry-run flags"
[ ! -s "$LOG" ] || fail "dry-run must not call vix or the plan: $(cat "$LOG")"

# 7. --wait polls until waiting or idle, requires ===AGENTDECK_DONE=== status=ok, then prints output
wait_run() { "$DISPATCH" claude -w b -t t -m hi --wait --poll 0 "$@"; }
printf 'starting\nrunning\nwaiting\n' > "$TMP/statuses"
has "$(wait_run)" "worker says hi" "--wait output"
[ ! -s "$TMP/statuses" ] || fail "--wait stopped polling early"
printf 'running\nidle\n' > "$TMP/statuses"
has "$(wait_run)" "worker says hi" "--wait output on idle status"
[ ! -s "$TMP/statuses" ] || fail "--wait stopped polling early on idle"
printf 'waiting\n' > "$TMP/statuses"
FAKE_OUTPUT="worker stopped with a question" rejects "missing completion sentinel" "completion sentinel" wait_run --step S1
has "$(cat "$LOG")" "PLAN <fail> <S1>" "plan fail when completion sentinel missing"
printf 'waiting\n' > "$TMP/statuses"
FAKE_OUTPUT="Which option? I will print ===AGENTDECK_DONE=== status=ok once finished." \
    rejects "sentinel buried in prose" "completion sentinel" wait_run --step S1
printf 'waiting\n' > "$TMP/statuses"
FAKE_OUTPUT=$'===AGENTDECK_DONE=== status=ok\nWait, one more question?' \
    rejects "non-final sentinel line" "completion sentinel" wait_run --step S1
printf 'waiting\n' > "$TMP/statuses"
FAKE_OUTPUT="===AGENTDECK_DONE=== status=okay" \
    rejects "prefix-only status=okay" "completion sentinel" wait_run --step S1
# --wait captures session_id (or legacy id) from --json launch receipt so duplicate titles still poll cleanly
: > "$LOG"
printf 'running\nwaiting\n' > "$TMP/statuses"
out="$(FAKE_LAUNCH_JSON='{"session_id":"sess-new-99","title":"t"}' REQUIRE_SESSION_ID="sess-new-99" wait_run)"
has "$out" "worker says hi" "--wait output via captured session_id"
has "$(cat "$LOG")" "AD_SHOW sess-new-99" "--wait must poll by captured session_id"
has "$(cat "$LOG")" "AD_OUT sess-new-99" "--wait must read output by captured session_id"
: > "$LOG"
printf 'running\nwaiting\n' > "$TMP/statuses"
out="$(FAKE_LAUNCH_JSON='{"id":"sess-uniq-42","title":"t"}' REQUIRE_SESSION_ID="sess-uniq-42" wait_run)"
has "$out" "worker says hi" "--wait output via captured legacy id"
has "$(cat "$LOG")" "AD_SHOW sess-uniq-42" "--wait must poll by captured legacy id"
has "$(cat "$LOG")" "AD_OUT sess-uniq-42" "--wait must read output by captured legacy id"
# Failed --wait launch must surface captured stdout JSON error on stderr specifically (not stdout)
: > "$TMP/fail-launch.out"
: > "$TMP/fail-launch.err"
if FAKE_VIX_RC=1 FAKE_LAUNCH_JSON='{"error":"duplicate branch worktree"}' \
    wait_run >"$TMP/fail-launch.out" 2>"$TMP/fail-launch.err"; then
    fail "failed --wait launch must exit non-zero"
fi
has "$(cat "$TMP/fail-launch.err")" "duplicate branch worktree" "failed --wait launch stderr error text"
lacks "$(cat "$TMP/fail-launch.out")" "duplicate branch worktree" "failed --wait launch must not leak error on stdout"
printf 'running\nerror\n' > "$TMP/statuses"
rejects "unexpected status" "error" wait_run
: > "$TMP/statuses"
rejects "status lookup failure" "status" wait_run
printf 'waiting\n' > "$TMP/statuses"
FAKE_OUTPUT_RC=3 rejects "output failure" "output" wait_run

# 8. Plan integration
: > "$LOG"
printf 'waiting\n' > "$TMP/statuses"
wait_run -p alt --step S1 --brief "short brief" >/dev/null
got="$(cat "$LOG")"
has "$got" "PLAN <start> <S1> <--agent> <claude/alt> <--branch> <b> <--session> <t> <--brief> <short brief>" "plan start"
has "$got" "PLAN <done> <S1>" "plan done"
: > "$LOG"
"$DISPATCH" codex -w b -t t -m hi --step S1 >/dev/null
has "$(cat "$LOG")" "<--agent> <codex> " "plan agent without profile"
lacks "$(cat "$LOG")" "PLAN <done>" "no done without --wait"
: > "$LOG"
printf 'error\n' > "$TMP/statuses"
rejects "failed worker" "error" wait_run --step S1
has "$(cat "$LOG")" "PLAN <fail> <S1>" "plan fail on bad status"
: > "$LOG"
printf 'waiting\n' > "$TMP/statuses"
FAKE_OUTPUT="===AGENTDECK_DONE=== status=fail summary=x" rejects "worker reported failure" "status=fail" wait_run --step S1
has "$(cat "$LOG")" "PLAN <fail> <S1>" "plan fail on failure sentinel"
: > "$LOG"
FAKE_VIX_RC=4 rejects "launch failure" "launch" "$DISPATCH" claude -w b -t t -m hi --step S1
has "$(cat "$LOG")" "PLAN <fail> <S1>" "plan fail on launch failure"
: > "$LOG"
FAKE_PLAN_FAIL=start rejects "plan refuses start" "S1" "$DISPATCH" claude -w b -t t -m hi --step S1
lacks "$(cat "$LOG")" "VIX" "no launch when the plan refuses the step"
rm "$TMP/lib/vix-plan.sh"
: > "$LOG"
has "$("$DISPATCH" claude -w b -t t -m hi --step S1 2>&1)" "vix-plan.sh" "missing plan script is reported"
has "$(cat "$LOG")" "VIX <claude>" "missing plan script does not block launch"

# ------------------------------------------------------------------- vix-fleet
# The ssh stub runs the command for real in a per-host HOME, so both hops (this PC
# to hub, hub to PC) and the remote git worktree are exercised, not just argument text.
cat > "$TMP/bin/ssh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
nostdin=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        -n) nostdin=1; shift ;;
        -o) shift 2 ;;
        *) break ;;
    esac
done
dest="$1"
shift
printf 'SSH %s %s\n' "$dest" "$*" >> "$LOG"
host="${dest#*@}"
[ -d "$TMP/hosts/$host" ] || { echo "ssh: connect to host $host: timed out" >&2; exit 255; }
export HOME="$TMP/hosts/$host"
cd "$HOME"
[ "$nostdin" -eq 0 ] || exec bash -c "$*" </dev/null
exec bash -c "$*"
EOF
cat > "$TMP/bin/tailscale" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo '{"Self":{"UserID":42},"Peer":{"p1":{"UserID":42,"HostName":"agent-deck-hub","DNSName":"found-hub."},"p2":{"UserID":99,"HostName":"agent-deck-hub","DNSName":"foreign-hub."}}}'
EOF
chmod +x "$TMP/bin/ssh" "$TMP/bin/tailscale"

for h in hub found-hub; do
    mkdir -p "$TMP/hosts/$h/.local/bin"
    cat > "$TMP/hosts/$h/.local/bin/agent-deck" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "$*" = "remote list --json" ]; then
    [ -z "${NO_JSON:-}" ] || { echo "flag provided but not defined: -json" >&2; exit 2; }
    printf '%s\n' "$REMOTES"
else
    echo "PLAIN TABLE"
fi
EOF
    chmod +x "$TMP/hosts/$h/.local/bin/agent-deck"
done
# The hub does not know who is offline: a real one reports last_poll_status "unknown" for every PC.
export REMOTES='[
 {"name":"desk","host":"u@desk.example","version":"1.0","last_poll_status":"unknown"},
 {"name":"lap","host":"u@lap.example","version":"1.0","last_poll_status":"unknown"},
 {"name":"gone","host":"u@gone.example","last_poll_status":"unknown"}]'

# Shared origin, a local clone, and one clone per online PC
export GIT_CONFIG_NOSYSTEM=1
git_id() { git -c user.name=t -c user.email=t@example.invalid "$@"; }
git init -q --bare "$TMP/origin.git"
git clone -q "$TMP/origin.git" "$HOME/oss/repo" 2>/dev/null
cd "$HOME/oss/repo"
git checkout -q -b main
echo v1 > file.txt
git add file.txt
git_id commit -q -m one
git push -q origin main
for h in desk.example lap.example; do
    mkdir -p "$TMP/hosts/$h/oss"
    git clone -q -b main "$TMP/origin.git" "$TMP/hosts/$h/oss/repo"
done
echo v2 > file.txt
git_id commit -q -am two
git push -q origin main
SHA="$(git rev-parse HEAD)"

assert_remotes_clean() {
    local h
    for h in desk.example lap.example; do
        [ "$(git -C "$TMP/hosts/$h/oss/repo" worktree list | wc -l)" -eq 1 ] || fail "$1: temporary worktree left on $h"
        [ "$(cat "$TMP/hosts/$h/oss/repo/file.txt")" = v1 ] || fail "$1: the PC's own checkout was touched on $h"
    done
    [ -z "$(ls -A "$TMP/remote-tmp")" ] || fail "$1: temporary files left: $(ls "$TMP/remote-tmp")"
}
mkdir -p "$TMP/remote-tmp"
export TMPDIR="$TMP/remote-tmp"

# 9. Usage and validation
has "$("$FLEET" --help)" "Usage:" "fleet --help"
rejects "no subcommand" "Usage:" "$FLEET"
rejects "unknown subcommand" "bogus" "$FLEET" bogus
: > "$LOG"
rejects "missing --cmd" "--cmd" "$FLEET" run --hub u@hub --pc desk
rejects "blank --cmd" "--cmd" "$FLEET" run --hub u@hub --pc desk --cmd "  "
# shellcheck disable=SC2016
rejects "unsafe --pc" "--pc" "$FLEET" run --hub u@hub --pc 'a;$(id)' --cmd true
rejects "option-like hub" "hub" "$FLEET" status --hub -oProxyCommand=x
[ ! -s "$LOG" ] || fail "validation errors must not use ssh: $(cat "$LOG")"

# 10. Hub precedence: --hub > VIX_HUB_SSH > AGENT_CTL_HUB_SSH > vix/hub.env > agent-ctl/hub.env > Tailscale
hub_used() { "$FLEET" run --dry-run --pc desk --cmd true "$@" | sed -n 's/^Hub:[[:space:]]*//p'; }
[ "$(hub_used)" = "tester@found-hub" ] || fail "tailscale discovery: $(hub_used)"
mkdir -p "$XDG_CONFIG_HOME/agent-ctl"
echo 'HUB_SSH=u@legacy-env' > "$XDG_CONFIG_HOME/agent-ctl/hub.env"
[ "$(hub_used)" = "u@legacy-env" ] || fail "agent-ctl/hub.env"
echo 'HUB_SSH=u@vix-env' > "$XDG_CONFIG_HOME/vix/hub.env"
[ "$(hub_used)" = "u@vix-env" ] || fail "vix/hub.env"
[ "$(AGENT_CTL_HUB_SSH=u@b hub_used)" = "u@b" ] || fail "AGENT_CTL_HUB_SSH"
[ "$(AGENT_CTL_HUB_SSH=u@b VIX_HUB_SSH=u@a hub_used)" = "u@a" ] || fail "VIX_HUB_SSH"
[ "$(VIX_HUB_SSH=u@a hub_used --hub u@flag)" = "u@flag" ] || fail "--hub"
export VIX_HUB_SSH=u@hub

# 11. status: table, raw JSON, plain fallback, unreachable hub
out="$("$FLEET" status)"
has "$out" "NAME" "status header"
has "$out" "u@desk.example" "status row"
[ "$("$FLEET" status --json | jq -r '.[0].name')" = desk ] || fail "status --json must be raw JSON"
has "$(NO_JSON=1 "$FLEET" status)" "PLAIN TABLE" "status fallback"
NO_JSON=1 rejects "status --json on an old hub" "JSON" "$FLEET" status --json
rejects "unreachable hub" "could not list PCs" "$FLEET" status --hub u@nowhere
# The wait for the hub is announced on stderr (it used to sit blank and look hung); --json stays silent.
"$FLEET" status >/dev/null 2>"$TMP/status.err"
has "$(cat "$TMP/status.err")" "Asking hub u@hub for its registered PCs" "status progress note"
"$FLEET" status --json >/dev/null 2>"$TMP/status-json.err"
[ ! -s "$TMP/status-json.err" ] || fail "status --json must keep stderr quiet: $(cat "$TMP/status-json.err")"

# 12. --dry-run with --pc makes no ssh call at all
: > "$LOG"
out="$("$FLEET" run --dry-run --pc desk --pc lap --cmd 'make test')"
has "$out" "$SHA" "dry-run SHA"
has "$out" "desk lap" "dry-run PCs"
has "$out" "make test" "dry-run command"
[ ! -s "$LOG" ] || fail "dry-run used ssh: $(cat "$LOG")"

# 13. Unpushed commits are refused unless allowed
echo v3 > file.txt
git_id commit -q -am three
rejects "unpushed commit" "--allow-unpushed" "$FLEET" run --dry-run --pc desk --cmd true
"$FLEET" run --dry-run --pc desk --cmd true --allow-unpushed >/dev/null || fail "--allow-unpushed"
rejects "commit missing on the PC" "$(git rev-parse HEAD)" "$FLEET" run --pc desk --cmd true --allow-unpushed
git reset -q --hard "$SHA"

# 14. Real run: exact SHA, online PCs only, quoting intact, everything cleaned up
# shellcheck disable=SC2016
out="$("$FLEET" run --cmd 'echo "got $(cat file.txt) at $(git rev-parse HEAD)" '"'q  q'"'; cat; echo to-stderr >&2')" || fail "run failed: $out"
[ "$(grep -cF "got v2 at $SHA q  q" <<<"$out")" -eq 2 ] || fail "both PCs must run at the exact SHA: $out"
has "$out" "to-stderr" "stderr captured"
has "$out" "gone" "skipped PC is named"
grep -Eq '^desk +PASS +0$' <<<"$out" || fail "desk summary row: $out"
grep -Eq '^lap +PASS +0$' <<<"$out" || fail "lap summary row: $out"
assert_remotes_clean "passing run"

# 14b. Single-branch remote clone still fetches a pushed feature-branch SHA cleanly
rm -rf "$TMP/hosts/desk.example/oss/repo"
git clone -q --single-branch -b main "$TMP/origin.git" "$TMP/hosts/desk.example/oss/repo"
git checkout -q -b feat/single-branch-test
echo v-feat > file.txt
git_id commit -q -am "feat: branch commit"
git push -q origin feat/single-branch-test
FEAT_SHA="$(git rev-parse HEAD)"
out="$("$FLEET" run --pc desk --cmd 'echo "single-branch $(cat file.txt) $(git rev-parse HEAD)"')" \
    || fail "fleet run failed on --single-branch remote clone: $out"
has "$out" "single-branch v-feat $FEAT_SHA" "single-branch remote clone must fetch feature SHA"
git checkout -q main
git branch -q -D feat/single-branch-test
# Restore desk checkout to v1 so assert_remotes_clean invariants match later checks
git -C "$TMP/hosts/desk.example/oss/repo" reset -q --hard HEAD~1

# 15. One failing PC fails the run but the others are still reported
rc=0
out="$("$FLEET" run --cmd 'case "$HOME" in *lap*) touch junk; exit 7 ;; esac' 2>&1)" || rc=$?
[ "$rc" -ne 0 ] || fail "a failing PC must fail the run"
grep -Eq '^desk +PASS +0$' <<<"$out" || fail "desk row: $out"
grep -Eq '^lap +FAIL +7$' <<<"$out" || fail "lap row: $out"
assert_remotes_clean "failing run"

# 16. Explicit PCs: an offline one is a failure, an unregistered one is refused, repeats run once
rc=0
out="$("$FLEET" run --pc desk --pc desk --pc gone --cmd true 2>&1)" || rc=$?
[ "$rc" -ne 0 ] || fail "explicit offline PC must fail"
grep -Eq '^gone +FAIL +255$' <<<"$out" || fail "gone row: $out"
[ "$(grep -Ec '^desk +PASS' <<<"$out")" -eq 1 ] || fail "duplicate --pc must run once: $out"
rejects "unregistered PC" "nobody" "$FLEET" run --pc nobody --cmd true
REMOTES='[{"name":"gone","host":"u@gone.example"}]' rejects "no PC online" "No target PCs" "$FLEET" run --cmd true
REMOTES='[{"name":"desk","host":"-oProxyCommand=x"}]' rejects "unsafe host from hub" "host" "$FLEET" run --pc desk --cmd true
rejects "missing remote repo" "/no/such/repo" "$FLEET" run --pc desk --repo /no/such/repo --cmd true

# 17. Plan integration
add_plan_stub
: > "$LOG"
"$FLEET" run --pc desk --cmd true --step S2 >/dev/null
has "$(cat "$LOG")" "PLAN <start> <S2>" "fleet plan start"
has "$(cat "$LOG")" "PLAN <done> <S2>" "fleet plan done"
: > "$LOG"
rejects "failing step" "FAIL" "$FLEET" run --pc desk --cmd false --step S2
has "$(cat "$LOG")" "PLAN <fail> <S2>" "fleet plan fail"
: > "$LOG"
"$FLEET" run --dry-run --pc desk --cmd true --step S2 >/dev/null
[ ! -s "$LOG" ] || fail "fleet dry-run must not touch the plan"

echo "OK: dispatch and fleet"
