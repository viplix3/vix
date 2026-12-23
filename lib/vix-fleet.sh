#!/usr/bin/env bash
# Run one command at one exact commit on several PCs in parallel, through the agent-deck hub.
set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLAN="$SCRIPT_DIR/vix-plan.sh"
# Keepalives end the run when a PC drops off mid-command instead of hanging.
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)

usage() {
    cat <<'EOF'
Usage:
  vix-fleet.sh status [--hub <user@host>] [--json]
  vix-fleet.sh run --cmd <command> [--pc <name> ...] [--repo <remote-path>]
                   [--hub <user@host>] [--allow-unpushed] [--step <id>] [--dry-run]

status  List the PCs registered on the hub.
run     Run <command> on each PC in a temporary git worktree at this repo's HEAD commit.
        Exits non-zero if any PC fails. Uncommitted changes are not included.

Options for run:
  --cmd <command>    Shell command to run
  --pc <name>        Target PC, repeatable (default: every registered PC that is reachable)
  --repo <path>      Repo path on the PCs; relative paths and ~/ start at the remote home
                     (default: this repo's path relative to your home directory)
  --allow-unpushed   Skip the check that HEAD is pushed to origin
  --step <id>        Track this vix-plan step
  --dry-run          Print the plan only (without --pc it still asks the hub which PCs are up)
EOF
}

die() { echo "Error: $*" >&2; exit 1; }

# Hub lookup mirrors bin/vix (hub-token), which cannot be sourced.
resolve_hub() {
    local cfg="${XDG_CONFIG_HOME:-$HOME/.config}" ts_bin host
    HUB="$1"
    if [ -z "$HUB" ]; then
        # shellcheck disable=SC1090,SC1091
        [ -f "$cfg/agent-ctl/config.env" ] && source "$cfg/agent-ctl/config.env"
        # shellcheck disable=SC1090,SC1091
        [ -f "$cfg/vix/config.env" ] && source "$cfg/vix/config.env"
        if [ -f "$cfg/vix/hub.env" ]; then
            # shellcheck disable=SC1090,SC1091
            source "$cfg/vix/hub.env"
        elif [ -f "$cfg/agent-ctl/hub.env" ]; then
            # shellcheck disable=SC1090,SC1091
            source "$cfg/agent-ctl/hub.env"
        fi
        HUB="${VIX_HUB_SSH:-${AGENT_CTL_HUB_SSH:-${HUB_SSH:-}}}"
    fi
    if [ -z "$HUB" ]; then
        ts_bin="$(command -v tailscale || true)"
        [ -n "$ts_bin" ] || ts_bin="/Applications/Tailscale.app/Contents/MacOS/Tailscale"
        host="$("$ts_bin" status --json 2>/dev/null | jq -r '(.Self.UserID // null) as $uid | select($uid != null) | .Peer // {} | to_entries[].value | select((.UserID // null) == $uid and ((.HostName // "") | startswith("agent-deck-hub"))) | (.DNSName // "" | rtrimstr(".")) | select(. != "")' || true)"
        case "$host" in
            ""|*$'\n'*) die "hub address not configured. Run join-hub.sh or pass --hub <user@host>." ;;
        esac
        HUB="${VIX_HUB_USER:-$USER}@${host}"
    fi
    case "$HUB" in -*|*[[:space:]]*) die "invalid hub address: '$HUB'." ;; esac
}

# Print the hub's registered PCs as a JSON array; fails if the hub cannot provide one.
remotes_json() {
    # shellcheck disable=SC2088
    ssh -n "${SSH_OPTS[@]}" "$HUB" '~/.local/bin/agent-deck remote list --json' 2>/dev/null \
        | jq -e 'if type == "array" then . else error("not an array") end' 2>/dev/null
}

cmd_status() {
    local hub="" json=0 list
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --hub) hub="${2:?--hub requires user@host}"; shift ;;
            --json) json=1 ;;
            -h|--help) usage; return 0 ;;
            *) die "unknown option: $1" ;;
        esac
        shift
    done
    resolve_hub "$hub"
    if ! list="$(remotes_json)"; then
        [ "$json" -eq 0 ] || die "could not get JSON from 'agent-deck remote list' on hub $HUB."
        # shellcheck disable=SC2088
        ssh -n "${SSH_OPTS[@]}" "$HUB" '~/.local/bin/agent-deck remote list' \
            || die "could not list PCs on hub $HUB."
    elif [ "$json" -eq 1 ]; then
        printf '%s\n' "$list"
    elif [ "$(jq length <<<"$list")" -eq 0 ]; then
        echo "(no PCs registered on $HUB)"
    else
        jq -r '["NAME", "VERSION", "LAST_POLL", "HOST"],
               (.[] | [.name, .version, .last_poll_status, .host] | map(if (. // "") == "" then "-" else . end))
               | @tsv' <<<"$list" | awk -F '\t' '{ printf "%-24s  %-24s  %-10s  %s\n", $1, $2, $3, $4 }'
    fi
}

# pc_ssh <target> <remote command>: reach a PC from the hub, which holds the keys to all of them.
pc_ssh() {
    ssh "${SSH_OPTS[@]}" "$HUB" "ssh ${SSH_OPTS[*]} $1 $2"
}

# Print the script a PC runs. It is wrapped in main() so bash reads all of it before
# git or the command can consume the stdin it arrives on.
remote_script() {
    printf 'SHA=%q\nREPO=%q\nCMD=%q\n' "$1" "$2" "$3"
    cat <<'EOF'
main() {
    set -euo pipefail
    case "$REPO" in "~/"*) REPO="$HOME/${REPO#??}" ;; esac
    cd "$REPO"
    REPO="$PWD"
    export GIT_TERMINAL_PROMPT=0
    if ! git cat-file -e "$SHA^{commit}" 2>/dev/null; then
        git fetch -q origin "$SHA" 2>/dev/null \
            || git fetch -q origin '+refs/heads/*:refs/remotes/origin/*' 2>/dev/null \
            || git fetch -q origin
        git cat-file -e "$SHA^{commit}" 2>/dev/null || { echo "commit $SHA is not available in $REPO" >&2; exit 1; }
    fi
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/vix-fleet.XXXXXX")"
    trap 'cd /; git -C "$REPO" worktree remove --force "$tmp/src" >/dev/null 2>&1 || true; rm -rf "$tmp"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    git worktree add -q --detach "$tmp/src" "$SHA"
    cd "$tmp/src"
    # Login shell: a plain ssh command does not get the user's PATH.
    rc=0
    bash -lc "$CMD" || rc=$?
    exit "$rc"
}
main </dev/null
EOF
}

cmd_run() {
    local hub="" cmd="" repo="" step="" allow_unpushed=0 dry_run=0 pc sha top home list host rc failed=0
    local wanted=() pcs=() hosts=() skipped=() i
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --hub) hub="${2:?--hub requires user@host}"; shift ;;
            --cmd) cmd="${2:?--cmd requires a command}"; shift ;;
            --repo) repo="${2:?--repo requires a path}"; shift ;;
            --step) step="${2:?--step requires an id}"; shift ;;
            --pc)
                pc="${2:?--pc requires a name}"
                [[ "$pc" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid --pc name: '$pc'."
                # Names hold no spaces, so a space-joined list is a safe membership test.
                case " ${wanted[*]-} " in *" $pc "*) ;; *) wanted+=("$pc") ;; esac
                shift
                ;;
            --allow-unpushed) allow_unpushed=1 ;;
            --dry-run) dry_run=1 ;;
            -h|--help) usage; return 0 ;;
            *) die "unknown option: $1" ;;
        esac
        shift
    done
    case "$cmd" in *[![:space:]]*) ;; *) die "--cmd <command> is required." ;; esac
    case "$step" in -*) die "invalid step: '$step'." ;; esac

    sha="$(git rev-parse HEAD)" || die "run this inside a git repository with at least one commit."
    if [ "$allow_unpushed" -eq 0 ] && [ -z "$(git branch -r --list 'origin/*' --contains "$sha")" ]; then
        die "commit $sha is not pushed to origin; push it, or pass --allow-unpushed."
    fi
    if [ -z "$repo" ]; then
        # The main checkout, not a linked worktree that exists only on this PC.
        top="$(git worktree list --porcelain | sed -n '1s/^worktree //p')"
        home="$(cd -P "$HOME" && pwd)"
        repo="$top"
        # shellcheck disable=SC2088
        case "$top" in "$home"/*) repo="~/${top#"$home"/}" ;; esac
    fi
    resolve_hub "$hub"

    work="$(mktemp -d)"
    trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$work"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [ "$dry_run" -eq 1 ] && [ "${#wanted[@]}" -gt 0 ]; then
        pcs=("${wanted[@]}")
    else
        list="$(remotes_json)" || die "could not list PCs on hub $HUB."
        while IFS=$'\t' read -r pc host; do
            [ -n "$pc" ] || continue
            [ "${#wanted[@]}" -eq 0 ] || case " ${wanted[*]} " in *" $pc "*) ;; *) continue ;; esac
            [[ "$pc" =~ ^[A-Za-z0-9._-]+$ ]] || die "hub returned an invalid PC name: '$pc'."
            [[ "$host" =~ ^[A-Za-z0-9_][A-Za-z0-9._@:-]*$ ]] || die "hub returned an invalid host for $pc: '$host'."
            pcs+=("$pc")
            hosts+=("$host")
        done < <(jq -r '.[] | [.name // "", .host // ""] | @tsv' <<<"$list")

        if [ "${#wanted[@]}" -gt 0 ]; then
            for pc in "${wanted[@]}"; do
                case " ${pcs[*]-} " in *" $pc "*) ;; *) die "PC '$pc' is not registered on hub $HUB." ;; esac
            done
        elif [ "${#pcs[@]}" -gt 0 ]; then
            # The hub's cached poll status is usually "unknown", so ask each PC.
            for i in "${!pcs[@]}"; do
                (pc_ssh "${hosts[$i]}" true </dev/null >/dev/null 2>&1 && : > "$work/$i.up") &
            done
            wait
            local up_pcs=() up_hosts=()
            for i in "${!pcs[@]}"; do
                if [ -f "$work/$i.up" ]; then
                    up_pcs+=("${pcs[$i]}")
                    up_hosts+=("${hosts[$i]}")
                else
                    skipped+=("${pcs[$i]}")
                fi
            done
            pcs=(${up_pcs[@]+"${up_pcs[@]}"})
            hosts=(${up_hosts[@]+"${up_hosts[@]}"})
        fi
    fi
    [ "${#skipped[@]}" -eq 0 ] || echo "Skipped (unreachable): ${skipped[*]}"
    [ "${#pcs[@]}" -gt 0 ] || die "No target PCs are online on hub $HUB."

    printf 'Hub:  %s\nSHA:  %s\nPCs:  %s\nRepo: %s\nCmd:  %s\n' "$HUB" "$sha" "${pcs[*]}" "$repo" "$cmd"
    [ "$dry_run" -eq 0 ] || return 0

    if [ -n "$step" ] && [ ! -x "$PLAN" ]; then
        echo "Warning: $PLAN not found; step $step is not tracked." >&2
        step=""
    fi
    if [ -n "$step" ]; then
        "$PLAN" start "$step" --agent fleet --branch "$(git rev-parse --abbrev-ref HEAD)" --session "fleet:${pcs[*]}" \
            || die "vix-plan.sh could not start step $step; nothing was run."
    fi

    remote_script "$sha" "$repo" "$cmd" > "$work/script"
    for i in "${!pcs[@]}"; do
        (
            rc=0
            pc_ssh "${hosts[$i]}" "bash -s" < "$work/script" > "$work/$i.log" 2>&1 || rc=$?
            echo "$rc" > "$work/$i.rc"
        ) &
    done
    wait

    for i in "${!pcs[@]}"; do
        printf '\n=== %s ===\n' "${pcs[$i]}"
        cat "$work/$i.log"
    done
    printf '\n%-24s  %-6s  %s\n' PC RESULT EXIT
    for i in "${!pcs[@]}"; do
        rc="$(cat "$work/$i.rc" 2>/dev/null || echo lost)"
        if [ "$rc" = 0 ]; then
            printf '%-24s  %-6s  %s\n' "${pcs[$i]}" PASS 0
        else
            printf '%-24s  %-6s  %s\n' "${pcs[$i]}" FAIL "$rc"
            failed=1
        fi
    done

    if [ -n "$step" ]; then
        if [ "$failed" -eq 0 ]; then
            "$PLAN" "done" "$step" || die "could not mark step $step as done."
        else
            "$PLAN" fail "$step" || echo "Warning: could not mark step $step as failed." >&2
        fi
    fi
    return "$failed"
}

case "${1:-}" in
    status) shift; cmd_status "$@" ;;
    run) shift; cmd_run "$@" ;;
    -h|--help) usage ;;
    "") usage >&2; exit 1 ;;
    *) die "unknown subcommand: $1 (expected status or run)" ;;
esac
