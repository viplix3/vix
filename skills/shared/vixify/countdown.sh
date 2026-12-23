#!/usr/bin/env bash
# /vixify review window: copy the improved prompt (stdin) to the clipboard, then wait
# so the user can read it, press Esc, and paste it to edit.
# Usage: countdown.sh [--wait <seconds>] < prompt.txt
# Seconds: --wait, else VIX_VIXIFY_DELAY (env beats ~/.config/vix/config.env), else 20.
set -euo pipefail

SELF_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../../lib/vix-common.sh
source "${SELF_DIR}/../../../lib/vix-common.sh"
vix_load_config

delay="${VIX_VIXIFY_DELAY:-20}"
while [ "$#" -gt 0 ]; do
    case "$1" in
        --wait)
            [ "$#" -ge 2 ] || { echo "Error: invalid --wait: missing seconds." >&2; exit 2; }
            delay="$2"; shift 2 ;;
        --wait=*) delay="${1#--wait=}"; shift ;;
        *) echo "Error: invalid argument '$1' (usage: countdown.sh [--wait <seconds>] < prompt)." >&2; exit 2 ;;
    esac
done
case "$delay" in
    ''|*[!0-9]*) echo "Error: invalid countdown '${delay}': use whole seconds, 0 or more." >&2; exit 2 ;;
esac

# Keep the prompt byte-for-byte, trailing newlines included.
prompt="$(cat; printf x)"
prompt="${prompt%x}"
[ -n "${prompt//[[:space:]]/}" ] || { echo "Error: no prompt on stdin." >&2; exit 2; }

copy() { printf '%s' "$prompt" | "$@" >/dev/null 2>&1; }
clip=""
add() { clip="${clip:+${clip},}$1"; }
if [ -n "${TMUX:-}" ] && command -v tmux >/dev/null 2>&1; then
    # -w also sets the terminal clipboard (OSC 52, tmux 3.2+); older tmux only fills its own buffer.
    if copy tmux load-buffer -w -; then add tmux
    elif copy tmux load-buffer -; then add tmux-buffer
    fi
fi
# Also copy natively: some terminals (e.g. VTE) ignore OSC 52 even when tmux reports success.
if [ -n "${WAYLAND_DISPLAY:-}" ] && command -v wl-copy >/dev/null 2>&1 && copy wl-copy; then
    add wl-copy
elif [ -n "${DISPLAY:-}" ] && command -v xclip >/dev/null 2>&1 && copy xclip -selection clipboard; then
    add xclip
elif command -v pbcopy >/dev/null 2>&1 && copy pbcopy; then
    add pbcopy
fi

echo "clipboard: ${clip:-unavailable}"
echo "countdown: ${delay}s"
sleep "$delay"
echo "countdown: done"
