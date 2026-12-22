#!/usr/bin/env bash
# Deploy, manage, or tear down a private always-on agent-deck hub on Google Cloud (GCP).
# Defaults to an Always-Free-eligible e2-micro Ubuntu 24.04 VM in us-central1-a with
# zero public HTTP/HTTPS firewall ports (exposed strictly inside your Tailscale tailnet).
set -euo pipefail

PROJECT=""
ZONE="us-central1-a"
VM_NAME="agent-deck-hub"
MACHINE_TYPE="e2-micro"
DISK_SIZE="30GB"
DISK_TYPE="pd-standard"
NETWORK_TIER="STANDARD"
ACTION="deploy"
BINARY_PATH=""
YES=0

HUB_ENV_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/vix"
HUB_ENV_FILE="$HUB_ENV_DIR/hub.env"
LEGACY_HUB_ENV_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/agent-ctl/hub.env"

usage() {
    cat <<'EOF'
Usage: ./hub/deploy-gcp.sh [options]

Deploy options (default action):
  --project <id>         GCP project ID (default: active gcloud project)
  --zone <zone>          GCP zone (default: us-central1-a; Always Free: us-central1/us-west1/us-east1)
  --name <vm-name>       VM name (default: agent-deck-hub)
  --machine-type <type>  Machine type (default: e2-micro)
  --disk-size <size>     Boot disk size (default: 30GB)
  --binary <path>        Upload a local Linux x86-64 ELF agent-deck binary (disables upstream auto-update)

Management actions:
  --update-binary <path> Upload a local Linux x86-64 ELF agent-deck binary to an existing hub,
                         enable [web] remote_control = true, pause auto-update, and restart web UI
  --token                Print the hub's web login token directly in your terminal
  --rotate-token         Rotate the hub's web login token without printing it
  --remove-pc <name>     Remove a remote PC from the hub & --stream-remotes
  --destroy [--yes]      Delete the GCP VM
  -h, --help             Show this help

Notes:
  Fresh deploys enable [web] remote_control = true by default (allowing remote session control
  and interactive SSH terminals over your private tailnet on builds that support it). Existing
  values in config.toml are preserved on plain redeploys; set remote_control = false to keep
  remote sessions read-only.
EOF
}

validate_linux_amd64_binary() {
    local bin="$1"
    [ -f "$bin" ] && [ -r "$bin" ] && [ -s "$bin" ] || {
        echo "Error: binary not found, unreadable, or empty: $bin" >&2
        exit 1
    }
    local hdr
    hdr="$(LC_ALL=C head -c 20 "$bin" | od -An -tx1 | tr -d ' \n')"
    # ELF magic (7f454c46), 64-bit (02), little-endian (01), 12 header bytes, e_machine EM_X86_64 (3e00).
    if [[ ! "$hdr" =~ ^7f454c460201.{24}3e00$ ]]; then
        echo "Error: '$bin' is not a Linux x86-64 (amd64) ELF binary (build with GOOS=linux GOARCH=amd64)." >&2
        exit 1
    fi
}

REMOVE_PC=""
ZONE_SET=0
VM_NAME_SET=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --project)       PROJECT="${2:?missing value}"; shift ;;
        --zone)          ZONE="${2:?missing value}"; ZONE_SET=1; shift ;;
        --name)          VM_NAME="${2:?missing value}"; VM_NAME_SET=1; shift ;;
        --machine-type)  MACHINE_TYPE="${2:?missing value}"; shift ;;
        --disk-size)     DISK_SIZE="${2:?missing value}"; shift ;;
        --binary)        BINARY_PATH="${2:?--binary requires a file path}"; shift ;;
        --update-binary) ACTION="update-binary"; BINARY_PATH="${2:?--update-binary requires a file path}"; shift ;;
        --token)         ACTION="token" ;;
        --rotate-token)  ACTION="rotate" ;;
        --remove-pc)     ACTION="remove-pc"; REMOVE_PC="${2:?--remove-pc requires a name}"; shift ;;
        --destroy)       ACTION="destroy" ;;
        --yes)           YES=1 ;;
        -h|--help)       usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    esac
    shift
done

if [ -n "$BINARY_PATH" ]; then
    validate_linux_amd64_binary "$BINARY_PATH"
fi

command -v gcloud >/dev/null 2>&1 || { echo "Error: gcloud CLI is required." >&2; exit 1; }
command -v jq     >/dev/null 2>&1 || { echo "Error: jq is required." >&2; exit 1; }

# Load saved hub metadata when managing an existing hub (legacy fallback only when current is absent)
if [ "$ACTION" != "deploy" ]; then
    if [ -f "$HUB_ENV_FILE" ]; then
        # shellcheck disable=SC1090,SC1091
        source "$HUB_ENV_FILE"
    elif [ -f "$LEGACY_HUB_ENV_FILE" ]; then
        # shellcheck disable=SC1090,SC1091
        source "$LEGACY_HUB_ENV_FILE"
    fi
    [ -z "$PROJECT" ] && PROJECT="${GCP_PROJECT:-}"
    [ "$ZONE_SET" -eq 0 ] && [ -n "${GCP_ZONE:-}" ] && ZONE="$GCP_ZONE"
    [ "$VM_NAME_SET" -eq 0 ] && [ -n "${GCP_VM_NAME:-}" ] && VM_NAME="$GCP_VM_NAME"
fi

if [ -z "$PROJECT" ]; then
    PROJECT="$(gcloud config get-value project 2>/dev/null || true)"
fi
[ -n "$PROJECT" ] && [ "$PROJECT" != "(unset)" ] || {
    echo "Error: no GCP project set. Pass --project <id> or run 'gcloud config set project <id>'." >&2
    exit 1
}

gssh() {
    gcloud compute ssh "$VM_NAME" --project="$PROJECT" --zone="$ZONE" --quiet --command="$1"
}

gscp() {
    gcloud compute scp "$1" "${VM_NAME}:$2" --project="$PROJECT" --zone="$ZONE" --quiet
}

# Portable remote helper to idempotently set key = val under [section] in config.toml (mode 600).
# mode="force" (default) overwrites an existing key; mode="default" preserves any existing key value.
REMOTE_SET_TOML='
set_toml_key() {
    sec="$1"; key="$2"; val="$3"; file="$4"; mode="${5:-force}"
    mkdir -p "$(dirname "$file")"
    chmod 700 "$(dirname "$file")"
    [ -f "$file" ] || : > "$file"
    tmp="${file}.tmp.$$"
    awk -v sec="$sec" -v key="$key" -v val="$val" -v mode="$mode" '\''
        function flush_sec() {
            if (in_sec && !done) {
                print key " = " val
                done = 1
            }
        }
        /^[[:space:]]*\[(\[)?[[:space:]]*[A-Za-z0-9_-][A-Za-z0-9._"\047 -]*(\])?\][[:space:]]*(#.*)?$/ {
            flush_sec()
            in_sec = ($0 ~ "^[[:space:]]*\\[[[:space:]]*" sec "[[:space:]]*\\][[:space:]]*(#.*)?$")
            print
            next
        }
        in_sec && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
            if (mode == "force") {
                print key " = " val
            } else {
                print
            }
            done = 1
            next
        }
        { print }
        END {
            flush_sec()
            if (!done) {
                print ""
                print "[" sec "]"
                print key " = " val
            }
        }
    '\'' "$file" > "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$file"
}
toml_is_false() {
    sec="$1"; key="$2"; file="$3"
    [ -f "$file" ] || return 1
    awk -v sec="$sec" -v key="$key" '\''
        /^[[:space:]]*\[(\[)?[[:space:]]*[A-Za-z0-9_-][A-Za-z0-9._"\047 -]*(\])?\][[:space:]]*(#.*)?$/ {
            in_sec = ($0 ~ "^[[:space:]]*\\[[[:space:]]*" sec "[[:space:]]*\\][[:space:]]*(#.*)?$")
            next
        }
        in_sec && $0 ~ "^[[:space:]]*" key "[[:space:]]*=[[:space:]]*false([[:space:]]*(#.*)?)?$" { found = 1 }
        END { exit(found ? 0 : 1) }
    '\'' "$file"
}
'

case "$ACTION" in
    update-binary)
        echo "==> Uploading fork binary to $VM_NAME ($PROJECT / $ZONE)"
        gssh 'mkdir -p "$HOME/.local/bin"'
        gscp "$BINARY_PATH" '.local/bin/.agent-deck.new'
        gssh "set -euo pipefail
${REMOTE_SET_TOML}
NEW_BIN=\"\$HOME/.local/bin/.agent-deck.new\"
CUR_BIN=\"\$HOME/.local/bin/agent-deck\"
PREV_BIN=\"\$HOME/.local/bin/agent-deck.prev\"
chmod 755 \"\$NEW_BIN\"
if ! \"\$NEW_BIN\" --version >/dev/null 2>&1; then
    rm -f \"\$NEW_BIN\"
    echo 'Error: uploaded binary failed --version smoke check; existing binary left untouched.' >&2
    exit 1
fi
[ -f \"\$CUR_BIN\" ] && cp -p \"\$CUR_BIN\" \"\$PREV_BIN\"
mv -f \"\$NEW_BIN\" \"\$CUR_BIN\"
CFG=\"\$HOME/.config/agent-deck/config.toml\"
set_toml_key web phone_view true \"\$CFG\" default
set_toml_key web remote_control true \"\$CFG\" force
set_toml_key updates auto_install false \"\$CFG\" force
systemctl --user disable --now agent-deck-autoupdate.timer 2>/dev/null || true
if systemctl --user is-active agent-deck-autoupdate.timer >/dev/null 2>&1; then
    echo 'warn: agent-deck-autoupdate.timer is still active (auto_install=false still blocks installs)' >&2
fi
systemctl --user restart agent-deck-web.service || true
sleep 2
if ! systemctl --user is-active agent-deck-web.service >/dev/null 2>&1; then
    if [ -f \"\$PREV_BIN\" ]; then
        mv -f \"\$PREV_BIN\" \"\$CUR_BIN\"
        systemctl --user restart agent-deck-web.service >/dev/null 2>&1 || true
        echo 'Error: agent-deck-web.service failed to become active after binary update; rolled back binary (config.toml left updated).' >&2
    else
        echo 'Error: agent-deck-web.service failed to become active after binary update (no previous binary to roll back).' >&2
    fi
    exit 1
fi
rm -f \"\$PREV_BIN\"
systemctl --user is-active agent-deck-web.service"
        echo "==> Updated $VM_NAME with local binary, enabled [web] remote_control = true, and paused upstream auto-update."
        exit 0
        ;;
    token)
        gssh 'cat "$HOME/.local/share/agent-deck/web-default-token"'
        exit 0
        ;;
    rotate)
        gssh 'set -euo pipefail
rm -f "$HOME/.local/share/agent-deck/web-default-token"
systemctl --user restart agent-deck-web.service
sleep 2
systemctl --user is-active agent-deck-web.service
test -s "$HOME/.local/share/agent-deck/web-default-token"'
        echo "==> Rotated hub token cleanly. Run './hub/deploy-gcp.sh --token' in your terminal to view it."
        exit 0
        ;;
    remove-pc)
        gssh "set -euo pipefail
NAME='$REMOVE_PC'
\$HOME/.local/bin/agent-deck remote rm \"\$NAME\" 2>/dev/null || true
UNIT=\"\$HOME/.config/systemd/user/agent-deck-web.service\"
if [ -f \"\$UNIT\" ]; then
    sed -i -E \"s/(--stream-remotes [^ ]*),\$NAME(,| |$)/\\1\\2/; s/(--stream-remotes )\$NAME,/\\1/; s/ --stream-remotes \$NAME( |$)/\\1/\" \"\$UNIT\"
    systemctl --user daemon-reload
    systemctl --user restart agent-deck-web.service
fi
\$HOME/.local/bin/agent-deck remote list"
        exit 0
        ;;
    destroy)
        flags=()
        [ "$YES" -eq 1 ] && flags+=(--quiet)
        gcloud compute instances delete "$VM_NAME" --project="$PROJECT" --zone="$ZONE" ${flags[@]+"${flags[@]}"}
        for env_file in "$HUB_ENV_FILE" "$LEGACY_HUB_ENV_FILE"; do
            [ -f "$env_file" ] || continue
            if (
                GCP_PROJECT="" GCP_ZONE="" GCP_VM_NAME=""
                # shellcheck disable=SC1090,SC1091
                source "$env_file"
                [ "$PROJECT" = "${GCP_PROJECT:-}" ] \
                    && [ "$ZONE" = "${GCP_ZONE:-}" ] \
                    && [ "$VM_NAME" = "${GCP_VM_NAME:-}" ]
            ); then
                rm -f "$env_file"
            fi
        done
        echo "==> Deleted $VM_NAME in $PROJECT ($ZONE)."
        exit 0
        ;;
esac

echo "==> Deploying $VM_NAME ($MACHINE_TYPE, $DISK_SIZE $DISK_TYPE) in $PROJECT / $ZONE"
gcloud services enable compute.googleapis.com --project="$PROJECT" --quiet

if ! gcloud compute instances describe "$VM_NAME" --project="$PROJECT" --zone="$ZONE" >/dev/null 2>&1; then
    gcloud compute instances create "$VM_NAME" \
        --project="$PROJECT" \
        --zone="$ZONE" \
        --machine-type="$MACHINE_TYPE" \
        --image-family=ubuntu-2404-lts-amd64 \
        --image-project=ubuntu-os-cloud \
        --boot-disk-size="$DISK_SIZE" \
        --boot-disk-type="$DISK_TYPE" \
        --network-interface="network-tier=${NETWORK_TIER},subnet=default" \
        --metadata=enable-oslogin=FALSE
else
    echo "  VM $VM_NAME already exists; proceeding to configure it."
fi

echo "==> Installing tmux, jq, Tailscale, and agent-deck on $VM_NAME"
USE_FORK_BIN=0
if [ -n "$BINARY_PATH" ]; then
    USE_FORK_BIN=1
    gssh 'mkdir -p "$HOME/.local/bin"'
    gscp "$BINARY_PATH" '.local/bin/.agent-deck.new'
fi
gssh "set -euo pipefail
${REMOTE_SET_TOML}
sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tmux jq git curl
command -v tailscale >/dev/null 2>&1 || curl -fsSL https://tailscale.com/install.sh | sudo sh
if [ \"${USE_FORK_BIN}\" -eq 1 ]; then
    NEW_BIN=\"\$HOME/.local/bin/.agent-deck.new\"
    chmod 755 \"\$NEW_BIN\"
    if ! \"\$NEW_BIN\" --version >/dev/null 2>&1; then
        rm -f \"\$NEW_BIN\"
        echo 'Error: uploaded binary failed --version smoke check; existing binary left untouched.' >&2
        exit 1
    fi
    mv -f \"\$NEW_BIN\" \"\$HOME/.local/bin/agent-deck\"
else
    rm -f \"\$HOME/.local/bin/.agent-deck.new\"
    if [ ! -x \"\$HOME/.local/bin/agent-deck\" ]; then
        curl -fsSL https://raw.githubusercontent.com/asheshgoplani/agent-deck/main/install.sh \
            | bash -s -- --dir \"\$HOME/.local/bin\" --non-interactive --skip-tmux-config
    fi
fi
grep -qF '\$HOME/.local/bin' \"\$HOME/.bashrc\" || echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> \"\$HOME/.bashrc\"
CFG=\"\$HOME/.config/agent-deck/config.toml\"
set_toml_key web phone_view true \"\$CFG\" default
if [ \"${USE_FORK_BIN}\" -eq 1 ]; then
    set_toml_key web remote_control true \"\$CFG\" force
    set_toml_key updates auto_install false \"\$CFG\" force
else
    set_toml_key web remote_control true \"\$CFG\" default
    set_toml_key updates auto_install true \"\$CFG\" default
fi
set_toml_key updates auto_restart true \"\$CFG\" default
test -f \"\$HOME/.ssh/id_ed25519\" || ssh-keygen -t ed25519 -N '' -C 'agent-deck-hub' -f \"\$HOME/.ssh/id_ed25519\" >/dev/null
sudo loginctl enable-linger \"\$USER\""

echo "==> Connecting $VM_NAME to Tailscale (click the link if prompted)"
gssh 'sudo tailscale up --ssh && sudo tailscale set --auto-update'

echo "==> Starting agent-deck-web.service, auto-update policy, and private Tailscale Serve"
HUB_META=$(gssh "set -euo pipefail
${REMOTE_SET_TOML}
TS_HOST=\$(tailscale status --self --json | jq -r '.Self.DNSName | rtrimstr(\".\")')
mkdir -p \"\$HOME/.config/systemd/user\" \"\$HOME/.config/systemd/user/agent-deck-autoupdate.service.d\"
UNIT_FILE=\"\$HOME/.config/systemd/user/agent-deck-web.service\"
STREAM_REMOTES_ARG=\"\"
if [ -f \"\$UNIT_FILE\" ]; then
    existing_sr=\$(sed -nE 's/.*(--stream-remotes[[:space:]]+[^[:space:]]+).*/\\1/p' \"\$UNIT_FILE\" | head -n 1 || true)
    [ -n \"\$existing_sr\" ] && STREAM_REMOTES_ARG=\" \${existing_sr}\"
fi
cat > \"\$UNIT_FILE\" <<EOF
[Unit]
Description=Agent Deck Cloud Hub
After=network.target

[Service]
Type=simple
ExecStart=\$HOME/.local/bin/agent-deck web --no-tui --phone-view --push --listen 127.0.0.1:8420 --allowed-host \$TS_HOST\${STREAM_REMOTES_ARG}
Restart=on-failure
RestartSec=3
Environment=PATH=\$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin

[Install]
WantedBy=default.target
EOF
# Restart the headless web service automatically whenever agent-deck self-updates
cat > \"\$HOME/.config/systemd/user/agent-deck-autoupdate.service.d/restart-web.conf\" <<EOF
[Service]
ExecStartPost=-/usr/bin/systemctl --user try-restart agent-deck-web.service
EOF
CFG=\"\$HOME/.config/agent-deck/config.toml\"
if [ \"${USE_FORK_BIN}\" -eq 1 ] || toml_is_false updates auto_install \"\$CFG\"; then
    systemctl --user disable --now agent-deck-autoupdate.timer 2>/dev/null || true
    if systemctl --user is-active agent-deck-autoupdate.timer >/dev/null 2>&1; then
        echo 'warn: agent-deck-autoupdate.timer is still active (auto_install=false still blocks installs)' >&2
    fi
else
    \"\$HOME/.local/bin/agent-deck\" update --install-timer >/dev/null 2>&1 || true
fi
systemctl --user daemon-reload
systemctl --user enable agent-deck-web.service
systemctl --user restart agent-deck-web.service
sleep 2
systemctl --user is-active agent-deck-web.service >/dev/null
sudo tailscale serve --bg 8420 >/dev/null
printf '%s\t%s\t%s\n' \"\$USER\" \"\$TS_HOST\" \"\$(cat \"\$HOME/.ssh/id_ed25519.pub\")\"")

IFS=$'\t' read -r HUB_USER HUB_TS_HOST HUB_PUBKEY <<< "$HUB_META"

mkdir -p "$HUB_ENV_DIR"
chmod 700 "$HUB_ENV_DIR"
cat > "$HUB_ENV_FILE" <<EOF
# Generated by vix/hub/deploy-gcp.sh (machine-local, gitignored)
GCP_PROJECT="$PROJECT"
GCP_ZONE="$ZONE"
GCP_VM_NAME="$VM_NAME"
HUB_SSH="${HUB_USER}@${HUB_TS_HOST}"
HUB_URL="https://${HUB_TS_HOST}/"
HUB_PUBKEY="$HUB_PUBKEY"
EOF
chmod 600 "$HUB_ENV_FILE"

echo ""
echo "==> Cloud hub is live!"
echo "    URL (tailnet-only): https://${HUB_TS_HOST}/"
echo "    Saved hub config:   $HUB_ENV_FILE"
echo ""
echo "Next steps:"
echo "  1. Fetch your hub login token: vix hub-token  (or ./hub/deploy-gcp.sh --token)"
echo "  2. Join this PC to the hub:    ./join-hub.sh"
echo "  3. Set a GCP billing alert in https://console.cloud.google.com/billing"
