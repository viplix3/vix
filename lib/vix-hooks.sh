#!/usr/bin/env bash
# Install, remove, or inspect the vix git hooks (hooks/pre-commit, hooks/pre-push).
set -euo pipefail

HOOKS_SRC="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/../hooks" && pwd)"
HOOKS=(pre-commit pre-push)

usage() {
    cat <<'EOF'
Usage: vix-hooks.sh <install|uninstall|status> [--repo | --global] [--force] [-h|--help]

  install    Link the hooks into this repo, or set core.hooksPath with --global
  uninstall  Remove only what install created
  status     Show this repo's hooks and the global core.hooksPath

  --repo     Act on the current repository (default)
  --global   Act on the global git config (git then ignores each repo's own .git/hooks)
  --force    Replace existing hooks without a backup, or a different core.hooksPath
EOF
}

die() { echo "Error: $*" >&2; exit 1; }

# Sets HOOKS_DIR to the current repo's hooks directory (honors core.hooksPath).
find_hooks_dir() {
    HOOKS_DIR="$(git rev-parse --git-path hooks 2>/dev/null)" || return 1
    if [ -d "$HOOKS_DIR" ]; then
        HOOKS_DIR="$(cd -P "$HOOKS_DIR" && pwd)"
    fi
}

global_path() { git config --global --path --get core.hooksPath || true; }

install_repo() {
    local hook dest bak custom_path
    find_hooks_dir || die "not inside a git repository"
    if [ "$HOOKS_DIR" = "$HOOKS_SRC" ]; then
        echo "Already active through core.hooksPath: $HOOKS_SRC"
        return 0
    fi
    custom_path="$(git config --path --get core.hooksPath 2>/dev/null || true)"
    if [ -n "$custom_path" ] && [ "$custom_path" != "$HOOKS_SRC" ]; then
        die "core.hooksPath is set to '$custom_path'; refusing --repo install into a custom hooks directory (unset core.hooksPath or use --global --force)"
    fi
    mkdir -p "$HOOKS_DIR"
    for hook in "${HOOKS[@]}"; do
        dest="$HOOKS_DIR/$hook"
        if [ -L "$dest" ] && [ "$(readlink "$dest")" = "$HOOKS_SRC/$hook" ]; then
            echo "Already installed: $dest"
            continue
        fi
        if [ -e "$dest" ] || [ -L "$dest" ]; then
            if [ "$force" -eq 1 ]; then
                rm -f "$dest"
            else
                bak="$dest.bak.$(date +%Y%m%d%H%M%S)"
                if [ -e "$bak" ] || [ -L "$bak" ]; then
                    die "backup already exists: $bak"
                fi
                mv "$dest" "$bak"
                echo "Backed up: $bak"
            fi
        fi
        ln -s "$HOOKS_SRC/$hook" "$dest"
        echo "Installed: $dest"
    done
}

uninstall_repo() {
    local hook dest
    find_hooks_dir || die "not inside a git repository"
    for hook in "${HOOKS[@]}"; do
        dest="$HOOKS_DIR/$hook"
        [ -L "$dest" ] || continue
        case "$(readlink "$dest")" in
            "$HOOKS_SRC"/*) rm -f "$dest"; echo "Removed: $dest" ;;
        esac
    done
}

install_global() {
    local current
    current="$(global_path)"
    if [ -n "$current" ] && [ "$current" != "$HOOKS_SRC" ] && [ "$force" -eq 0 ]; then
        die "global core.hooksPath is already '$current' (use --force to replace it)"
    fi
    git config --global core.hooksPath "$HOOKS_SRC"
    echo "Set global core.hooksPath: $HOOKS_SRC"
}

uninstall_global() {
    if [ "$(global_path)" = "$HOOKS_SRC" ]; then
        git config --global --unset core.hooksPath
        echo "Unset global core.hooksPath"
    else
        echo "Global core.hooksPath is not managed by vix; left unchanged"
    fi
}

status() {
    local hook dest current
    if ! find_hooks_dir; then
        echo "repo: not inside a git repository"
    elif [ "$HOOKS_DIR" = "$HOOKS_SRC" ]; then
        echo "repo: vix hooks active through core.hooksPath"
    else
        echo "repo: $HOOKS_DIR"
        for hook in "${HOOKS[@]}"; do
            dest="$HOOKS_DIR/$hook"
            if [ -L "$dest" ]; then
                echo "  $hook -> $(readlink "$dest")"
            elif [ -e "$dest" ]; then
                echo "  $hook: not managed by vix"
            else
                echo "  $hook: not installed"
            fi
        done
    fi
    current="$(global_path)"
    if [ "$current" = "$HOOKS_SRC" ]; then
        echo "global core.hooksPath: $current (vix)"
    else
        echo "global core.hooksPath: ${current:-not set}"
    fi
}

action=""
scope=repo
force=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        install|uninstall|status)
            [ -z "$action" ] || die "only one action is allowed"
            action="$1"
            ;;
        --repo) scope=repo ;;
        --global) scope=global ;;
        --force) force=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    esac
    shift
done

case "$action" in
    "") usage >&2; exit 1 ;;
    status) status ;;
    *) "${action}_${scope}" ;;
esac
