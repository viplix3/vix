#!/usr/bin/env bash
# TDD tests for join-hub.sh auto-discovery & hub.env persistence, pull-only sync.sh,
# and bootstrap.sh verified release installation.
set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

# Isolate tests from any caller environment overrides
unset HUB_SSH HUB_URL HUB_PUBKEY VIX_HUB_SSH VIX_HUB_PUBKEY VIX_HUB_USER \
      AGENT_CTL_HUB_SSH AGENT_CTL_HUB_PUBKEY GCP_PROJECT GCP_ZONE GCP_VM_NAME \
      CLAUDE_WORK_CONFIG_DIR CLAUDE_CONFIG_DIR VIX_AUTO_PROFILE_DIR VIX_AUTO_PROFILE \
      AGENT_CTL_WORK_DIR AGENT_CTL_WORK_ACCOUNT

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "ASSERT FAILED: $*" >&2; exit 1; }

# --- 1. join-hub.sh auto-discovery + hub.env persistence + token guidance ---
STUB_BIN="$TMP/bin"
mkdir -p "$STUB_BIN"

cat > "$STUB_BIN/tailscale" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${TS_MODE:-single}" in
    none)
        echo '{"Self":{"UserID":42,"DNSName":"laptop.tailnet.ts.net."},"Peer":{}}'
        ;;
    foreign)
        echo '{"Self":{"UserID":42,"DNSName":"laptop.tailnet.ts.net."},"Peer":{"p1":{"UserID":99,"HostName":"agent-deck-hub","DNSName":"foreign-hub.tailnet.ts.net."}}}'
        ;;
    *)
        echo '{"Self":{"UserID":42,"DNSName":"laptop.tailnet.ts.net."},"Peer":{"p1":{"UserID":42,"HostName":"agent-deck-hub","DNSName":"agent-deck-hub.tailnet.ts.net."}}}'
        ;;
esac
EOF
cat > "$STUB_BIN/ssh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
# SSH_MODE=denied: the hub rejects this machine's login (ssh exits 255).
# SSH_MODE=check: the hub's login back into this machine waits on a Tailscale SSH check.
# SSH_MODE=check-approve: like a person, approve the check only once its link has
#   reached the terminal (join-hub's stderr, captured in $STUB_ERRLOG).
# SSH_MODE=check-approve-fail: the same, but agent-deck is then missing (exit 1).
# STUB_RUN_REMOTE=1: run the registration script locally instead of faking it.
case "$*" in
    *"' version"*)
        case "${SSH_MODE:-}" in check|check-approve|check-approve-fail)
            echo "# Tailscale SSH requires an additional check." >&2
            echo "# To authenticate, visit: https://login.tailscale.com/a/test" >&2
            if [ "$SSH_MODE" != check ]; then
                for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
                    if [ -n "${STUB_ERRLOG:-}" ] && grep -qF "login.tailscale.com/a/test" "$STUB_ERRLOG" 2>/dev/null; then
                        [ "$SSH_MODE" = check-approve ] || exit 1
                        echo "Agent Deck v0.0.0-test"
                        exit 0
                    fi
                    sleep 0.25
                done
            fi
            exit 255
            ;;
        esac
        echo "Agent Deck v0.0.0-test"
        exit 0
        ;;
esac
if [ "${SSH_MODE:-}" = denied ]; then
    case "$*" in *"bash -s"*) cat >/dev/null ;; esac
    echo "hub: Permission denied (publickey)." >&2
    exit 255
fi
case "$*" in
    *"new-hub.tailnet.ts.net"*"cat ~/.ssh/id_ed25519.pub"*)
        echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINEWHUBKEY newhub@test"
        ;;
    *"cat ~/.ssh/id_ed25519.pub"*)
        echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITESTHUBKEY hub@test"
        ;;
    *"bash -s"*)
        if [ "${STUB_RUN_REMOTE:-}" = 1 ]; then
            while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do shift; done
            [ "$#" -gt 0 ] || { echo "stub ssh: no -- before the registration arguments" >&2; exit 1; }
            exec bash -s "$@"
        fi
        cat >/dev/null
        echo "registered remote"
        ;;
    *)
        echo "unexpected ssh invocation: $*" >&2
        exit 1
        ;;
esac
EOF
chmod +x "$STUB_BIN/tailscale" "$STUB_BIN/ssh"

HOME_JOIN="$TMP/home-join"
mkdir -p "$HOME_JOIN/.ssh"
# Pre-seed authorized_keys WITHOUT trailing newline to test safe newline handling
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEXISTINGKEY existing@test' > "$HOME_JOIN/.ssh/authorized_keys"
out="$(HOME="$HOME_JOIN" XDG_CONFIG_HOME="$HOME_JOIN/.config" PATH="$STUB_BIN:$PATH" \
    "$REPO_DIR/join-hub.sh")"

grep -qxF "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEXISTINGKEY existing@test" "$HOME_JOIN/.ssh/authorized_keys" \
    || fail "join-hub.sh corrupted existing authorized_keys line without trailing newline"
grep -qxF "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITESTHUBKEY hub@test" "$HOME_JOIN/.ssh/authorized_keys" \
    || fail "join-hub.sh did not authorize hub pubkey"
[ -f "$HOME_JOIN/.config/vix/hub.env" ] || fail "join-hub.sh did not persist ~/.config/vix/hub.env"
grep -qF 'HUB_URL=https://agent-deck-hub.tailnet.ts.net/' "$HOME_JOIN/.config/vix/hub.env" \
    || fail "persisted hub.env missing HUB_URL"
grep -qF "vix hub-token" <<<"$out" || fail "join-hub.sh output missing vix hub-token hint"
grep -qF "vix token" <<<"$out" || fail "join-hub.sh output missing vix token hint"

# Switching to a DIFFERENT --hub must clear stale HUB_PUBKEY and GCP_* from old hub.env
cat > "$HOME_JOIN/.config/vix/hub.env" <<'EOF'
GCP_PROJECT="old-proj"
GCP_ZONE="us-central1-a"
GCP_VM_NAME="old-vm"
HUB_SSH="old@old-hub.tailnet.ts.net"
HUB_PUBKEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOLDKEY old@test"
EOF
HOME="$HOME_JOIN" XDG_CONFIG_HOME="$HOME_JOIN/.config" PATH="$STUB_BIN:$PATH" \
    "$REPO_DIR/join-hub.sh" --hub "admin@new-hub.tailnet.ts.net" >/dev/null
grep -qxF "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINEWHUBKEY newhub@test" "$HOME_JOIN/.ssh/authorized_keys" \
    || fail "join-hub.sh --hub reused stale HUB_PUBKEY instead of fetching new hub's key"
if grep -qF "old-proj" "$HOME_JOIN/.config/vix/hub.env"; then
    fail "join-hub.sh --hub kept stale GCP_PROJECT from previous hub.env"
fi

# Rejects foreign user's hub peer on shared tailnet
HOME_NOHUB="$TMP/home-nohub"
mkdir -p "$HOME_NOHUB"
if HOME="$HOME_NOHUB" XDG_CONFIG_HOME="$HOME_NOHUB/.config" PATH="$STUB_BIN:$PATH" TS_MODE=foreign \
    "$REPO_DIR/join-hub.sh" >/dev/null 2>&1; then
    fail "join-hub.sh must reject foreign user's agent-deck-hub peer"
fi
if HOME="$HOME_NOHUB" XDG_CONFIG_HOME="$HOME_NOHUB/.config" PATH="$STUB_BIN:$PATH" TS_MODE=none \
    "$REPO_DIR/join-hub.sh" >/dev/null 2>&1; then
    fail "join-hub.sh must fail when no hub is configured or discoverable"
fi
# Rejects unsafe remote machine name with metacharacters OR newlines
if HOME="$HOME_JOIN" XDG_CONFIG_HOME="$HOME_JOIN/.config" PATH="$STUB_BIN:$PATH" \
    "$REPO_DIR/join-hub.sh" 'bad;name' >/dev/null 2>&1; then
    fail "join-hub.sh must reject machine names with shell metacharacters"
fi
if HOME="$HOME_JOIN" XDG_CONFIG_HOME="$HOME_JOIN/.config" PATH="$STUB_BIN:$PATH" \
    "$REPO_DIR/join-hub.sh" $'good\n;injected' >/dev/null 2>&1; then
    fail "join-hub.sh must reject machine names containing newlines"
fi

# Legacy hub.env must NOT leak stale GCP_* when current ~/.config/vix/hub.env already exists
mkdir -p "$HOME_JOIN/.config/agent-ctl"
cat > "$HOME_JOIN/.config/agent-ctl/hub.env" <<'EOF'
GCP_PROJECT="stale-legacy-proj"
GCP_ZONE="us-east1-b"
GCP_VM_NAME="stale-legacy-vm"
HUB_SSH="old@stale-legacy.tailnet.ts.net"
EOF
HOME="$HOME_JOIN" XDG_CONFIG_HOME="$HOME_JOIN/.config" PATH="$STUB_BIN:$PATH" \
    "$REPO_DIR/join-hub.sh" >/dev/null
if grep -qF "stale-legacy-proj" "$HOME_JOIN/.config/vix/hub.env"; then
    fail "join-hub.sh leaked GCP_PROJECT from legacy hub.env when current hub.env exists"
fi

# A rejected hub login says how to name the hub user, which can differ from this machine's.
HOME_DENIED="$TMP/home-denied"
mkdir -p "$HOME_DENIED"
rc=0
err="$(HOME="$HOME_DENIED" XDG_CONFIG_HOME="$HOME_DENIED/.config" PATH="$STUB_BIN:$PATH" SSH_MODE=denied \
    "$REPO_DIR/join-hub.sh" 2>&1 >/dev/null)" || rc=$?
[ "$rc" -ne 0 ] || fail "join-hub.sh must fail when the hub rejects the login"
grep -qF -- "--hub <hub-user>@agent-deck-hub.tailnet.ts.net" <<<"$err" \
    || fail "rejected hub key fetch lacks the --hub hint: $err"
grep -qF "VIX_HUB_USER" <<<"$err" || fail "rejected hub key fetch lacks the VIX_HUB_USER hint: $err"
# Same hint when the hub key is already known and only the registration login is rejected.
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITESTHUBKEY hub@test\n' > "$TMP/hub.pub"
rc=0
err="$(HOME="$HOME_DENIED" XDG_CONFIG_HOME="$HOME_DENIED/.config" PATH="$STUB_BIN:$PATH" SSH_MODE=denied \
    "$REPO_DIR/join-hub.sh" --pubkey "$TMP/hub.pub" 2>&1 >/dev/null)" || rc=$?
[ "$rc" -ne 0 ] || fail "join-hub.sh must fail when the hub rejects the registration login"
grep -qF -- "--hub <hub-user>@agent-deck-hub.tailnet.ts.net" <<<"$err" \
    || fail "rejected registration login lacks the --hub hint: $err"
[ ! -f "$HOME_DENIED/.config/vix/hub.env" ] || fail "join-hub.sh saved hub.env after a rejected login"
# VIX_HUB_USER only shapes an auto-discovered address, so an explicit --hub gets only the --hub advice.
rc=0
err="$(HOME="$HOME_DENIED" XDG_CONFIG_HOME="$HOME_DENIED/.config" PATH="$STUB_BIN:$PATH" SSH_MODE=denied \
    "$REPO_DIR/join-hub.sh" --hub wrong@agent-deck-hub.tailnet.ts.net 2>&1 >/dev/null)" || rc=$?
[ "$rc" -ne 0 ] || fail "join-hub.sh must fail when the hub rejects an explicit --hub login"
grep -qF -- "--hub <hub-user>@agent-deck-hub.tailnet.ts.net" <<<"$err" \
    || fail "rejected explicit --hub login lacks the --hub hint: $err"
if grep -qF "VIX_HUB_USER" <<<"$err"; then
    fail "rejected explicit --hub login suggests VIX_HUB_USER, which does not change that address: $err"
fi

# The registration script itself: the hub's login back into this machine must not need a
# Tailscale SSH browser check, because the hub polls unattended and would show it as stale.
HOME_REMOTE="$TMP/home-remote"
mkdir -p "$HOME_REMOTE/.local/bin"
cat > "$HOME_REMOTE/.local/bin/agent-deck" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$HOME/agent-deck.calls"
EOF
chmod +x "$HOME_REMOTE/.local/bin/agent-deck"
rc=0
err="$(HOME="$HOME_REMOTE" XDG_CONFIG_HOME="$HOME_REMOTE/.config" PATH="$STUB_BIN:$PATH" \
    STUB_RUN_REMOTE=1 SSH_MODE=check "$REPO_DIR/join-hub.sh" 2>&1 >/dev/null)" || rc=$?
[ "$rc" -eq 1 ] || fail "join-hub.sh must exit 1 (not a hub login failure) when the hub's login back needs a Tailscale SSH check, got $rc"
grep -qF "https://login.tailscale.com/a/test" <<<"$err" || fail "Tailscale SSH check failure hides the raw check output: $err"
if grep -qF "could not log in to the hub" <<<"$err"; then
    fail "a Tailscale SSH check on this machine was reported as a failed login to the hub: $err"
fi
grep -qF '"action": "accept"' <<<"$err" || fail "Tailscale SSH check failure lacks the accept-rule fix: $err"
grep -qF "autogroup:nonroot" <<<"$err" || fail "Tailscale SSH check failure lacks autogroup:nonroot: $err"
grep -qF "can only log in" <<<"$err" || fail "an unapproved Tailscale SSH check is not reported as one: $err"
if grep -qF "Warning:" <<<"$err" || grep -qF "could not run" <<<"$err"; then
    fail "an unapproved Tailscale SSH check is reported as an approved one: $err"
fi
if grep -q "^remote add" "$HOME_REMOTE/agent-deck.calls" 2>/dev/null; then
    fail "join-hub.sh registered the machine although the hub cannot log in to it"
fi
[ ! -f "$HOME_REMOTE/.config/vix/hub.env" ] || fail "join-hub.sh saved hub.env after a failed registration"
# The check link must reach the terminal while ssh waits, so it can be approved in time;
# an approved check still registers, with a warning that the hub loses access later.
errlog="$TMP/check-approve.err"
rc=0
HOME="$HOME_REMOTE" XDG_CONFIG_HOME="$HOME_REMOTE/.config" PATH="$STUB_BIN:$PATH" \
    STUB_RUN_REMOTE=1 SSH_MODE=check-approve STUB_ERRLOG="$errlog" \
    "$REPO_DIR/join-hub.sh" >/dev/null 2>"$errlog" || rc=$?
[ "$rc" -eq 0 ] || fail "the check link was not shown while ssh waited, so it could not be approved (rc=$rc): $(cat "$errlog")"
grep -q "^remote add laptop " "$HOME_REMOTE/agent-deck.calls" 2>/dev/null \
    || fail "an approved Tailscale SSH check did not register the machine"
grep -qF "stale" "$errlog" && grep -qF '"action": "accept"' "$errlog" \
    || fail "an approved Tailscale SSH check lacks the warning and accept-rule fix: $(cat "$errlog")"
# Approved, but agent-deck is missing there: say that, apart from the check-mode warning.
rm -f "$HOME_REMOTE/agent-deck.calls"
errlog="$TMP/check-approve-fail.err"
rc=0
HOME="$HOME_REMOTE" XDG_CONFIG_HOME="$HOME_REMOTE/.config" PATH="$STUB_BIN:$PATH" \
    STUB_RUN_REMOTE=1 SSH_MODE=check-approve-fail STUB_ERRLOG="$errlog" \
    "$REPO_DIR/join-hub.sh" >/dev/null 2>"$errlog" || rc=$?
[ "$rc" -eq 1 ] || fail "an approved check with agent-deck missing must exit 1, got $rc: $(cat "$errlog")"
grep -qF "could not run" "$errlog" || fail "an approved check with agent-deck missing does not name the failed command: $(cat "$errlog")"
grep -qF "Warning:" "$errlog" || fail "an approved check with agent-deck missing drops the check-mode warning: $(cat "$errlog")"
if grep -qF "can only log in" "$errlog"; then
    fail "an approved check with agent-deck missing is reported as an unapproved check: $(cat "$errlog")"
fi
if grep -q "^remote add" "$HOME_REMOTE/agent-deck.calls" 2>/dev/null; then
    fail "join-hub.sh registered the machine although agent-deck is missing there"
fi
rm -f "$HOME_REMOTE/agent-deck.calls"
err="$(HOME="$HOME_REMOTE" XDG_CONFIG_HOME="$HOME_REMOTE/.config" PATH="$STUB_BIN:$PATH" \
    STUB_RUN_REMOTE=1 "$REPO_DIR/join-hub.sh" 2>&1 >/dev/null)" \
    || fail "join-hub.sh registration script failed without a Tailscale SSH check: $err"
if grep -qF "Warning:" <<<"$err"; then
    fail "a registration without a Tailscale SSH check printed a warning: $err"
fi
grep -q "^remote add laptop " "$HOME_REMOTE/agent-deck.calls" 2>/dev/null \
    || fail "registration script did not add the remote: $(cat "$HOME_REMOTE/agent-deck.calls" 2>/dev/null)"

# --- 2. sync.sh is strictly pull-only on clean main ---
ORIGIN="$TMP/origin.git"
CLONE="$TMP/clone"
UPSTREAM_WORK="$TMP/upstream-work"
git init -q --bare -b main "$ORIGIN"
git clone -q "$ORIGIN" "$UPSTREAM_WORK"
git -C "$UPSTREAM_WORK" config user.name "Test"
git -C "$UPSTREAM_WORK" config user.email "test@example.com"
cp "$REPO_DIR/sync.sh" "$UPSTREAM_WORK/sync.sh"
cat > "$UPSTREAM_WORK/install.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
touch "$(dirname "$0")/.install-ran"
EOF
chmod +x "$UPSTREAM_WORK/sync.sh" "$UPSTREAM_WORK/install.sh"
git -C "$UPSTREAM_WORK" add sync.sh install.sh
git -C "$UPSTREAM_WORK" commit -q -m "chore: init"
git -C "$UPSTREAM_WORK" push -q -u origin main

git clone -q "$ORIGIN" "$CLONE"
git -C "$CLONE" config user.name "Test"
git -C "$CLONE" config user.email "test@example.com"

# Advance origin/main
echo "v2" > "$UPSTREAM_WORK/marker.txt"
git -C "$UPSTREAM_WORK" add marker.txt
git -C "$UPSTREAM_WORK" commit -q -m "feat: advance main"
git -C "$UPSTREAM_WORK" push -q origin main
WANT_SHA="$(git -C "$UPSTREAM_WORK" rev-parse HEAD)"

SYNC_STATE="$TMP/sync-state"
SYNC_RT="$TMP/sync-rt"
mkdir -p "$SYNC_STATE" "$SYNC_RT"

# Dirty working tree -> must NOT commit or push!
echo "dirty" > "$CLONE/local.txt"
XDG_STATE_HOME="$SYNC_STATE" XDG_RUNTIME_DIR="$SYNC_RT" "$CLONE/sync.sh"
[ "$(git -C "$CLONE" rev-parse HEAD)" != "$WANT_SHA" ] || fail "sync.sh pulled despite dirty tree"
[ -f "$CLONE/local.txt" ] && [ -n "$(git -C "$CLONE" status --porcelain)" ] || fail "sync.sh auto-committed dirty file!"
rm -f "$CLONE/local.txt"

# Feature branch -> must skip without touching main or pushing
git -C "$CLONE" checkout -q -b feat/wip
XDG_STATE_HOME="$SYNC_STATE" XDG_RUNTIME_DIR="$SYNC_RT" "$CLONE/sync.sh"
[ ! -f "$CLONE/.install-ran" ] || fail "sync.sh should skip on non-main branch"

# Clean main -> first install fails, second run retries and succeeds!
git -C "$CLONE" checkout -q main
touch "$SYNC_STATE/fail-once"
cat > "$UPSTREAM_WORK/install.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
dir="$(dirname "$0")"
if [ -f "${XDG_STATE_HOME}/fail-once" ]; then
    rm -f "${XDG_STATE_HOME}/fail-once"
    exit 1
fi
touch "$dir/.install-ran"
EOF
chmod +x "$UPSTREAM_WORK/install.sh"
git -C "$UPSTREAM_WORK" add install.sh
git -C "$UPSTREAM_WORK" commit -q -m "test: fail-once via state dir"
git -C "$UPSTREAM_WORK" push -q origin main
WANT_SHA="$(git -C "$UPSTREAM_WORK" rev-parse HEAD)"

XDG_STATE_HOME="$SYNC_STATE" XDG_RUNTIME_DIR="$SYNC_RT" "$CLONE/sync.sh"
[ "$(git -C "$CLONE" rev-parse HEAD)" = "$WANT_SHA" ] || fail "sync.sh failed to fast-forward clean main"
[ ! -f "$CLONE/.install-ran" ] || fail "first install should have simulated failure"
XDG_STATE_HOME="$SYNC_STATE" XDG_RUNTIME_DIR="$SYNC_RT" "$CLONE/sync.sh"
[ -f "$CLONE/.install-ran" ] || fail "sync.sh did not retry failed install.sh on next run"

# Local main ahead of origin/main -> merge --ff-only leaves HEAD unchanged; must NOT re-run install.sh
rm -f "$CLONE/.install-ran"
echo "local-ahead" > "$CLONE/ahead.txt"
git -C "$CLONE" add ahead.txt
git -C "$CLONE" commit -q -m "chore: local ahead commit"
# Update stamp to current HEAD so only a real pull would trigger install.sh
printf '%s\n' "$(git -C "$CLONE" rev-parse HEAD)" > "$SYNC_STATE/vix-sync.installed-sha"
XDG_STATE_HOME="$SYNC_STATE" XDG_RUNTIME_DIR="$SYNC_RT" "$CLONE/sync.sh"
[ ! -f "$CLONE/.install-ran" ] || fail "sync.sh re-ran install.sh when local main was ahead of origin"

# Non-git release dir nested INSIDE a parent git repo -> must skip (not sync parent repo!)
NESTED="$CLONE/nested-release"
mkdir -p "$NESTED"
cp "$REPO_DIR/sync.sh" "$NESTED/sync.sh"
cat > "$NESTED/install.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
touch "$(dirname "$0")/.nested-ran"
EOF
chmod +x "$NESTED/sync.sh" "$NESTED/install.sh"
XDG_STATE_HOME="$SYNC_STATE" XDG_RUNTIME_DIR="$SYNC_RT" "$NESTED/sync.sh"
[ ! -f "$NESTED/.nested-ran" ] || fail "sync.sh operated on enclosing git repo for nested release dir"
rm -rf "$NESTED"

# Non-git release dir -> skips cleanly with exit 0
NONGIT="$TMP/nongit"
mkdir -p "$NONGIT"
cp "$REPO_DIR/sync.sh" "$NONGIT/sync.sh"
chmod +x "$NONGIT/sync.sh"
XDG_STATE_HOME="$SYNC_STATE" XDG_RUNTIME_DIR="$SYNC_RT" "$NONGIT/sync.sh"

# Concurrent lock exclusion works under python3 fcntl.flock fallback (when flock is absent)
NOFLOCK_BIN="$TMP/noflock-bin"
mkdir -p "$NOFLOCK_BIN"
for tool in bash git date mkdir dirname cat python3; do
    tpath="$(command -v "$tool")"
    ln -s "$tpath" "$NOFLOCK_BIN/$tool"
done
LOCK_RT="$TMP/lock-rt"
LOCK_STATE="$TMP/lock-state"
mkdir -p "$LOCK_RT" "$LOCK_STATE"
python3 -c '
import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_CREAT | os.O_WRONLY, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
print("LOCKED", flush=True)
time.sleep(5)
' "$LOCK_RT/vix-sync.lock" > "$TMP/lock-ready.txt" &
LOCK_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
    [ -s "$TMP/lock-ready.txt" ] && break
    sleep 0.1
done
PATH="$NOFLOCK_BIN" XDG_STATE_HOME="$LOCK_STATE" XDG_RUNTIME_DIR="$LOCK_RT" "$NONGIT/sync.sh"
kill "$LOCK_PID" 2>/dev/null || true
wait "$LOCK_PID" 2>/dev/null || true
grep -qF "skip: sync lock held" "$LOCK_STATE/vix-sync.log" || fail "python3 fcntl.flock fallback did not skip while lock was held"

# --- 3. bootstrap.sh verified offline install + negative checks ---
mkdir -p "$TMP/rel/vix-v0.1.0" "$TMP/dist"
cat > "$TMP/rel/vix-v0.1.0/install.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'ARGS:%s\n' "$*" > "$(dirname "$0")/ran.txt"
EOF
chmod +x "$TMP/rel/vix-v0.1.0/install.sh"
tar -czf "$TMP/dist/vix-v0.1.0.tar.gz" -C "$TMP/rel" vix-v0.1.0
if command -v sha256sum >/dev/null 2>&1; then
    (cd "$TMP/dist" && sha256sum vix-v0.1.0.tar.gz > SHA256SUMS)
else
    (cd "$TMP/dist" && shasum -a 256 vix-v0.1.0.tar.gz > SHA256SUMS)
fi

VIX_RELEASE_BASE_URL="file://${TMP}/dist" \
    "$REPO_DIR/bootstrap.sh" --version 0.1.0 --dir "$TMP/boot-install/" --no-plugins >/dev/null
grep -qxF 'ARGS:--no-plugins' "$TMP/boot-install/ran.txt" || fail "bootstrap.sh did not pass args to install.sh"

printf 'corrupt' >> "$TMP/dist/vix-v0.1.0.tar.gz"
if VIX_RELEASE_BASE_URL="file://${TMP}/dist" \
    "$REPO_DIR/bootstrap.sh" --version 0.1.0 --dir "$TMP/boot-install" >/dev/null 2>&1; then
    fail "bootstrap.sh must reject tampered archive"
fi

# --- 4. hub/deploy-gcp.sh: explicit --name/--zone override saved hub.env & empty flags safe ---
cat > "$STUB_BIN/gcloud" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'GCLOUD:%s\n' "$*"
EOF
chmod +x "$STUB_BIN/gcloud"
HOME_GCP="$TMP/home-gcp"
mkdir -p "$HOME_GCP/.config/vix"
cat > "$HOME_GCP/.config/vix/hub.env" <<'EOF'
GCP_PROJECT="saved-proj"
GCP_ZONE="us-central1-a"
GCP_VM_NAME="saved-vm"
EOF
out="$(HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" PATH="$STUB_BIN:$PATH" \
    "$REPO_DIR/hub/deploy-gcp.sh" --destroy --name explicit-vm --zone us-west1-b)"
grep -qF "instances delete explicit-vm --project=saved-proj --zone=us-west1-b" <<<"$out" \
    || fail "deploy-gcp.sh let saved hub.env overwrite explicit --name/--zone: $out"
# Destroy matching legacy hub.env (while preserving non-matching current hub.env)
mkdir -p "$HOME_GCP/.config/agent-ctl"
cat > "$HOME_GCP/.config/agent-ctl/hub.env" <<'EOF'
GCP_PROJECT="saved-proj"
GCP_ZONE="us-west1-b"
GCP_VM_NAME="explicit-vm"
EOF
HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" PATH="$STUB_BIN:$PATH" \
    "$REPO_DIR/hub/deploy-gcp.sh" --destroy --name explicit-vm --zone us-west1-b >/dev/null
[ ! -f "$HOME_GCP/.config/agent-ctl/hub.env" ] || fail "deploy-gcp.sh did not remove matching legacy hub.env"
[ -f "$HOME_GCP/.config/vix/hub.env" ] || fail "deploy-gcp.sh removed unrelated current hub.env"

# 4b. hub/deploy-gcp.sh: --update-binary validates Linux x86-64 ELF binary (rejects missing, non-ELF, and arm64 ELF)
if HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" PATH="$STUB_BIN:$PATH" \
    "$REPO_DIR/hub/deploy-gcp.sh" --update-binary "$TMP/nonexistent-bin" >/dev/null 2>&1; then
    fail "deploy-gcp.sh --update-binary must reject missing binary"
fi
printf '#!/bin/sh\necho not-elf\n' > "$TMP/not-elf"
if HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" PATH="$STUB_BIN:$PATH" \
    "$REPO_DIR/hub/deploy-gcp.sh" --update-binary "$TMP/not-elf" >/dev/null 2>&1; then
    fail "deploy-gcp.sh --update-binary must reject non-ELF file"
fi
# Linux arm64 ELF64 header (e_machine = 0x00b7) must be rejected for amd64 GCP VM
printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000\267\000fake-arm64' > "$TMP/arm64-elf"
if HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" PATH="$STUB_BIN:$PATH" \
    "$REPO_DIR/hub/deploy-gcp.sh" --update-binary "$TMP/arm64-elf" >/dev/null 2>&1; then
    fail "deploy-gcp.sh --update-binary must reject arm64 ELF binary"
fi

# 4c. Fresh deploy with --binary rejects non-ELF and arm64 ELF before calling gcloud
for bad_bin in "$TMP/not-elf" "$TMP/arm64-elf"; do
    if HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" PATH="$STUB_BIN:$PATH" \
        "$REPO_DIR/hub/deploy-gcp.sh" --project test-p --binary "$bad_bin" >/dev/null 2>&1; then
        fail "deploy-gcp.sh --binary must reject $bad_bin"
    fi
done

# 4d. End-to-end execution of --update-binary, plain deploy, plain redeploy, and --binary deploy via executable gcloud stub
# Portable across Linux x86-64, Linux arm64, and macOS: both inputs carry a valid x86-64 ELF64 header
# for deploy-gcp.sh's local validation, and the gcloud scp stub installs runnable pass/fail shims on the fake VM.
GOOD_ELF="$TMP/good-agent-deck"
printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000\076\000good-amd64' > "$GOOD_ELF"
BAD_SMOKE_ELF="$TMP/bad-smoke-elf"
printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000\076\000corrupt-body' > "$BAD_SMOKE_ELF"

FAKE_VM_HOME="$TMP/fake-vm-home"
mkdir -p "$FAKE_VM_HOME/.config/agent-deck" "$FAKE_VM_HOME/.local/bin" "$FAKE_VM_HOME/.ssh"
printf '#!/usr/bin/env bash\necho existing-good-binary\n' > "$FAKE_VM_HOME/.local/bin/agent-deck"
chmod 755 "$FAKE_VM_HOME/.local/bin/agent-deck"
cat > "$FAKE_VM_HOME/.config/agent-deck/config.toml" <<'TOML'
[ web ]
phone_view = true
trusted_domains = [
["a.example"]
]

[remotes."my.pc"]
host = "u@my-pc.tailnet.ts.net"

[updates]
auto_install = true
auto_restart = true

[profiles.work.claude]
config_dir = "~/.claude-work"
TOML
EXEC_STUB="$TMP/exec-stub"
mkdir -p "$EXEC_STUB"
cat > "$EXEC_STUB/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "SYSTEMCTL $*" >> "$SC_LOG"
case "$*" in
    *"disable --now agent-deck-autoupdate.timer"*|*"stop agent-deck-autoupdate.service"*)
        if [ -f "${FAKE_VM_HOME:-}/.local/bin/agent-deck" ]; then
            bin_sig="$(tr '\n' ' ' < "$FAKE_VM_HOME/.local/bin/agent-deck")"
            echo "BIN_DURING_STOP $bin_sig" >> "$SC_LOG"
        fi
        ;;
esac
case "$*" in
    *"is-enabled agent-deck-autoupdate.timer"*) exit "${FAKE_TIMER_ENABLED_RC:-1}" ;;
    *"is-active agent-deck-autoupdate.timer"*) exit "${FAKE_TIMER_ACTIVE_RC:-3}" ;;
    *"is-active agent-deck-web.service"*)
        rc="${FAKE_WEB_ACTIVE_RC:-0}"
        if [ "$rc" -eq 0 ]; then
            echo "active"
        else
            echo "inactive"
        fi
        exit "$rc"
        ;;
    *"restart agent-deck-web.service"*)
        if [ -n "${FAIL_RESTART_ONCE_FILE:-}" ] && [ -f "$FAIL_RESTART_ONCE_FILE" ]; then
            rm -f "$FAIL_RESTART_ONCE_FILE"
            exit 1
        fi
        exit 0
        ;;
    *"enable agent-deck-autoupdate.timer"*|*"disable agent-deck-autoupdate.timer"*|*"start agent-deck-autoupdate.timer"*|*"stop agent-deck-autoupdate.timer"*)
        if [ "${FAKE_TIMER_RESTORE_FAIL:-0}" = "1" ]; then
            exit 1
        fi
        exit 0
        ;;
    *) exit 0 ;;
esac
EOF
cat > "$EXEC_STUB/sudo" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$EXEC_STUB/tailscale" <<'EOF'
#!/usr/bin/env bash
echo '{"Self":{"DNSName":"hub-test.tailnet.ts.net."}}'
EOF
cat > "$EXEC_STUB/gcloud" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "$1" = "compute" ] && [ "$2" = "scp" ]; then
    src="$3"
    dst="${4#*:}"
    echo "SCP_DST $dst" >> "$SC_LOG"
    if grep -qF 'corrupt-body' "$src"; then
        printf '#!/usr/bin/env bash\nexit 1\n' > "$FAKE_VM_HOME/$dst"
    else
        printf '#!/usr/bin/env bash\necho NEW_FORK_BIN\n' > "$FAKE_VM_HOME/$dst"
    fi
elif [ "$1" = "compute" ] && [ "$2" = "ssh" ]; then
    cmd=""
    for a in "$@"; do
        case "$a" in --command=*) cmd="${a#--command=}" ;; esac
    done
    HOME="$FAKE_VM_HOME" PATH="$STUB_DIR:$PATH" bash -c "$cmd"
elif [ "$1" = "compute" ] && [ "$2" = "instances" ] && [ "$3" = "describe" ]; then
    exit "${FAKE_DESCRIBE_RC:-0}"
elif [ "$1" = "compute" ] && [ "$2" = "instances" ] && [ "$3" = "create" ]; then
    echo "GCLOUD_CREATE $*" >> "$SC_LOG"
else
    exit 0
fi
EOF
chmod +x "$EXEC_STUB/systemctl" "$EXEC_STUB/sudo" "$EXEC_STUB/tailscale" "$EXEC_STUB/gcloud"
SC_LOG="$TMP/systemctl.log"

assert_no_staging_left() {
    local leftovers
    leftovers="$(find "$FAKE_VM_HOME/.local/bin" -maxdepth 1 -name '.agent-deck.new*' 2>/dev/null || true)"
    [ -z "$leftovers" ] || fail "leftover staging binary files found: $leftovers"
}

# (i) Corrupt x86-64 ELF failing --version smoke check must fail, leave existing binary untouched,
# and clean up its unique staging file!
: > "$SC_LOG"
if FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --update-binary "$BAD_SMOKE_ELF" >/dev/null 2>&1; then
    fail "deploy-gcp.sh --update-binary must abort when uploaded binary fails --version smoke check"
fi
grep -qF 'existing-good-binary' "$FAKE_VM_HOME/.local/bin/agent-deck" || fail "failed smoke check clobbered existing binary"
grep -qE '^SCP_DST \.local/bin/\.agent-deck\.new\.[0-9]+\.[0-9]+$' "$SC_LOG" \
    || fail "upload did not use unique staging path (.agent-deck.new.<pid>.<rand>): $(cat "$SC_LOG")"
assert_no_staging_left

# Also verify deploy --binary cleans up its unique staging file on smoke-check failure without mutating anything
: > "$SC_LOG"
if FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --project saved-proj --zone us-central1-a --name saved-vm --binary "$BAD_SMOKE_ELF" >/dev/null 2>&1; then
    fail "deploy-gcp.sh --binary must abort when uploaded binary fails --version smoke check"
fi
grep -qF 'existing-good-binary' "$FAKE_VM_HOME/.local/bin/agent-deck" || fail "deploy --binary failed smoke check clobbered existing binary"
assert_no_staging_left

# (ii) Valid --update-binary runs idempotently on spaced [ web ] header with nested ["a.example"] array,
# stops autoupdate timer AND service BEFORE swapping binary, uses flock lock, runs a single is-active check,
# cleans up staging file, and produces valid TOML without corrupting the array
: > "$SC_LOG"
FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --update-binary "$GOOD_ELF" >/dev/null
grep -qF "SYSTEMCTL --user disable --now agent-deck-autoupdate.timer" "$SC_LOG" || fail "autoupdate timer was not disabled"
grep -qF "SYSTEMCTL --user stop agent-deck-autoupdate.service" "$SC_LOG" || fail "autoupdate service was not stopped"
# Verify BOTH timer disable and service stop happened while the OLD binary was still in place (BEFORE swap!)
[ "$(grep -c 'BIN_DURING_STOP .*existing-good-binary' "$SC_LOG")" -eq 2 ] \
    || fail "autoupdate timer/service were not stopped BEFORE binary swap: $(cat "$SC_LOG")"
# Verify single is-active check on agent-deck-web.service (no duplicate post-cleanup check)
[ "$(grep -c '^SYSTEMCTL --user is-active agent-deck-web\.service$' "$SC_LOG")" -eq 1 ] \
    || fail "expected single is-active check for agent-deck-web.service: $(cat "$SC_LOG")"
[ -f "$FAKE_VM_HOME/.config/agent-deck/.deploy.lock" ] || fail "per-VM flock lock file was not created"
assert_no_staging_left
# Run a second time to prove idempotency
FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --update-binary "$GOOD_ELF" >/dev/null
[ -x "$FAKE_VM_HOME/.local/bin/agent-deck" ] || fail "remote binary not installed executable"
grep -qF 'NEW_FORK_BIN' "$FAKE_VM_HOME/.local/bin/agent-deck" || fail "new fork binary not installed"
cfg_vm="$FAKE_VM_HOME/.config/agent-deck/config.toml"
python3 -I -c '
import sys, tomllib
data = tomllib.loads(open(sys.argv[1], encoding="utf-8").read())
assert data["web"]["remote_control"] is True, data
assert data["web"]["trusted_domains"] == [["a.example"]], data
assert data["updates"]["auto_install"] is False, data
assert data["profiles"]["work"]["claude"]["config_dir"] == "~/.claude-work", data
' "$cfg_vm" || fail "hub config.toml failed TOML validation: $(cat "$cfg_vm")"
[ "$(grep -c '^remote_control = true$' "$cfg_vm")" -eq 1 ] || fail "expected exactly one remote_control = true: $(cat "$cfg_vm")"
[ "$(grep -c '^\[ *web *\]' "$cfg_vm")" -eq 1 ] || fail "spaced [ web ] header caused duplicate [web] table: $(cat "$cfg_vm")"
# Verify remote_control = true was placed inside [ web ], before [remotes."my.pc"] and NOT inside the array!
awk '/^trusted_domains = \[/ { in_arr=1; next } in_arr && /^\]/ { in_arr=0; next } in_arr && /remote_control/ { exit 1 }' "$cfg_vm" \
    || fail "set_toml_key inserted remote_control inside nested array: $(cat "$cfg_vm")"
awk '/^\[remotes\./ { in_rem=1; next } /^\[/ { in_rem=0 } in_rem && /remote_control/ { exit 1 }' "$cfg_vm" \
    || fail "set_toml_key inserted remote_control inside quoted [remotes.\"my.pc\"] table: $(cat "$cfg_vm")"
[ "$(grep -c '^auto_install = false$' "$cfg_vm")" -eq 1 ] || fail "expected exactly one auto_install = false: $(cat "$cfg_vm")"
grep -qF 'config_dir = "~/.claude-work"' "$cfg_vm" || fail "unrelated profile section clobbered in hub config.toml"
case "$(ls -l "$cfg_vm")" in -rw-------*) ;; *) fail "hub config.toml must remain mode 600" ;; esac
grep -qF "SYSTEMCTL --user restart agent-deck-web.service" "$SC_LOG" || fail "web service was not restarted"

# (iii) Failing is-active after restart must fail --update-binary AND roll back binary, config.toml, AND timer state!
printf '#!/usr/bin/env bash\necho PREVIOUS_GOOD_BIN\n' > "$FAKE_VM_HOME/.local/bin/agent-deck"
chmod 755 "$FAKE_VM_HOME/.local/bin/agent-deck"
cat > "$cfg_vm" <<'TOML'
[web]
phone_view = true
remote_control = false

[updates]
auto_install = true
auto_restart = true
TOML
chmod 600 "$cfg_vm"
: > "$SC_LOG"
if FAKE_TIMER_ENABLED_RC=0 FAKE_WEB_ACTIVE_RC=3 FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --update-binary "$GOOD_ELF" >/dev/null 2>&1; then
    fail "deploy-gcp.sh --update-binary must fail when agent-deck-web.service is not active after restart"
fi
grep -qF 'PREVIOUS_GOOD_BIN' "$FAKE_VM_HOME/.local/bin/agent-deck" || fail "--update-binary did not roll back to previous binary after failed is-active"
grep -qxF 'remote_control = false' "$cfg_vm" || fail "--update-binary did not roll back config.toml remote_control after failed is-active: $(cat "$cfg_vm")"
grep -qxF 'auto_install = true' "$cfg_vm" || fail "--update-binary did not roll back config.toml auto_install after failed is-active: $(cat "$cfg_vm")"
# Enabled-but-stopped timer (ENABLED_RC=0, ACTIVE_RC=3) must be re-enabled WITHOUT starting it!
grep -qxF "SYSTEMCTL --user enable agent-deck-autoupdate.timer" "$SC_LOG" \
    || fail "--update-binary did not restore enabled-but-stopped timer via enable: $(cat "$SC_LOG")"
if grep -qE '^SYSTEMCTL --user (enable --now|start) agent-deck-autoupdate\.timer$' "$SC_LOG"; then
    fail "--update-binary started a previously stopped timer on rollback: $(cat "$SC_LOG")"
fi
assert_no_staging_left

# (iii-b) Non-zero restart exit status (EVEN when is-active returns 0 for old process!) must fail AND roll back binary, config.toml, AND active timer!
FAIL_RESTART_FLAG="$TMP/fail-restart-once"
: > "$FAIL_RESTART_FLAG"
: > "$SC_LOG"
if FAIL_RESTART_ONCE_FILE="$FAIL_RESTART_FLAG" FAKE_TIMER_ENABLED_RC=0 FAKE_TIMER_ACTIVE_RC=0 FAKE_WEB_ACTIVE_RC=0 FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --update-binary "$GOOD_ELF" >/dev/null 2>&1; then
    fail "deploy-gcp.sh --update-binary must fail when systemctl restart exits non-zero even if is-active returns 0"
fi
grep -qF 'PREVIOUS_GOOD_BIN' "$FAKE_VM_HOME/.local/bin/agent-deck" || fail "--update-binary did not roll back binary after restart failure"
grep -qxF 'remote_control = false' "$cfg_vm" || fail "--update-binary did not roll back config.toml after restart failure: $(cat "$cfg_vm")"
grep -qxF 'auto_install = true' "$cfg_vm" || fail "--update-binary did not roll back auto_install after restart failure: $(cat "$cfg_vm")"
grep -qxF "SYSTEMCTL --user enable agent-deck-autoupdate.timer" "$SC_LOG" \
    || fail "--update-binary did not re-enable active timer after restart failure: $(cat "$SC_LOG")"
grep -qxF "SYSTEMCTL --user start agent-deck-autoupdate.timer" "$SC_LOG" \
    || fail "--update-binary did not restart previously active timer after restart failure: $(cat "$SC_LOG")"
assert_no_staging_left

# (iii-c) Invalid TOML in config.toml must fail closed on --update-binary without replacing binary or mutating config.toml
printf '[web\nbroken = true\n' > "$cfg_vm"
chmod 600 "$cfg_vm"
cp "$cfg_vm" "$TMP/bad-cfg.orig"
: > "$SC_LOG"
if FAKE_TIMER_ENABLED_RC=0 FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --update-binary "$GOOD_ELF" >/dev/null 2>&1; then
    fail "deploy-gcp.sh --update-binary must fail closed on invalid config.toml"
fi
grep -qF 'PREVIOUS_GOOD_BIN' "$FAKE_VM_HOME/.local/bin/agent-deck" || fail "invalid config.toml replaced existing binary"
cmp -s "$TMP/bad-cfg.orig" "$cfg_vm" || fail "invalid config.toml was mutated instead of preserved: $(cat "$cfg_vm")"
grep -qxF "SYSTEMCTL --user enable agent-deck-autoupdate.timer" "$SC_LOG" || fail "invalid config.toml did not restore timer enablement"
assert_no_staging_left

# (iv) Plain redeploy against an existing fork/customized VM: preserves quoted ["web"] + "remote_control" = false +
# multiline array containing [true], preserves auto_install = false, preserves --stream-remotes=pc1,pc2 (ignoring comments),
# leaves unrelated concurrent upload files untouched, skips update timer install, and restarts service!
cat > "$cfg_vm" <<'TOML'
["web"]
phone_view = true
"remote_control" = false
matrix = [
  [true],
  ["a.example"]
]

['updates']
"auto_install" = false
auto_restart = true
TOML
mkdir -p "$FAKE_VM_HOME/.config/systemd/user"
cat > "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service" <<'UNIT'
[Unit]
Description=Hub --stream-remotes fake-desc
# --stream-remotes fake-comment

[Service]
# ExecStart=/bin/false --stream-remotes comment-exec
ExecStart=/home/u/.local/bin/agent-deck web --no-tui --phone-view --push --listen 127.0.0.1:8420 --allowed-host hub-test.tailnet.ts.net --stream-remotes=pc1,pc2
UNIT
printf 'other-concurrent-upload\n' > "$FAKE_VM_HOME/.local/bin/.agent-deck.new.99999.12345"
cat > "$FAKE_VM_HOME/.local/bin/agent-deck" <<'EOF'
#!/usr/bin/env bash
echo "AD_CALL $*" >> "$SC_LOG"
EOF
chmod 755 "$FAKE_VM_HOME/.local/bin/agent-deck"
: > "$SC_LOG"
FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --project saved-proj --zone us-central1-a --name saved-vm >/dev/null
grep -qF 'AD_CALL' "$FAKE_VM_HOME/.local/bin/agent-deck" || fail "plain redeploy clobbered good binary"
[ -f "$FAKE_VM_HOME/.local/bin/.agent-deck.new.99999.12345" ] \
    || fail "plain redeploy deleted unrelated concurrent upload staging file"
rm -f "$FAKE_VM_HOME/.local/bin/.agent-deck.new.99999.12345"
python3 -I -c '
import sys, tomllib
data = tomllib.loads(open(sys.argv[1], encoding="utf-8").read())
assert data["web"]["remote_control"] is False, data
assert data["web"]["matrix"] == [[True], ["a.example"]], data
assert data["updates"]["auto_install"] is False, data
' "$cfg_vm" || fail "plain redeploy corrupted quoted TOML or overwrote remote_control=false: $(cat "$cfg_vm")"
grep -qF -- '--stream-remotes pc1,pc2' "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service" \
    || fail "plain redeploy dropped --stream-remotes=pc1,pc2 from agent-deck-web.service: $(cat "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service")"
if grep -qE 'fake-comment|fake-desc|comment-exec' "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service"; then
    fail "plain redeploy picked up --stream-remotes from comment/non-ExecStart line"
fi
if grep -qF "AD_CALL update --install-timer" "$SC_LOG"; then
    fail "plain redeploy installed auto-update timer despite quoted auto_install = false"
fi
grep -qF "SYSTEMCTL --user stop agent-deck-autoupdate.timer" "$SC_LOG" \
    || fail "plain redeploy did not pause agent-deck-autoupdate.timer before modifying config/units: $(cat "$SC_LOG")"
grep -qF "SYSTEMCTL --user restart agent-deck-web.service" "$SC_LOG" || fail "plain redeploy did not restart agent-deck-web.service"

# (iv-b) Systemd ExecStart= quoted --stream-remotes "pc1, pc2" normalizes to unquoted comma list pc1,pc2
# (compatible with join-hub.sh and --remove-pc) while comment-only --stream-remotes is ignored
cat > "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service" <<'UNIT'
[Service]
ExecStart=/home/u/.local/bin/agent-deck web --no-tui --phone-view --push --listen 127.0.0.1:8420 --allowed-host hub-test.tailnet.ts.net --stream-remotes "pc1, pc2"
UNIT
FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --project saved-proj --zone us-central1-a --name saved-vm >/dev/null
grep -qF -- '--stream-remotes pc1,pc2' "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service" \
    || fail "plain redeploy failed to normalize quoted --stream-remotes \"pc1, pc2\" to pc1,pc2: $(cat "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service")"

cat > "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service" <<'UNIT'
[Service]
# --stream-remotes should-not-appear
ExecStart=/home/u/.local/bin/agent-deck web --no-tui --phone-view --push --listen 127.0.0.1:8420 --allowed-host hub-test.tailnet.ts.net
UNIT
FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --project saved-proj --zone us-central1-a --name saved-vm >/dev/null
if grep -qF -- '--stream-remotes' "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service"; then
    fail "plain redeploy picked up --stream-remotes from comment line: $(cat "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service")"
fi

# (v) Deploy with --binary on an existing VM: when restart fails (even with is-active=0),
# rolls back previous binary, previous config.toml, previous systemd unit, AND timer state!
printf '#!/usr/bin/env bash\necho PREVIOUS_DEPLOY_BIN\n' > "$FAKE_VM_HOME/.local/bin/agent-deck"
chmod 755 "$FAKE_VM_HOME/.local/bin/agent-deck"
cat > "$cfg_vm" <<'TOML'
["web"]
phone_view = true
"remote_control" = false
matrix = [
  [true]
]

[updates]
auto_install = true
auto_restart = true
TOML
chmod 600 "$cfg_vm"
cat > "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service" <<'UNIT'
[Unit]
Description=PREVIOUS_UNIT_MARKER

[Service]
ExecStart=/home/u/.local/bin/agent-deck web --no-tui --phone-view --push --listen 127.0.0.1:8420 --allowed-host hub-test.tailnet.ts.net --stream-remotes pc1,pc2
UNIT
: > "$FAIL_RESTART_FLAG"
: > "$SC_LOG"
if FAIL_RESTART_ONCE_FILE="$FAIL_RESTART_FLAG" FAKE_TIMER_ENABLED_RC=0 FAKE_WEB_ACTIVE_RC=0 FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --project saved-proj --zone us-central1-a --name saved-vm --binary "$GOOD_ELF" >/dev/null 2>&1; then
    fail "deploy-gcp.sh --binary must fail and roll back when restart exits non-zero"
fi
grep -qF 'PREVIOUS_DEPLOY_BIN' "$FAKE_VM_HOME/.local/bin/agent-deck" || fail "deploy --binary did not roll back previous binary"
grep -qF '"remote_control" = false' "$cfg_vm" || fail "deploy --binary did not roll back previous config.toml: $(cat "$cfg_vm")"
grep -qxF 'auto_install = true' "$cfg_vm" || fail "deploy --binary did not roll back previous auto_install: $(cat "$cfg_vm")"
grep -qF 'PREVIOUS_UNIT_MARKER' "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service" \
    || fail "deploy --binary did not roll back previous systemd unit: $(cat "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service")"
grep -qxF "SYSTEMCTL --user enable agent-deck-autoupdate.timer" "$SC_LOG" \
    || fail "deploy --binary did not re-enable previously enabled autoupdate timer on rollback: $(cat "$SC_LOG")"
if grep -qE '^SYSTEMCTL --user (enable --now|start) agent-deck-autoupdate\.timer$' "$SC_LOG"; then
    fail "deploy --binary started a previously stopped timer on rollback: $(cat "$SC_LOG")"
fi
assert_no_staging_left

# (v-b) Deploy with --binary on an existing VM succeeds: stops autoupdate timer & service BEFORE binary swap,
# installs binary, forces remote_control=true & auto_install=false on quoted ["web"] with [true] array,
# preserves --stream-remotes pc1,pc2, cleans up staging file, and restarts service
: > "$SC_LOG"
FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --project saved-proj --zone us-central1-a --name saved-vm --binary "$GOOD_ELF" >/dev/null
[ "$(grep -c 'BIN_DURING_STOP .*PREVIOUS_DEPLOY_BIN' "$SC_LOG")" -eq 2 ] \
    || fail "deploy --binary did not stop autoupdate timer and service BEFORE binary swap: $(cat "$SC_LOG")"
grep -qF 'NEW_FORK_BIN' "$FAKE_VM_HOME/.local/bin/agent-deck" || fail "deploy --binary did not install uploaded binary"
python3 -I -c '
import sys, tomllib
data = tomllib.loads(open(sys.argv[1], encoding="utf-8").read())
assert data["web"]["remote_control"] is True, data
assert data["web"]["matrix"] == [[True]], data
assert data["updates"]["auto_install"] is False, data
' "$cfg_vm" || fail "deploy --binary produced invalid/wrong config.toml: $(cat "$cfg_vm")"
grep -qF -- '--stream-remotes pc1,pc2' "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service" \
    || fail "deploy --binary dropped --stream-remotes pc1,pc2"
grep -qF "SYSTEMCTL --user restart agent-deck-web.service" "$SC_LOG" || fail "deploy --binary did not restart agent-deck-web.service"
assert_no_staging_left

# (vi) Fresh plain deploy on new VM (FAKE_DESCRIBE_RC=1 -> creates VM) defaults remote_control=true and auto_install=true
rm -f "$cfg_vm" "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service"
cat > "$FAKE_VM_HOME/.local/bin/agent-deck" <<'EOF'
#!/usr/bin/env bash
echo "AD_CALL $*" >> "$SC_LOG"
EOF
chmod 755 "$FAKE_VM_HOME/.local/bin/agent-deck"
: > "$SC_LOG"
FAKE_DESCRIBE_RC=1 FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --project saved-proj --zone us-central1-a --name saved-vm >/dev/null
grep -qF "GCLOUD_CREATE compute instances create saved-vm" "$SC_LOG" || fail "fresh deploy did not create VM when describe failed"
grep -qxF 'remote_control = true' "$cfg_vm" || fail "fresh deploy did not default remote_control = true"
grep -qxF 'auto_install = true' "$cfg_vm" || fail "fresh deploy did not default auto_install = true"
grep -qF "AD_CALL update --install-timer" "$SC_LOG" || fail "fresh plain deploy did not install auto-update timer"

# (vii) Usage help and README document plain redeploy default behavior for remote_control
usage_out="$("$REPO_DIR/hub/deploy-gcp.sh" --help)"
grep -qF 'plain redeploys' <<<"$usage_out" || fail "deploy-gcp.sh --help missing plain redeploys note for remote_control"
grep -qF 'beforehand' <<<"$usage_out" || fail "deploy-gcp.sh --help missing beforehand guidance for remote_control=false"
grep -qF 'plain redeploys on existing hubs lacking an explicit `remote_control` key' "$REPO_DIR/README.md" \
    || fail "README.md missing plain redeploy note for remote_control"

# (viii) Backup failure (e.g. disk full on cp) after disabling autoupdate timer must re-enable timer
# and leave existing binary and config.toml untouched on both --update-binary and deploy --binary
FAILCP_STUB="$TMP/failcp-stub"
mkdir -p "$FAILCP_STUB"
cp "$EXEC_STUB"/* "$FAILCP_STUB/"
cat > "$FAILCP_STUB/cp" <<'EOF'
#!/usr/bin/env bash
echo "cp: simulated disk full" >&2
exit 1
EOF
chmod +x "$FAILCP_STUB/cp"
printf '#!/usr/bin/env bash\necho KEEP_EXISTING_BIN\n' > "$FAKE_VM_HOME/.local/bin/agent-deck"
chmod 755 "$FAKE_VM_HOME/.local/bin/agent-deck"
printf '[web]\nremote_control = false\n' > "$cfg_vm"
chmod 600 "$cfg_vm"
: > "$SC_LOG"
if FAKE_TIMER_ENABLED_RC=0 FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$FAILCP_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --update-binary "$GOOD_ELF" >/dev/null 2>&1; then
    fail "--update-binary must fail when backup cp fails"
fi
grep -qF 'KEEP_EXISTING_BIN' "$FAKE_VM_HOME/.local/bin/agent-deck" || fail "backup failure clobbered binary"
grep -qxF 'remote_control = false' "$cfg_vm" || fail "backup failure clobbered config.toml"
grep -qxF "SYSTEMCTL --user enable agent-deck-autoupdate.timer" "$SC_LOG" \
    || fail "--update-binary did not re-enable autoupdate timer when backup cp failed: $(cat "$SC_LOG")"
assert_no_staging_left

: > "$SC_LOG"
if FAKE_TIMER_ENABLED_RC=0 FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$FAILCP_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --project saved-proj --zone us-central1-a --name saved-vm --binary "$GOOD_ELF" >/dev/null 2>&1; then
    fail "deploy --binary must fail when backup cp fails"
fi
grep -qF 'KEEP_EXISTING_BIN' "$FAKE_VM_HOME/.local/bin/agent-deck" || fail "deploy --binary backup failure clobbered binary"
grep -qxF 'remote_control = false' "$cfg_vm" || fail "deploy --binary backup failure clobbered config.toml"
grep -qxF "SYSTEMCTL --user enable agent-deck-autoupdate.timer" "$SC_LOG" \
    || fail "deploy --binary did not re-enable autoupdate timer when backup cp failed: $(cat "$SC_LOG")"
assert_no_staging_left

# (ix) Restore-only cp failure during rollback preserves BACKUP_DIR and reports incomplete rollback
FAILRESTORE_STUB="$TMP/failrestore-stub"
mkdir -p "$FAILRESTORE_STUB"
cp "$EXEC_STUB"/* "$FAILRESTORE_STUB/"
cat > "$FAILRESTORE_STUB/cp" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
    case "$a" in
        *.restore.*)
            echo "cp: simulated disk full during restore" >&2
            exit 1
            ;;
    esac
done
exec /bin/cp "$@"
EOF
chmod +x "$FAILRESTORE_STUB/cp"
printf '#!/usr/bin/env bash\necho BACKED_UP_GOOD_BIN\n' > "$FAKE_VM_HOME/.local/bin/agent-deck"
chmod 755 "$FAKE_VM_HOME/.local/bin/agent-deck"
printf '[web]\nremote_control = false\n' > "$cfg_vm"
chmod 600 "$cfg_vm"
restore_err=""
if restore_err="$(FAKE_WEB_ACTIVE_RC=3 FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$FAILRESTORE_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --update-binary "$GOOD_ELF" 2>&1)"; then
    fail "--update-binary must fail when rollback restore fails"
fi
grep -qF 'incomplete' <<<"$restore_err" || fail "stderr must report incomplete rollback: $restore_err"
preserved_dir="$(printf '%s\n' "$restore_err" | sed -nE 's/.*backups preserved in ([^ )]+).*/\1/p' | head -n 1)"
[ -n "$preserved_dir" ] && [ -d "$preserved_dir" ] || fail "incomplete rollback did not preserve BACKUP_DIR: $restore_err"
grep -qF 'BACKED_UP_GOOD_BIN' "$preserved_dir/agent-deck" || fail "preserved BACKUP_DIR missing previous binary"
grep -qxF 'remote_control = false' "$preserved_dir/config.toml" || fail "preserved BACKUP_DIR missing previous config.toml"
rm -rf "$preserved_dir"

# (x) First deploy failure (no pre-existing unit file) disables and stops service before deleting new unit
rm -f "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service" "$FAKE_VM_HOME/.config/systemd/user/agent-deck-autoupdate.service.d/restart-web.conf"
: > "$SC_LOG"
if FAKE_WEB_ACTIVE_RC=3 FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --project saved-proj --zone us-central1-a --name saved-vm --binary "$GOOD_ELF" >/dev/null 2>&1; then
    fail "first deploy must fail when web service is inactive"
fi
grep -qF "SYSTEMCTL --user disable --now agent-deck-web.service" "$SC_LOG" \
    || fail "failed first deploy did not disable --now agent-deck-web.service before deleting unit: $(cat "$SC_LOG")"
[ ! -e "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service" ] \
    || fail "failed first deploy left newly created unit file behind"

# (xi) Plain deploy rollback with disabled-but-active timer restores disable + start independently
printf '[web]\nremote_control = false\n[updates]\nauto_install = true\n' > "$cfg_vm"
chmod 600 "$cfg_vm"
: > "$SC_LOG"
if FAKE_TIMER_ENABLED_RC=1 FAKE_TIMER_ACTIVE_RC=0 FAKE_WEB_ACTIVE_RC=3 FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --project saved-proj --zone us-central1-a --name saved-vm >/dev/null 2>&1; then
    fail "plain deploy must fail when web service is inactive"
fi
grep -qxF "SYSTEMCTL --user disable agent-deck-autoupdate.timer" "$SC_LOG" \
    || fail "plain deploy rollback did not keep previously disabled timer disabled: $(cat "$SC_LOG")"
grep -qxF "SYSTEMCTL --user start agent-deck-autoupdate.timer" "$SC_LOG" \
    || fail "plain deploy rollback did not restart previously active timer: $(cat "$SC_LOG")"
if grep -qF "AD_CALL update --install-timer" "$SC_LOG"; then
    fail "plain deploy ran --install-timer before web service verification committed: $(cat "$SC_LOG")"
fi

# (xii) Failure-injection: mkdir failing on systemd unit dir after binary swap rolls back binary, config, and timer
FAILMKDIR_STUB="$TMP/failmkdir-stub"
mkdir -p "$FAILMKDIR_STUB"
cp "$EXEC_STUB"/* "$FAILMKDIR_STUB/"
cat > "$FAILMKDIR_STUB/mkdir" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
    case "$a" in
        */systemd/user*)
            echo "mkdir: simulated permission denied" >&2
            exit 1
            ;;
    esac
done
exec /bin/mkdir "$@"
EOF
chmod +x "$FAILMKDIR_STUB/mkdir"
printf '#!/usr/bin/env bash\necho BEFORE_MKDIR_FAIL_BIN\n' > "$FAKE_VM_HOME/.local/bin/agent-deck"
chmod 755 "$FAKE_VM_HOME/.local/bin/agent-deck"
printf '[web]\nremote_control = false\n' > "$cfg_vm"
chmod 600 "$cfg_vm"
: > "$SC_LOG"
if FAKE_TIMER_ENABLED_RC=0 FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$FAILMKDIR_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --project saved-proj --zone us-central1-a --name saved-vm --binary "$GOOD_ELF" >/dev/null 2>&1; then
    fail "deploy --binary must fail when systemd unit mkdir fails"
fi
grep -qF 'BEFORE_MKDIR_FAIL_BIN' "$FAKE_VM_HOME/.local/bin/agent-deck" \
    || fail "mkdir failure after binary swap did not roll back binary"
grep -qxF 'remote_control = false' "$cfg_vm" \
    || fail "mkdir failure after binary swap did not roll back config.toml"
grep -qxF "SYSTEMCTL --user enable agent-deck-autoupdate.timer" "$SC_LOG" \
    || fail "mkdir failure after binary swap did not restore timer enablement"
assert_no_staging_left

# (xiii) Timer restoration failure during rollback preserves BACKUP_DIR, reports incomplete rollback,
# and still attempts web-service recovery after restoring files
printf '#!/usr/bin/env bash\necho TIMER_FAIL_GOOD_BIN\n' > "$FAKE_VM_HOME/.local/bin/agent-deck"
chmod 755 "$FAKE_VM_HOME/.local/bin/agent-deck"
printf '[web]\nremote_control = false\n' > "$cfg_vm"
chmod 600 "$cfg_vm"
: > "$SC_LOG"
timer_err=""
if timer_err="$(FAKE_TIMER_ENABLED_RC=0 FAKE_TIMER_RESTORE_FAIL=1 FAKE_WEB_ACTIVE_RC=3 FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --update-binary "$GOOD_ELF" 2>&1)"; then
    fail "--update-binary must fail when web service is inactive"
fi
grep -qF 'incomplete' <<<"$timer_err" || fail "timer restore failure must report incomplete rollback: $timer_err"
t_preserved_dir="$(printf '%s\n' "$timer_err" | sed -nE 's/.*backups preserved in ([^ )]+).*/\1/p' | head -n 1)"
[ -n "$t_preserved_dir" ] && [ -d "$t_preserved_dir" ] || fail "timer restore failure did not preserve BACKUP_DIR: $timer_err"
grep -qF 'TIMER_FAIL_GOOD_BIN' "$FAKE_VM_HOME/.local/bin/agent-deck" || fail "timer restore failure prevented binary restore"
[ "$(grep -c '^SYSTEMCTL --user restart agent-deck-web\.service$' "$SC_LOG")" -ge 2 ] \
    || fail "timer restore failure skipped web-service recovery restart: $(cat "$SC_LOG")"
rm -rf "$t_preserved_dir"

# (xiv) Inline table (web = { phone_view = true }) fails closed with an explicit actionable error
printf '#!/usr/bin/env bash\necho INLINE_TBL_GOOD_BIN\n' > "$FAKE_VM_HOME/.local/bin/agent-deck"
chmod 755 "$FAKE_VM_HOME/.local/bin/agent-deck"
printf 'web = { phone_view = true }\n' > "$cfg_vm"
chmod 600 "$cfg_vm"
cp "$cfg_vm" "$TMP/inline-cfg.orig"
inline_err=""
if inline_err="$(FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --update-binary "$GOOD_ELF" 2>&1)"; then
    fail "--update-binary must fail closed on inline [web] table"
fi
grep -qF 'inline table' <<<"$inline_err" || fail "inline table error should explain the cause: $inline_err"
grep -qF 'INLINE_TBL_GOOD_BIN' "$FAKE_VM_HOME/.local/bin/agent-deck" || fail "inline table failure replaced binary"
cmp -s "$TMP/inline-cfg.orig" "$cfg_vm" || fail "inline table failure mutated config.toml"
