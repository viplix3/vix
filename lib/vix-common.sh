#!/usr/bin/env bash
# Shared shell helpers for vix: config loading (caller env > config.env),
# AUTO_DIR detection, profile slot lookup, default-tool allowlist, Tailscale
# hub discovery, portable locking, and the single canonical secret regex.
set -euo pipefail

if declare -F vix_load_config >/dev/null 2>&1; then
    return 0
fi

# Single source of truth for secret/credential scanning across checks, hooks,
# CI, and vix memory. Enforced unique by checks/rules/05-single-secret-pattern.sh.
# shellcheck disable=SC2034
VIX_SECRET_PATTERN='BEGIN ([A-Z]+ )?PRIVATE KEY|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-(ant|proj)-[A-Za-z0-9_-]{20,}|AKIA[0-9A-Z]{16}|glpat-[A-Za-z0-9_-]{16,}|tskey-[A-Za-z0-9_-]{12,}|xox[baprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z_-]{35}'

# vix_load_config [include_memory_env]:
#   Sources agent-ctl/config.env then vix/config.env (and vix/memory.env when $1=1),
#   preserving non-empty caller env overrides for path/profile/hub settings and
#   presence-preserving explicit opt-out switches (VIX_REMOTE_CONTROL*, VIX_ALLOW_DEFAULT_TOOLS).
#   Populates CFG_BASE, AUTO_DIR, and AUTO_PROFILE.
vix_load_config() {
    local include_mem="${1:-0}"
    CFG_BASE="${XDG_CONFIG_HOME:-$HOME/.config}"

    local _v_auto_dir="${VIX_AUTO_PROFILE_DIR:-}"
    local _v_auto_prof="${VIX_AUTO_PROFILE:-}"
    local _v_leg_dir="${AGENT_CTL_WORK_DIR:-}"
    local _v_leg_prof="${AGENT_CTL_WORK_ACCOUNT:-}"
    local _v_mem_dir="${VIX_MEMORY_DIR:-}"
    local _v_mem_peers="${VIX_MEMORY_PEERS:-}"
    local _v_mem_profs="${VIX_MEMORY_SYNC_PROFILES:-}"
    local _v_mem_auto="${VIX_MEMORY_AUTO_INJECT:-}"
    local _v_host_id="${VIX_HOST_ID:-}"
    local _h_rc="${VIX_REMOTE_CONTROL+1}" _v_rc="${VIX_REMOTE_CONTROL:-}"
    local _h_agy_rc="${VIX_AGY_REMOTE_CONTROL+1}" _v_agy_rc="${VIX_AGY_REMOTE_CONTROL:-}"
    local _h_claude_rc="${VIX_CLAUDE_REMOTE_CONTROL+1}" _v_claude_rc="${VIX_CLAUDE_REMOTE_CONTROL:-}"
    local _h_allow_def="${VIX_ALLOW_DEFAULT_TOOLS+1}" _v_allow_def="${VIX_ALLOW_DEFAULT_TOOLS:-}"
    local _v_agy_wdir="${VIX_AGY_WORK_DATA_DIR:-}"
    local _v_hub_ssh="${VIX_HUB_SSH:-}"
    local _v_hub_user="${VIX_HUB_USER:-}"
    local _v_leg_hub="${AGENT_CTL_HUB_SSH:-}"
    local _v_plain_hub="${HUB_SSH:-}"

    # shellcheck disable=SC1090,SC1091
    [ -f "${CFG_BASE}/agent-ctl/config.env" ] && source "${CFG_BASE}/agent-ctl/config.env"
    # shellcheck disable=SC1090,SC1091
    [ -f "${CFG_BASE}/vix/config.env" ] && source "${CFG_BASE}/vix/config.env"
    if [ "$include_mem" = "1" ]; then
        # shellcheck disable=SC1090,SC1091
        [ -f "${CFG_BASE}/vix/memory.env" ] && source "${CFG_BASE}/vix/memory.env"
    fi

    [ -n "$_v_auto_dir" ] && VIX_AUTO_PROFILE_DIR="$_v_auto_dir"
    [ -n "$_v_auto_prof" ] && VIX_AUTO_PROFILE="$_v_auto_prof"
    [ -n "$_v_leg_dir" ] && AGENT_CTL_WORK_DIR="$_v_leg_dir"
    [ -n "$_v_leg_prof" ] && AGENT_CTL_WORK_ACCOUNT="$_v_leg_prof"
    [ -n "$_v_mem_dir" ] && VIX_MEMORY_DIR="$_v_mem_dir"
    [ -n "$_v_mem_peers" ] && VIX_MEMORY_PEERS="$_v_mem_peers"
    [ -n "$_v_mem_profs" ] && VIX_MEMORY_SYNC_PROFILES="$_v_mem_profs"
    [ -n "$_v_mem_auto" ] && VIX_MEMORY_AUTO_INJECT="$_v_mem_auto"
    [ -n "$_v_host_id" ] && VIX_HOST_ID="$_v_host_id"
    [ -n "$_h_rc" ] && VIX_REMOTE_CONTROL="$_v_rc"
    [ -n "$_h_agy_rc" ] && VIX_AGY_REMOTE_CONTROL="$_v_agy_rc"
    [ -n "$_h_claude_rc" ] && VIX_CLAUDE_REMOTE_CONTROL="$_v_claude_rc"
    [ -n "$_h_allow_def" ] && VIX_ALLOW_DEFAULT_TOOLS="$_v_allow_def"
    [ -n "$_v_agy_wdir" ] && VIX_AGY_WORK_DATA_DIR="$_v_agy_wdir"
    [ -n "$_v_hub_ssh" ] && VIX_HUB_SSH="$_v_hub_ssh"
    [ -n "$_v_hub_user" ] && VIX_HUB_USER="$_v_hub_user"
    [ -n "$_v_leg_hub" ] && AGENT_CTL_HUB_SSH="$_v_leg_hub"
    [ -n "$_v_plain_hub" ] && HUB_SSH="$_v_plain_hub"

    # AGENT_CTL_WORK_* are the legacy names from pre-rename agent-ctl/config.env.
    # shellcheck disable=SC2034
    AUTO_DIR="${VIX_AUTO_PROFILE_DIR:-${AGENT_CTL_WORK_DIR:-$HOME/dev/work}}"
    # shellcheck disable=SC2034
    AUTO_PROFILE="${VIX_AUTO_PROFILE:-${AGENT_CTL_WORK_ACCOUNT:-work}}"
}

vix_resolved_auto_dir() {
    local d="${1:-${AUTO_DIR:-$HOME/dev/work}}"
    if [ "$d" = "/" ]; then
        printf '/'
        return 0
    fi
    d="${d%/}"
    if [ -n "$d" ] && [ -d "$d" ]; then
        d="$(CDPATH='' cd -P "$d" && pwd)"
    fi
    printf '%s' "$d"
}

# vix_in_auto_dir [auto_dir]:
#   Returns 0 if $PWD, git toplevel, or git common dir (catching external linked
#   worktrees of a work repo) lies inside the auto-profile directory; else 1.
vix_in_auto_dir() {
    local resolved_auto resolved_pwd top_dir="" resolved_root="" resolved_common="" p
    resolved_auto="$(vix_resolved_auto_dir "${1:-${AUTO_DIR:-$HOME/dev/work}}")"
    [ -n "$resolved_auto" ] || return 1
    [ "$resolved_auto" != "/" ] || return 0
    resolved_pwd="$(pwd -P)"
    if top_dir="$(git rev-parse --show-toplevel 2>/dev/null)" && [ -n "$top_dir" ]; then
        resolved_root="$(CDPATH='' cd -P "$top_dir" && pwd)"
        resolved_common="$(CDPATH='' cd -P "$(git rev-parse --git-common-dir)" && pwd)"
    fi
    for p in "$resolved_pwd" "$resolved_root" "$resolved_common"; do
        [ -n "$p" ] || continue
        case "$p" in
            "$resolved_auto"|"$resolved_auto"/*) return 0 ;;
        esac
    done
    return 1
}

vix_expand_tilde() {
    local p="$1"
    # shellcheck disable=SC2088
    case "$p" in
        "~")   printf '%s' "$HOME" ;;
        "~/"*) printf '%s/%s' "$HOME" "${p#"~/"}" ;;
        *)     printf '%s' "$p" ;;
    esac
}

# vix_profile_slot_dir <profile> <tool>:
#   Looks up [profiles.<profile>.<tool>] (data_dir for antigravity, config_dir
#   for claude/codex) in ${XDG_CONFIG_HOME:-$HOME/.config}/agent-deck/config.toml.
#   Prints the tilde-expanded directory and returns 0 if found, 1 if absent,
#   or 2 if config.toml cannot be parsed cleanly (fail closed).
vix_profile_slot_dir() {
    local profile="$1" tool="$2" key cfg val="" rc=0
    case "$tool" in
        agy|antigravity) tool="antigravity"; key="data_dir" ;;
        claude|codex)    key="config_dir" ;;
        *) echo "Error: unknown tool '${tool}' in vix_profile_slot_dir." >&2; return 2 ;;
    esac
    cfg="${CFG_BASE:-${XDG_CONFIG_HOME:-$HOME/.config}}/agent-deck/config.toml"
    [ -f "$cfg" ] || return 1

    if command -v python3 >/dev/null 2>&1 && python3 -I -c 'import tomllib' 2>/dev/null; then
        val="$(python3 -I -c '
import sys, tomllib
path, profile, tool, key = sys.argv[1:5]
try:
    with open(path, "rb") as fh:
        data = tomllib.load(fh)
except Exception as exc:
    print(f"Error: invalid TOML in {path}: {exc}", file=sys.stderr)
    sys.exit(2)
profiles = data.get("profiles")
if not isinstance(profiles, dict):
    sys.exit(1)
entry = profiles.get(profile)
if not isinstance(entry, dict):
    sys.exit(1)
slot = entry.get(tool)
if not isinstance(slot, dict):
    sys.exit(1)
val = slot.get(key)
if isinstance(val, str) and val.strip():
    print(val.strip())
    sys.exit(0)
sys.exit(1)
' "$cfg" "$profile" "$tool" "$key")" || rc=$?
        [ "$rc" -eq 0 ] || return "$rc"
        vix_expand_tilde "$val"
        return 0
    fi

    val="$(awk -v tp="$profile" -v tt="$tool" -v tk="$key" '
        function trim(s) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); return s }
        function unquote(s) {
            s = trim(s)
            if ((s ~ /^".*"$/) || (s ~ /^\047.*\047$/)) {
                return substr(s, 2, length(s) - 2)
            }
            return s
        }
        function split_keys(s, out,    i, c, q, tok, n) {
            n = 0; q = ""; tok = ""
            for (i = 1; i <= length(s); i++) {
                c = substr(s, i, 1)
                if (q != "") {
                    tok = tok c
                    if (c == q) q = ""
                } else if (c == "\"" || c == "\047") {
                    q = c; tok = tok c
                } else if (c == ".") {
                    out[++n] = unquote(tok); tok = ""
                } else {
                    tok = tok c
                }
            }
            if (trim(tok) != "") out[++n] = unquote(tok)
            return n
        }
        function scan_value(text,    i, L, c, q) {
            i = 1; L = length(text); q = ""
            while (i <= L) {
                if (ml_quote != "") {
                    if (ml_quote == "\"\"\"" && substr(text, i, 1) == "\\") { i += 2; continue }
                    if (substr(text, i, 3) == ml_quote) { ml_quote = ""; i += 3; continue }
                    i++; continue
                }
                if (q != "") {
                    c = substr(text, i, 1)
                    if (q == "\"" && c == "\\") { i += 2; continue }
                    if (c == q) q = ""
                    i++; continue
                }
                c = substr(text, i, 1)
                if (c == "#") break
                if (substr(text, i, 3) == "\"\"\"") { ml_quote = "\"\"\""; i += 3; continue }
                if (substr(text, i, 3) == "\047\047\047") { ml_quote = "\047\047\047"; i += 3; continue }
                if (c == "\"" || c == "\047") { q = c; i++; continue }
                if (c == "[") { arr_depth++ }
                else if (c == "]") {
                    arr_depth--
                    if (arr_depth < 0) { bad = 1; return }
                }
                i++
            }
            if (q != "") bad = 1
        }
        BEGIN { in_root = 1; in_profiles = 0; in_profile = 0; in_slot = 0; seen = 0; found = ""; bad = 0; arr_depth = 0; ml_quote = "" }
        {
            if (ml_quote != "" || arr_depth > 0) {
                scan_value($0)
                if (bad) exit 2
                next
            }
            line = trim($0)
            if (line == "" || line ~ /^#/) next
            if (line ~ /^\[/) {
                in_root = 0; in_profiles = 0; in_profile = 0; in_slot = 0
                if (line ~ /^\[\[[^][]+\]\][[:space:]]*(#.*)?$/) {
                    next
                }
                if (line ~ /^\[[^][]+\][[:space:]]*(#.*)?$/) {
                    sub(/\][[:space:]]*(#.*)?$/, "", line)
                    sub(/^\[/, "", line)
                    n = split_keys(line, segs)
                    hk = ""
                    for (j = 1; j <= n; j++) hk = hk SUBSEP segs[j]
                    if (hk in tables) { bad = 1; exit 2 }
                    tables[hk] = 1
                    if (n == 3 && segs[1] == "profiles" && segs[2] == tp && segs[3] == tt) {
                        in_slot = 1
                    } else if (n == 2 && segs[1] == "profiles" && segs[2] == tp) {
                        in_profile = 1
                    } else if (n == 1 && segs[1] == "profiles") {
                        in_profiles = 1
                    }
                    next
                }
                bad = 1
                exit 2
            }
            eq = index(line, "=")
            if (eq <= 1) {
                bad = 1
                exit 2
            }
            lhs = trim(substr(line, 1, eq - 1))
            rhs = trim(substr(line, eq + 1))
            scan_value(rhs)
            if (bad) exit 2
            kn = split_keys(lhs, ksegs)
            if ((in_root && kn >= 1 && ksegs[1] == "profiles") ||
                (in_profiles && kn >= 1 && ksegs[1] == tp) ||
                (in_profile && kn >= 1 && ksegs[1] == tt)) {
                bad = 1
                exit 2
            }
            if (in_slot) {
                if (kn == 1 && ksegs[1] == tk) {
                    # Only a single-line, escape-free quoted string is decoded; anything else
                    # (duplicates, non-strings, multi-line, escapes, trailing junk) fails closed.
                    if (seen || !(rhs ~ /^"[^"\\]*"[[:space:]]*(#.*)?$/ || rhs ~ /^\047[^\047]*\047[[:space:]]*(#.*)?$/)) {
                        bad = 1
                        exit 2
                    }
                    seen = 1
                    if (rhs ~ /^"/) { sub(/^"/, "", rhs); sub(/".*$/, "", rhs) }
                    else { sub(/^\047/, "", rhs); sub(/\047.*$/, "", rhs) }
                    found = trim(rhs)
                }
            }
        }
        END {
            if (bad || arr_depth != 0 || ml_quote != "") {
                print "Error: invalid TOML in " FILENAME > "/dev/stderr"
                exit 2
            }
            if (found != "") { print found; exit 0 }
            exit 1
        }
    ' "$cfg")" || rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    vix_expand_tilde "$val"
}

# vix_tool_allows_default <tool>:
#   Returns 0 if VIX_ALLOW_DEFAULT_TOOLS explicitly permits <tool> to fall back
#   to its default login inside AUTO_DIR, 1 if not listed, or 2 if invalid.
vix_tool_allows_default() {
    local target="$1" raw="${VIX_ALLOW_DEFAULT_TOOLS:-}" line tok norm matched=0
    local tokens=()
    case "$target" in
        agy|antigravity) target="antigravity" ;;
        claude|codex) ;;
        *) echo "Error: unknown tool '${target}'." >&2; return 2 ;;
    esac
    [ -n "${raw//[[:space:],]/}" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "${line//[[:space:],]/}" ] || continue
        tokens=()
        IFS=$', \t\r' read -r -a tokens <<< "$line"
        for tok in "${tokens[@]}"; do
            [ -n "$tok" ] || continue
            case "$tok" in
                agy|antigravity) norm="antigravity" ;;
                claude|codex)    norm="$tok" ;;
                *)
                    echo "Error: invalid tool '${tok}' in VIX_ALLOW_DEFAULT_TOOLS (expected claude, agy, antigravity, or codex)." >&2
                    return 2
                    ;;
            esac
            [ "$norm" = "$target" ] && matched=1
        done
    done <<< "$raw"
    [ "$matched" -eq 1 ]
}

vix_find_tailscale() {
    local ts_bin
    ts_bin="$(command -v tailscale || true)"
    if [ -z "$ts_bin" ] && [ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]; then
        ts_bin="/Applications/Tailscale.app/Contents/MacOS/Tailscale"
    fi
    printf '%s' "$ts_bin"
}

vix_discover_hub_host() {
    local ts_bin matches count
    ts_bin="$(vix_find_tailscale)"
    [ -n "$ts_bin" ] && command -v jq >/dev/null 2>&1 || return 1
    matches="$("$ts_bin" status --json 2>/dev/null | jq -r '(.Self.UserID // null) as $uid | select($uid != null) | .Peer // {} | to_entries[].value | select((.UserID // null) == $uid and ((.HostName // "") | startswith("agent-deck-hub"))) | (.DNSName // "" | rtrimstr(".")) | select(. != "")' || true)"
    count="$(printf '%s\n' "$matches" | grep -c '[^[:space:]]' || true)"
    [ "$count" -eq 1 ] || return 1
    printf '%s' "$matches"
}

# vix_with_lock <lock_base> <max_attempts> <sleep_sec> <cmd...>:
#   Serializes <cmd...> using flock (${lock_base}.lock) when available, else
#   atomic shell noclobber PID locks (${lock_base}.lock.pid) with serialized
#   ABA-safe dead-PID reclamation (${lock_base}.reclaim.pid).
vix_with_lock() {
    local lock_base="$1" max_attempts="$2" sleep_sec="$3"
    shift 3
    if command -v flock >/dev/null 2>&1; then
        (flock 9 || exit 1; "$@") 9>"${lock_base}.lock"
        return $?
    fi
    (
        local lock_file="${lock_base}.lock.pid"
        local reclaim="${lock_base}.reclaim.pid"
        local my_pid="${BASHPID:-$$}"
        local attempts=0 holder="" holder2="" rholder="" rholder2="" reclaimed=0
        local owned_lock="" owned_reclaim=""
        _vix_lock_cleanup() {
            [ -z "$owned_reclaim" ] || rm -f "$owned_reclaim" 2>/dev/null || true
            [ -z "$owned_lock" ] || rm -f "$owned_lock" 2>/dev/null || true
        }
        trap _vix_lock_cleanup EXIT

        while ! (umask 077; set -C; printf '%s\n' "$my_pid" > "$lock_file") 2>/dev/null; do
            reclaimed=0
            if [ -f "$lock_file" ]; then
                if (umask 077; set -C; printf '%s\n' "$my_pid" > "$reclaim") 2>/dev/null; then
                    owned_reclaim="$reclaim"
                    holder="$(tr -d '[:space:]' 2>/dev/null < "$lock_file" || true)"
                    if [[ "$holder" =~ ^[0-9]+$ ]] && ! kill -0 "$holder" 2>/dev/null; then
                        holder2="$(tr -d '[:space:]' 2>/dev/null < "$lock_file" || true)"
                        if [ "$holder2" = "$holder" ] && rm -f "$lock_file" 2>/dev/null; then
                            reclaimed=1
                        fi
                    fi
                    rm -f "$reclaim" 2>/dev/null || true
                    owned_reclaim=""
                elif [ -f "$reclaim" ]; then
                    # shortcut: stale-reclaim cleanup is best-effort check-then-rm (only reachable if a waiter crashes mid-reclaim without flock).
                    rholder="$(tr -d '[:space:]' 2>/dev/null < "$reclaim" || true)"
                    if [[ "$rholder" =~ ^[0-9]+$ ]] && ! kill -0 "$rholder" 2>/dev/null; then
                        rholder2="$(tr -d '[:space:]' 2>/dev/null < "$reclaim" || true)"
                        [ "$rholder2" = "$rholder" ] && rm -f "$reclaim" 2>/dev/null || true
                    fi
                fi
            fi
            [ "$reclaimed" -eq 0 ] || continue
            attempts=$((attempts + 1))
            if [ "$attempts" -ge "$max_attempts" ]; then
                echo "Error: timed out waiting for lock ${lock_file} (remove ${lock_file} and ${reclaim} if no vix process is running)" >&2
                exit 1
            fi
            sleep "$sleep_sec" 2>/dev/null || sleep 1
        done
        owned_lock="$lock_file"
        "$@"
    )
}
