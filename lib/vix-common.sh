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
    local _h_vixify="${VIX_VIXIFY_DELAY+1}" _v_vixify="${VIX_VIXIFY_DELAY:-}"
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
    [ -n "$_h_vixify" ] && VIX_VIXIFY_DELAY="$_v_vixify"
    [ -n "$_v_hub_ssh" ] && VIX_HUB_SSH="$_v_hub_ssh"
    [ -n "$_v_hub_user" ] && VIX_HUB_USER="$_v_hub_user"
    [ -n "$_v_leg_hub" ] && AGENT_CTL_HUB_SSH="$_v_leg_hub"
    [ -n "$_v_plain_hub" ] && HUB_SSH="$_v_plain_hub"

    # AGENT_CTL_WORK_* are the legacy names from pre-rename agent-ctl/config.env.
    # A quoted "~/work" in config.env stays literal, so expand it here. Parameter
    # expansion, not $(...), keeps the configured path byte for byte.
    local _v_dir="${VIX_AUTO_PROFILE_DIR:-${AGENT_CTL_WORK_DIR:-$HOME/dev/work}}"
    # shellcheck disable=SC2088
    case "$_v_dir" in
        "~") _v_dir="$HOME" ;;
        "~/"*) _v_dir="$HOME/${_v_dir#"~/"}" ;;
    esac
    # shellcheck disable=SC2034
    AUTO_DIR="$_v_dir"
    # Only an explicitly configured folder warns when missing; most PCs have no ~/dev/work.
    AUTO_DIR_CONFIGURED=0
    [ -z "${VIX_AUTO_PROFILE_DIR:-}${AGENT_CTL_WORK_DIR:-}" ] || AUTO_DIR_CONFIGURED=1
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
    if [ "${AUTO_DIR_CONFIGURED:-0}" = 1 ] && [ ! -d "$resolved_auto" ] && [ -z "${_VIX_AUTO_DIR_WARNED:-}" ]; then
        echo "warn: the configured work folder ${resolved_auto} does not exist, so no folder gets the work profile. Check VIX_AUTO_PROFILE_DIR (or the legacy AGENT_CTL_WORK_DIR) in your environment or ${CFG_BASE:-$HOME/.config}/vix/config.env." >&2
        export _VIX_AUTO_DIR_WARNED=1  # once per vix command; its child vix processes inherit this. A separate command (each hook call) warns again.
    fi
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

# vix_has_account_slot <profile> <harness>:
#   Asks agent-deck, the parser that routes --account, whether
#   [profiles.<profile>.<harness>] exists, so routing never depends on a local TOML parser.
#   Returns 0 if listed, 1 if not, or 2 if agent-deck cannot read its config.
vix_has_account_slot() {
    local out
    out="$(agent-deck accounts --harness "$2" --json)" || return 2
    case "$out" in
        *"\"name\":\"$1\""*) return 0 ;;
        *) return 1 ;;
    esac
}

# vix_require_default_optin <tool> <allow_default 0|1> <error line>...:
#   Returns 0 if the tool may use its default login (--allow-default or
#   VIX_ALLOW_DEFAULT_TOOLS); otherwise prints the error lines and returns 1.
vix_require_default_optin() {
    local tool="$1" allow="$2" rc=0
    shift 2
    [ "$allow" = 1 ] && return 0
    vix_tool_allows_default "$tool" || rc=$?
    [ "$rc" -eq 0 ] && return 0
    # rc 2: vix_tool_allows_default already explained the invalid allowlist.
    [ "$rc" -eq 2 ] || printf '%s\n' "$@" >&2
    return 1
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
        local my_pid="${BASHPID:-}"
        # Bash 3.2 has no BASHPID and $$ names the parent: an exec'd child reports this subshell as its parent.
        [ -n "$my_pid" ] || my_pid="$(exec sh -c 'echo "$PPID"')"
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
