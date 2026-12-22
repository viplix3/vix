#!/usr/bin/env bash
# TDD tests for bin/vix launcher, profile isolation, token lookup, and `vix verify`.
set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
VIX_BIN="$REPO_DIR/bin/vix"

# Isolate from caller environment overrides
unset VIX_AUTO_PROFILE_DIR VIX_AUTO_PROFILE \
      AGENT_CTL_WORK_DIR AGENT_CTL_WORK_ACCOUNT \
      VIX_HUB_SSH VIX_HUB_USER AGENT_CTL_HUB_SSH HUB_SSH \
      CLAUDE_WORK_CONFIG_DIR CLAUDE_CONFIG_DIR CLAUDE_SECURESTORAGE_CONFIG_DIR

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
if [ -n "${FAKE_SESSIONS:-}" ] && [ "$*" = "list --json" ]; then
    printf '%s\n' "$FAKE_SESSIONS"
    exit "${FAKE_LIST_RC:-0}"
fi
printf 'ENV_CLAUDE_CONFIG_DIR=%s\n' "${CLAUDE_CONFIG_DIR-<unset>}"
printf 'ENV_CLAUDE_SECURESTORAGE_CONFIG_DIR=%s\n' "${CLAUDE_SECURESTORAGE_CONFIG_DIR-<unset>}"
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
grep -qxF "ARGS=add --attach . -t my-task -c antigravity " <<<"$out" || fail "vix agy args: $out"

# 2. vix agy --bg <title> -> launch . -t <title> -c antigravity
out="$(cd "$HOME/personal/proj" && "$VIX_BIN" agy --bg bg-task -g ml)"
grep -qxF "ARGS=launch . -t bg-task -c antigravity -g ml " <<<"$out" || fail "vix agy --bg args: $out"

# 3. vix claude inside default auto-profile dir (~/dev/work) -> --account work --auto-mode
out="$(cd "$HOME/dev/work/proj" && "$VIX_BIN" claude work-task)"
grep -qxF "ARGS=add --attach . -t work-task -c claude --account work --auto-mode " <<<"$out" || fail "vix claude in work dir: $out"

# 4. vix claude outside default auto-profile dir -> unsets CLAUDE_CONFIG_DIR, default profile
out="$(cd "$HOME/personal/proj" && CLAUDE_CONFIG_DIR=/should/clear "$VIX_BIN" claude oss-task)"
grep -qxF "ENV_CLAUDE_CONFIG_DIR=<unset>" <<<"$out" || fail "vix claude outside work dir did not unset CLAUDE_CONFIG_DIR: $out"
grep -qxF "ARGS=add --attach . -t oss-task -c claude --auto-mode " <<<"$out" || fail "vix claude outside work dir args: $out"

# 4b. Sibling directory (~/dev/workshop) must NOT match ~/dev/work; symlink INTO ~/dev/work MUST match work
mkdir -p "$HOME/dev/workshop"
out="$(cd "$HOME/dev/workshop" && "$VIX_BIN" claude sibling-task)"
grep -qxF "ARGS=add --attach . -t sibling-task -c claude --auto-mode " <<<"$out" || fail "sibling dir false-matched work profile: $out"

ln -s "$HOME/dev/work/proj" "$HOME/personal/work-link"
out="$(cd "$HOME/personal/work-link" && "$VIX_BIN" claude symlink-work)"
grep -qxF "ARGS=add --attach . -t symlink-work -c claude --account work --auto-mode " <<<"$out" || fail "symlink into work dir escaped to personal profile: $out"

# 5. Legacy ~/.config/agent-ctl/config.env fallback sets custom work dir/account
mkdir -p "$XDG_CONFIG_HOME/agent-ctl"
cat > "$XDG_CONFIG_HOME/agent-ctl/config.env" <<EOF
AGENT_CTL_WORK_DIR="$HOME/custom-corp"
AGENT_CTL_WORK_ACCOUNT="corp"
EOF
mkdir -p "$HOME/custom-corp/repo"
out="$(cd "$HOME/custom-corp/repo" && "$VIX_BIN" claude corp-task)"
grep -qxF "ARGS=add --attach . -t corp-task -c claude --account corp --auto-mode " <<<"$out" || fail "legacy config.env fallback failed: $out"

# 6. Removed VIX_WORK_DIR / VIX_WORK_ACCOUNT names are ignored (no longer supported)
mkdir -p "$XDG_CONFIG_HOME/vix" "$HOME/vix-corp/repo"
out="$(cd "$HOME/vix-corp/repo" && VIX_WORK_DIR="$HOME/vix-corp" VIX_WORK_ACCOUNT="vixwork" "$VIX_BIN" claude vix-task)"
grep -qxF "ARGS=add --attach . -t vix-task -c claude --auto-mode " <<<"$out" || fail "removed VIX_WORK_DIR must be ignored: $out"
out="$(cd "$HOME/custom-corp/repo" && VIX_WORK_ACCOUNT="vixwork" "$VIX_BIN" claude vix-acct)"
grep -qxF "ARGS=add --attach . -t vix-acct -c claude --account corp --auto-mode " <<<"$out" || fail "removed VIX_WORK_ACCOUNT must be ignored: $out"

# 6b. Generic VIX_AUTO_PROFILE_DIR / VIX_AUTO_PROFILE in ~/.config/vix/config.env win over legacy config.env, with the same path guards
assert_line() {
    grep -qxF -- "$2" <<<"$1" || fail "$3 (want line: '$2', got: $1)"
}
assert_env_cleared() {
    assert_line "$1" "ENV_CLAUDE_CONFIG_DIR=<unset>" "$2"
    assert_line "$1" "ENV_CLAUDE_SECURESTORAGE_CONFIG_DIR=<unset>" "$2"
}
cat > "$XDG_CONFIG_HOME/vix/config.env" <<EOF
VIX_AUTO_PROFILE_DIR="$HOME/auto"
VIX_AUTO_PROFILE="team"
EOF
mkdir -p "$HOME/auto/repo" "$HOME/automatic"
ln -s "$HOME/auto/repo" "$HOME/personal/auto-link"
export CLAUDE_CONFIG_DIR=/should/clear CLAUDE_SECURESTORAGE_CONFIG_DIR=/should/clear
for d in "$HOME/auto" "$HOME/auto/repo" "$HOME/personal/auto-link"; do
    out="$(cd "$d" && "$VIX_BIN" claude t)"
    assert_line "$out" "ARGS=add --attach . -t t -c claude --account team --auto-mode " "auto profile in $d"
    assert_env_cleared "$out" "auto-routed profile must not inherit another profile's config dir"
done
for d in "$HOME/automatic" "$HOME/vix-corp/repo" "$HOME/personal/proj"; do
    out="$(cd "$d" && "$VIX_BIN" claude t)"
    assert_line "$out" "ARGS=add --attach . -t t -c claude --auto-mode " "no auto profile in $d"
    assert_env_cleared "$out" "outside the auto-profile dir"
done

# 6c. Every -p/--profile/--account spelling selects the profile for every tool, even inside the auto dir
cd "$HOME/auto/repo"
for flag in "-p alt" "--profile alt" "-p=alt" "--profile=alt" "--account alt" "--account=alt"; do
    # shellcheck disable=SC2086
    out="$("$VIX_BIN" agy $flag -g ml t)"
    assert_line "$out" "ARGS=add --attach . -t t -c antigravity --account alt -g ml " "vix agy $flag"
    # shellcheck disable=SC2086
    out="$("$VIX_BIN" codex $flag -g ml t)"
    assert_line "$out" "ARGS=add --attach . -t t -c codex --account alt -g ml " "vix codex $flag"
    # shellcheck disable=SC2086
    out="$("$VIX_BIN" claude $flag -g ml t)"
    assert_line "$out" "ARGS=add --attach . -t t -c claude --auto-mode --account alt -g ml " "vix claude $flag"
    assert_env_cleared "$out" "vix claude $flag"
done
out="$("$VIX_BIN" agy --parent abc t)"
assert_line "$out" "ARGS=add --attach . -t t -c antigravity --parent abc " "--parent still passes through"
out="$("$VIX_BIN" claude --bg -p alt --trust-folder --parent abc -w feat/slice -b -t vix-slice -m task)"
assert_line "$out" "ARGS=launch . -c claude --auto-mode --account alt --trust-folder --parent abc -w feat/slice -b -t vix-slice -m task " "vix claude --bg forwards --parent and worktree flags"
for bad in "-p" "-p=" "--profile=" "--account="; do
    if out="$("$VIX_BIN" claude "$bad" 2>&1)"; then fail "vix claude $bad must require a value: $out"; fi
    case "$out" in *"requires a value"*) ;; *) fail "vix claude $bad error message: $out" ;; esac
done
unset CLAUDE_CONFIG_DIR CLAUDE_SECURESTORAGE_CONFIG_DIR

# 6d. vix <tool> ls|list filters by tool, renders a table, and never creates a session
export FAKE_SESSIONS='[
  {"title":"agy one","status":"running","group":"ml","account":"alt","path":"/p/one","tool":"antigravity"},
  {"title":"claude-one","status":"waiting","group":"","account":"","path":"/p/two","tool":"claude"}]'
for cmd in "agy ls" "antigravity list"; do
    # shellcheck disable=SC2086
    out="$("$VIX_BIN" $cmd)"
    assert_eq "$(printf '%s\n' "$out" | sed 's/  */ /g')" "TITLE STATUS GROUP ACCOUNT PATH
agy one running ml alt /p/one" "vix $cmd table"
done
out="$("$VIX_BIN" claude ls)"
assert_eq "$(printf '%s\n' "$out" | sed 's/  */ /g')" "TITLE STATUS GROUP ACCOUNT PATH
claude-one waiting - - /p/two" "vix claude ls table marks empty fields"
assert_eq "$("$VIX_BIN" agy list --json | jq -c 'map(.title)')" '["agy one"]' "vix agy list --json"
assert_eq "$("$VIX_BIN" codex ls)" "(no codex sessions)" "vix codex ls empty"
assert_eq "$("$VIX_BIN" codex ls --json | jq -c .)" "[]" "vix codex ls --json empty"
if out="$("$VIX_BIN" agy ls --bogus 2>&1)"; then fail "vix agy ls must reject unknown flags: $out"; fi
case "$out" in *"Unknown option: --bogus"*) ;; *) fail "vix agy ls --bogus message: $out" ;; esac
if FAKE_LIST_RC=3 "$VIX_BIN" agy ls >/dev/null 2>&1; then fail "vix agy ls must fail when agent-deck list fails"; fi
unset FAKE_SESSIONS

# 6e. vix <tool> attach|rm|remove forward to agent-deck
assert_line "$("$VIX_BIN" agy attach my-sess)" "ARGS=session attach my-sess " "vix agy attach"
assert_line "$("$VIX_BIN" agy rm my-sess)" "ARGS=remove my-sess " "vix agy rm"
assert_line "$("$VIX_BIN" codex remove --force my-sess)" "ARGS=remove --force my-sess " "vix codex remove"

# 6f. A subcommand after flags errors out instead of creating a session named after it; -t still allows it
for word in ls list attach rm remove; do
    if out="$("$VIX_BIN" claude -p alt "$word" 2>&1)"; then fail "vix claude -p alt $word must not start a session: $out"; fi
    case "$out" in *"must come right after"*) ;; *) fail "vix claude -p alt $word message: $out" ;; esac
done
assert_line "$("$VIX_BIN" agy -t ls)" "ARGS=add --attach . -c antigravity -t ls " "explicit -t ls"

# 6g. Help is generic; work/personal are no longer launcher subcommands
for h in -h --help help; do
    out="$("$VIX_BIN" "$h")" || fail "vix $h must succeed"
    case "$out" in *"Usage:"*"--profile"*) ;; *) fail "vix $h usage missing: $out" ;; esac
    case "$out" in *"vix work"*|*"vix personal"*) fail "vix $h mentions removed subcommands: $out" ;; esac
done
assert_line "$("$VIX_BIN" work x)" "ARGS=work x " "vix work is a plain passthrough"
assert_line "$("$VIX_BIN" personal x)" "ARGS=personal x " "vix personal is a plain passthrough"
cd "$REPO_DIR"

# 7. vix token reads web-default-token and prints tailscale URL
mkdir -p "$XDG_DATA_HOME/agent-deck"
printf 'tok-test-123\n' > "$XDG_DATA_HOME/agent-deck/web-default-token"
out="$("$VIX_BIN" token)"
grep -qxF "URL:   https://testbox.tailnet.ts.net/" <<<"$out" || fail "vix token URL missing: $out"
grep -qxF "Token: tok-test-123" <<<"$out" || fail "vix token value missing: $out"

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
grep -qxF "URL:   https://hub-saved.tailnet.ts.net/" <<<"$out" || fail "vix hub-token URL mismatch: $out"
grep -qxF "Token: hub-tok-xyz" <<<"$out" || fail "vix hub-token value mismatch: $out"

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
grep -qxF "URL:   https://agent-deck-hub.tailnet.ts.net/" <<<"$out" || fail "vix hub-token auto-discovery URL mismatch: $out"
grep -qxF "Token: hub-tok-xyz" <<<"$out" || fail "vix hub-token auto-discovery token mismatch: $out"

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
