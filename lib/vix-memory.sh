#!/usr/bin/env bash
# Pure P2P cross-PC 2-tier memory store and Tailscale mesh rsync sync for vix.
# Never stored in git repos or cloud hubs; conflict-free per-host append files
# compiled deterministically into PROJECT.md and features/<branch>/FEATURE.md.
set -euo pipefail
umask 077

unset CDPATH
SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./vix-common.sh
source "${SCRIPT_DIR}/vix-common.sh"

STATE_BASE="${XDG_STATE_HOME:-$HOME/.local/state}"
vix_load_config 1
MEM_ROOT="${VIX_MEMORY_DIR:-${STATE_BASE}/vix/memory}"
SECRET_PATTERN="$VIX_SECRET_PATTERN"

usage() {
    cat <<'EOF'
Usage:
  vix memory add [-p <profile>] [--feature [name]] <note>   Append a memory note
  vix memory show [-p <profile>] [--feature [name]]         Show project/feature memory
  vix memory paths [-p <profile>] [--feature [name]]        Print existing memory file paths
  vix memory slug                                           Print normalized project slug
  vix memory host-id                                        Print persistent per-machine host ID
  vix memory peers                                          List online same-user Tailscale PCs
  vix memory sync [--peer <user@host> ...] [--dry-run]      P2P rsync across Tailscale PCs
  vix memory check [--peer <user@host> ...]                 Check each peer is reachable over SSH; print fixes
  vix memory status                                         Show the last sync result per peer
  vix memory rebuild                                        Recompile PROJECT.md / FEATURE.md
  vix memory enable-sync | disable-sync                     Install/remove 5m P2P sync timer

Settings (~/.config/vix/memory.env, mode 600):
  VIX_MEMORY_SYNC_PROFILES  Comma/space-separated profiles allowed to sync (default: 'default'
                            only; list additional profiles like 'default,work' on every work PC)
  VIX_MEMORY_DIR            Override memory root (default: ~/.local/state/vix/memory)
  VIX_MEMORY_PEERS          Explicit space/comma-separated peer list (default: Tailscale auto)
                            Auto-discovered peers use ~/.ssh/config 'User' (use an account only you use)
  VIX_HOST_ID               Explicit per-machine host ID (default: persisted in ~/.config/vix/host-id)
EOF
}

sanitize_slug() {
    local out
    out="$(printf '%s' "$1" \
        | tr '[:upper:]' '[:lower:]' \
        | sed -E 's/[^a-z0-9._-]+/-/g; s/^-+//; s/-+$//; s/-+/-/g')"
    case "$out" in
        .|..|"") printf '' ;;
        *) printf '%s' "$out" ;;
    esac
}

short_hash() {
    local h=""
    if command -v sha256sum >/dev/null 2>&1; then
        h="$(printf '%s' "$1" | sha256sum | awk '{print $1}')" || return 1
    elif command -v shasum >/dev/null 2>&1; then
        h="$(printf '%s' "$1" | shasum -a 256 | awk '{print $1}')" || return 1
    elif command -v openssl >/dev/null 2>&1; then
        h="$(printf '%s' "$1" | openssl dgst -sha256 | awk '{print $NF}')" || return 1
    elif command -v python3 >/dev/null 2>&1; then
        h="$(python3 -I -c 'import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:8])' "$1")" || return 1
    else
        echo "Error: sha256sum, shasum, openssl, or python3 is required for memory slug hashing." >&2
        return 1
    fi
    [ -n "$h" ] || return 1
    printf '%s' "${h:0:8}" | tr '[:upper:]' '[:lower:]'
}

bound_slug_prefix() {
    local s="$1"
    if [ "${#s}" -gt 200 ]; then
        s="${s:0:200}"
        s="$(printf '%s' "$s" | sed -E 's/-+$//')"
    fi
    case "$s" in
        .|..|"") printf '' ;;
        *) printf '%s' "$s" ;;
    esac
}

host_id() {
    if [ -n "${VIX_HOST_ID:-}" ]; then
        local clean
        clean="$(sanitize_slug "$VIX_HOST_ID")"
        printf '%s' "${clean:-host}"
        return 0
    fi
    local id_file="${CFG_BASE}/vix/host-id"
    local saved=""
    if [ -s "$id_file" ]; then
        saved="$(tr -d '[:space:]' 2>/dev/null < "$id_file" || true)"
        if [[ "$saved" =~ ^[A-Za-z0-9._-]+$ ]] && [ "$saved" != "." ] && [ "$saved" != ".." ]; then
            printf '%s' "$saved"
            return 0
        fi
    fi
    mkdir -p "${CFG_BASE}/vix" || return 1
    chmod 700 "${CFG_BASE}/vix" || return 1
    _init_host_id() {
        local cur="" base suffix generated tmp
        if [ -s "$id_file" ]; then
            cur="$(tr -d '[:space:]' 2>/dev/null < "$id_file" || true)"
            if [[ "$cur" =~ ^[A-Za-z0-9._-]+$ ]] && [ "$cur" != "." ] && [ "$cur" != ".." ]; then
                printf '%s' "$cur"
                return 0
            fi
        fi
        base="$(sanitize_slug "$(hostname -s 2>/dev/null || hostname)")"
        suffix="$(od -An -tx1 -N4 /dev/urandom | tr -d ' \n')" || return 1
        generated="${base:-host}-${suffix}"
        tmp="${id_file}.tmp.$$"
        : > "$tmp" || return 1
        chmod 600 "$tmp" || { rm -f "$tmp"; return 1; }
        printf '%s\n' "$generated" > "$tmp" || { rm -f "$tmp"; return 1; }
        mv -f "$tmp" "$id_file" || { rm -f "$tmp"; return 1; }
        chmod 600 "$id_file" 2>/dev/null || true
        printf '%s' "$generated"
    }
    with_tier_lock "${CFG_BASE}/vix" _init_host_id
}

resolve_profile() {
    local explicit="${1:-}"
    if [ -n "$explicit" ]; then
        if [[ ! "$explicit" =~ ^[A-Za-z0-9_-]+$ ]]; then
            echo "Error: invalid profile name '${explicit}'." >&2
            exit 1
        fi
        printf '%s' "$explicit"
        return 0
    fi
    if vix_in_auto_dir "$AUTO_DIR"; then
        printf '%s' "$AUTO_PROFILE"
        return 0
    fi
    printf 'default'
}

resolve_project_slug() {
    local top="" url=""
    top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
    if [ -n "$top" ]; then
        url="$(git -C "$top" remote get-url origin 2>/dev/null || true)"
    fi
    if [ -n "$url" ]; then
        # Strip protocol, credentials through the last '@' before '/', trailing slashes, then '.git'.
        # Lowercase only the hostname so case-sensitive repository paths remain distinct.
        local cleaned host_part canonical slug hash
        cleaned="$(printf '%s' "$url" | sed -E '
            s|^[a-zA-Z0-9+.-]+://||;
            s|^[^/]*@||;
            s|/+$||;
            s|\.git$||;
            s|:[0-9]+/|/|;
            s|:|/|
        ')" || return 1
        if [[ "$cleaned" == */* ]]; then
            host_part="$(printf '%s' "${cleaned%%/*}" | tr '[:upper:]' '[:lower:]')" || return 1
            canonical="${host_part}/${cleaned#*/}"
        else
            canonical="$cleaned"
        fi
        slug="$(sanitize_slug "$cleaned")"
        if [ -n "$slug" ]; then
            slug="$(bound_slug_prefix "$slug")"
            hash="$(short_hash "$canonical")" || return 1
            printf '%s-%s' "${slug:-repo}" "$hash"
            return 0
        fi
    fi
    local base_dir="" common_dir=""
    if [ -n "$top" ]; then
        common_dir="$(cd -P "$(git rev-parse --git-common-dir)" && pwd)"
        if [ "$(basename "$common_dir")" = ".git" ]; then
            base_dir="$(dirname "$common_dir")"
        else
            base_dir="$common_dir"
        fi
    else
        base_dir="$(pwd -P)"
    fi
    local base hash
    base="$(bound_slug_prefix "$(sanitize_slug "$(basename "$base_dir")")")"
    hash="$(short_hash "$base_dir")" || return 1
    printf '%s-%s' "${base:-repo}" "$hash"
}

resolve_legacy_project_slug() {
    local top="" url=""
    top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
    if [ -n "$top" ]; then
        url="$(git -C "$top" remote get-url origin 2>/dev/null || true)"
    fi
    if [ -n "$url" ]; then
        local cleaned
        cleaned="$(printf '%s' "$url" | sed -E '
            s|^[a-zA-Z0-9+.-]+://||;
            s|^[^/]*@||;
            s|/+$||;
            s|\.git$||;
            s|:[0-9]+/|/|;
            s|:|/|
        ')" || return 1
        sanitize_slug "$cleaned"
        return 0
    fi
    local base_dir="" common_dir=""
    if [ -n "$top" ]; then
        common_dir="$(cd -P "$(git rev-parse --git-common-dir)" && pwd)"
        if [ "$(basename "$common_dir")" = ".git" ]; then
            base_dir="$(dirname "$common_dir")"
        else
            base_dir="$common_dir"
        fi
    else
        base_dir="$(pwd -P)"
    fi
    local base hash
    base="$(sanitize_slug "$(basename "$base_dir")")"
    hash="$(printf '%s' "$base_dir" | cksum | awk '{print $1}')"
    printf '%s-%s' "${base:-repo}" "$hash"
}

resolve_legacy_feature_slug() {
    local explicit="${1:-}" raw=""
    if [ -n "$explicit" ]; then
        raw="$explicit"
    else
        local br=""
        br="$(git symbolic-ref --short HEAD 2>/dev/null || git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
        case "$br" in
            ""|HEAD|main|master) printf ''; return 0 ;;
            *) raw="$br" ;;
        esac
    fi
    sanitize_slug "$raw"
}

resolve_feature_slug() {
    local explicit="${1:-}" raw=""
    if [ -n "$explicit" ]; then
        raw="$explicit"
    else
        local br=""
        br="$(git symbolic-ref --short HEAD 2>/dev/null || git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
        case "$br" in
            ""|HEAD|main|master) printf ''; return 0 ;;
            *) raw="$br" ;;
        esac
    fi
    local slug hash
    slug="$(sanitize_slug "$raw")"
    [ -n "$slug" ] || { printf ''; return 0; }
    slug="$(bound_slug_prefix "$slug")"
    hash="$(short_hash "$raw")" || return 1
    printf '%s-%s' "${slug:-feat}" "$hash"
}

with_tier_lock() {
    local tier_dir="$1"
    shift
    vix_with_lock "${tier_dir}/.mem" 50 0.1 "$@"
}

compile_tier_unlocked() {
    local tier_dir="$1" out_name="$2" label="$3"
    local hosts_dir="${tier_dir}/hosts"
    [ -d "$hosts_dir" ] || return 0
    local host_files=()
    local f
    shopt -s nullglob
    for f in "$hosts_dir"/*.md; do
        [ -f "$f" ] && [ ! -L "$f" ] && [ -s "$f" ] && host_files+=("$f")
    done
    shopt -u nullglob
    [ "${#host_files[@]}" -gt 0 ] || return 0

    local tmp="${tier_dir}/.${out_name}.tmp.$$"
    : > "$tmp" || return 1
    chmod 600 "$tmp" || { rm -f "$tmp"; return 1; }
    printf '# vix Memory (%s)\n' "$label" >> "$tmp" || { rm -f "$tmp"; return 1; }
    local hname
    for f in "${host_files[@]}"; do
        hname="$(basename "$f" .md)"
        printf '\n## Host: %s\n\n' "$hname" >> "$tmp" || { rm -f "$tmp"; return 1; }
        cat "$f" >> "$tmp" || { rm -f "$tmp"; return 1; }
    done
    mv -f "$tmp" "${tier_dir}/${out_name}" || { rm -f "$tmp"; return 1; }
    chmod 600 "${tier_dir}/${out_name}" || return 1
}

compile_tier() {
    local tier_dir="$1" out_name="$2" label="$3"
    with_tier_lock "$tier_dir" compile_tier_unlocked "$tier_dir" "$out_name" "$label"
}

rebuild_all() {
    [ -d "$MEM_ROOT" ] || return 0
    local hdir parent pname
    while IFS= read -r -d '' hdir; do
        parent="$(dirname "$hdir")"
        # A feature literally named 'hosts' sits at features/hosts; its own hosts dir is features/hosts/hosts.
        [ "$(basename "$parent")" = "features" ] && continue
        pname="$(basename "$(dirname "$parent")")"
        if [ "$pname" = "features" ]; then
            compile_tier "$parent" "FEATURE.md" "Feature: $(basename "$parent")"
        else
            compile_tier "$parent" "PROJECT.md" "Project: $(basename "$parent")"
        fi
    done < <(find "${MEM_ROOT%/}/" \( -name '.vix-push-stage.*' -prune \) -o \( -type d -name hosts -print0 \))
}

find_tailscale() {
    vix_find_tailscale
}

is_ip_literal() {
    local h="$1"
    [[ "$h" == *:* ]] || [[ "$h" =~ ^[0-9]+(\.[0-9]+)*$ ]] || [[ "$h" =~ ^0x[0-9a-f]+(\.[0-9a-fx]+)*$ ]]
}

strip_host_port() {
    local h="$1"
    case "$h" in
        '['*']'*)
            h="${h#\[}"
            h="${h%%\]*}"
            ;;
        *:*:*) ;; # bare IPv6 literal, no port to strip
        *)
            h="${h%%:*}"
            ;;
    esac
    printf '%s' "$h"
}

emit_hub_hosts() {
    local h_vm="${GCP_VM_NAME:-}" h_ssh="${HUB_SSH:-}" h_vix="${VIX_HUB_SSH:-}" h_actl="${AGENT_CTL_HUB_SSH:-}" h
    for h in "$h_vm" "${h_ssh##*@}" "${h_vix##*@}" "${h_actl##*@}"; do
        if [ -n "$h" ]; then
            printf '%s\n' "$(strip_host_port "$h")"
        fi
    done
    if [ -n "${HUB_URL:-}" ]; then
        h="${HUB_URL#*://}"
        h="${h%%/*}"
        if [ -n "$h" ]; then
            printf '%s\n' "$(strip_host_port "$h")"
        fi
    fi
}

TS_STATUS_CACHE=""

load_hub_exclusions() {
    local raw="" env_file chunk
    raw="$(emit_hub_hosts)" || return 1
    for env_file in "${CFG_BASE}/vix/hub.env" "${CFG_BASE}/agent-ctl/hub.env"; do
        [ -f "$env_file" ] || continue
        chunk="$(
            GCP_VM_NAME="" HUB_SSH="" HUB_URL="" VIX_HUB_SSH="" AGENT_CTL_HUB_SSH=""
            # shellcheck disable=SC1090,SC1091
            source "$env_file" || exit 1
            emit_hub_hosts || exit 1
        )" || {
            echo "Error: failed to read hub config ${env_file}; refusing to bypass hub exclusion." >&2
            return 1
        }
        [ -n "$chunk" ] && raw="${raw:+${raw}$'\n'}${chunk}"
    done
    [ -n "$raw" ] || return 0

    local expanded="" item resolved="" mapped="" ts_json="" ts_bin=""
    while IFS= read -r item; do
        item="$(printf '%s' "$item" | tr '[:upper:]' '[:lower:]' | sed 's/\.$//')"
        [ -n "$item" ] || continue
        expanded="${expanded:+${expanded}$'\n'}${item}"
        if command -v ssh >/dev/null 2>&1; then
            resolved="$(ssh -G "$item" 2>/dev/null | awk '$1 == "hostname" { print tolower($2); exit }' || true)"
            resolved="${resolved%.}"
            if [ -n "$resolved" ] && [ "$resolved" != "$item" ]; then
                expanded="${expanded}"$'\n'"${resolved}"
            fi
        fi
    done <<< "$raw"

    # If any configured or ssh-resolved hub target is a raw IP, map it to its Tailscale DNSName
    # via tailscale status --json so peers discovered or addressed by DNS name cannot bypass exclusion.
    local final="$expanded"
    while IFS= read -r item; do
        [ -n "$item" ] || continue
        is_ip_literal "$item" || continue
        if [ -z "$ts_json" ]; then
            if [ -n "$TS_STATUS_CACHE" ]; then
                ts_json="$TS_STATUS_CACHE"
            else
                ts_bin="$(find_tailscale)"
                if [ -n "$ts_bin" ] && command -v jq >/dev/null 2>&1; then
                    ts_json="$("$ts_bin" status --json 2>/dev/null || true)"
                fi
            fi
        fi
        if [ -z "$ts_json" ]; then
            echo "Error: hub '${item}' is configured by raw IP and Tailscale status is unavailable to map it; set its MagicDNS hostname in ${CFG_BASE}/vix/hub.env." >&2
            return 1
        fi
        mapped="$(printf '%s\n' "$ts_json" | jq -r --arg ip "$item" '
            .Peer // {} | to_entries[].value
            | select((.TailscaleIPs // []) | map(ascii_downcase) | index($ip))
            | ((.DNSName // "" | rtrimstr(".")), (.HostName // ""))
            | select(. != "")
        ' 2>/dev/null || true)"
        if [ -z "$mapped" ]; then
            echo "Error: hub '${item}' is configured by raw IP and matched no Tailscale peer; set its MagicDNS hostname in ${CFG_BASE}/vix/hub.env." >&2
            return 1
        fi
        final="${final}"$'\n'"${mapped}"
    done <<< "$expanded"

    printf '%s\n' "$final" | tr '[:upper:]' '[:lower:]' | sed 's/\.$//' | sort -u
}

# Returns 0 if host is a hub, 1 if not a hub, 2 if hub config could not be loaded (fail closed).
is_hub_host() {
    local lower_host="$1"
    local short_host="${lower_host%%.*}"
    case "$lower_host" in
        agent-deck-hub*) return 0 ;;
    esac
    local excl excluded
    if ! excl="$(load_hub_exclusions)"; then
        return 2
    fi
    while IFS= read -r excluded; do
        [ -n "$excluded" ] || continue
        if [ "$lower_host" = "$excluded" ] || [ "$short_host" = "${excluded%%.*}" ]; then
            return 0
        fi
    done <<< "$excl"
    return 1
}

discover_peers() {
    local ts_bin
    ts_bin="$(find_tailscale)"
    [ -n "$ts_bin" ] || { echo "Error: tailscale is required for peer discovery." >&2; return 1; }
    command -v jq >/dev/null 2>&1 || { echo "Error: jq is required for peer discovery." >&2; return 1; }
    local raw
    raw="$("$ts_bin" status --json 2>/dev/null)" || { echo "Error: tailscale status failed." >&2; return 1; }
    TS_STATUS_CACHE="$raw"
    local candidates dns
    candidates="$(printf '%s\n' "$raw" | jq -r '
        (.Self.UserID // null) as $uid
        | select($uid != null)
        | .Peer // {}
        | to_entries[].value
        | select(
            (.UserID // null) == $uid
            and (.Online == true)
            and (((.OS // "") | ascii_downcase) | IN("linux", "macos", "darwin"))
            and (((.HostName // "") | ascii_downcase) | startswith("agent-deck-hub") | not)
          )
        | (.DNSName // "" | rtrimstr("."))
        | select(. != "")
    ')" || return 1
    while IFS= read -r dns; do
        [ -n "$dns" ] || continue
        local lower_dns hub_rc=0
        lower_dns="$(printf '%s' "$dns" | tr '[:upper:]' '[:lower:]')"
        is_hub_host "$lower_dns" || hub_rc=$?
        if [ "$hub_rc" -eq 2 ]; then
            return 1
        elif [ "$hub_rc" -eq 0 ]; then
            continue
        fi
        printf '%s\n' "$dns"
    done <<< "$candidates"
}

validate_peer() {
    local target="$1"
    if [[ ! "$target" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*(@[A-Za-z0-9][A-Za-z0-9._-]*)?$ ]]; then
        echo "Error: invalid peer target '${target}'." >&2
        return 1
    fi
    local host_part="${target##*@}"
    local lower_host resolved_host="" check_host
    lower_host="$(printf '%s' "$host_part" | tr '[:upper:]' '[:lower:]')"
    lower_host="${lower_host%.}"
    if command -v ssh >/dev/null 2>&1; then
        resolved_host="$(ssh -G "$target" 2>/dev/null | awk '$1 == "hostname" { print tolower($2); exit }' || true)"
        resolved_host="${resolved_host%.}"
    fi
    for check_host in "$lower_host" "$resolved_host"; do
        [ -n "$check_host" ] || continue
        if is_ip_literal "$check_host"; then
            echo "Error: refusing raw IP peer '${target}'; use Tailscale MagicDNS hostname so hub/user checks apply." >&2
            return 1
        fi
        local hub_rc=0
        is_hub_host "$check_host" || hub_rc=$?
        if [ "$hub_rc" -eq 2 ]; then
            return 1
        elif [ "$hub_rc" -eq 0 ]; then
            echo "Error: refusing to sync private memory to cloud hub '${target}' (P2P user PCs only)." >&2
            return 1
        fi
    done
}

cmd_add() {
    local profile_arg="" use_feature=0 feature_arg="" note=""
    local pos=() feat_pos_idx=-1
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -p|--profile) profile_arg="${2:?$1 requires a value}"; shift ;;
            --feature)
                use_feature=1
                if [ "$#" -ge 2 ] && [[ "${2:-}" != -* ]]; then
                    feat_pos_idx="${#pos[@]}"
                fi
                ;;
            --feature=*)
                use_feature=1
                feature_arg="${1#*=}"
                ;;
            -h|--help) usage; return 0 ;;
            -*) echo "Unknown option: $1" >&2; return 1 ;;
            *) pos+=("$1") ;;
        esac
        shift
    done
    if [ "$use_feature" -eq 1 ] && [ -z "$feature_arg" ] && [ "$feat_pos_idx" -ge 0 ] && [ "${#pos[@]}" -ge 2 ]; then
        feature_arg="${pos[$feat_pos_idx]}"
        local idx
        for idx in "${!pos[@]}"; do
            [ "$idx" -eq "$feat_pos_idx" ] && continue
            note="${note:+${note} }${pos[$idx]}"
        done
    else
        if [ "${#pos[@]}" -gt 0 ]; then
            local word
            for word in "${pos[@]}"; do
                note="${note:+${note} }${word}"
            done
        fi
    fi
    [ -n "$note" ] || { echo "Error: memory note cannot be empty." >&2; return 1; }
    if grep -Eq "$SECRET_PATTERN" <<< "$note"; then
        echo "Error: refusing to store potential secret or private key in memory." >&2
        return 1
    fi

    local profile slug tier_dir out_name label hid
    profile="$(resolve_profile "$profile_arg")" || return 1
    slug="$(resolve_project_slug)" || return 1
    hid="$(host_id)" || return 1

    if [ "$use_feature" -eq 1 ]; then
        local fslug
        fslug="$(resolve_feature_slug "$feature_arg")" || return 1
        if [ -z "$fslug" ]; then
            if [ -n "$feature_arg" ]; then
                echo "Error: invalid feature name '${feature_arg}'." >&2
            else
                echo "Error: on default branch; pass --feature <name> to write feature memory." >&2
            fi
            return 1
        fi
        tier_dir="${MEM_ROOT}/${profile}/${slug}/features/${fslug}"
        out_name="FEATURE.md"
        label="Feature: ${fslug}"
    else
        tier_dir="${MEM_ROOT}/${profile}/${slug}"
        out_name="PROJECT.md"
        label="Project: ${slug}"
    fi

    mkdir -p "$MEM_ROOT" "${tier_dir}/hosts"
    chmod 700 "$MEM_ROOT" "$tier_dir" "${tier_dir}/hosts"

    local hfile="${tier_dir}/hosts/${hid}.md"
    local ts
    ts="$(date -u +%Y-%m-%d\ %H:%MZ)"
    _append_note() {
        touch "$hfile" || return 1
        chmod 600 "$hfile" || return 1
        printf -- '- [%s] %s\n' "$ts" "$note" >> "$hfile" || return 1
        compile_tier_unlocked "$tier_dir" "$out_name" "$label" || return 1
    }
    with_tier_lock "$tier_dir" _append_note
    echo "Saved note to ${tier_dir}/${out_name} (host: ${hid})"
    local legacy_slug="" legacy_fslug="" legacy_check=""
    legacy_slug="$(resolve_legacy_project_slug)" || true
    if [ "$use_feature" -eq 1 ]; then
        legacy_fslug="$(resolve_legacy_feature_slug "$feature_arg")" || true
        if [ -n "$legacy_fslug" ] && [ "$legacy_fslug" != "$fslug" ]; then
            if [ -s "${MEM_ROOT}/${profile}/${slug}/features/${legacy_fslug}/FEATURE.md" ]; then
                legacy_check="${MEM_ROOT}/${profile}/${slug}/features/${legacy_fslug}/FEATURE.md"
            elif [ -n "$legacy_slug" ] && [ "$legacy_slug" != "$slug" ] \
                && [ -s "${MEM_ROOT}/${profile}/${legacy_slug}/features/${legacy_fslug}/FEATURE.md" ]; then
                legacy_check="${MEM_ROOT}/${profile}/${legacy_slug}/features/${legacy_fslug}/FEATURE.md"
            fi
        fi
    elif [ -n "$legacy_slug" ] && [ "$legacy_slug" != "$slug" ] \
        && [ -s "${MEM_ROOT}/${profile}/${legacy_slug}/PROJECT.md" ]; then
        legacy_check="${MEM_ROOT}/${profile}/${legacy_slug}/PROJECT.md"
    fi
    if [ -n "$legacy_check" ]; then
        echo "warn: legacy unhashed memory still exists at ${legacy_check}; it stays readable alongside ${tier_dir}/${out_name}. Re-save needed notes with 'vix memory add' and remove the legacy dir on every synced PC to finish migrating" >&2
    fi
}

cmd_paths() {
    local profile_arg="" feature_only=0 feature_arg="" branch_set=0 branch_arg=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -p|--profile) profile_arg="${2:?$1 requires a value}"; shift ;;
            --branch)
                branch_set=1
                branch_arg="${2:?--branch requires a value}"
                shift
                ;;
            --branch=*)
                branch_set=1
                branch_arg="${1#*=}"
                ;;
            --feature)
                feature_only=1
                if [ "$#" -gt 1 ] && [[ "${2:-}" != -* ]]; then
                    feature_arg="$2"
                    shift
                fi
                ;;
            --feature=*)
                feature_only=1
                feature_arg="${1#*=}"
                ;;
            -h|--help) usage; return 0 ;;
            *) echo "Unknown option: $1" >&2; return 1 ;;
        esac
        shift
    done
    local profile slug legacy_slug="" proj_file legacy_proj fslug="" legacy_fslug="" feat_file legacy_feat
    profile="$(resolve_profile "$profile_arg")" || return 1
    slug="$(resolve_project_slug)" || return 1
    proj_file="${MEM_ROOT}/${profile}/${slug}/PROJECT.md"
    if [ "$feature_only" -eq 0 ]; then
        legacy_slug="$(resolve_legacy_project_slug)" || return 1
        if [ -n "$legacy_slug" ] && [ "$legacy_slug" != "$slug" ]; then
            legacy_proj="${MEM_ROOT}/${profile}/${legacy_slug}/PROJECT.md"
            if [ -s "$legacy_proj" ]; then
                echo "warn: reading legacy unhashed memory at ${legacy_proj}; re-save needed notes with 'vix memory add' and remove the legacy dir on every synced PC to finish migrating" >&2
                printf '%s\n' "$legacy_proj"
            fi
        fi
        if [ -s "$proj_file" ]; then
            printf '%s\n' "$proj_file"
        fi
    fi
    if [ -n "$feature_arg" ]; then
        fslug="$(resolve_feature_slug "$feature_arg")" || return 1
        legacy_fslug="$(resolve_legacy_feature_slug "$feature_arg")" || return 1
    elif [ "$branch_set" -eq 1 ]; then
        case "$branch_arg" in
            ""|HEAD|main|master) fslug=""; legacy_fslug="" ;;
            *)
                fslug="$(resolve_feature_slug "$branch_arg")" || return 1
                legacy_fslug="$(resolve_legacy_feature_slug "$branch_arg")" || return 1
                ;;
        esac
    else
        fslug="$(resolve_feature_slug "")" || return 1
        legacy_fslug="$(resolve_legacy_feature_slug "")" || return 1
    fi
    if [ -n "$fslug" ]; then
        feat_file="${MEM_ROOT}/${profile}/${slug}/features/${fslug}/FEATURE.md"
        if [ -n "$legacy_fslug" ] && [ "$legacy_fslug" != "$fslug" ]; then
            legacy_feat=""
            if [ -s "${MEM_ROOT}/${profile}/${slug}/features/${legacy_fslug}/FEATURE.md" ]; then
                legacy_feat="${MEM_ROOT}/${profile}/${slug}/features/${legacy_fslug}/FEATURE.md"
            else
                [ -n "$legacy_slug" ] || legacy_slug="$(resolve_legacy_project_slug)" || return 1
                if [ -n "$legacy_slug" ] && [ "$legacy_slug" != "$slug" ] \
                    && [ -s "${MEM_ROOT}/${profile}/${legacy_slug}/features/${legacy_fslug}/FEATURE.md" ]; then
                    legacy_feat="${MEM_ROOT}/${profile}/${legacy_slug}/features/${legacy_fslug}/FEATURE.md"
                fi
            fi
            if [ -n "$legacy_feat" ]; then
                echo "warn: reading legacy unhashed feature memory at ${legacy_feat}; re-save needed notes with 'vix memory add --feature' and remove the legacy dir on every synced PC to finish migrating" >&2
                printf '%s\n' "$legacy_feat"
            fi
        fi
        if [ -s "$feat_file" ]; then
            printf '%s\n' "$feat_file"
        fi
    fi
    return 0
}

cmd_show() {
    local paths_out
    paths_out="$(cmd_paths "$@")" || return $?
    local paths=()
    local p
    while IFS= read -r p; do
        [ -n "$p" ] && paths+=("$p")
    done <<< "$paths_out"
    if [ "${#paths[@]}" -eq 0 ]; then
        echo "(no memory recorded for this project)"
        return 0
    fi
    for p in "${paths[@]}"; do
        cat "$p"
        printf '\n'
    done
}

SYNC_STATUS_DIR="${STATE_BASE}/vix/memory-sync-status"

# record_peer_status <peer> <result>: keep the last sync result per peer (0700 dir, 0600 files).
record_peer_status() {
    local tmp
    mkdir -p "$SYNC_STATUS_DIR" && chmod 700 "$SYNC_STATUS_DIR" || return 0
    tmp="$(mktemp "${SYNC_STATUS_DIR}/.tmp.XXXXXX")" || return 0
    if printf '%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$2" > "$tmp" && chmod 600 "$tmp"; then
        mv -f "$tmp" "${SYNC_STATUS_DIR}/$1" || rm -f "$tmp" || true
    else
        rm -f "$tmp" || true
    fi
}

cmd_status() {
    local f ts res found=0
    for f in "$SYNC_STATUS_DIR"/*; do
        [ -f "$f" ] || continue
        IFS=$'\t' read -r ts res < "$f" || continue
        printf '%-40s %s  %s\n' "$(basename "$f")" "$ts" "$res"
        found=1
    done
    [ "$found" -eq 1 ] || echo "No sync results yet (run 'vix memory sync' or 'vix memory enable-sync')."
}

# report_ssh_failure <peer> <ssh exit code> <stderr file>: say why SSH failed and how to fix it.
# Sets PEER_CLASS. Never suggests weakening host key checks.
report_ssh_failure() {
    local peer="$1" rc="$2" err host user last
    err="$(cat "$3" 2>/dev/null || true)"
    host="${peer##*@}"
    last="$(printf '%s\n' "$err" | awk 'NF { l = $0 } END { print l }')"
    if [ "$rc" -ne 255 ]; then
        PEER_CLASS="remote-error"
        echo "warn: peer ${peer}: SSH works, but the remote setup step failed (exit ${rc}): ${last:-no output}" >&2
        return 0
    fi
    case "$err" in
        *"REMOTE HOST IDENTIFICATION HAS CHANGED"*)
            PEER_CLASS="host-key-changed"
            echo "warn: peer ${peer}: its SSH host key CHANGED since this PC last connected. The PC may have been reinstalled, or someone may be intercepting the connection; vix will not fix this for you." >&2
            echo "  fix: on ${host} itself run 'ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub'. Only if it matches the fingerprint below, run 'ssh-keygen -R ${host}', then 'ssh ${peer}' once." >&2
            grep -m1 -o 'SHA256:[A-Za-z0-9+/=]*' <<<"$err" | sed 's/^/  fingerprint ssh received: /' >&2 || true
            ;;
        *"host key is known"*|*"Host key verification failed"*)
            PEER_CLASS="host-key-unknown"
            echo "warn: peer ${peer}: this PC does not trust its SSH host key yet." >&2
            echo "  fix: run 'ssh ${peer}' once in a terminal and answer yes only if the fingerprint matches 'ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub' run on ${host}." >&2
            ;;
        *"Permission denied"*)
            PEER_CLASS="auth-denied"
            user="$(ssh -G "$peer" 2>/dev/null | awk '$1 == "user" { print $2; exit }' || true)"
            echo "warn: peer ${peer} refused this PC's SSH key (logging in as ${user:-unknown})." >&2
            echo "  fix: to authorize this PC, run 'ssh-copy-id ${peer}' (asks for that account's password once)." >&2
            echo "  fix: wrong username? Add 'Host ${host}' and 'User <name>' to ~/.ssh/config, or use --peer <name>@${host}. Use an account only you use: your memory notes are stored in its home." >&2
            ;;
        *"Could not resolve hostname"*)
            PEER_CLASS="dns"
            echo "warn: peer ${peer}: the name does not resolve." >&2
            echo "  fix: check that 'tailscale status' lists ${host} and that MagicDNS is on." >&2
            ;;
        *"timed out"*|*"Connection refused"*|*"No route to host"*|*"Network is unreachable"*)
            PEER_CLASS="unreachable"
            echo "warn: peer ${peer} did not answer on SSH (${last})." >&2
            echo "  fix: check it is awake and online ('tailscale ping ${host}') and that its SSH server is running." >&2
            ;;
        *)
            PEER_CLASS="ssh-error"
            echo "warn: peer ${peer}: SSH failed: ${last:-no output}" >&2
            ;;
    esac
}

cmd_sync() {
    local dry_run=0 check_only=0
    local peers=()
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --peer) peers+=("${2:?--peer requires user@host or host}"); shift ;;
            --dry-run) dry_run=1 ;;
            --check) check_only=1 ;;
            -h|--help) usage; return 0 ;;
            *) echo "Unknown option: $1" >&2; return 1 ;;
        esac
        shift
    done

    command -v rsync >/dev/null 2>&1 || { echo "Error: rsync is required for P2P memory sync." >&2; return 1; }

    if [ "${#peers[@]}" -eq 0 ] && [ -n "${VIX_MEMORY_PEERS:-}" ]; then
        local raw_peers=() p
        IFS=', ' read -r -a raw_peers <<< "$VIX_MEMORY_PEERS"
        if [ "${#raw_peers[@]}" -gt 0 ]; then
            for p in "${raw_peers[@]}"; do
                [ -n "$p" ] && peers+=("$p")
            done
        fi
    fi
    if [ "${#peers[@]}" -eq 0 ]; then
        # Bare hosts, so ~/.ssh/config can set a different User per peer (default: the local user).
        local discovered p
        discovered="$(discover_peers)" || return 1
        while IFS= read -r p; do
            [ -n "$p" ] && peers+=("$p")
        done <<< "$discovered"
    fi

    if [ "${#peers[@]}" -eq 0 ]; then
        echo "No online Tailscale PC peers discovered."
        return 0
    fi

    local local_profiles=()
    if [ -n "${VIX_MEMORY_SYNC_PROFILES:-}" ]; then
        local raw_profs=() prof
        IFS=', ' read -r -a raw_profs <<< "$VIX_MEMORY_SYNC_PROFILES"
        if [ "${#raw_profs[@]}" -gt 0 ]; then
            for prof in "${raw_profs[@]}"; do
                [ -n "$prof" ] || continue
                if [[ ! "$prof" =~ ^[A-Za-z0-9_-]+$ ]]; then
                    echo "Error: invalid profile '${prof}' in VIX_MEMORY_SYNC_PROFILES." >&2
                    return 1
                fi
                local_profiles+=("$prof")
            done
        fi
        if [ "${#local_profiles[@]}" -eq 0 ]; then
            echo "Error: VIX_MEMORY_SYNC_PROFILES is set but contains no valid profiles." >&2
            return 1
        fi
    else
        # Fail-safe default allowlist: only sync 'default' unless extra profiles are explicitly listed.
        local_profiles=(default)
    fi

    local peer
    for peer in "${peers[@]}"; do
        validate_peer "$peer" || return 1
    done

    local hid
    hid="$(host_id)" || return 1
    if [[ ! "$hid" =~ ^[A-Za-z0-9._-]+$ ]] || [ "$hid" = "." ] || [ "$hid" = ".." ]; then
        echo "Error: invalid host-id '${hid}'." >&2
        return 1
    fi
    mkdir -p "$MEM_ROOT"
    chmod 700 "$MEM_ROOT"

    # file_is_prefix <shorter> <longer> <tmp_prefix>: returns 0 iff shorter is a byte prefix of longer.
    file_is_prefix() {
        local short_f="$1" long_f="$2" ptmp="$3"
        local sb lb
        sb="$(wc -c < "$short_f" | tr -d '[:space:]')" || return 1
        [ "$sb" -eq 0 ] && return 0
        lb="$(wc -c < "$long_f" | tr -d '[:space:]')" || return 1
        [ "$sb" -le "$lb" ] || return 1
        head -c "$sb" "$long_f" > "$ptmp" || return 1
        cmp -s "$short_f" "$ptmp"
    }

    local synced=0 failed=0 conflicts=0 peer_idx=0
    local ssh_cmd="ssh -o BatchMode=yes -o ConnectTimeout=8"
    SYNC_TMP="$(mktemp -d)"
    trap 'rm -rf "${SYNC_TMP:-}"' EXIT

    for peer in "${peers[@]}"; do
        peer_idx=$((peer_idx + 1))
        if [ "$dry_run" -eq 1 ]; then
            echo "DRY-RUN P2P sync: ${peer} (host_id=${hid}, root=${MEM_ROOT})"
            continue
        fi
        # A slow peer can take seconds (ConnectTimeout 8 s per SSH step): say who we are waiting on.
        if [ "$check_only" -eq 1 ]; then echo "Checking ${peer}..." >&2; else echo "Syncing with ${peer}..." >&2; fi
        # Resolve remote absolute memory path AND peer's effective VIX_MEMORY_SYNC_PROFILES over SSH.
        # Invokes 'sh -s' with script on stdin so remote fish/csh login shells never parse POSIX syntax.
        [ "$check_only" -eq 1 ] || record_peer_status "$peer" "failed (run 'vix memory sync' to see why)"
        local probe_out remote_mem remote_profs_raw probe_rc=0 probe_err="${SYNC_TMP}/probe-${peer_idx}.err"
        probe_out="$(ssh -o BatchMode=yes -o ConnectTimeout=8 "$peer" 'sh -s' 2>"$probe_err" <<'EOF'
cfg="${XDG_CONFIG_HOME:-$HOME/.config}"
[ -f "$cfg/agent-ctl/config.env" ] && . "$cfg/agent-ctl/config.env"
[ -f "$cfg/vix/config.env" ] && . "$cfg/vix/config.env"
[ -f "$cfg/vix/memory.env" ] && . "$cfg/vix/memory.env"
d="${VIX_MEMORY_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/vix/memory}"
mkdir -p "$d" && chmod 700 "$d" && p="$(cd -P "$d" && pwd)" && printf '%s\t%s\n' "$p" "${VIX_MEMORY_SYNC_PROFILES:-default}"
EOF
        )" || probe_rc=$?
        if [ "$probe_rc" -ne 0 ]; then
            PEER_CLASS=""
            report_ssh_failure "$peer" "$probe_rc" "$probe_err"
            [ "$check_only" -eq 1 ] || record_peer_status "$peer" "$PEER_CLASS"
            failed=$((failed + 1))
            continue
        fi
        IFS=$'\t' read -r remote_mem remote_profs_raw <<< "$probe_out"
        remote_mem="${remote_mem%/}"
        if [[ ! "$remote_mem" =~ ^/[A-Za-z0-9._/@+-]+$ ]]; then
            echo "warn: peer ${peer} returned unsafe remote memory path; skipping" >&2
            failed=$((failed + 1))
            continue
        fi

        # Mutual opt-in: sync ONLY the intersection of local and peer allowlists.
        local remote_raw_arr=() remote_profiles=() rprof rbad=0
        IFS=', ' read -r -a remote_raw_arr <<< "${remote_profs_raw:-default}"
        if [ "${#remote_raw_arr[@]}" -gt 0 ]; then
            for rprof in "${remote_raw_arr[@]}"; do
                [ -n "$rprof" ] || continue
                if [[ ! "$rprof" =~ ^[A-Za-z0-9_-]+$ ]]; then
                    echo "warn: peer ${peer} reported invalid sync profile '${rprof}'; skipping" >&2
                    rbad=1
                    break
                fi
                remote_profiles+=("$rprof")
            done
        fi
        if [ "$rbad" -eq 1 ] || [ "${#remote_profiles[@]}" -eq 0 ]; then
            failed=$((failed + 1))
            continue
        fi
        local shared_filters=() lprof
        for lprof in "${local_profiles[@]}"; do
            for rprof in "${remote_profiles[@]}"; do
                if [ "$lprof" = "$rprof" ]; then
                    shared_filters+=("--include=/${lprof}/")
                    break
                fi
            done
        done
        if [ "${#shared_filters[@]}" -eq 0 ]; then
            echo "No shared sync profiles with ${peer}; skipping."
            [ "$check_only" -eq 1 ] || record_peer_status "$peer" "skipped: no shared sync profiles"
            continue
        fi
        if [ "$check_only" -eq 1 ]; then
            echo "ready: ${peer}"
            synced=$((synced + 1))
            continue
        fi

        local stage_args=(-rlptDz --no-links --prune-empty-dirs "--chmod=Du=rwx,Dgo-rwx,Fu=rw,Fgo-rwx")
        local push_args=(-rlptDz --no-links --prune-empty-dirs "--chmod=Du=rwx,Dgo-rwx,Fu=rw,Fgo-rwx")
        stage_args+=("${shared_filters[@]}" "--exclude=/*/" --include='*/' --include='hosts/' --include='hosts/*.md' --exclude='*' -e "$ssh_cmd")
        push_args+=("${shared_filters[@]}" "--exclude=/*/" --include='*/' --include='hosts/' "--include=hosts/${hid}.md" --exclude='*' -e "$ssh_cmd")

        # Pull all remote host files into a staging dir first so append-only monotonicity protects
        # BOTH foreign host files (pull) and our own host file (push) against truncation/divergence.
        local stage_dir="${SYNC_TMP}/peer-${peer_idx}"
        mkdir -p "$stage_dir"
        chmod 700 "$stage_dir"
        if ! rsync "${stage_args[@]}" "${peer}:${remote_mem}/" "${stage_dir}/"; then
            echo "warn: pull from ${peer} failed" >&2
            failed=$((failed + 1))
            continue
        fi

        local peer_conflict=0 rf rel lf bname tier_dir ptmp="${stage_dir}/.prefix"
        _atomic_install() {
            local src="$1" dst="$2" ddir ltmp
            ddir="$(dirname "$dst")"
            mkdir -p "$ddir" || return 1
            chmod 700 "$ddir" || return 1
            ltmp="${dst}.tmp.$$"
            cp "$src" "$ltmp" || { rm -f "$ltmp"; return 1; }
            chmod 600 "$ltmp" || { rm -f "$ltmp"; return 1; }
            mv -f "$ltmp" "$dst" || { rm -f "$ltmp"; return 1; }
        }
        _apply_staged_file() {
            if [ ! -f "$lf" ]; then
                _atomic_install "$rf" "$lf" || {
                    echo "warn: failed to install ${rel} from ${peer}; aborting push" >&2
                    return 1
                }
                if [ "$bname" = "${hid}.md" ]; then
                    echo "Restored missing local host history ${rel} from ${peer}"
                fi
                return 0
            elif cmp -s "$rf" "$lf"; then
                return 0
            elif file_is_prefix "$lf" "$rf" "$ptmp"; then
                _atomic_install "$rf" "$lf" || {
                    echo "warn: failed to fast-forward ${rel} from ${peer}; aborting push" >&2
                    return 1
                }
                if [ "$bname" = "${hid}.md" ]; then
                    echo "Fast-forwarded local host history ${rel} from ${peer}"
                fi
                return 0
            elif file_is_prefix "$rf" "$lf" "$ptmp"; then
                # Local file is strictly longer with matching prefix: keep local (allowed to push own file,
                # and avoids overwriting a newer local copy of a third host in a multi-PC mesh).
                return 0
            else
                echo "warn: history divergence for ${rel} with ${peer}; keeping local copy and refusing push." >&2
                echo "warn: reconcile ${lf} against ${peer}:${remote_mem}/${rel} (or give the cloned PC a distinct ~/.config/vix/host-id)." >&2
                return 2
            fi
        }
        while IFS= read -r -d '' rf; do
            [ -f "$rf" ] && [ ! -L "$rf" ] || continue
            rel="${rf#"${stage_dir}/"}"
            lf="${MEM_ROOT}/${rel}"
            bname="$(basename "$rf")"
            tier_dir="$(dirname "$(dirname "$lf")")"
            mkdir -p "$tier_dir" || { peer_conflict=1; break; }
            chmod 700 "$tier_dir" || { peer_conflict=1; break; }
            local apply_rc=0
            with_tier_lock "$tier_dir" _apply_staged_file || apply_rc=$?
            [ "$apply_rc" -eq 0 ] || peer_conflict=1
        done < <(find "${stage_dir}/" -type f -path '*/hosts/*.md' -print0)

        if [ "$peer_conflict" -eq 1 ]; then
            conflicts=$((conflicts + 1))
            failed=$((failed + 1))
            continue
        fi

        # Push into a private remote staging dir, then install under receiver tier locks with
        # byte-prefix monotonicity verification and immediate remote PROJECT.md/FEATURE.md compile.
        local remote_stage=""
        local stage_rc=0
        remote_stage="$({
            printf "remote_mem='%s'\n" "$remote_mem"
            cat <<'EOF'
set -eu
umask 077
find "$remote_mem" -maxdepth 1 -type d -name '.vix-push-stage.*' -mtime +0 -exec rm -rf -- {} + 2>/dev/null || true
d="$(mktemp -d "${remote_mem}/.vix-push-stage.XXXXXX")"
chmod 700 "$d"
printf '%s\n' "$d"
EOF
        } | ssh -o BatchMode=yes -o ConnectTimeout=8 "$peer" 'sh -s' 2>"${SYNC_TMP}/stage-${peer_idx}.err")" || stage_rc=$?
        if [ "$stage_rc" -ne 0 ]; then
            echo "warn: failed to create remote push staging dir on ${peer}" >&2
            PEER_CLASS=""
            report_ssh_failure "$peer" "$stage_rc" "${SYNC_TMP}/stage-${peer_idx}.err"
            record_peer_status "$peer" "$PEER_CLASS"
            failed=$((failed + 1))
            continue
        fi
        remote_stage="${remote_stage%/}"
        local stage_suffix="${remote_stage#"${remote_mem}/.vix-push-stage."}"
        if [[ ! "$remote_stage" =~ ^/[A-Za-z0-9._/@+-]+$ ]] \
            || [[ "$remote_stage" != "${remote_mem}/.vix-push-stage."* ]] \
            || [[ ! "$stage_suffix" =~ ^[A-Za-z0-9._-]+$ ]]; then
            echo "warn: peer ${peer} returned unsafe remote staging path; skipping" >&2
            failed=$((failed + 1))
            continue
        fi

        if ! rsync "${push_args[@]}" "${MEM_ROOT}/" "${peer}:${remote_stage}/"; then
            {
                printf "remote_stage='%s'\n" "$remote_stage"
                cat <<'EOF'
rm -rf -- "$remote_stage"
EOF
            } | ssh -o BatchMode=yes -o ConnectTimeout=8 "$peer" 'sh -s' 2>/dev/null || true
            echo "warn: push to ${peer} failed" >&2
            failed=$((failed + 1))
            continue
        fi

        local push_rc=0
        {
            printf "remote_mem='%s'\nremote_stage='%s'\nhid='%s'\n" "$remote_mem" "$remote_stage" "$hid"
            cat <<'EOF'
set -eu
umask 077
trap 'rm -rf -- "$remote_stage"' EXIT

file_is_prefix() {
    _fip_short="$1"
    _fip_long="$2"
    _fip_tmp="$3"
    _fip_sb="$(wc -c < "$_fip_short")" || return 1
    _fip_sb="$(printf '%s' "$_fip_sb" | tr -d '[:space:]')"
    case "$_fip_sb" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_fip_sb" -eq 0 ] && return 0
    _fip_lb="$(wc -c < "$_fip_long")" || return 1
    _fip_lb="$(printf '%s' "$_fip_lb" | tr -d '[:space:]')"
    case "$_fip_lb" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_fip_sb" -le "$_fip_lb" ] || return 1
    head -c "$_fip_sb" "$_fip_long" > "$_fip_tmp" || return 1
    cmp -s "$_fip_short" "$_fip_tmp"
}

atomic_install() {
    _ai_src="$1"
    _ai_dst="$2"
    _ai_dir="$(dirname "$_ai_dst")"
    mkdir -p "$_ai_dir" || return 1
    chmod 700 "$_ai_dir" || return 1
    _ai_tmp="${_ai_dst}.tmp.$$"
    cp "$_ai_src" "$_ai_tmp" || { rm -f "$_ai_tmp"; return 1; }
    chmod 600 "$_ai_tmp" || { rm -f "$_ai_tmp"; return 1; }
    mv -f "$_ai_tmp" "$_ai_dst" || { rm -f "$_ai_tmp"; return 1; }
}

compile_tier_unlocked() {
    _ct_dir="$1"
    _ct_out="$2"
    _ct_label="$3"
    _ct_hdir="${_ct_dir}/hosts"
    [ -d "$_ct_hdir" ] || return 0
    _ct_any=0
    for _ct_f in "$_ct_hdir"/*.md; do
        if [ -f "$_ct_f" ] && [ ! -L "$_ct_f" ] && [ -s "$_ct_f" ]; then
            _ct_any=1
            break
        fi
    done
    [ "$_ct_any" -eq 1 ] || return 0
    _ct_tmp="${_ct_dir}/.${_ct_out}.tmp.$$"
    : > "$_ct_tmp" || return 1
    chmod 600 "$_ct_tmp" || { rm -f "$_ct_tmp"; return 1; }
    printf '# vix Memory (%s)\n' "$_ct_label" >> "$_ct_tmp" || { rm -f "$_ct_tmp"; return 1; }
    for _ct_f in "$_ct_hdir"/*.md; do
        [ -f "$_ct_f" ] && [ ! -L "$_ct_f" ] && [ -s "$_ct_f" ] || continue
        _ct_hname="$(basename "$_ct_f" .md)"
        printf '\n## Host: %s\n\n' "$_ct_hname" >> "$_ct_tmp" || { rm -f "$_ct_tmp"; return 1; }
        cat "$_ct_f" >> "$_ct_tmp" || { rm -f "$_ct_tmp"; return 1; }
    done
    mv -f "$_ct_tmp" "${_ct_dir}/${_ct_out}" || { rm -f "$_ct_tmp"; return 1; }
    chmod 600 "${_ct_dir}/${_ct_out}" || return 1
}

with_tier_lock() {
    _wtl_dir="$1"
    shift
    if command -v flock >/dev/null 2>&1; then
        (flock 9 || exit 1; "$@") 9>"${_wtl_dir}/.mem.lock"  # vix:allow-flock (remote sh script cannot source vix-common.sh; noclobber fallback below)
        return $?
    fi
    _wtl_lock="${_wtl_dir}/.mem.lock.pid"
    _wtl_reclaim="${_wtl_dir}/.mem.reclaim.pid"
    _wtl_attempts=0
    while ! (umask 077; set -C; printf '%s\n' "$$" > "$_wtl_lock") 2>/dev/null; do
        _wtl_reclaimed=0
        if [ -f "$_wtl_lock" ]; then
            if (umask 077; set -C; printf '%s\n' "$$" > "$_wtl_reclaim") 2>/dev/null; then
                _wtl_pid="$(tr -d '[:space:]' 2>/dev/null < "$_wtl_lock" || true)"
                case "$_wtl_pid" in
                    ''|*[!0-9]*) ;;
                    *)
                        if ! kill -0 "$_wtl_pid" 2>/dev/null; then
                            _wtl_pid2="$(tr -d '[:space:]' 2>/dev/null < "$_wtl_lock" || true)"
                            if [ "$_wtl_pid2" = "$_wtl_pid" ] && rm -f "$_wtl_lock" 2>/dev/null; then
                                _wtl_reclaimed=1
                            fi
                        fi
                        ;;
                esac
                rm -f "$_wtl_reclaim" 2>/dev/null || true
            elif [ -f "$_wtl_reclaim" ]; then
                # shortcut: stale-reclaim cleanup is best-effort check-then-rm (only reachable if a waiter crashes mid-reclaim without flock).
                _wtl_rpid="$(tr -d '[:space:]' 2>/dev/null < "$_wtl_reclaim" || true)"
                case "$_wtl_rpid" in
                    ''|*[!0-9]*) ;;
                    *)
                        if ! kill -0 "$_wtl_rpid" 2>/dev/null; then
                            _wtl_rpid2="$(tr -d '[:space:]' 2>/dev/null < "$_wtl_reclaim" || true)"
                            [ "$_wtl_rpid2" = "$_wtl_rpid" ] && rm -f "$_wtl_reclaim" 2>/dev/null || true
                        fi
                        ;;
                esac
            fi
        fi
        if [ "$_wtl_reclaimed" -eq 1 ]; then
            continue
        fi
        _wtl_attempts=$((_wtl_attempts + 1))
        if [ "$_wtl_attempts" -ge 50 ]; then
            echo "Error: timed out waiting for remote memory lock ${_wtl_lock} (remove ${_wtl_lock} and ${_wtl_reclaim} if no vix process is running)" >&2
            return 1
        fi
        sleep 0.1 2>/dev/null || sleep 1
    done
    _wtl_rc=0
    "$@" || _wtl_rc=$?
    rm -f "$_wtl_lock" 2>/dev/null || true
    return "$_wtl_rc"
}

apply_pushed_file() {
    if [ -L "$lf" ]; then
        echo "warn: refusing to overwrite symlink ${rel} on receiver." >&2
        return 1
    fi
    if [ ! -f "$lf" ] || cmp -s "$rf" "$lf" || file_is_prefix "$lf" "$rf" "$ptmp"; then
        atomic_install "$rf" "$lf" || return 1
        compile_tier_unlocked "$tier_dir" "$out_name" "$label" || return 1
        return 0
    elif file_is_prefix "$rf" "$lf" "$ptmp"; then
        compile_tier_unlocked "$tier_dir" "$out_name" "$label" || return 1
        return 0
    else
        echo "warn: remote history divergence for ${rel}; keeping receiver copy untouched." >&2
        return 2
    fi
}

list_file="${remote_stage}/.push-files"
find "$remote_stage" -type f -path "*/hosts/${hid}.md" > "$list_file"
div_conflicts=0
errs=0
ptmp="${remote_stage}/.prefix"
while IFS= read -r rf; do
    [ -n "$rf" ] || continue
    [ -f "$rf" ] && [ ! -L "$rf" ] || continue
    rel="${rf#${remote_stage}/}"
    case "$rel" in
        /*|*../*|*/..|..) continue ;;
    esac
    lf="${remote_mem}/${rel}"
    tier_dir="$(dirname "$(dirname "$lf")")"
    case "$rel" in
        */*/features/*/hosts/*)
            out_name="FEATURE.md"
            label="Feature: $(basename "$tier_dir")"
            ;;
        */*/hosts/*)
            out_name="PROJECT.md"
            label="Project: $(basename "$tier_dir")"
            ;;
        *)
            continue
            ;;
    esac
    mkdir -p "$tier_dir" || { errs=1; continue; }
    chmod 700 "$tier_dir" || { errs=1; continue; }
    apply_rc=0
    with_tier_lock "$tier_dir" apply_pushed_file || apply_rc=$?
    if [ "$apply_rc" -eq 2 ]; then
        div_conflicts=1
    elif [ "$apply_rc" -ne 0 ]; then
        errs=1
    fi
done < "$list_file"
if [ "$div_conflicts" -ne 0 ]; then
    exit 2
fi
[ "$errs" -eq 0 ]
EOF
        } | ssh -o BatchMode=yes -o ConnectTimeout=8 "$peer" 'sh -s' || push_rc=$?
        if [ "$push_rc" -ne 0 ]; then
            echo "warn: push install to ${peer} failed" >&2
            if [ "$push_rc" -eq 2 ]; then
                conflicts=$((conflicts + 1))
            fi
            failed=$((failed + 1))
            continue
        fi
        echo "Synced memory with ${peer}"
        record_peer_status "$peer" "ok"
        synced=$((synced + 1))
    done

    if [ "$check_only" -eq 1 ]; then
        [ "$failed" -eq 0 ] && return 0
        echo "${failed} peer(s) not ready; fix the issues above, then run 'vix memory check' again." >&2
        return 1
    fi
    if [ "$dry_run" -eq 0 ]; then
        rebuild_all
        echo "P2P memory sync complete: ${synced} peer(s) synced, ${failed} skipped/failed."
        [ "$conflicts" -eq 0 ] && { [ "$synced" -gt 0 ] || [ "$failed" -eq 0 ]; }
    fi
}

check_unpersisted_timer_env() {
    local var cur persisted missing=()
    for var in VIX_MEMORY_SYNC_PROFILES VIX_MEMORY_DIR VIX_MEMORY_PEERS VIX_HOST_ID \
               VIX_AUTO_PROFILE AGENT_CTL_WORK_ACCOUNT \
               VIX_HUB_SSH AGENT_CTL_HUB_SSH HUB_SSH HUB_URL GCP_VM_NAME; do
        cur="${!var:-}"
        [ -n "$cur" ] || continue
        persisted="$(
            unset VIX_MEMORY_SYNC_PROFILES VIX_MEMORY_DIR VIX_MEMORY_PEERS VIX_HOST_ID \
                  VIX_AUTO_PROFILE AGENT_CTL_WORK_ACCOUNT \
                  VIX_HUB_SSH AGENT_CTL_HUB_SSH HUB_SSH HUB_URL GCP_VM_NAME
            # shellcheck disable=SC1090,SC1091
            [ -f "${CFG_BASE}/agent-ctl/hub.env" ] && source "${CFG_BASE}/agent-ctl/hub.env"
            # shellcheck disable=SC1090,SC1091
            [ -f "${CFG_BASE}/vix/hub.env" ] && source "${CFG_BASE}/vix/hub.env"
            # shellcheck disable=SC1090,SC1091
            [ -f "${CFG_BASE}/agent-ctl/config.env" ] && source "${CFG_BASE}/agent-ctl/config.env"
            # shellcheck disable=SC1090,SC1091
            [ -f "${CFG_BASE}/vix/config.env" ] && source "${CFG_BASE}/vix/config.env"
            # shellcheck disable=SC1090,SC1091
            [ -f "${CFG_BASE}/vix/memory.env" ] && source "${CFG_BASE}/vix/memory.env"
            printf '%s' "${!var:-}"
        )"
        if [ "$cur" != "$persisted" ]; then
            missing+=("$var")
        fi
    done
    if [ "${#missing[@]}" -gt 0 ]; then
        echo "Error: the following settings are set in your shell environment but not persisted in ${CFG_BASE}/vix/{memory,hub}.env: ${missing[*]}" >&2
        echo "Background timers do not inherit shell variables. Save them in ${CFG_BASE}/vix/memory.env (or hub.env, chmod 600) before running 'vix memory enable-sync'." >&2
        return 1
    fi
}

# read_crontab_safe: prints existing crontab to stdout; returns 0 on success or "no crontab for", 1 on real error.
read_crontab_safe() {
    local cur_cron="" cron_rc=0 err_file err_msg=""
    err_file="$(mktemp)"
    cur_cron="$(crontab -l 2>"$err_file")" || cron_rc=$?
    err_msg="$(cat "$err_file" 2>/dev/null || true)"
    rm -f "$err_file"
    if [ "$cron_rc" -eq 0 ]; then
        printf '%s' "$cur_cron"
        return 0
    fi
    local lower_err
    lower_err="$(printf '%s' "$err_msg" | tr '[:upper:]' '[:lower:]')"
    case "$lower_err" in
        *"no crontab for"*) return 0 ;;
        *)
            echo "Error: could not read existing crontab (${err_msg}); refusing to modify crontab." >&2
            return 1
            ;;
    esac
}

cmd_timer() {
    local mode="$1"
    local self_path
    self_path="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
    local timer_path="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    case "${CFG_BASE}${STATE_BASE}${self_path}" in
        *$'\n'*|*\'*|*\"*|*%*|*\$*|*\\*)
            echo "Error: unsafe characters in XDG_CONFIG_HOME, XDG_STATE_HOME, or install path." >&2
            return 1
            ;;
    esac
    if [ "$mode" = "enable" ]; then
        check_unpersisted_timer_env || return 1
        if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
            local udir="${CFG_BASE}/systemd/user"
            mkdir -p "$udir"
            cat > "$udir/vix-memory-sync.service" <<EOF
[Unit]
Description=Pure P2P Tailscale memory sync for vix

[Service]
Type=oneshot
Environment="PATH=${timer_path}"
Environment="XDG_CONFIG_HOME=${CFG_BASE}"
Environment="XDG_STATE_HOME=${STATE_BASE}"
ExecStart="${self_path}" sync
EOF
            cat > "$udir/vix-memory-sync.timer" <<'EOF'
[Unit]
Description=Pure P2P Tailscale memory sync every 5 minutes

[Timer]
OnBootSec=2m
OnUnitActiveSec=5m
Persistent=true

[Install]
WantedBy=timers.target
EOF
            local mgr_xdg="" mgr_udir=""
            mgr_xdg="$(systemctl --user show-environment 2>/dev/null | sed -n 's/^XDG_CONFIG_HOME=//p' | head -n 1 || true)"
            local legacy_udir="$HOME/.config/systemd/user"
            mgr_udir="${mgr_xdg:-$HOME/.config}/systemd/user"
            if [ ! "$udir" -ef "$legacy_udir" ] && { [ -e "${legacy_udir}/vix-memory-sync.timer" ] || [ -L "${legacy_udir}/vix-memory-sync.timer" ] || [ -e "${legacy_udir}/vix-memory-sync.service" ] || [ -L "${legacy_udir}/vix-memory-sync.service" ]; }; then
                systemctl --user disable --now vix-memory-sync.timer vix-memory-sync.service 2>/dev/null || true
                rm -f "${legacy_udir}/vix-memory-sync.timer" "${legacy_udir}/vix-memory-sync.service"
            fi
            if [ ! "$udir" -ef "$mgr_udir" ]; then
                systemctl --user link "${udir}/vix-memory-sync.service" "${udir}/vix-memory-sync.timer" || return 1
            fi
            systemctl --user daemon-reload || return 1
            systemctl --user enable --now vix-memory-sync.timer || return 1
            echo "Enabled systemd user timer: vix-memory-sync.timer (pure P2P, every 5m)"
        elif command -v crontab >/dev/null 2>&1; then
            local marker="# vix-memory-sync"
            local line="*/5 * * * * PATH=${timer_path} XDG_CONFIG_HOME='${CFG_BASE}' XDG_STATE_HOME='${STATE_BASE}' '${self_path}' sync ${marker}"
            local cur_cron="" existing=""
            cur_cron="$(read_crontab_safe)" || return 1
            if [ -n "$cur_cron" ]; then
                existing="$(grep -vF "$marker" <<<"$cur_cron" || true)"
            fi
            if [ -n "$existing" ]; then
                printf '%s\n%s\n' "$existing" "$line" | crontab -
            else
                printf '%s\n' "$line" | crontab -
            fi
            echo "Enabled cron job: vix-memory-sync (pure P2P, every 5m)"
        else
            echo "Error: neither systemd user daemon nor crontab available." >&2
            return 1
        fi
        echo "Checking peers..."
        if ! cmd_sync --check; then
            echo "warn: some peers are not ready; the timer keeps retrying them. Run 'vix memory status' to see the last result per peer." >&2
        fi
    else
        if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
            local udir="${CFG_BASE}/systemd/user"
            local legacy_udir="$HOME/.config/systemd/user"
            systemctl --user disable --now vix-memory-sync.timer vix-memory-sync.service 2>/dev/null || true
            rm -f "${udir}/vix-memory-sync.timer" \
                  "${udir}/vix-memory-sync.service" \
                  "${legacy_udir}/vix-memory-sync.timer" \
                  "${legacy_udir}/vix-memory-sync.service"
            systemctl --user daemon-reload 2>/dev/null || true
        fi
        if command -v crontab >/dev/null 2>&1; then
            local cur_cron="" filtered=""
            cur_cron="$(read_crontab_safe)" || return 1
            if [ -n "$cur_cron" ] && grep -qF "# vix-memory-sync" <<<"$cur_cron"; then
                filtered="$(grep -vF "# vix-memory-sync" <<<"$cur_cron" || true)"
                if [ -n "$filtered" ]; then
                    printf '%s\n' "$filtered" | crontab -
                else
                    crontab -r 2>/dev/null || printf '' | crontab -
                fi
            fi
        fi
        echo "Disabled vix P2P memory sync timer"
    fi
}

sub="${1:-}"
case "$sub" in
    -h|--help|help|"") usage; [ -n "$sub" ] && exit 0 || exit 1 ;;
    slug)         resolve_project_slug; printf '\n' ;;
    host-id)      host_id; printf '\n' ;;
    add)          shift; cmd_add "$@" ;;
    paths)        shift; cmd_paths "$@" ;;
    show)         shift; cmd_show "$@" ;;
    peers)        discover_peers ;;
    sync)         shift; cmd_sync "$@" ;;
    check)        shift; cmd_sync --check "$@" ;;
    status)       cmd_status ;;
    rebuild)      rebuild_all ;;
    enable-sync)  cmd_timer enable ;;
    disable-sync) cmd_timer disable ;;
    *)            echo "Unknown memory command: ${sub}" >&2; usage >&2; exit 1 ;;
esac
