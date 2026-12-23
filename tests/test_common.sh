#!/usr/bin/env bash
# TDD tests for lib/vix-common.sh (shared config loading, AUTO_DIR detection,
# profile slot lookup, allowlist validation, hub discovery, and portable locks).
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
      GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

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

# 3. vix_profile_slot_dir: tomllib and awk fallback, ~ expansion, missing slot, invalid TOML
AD_CFG="$XDG_CONFIG_HOME/agent-deck/config.toml"
cat > "$AD_CFG" <<'TOML'
[profiles.corp.claude]
config_dir = "~/.claude-corp"

[profiles.corp.antigravity]
data_dir = "~/.gemini-corp"

[profiles.'sq'.codex]
config_dir = '/opt/codex-sq'
TOML

NO_PY_BIN="$TMP/no-py"
mkdir -p "$NO_PY_BIN"
printf '#!/usr/bin/env bash\nexit 1\n' > "$NO_PY_BIN/python3"
chmod +x "$NO_PY_BIN/python3"

for p in "$PATH" "$NO_PY_BIN:$PATH"; do
    got="$(PATH="$p" bash -c 'source "$1"; vix_profile_slot_dir corp claude' _ "$COMMON")"
    assert_eq "$got" "$HOME/.claude-corp" "claude slot dir (PATH=$p)"
    got="$(PATH="$p" bash -c 'source "$1"; vix_profile_slot_dir corp antigravity' _ "$COMMON")"
    assert_eq "$got" "$HOME/.gemini-corp" "antigravity slot dir (PATH=$p)"
    got="$(PATH="$p" bash -c 'source "$1"; vix_profile_slot_dir corp agy' _ "$COMMON")"
    assert_eq "$got" "$HOME/.gemini-corp" "agy alias slot dir (PATH=$p)"
    got="$(PATH="$p" bash -c 'source "$1"; vix_profile_slot_dir sq codex' _ "$COMMON")"
    assert_eq "$got" "/opt/codex-sq" "single-quoted codex slot dir (PATH=$p)"
    rc=0
    PATH="$p" bash -c 'source "$1"; vix_profile_slot_dir corp codex' _ "$COMMON" >/dev/null 2>&1 || rc=$?
    assert_eq "$rc" "1" "missing slot must return 1 (PATH=$p)"
done

if command -v python3 >/dev/null 2>&1 && python3 -I -c 'import tomllib' 2>/dev/null; then
    printf '[broken\n' > "$AD_CFG"
    rc=0
    vix_profile_slot_dir corp claude >/dev/null 2>&1 || rc=$?
    assert_eq "$rc" "2" "invalid TOML must return 2 (fail closed)"
fi

# Both tomllib and awk fallback: multiline arrays stay valid; malformed TOML after a valid slot returns 2
cat > "$AD_CFG" <<'TOML'
[other]
items = [
    "one",
    ["two", "three"],
]

[profiles.corp.claude]
config_dir = "~/.claude-corp"
TOML
for p in "$PATH" "$NO_PY_BIN:$PATH"; do
    got="$(PATH="$p" bash -c 'source "$1"; vix_profile_slot_dir corp claude' _ "$COMMON")"
    assert_eq "$got" "$HOME/.claude-corp" "multiline array TOML must stay valid (PATH=$p)"
done

cat > "$AD_CFG" <<'TOML'
[profiles.corp.claude]
config_dir = "~/.claude-corp"

[broken
TOML
for p in "$PATH" "$NO_PY_BIN:$PATH"; do
    rc=0
    PATH="$p" bash -c 'source "$1"; vix_profile_slot_dir corp claude' _ "$COMMON" >/dev/null 2>&1 || rc=$?
    assert_eq "$rc" "2" "malformed TOML after matching slot must return 2 (PATH=$p)"
done

# Awk fallback must fail closed (2) on valid TOML forms it cannot parse (inline table / dotted key under profiles)
for unsupported in \
    $'[profiles.corp]\nclaude = { config_dir = "~/.claude-corp" }\n' \
    $'[profiles.corp]\nclaude.config_dir = "~/.claude-corp"\n' \
    $'[profiles]\ncorp.claude.config_dir = "~/.claude-corp"\n' \
    $'profiles.corp.claude.config_dir = "~/.claude-corp"\n'; do
    printf '%s' "$unsupported" > "$AD_CFG"
    rc=0
    PATH="$NO_PY_BIN:$PATH" bash -c 'source "$1"; vix_profile_slot_dir corp claude' _ "$COMMON" >/dev/null 2>&1 || rc=$?
    assert_eq "$rc" "2" "awk fallback must return 2 on unsupported TOML form: $unsupported"
done

# Awk fallback must fail closed (2) on duplicate keys, multi-line strings, and escapes it cannot decode
for unsupported in \
    $'[profiles.corp.claude]\nconfig_dir = "~/.claude-corp"\nconfig_dir = "~/.claude"\n' \
    $'[profiles.corp.claude]\nconfig_dir = """~/.claude-corp"""\n' \
    $'[profiles.corp.claude]\nconfig_dir = \'\'\'~/.claude-corp\'\'\'\n' \
    $'[profiles.corp.claude]\nconfig_dir = "~/.claude\\u002dcorp"\n' \
    $'[profiles.corp.claude]\nconfig_dir = 123\n' \
    $'[profiles.corp.claude]\nconfig_dir = ~/.claude-corp\n' \
    $'[profiles.corp.claude]\nconfig_dir = "~/.claude-corp" junk\n'; do
    printf '%s' "$unsupported" > "$AD_CFG"
    rc=0
    PATH="$NO_PY_BIN:$PATH" bash -c 'source "$1"; vix_profile_slot_dir corp claude' _ "$COMMON" >/dev/null 2>&1 || rc=$?
    assert_eq "$rc" "2" "awk fallback must return 2 on undecodable slot value: $unsupported"
done

rm -f "$AD_CFG"
rc=0
vix_profile_slot_dir corp claude >/dev/null 2>&1 || rc=$?
assert_eq "$rc" "1" "missing config.toml must return 1"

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
for tool in bash cat mkdir rm sleep tr kill; do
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
