#!/usr/bin/env bash
# Register THIS machine with your always-on agent-deck cloud hub over Tailscale.
#
# Reads ~/.config/vix/hub.env (with legacy fallback ~/.config/agent-ctl/hub.env),
# or auto-discovers a single same-user `agent-deck-hub*` peer on your tailnet, or takes:
#   ./join-hub.sh [--hub user@hub.tailnet.ts.net] [--pubkey /path/to/hub.pub] [machine-name]
set -euo pipefail

unset CDPATH
_jh_src="${BASH_SOURCE[0]}"
while [ -L "$_jh_src" ]; do
    _jh_dir="$(cd -P "$(dirname "$_jh_src")" && pwd)"
    _jh_tgt="$(readlink "$_jh_src")"
    case "$_jh_tgt" in /*) _jh_src="$_jh_tgt" ;; *) _jh_src="${_jh_dir}/${_jh_tgt}" ;; esac
done
REPO_DIR="$(cd -P "$(dirname "$_jh_src")" && pwd)"
# shellcheck source=./lib/vix-common.sh
source "${REPO_DIR}/lib/vix-common.sh"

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
HUB_DISCOVERED=""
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

# ssh exits 255 when it cannot log in at all (as opposed to a remote command failing).
hub_login_hint() {
    echo "Error: could not log in to the hub as ${HUB_SSH}." >&2
    if [ -n "$HUB_DISCOVERED" ]; then
        echo "       If your username on the hub differs from this machine's ('${USER}')," >&2
        echo "       pass --hub <hub-user>@${HUB_SSH#*@} or set VIX_HUB_USER=<hub-user>." >&2
    else
        echo "       If that is the wrong user or host, pass the right one: --hub <hub-user>@${HUB_SSH#*@}" >&2
    fi
    echo "       The hub must also accept this machine's SSH key: add your public key" >&2
    echo "       (e.g. ~/.ssh/id_ed25519.pub) to ~/.ssh/authorized_keys of that user on the hub." >&2
}

TS_BIN="$(vix_find_tailscale)"
[ -n "$TS_BIN" ] || { echo "Error: tailscale is required." >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "Error: jq is required." >&2; exit 1; }

if [ -z "$HUB_SSH" ]; then
    if discovered_host="$(vix_discover_hub_host)" && [ -n "$discovered_host" ]; then
        HUB_SSH="${VIX_HUB_USER:-$USER}@${discovered_host}"
        HUB_DISCOVERED=1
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
    fetch_rc=0
    HUB_PUBKEY="$(ssh -o StrictHostKeyChecking=accept-new "$HUB_SSH" 'cat ~/.ssh/id_ed25519.pub' | tr -d '\r\n')" || fetch_rc=$?
    if [ "$fetch_rc" -eq 255 ]; then
        hub_login_hint
        exit 1
    elif [ "$fetch_rc" -ne 0 ]; then
        echo "Error: could not read ~/.ssh/id_ed25519.pub on the hub (exit $fetch_rc)." >&2
        exit 1
    fi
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
reg_rc=0
ssh -o StrictHostKeyChecking=accept-new "$HUB_SSH" bash -s -- "$REMOTE_NAME" "$REMOTE_TARGET" "$AGENT_DECK_PATH" <<'REMOTE_EOF' || reg_rc=$?
set -euo pipefail
NAME="$1"
TARGET="$2"
AD_PATH="$3"

# Bounded: a Tailscale SSH check waits for a browser approval that may never come.
with_timeout() { if command -v timeout >/dev/null 2>&1; then timeout 30 "$@"; else "$@"; fi; }
ts_check='Tailscale SSH requires an additional check'
accept_rule_fix() {
    echo "       The hub polls unattended, so this machine shows as stale once no approval is" >&2
    echo "       current. In the Tailscale admin console (Access controls), give non-root logins" >&2
    echo "       an ssh rule with \"action\": \"accept\" (keep \"check\" for root):" >&2
    echo '         {"action": "accept", "src": ["autogroup:member"], "dst": ["autogroup:self"], "users": ["autogroup:nonroot"]}' >&2
}
errf="$(mktemp)"
trap 'rm -f "$errf"' EXIT
# Shown live (a check link can be approved while ssh waits) and kept for the checks below.
# pipefail makes probe_rc ssh's status: 255 (or 124 from timeout) means the login itself
# failed; anything else non-zero means the login worked and the command did not.
probe_rc=0
with_timeout ssh -n -o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ConnectTimeout=10 "$TARGET" \
    "test -x '$AD_PATH' && '$AD_PATH' version" 2>&1 | tee "$errf" >&2 || probe_rc=$?
checked=""
grep -qF "$ts_check" "$errf" && checked=1
if [ "$probe_rc" -eq 255 ] || [ "$probe_rc" -eq 124 ]; then
    if [ -n "$checked" ]; then
        echo "Error: the hub can only log in to $TARGET after a browser approval (Tailscale SSH 'check' mode)." >&2
        accept_rule_fix
        echo "       Then rerun join-hub.sh." >&2
    else
        echo "Error: the hub could not log in to $TARGET over SSH." >&2
    fi
    exit 1
fi
if [ -n "$checked" ]; then
    echo "Warning: the hub reached $TARGET only after a browser approval (Tailscale SSH 'check' mode)." >&2
    accept_rule_fix
fi
if [ "$probe_rc" -ne 0 ]; then
    echo "Error: the hub logged in to $TARGET but could not run $AD_PATH (exit $probe_rc). Is agent-deck installed there?" >&2
    exit 1
fi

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
if [ "$reg_rc" -ne 0 ]; then
    [ "$reg_rc" -ne 255 ] || hub_login_hint
    exit "$reg_rc"
fi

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
