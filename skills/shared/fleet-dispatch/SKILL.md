---
name: fleet-dispatch
description: >-
  Distribute and coordinate parallel work (simulation runs, test suites, builds,
  code reviews, or independent tasks) across multiple PCs registered on your
  agent-deck hub over Tailscale. Use whenever the user asks to split work across
  machines, parallelize tests/simulations on multiple PCs, or run tasks on
  another PC in the fleet.
---

# Fleet Dispatch (Multi-PC Parallel Coordination)

Coordinate work across multiple machines registered on your `agent-deck` hub so heavy tasks (simulations, test suites, builds, batch analyses) finish faster in parallel, with every worker visible live on your phone/web hub.

## 1. Discover Online PCs & Capacity

Load hub config (`HUB_SSH` from `~/.config/vix/hub.env` with legacy fallback `~/.config/agent-ctl/hub.env`, or `$VIX_HUB_SSH`):

```bash
CFG_BASE="${XDG_CONFIG_HOME:-$HOME/.config}"
if [ -f "${CFG_BASE}/vix/hub.env" ]; then
    # shellcheck disable=SC1090,SC1091
    source "${CFG_BASE}/vix/hub.env"
elif [ -f "${CFG_BASE}/agent-ctl/hub.env" ]; then
    # shellcheck disable=SC1090,SC1091
    source "${CFG_BASE}/agent-ctl/hub.env"
fi
HUB_SSH="${VIX_HUB_SSH:-${AGENT_CTL_HUB_SSH:-${HUB_SSH:?Set HUB_SSH or run join-hub.sh / hub/deploy-gcp.sh}}}"

# List registered PCs and check who is online
ssh "$HUB_SSH" '~/.local/bin/agent-deck remote list'
```

Before assigning shards, check each candidate PC's resources and prerequisites (CPU cores, RAM, GPU, Docker images, datasets, and repo checkout path):

```bash
ssh "$HUB_SSH" '~/.local/bin/agent-deck remote <pc> status --json'
```

- Weight shard sizes by machine capacity (e.g., give a desktop workstation more simulation/test shards than a laptop).
- Skip any PC that is offline or missing required local datasets/Docker images; report why it was skipped.

## 2. Synchronize Exact Code State First

Never run distributed tests or edits on mismatched commits:

1. Ensure local changes are committed to a branch (e.g., `wip/<task>`) and pushed to the shared git remote, and capture the exact SHA (`git rev-parse HEAD`).
2. Have each remote shard fetch and check out that exact SHA — use a **dedicated git worktree** (`-w fleet-<shard> -b`) if the remote PC already has an active checkout or uncommitted edits.

## 3. Choose the Right Account Profile (Guardrail)

- Inside `$VIX_WORK_DIR` (or `$AGENT_CTL_WORK_DIR`, default `~/dev/work`) or any proprietary/work repository: **always pass `--account work`** for Claude workers. Never route proprietary repos to `--account personal`.
- Outside work repos: default to `--account personal` unless the user specifies otherwise.

## 4. Launch Independent Shards in Parallel

Split the workload into **disjoint shards** (e.g., test-list slices, parameter sweeps, independent modules) with explicit completion criteria and a structured summary output (JSON or markdown table).

- **Local PC shard:**
  ```bash
  agent-deck launch . -c claude --account work --auto-mode --trust-folder \
    -t "fleet-<task>-local" \
    -m "<shard scope, exact commit SHA, commands to run, and structured result format>"
  ```
- **Remote PC shard(s) via the hub** (use `-c antigravity`, `-c claude`, or `-c codex` as appropriate):
  ```bash
  ssh "$HUB_SSH" "~/.local/bin/agent-deck remote <pc> launch <remote-repo-path> \
    -c claude --account work --auto-mode --trust-folder \
    -t 'fleet-<task>-<pc>' \
    -m '<fetch/checkout exact SHA, shard scope, commands to run, and structured result format>'"
  ```

## 5. Monitor, Handle Drops, & Collect Results

Poll status across local and remote shards until none remain `"running"`:

```bash
# Local shard
agent-deck session show "fleet-<task>-local" --json | jq -r '.status'

# Remote shard via hub
ssh "$HUB_SSH" '~/.local/bin/agent-deck remote <pc> show "fleet-<task>-<pc>" --json' | jq -r '.status'
```

- If a remote PC goes offline mid-run (SSH/poll error), do not hang indefinitely: note the dropped shard and either re-assign it to an online PC or report it to the user.
- Once finished, fetch each shard's output:
  ```bash
  agent-deck session output "fleet-<task>-local" --json
  ssh "$HUB_SSH" '~/.local/bin/agent-deck remote <pc> output "fleet-<task>-<pc>" --json'
  ```

## 6. Aggregate & Clean Up

1. Combine all shard outputs into **one unified report** (overall pass/fail table, per-PC timings, failures/anomalies, and any branches/artifacts pushed by remote shards).
2. Stop temporary shard sessions when finished (`agent-deck session stop ...` / `remote <pc> session stop ...`) unless the user asked to keep them open for inspection.
