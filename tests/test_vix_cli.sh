#!/usr/bin/env bash
# TDD tests for bin/vix launcher, profile isolation, token lookup, and `vix verify`.
set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
VIX_BIN="$REPO_DIR/bin/vix"

# Isolate from caller environment overrides
unset VIX_WORK_DIR VIX_WORK_ACCOUNT AGENT_CTL_WORK_DIR AGENT_CTL_WORK_ACCOUNT \
      VIX_HUB_SSH VIX_HUB_USER AGENT_CTL_HUB_SSH HUB_SSH \
      CLAUDE_WORK_CONFIG_DIR CLAUDE_CONFIG_DIR

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "ASSERT FAILED: $*" >&2; exit 1; }
assert_eq() {
    local got="$1" want="$2" msg="$3"
    [ "$got" = "$want" ] || fail "$msg (got: '$got', want: '$want')"
}

[ -x "$VIX_BIN" ] || fail "bin/vix must exist and be executable"

# Stub agent-deck & tailscale so tests never touch live sessions.
STUB_BIN="$TMP/bin"
mkdir -p "$STUB_BIN"
cat > "$STUB_BIN/agent-deck" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'ENV_CLAUDE_CONFIG_DIR=%s\n' "${CLAUDE_CONFIG_DIR-<unset>}"
printf 'ARGS='
printf '%q ' "$@"
printf '\n'
EOF
cat > "$STUB_BIN/tailscale" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo '{"Self":{"DNSName":"testbox.tailnet.ts.net."}}'
EOF
chmod +x "$STUB_BIN/agent-deck" "$STUB_BIN/tailscale"

export HOME="$TMP/home"
export XDG_CONFIG_HOME="$HOME/.config"
export XDG_DATA_HOME="$HOME/.local/share"
export PATH="$STUB_BIN:$PATH"
mkdir -p "$HOME/dev/work/proj" "$HOME/personal/proj"

# 1. vix agy <title> -> add --attach . -t <title> -c antigravity
out="$(cd "$HOME/personal/proj" && "$VIX_BIN" agy my-task)"
echo "$out" | grep -qxF "ARGS=add --attach . -t my-task -c antigravity " || fail "vix agy args: $out"

# 2. vix agy --bg <title> -> launch . -t <title> -c antigravity
out="$(cd "$HOME/personal/proj" && "$VIX_BIN" agy --bg bg-task -g ml)"
echo "$out" | grep -qxF "ARGS=launch . -t bg-task -c antigravity -g ml " || fail "vix agy --bg args: $out"

# 3. vix claude inside $VIX_WORK_DIR -> --account work --auto-mode
out="$(cd "$HOME/dev/work/proj" && "$VIX_BIN" claude work-task)"
echo "$out" | grep -qxF "ARGS=add --attach . -t work-task -c claude --account work --auto-mode " || fail "vix claude in work dir: $out"

# 4. vix claude outside $VIX_WORK_DIR -> unsets CLAUDE_CONFIG_DIR, personal profile
out="$(cd "$HOME/personal/proj" && CLAUDE_CONFIG_DIR=/should/clear "$VIX_BIN" claude oss-task)"
echo "$out" | grep -qxF "ENV_CLAUDE_CONFIG_DIR=<unset>" || fail "vix claude outside work dir did not unset CLAUDE_CONFIG_DIR: $out"
echo "$out" | grep -qxF "ARGS=add --attach . -t oss-task -c claude --auto-mode " || fail "vix claude outside work dir args: $out"

# 4b. Sibling directory (~/dev/workshop) must NOT match ~/dev/work; symlink INTO ~/dev/work MUST match work
mkdir -p "$HOME/dev/workshop"
out="$(cd "$HOME/dev/workshop" && "$VIX_BIN" claude sibling-task)"
echo "$out" | grep -qxF "ARGS=add --attach . -t sibling-task -c claude --auto-mode " || fail "sibling dir false-matched work profile: $out"

ln -s "$HOME/dev/work/proj" "$HOME/personal/work-link"
out="$(cd "$HOME/personal/work-link" && "$VIX_BIN" claude symlink-work)"
echo "$out" | grep -qxF "ARGS=add --attach . -t symlink-work -c claude --account work --auto-mode " || fail "symlink into work dir escaped to personal profile: $out"

# 5. Legacy ~/.config/agent-ctl/config.env fallback sets custom work dir/account
mkdir -p "$XDG_CONFIG_HOME/agent-ctl"
cat > "$XDG_CONFIG_HOME/agent-ctl/config.env" <<EOF
AGENT_CTL_WORK_DIR="$HOME/custom-corp"
AGENT_CTL_WORK_ACCOUNT="corp"
EOF
mkdir -p "$HOME/custom-corp/repo"
out="$(cd "$HOME/custom-corp/repo" && "$VIX_BIN" claude corp-task)"
echo "$out" | grep -qxF "ARGS=add --attach . -t corp-task -c claude --account corp --auto-mode " || fail "legacy config.env fallback failed: $out"

# 6. ~/.config/vix/config.env takes precedence over legacy config.env
mkdir -p "$XDG_CONFIG_HOME/vix"
cat > "$XDG_CONFIG_HOME/vix/config.env" <<EOF
VIX_WORK_DIR="$HOME/vix-corp"
VIX_WORK_ACCOUNT="vixwork"
EOF
mkdir -p "$HOME/vix-corp/repo"
out="$(cd "$HOME/vix-corp/repo" && "$VIX_BIN" claude vix-task)"
echo "$out" | grep -qxF "ARGS=add --attach . -t vix-task -c claude --account vixwork --auto-mode " || fail "vix config.env override failed: $out"

# 7. vix token reads web-default-token and prints tailscale URL
mkdir -p "$XDG_DATA_HOME/agent-deck"
printf 'tok-test-123\n' > "$XDG_DATA_HOME/agent-deck/web-default-token"
out="$("$VIX_BIN" token)"
echo "$out" | grep -qxF "URL:   https://testbox.tailnet.ts.net/" || fail "vix token URL missing: $out"
echo "$out" | grep -qxF "Token: tok-test-123" || fail "vix token value missing: $out"

# 8. vix verify runs ./checks/run.sh from git repo root (even from a subdir) and propagates exit code
FAKE_REPO="$TMP/fake-repo"
mkdir -p "$FAKE_REPO/checks" "$FAKE_REPO/sub/dir"
git -C "$FAKE_REPO" init -q
cat > "$FAKE_REPO/checks/run.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "VERIFY_RAN_OK:$*"
exit "${FAKE_VERIFY_RC:-0}"
EOF
chmod +x "$FAKE_REPO/checks/run.sh"

out="$(cd "$FAKE_REPO/sub/dir" && "$VIX_BIN" verify --fast)"
assert_eq "$out" "VERIFY_RAN_OK:--fast" "vix verify should invoke repo root checks/run.sh with args"

if (cd "$FAKE_REPO" && FAKE_VERIFY_RC=7 "$VIX_BIN" verify >/dev/null 2>&1); then
    fail "vix verify must propagate non-zero exit status"
fi

# 9. vix verify fails closed when a repo has no checks/run.sh
NO_CHECKS="$TMP/no-checks"
mkdir -p "$NO_CHECKS"
git -C "$NO_CHECKS" init -q
if (cd "$NO_CHECKS" && "$VIX_BIN" verify >/dev/null 2>&1); then
    fail "vix verify must fail closed when checks/run.sh is absent"
fi

# 10. vix --version resolves VERSION even when called via a symlink
ln -s "$VIX_BIN" "$STUB_BIN/vix-link"
want_ver="vix $(tr -d '[:space:]' < "$REPO_DIR/VERSION")"
got_ver="$("$STUB_BIN/vix-link" --version)"
assert_eq "$got_ver" "$want_ver" "vix --version through symlink should match VERSION"

# 11. vix hub-token reads ~/.config/vix/hub.env (and auto-discovers same-user hub when absent)
cat > "$STUB_BIN/ssh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${SSH_FAIL:-0}" = "1" ]; then
    exit 255
fi
if [ -n "${EXPECT_SSH_TARGET:-}" ]; then
    case "$*" in
        *"$EXPECT_SSH_TARGET"*) ;;
        *) echo "unexpected ssh target: $*" >&2; exit 2 ;;
    esac
fi
printf 'hub-tok-xyz\n'
EOF
chmod +x "$STUB_BIN/ssh"

printf 'HUB_SSH=hubuser@hub-saved.tailnet.ts.net\n' > "$XDG_CONFIG_HOME/vix/hub.env"
out="$(EXPECT_SSH_TARGET="hubuser@hub-saved.tailnet.ts.net" "$VIX_BIN" hub-token)"
echo "$out" | grep -qxF "URL:   https://hub-saved.tailnet.ts.net/" || fail "vix hub-token URL mismatch: $out"
echo "$out" | grep -qxF "Token: hub-tok-xyz" || fail "vix hub-token value mismatch: $out"

# Propagates SSH failure cleanly
if SSH_FAIL=1 "$VIX_BIN" hub-token >/dev/null 2>&1; then
    fail "vix hub-token must fail when ssh fails"
fi

# Auto-discovery fallback when hub.env is absent (same Tailscale UserID only!)
rm -f "$XDG_CONFIG_HOME/vix/hub.env" "$XDG_CONFIG_HOME/agent-ctl/hub.env"
cat > "$STUB_BIN/tailscale" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo '{"Self":{"UserID":42,"DNSName":"testbox.tailnet.ts.net."},"Peer":{"p1":{"UserID":42,"HostName":"agent-deck-hub","DNSName":"agent-deck-hub.tailnet.ts.net."}}}'
EOF
chmod +x "$STUB_BIN/tailscale"
out="$(EXPECT_SSH_TARGET="@agent-deck-hub.tailnet.ts.net" "$VIX_BIN" hub-token)"
echo "$out" | grep -qxF "URL:   https://agent-deck-hub.tailnet.ts.net/" || fail "vix hub-token auto-discovery URL mismatch: $out"
echo "$out" | grep -qxF "Token: hub-tok-xyz" || fail "vix hub-token auto-discovery token mismatch: $out"

# Rejects peer owned by a different Tailscale user (shared tailnet protection)
cat > "$STUB_BIN/tailscale" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo '{"Self":{"UserID":42,"DNSName":"testbox.tailnet.ts.net."},"Peer":{"p1":{"UserID":99,"HostName":"agent-deck-hub","DNSName":"other-hub.tailnet.ts.net."}}}'
EOF
chmod +x "$STUB_BIN/tailscale"
if "$VIX_BIN" hub-token >/dev/null 2>&1; then
    fail "vix hub-token must not auto-discover another user's hub peer"
fi

# 12. bin/claude-work honors CLAUDE_WORK_CONFIG_DIR from ~/.config/vix/config.env
cat > "$XDG_CONFIG_HOME/vix/config.env" <<EOF
CLAUDE_WORK_CONFIG_DIR="$HOME/custom-work-cfg"
EOF
cat > "$STUB_BIN/fake-claude" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'CFG=%s\n' "${CLAUDE_CONFIG_DIR:-}"
EOF
chmod +x "$STUB_BIN/fake-claude"
out="$(CLAUDE_BIN="$STUB_BIN/fake-claude" "$REPO_DIR/bin/claude-work")"
assert_eq "$out" "CFG=$HOME/custom-work-cfg" "bin/claude-work should load CLAUDE_WORK_CONFIG_DIR from config.env"
