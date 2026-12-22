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
case "$*" in
    *"new-hub.tailnet.ts.net"*"cat ~/.ssh/id_ed25519.pub"*)
        echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINEWHUBKEY newhub@test"
        ;;
    *"cat ~/.ssh/id_ed25519.pub"*)
        echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITESTHUBKEY hub@test"
        ;;
    *"bash -s"*)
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
echo "$out" | grep -qF "vix hub-token" || fail "join-hub.sh output missing vix hub-token hint"
echo "$out" | grep -qF "vix token" || fail "join-hub.sh output missing vix token hint"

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
echo "$out" | grep -qF "instances delete explicit-vm --project=saved-proj --zone=us-west1-b" \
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
