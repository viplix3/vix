#!/usr/bin/env bash
# Rule 06: the awk fallback in vix_profile_slot_dir (used when python3 lacks
# tomllib, e.g. macOS system python 3.9) must never disagree with tomllib in a
# way that misroutes: it may only match tomllib's answer or fail closed (2).
set -euo pipefail

unset CDPATH
ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
COMMON="$(cd -P "$ROOT" && pwd)/lib/vix-common.sh"
[ -f "$COMMON" ] || { echo "06-toml-fallback-parity: missing ${COMMON}" >&2; exit 1; }

if ! python3 -I -c 'import tomllib' 2>/dev/null; then
    echo "06-toml-fallback-parity: python3 tomllib unavailable, skipping" >&2
    exit 0
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/cfg/agent-deck" "$tmp/nopy"
printf '#!/bin/sh\nexit 1\n' > "$tmp/nopy/python3"
chmod +x "$tmp/nopy/python3"

# lookup <PATH>: prints "<rc>|<dir>" for [profiles.corp.codex].config_dir
lookup() {
    local out rc=0
    out="$(PATH="$1" XDG_CONFIG_HOME="$tmp/cfg" CFG_BASE="$tmp/cfg" HOME="/home/u" \
        bash -c 'source "$1"; vix_profile_slot_dir corp codex' _ "$COMMON" 2>/dev/null)" || rc=$?
    printf '%s|%s' "$rc" "$out"
}

S='[profiles.corp.codex]'
fixtures=(
    "$S"$'\nconfig_dir = "~/c"'
    "$S"$'\nconfig_dir = \'~/c\''
    "$S"$'\nconfig_dir = "~/c" # note'
    "$S"$'\nconfig_dir = " ~/c "'
    "$S"$'\nconfig_dir = ""'
    "$S"$'\nconfig_dir = 123'
    "$S"$'\nconfig_dir = true'
    "$S"$'\nconfig_dir = ["a"]'
    "$S"$'\nconfig_dir = ~/x'
    "$S"$'\nconfig_dir = "~/c" junk'
    "$S"$'\nconfig_dir = "~/c"\nconfig_dir = "~/d"'
    "$S"$'\nconfig_dir = """~/c"""'
    "$S"$'\nconfig_dir = \'\'\'~/c\'\'\''
    "$S"$'\nconfig_dir = "~/a\\u002db"'
    "$S"$'\nconfig_dir = "~/a\\\\b"'
    "$S"$'\n"config_dir" = "~/c"'
    "$S"$'\nother = "~/c"'
    "$S"$'\n'"$S"$'\nconfig_dir = "~/c"'
    $'[profiles.corp]\ncodex = { config_dir = "~/c" }'
    $'[profiles.corp]\ncodex.config_dir = "~/c"'
    $'profiles.corp.codex.config_dir = "~/c"'
    $'[profiles.other.codex]\nconfig_dir = "~/c"'
    $'[broken'
)

fails=0
for fx in "${fixtures[@]}"; do
    printf '%s\n' "$fx" > "$tmp/cfg/agent-deck/config.toml"
    py="$(lookup "$PATH")"
    awk_res="$(lookup "$tmp/nopy:$PATH")"
    # OK: identical answer, awk fails closed, or awk misses only what tomllib rejects as invalid.
    case "$awk_res" in
        "$py"|2\|*) continue ;;
        1\|*) [ "${py%%|*}" = 2 ] && continue ;;
    esac
    echo "06-toml-fallback-parity: awk fallback gave '${awk_res}' but tomllib gave '${py}' for:" >&2
    printf '%s\n' "$fx" | sed 's/^/    /' >&2
    fails=$((fails + 1))
done
[ "$fails" -eq 0 ]
