#!/usr/bin/env bash
# Two-way automatic git sync for an agent-ctl fork/config repo.
# Safe for unattended timers: commits local edits, rebases onto origin
# (aborting cleanly on conflict), pushes, and re-applies links/settings on pull.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_DIR="${XDG_STATE_HOME:-$HOME/.local/state}"
LOG_FILE="$LOG_DIR/agent-ctl-sync.log"
LOCK_DIR="${XDG_RUNTIME_DIR:-/tmp}/agent-ctl-sync-${USER:-$(id -u)}.lock"
HOST="$(hostname -s 2>/dev/null || hostname)"
COMMIT_MSG="${1:-auto-sync: $HOST $(date -u +%Y-%m-%dT%H:%M:%SZ)}"

mkdir -p "$LOG_DIR" "$(dirname "$LOCK_DIR")"
log() { printf '%s %s\n' "$(date -Iseconds)" "$*" >> "$LOG_FILE"; }

if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    exit 0
fi
trap 'rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT

cd "$REPO_DIR"
if ! git remote get-url origin >/dev/null 2>&1; then
    log "skip: no origin remote configured"
    exit 0
fi

if [ -d .git/rebase-merge ] || [ -d .git/rebase-apply ] || [ -f .git/MERGE_HEAD ]; then
    log "warn: unresolved rebase/merge in $REPO_DIR; skipping"
    exit 0
fi

if [ -n "$(git status --porcelain)" ]; then
    git add -A
    if ! git diff --cached --quiet; then
        git commit -q -m "$COMMIT_MSG"
        log "committed local edits ($(git rev-parse --short HEAD))"
    fi
fi

if ! git fetch --quiet origin 2>>"$LOG_FILE"; then
    log "warn: git fetch failed (offline?)"
    exit 0
fi

if ! git rev-parse --verify "@{u}" >/dev/null 2>&1; then
    log "skip: no upstream branch set"
    exit 0
fi

remote_head="$(git rev-parse "@{u}")"
base="$(git merge-base HEAD "@{u}")"

pulled=0
if [ "$remote_head" != "$base" ]; then
    if git rebase --quiet "$remote_head" 2>>"$LOG_FILE"; then
        pulled=1
        log "rebased onto origin (${remote_head:0:7})"
    else
        git rebase --abort 2>/dev/null || true
        log "error: rebase conflict with origin (${remote_head:0:7}); aborted cleanly — resolve in $REPO_DIR"
        exit 0
    fi
fi

if [ "$(git rev-parse HEAD)" != "$remote_head" ]; then
    if git push --quiet 2>>"$LOG_FILE"; then
        log "pushed $(git rev-parse --short HEAD)"
    else
        log "warn: git push failed"
    fi
fi

if [ "$pulled" -eq 1 ]; then
    "$REPO_DIR/install.sh" --no-plugins >>"$LOG_FILE" 2>&1 || log "warn: install.sh returned non-zero"
fi
