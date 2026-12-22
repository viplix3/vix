#!/usr/bin/env bash
# Pull-only automatic git sync for a vix git checkout.
# Safe with protected `main`: never auto-commits or pushes. Fast-forwards clean
# `main` checkouts only and re-applies links/settings when upstream moves (and
# retries install.sh on the next run if a previous install failed).
set -euo pipefail

REPO_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_DIR="${XDG_STATE_HOME:-$HOME/.local/state}"
LOG_FILE="$LOG_DIR/vix-sync.log"
STAMP_FILE="$LOG_DIR/vix-sync.installed-sha"
LOCK_BASE="${XDG_RUNTIME_DIR:-/tmp}/vix-sync-${USER:-$(id -u)}"

mkdir -p "$LOG_DIR" "$(dirname "$LOCK_BASE")"
log() { printf '%s %s\n' "$(date -Iseconds)" "$*" >> "$LOG_FILE"; }

dir_mtime() {
    stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0
}

if command -v flock >/dev/null 2>&1; then
    exec 9>"${LOCK_BASE}.lock"
    if ! flock -n 9; then
        log "skip: sync lock held (${LOCK_BASE}.lock)"
        exit 0
    fi
else
    LOCK_DIR="${LOCK_BASE}.lockdir"
    RECOVER_DIR="${LOCK_BASE}.recover"
    acquire_lockdir() {
        if mkdir "$LOCK_DIR" 2>/dev/null; then
            printf '%s\n' "$$" > "$LOCK_DIR/pid"
            return 0
        fi
        return 1
    }
    if ! acquire_lockdir; then
        # Serialize stale detection, removal, and re-acquisition under RECOVER_DIR
        if ! mkdir "$RECOVER_DIR" 2>/dev/null; then
            log "skip: sync lock held ($LOCK_DIR)"
            exit 0
        fi
        trap 'rmdir "$RECOVER_DIR" 2>/dev/null || true' EXIT
        acquired=0
        if [ ! -d "$LOCK_DIR" ]; then
            if acquire_lockdir; then
                acquired=1
            fi
        else
            owner_pid="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
            stale=0
            if [ -n "$owner_pid" ]; then
                if ! kill -0 "$owner_pid" 2>/dev/null; then
                    stale=1
                fi
            else
                now="$(date +%s)"
                mtime="$(dir_mtime "$LOCK_DIR")"
                if [ "$mtime" -gt 0 ] && [ $((now - mtime)) -ge 60 ]; then
                    stale=1
                fi
            fi
            if [ "$stale" -eq 1 ]; then
                rm -rf "$LOCK_DIR"
                if acquire_lockdir; then
                    acquired=1
                    log "warn: recovered stale sync lock ($LOCK_DIR)"
                fi
            fi
        fi
        rmdir "$RECOVER_DIR" 2>/dev/null || true
        trap - EXIT
        if [ "$acquired" -ne 1 ]; then
            log "skip: sync lock held ($LOCK_DIR)"
            exit 0
        fi
    fi
    cleanup_lockdir() {
        if [ "$(cat "$LOCK_DIR/pid" 2>/dev/null || true)" = "$$" ]; then
            rm -rf "$LOCK_DIR" 2>/dev/null || true
        fi
    }
    trap cleanup_lockdir EXIT
fi

cd "$REPO_DIR"
git_top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
if [ -z "$git_top" ] || [ "$(cd -P "$git_top" && pwd)" != "$REPO_DIR" ]; then
    log "skip: $REPO_DIR is not a git checkout root (re-run bootstrap.sh to update release installs)"
    exit 0
fi

if ! git remote get-url origin >/dev/null 2>&1; then
    log "skip: no origin remote configured"
    exit 0
fi

git_dir="$(git rev-parse --git-dir)"
if [ -d "$git_dir/rebase-merge" ] || [ -d "$git_dir/rebase-apply" ] || [ -f "$git_dir/MERGE_HEAD" ]; then
    log "warn: unresolved rebase/merge in $REPO_DIR; skipping"
    exit 0
fi

branch="$(git symbolic-ref --short HEAD 2>/dev/null || true)"
if [ "$branch" != "main" ]; then
    log "skip: on branch '${branch:-detached}' (pull-only sync only updates 'main')"
    exit 0
fi

if [ -n "$(git status --porcelain)" ]; then
    log "skip: local uncommitted changes in $REPO_DIR"
    exit 0
fi

if ! git fetch --quiet origin 2>>"$LOG_FILE"; then
    log "warn: git fetch failed (offline?)"
    exit 0
fi

if ! git rev-parse --verify "@{u}" >/dev/null 2>&1; then
    log "skip: no upstream branch set"
    exit 0
fi

local_head="$(git rev-parse HEAD)"
remote_head="$(git rev-parse "@{u}")"

need_install=0
if [ "$local_head" != "$remote_head" ]; then
    if git merge --ff-only --quiet "$remote_head" 2>>"$LOG_FILE"; then
        new_head="$(git rev-parse HEAD)"
        if [ "$new_head" != "$local_head" ]; then
            local_head="$new_head"
            need_install=1
            log "fast-forwarded main to ${local_head:0:7}"
        else
            log "skip: local main (${local_head:0:7}) is ahead of origin (${remote_head:0:7})"
        fi
    else
        log "warn: local main diverged from origin (${remote_head:0:7}); skipping — sync manually"
        exit 0
    fi
fi

if [ "$need_install" -eq 0 ] && [ -f "$STAMP_FILE" ] && [ "$(cat "$STAMP_FILE")" != "$local_head" ]; then
    need_install=1
fi

if [ "$need_install" -eq 1 ]; then
    printf 'pending\n' > "$STAMP_FILE"
    if "$REPO_DIR/install.sh" --no-plugins >>"$LOG_FILE" 2>&1; then
        printf '%s\n' "$local_head" > "$STAMP_FILE"
    else
        log "warn: install.sh returned non-zero for ${local_head:0:7}; will retry next run"
    fi
fi
