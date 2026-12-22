#!/usr/bin/env bash
# Pull-only automatic git sync for a vix git checkout.
# Safe with protected `main`: never auto-commits or pushes. Fast-forwards clean
# `main` checkouts only and re-applies links/settings when upstream moves (and
# retries install.sh on the next run if a previous install failed).
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_DIR="${XDG_STATE_HOME:-$HOME/.local/state}"
LOG_FILE="$LOG_DIR/vix-sync.log"
STAMP_FILE="$LOG_DIR/vix-sync.installed-sha"
LOCK_DIR="${XDG_RUNTIME_DIR:-/tmp}/vix-sync-${USER:-$(id -u)}.lock"

mkdir -p "$LOG_DIR" "$(dirname "$LOCK_DIR")"
log() { printf '%s %s\n' "$(date -Iseconds)" "$*" >> "$LOG_FILE"; }

dir_mtime() {
    stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0
}

if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    now="$(date +%s)"
    mtime="$(dir_mtime "$LOCK_DIR")"
    if [ "$mtime" -gt 0 ] && [ $((now - mtime)) -ge 1800 ]; then
        rmdir "$LOCK_DIR" 2>/dev/null || true
        if ! mkdir "$LOCK_DIR" 2>/dev/null; then
            log "skip: sync lock held ($LOCK_DIR)"
            exit 0
        fi
        log "warn: cleared stale sync lock ($LOCK_DIR)"
    else
        log "skip: sync lock held ($LOCK_DIR)"
        exit 0
    fi
fi
trap 'rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT

cd "$REPO_DIR"
if [ ! -d .git ] && ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    log "skip: $REPO_DIR is not a git checkout (re-run bootstrap.sh to update release installs)"
    exit 0
fi

if ! git remote get-url origin >/dev/null 2>&1; then
    log "skip: no origin remote configured"
    exit 0
fi

if [ -d .git/rebase-merge ] || [ -d .git/rebase-apply ] || [ -f .git/MERGE_HEAD ]; then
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
        local_head="$(git rev-parse HEAD)"
        need_install=1
        log "fast-forwarded main to ${local_head:0:7}"
    else
        log "warn: local main diverged from origin (${remote_head:0:7}); skipping — sync manually"
        exit 0
    fi
elif [ -f "$STAMP_FILE" ] && [ "$(cat "$STAMP_FILE")" != "$local_head" ]; then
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
