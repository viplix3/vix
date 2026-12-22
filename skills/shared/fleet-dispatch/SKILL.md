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

Coordinate parallel runs across online PCs registered on your `agent-deck` hub over Tailscale using the deterministic `vix fleet` CLI.

## 1. Check Online PCs (`vix fleet status`)

```bash
vix fleet status          # reads ~/.config/vix/hub.env or auto-discovers Tailscale hub
vix fleet status --json   # machine-readable peer table
```

## 2. Run Exact-SHA Work Across Online PCs (`vix fleet run`)

`vix fleet run` deterministically:
- Verifies `HEAD` is pushed to `origin` (unless `--allow-unpushed` is passed).
- Probes registered PCs for live SSH reachability (skipping offline PCs).
- Creates a clean temporary detached git worktree at the exact `HEAD` SHA on each target PC (never touching its active checkout) and removes it on exit.
- Runs `--cmd` across all target PCs in parallel, prints a unified pass/fail summary table, and exits non-zero if any PC failed.

```bash
# Run across all reachable PCs (tracked on vix plan)
vix fleet run --cmd "./tests/run.sh" --step 2

# Target specific PCs or dry-run first
vix fleet run --pc desktop --pc laptop --cmd "pytest -q" --dry-run
```

For long-running interactive agent shards visible on the phone/web hub, launch per-PC `agent-deck` sessions via the hub with `-c claude --account <profile>` (enforcing `$VIX_AUTO_PROFILE_DIR` work-profile guardrails) and aggregate results once every shard reaches `waiting` or `idle`.
