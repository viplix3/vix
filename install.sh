#!/usr/bin/env bash
# Generic idempotent setup for Antigravity (agy) + Claude Code (personal + work) + agent-deck.
# Safe to re-run anytime; preserves existing credentials and machine-local settings.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/agent-ctl"
INSTALL_PLUGINS=1
AUTO_SYNC=""
JOIN_HUB=0
JOIN_HUB_NAME=""
WORK_CONFIG_DIR="${CLAUDE_WORK_CONFIG_DIR:-$HOME/.claude-work}"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --no-plugins)        INSTALL_PLUGINS=0 ;;
        --plugins)           INSTALL_PLUGINS=1 ;;
        --enable-auto-sync)  AUTO_SYNC="enable" ;;
        --disable-auto-sync) AUTO_SYNC="disable" ;;
        --work-config-dir)
            WORK_CONFIG_DIR="${2:?--work-config-dir requires a path}"
            shift
            ;;
        --join-hub)
            JOIN_HUB=1
            if [ "${2:-}" != "" ] && [[ "${2:-}" != --* ]]; then
                JOIN_HUB_NAME="$2"
                shift
            fi
            ;;
        -h|--help)
            cat <<'EOF'
Usage: ./install.sh [options]

Options:
  --no-plugins              Skip plugin and agent-deck binary installation
  --work-config-dir <path>  Claude work profile dir (default: ~/.claude-work)
  --enable-auto-sync        Install a 5-minute two-way git auto-sync timer
  --disable-auto-sync       Remove the background auto-sync timer
  --join-hub [name]         Register this PC with your agent-deck cloud hub
EOF
            exit 0
            ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
    shift
done

command -v jq  >/dev/null 2>&1 || { echo "Error: jq is required." >&2; exit 1; }
command -v git >/dev/null 2>&1 || { echo "Error: git is required." >&2; exit 1; }

link_item() {
    local src="$1" dst="$2"
    mkdir -p "$(dirname "$dst")"
    if [ -L "$dst" ]; then
        rm -f "$dst"
    elif [ -e "$dst" ]; then
        local bak="${dst}.bak.$(date +%Y%m%d%H%M%S)"
        mv "$dst" "$bak"
        echo "  backed up existing $dst -> $bak"
    fi
    ln -s "$src" "$dst"
    echo "  linked $dst -> $src"
}

merge_json() {
    local tmpl="$1" dst="$2"
    mkdir -p "$(dirname "$dst")"
    local rendered
    rendered=$(sed "s|__HOME__|$HOME|g" "$tmpl")
    local tmp="${dst}.tmp.$$"
    if [ -f "$dst" ] && jq -e 'type == "object"' "$dst" >/dev/null 2>&1; then
        jq -s '.[0] * .[1]' "$dst" <(printf '%s' "$rendered") > "$tmp"
    else
        printf '%s\n' "$rendered" | jq '.' > "$tmp"
    fi
    mv -f "$tmp" "$dst"
    echo "  merged settings -> $dst"
}

echo "==> Linking executable launchers & statuslines"
chmod +x "$REPO_DIR/bin/"* "$REPO_DIR/claude/statusline-command.sh" \
         "$REPO_DIR/install.sh" "$REPO_DIR/sync.sh" "$REPO_DIR/join-hub.sh" "$REPO_DIR/hub/deploy-gcp.sh"
for f in "$REPO_DIR/bin/"*; do
    link_item "$f" "$HOME/.local/bin/$(basename "$f")"
done
# Remove dangling symlinks in ~/.local/bin that pointed to renamed scripts in this repo
for l in "$HOME/.local/bin/"*; do
    [ -L "$l" ] || continue
    target="$(readlink "$l")"
    case "$target" in
        "$REPO_DIR/bin/"*) [ -e "$l" ] || rm -f "$l" ;;
    esac
done
link_item "$REPO_DIR/claude/statusline-command.sh" "$HOME/.claude/statusline-command.sh"

echo "==> Linking shared CLAUDE.md, tmux.conf, agent-deck config & handoff skills"
link_item "$REPO_DIR/claude/CLAUDE.md" "$HOME/.claude/CLAUDE.md"
link_item "$REPO_DIR/claude/CLAUDE.md" "$WORK_CONFIG_DIR/CLAUDE.md"
link_item "$REPO_DIR/tmux/tmux.conf" "$HOME/.tmux.conf"

mkdir -p -m 700 "$HOME/.config/agent-deck"
chmod 600 "$REPO_DIR/agent-deck/config.toml"
link_item "$REPO_DIR/agent-deck/config.toml" "$HOME/.config/agent-deck/config.toml"

for skill_dir in "$REPO_DIR/skills/agy/"*; do
    [ -d "$skill_dir" ] || continue
    link_item "$skill_dir" "$HOME/.gemini/config/skills/$(basename "$skill_dir")"
done
for skill_dir in "$REPO_DIR/skills/claude/"*; do
    [ -d "$skill_dir" ] || continue
    name="$(basename "$skill_dir")"
    link_item "$skill_dir" "$HOME/.claude/skills/$name"
    link_item "$skill_dir" "$WORK_CONFIG_DIR/skills/$name"
done
for skill_dir in "$REPO_DIR/skills/shared/"*; do
    [ -d "$skill_dir" ] || continue
    name="$(basename "$skill_dir")"
    link_item "$skill_dir" "$HOME/.gemini/config/skills/$name"
    link_item "$skill_dir" "$HOME/.claude/skills/$name"
    link_item "$skill_dir" "$WORK_CONFIG_DIR/skills/$name"
done

echo "==> Merging non-secret base settings"
merge_json "$REPO_DIR/claude/settings.base.json" "$HOME/.claude/settings.json"
if [ ! -e "$WORK_CONFIG_DIR/settings.json" ] || [ -L "$WORK_CONFIG_DIR/settings.json" ]; then
    link_item "$HOME/.claude/settings.json" "$WORK_CONFIG_DIR/settings.json"
fi
merge_json "$REPO_DIR/agy/settings.base.json" "$HOME/.gemini/antigravity-cli/settings.json"

if [ "$INSTALL_PLUGINS" -eq 1 ]; then
    echo "==> Installing curated plugins"
    if command -v claude >/dev/null 2>&1; then
        claude plugin marketplace add DietrichGebert/ponytail 2>/dev/null || true
        for p in \
            "superpowers@claude-plugins-official" \
            "code-review@claude-plugins-official" \
            "feature-dev@claude-plugins-official" \
            "ponytail@ponytail" \
            "agent-discussion@anthropic-plugin-directory"; do
            claude plugin install "$p" 2>/dev/null || echo "  warn: could not install $p"
        done
    else
        echo "  skip: claude CLI not found on PATH"
    fi

    if command -v agy >/dev/null 2>&1; then
        CACHE_BASE="$HOME/.claude/plugins/cache"
        for pattern in \
            "claude-plugins-official/superpowers/*" \
            "claude-plugins-official/code-review/*" \
            "claude-plugins-official/feature-dev/*" \
            "ponytail/ponytail/*" \
            "anthropic-plugin-directory/agent-discussion/*"; do
            # shellcheck disable=SC2086
            dir=$(ls -dt $CACHE_BASE/$pattern 2>/dev/null | head -1 || true)
            if [ -n "$dir" ] && [ -d "$dir" ]; then
                agy plugin install "$dir" >/dev/null 2>&1 || echo "  warn: agy plugin install failed for $dir"
            fi
        done
        if [ -d "$HOME/.gemini/config/plugins/agent-discussion/skills/agent-discussion" ]; then
            link_item "$HOME/.gemini/config/plugins/agent-discussion/skills/agent-discussion" \
                      "$WORK_CONFIG_DIR/skills/agent-discussion"
        fi
    else
        echo "  skip: agy CLI not found on PATH"
    fi

    echo "==> Checking agent-deck binary & user services"
    if ! command -v agent-deck >/dev/null 2>&1 && [ ! -x "$HOME/.local/bin/agent-deck" ]; then
        if command -v curl >/dev/null 2>&1; then
            tmp_ad="$(mktemp)"
            if curl -fsSL https://raw.githubusercontent.com/asheshgoplani/agent-deck/main/install.sh -o "$tmp_ad"; then
                bash "$tmp_ad" --dir "$HOME/.local/bin" --non-interactive --skip-tmux-config || echo "  warn: agent-deck install failed"
            fi
            rm -f "$tmp_ad"
        fi
    fi

    if [ -x "$HOME/.local/bin/agent-deck" ] && command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
        mkdir -p "$HOME/.config/systemd/user"
        cat > "$HOME/.config/systemd/user/agent-deck-notify.service" <<EOF
[Unit]
Description=Agent Deck Transition & Completion Notify Daemon
After=network.target

[Service]
Type=simple
ExecStart=$HOME/.local/bin/agent-deck notify-daemon
Restart=on-failure
RestartSec=3
Environment=PATH=$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin

[Install]
WantedBy=default.target
EOF
        systemctl --user daemon-reload
        systemctl --user enable --now agent-deck-notify.service
        echo "  enabled systemd user service: agent-deck-notify.service"
    fi
fi

install_auto_sync() {
    if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
        local udir="$HOME/.config/systemd/user"
        mkdir -p "$udir"
        cat > "$udir/agent-ctl-sync.service" <<EOF
[Unit]
Description=Two-way sync for agent-ctl

[Service]
Type=oneshot
ExecStart=$REPO_DIR/sync.sh
EOF
        cat > "$udir/agent-ctl-sync.timer" <<'EOF'
[Unit]
Description=Two-way auto-sync for agent-ctl every 5 minutes

[Timer]
OnBootSec=1m
OnUnitActiveSec=5m
Persistent=true

[Install]
WantedBy=timers.target
EOF
        systemctl --user daemon-reload
        systemctl --user enable --now agent-ctl-sync.timer
        echo "==> Enabled systemd user timer: agent-ctl-sync.timer (every 5m)"
    elif command -v crontab >/dev/null 2>&1; then
        local marker="# agent-ctl-sync"
        local line="*/5 * * * * $REPO_DIR/sync.sh $marker"
        (crontab -l 2>/dev/null | grep -vF "$marker" || true; echo "$line") | crontab -
        echo "==> Enabled cron job (every 5m)"
    else
        echo "  warn: neither systemd user daemon nor crontab available." >&2
    fi
}

disable_auto_sync() {
    if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
        systemctl --user disable --now agent-ctl-sync.timer 2>/dev/null || true
        rm -f "$HOME/.config/systemd/user/agent-ctl-sync.timer" \
              "$HOME/.config/systemd/user/agent-ctl-sync.service"
        systemctl --user daemon-reload 2>/dev/null || true
    fi
    if command -v crontab >/dev/null 2>&1; then
        (crontab -l 2>/dev/null | grep -vF "# agent-ctl-sync" || true) | crontab - 2>/dev/null || true
    fi
    echo "==> Disabled auto-sync timer"
}

case "$AUTO_SYNC" in
    enable)  install_auto_sync ;;
    disable) disable_auto_sync ;;
esac

if [ "$JOIN_HUB" -eq 1 ]; then
    if [ -n "$JOIN_HUB_NAME" ]; then
        "$REPO_DIR/join-hub.sh" "$JOIN_HUB_NAME"
    else
        "$REPO_DIR/join-hub.sh"
    fi
fi

mkdir -p "$CONFIG_DIR"
echo "==> Done! Sign in once per machine with:"
echo "    agy login && claude-personal auth login && claude-work auth login"
