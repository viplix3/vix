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
  Both fresh deploys and plain redeploys on existing hubs lacking an explicit remote_control
  key enable [web] remote_control = true by default (allowing remote session control and
  interactive SSH terminals over your private tailnet on builds that support it). Set
  remote_control = false in ~/.config/agent-deck/config.toml beforehand to keep remote
  sessions read-only (preserved across plain redeploys).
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

# Portable remote helpers: per-VM flock, atomic file restore, TOML-aware Python 3 config editor
# (using stdlib tomllib), and systemd ExecStart --stream-remotes extractor.
IFS= read -r -d '' REMOTE_HELPERS <<'REMOTE_HELPERS_EOF' || true
acquire_deploy_lock() {
    mkdir -p "$HOME/.config/agent-deck"
    chmod 700 "$HOME/.config/agent-deck"
    exec 9>"$HOME/.config/agent-deck/.deploy.lock"
    chmod 600 "$HOME/.config/agent-deck/.deploy.lock"
    if command -v flock >/dev/null 2>&1; then
        flock 9  # vix:allow-flock (remote VM helper; python3 fcntl fallback below)
    else
        python3 -I -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX)'
    fi
}

atomic_restore_file() {
    local src="$1" dst="$2" mode="${3:-}" tmp
    mkdir -p "$(dirname "$dst")" || return 1
    tmp="${dst}.restore.$$"
    cp -p "$src" "$tmp" || { rm -f "$tmp"; return 1; }
    if [ -n "$mode" ]; then
        chmod "$mode" "$tmp" || { rm -f "$tmp"; return 1; }
    fi
    mv -f "$tmp" "$dst" || { rm -f "$tmp"; return 1; }
}

set_toml_key() {
    python3 -I - "$1" "$2" "$3" "$4" "${5:-force}" <<'PYEOF'
import os, sys, tempfile, tomllib

sec, key, val, path, mode = sys.argv[1:6]
parent = os.path.dirname(os.path.abspath(path))
os.makedirs(parent, mode=0o700, exist_ok=True)
os.chmod(parent, 0o700)

if os.path.exists(path):
    with open(path, "r", encoding="utf-8") as fh:
        text = fh.read()
else:
    text = ""

try:
    data = tomllib.loads(text)
except Exception as exc:
    sys.stderr.write(f"Error: invalid TOML in {path}: {exc}\n")
    sys.exit(1)

existing_sec = data.get(sec)
if existing_sec is not None and not isinstance(existing_sec, dict):
    sys.stderr.write(f"Error: [{sec}] in {path} is not a TOML table\n")
    sys.exit(1)

if mode == "default" and isinstance(existing_sec, dict) and key in existing_sec:
    sys.exit(0)

def advance_state(line, ml_str, b_depth, c_depth):
    i = 0
    n = len(line)
    while i < n:
        if ml_str is not None:
            q = ml_str[0]
            if q == '"' and line[i] == "\\":
                i += 2
                continue
            if line[i] == q:
                run = 0
                while i + run < n and line[i + run] == q:
                    run += 1
                i += run
                if run >= 3:
                    ml_str = None
                continue
            i += 1
            continue
        ch = line[i]
        if ch == "#":
            break
        if line[i:i + 3] in ('"""', "'''"):
            ml_str = line[i:i + 3]
            i += 3
            continue
        if ch == '"':
            i += 1
            while i < n:
                if line[i] == "\\":
                    i += 2
                    continue
                if line[i] == '"':
                    i += 1
                    break
                i += 1
            continue
        if ch == "'":
            i += 1
            while i < n and line[i] != "'":
                i += 1
            if i < n:
                i += 1
            continue
        if ch == "[":
            b_depth += 1
        elif ch == "]":
            b_depth -= 1
        elif ch == "{":
            c_depth += 1
        elif ch == "}":
            c_depth -= 1
        i += 1
    return ml_str, b_depth, c_depth

lines = text.splitlines(keepends=True)
stmts = []
ml_str = None
b_depth = 0
c_depth = 0
idx = 0
while idx < len(lines):
    start = idx
    ml_str, b_depth, c_depth = advance_state(lines[idx], ml_str, b_depth, c_depth)
    idx += 1
    while idx < len(lines) and (ml_str is not None or b_depth > 0 or c_depth > 0):
        ml_str, b_depth, c_depth = advance_state(lines[idx], ml_str, b_depth, c_depth)
        idx += 1
    stmts.append((start, idx))

in_root = True
in_sec = False
found_sec = False
sec_insert_idx = None
root_dotted_idx = None
inline_table_seen = False
replace_span = None
replace_line = None

for start, end in stmts:
    stmt_text = "".join(lines[start:end])
    stripped = stmt_text.lstrip()
    if not stripped or stripped.startswith("#"):
        continue
    if stripped.startswith("["):
        in_root = False
        if stripped.startswith("[["):
            in_sec = False
        else:
            parsed_hdr = tomllib.loads(stmt_text)
            if parsed_hdr == {sec: {}}:
                in_sec = True
                found_sec = True
                sec_insert_idx = end
            else:
                in_sec = False
        continue
    parsed = tomllib.loads(stmt_text)
    if in_sec:
        sec_insert_idx = end
        if key in parsed:
            replace_span = (start, end)
            replace_line = f"{key} = {val}\n"
            break
    elif in_root and sec in parsed and isinstance(parsed[sec], dict):
        rhs = stmt_text.split("=", 1)[1].lstrip() if "=" in stmt_text else ""
        if rhs.startswith("{"):
            inline_table_seen = True
        else:
            root_dotted_idx = end
            if key in parsed[sec] and len(parsed) == 1 and len(parsed[sec]) == 1:
                replace_span = (start, end)
                replace_line = f"{sec}.{key} = {val}\n"
                break

if replace_span is None and not found_sec and root_dotted_idx is None and inline_table_seen:
    sys.stderr.write(f"Error: [{sec}] in {path} is defined as an inline table ({sec} = {{ ... }}); convert it to a standard [{sec}] table before updating.\n")
    sys.exit(1)

new_lines = list(lines)
if replace_span is not None:
    s, e = replace_span
    new_lines[s:e] = [replace_line]
elif found_sec and sec_insert_idx is not None:
    if sec_insert_idx > 0 and not new_lines[sec_insert_idx - 1].endswith("\n"):
        new_lines[sec_insert_idx - 1] += "\n"
    new_lines.insert(sec_insert_idx, f"{key} = {val}\n")
elif root_dotted_idx is not None:
    if not new_lines[root_dotted_idx - 1].endswith("\n"):
        new_lines[root_dotted_idx - 1] += "\n"
    new_lines.insert(root_dotted_idx, f"{sec}.{key} = {val}\n")
else:
    if new_lines and not new_lines[-1].endswith("\n"):
        new_lines[-1] += "\n"
    if new_lines and new_lines[-1].strip() != "":
        new_lines.append("\n")
    new_lines.append(f"[{sec}]\n")
    new_lines.append(f"{key} = {val}\n")

new_text = "".join(new_lines)
try:
    validated = tomllib.loads(new_text)
except Exception as exc:
    sys.stderr.write(f"Error: resulting TOML for {path} failed validation: {exc}\n")
    sys.exit(1)

if not isinstance(validated.get(sec), dict) or key not in validated[sec]:
    sys.stderr.write(f"Error: failed to verify [{sec}].{key} in {path}\n")
    sys.exit(1)

fd, tmp_path = tempfile.mkstemp(prefix=".config.toml.", dir=parent)
try:
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(new_text)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp_path, path)
except BaseException:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    raise
PYEOF
}

toml_is_false() {
    python3 -I - "$1" "$2" "$3" <<'PYEOF'
import os, sys, tomllib

sec, key, path = sys.argv[1:4]
if not os.path.exists(path):
    sys.exit(1)
try:
    with open(path, "r", encoding="utf-8") as fh:
        data = tomllib.loads(fh.read())
except Exception as exc:
    sys.stderr.write(f"Error: failed to parse {path} as TOML: {exc}\n")
    sys.exit(2)
tbl = data.get(sec)
sys.exit(0 if isinstance(tbl, dict) and tbl.get(key) is False else 1)
PYEOF
}

extract_stream_remotes() {
    python3 -I - "$1" <<'PYEOF'
import os, re, shlex, sys

unit_path = sys.argv[1]
if not os.path.exists(unit_path):
    sys.exit(0)

with open(unit_path, "r", encoding="utf-8") as fh:
    raw_lines = fh.readlines()

in_service = False
exec_vals = []
buf = None
for raw in raw_lines:
    line = raw.rstrip("\r\n")
    if buf is None:
        stripped = line.lstrip()
        if not stripped or stripped[0] in ("#", ";"):
            continue
        if stripped.startswith("[") and stripped.endswith("]"):
            in_service = (stripped == "[Service]")
            continue
        if not in_service:
            continue
        if line.endswith("\\"):
            buf = line[:-1] + " "
            continue
        logical = line
    else:
        if line.endswith("\\"):
            buf += line[:-1] + " "
            continue
        logical = buf + line
        buf = None

    m = re.match(r"^\s*ExecStart\s*=\s*(.*)$", logical)
    if m:
        val = m.group(1).strip()
        if not val:
            exec_vals.clear()
        else:
            exec_vals.append(val)

if buf is not None:
    m = re.match(r"^\s*ExecStart\s*=\s*(.*)$", buf)
    if m and m.group(1).strip():
        exec_vals.append(m.group(1).strip())

sr_val = None
for cmd in exec_vals:
    try:
        tokens = shlex.split(cmd, posix=True)
    except ValueError:
        continue
    i = 0
    while i < len(tokens):
        tok = tokens[i]
        if tok == "--stream-remotes" and i + 1 < len(tokens):
            sr_val = tokens[i + 1]
            i += 2
            continue
        if tok.startswith("--stream-remotes="):
            sr_val = tok.split("=", 1)[1]
        i += 1

if sr_val and "\n" not in sr_val and "\r" not in sr_val:
    parts = [p.strip() for p in sr_val.split(",")]
    if parts and all(re.fullmatch(r"[A-Za-z0-9._:@/+-]+", p) for p in parts):
        sr_val = ",".join(parts)
    if re.fullmatch(r"[A-Za-z0-9,._:@/+-]+", sr_val):
        sys.stdout.write(f"--stream-remotes {sr_val}\n")
    else:
        escaped = sr_val.replace("\\", "\\\\").replace('"', '\\"')
        sys.stdout.write(f'--stream-remotes "{escaped}"\n')
PYEOF
}
REMOTE_HELPERS_EOF

IFS= read -r -d '' REMOTE_UPDATE_BODY <<'REMOTE_UPDATE_EOF' || true
STAGE_BIN="$HOME/$STAGE_REL"
CUR_BIN="$HOME/.local/bin/agent-deck"
CFG="$HOME/.config/agent-deck/config.toml"
BACKUP_DIR=""
KEEP_BACKUP_DIR=0
ROLLBACK_OK=1
ROLLBACK_RAN=0
COMMITTED=0
cleanup_remote() {
    rm -f "$STAGE_BIN"
    if [ "$COMMITTED" -eq 0 ] && [ "$ROLLBACK_RAN" -eq 0 ] && [ "$KEEP_BACKUP_DIR" -eq 1 ] && [ -n "$BACKUP_DIR" ]; then
        restore_update_timer || true
        echo "Error: interrupted before commit; backups preserved in ${BACKUP_DIR}" >&2
    fi
    if [ -n "$BACKUP_DIR" ] && [ "$KEEP_BACKUP_DIR" -eq 0 ]; then
        rm -rf "$BACKUP_DIR"
    fi
}
trap cleanup_remote EXIT

chmod 755 "$STAGE_BIN"
if ! "$STAGE_BIN" --version >/dev/null 2>&1; then
    rm -f "$STAGE_BIN"
    echo 'Error: uploaded binary failed --version smoke check; existing binary left untouched.' >&2
    exit 1
fi

acquire_deploy_lock

TIMER_WAS_ENABLED=0
TIMER_WAS_ACTIVE=0
if systemctl --user is-enabled agent-deck-autoupdate.timer >/dev/null 2>&1; then
    TIMER_WAS_ENABLED=1
fi
if systemctl --user is-active agent-deck-autoupdate.timer >/dev/null 2>&1; then
    TIMER_WAS_ACTIVE=1
fi
systemctl --user disable --now agent-deck-autoupdate.timer 2>/dev/null || true
systemctl --user stop agent-deck-autoupdate.service 2>/dev/null || true
if systemctl --user is-active agent-deck-autoupdate.timer >/dev/null 2>&1; then
    echo 'warn: agent-deck-autoupdate.timer is still active (auto_install=false still blocks installs)' >&2
fi

restore_update_timer() {
    local timer_ok=1
    if [ "$TIMER_WAS_ENABLED" -eq 1 ]; then
        systemctl --user enable agent-deck-autoupdate.timer 2>/dev/null || timer_ok=0
    elif [ "$TIMER_WAS_ACTIVE" -eq 1 ]; then
        systemctl --user disable agent-deck-autoupdate.timer 2>/dev/null || timer_ok=0
    else
        systemctl --user disable agent-deck-autoupdate.timer 2>/dev/null || true
    fi
    if [ "$TIMER_WAS_ACTIVE" -eq 1 ]; then
        systemctl --user start agent-deck-autoupdate.timer 2>/dev/null || timer_ok=0
    elif [ "$TIMER_WAS_ENABLED" -eq 1 ]; then
        systemctl --user stop agent-deck-autoupdate.timer 2>/dev/null || timer_ok=0
    else
        systemctl --user stop agent-deck-autoupdate.timer 2>/dev/null || true
    fi
    [ "$timer_ok" -eq 1 ]
}

backup_ok=1
BACKUP_DIR="$(mktemp -d)" || backup_ok=0
if [ "$backup_ok" -eq 1 ]; then
    chmod 700 "$BACKUP_DIR" || backup_ok=0
fi
HAD_BIN=0
HAD_CFG=0
if [ "$backup_ok" -eq 1 ] && [ -f "$CUR_BIN" ]; then
    HAD_BIN=1
    cp -p "$CUR_BIN" "$BACKUP_DIR/agent-deck" || backup_ok=0
fi
if [ "$backup_ok" -eq 1 ] && [ -f "$CFG" ]; then
    HAD_CFG=1
    cp -p "$CFG" "$BACKUP_DIR/config.toml" || backup_ok=0
fi
if [ "$backup_ok" -ne 1 ]; then
    rm -f "$STAGE_BIN"
    if restore_update_timer; then
        echo 'Error: failed to create pre-update backups; restored timer state without modifying agent-deck or config.toml.' >&2
    else
        echo 'Error: failed to create pre-update backups and failed to restore timer state (agent-deck and config.toml were not modified).' >&2
    fi
    exit 1
fi

rollback_update() {
    local bin_swapped="${1:-0}"
    local files_ok=1
    ROLLBACK_RAN=1
    ROLLBACK_OK=1
    if [ "$HAD_CFG" -eq 1 ]; then
        atomic_restore_file "$BACKUP_DIR/config.toml" "$CFG" 600 || files_ok=0
    else
        rm -f "$CFG" || files_ok=0
    fi
    if [ "$bin_swapped" -eq 1 ]; then
        if [ "$HAD_BIN" -eq 1 ]; then
            atomic_restore_file "$BACKUP_DIR/agent-deck" "$CUR_BIN" || files_ok=0
        else
            rm -f "$CUR_BIN" || files_ok=0
        fi
    fi
    [ "$files_ok" -eq 1 ] || ROLLBACK_OK=0
    restore_update_timer || ROLLBACK_OK=0
    rm -f "$STAGE_BIN"
    if [ "$bin_swapped" -eq 1 ] && [ "$files_ok" -eq 1 ]; then
        systemctl --user restart agent-deck-web.service >/dev/null 2>&1 || true
    fi
    if [ "$ROLLBACK_OK" -eq 1 ]; then
        KEEP_BACKUP_DIR=0
    else
        KEEP_BACKUP_DIR=1
        echo "Error: rollback was incomplete; backups preserved in ${BACKUP_DIR}" >&2
    fi
}

# Preserve backups if an abrupt signal (SIGHUP/SIGTERM) interrupts mid-transaction.
KEEP_BACKUP_DIR=1
cfg_ok=1
set_toml_key web phone_view true "$CFG" default || cfg_ok=0
if [ "$cfg_ok" -eq 1 ]; then
    set_toml_key web remote_control true "$CFG" force || cfg_ok=0
fi
if [ "$cfg_ok" -eq 1 ]; then
    set_toml_key updates auto_install false "$CFG" force || cfg_ok=0
fi
if [ "$cfg_ok" -ne 1 ]; then
    rollback_update 0
    if [ "$ROLLBACK_OK" -eq 1 ]; then
        echo 'Error: failed to update config.toml; restored config.toml and timer state without replacing agent-deck.' >&2
    else
        echo "Error: failed to update config.toml; rollback incomplete (backups preserved in ${BACKUP_DIR})." >&2
    fi
    exit 1
fi

if ! mv -f "$STAGE_BIN" "$CUR_BIN"; then
    rollback_update 0
    if [ "$ROLLBACK_OK" -eq 1 ]; then
        echo 'Error: failed to install uploaded binary; restored config.toml and timer state.' >&2
    else
        echo "Error: failed to install uploaded binary; rollback incomplete (backups preserved in ${BACKUP_DIR})." >&2
    fi
    exit 1
fi

restart_ok=1
if ! systemctl --user restart agent-deck-web.service; then
    restart_ok=0
fi
sleep 2
active_status=""
active_ok=1
if ! active_status="$(systemctl --user is-active agent-deck-web.service 2>/dev/null)"; then
    active_ok=0
fi
if [ "$restart_ok" -ne 1 ] || [ "$active_ok" -ne 1 ]; then
    rollback_update 1
    if [ "$ROLLBACK_OK" -eq 1 ]; then
        echo "Error: agent-deck-web.service failed after binary update (restart_ok=${restart_ok}, active_ok=${active_ok}); rolled back binary, config.toml, and timer state." >&2
    else
        echo "Error: agent-deck-web.service failed after binary update (restart_ok=${restart_ok}, active_ok=${active_ok}); rollback incomplete (backups preserved in ${BACKUP_DIR})." >&2
    fi
    exit 1
fi

COMMITTED=1
KEEP_BACKUP_DIR=0
rm -rf "$BACKUP_DIR"
BACKUP_DIR=""
exec 9>&-
printf '%s\n' "$active_status"
REMOTE_UPDATE_EOF

IFS= read -r -d '' REMOTE_DEPLOY_STEP1_BODY <<'REMOTE_DEPLOY_STEP1_EOF' || true
sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tmux jq git curl python3
command -v tailscale >/dev/null 2>&1 || curl -fsSL https://tailscale.com/install.sh | sudo sh
if [ "$USE_FORK_BIN" -eq 1 ]; then
    STAGE_BIN="$HOME/$STAGE_REL"
    chmod 755 "$STAGE_BIN"
    if ! "$STAGE_BIN" --version >/dev/null 2>&1; then
        rm -f "$STAGE_BIN"
        echo 'Error: uploaded binary failed --version smoke check; existing binary left untouched.' >&2
        exit 1
    fi
else
    acquire_deploy_lock
    if [ ! -x "$HOME/.local/bin/agent-deck" ]; then
        curl -fsSL https://raw.githubusercontent.com/asheshgoplani/agent-deck/main/install.sh \
            | bash -s -- --dir "$HOME/.local/bin" --non-interactive --skip-tmux-config
    fi
    exec 9>&-
fi
grep -qF '$HOME/.local/bin' "$HOME/.bashrc" 2>/dev/null || echo 'export PATH="$HOME/.local/bin:$PATH"' >> "$HOME/.bashrc"
test -f "$HOME/.ssh/id_ed25519" || ssh-keygen -t ed25519 -N '' -C 'agent-deck-hub' -f "$HOME/.ssh/id_ed25519" >/dev/null
sudo loginctl enable-linger "$USER"
REMOTE_DEPLOY_STEP1_EOF

IFS= read -r -d '' REMOTE_DEPLOY_STEP3_BODY <<'REMOTE_DEPLOY_STEP3_EOF' || true
CUR_BIN="$HOME/.local/bin/agent-deck"
STAGE_BIN=""
if [ "$USE_FORK_BIN" -eq 1 ]; then
    STAGE_BIN="$HOME/$STAGE_REL"
fi
CFG="$HOME/.config/agent-deck/config.toml"
UNIT_DIR="$HOME/.config/systemd/user"
UNIT_FILE="$UNIT_DIR/agent-deck-web.service"
DROPIN_DIR="$UNIT_DIR/agent-deck-autoupdate.service.d"
DROPIN_FILE="$DROPIN_DIR/restart-web.conf"
BACKUP_DIR=""
KEEP_BACKUP_DIR=0
ROLLBACK_OK=1
ROLLBACK_RAN=0
COMMITTED=0
cleanup_remote() {
    if [ -n "$STAGE_BIN" ]; then
        rm -f "$STAGE_BIN"
    fi
    if [ "$COMMITTED" -eq 0 ] && [ "$ROLLBACK_RAN" -eq 0 ] && [ "$KEEP_BACKUP_DIR" -eq 1 ] && [ -n "$BACKUP_DIR" ]; then
        restore_deploy_timer || true
        echo "Error: interrupted before commit; backups preserved in ${BACKUP_DIR}" >&2
    fi
    if [ -n "$BACKUP_DIR" ] && [ "$KEEP_BACKUP_DIR" -eq 0 ]; then
        rm -rf "$BACKUP_DIR"
    fi
}
trap cleanup_remote EXIT

TS_HOST="$(tailscale status --self --json | jq -r '.Self.DNSName | rtrimstr(".")')"

acquire_deploy_lock

TIMER_WAS_ENABLED=0
TIMER_WAS_ACTIVE=0
if systemctl --user is-enabled agent-deck-autoupdate.timer >/dev/null 2>&1; then
    TIMER_WAS_ENABLED=1
fi
if systemctl --user is-active agent-deck-autoupdate.timer >/dev/null 2>&1; then
    TIMER_WAS_ACTIVE=1
fi
if [ "$USE_FORK_BIN" -eq 1 ]; then
    systemctl --user disable --now agent-deck-autoupdate.timer >/dev/null 2>&1 || true
    systemctl --user stop agent-deck-autoupdate.service >/dev/null 2>&1 || true
    if systemctl --user is-active agent-deck-autoupdate.timer >/dev/null 2>&1; then
        echo 'warn: agent-deck-autoupdate.timer is still active (auto_install=false still blocks installs)' >&2
    fi
else
    systemctl --user stop agent-deck-autoupdate.timer >/dev/null 2>&1 || true
    systemctl --user stop agent-deck-autoupdate.service >/dev/null 2>&1 || true
fi

restore_deploy_timer() {
    local timer_ok=1
    if [ "$TIMER_WAS_ENABLED" -eq 1 ]; then
        systemctl --user enable agent-deck-autoupdate.timer >/dev/null 2>&1 || timer_ok=0
    elif [ "$TIMER_WAS_ACTIVE" -eq 1 ]; then
        systemctl --user disable agent-deck-autoupdate.timer >/dev/null 2>&1 || timer_ok=0
    else
        systemctl --user disable agent-deck-autoupdate.timer >/dev/null 2>&1 || true
    fi
    if [ "$TIMER_WAS_ACTIVE" -eq 1 ]; then
        systemctl --user start agent-deck-autoupdate.timer >/dev/null 2>&1 || timer_ok=0
    elif [ "$TIMER_WAS_ENABLED" -eq 1 ]; then
        systemctl --user stop agent-deck-autoupdate.timer >/dev/null 2>&1 || timer_ok=0
    else
        systemctl --user stop agent-deck-autoupdate.timer >/dev/null 2>&1 || true
    fi
    [ "$timer_ok" -eq 1 ]
}

backup_ok=1
BACKUP_DIR="$(mktemp -d)" || backup_ok=0
if [ "$backup_ok" -eq 1 ]; then
    chmod 700 "$BACKUP_DIR" || backup_ok=0
fi
HAD_BIN=0
HAD_CFG=0
HAD_UNIT=0
HAD_DROPIN=0
if [ "$backup_ok" -eq 1 ] && [ -f "$CUR_BIN" ]; then
    HAD_BIN=1
    cp -p "$CUR_BIN" "$BACKUP_DIR/agent-deck" || backup_ok=0
fi
if [ "$backup_ok" -eq 1 ] && [ -f "$CFG" ]; then
    HAD_CFG=1
    cp -p "$CFG" "$BACKUP_DIR/config.toml" || backup_ok=0
fi
if [ "$backup_ok" -eq 1 ] && [ -f "$UNIT_FILE" ]; then
    HAD_UNIT=1
    cp -p "$UNIT_FILE" "$BACKUP_DIR/agent-deck-web.service" || backup_ok=0
fi
if [ "$backup_ok" -eq 1 ] && [ -f "$DROPIN_FILE" ]; then
    HAD_DROPIN=1
    cp -p "$DROPIN_FILE" "$BACKUP_DIR/restart-web.conf" || backup_ok=0
fi
if [ "$backup_ok" -ne 1 ]; then
    if [ -n "$STAGE_BIN" ]; then
        rm -f "$STAGE_BIN"
    fi
    if restore_deploy_timer; then
        echo 'Error: failed to create pre-deploy backups; restored timer state without modifying existing files.' >&2
    else
        echo 'Error: failed to create pre-deploy backups and failed to restore timer state (existing files were not modified).' >&2
    fi
    exit 1
fi

rollback_deploy() {
    local bin_swapped="${1:-0}" unit_written="${2:-0}" service_touched="${3:-0}"
    local files_ok=1
    ROLLBACK_RAN=1
    ROLLBACK_OK=1
    if [ "$HAD_CFG" -eq 1 ]; then
        atomic_restore_file "$BACKUP_DIR/config.toml" "$CFG" 600 || files_ok=0
    else
        rm -f "$CFG" || files_ok=0
    fi
    if [ "$bin_swapped" -eq 1 ]; then
        if [ "$HAD_BIN" -eq 1 ]; then
            atomic_restore_file "$BACKUP_DIR/agent-deck" "$CUR_BIN" || files_ok=0
        else
            rm -f "$CUR_BIN" || files_ok=0
        fi
    fi
    if [ "$unit_written" -eq 1 ]; then
        if [ "$HAD_UNIT" -eq 1 ]; then
            atomic_restore_file "$BACKUP_DIR/agent-deck-web.service" "$UNIT_FILE" || files_ok=0
        else
            systemctl --user disable --now agent-deck-web.service >/dev/null 2>&1 || true
            rm -f "$UNIT_FILE" || files_ok=0
        fi
        if [ "$HAD_DROPIN" -eq 1 ]; then
            atomic_restore_file "$BACKUP_DIR/restart-web.conf" "$DROPIN_FILE" || files_ok=0
        else
            rm -f "$DROPIN_FILE" || files_ok=0
        fi
        systemctl --user daemon-reload >/dev/null 2>&1 || true
    fi
    [ "$files_ok" -eq 1 ] || ROLLBACK_OK=0
    restore_deploy_timer || ROLLBACK_OK=0
    if [ -n "$STAGE_BIN" ]; then
        rm -f "$STAGE_BIN"
    fi
    if [ "$service_touched" -eq 1 ] && [ "$HAD_UNIT" -eq 1 ] && [ "$files_ok" -eq 1 ]; then
        systemctl --user restart agent-deck-web.service >/dev/null 2>&1 || true
    fi
    if [ "$ROLLBACK_OK" -eq 1 ]; then
        KEEP_BACKUP_DIR=0
    else
        KEEP_BACKUP_DIR=1
        echo "Error: rollback was incomplete; backups preserved in ${BACKUP_DIR}" >&2
    fi
}

# Preserve backups if an abrupt signal (SIGHUP/SIGTERM) interrupts mid-transaction.
KEEP_BACKUP_DIR=1
cfg_ok=1
set_toml_key web phone_view true "$CFG" default || cfg_ok=0
if [ "$cfg_ok" -eq 1 ]; then
    if [ "$USE_FORK_BIN" -eq 1 ]; then
        set_toml_key web remote_control true "$CFG" force || cfg_ok=0
        if [ "$cfg_ok" -eq 1 ]; then
            set_toml_key updates auto_install false "$CFG" force || cfg_ok=0
        fi
    else
        set_toml_key web remote_control true "$CFG" default || cfg_ok=0
        if [ "$cfg_ok" -eq 1 ]; then
            set_toml_key updates auto_install true "$CFG" default || cfg_ok=0
        fi
    fi
fi
if [ "$cfg_ok" -eq 1 ]; then
    set_toml_key updates auto_restart true "$CFG" default || cfg_ok=0
fi
if [ "$cfg_ok" -ne 1 ]; then
    rollback_deploy 0 0 0
    if [ "$ROLLBACK_OK" -eq 1 ]; then
        echo 'Error: failed to update config.toml; rolled back changes.' >&2
    else
        echo "Error: failed to update config.toml; rollback incomplete (backups preserved in ${BACKUP_DIR})." >&2
    fi
    exit 1
fi

bin_swapped=0
if [ "$USE_FORK_BIN" -eq 1 ]; then
    if ! mv -f "$STAGE_BIN" "$CUR_BIN"; then
        rollback_deploy 0 0 0
        if [ "$ROLLBACK_OK" -eq 1 ]; then
            echo 'Error: failed to install uploaded binary; rolled back config.toml and timer state.' >&2
        else
            echo "Error: failed to install uploaded binary; rollback incomplete (backups preserved in ${BACKUP_DIR})." >&2
        fi
        exit 1
    fi
    bin_swapped=1
fi

if ! mkdir -p "$UNIT_DIR" "$DROPIN_DIR"; then
    rollback_deploy "$bin_swapped" 0 0
    if [ "$ROLLBACK_OK" -eq 1 ]; then
        echo 'Error: failed to create systemd unit directories; rolled back changes.' >&2
    else
        echo "Error: failed to create systemd unit directories; rollback incomplete (backups preserved in ${BACKUP_DIR})." >&2
    fi
    exit 1
fi
STREAM_REMOTES_ARG=""
if [ -f "$UNIT_FILE" ]; then
    existing_sr="$(extract_stream_remotes "$UNIT_FILE" || true)"
    if [ -n "$existing_sr" ]; then
        STREAM_REMOTES_ARG=" ${existing_sr}"
    fi
fi

unit_ok=1
cat > "$UNIT_FILE" <<UNIT_EOF || unit_ok=0
[Unit]
Description=Agent Deck Cloud Hub
After=network.target

[Service]
Type=simple
ExecStart=$HOME/.local/bin/agent-deck web --no-tui --phone-view --push --listen 127.0.0.1:8420 --allowed-host ${TS_HOST}${STREAM_REMOTES_ARG}
Restart=on-failure
RestartSec=3
Environment=PATH=$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin

[Install]
WantedBy=default.target
UNIT_EOF
if [ "$unit_ok" -eq 1 ]; then
    # Restart the headless web service automatically whenever agent-deck self-updates
    cat > "$DROPIN_FILE" <<'DROPIN_EOF' || unit_ok=0
[Service]
ExecStartPost=-/usr/bin/systemctl --user try-restart agent-deck-web.service
DROPIN_EOF
fi
if [ "$unit_ok" -ne 1 ]; then
    rollback_deploy "$bin_swapped" 1 0
    if [ "$ROLLBACK_OK" -eq 1 ]; then
        echo 'Error: failed to write systemd unit files; rolled back changes.' >&2
    else
        echo "Error: failed to write systemd unit files; rollback incomplete (backups preserved in ${BACKUP_DIR})." >&2
    fi
    exit 1
fi

reload_ok=1
systemctl --user daemon-reload >/dev/null || reload_ok=0
if [ "$reload_ok" -eq 1 ]; then
    systemctl --user enable agent-deck-web.service >/dev/null || reload_ok=0
fi
restart_ok=0
if [ "$reload_ok" -eq 1 ]; then
    restart_ok=1
    systemctl --user restart agent-deck-web.service >/dev/null || restart_ok=0
fi
sleep 2
active_ok=1
if ! systemctl --user is-active agent-deck-web.service >/dev/null 2>&1; then
    active_ok=0
fi
if [ "$reload_ok" -ne 1 ] || [ "$restart_ok" -ne 1 ] || [ "$active_ok" -ne 1 ]; then
    rollback_deploy "$bin_swapped" 1 1
    if [ "$ROLLBACK_OK" -eq 1 ]; then
        echo "Error: agent-deck-web.service failed during deploy (reload_ok=${reload_ok}, restart_ok=${restart_ok}, active_ok=${active_ok}); rolled back changes." >&2
    else
        echo "Error: agent-deck-web.service failed during deploy (reload_ok=${reload_ok}, restart_ok=${restart_ok}, active_ok=${active_ok}); rollback incomplete (backups preserved in ${BACKUP_DIR})." >&2
    fi
    exit 1
fi

COMMITTED=1
KEEP_BACKUP_DIR=0
rm -rf "$BACKUP_DIR"
BACKUP_DIR=""
if [ "$USE_FORK_BIN" -eq 0 ]; then
    if toml_is_false updates auto_install "$CFG"; then
        systemctl --user disable --now agent-deck-autoupdate.timer >/dev/null 2>&1 || true
        systemctl --user stop agent-deck-autoupdate.service >/dev/null 2>&1 || true
        if systemctl --user is-active agent-deck-autoupdate.timer >/dev/null 2>&1; then
            echo 'warn: agent-deck-autoupdate.timer is still active (auto_install=false still blocks installs)' >&2
        fi
    else
        "$CUR_BIN" update --install-timer >/dev/null 2>&1 || true
        if [ "$TIMER_WAS_ACTIVE" -eq 1 ]; then
            systemctl --user start agent-deck-autoupdate.timer >/dev/null 2>&1 || true
        fi
    fi
fi
sudo tailscale serve --bg 8420 >/dev/null
exec 9>&-
printf '%s\t%s\t%s\n' "$USER" "$TS_HOST" "$(cat "$HOME/.ssh/id_ed25519.pub")"
REMOTE_DEPLOY_STEP3_EOF

case "$ACTION" in
    update-binary)
        STAGE_REL=".local/bin/.agent-deck.new.$$.${RANDOM}"
        echo "==> Uploading fork binary to $VM_NAME ($PROJECT / $ZONE)"
        gssh 'mkdir -p "$HOME/.local/bin"'
        if ! gscp "$BINARY_PATH" "$STAGE_REL"; then
            gssh "rm -f \"\$HOME/${STAGE_REL}\"" >/dev/null 2>&1 || true
            exit 1
        fi
        gssh "set -euo pipefail
STAGE_REL='${STAGE_REL}'
${REMOTE_HELPERS}
${REMOTE_UPDATE_BODY}"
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

echo "==> Installing tmux, jq, python3, Tailscale, and agent-deck on $VM_NAME"
USE_FORK_BIN=0
STAGE_REL=""
STAGE_UPLOADED=0
cleanup_remote_stage() {
    if [ "${STAGE_UPLOADED:-0}" -eq 1 ] && [ -n "${STAGE_REL:-}" ]; then
        gssh "rm -f \"\$HOME/${STAGE_REL}\"" >/dev/null 2>&1 || true
    fi
}
trap cleanup_remote_stage EXIT
if [ -n "$BINARY_PATH" ]; then
    USE_FORK_BIN=1
    STAGE_REL=".local/bin/.agent-deck.new.$$.${RANDOM}"
    gssh 'mkdir -p "$HOME/.local/bin"'
    STAGE_UPLOADED=1
    gscp "$BINARY_PATH" "$STAGE_REL"
fi
gssh "set -euo pipefail
USE_FORK_BIN=${USE_FORK_BIN}
STAGE_REL='${STAGE_REL}'
${REMOTE_HELPERS}
${REMOTE_DEPLOY_STEP1_BODY}"

echo "==> Connecting $VM_NAME to Tailscale (click the link if prompted)"
gssh 'sudo tailscale up --ssh && sudo tailscale set --auto-update'

echo "==> Starting agent-deck-web.service, auto-update policy, and private Tailscale Serve"
HUB_META=$(gssh "set -euo pipefail
USE_FORK_BIN=${USE_FORK_BIN}
STAGE_REL='${STAGE_REL}'
${REMOTE_HELPERS}
${REMOTE_DEPLOY_STEP3_BODY}")
STAGE_UPLOADED=0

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
