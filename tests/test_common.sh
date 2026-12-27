#!/usr/bin/env bash
# TDD tests for lib/vix-common.sh (shared config loading, AUTO_DIR detection,
# account slot lookup via agent-deck, allowlist validation, hub discovery, and portable locks).
set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
COMMON="$REPO_DIR/lib/vix-common.sh"

# Isolate from caller environment overrides
unset VIX_AUTO_PROFILE_DIR VIX_AUTO_PROFILE \
      AGENT_CTL_WORK_DIR AGENT_CTL_WORK_ACCOUNT \
      VIX_MEMORY_DIR VIX_MEMORY_PEERS VIX_MEMORY_SYNC_PROFILES VIX_HOST_ID \
      VIX_REMOTE_CONTROL VIX_AGY_REMOTE_CONTROL VIX_CLAUDE_REMOTE_CONTROL \
      VIX_ALLOW_DEFAULT_TOOLS \
      VIX_HUB_SSH VIX_HUB_USER AGENT_CTL_HUB_SSH HUB_SSH \
      GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE _VIX_AUTO_DIR_WARNED

TMP="$(cd -P "$(mktemp -d)" && pwd)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "ASSERT FAILED: $*" >&2; exit 1; }
assert_eq() {
    [ "$1" = "$2" ] || fail "$3 (got: '$1', want: '$2')"
}

[ -f "$COMMON" ] || fail "lib/vix-common.sh must exist"
# shellcheck source=../lib/vix-common.sh
source "$COMMON"

export HOME="$TMP/home"
export XDG_CONFIG_HOME="$HOME/.config"
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
mkdir -p "$XDG_CONFIG_HOME/agent-ctl" "$XDG_CONFIG_HOME/vix" "$XDG_CONFIG_HOME/agent-deck"

# 1. vix_load_config precedence: caller env (including "" and 0) > vix/config.env > agent-ctl/config.env
cat > "$XDG_CONFIG_HOME/agent-ctl/config.env" <<EOF
AGENT_CTL_WORK_DIR="$HOME/legacy-work"
AGENT_CTL_WORK_ACCOUNT="legacy"
EOF
cat > "$XDG_CONFIG_HOME/vix/config.env" <<EOF
VIX_AUTO_PROFILE_DIR="$HOME/cfg-work"
VIX_AUTO_PROFILE="corp"
VIX_REMOTE_CONTROL=1
VIX_ALLOW_DEFAULT_TOOLS="agy"
EOF
cat > "$XDG_CONFIG_HOME/vix/memory.env" <<EOF
VIX_MEMORY_SYNC_PROFILES="default,corp"
EOF

got="$(
    unset VIX_AUTO_PROFILE_DIR VIX_AUTO_PROFILE VIX_REMOTE_CONTROL VIX_ALLOW_DEFAULT_TOOLS VIX_MEMORY_SYNC_PROFILES
    vix_load_config 1
    printf '%s|%s|%s|%s|%s' "$AUTO_DIR" "$AUTO_PROFILE" "${VIX_REMOTE_CONTROL:-}" "${VIX_ALLOW_DEFAULT_TOOLS:-}" "${VIX_MEMORY_SYNC_PROFILES:-}"
)"
assert_eq "$got" "$HOME/cfg-work|corp|1|agy|default,corp" "vix_load_config should load config.env and memory.env"

got="$(
    VIX_AUTO_PROFILE_DIR="$HOME/env-work" VIX_AUTO_PROFILE="envprof" VIX_REMOTE_CONTROL=0 VIX_ALLOW_DEFAULT_TOOLS="" VIX_MEMORY_SYNC_PROFILES="default" \
        bash -c 'source "$1"; vix_load_config 1; printf "%s|%s|%s|%s|%s" "$AUTO_DIR" "$AUTO_PROFILE" "$VIX_REMOTE_CONTROL" "$VIX_ALLOW_DEFAULT_TOOLS" "$VIX_MEMORY_SYNC_PROFILES"' _ "$COMMON"
)"
assert_eq "$got" "$HOME/env-work|envprof|0||default" "caller env (including 0/empty opt-outs) must beat config.env and memory.env"

# Empty path/profile caller env vars must NOT wipe config.env protection
got="$(
    VIX_AUTO_PROFILE_DIR="" VIX_AUTO_PROFILE="" \
        bash -c 'source "$1"; vix_load_config; printf "%s|%s" "$AUTO_DIR" "$AUTO_PROFILE"' _ "$COMMON"
)"
assert_eq "$got" "$HOME/cfg-work|corp" "empty VIX_AUTO_PROFILE_DIR/PROFILE must not override config.env"

# 1b. Exported _VIX_COMMON_LOADED must NOT skip loading lib/vix-common.sh
got="$(
    _VIX_COMMON_LOADED=1 bash -c 'source "$1"; printf "%s" "${VIX_SECRET_PATTERN:+loaded}"' _ "$COMMON"
)"
assert_eq "$got" "loaded" "exported _VIX_COMMON_LOADED must not prevent sourcing lib/vix-common.sh"

# 2. vix_in_auto_dir: direct dir, subdir, symlink, external linked worktree, and sibling rejection
mkdir -p "$HOME/cfg-work/repo/sub" "$HOME/cfg-workshop" "$HOME/oss"
git -C "$HOME/cfg-work/repo" init -q
git -C "$HOME/cfg-work/repo" commit -q --allow-empty -m init
git -C "$HOME/cfg-work/repo" worktree add -q "$HOME/oss/ext-wt" -b ext-wt
ln -s "$HOME/cfg-work/repo" "$HOME/oss/work-link"

AUTO_DIR="$HOME/cfg-work"
for inside in "$HOME/cfg-work" "$HOME/cfg-work/repo/sub" "$HOME/oss/work-link" "$HOME/oss/ext-wt"; do
    (cd "$inside" && vix_in_auto_dir "$AUTO_DIR") || fail "expected inside AUTO_DIR: $inside"
done
for outside in "$HOME/cfg-workshop" "$HOME/oss"; do
    if (cd "$outside" && vix_in_auto_dir "$AUTO_DIR"); then
        fail "expected outside AUTO_DIR: $outside"
    fi
done
# AUTO_DIR=/ protects the entire filesystem
(cd "$HOME/oss" && vix_in_auto_dir "/") || fail "AUTO_DIR=/ must match any directory"
assert_eq "$(vix_resolved_auto_dir "/")" "/" "vix_resolved_auto_dir must preserve /"

# 2b. A configured work folder: a quoted "~/..." in config.env is expanded, and a configured
#     folder that does not exist warns once per vix command (child processes included) instead of silently routing nothing.
printf 'VIX_AUTO_PROFILE_DIR="~/tilde-work"\n' > "$TMP/tilde.env"
got="$(
    XDG_CONFIG_HOME="$TMP/tilde-cfg" bash -c 'mkdir -p "$XDG_CONFIG_HOME/vix"; cp "$2" "$XDG_CONFIG_HOME/vix/config.env"; source "$1"; vix_load_config; printf "%s" "$AUTO_DIR"' _ "$COMMON" "$TMP/tilde.env"
)"
assert_eq "$got" "$HOME/tilde-work" "a quoted ~/ in VIX_AUTO_PROFILE_DIR must expand to \$HOME"

got="$(
    VIX_AUTO_PROFILE_DIR=$'/srv/work\n' bash -c 'source "$1"; vix_load_config; printf "%s|" "$AUTO_DIR"' _ "$COMMON"
)"
assert_eq "$got" $'/srv/work\n|' "the configured work folder must reach AUTO_DIR byte for byte (no command substitution)"

missing_err="$(
    cd "$HOME/oss" && VIX_AUTO_PROFILE_DIR="$HOME/no-such-work" bash -c 'source "$1"; vix_load_config; vix_in_auto_dir "$AUTO_DIR" && echo INSIDE; vix_in_auto_dir "$AUTO_DIR" && echo INSIDE; bash -c "source \"\$1\"; vix_load_config; vix_in_auto_dir \"\$AUTO_DIR\" || true" _ "$1"' _ "$COMMON" 2>&1
)"
[ "$(grep -c 'does not exist' <<<"$missing_err")" = 1 ] || fail "a missing configured work folder must warn exactly once per vix command: $missing_err"
grep -qF "$HOME/no-such-work" <<<"$missing_err" || fail "the warning must name the missing folder: $missing_err"
if grep -q INSIDE <<<"$missing_err"; then fail "a missing work folder must not match: $missing_err"; fi

legacy_err="$(
    cd "$HOME/oss" && XDG_CONFIG_HOME="$TMP/empty-cfg" AGENT_CTL_WORK_DIR="$HOME/no-such-legacy" bash -c 'source "$1"; vix_load_config; vix_in_auto_dir "$AUTO_DIR" || true' _ "$COMMON" 2>&1
)"
grep -qF "$HOME/no-such-legacy does not exist" <<<"$legacy_err" || fail "a missing legacy AGENT_CTL_WORK_DIR must warn too: $legacy_err"

default_err="$(
    cd "$HOME/oss" && XDG_CONFIG_HOME="$TMP/empty-cfg" bash -c 'source "$1"; vix_load_config; vix_in_auto_dir "$AUTO_DIR" || true' _ "$COMMON" 2>&1
)"
assert_eq "$default_err" "" "the unconfigured default ~/dev/work must stay silent when it does not exist"

# 3. vix_has_account_slot asks agent-deck (the parser that routes --account), never parses config.toml itself
AD_STUB="$TMP/ad-stub"
mkdir -p "$AD_STUB"
cat > "$AD_STUB/agent-deck" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[ "$*" = "accounts --harness codex --json" ] || { echo "unexpected: $*" >&2; exit 9; }
[ -z "${FAKE_ACCOUNTS_RC:-}" ] || { echo "Error: load config: parse error" >&2; exit "$FAKE_ACCOUNTS_RC"; }
printf '%s\n' "${FAKE_CODEX_ACCOUNTS:-[]}"
EOF
chmod +x "$AD_STUB/agent-deck"
slot_rc() { local rc=0; PATH="$AD_STUB:$PATH" vix_has_account_slot "$@" >/dev/null 2>&1 || rc=$?; echo "$rc"; }
export FAKE_CODEX_ACCOUNTS='[{"name":"corp","config_dir":"/h/.codex-corp","exists":true},{"name":"work-old","config_dir":"/h/x","exists":false}]'
assert_eq "$(slot_rc corp codex)" "0" "listed codex slot must return 0"
assert_eq "$(slot_rc work codex)" "1" "unlisted slot (even with a name prefix match) must return 1"
assert_eq "$(FAKE_CODEX_ACCOUNTS='[{"name":"x","config_dir":"/h/\"name\":\"corp\"","exists":true}]' slot_rc corp codex)" "1" "escaped name inside another field must not match"
assert_eq "$(FAKE_CODEX_ACCOUNTS='[]' slot_rc corp codex)" "1" "empty account list must return 1"
assert_eq "$(FAKE_ACCOUNTS_RC=1 slot_rc corp codex)" "2" "agent-deck config errors must fail closed (2)"
# Source of truth is agent-deck: a config.toml slot that agent-deck does not list is not a slot
mkdir -p "$XDG_CONFIG_HOME/agent-deck"
printf '[profiles.corp.codex]\nconfig_dir = "~/.codex-corp"\n' > "$XDG_CONFIG_HOME/agent-deck/config.toml"
assert_eq "$(FAKE_CODEX_ACCOUNTS='[]' slot_rc corp codex)" "1" "config.toml alone must not count as a slot"
rm -f "$XDG_CONFIG_HOME/agent-deck/config.toml"
unset FAKE_CODEX_ACCOUNTS
! declare -F vix_profile_slot_dir >/dev/null || fail "the local TOML slot parser must stay deleted (agent-deck is the parser)"

# 3b. vix_require_default_optin: flag or VIX_ALLOW_DEFAULT_TOOLS permits; otherwise prints the reason and returns 1
vix_require_default_optin agy 1 "unused" 2>/dev/null || fail "--allow-default must permit"
VIX_ALLOW_DEFAULT_TOOLS=agy vix_require_default_optin antigravity 0 "unused" 2>/dev/null || fail "VIX_ALLOW_DEFAULT_TOOLS=agy must permit antigravity"
rc=0; err="$(VIX_ALLOW_DEFAULT_TOOLS=codex vix_require_default_optin agy 0 "Error: line one" "line two" 2>&1)" || rc=$?
assert_eq "$rc" "1" "unlisted tool must be refused"
assert_eq "$err" $'Error: line one\nline two' "refusal must print the caller's lines"
rc=0; err="$(VIX_ALLOW_DEFAULT_TOOLS=bogus vix_require_default_optin agy 0 "Error: unused" 2>&1)" || rc=$?
assert_eq "$rc" "1" "invalid VIX_ALLOW_DEFAULT_TOOLS must be refused"
grep -qF "VIX_ALLOW_DEFAULT_TOOLS" <<<"$err" || fail "invalid allowlist must explain itself: $err"

# 4. vix_tool_allows_default: normalization, multiline values, and fail-closed validation
VIX_ALLOW_DEFAULT_TOOLS="agy, codex" vix_tool_allows_default antigravity || fail "agy must allow antigravity"
VIX_ALLOW_DEFAULT_TOOLS="antigravity" vix_tool_allows_default agy || fail "antigravity must allow agy"
VIX_ALLOW_DEFAULT_TOOLS="agy,codex" vix_tool_allows_default codex || fail "codex listed"
VIX_ALLOW_DEFAULT_TOOLS=$'agy\ncodex' vix_tool_allows_default codex || fail "multiline VIX_ALLOW_DEFAULT_TOOLS must allow codex"
VIX_ALLOW_DEFAULT_TOOLS=$'agy\n\n  codex  \n' vix_tool_allows_default codex || fail "multiline VIX_ALLOW_DEFAULT_TOOLS with blanks must allow codex"
rc=0
VIX_ALLOW_DEFAULT_TOOLS="agy" vix_tool_allows_default codex || rc=$?
assert_eq "$rc" "1" "unlisted tool must return 1"
for bad in "*" "agy,*" "bogus" $'agy\nbogus'; do
    rc=0
    VIX_ALLOW_DEFAULT_TOOLS="$bad" vix_tool_allows_default agy >/dev/null 2>&1 || rc=$?
    assert_eq "$rc" "2" "invalid VIX_ALLOW_DEFAULT_TOOLS='$bad' must fail closed with 2"
done

# 4b. Relative invocation with exported CDPATH must not break script-dir resolution
ln -s "$REPO_DIR" "$TMP/vix-rel"
got="$(cd "$TMP" && CDPATH="$TMP" bash vix-rel/join-hub.sh --help 2>&1)"
case "$got" in
    *"Usage: ./join-hub.sh"*) ;;
    *) fail "join-hub.sh failed under exported CDPATH: $got" ;;
esac
got="$(cd "$TMP" && CDPATH="$TMP" bash vix-rel/bin/vix --help 2>&1)"
case "$got" in
    *"Usage:"*) ;;
    *) fail "bin/vix failed under exported CDPATH: $got" ;;
esac

# 5. vix_with_lock: flock and portable no-flock noclobber PID lock with stale reclaim
LOCK_DIR="$TMP/locks"
mkdir -p "$LOCK_DIR"
COUNTER="$LOCK_DIR/count"
echo 0 > "$COUNTER"
inc_counter() {
    local c
    c="$(cat "$COUNTER")"
    echo $((c + 1)) > "$COUNTER"
}
for _ in 1 2 3 4; do
    vix_with_lock "$LOCK_DIR/.test" 50 0.05 inc_counter &
done
wait
assert_eq "$(cat "$COUNTER")" "4" "flock vix_with_lock lost updates"

NOFLOCK_BIN="$TMP/noflock"
mkdir -p "$NOFLOCK_BIN"
for tool in bash cat mkdir rm sleep tr kill sh; do
    tpath="$(type -P "$tool" || true)"
    [ -n "$tpath" ] && ln -s "$tpath" "$NOFLOCK_BIN/$tool"
done
echo 0 > "$COUNTER"
(true) &
dead_pid=$!
wait "$dead_pid"
printf '%s\n' "$dead_pid" > "$LOCK_DIR/.nf.lock.pid"
for _ in 1 2 3 4; do
    PATH="$NOFLOCK_BIN" bash -c '
        source "$1"
        inc() { local c; c="$(cat "$1")"; echo $((c + 1)) > "$1"; }
        vix_with_lock "$3" 50 0.05 inc "$2"
    ' _ "$COMMON" "$COUNTER" "$LOCK_DIR/.nf" &
done
wait
assert_eq "$(cat "$COUNTER")" "4" "no-flock vix_with_lock lost updates"
[ ! -e "$LOCK_DIR/.nf.lock.pid" ] || fail "no-flock vix_with_lock left lock file behind"

# Failing command under no-flock must propagate non-zero status and clean up lock file
rc=0
PATH="$NOFLOCK_BIN" bash -c '
    source "$1"
    fail_cmd() { return 7; }
    vix_with_lock "$2" 20 0.05 fail_cmd
' _ "$COMMON" "$LOCK_DIR/.nf-fail" || rc=$?
assert_eq "$rc" "7" "no-flock vix_with_lock must propagate failing command exit status"
[ ! -e "$LOCK_DIR/.nf-fail.lock.pid" ] || fail "no-flock vix_with_lock left lock file behind after command failure"

# No BASHPID (Bash 3.2): the lock must name the live lock subshell, not its parent. Killing only the
# parent while the holder works must not let a waiter reclaim the lock and run concurrently.
OWN="$LOCK_DIR/own"
rm -f "$OWN".*
PATH="$NOFLOCK_BIN" bash -c '
    unset BASHPID
    source "$1"
    slow() { : > "$1.started"; sleep 1; echo first >> "$1.log"; }
    vix_with_lock "$2" 50 0.05 slow "$2"
' _ "$COMMON" "$OWN" &
outer=$!
for _ in $(seq 1 100); do [ -e "$OWN.started" ] && break; sleep 0.05; done
[ -e "$OWN.started" ] || fail "no-BASHPID lock holder never started"
kill -9 "$outer" 2>/dev/null || true
wait "$outer" 2>/dev/null || true
PATH="$NOFLOCK_BIN" bash -c '
    source "$1"
    second() { echo second >> "$1.log"; }
    vix_with_lock "$2" 100 0.05 second "$2"
' _ "$COMMON" "$OWN"
assert_eq "$(tr '\n' ' ' < "$OWN.log")" "first second " "no-BASHPID lock owner must be the live subshell (waiter ran concurrently)"
[ ! -e "$OWN.lock.pid" ] || fail "no-BASHPID vix_with_lock left lock file behind"

# 6. vix_discover_hub_host: unique same-user hub only
STUB_TS="$TMP/ts-bin"
mkdir -p "$STUB_TS"
cat > "$STUB_TS/tailscale" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$FAKE_TS_JSON"
EOF
chmod +x "$STUB_TS/tailscale"
got="$(PATH="$STUB_TS:$PATH" FAKE_TS_JSON='{"Self":{"UserID":7},"Peer":{"p1":{"UserID":7,"HostName":"agent-deck-hub","DNSName":"hub.tailnet.ts.net."}}}' bash -c 'source "$1"; vix_discover_hub_host' _ "$COMMON")"
assert_eq "$got" "hub.tailnet.ts.net" "vix_discover_hub_host unique match"
if PATH="$STUB_TS:$PATH" FAKE_TS_JSON='{"Self":{"UserID":7},"Peer":{"p1":{"UserID":99,"HostName":"agent-deck-hub","DNSName":"other.tailnet.ts.net."}}}' bash -c 'source "$1"; vix_discover_hub_host' _ "$COMMON" >/dev/null 2>&1; then
    fail "vix_discover_hub_host must reject different UserID"
fi

echo "test_common: all assertions passed"
