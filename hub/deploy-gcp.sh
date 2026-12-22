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

Management actions:
  --token                Print the hub's web login token directly in your terminal
  --rotate-token         Rotate the hub's web login token without printing it
  --remove-pc <name>     Remove a remote PC from the hub & --stream-remotes
  --destroy [--yes]      Delete the GCP VM
  -h, --help             Show this help
EOF
}

REMOVE_PC=""
ZONE_SET=0
VM_NAME_SET=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --project)      PROJECT="${2:?missing value}"; shift ;;
        --zone)         ZONE="${2:?missing value}"; ZONE_SET=1; shift ;;
        --name)         VM_NAME="${2:?missing value}"; VM_NAME_SET=1; shift ;;
        --machine-type) MACHINE_TYPE="${2:?missing value}"; shift ;;
        --disk-size)    DISK_SIZE="${2:?missing value}"; shift ;;
        --token)        ACTION="token" ;;
        --rotate-token) ACTION="rotate" ;;
        --remove-pc)    ACTION="remove-pc"; REMOVE_PC="${2:?--remove-pc requires a name}"; shift ;;
        --destroy)      ACTION="destroy" ;;
        --yes)          YES=1 ;;
        -h|--help)      usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    esac
    shift
done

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

case "$ACTION" in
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
gssh 'set -euo pipefail
sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tmux jq git curl
command -v tailscale >/dev/null 2>&1 || curl -fsSL https://tailscale.com/install.sh | sudo sh
if [ ! -x "$HOME/.local/bin/agent-deck" ]; then
    curl -fsSL https://raw.githubusercontent.com/asheshgoplani/agent-deck/main/install.sh \
        | bash -s -- --dir "$HOME/.local/bin" --non-interactive --skip-tmux-config
fi
grep -qF "\$HOME/.local/bin" "$HOME/.bashrc" || echo "export PATH=\"\$HOME/.local/bin:\$PATH\"" >> "$HOME/.bashrc"
mkdir -p -m 700 "$HOME/.config/agent-deck"
if [ ! -f "$HOME/.config/agent-deck/config.toml" ]; then
    cat > "$HOME/.config/agent-deck/config.toml" <<TOML
[web]
phone_view = true

[updates]
auto_install = true
auto_restart = true
TOML
    chmod 600 "$HOME/.config/agent-deck/config.toml"
fi
test -f "$HOME/.ssh/id_ed25519" || ssh-keygen -t ed25519 -N "" -C "agent-deck-hub" -f "$HOME/.ssh/id_ed25519" >/dev/null
sudo loginctl enable-linger "$USER"'

echo "==> Connecting $VM_NAME to Tailscale (click the link if prompted)"
gssh 'sudo tailscale up --ssh && sudo tailscale set --auto-update'

echo "==> Starting agent-deck-web.service, daily auto-update timer, and private Tailscale Serve"
HUB_META=$(gssh 'set -euo pipefail
TS_HOST=$(tailscale status --self --json | jq -r ".Self.DNSName | rtrimstr(\".\")")
mkdir -p "$HOME/.config/systemd/user" "$HOME/.config/systemd/user/agent-deck-autoupdate.service.d"
cat > "$HOME/.config/systemd/user/agent-deck-web.service" <<EOF
[Unit]
Description=Agent Deck Cloud Hub
After=network.target

[Service]
Type=simple
ExecStart=$HOME/.local/bin/agent-deck web --no-tui --phone-view --push --listen 127.0.0.1:8420 --allowed-host $TS_HOST
Restart=on-failure
RestartSec=3
Environment=PATH=$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin

[Install]
WantedBy=default.target
EOF
# Restart the headless web service automatically whenever agent-deck self-updates
cat > "$HOME/.config/systemd/user/agent-deck-autoupdate.service.d/restart-web.conf" <<EOF
[Service]
ExecStartPost=-/usr/bin/systemctl --user try-restart agent-deck-web.service
EOF
"$HOME/.local/bin/agent-deck" update --install-timer >/dev/null 2>&1 || true
systemctl --user daemon-reload
systemctl --user enable --now agent-deck-web.service
sleep 2
systemctl --user is-active agent-deck-web.service >/dev/null
sudo tailscale serve --bg 8420 >/dev/null
printf "%s\t%s\t%s\n" "$USER" "$TS_HOST" "$(cat "$HOME/.ssh/id_ed25519.pub")"')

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
