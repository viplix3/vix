#!/usr/bin/env bash
# Register THIS machine with your always-on agent-deck cloud hub over Tailscale.
#
# Reads ~/.config/vix/hub.env (with legacy fallback ~/.config/agent-ctl/hub.env),
# or auto-discovers a single same-user `agent-deck-hub*` peer on your tailnet, or takes:
#   ./join-hub.sh [--hub user@hub.tailnet.ts.net] [--pubkey /path/to/hub.pub] [machine-name]
set -euo pipefail

CFG_BASE="${XDG_CONFIG_HOME:-$HOME/.config}"
VIX_CFG_DIR="${CFG_BASE}/vix"
HUB_ENV="${VIX_CFG_DIR}/hub.env"
LEGACY_HUB_ENV="${CFG_BASE}/agent-ctl/hub.env"

if [ -f "$HUB_ENV" ]; then
    # shellcheck disable=SC1090,SC1091
    source "$HUB_ENV"
elif [ -f "$LEGACY_HUB_ENV" ]; then
    # shellcheck disable=SC1090,SC1091
    source "$LEGACY_HUB_ENV"
fi

SAVED_HUB_SSH="${HUB_SSH:-}"
HUB_SSH="${VIX_HUB_SSH:-${AGENT_CTL_HUB_SSH:-${HUB_SSH:-}}}"
HUB_PUBKEY="${VIX_HUB_PUBKEY:-${AGENT_CTL_HUB_PUBKEY:-${HUB_PUBKEY:-}}}"
EXPLICIT_HUB=""
PUBKEY_FILE=""
REMOTE_NAME=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --hub)    EXPLICIT_HUB="${2:?--hub requires user@host}"; shift ;;
        --pubkey) PUBKEY_FILE="${2:?--pubkey requires file path}"; shift ;;
        -h|--help)
            cat <<'EOF'
Usage: ./join-hub.sh [--hub <user@hub.ts.net>] [--pubkey <file>] [machine-name]

Authorizes your hub's SSH public key on this machine, registers this machine
in agent-deck on the hub, adds it to --stream-remotes, restarts the hub
service, and saves ~/.config/vix/hub.env locally (enabling `vix hub-token`).

If --hub is omitted and ~/.config/vix/hub.env does not exist yet, join-hub.sh
auto-discovers a single same-user `agent-deck-hub*` peer via Tailscale.
For tagged or shared-tailnet hubs, pass --hub explicitly.
EOF
            exit 0
            ;;
        -*) echo "Unknown option: $1" >&2; exit 1 ;;
        *)  REMOTE_NAME="$1" ;;
    esac
    shift
done

[ -n "$EXPLICIT_HUB" ] && HUB_SSH="$EXPLICIT_HUB"
if [ -n "$HUB_SSH" ] && [ -n "$SAVED_HUB_SSH" ] && [ "$HUB_SSH" != "$SAVED_HUB_SSH" ]; then
    # Switching hubs (via --hub or VIX_HUB_SSH): discard saved pubkey and GCP metadata from the previous hub.
    [ -n "${VIX_HUB_PUBKEY:-${AGENT_CTL_HUB_PUBKEY:-}}" ] || HUB_PUBKEY=""
    GCP_PROJECT=""
    GCP_ZONE=""
    GCP_VM_NAME=""
fi

TS_BIN="$(command -v tailscale || true)"
if [ -z "$TS_BIN" ] && [ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]; then
    TS_BIN="/Applications/Tailscale.app/Contents/MacOS/Tailscale"
fi
[ -n "$TS_BIN" ] || { echo "Error: tailscale is required." >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "Error: jq is required." >&2; exit 1; }

if [ -z "$HUB_SSH" ]; then
    matches="$("$TS_BIN" status --json 2>/dev/null | jq -r '(.Self.UserID // null) as $uid | select($uid != null) | .Peer // {} | to_entries[].value | select((.UserID // null) == $uid and ((.HostName // "") | startswith("agent-deck-hub"))) | (.DNSName // "" | rtrimstr(".")) | select(. != "")' || true)"
    match_count="$(printf '%s\n' "$matches" | grep -c '[^[:space:]]' || true)"
    if [ "$match_count" -eq 1 ]; then
        HUB_SSH="${VIX_HUB_USER:-$USER}@${matches}"
        echo "==> Auto-discovered hub on Tailscale: $HUB_SSH"
    else
        echo "Error: hub address not configured and could not auto-discover a unique same-user 'agent-deck-hub*' peer on Tailscale." >&2
        echo "       Run 'tailscale status' to find your hub hostname, then pass: ./join-hub.sh --hub <user>@<hub>.<tailnet>.ts.net" >&2
        exit 1
    fi
fi

if [ -n "$PUBKEY_FILE" ]; then
    [ -f "$PUBKEY_FILE" ] || { echo "Error: pubkey file not found: $PUBKEY_FILE" >&2; exit 1; }
    HUB_PUBKEY="$(tr -d '\r\n' < "$PUBKEY_FILE")"
elif [ -z "$HUB_PUBKEY" ]; then
    echo "==> Fetching hub public SSH key from $HUB_SSH"
    HUB_PUBKEY="$(ssh -o StrictHostKeyChecking=accept-new "$HUB_SSH" 'cat ~/.ssh/id_ed25519.pub' | tr -d '\r\n')"
fi

if [[ "$HUB_PUBKEY" == *$'\n'* ]] || [[ "$HUB_PUBKEY" == *$'\r'* ]] \
    || ! [[ "$HUB_PUBKEY" =~ ^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]]+[A-Za-z0-9+/=]+([[:space:]][^[:cntrl:]]*)?$ ]]; then
    echo "Error: invalid SSH public key fetched/provided for hub." >&2
    exit 1
fi

TS_DNS="$("$TS_BIN" status --self --json | jq -r '.Self.DNSName // "" | rtrimstr(".")')"
[ -n "$TS_DNS" ] || { echo "Error: Tailscale is not connected on this machine." >&2; exit 1; }
[ -n "$REMOTE_NAME" ] || REMOTE_NAME="${TS_DNS%%.*}"
if [[ "$REMOTE_NAME" == *$'\n'* ]] || ! [[ "$REMOTE_NAME" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "Error: invalid machine name '${REMOTE_NAME}' (allowed: A-Z, a-z, 0-9, ., _, -)." >&2
    exit 1
fi
REMOTE_TARGET="${USER}@${TS_DNS}"
AGENT_DECK_PATH="$HOME/.local/bin/agent-deck"

(umask 077; mkdir -p "$HOME/.ssh")
chmod 700 "$HOME/.ssh"
touch "$HOME/.ssh/authorized_keys"
chmod 600 "$HOME/.ssh/authorized_keys"
if ! grep -qxF "$HUB_PUBKEY" "$HOME/.ssh/authorized_keys"; then
    if [ -s "$HOME/.ssh/authorized_keys" ] && [ -n "$(tail -c 1 "$HOME/.ssh/authorized_keys" 2>/dev/null || true)" ]; then
        printf '\n' >> "$HOME/.ssh/authorized_keys"
    fi
    printf '%s\n' "$HUB_PUBKEY" >> "$HOME/.ssh/authorized_keys"
    echo "==> Authorized hub SSH key in ~/.ssh/authorized_keys"
else
    echo "==> Hub SSH key already authorized"
fi

echo "==> Registering '$REMOTE_NAME' ($REMOTE_TARGET) on $HUB_SSH"
echo "    (If Tailscale SSH prints a check link, click it once in your browser.)"
ssh -o StrictHostKeyChecking=accept-new "$HUB_SSH" bash -s -- "$REMOTE_NAME" "$REMOTE_TARGET" "$AGENT_DECK_PATH" <<'REMOTE_EOF'
set -euo pipefail
NAME="$1"
TARGET="$2"
AD_PATH="$3"

ssh -n -o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ConnectTimeout=10 "$TARGET" \
    "test -x '$AD_PATH' && '$AD_PATH' version"

"$HOME/.local/bin/agent-deck" remote rm "$NAME" </dev/null >/dev/null 2>&1 || true
"$HOME/.local/bin/agent-deck" remote add "$NAME" "$TARGET" --agent-deck-path "$AD_PATH" </dev/null

UNIT="$HOME/.config/systemd/user/agent-deck-web.service"
if [ -f "$UNIT" ]; then
    if grep -q -- '--stream-remotes ' "$UNIT"; then
        cur=$(sed -n 's/.*--stream-remotes \([^ ]*\).*/\1/p' "$UNIT")
        case ",$cur," in
            *,"$NAME",*) ;;
            *) sed -i "s|--stream-remotes $cur|--stream-remotes ${cur},${NAME}|" "$UNIT" ;;
        esac
    else
        sed -i "s|^ExecStart=.*|& --stream-remotes ${NAME}|" "$UNIT"
    fi
    systemctl --user daemon-reload
    systemctl --user restart agent-deck-web.service
fi
"$HOME/.local/bin/agent-deck" remote list
REMOTE_EOF

HUB_HOST="${HUB_SSH#*@}"
(umask 077; mkdir -p "$VIX_CFG_DIR")
chmod 700 "$VIX_CFG_DIR"
{
    echo "# Machine-local hub configuration (saved by vix/join-hub.sh, never commit)"
    [ -n "${GCP_PROJECT:-}" ] && printf 'GCP_PROJECT=%q\n' "$GCP_PROJECT"
    [ -n "${GCP_ZONE:-}" ] && printf 'GCP_ZONE=%q\n' "$GCP_ZONE"
    [ -n "${GCP_VM_NAME:-}" ] && printf 'GCP_VM_NAME=%q\n' "$GCP_VM_NAME"
    printf 'HUB_SSH=%q\n' "$HUB_SSH"
    printf 'HUB_URL=%q\n' "https://${HUB_HOST}/"
    printf 'HUB_PUBKEY=%q\n' "$HUB_PUBKEY"
} > "$HUB_ENV"
chmod 600 "$HUB_ENV"

echo ""
echo "==> Done! '$REMOTE_NAME' is now streaming to your agent-deck hub."
echo "    Saved hub config: $HUB_ENV"
echo ""
echo "Web UI login tokens (run locally, never paste tokens into chats):"
echo "  Hub Fleet UI  (https://${HUB_HOST}/):  vix hub-token"
echo "  This PC UI    (https://${TS_DNS}/):    vix token"
