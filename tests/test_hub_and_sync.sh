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
    *"is-active agent-deck-autoupdate.timer"*) exit 3 ;;
    *"is-active agent-deck-web.service"*) exit "${FAKE_WEB_ACTIVE_RC:-0}" ;;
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

# (i) Corrupt x86-64 ELF failing --version smoke check must fail and leave existing binary untouched!
: > "$SC_LOG"
if FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --update-binary "$BAD_SMOKE_ELF" >/dev/null 2>&1; then
    fail "deploy-gcp.sh --update-binary must abort when uploaded binary fails --version smoke check"
fi
grep -qF 'existing-good-binary' "$FAKE_VM_HOME/.local/bin/agent-deck" || fail "failed smoke check clobbered existing binary"

# (ii) Valid --update-binary runs idempotently on spaced [ web ] header with nested ["a.example"] array,
# updates TOML without corrupting the array, disables timer, restarts web service
: > "$SC_LOG"
for _ in 1 2; do
    FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
        PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --update-binary "$GOOD_ELF" >/dev/null
done
[ -x "$FAKE_VM_HOME/.local/bin/agent-deck" ] || fail "remote binary not installed executable"
grep -qF 'NEW_FORK_BIN' "$FAKE_VM_HOME/.local/bin/agent-deck" || fail "new fork binary not installed"
cfg_vm="$FAKE_VM_HOME/.config/agent-deck/config.toml"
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
grep -qF "SYSTEMCTL --user disable --now agent-deck-autoupdate.timer" "$SC_LOG" || fail "autoupdate timer was not disabled"
grep -qF "SYSTEMCTL --user restart agent-deck-web.service" "$SC_LOG" || fail "web service was not restarted"

# (iii) Failing is-active after restart must fail --update-binary AND roll back to previous binary!
printf '#!/usr/bin/env bash\necho PREVIOUS_GOOD_BIN\n' > "$FAKE_VM_HOME/.local/bin/agent-deck"
chmod 755 "$FAKE_VM_HOME/.local/bin/agent-deck"
if FAKE_WEB_ACTIVE_RC=3 FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --update-binary "$GOOD_ELF" >/dev/null 2>&1; then
    fail "deploy-gcp.sh --update-binary must fail when agent-deck-web.service is not active after restart"
fi
grep -qF 'PREVIOUS_GOOD_BIN' "$FAKE_VM_HOME/.local/bin/agent-deck" || fail "--update-binary did not roll back to previous binary after failed restart"

# (iv) Plain redeploy against an existing fork/customized VM: preserves remote_control=false, auto_install=false,
# AND existing --stream-remotes pc1,pc2; removes stale .agent-deck.new, skips update timer install, and restarts service!
cat > "$cfg_vm" <<'TOML'
[web]
phone_view = true
remote_control = false

[updates]
auto_install = false
auto_restart = true
TOML
mkdir -p "$FAKE_VM_HOME/.config/systemd/user"
cat > "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service" <<'UNIT'
[Service]
ExecStart=/home/u/.local/bin/agent-deck web --no-tui --phone-view --push --listen 127.0.0.1:8420 --allowed-host hub-test.tailnet.ts.net --stream-remotes pc1,pc2
UNIT
printf 'stale-partial-upload\n' > "$FAKE_VM_HOME/.local/bin/.agent-deck.new"
cat > "$FAKE_VM_HOME/.local/bin/agent-deck" <<'EOF'
#!/usr/bin/env bash
echo "AD_CALL $*" >> "$SC_LOG"
EOF
chmod 755 "$FAKE_VM_HOME/.local/bin/agent-deck"
: > "$SC_LOG"
FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --project saved-proj --zone us-central1-a --name saved-vm >/dev/null
grep -qF 'AD_CALL' "$FAKE_VM_HOME/.local/bin/agent-deck" || fail "plain redeploy installed stale .agent-deck.new over good binary"
[ ! -e "$FAKE_VM_HOME/.local/bin/.agent-deck.new" ] || fail "plain redeploy did not remove stale .agent-deck.new"
grep -qxF 'remote_control = false' "$cfg_vm" || fail "plain redeploy overwrote explicit remote_control = false"
grep -qxF 'auto_install = false' "$cfg_vm" || fail "plain redeploy overwrote explicit auto_install = false"
grep -qF -- '--stream-remotes pc1,pc2' "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service" \
    || fail "plain redeploy dropped --stream-remotes pc1,pc2 from agent-deck-web.service"
if grep -qF "AD_CALL update --install-timer" "$SC_LOG"; then
    fail "plain redeploy installed auto-update timer despite auto_install = false"
fi
grep -qF "SYSTEMCTL --user restart agent-deck-web.service" "$SC_LOG" || fail "plain redeploy did not restart agent-deck-web.service"

# (v) Deploy with --binary on an existing VM installs binary, forces remote_control=true & auto_install=false,
# preserves --stream-remotes pc1,pc2, and restarts service
: > "$SC_LOG"
FAKE_VM_HOME="$FAKE_VM_HOME" STUB_DIR="$EXEC_STUB" SC_LOG="$SC_LOG" HOME="$HOME_GCP" XDG_CONFIG_HOME="$HOME_GCP/.config" \
    PATH="$EXEC_STUB:$PATH" "$REPO_DIR/hub/deploy-gcp.sh" --project saved-proj --zone us-central1-a --name saved-vm --binary "$GOOD_ELF" >/dev/null
grep -qF 'NEW_FORK_BIN' "$FAKE_VM_HOME/.local/bin/agent-deck" || fail "deploy --binary did not install uploaded binary"
grep -qxF 'remote_control = true' "$cfg_vm" || fail "deploy --binary did not set remote_control = true"
grep -qxF 'auto_install = false' "$cfg_vm" || fail "deploy --binary did not set auto_install = false"
grep -qF -- '--stream-remotes pc1,pc2' "$FAKE_VM_HOME/.config/systemd/user/agent-deck-web.service" \
    || fail "deploy --binary dropped --stream-remotes pc1,pc2"
grep -qF "SYSTEMCTL --user restart agent-deck-web.service" "$SC_LOG" || fail "deploy --binary did not restart agent-deck-web.service"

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
