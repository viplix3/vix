---
name: vix-workflow
description: >-
  Orchestrate multi-agent, cross-subscription, and multi-PC engineering tasks
  with strict TDD, worktree isolation, empirical proof blocks, independent
  cross-model verification (/vix-verify), and Strike-2 deterministic checks.
  Use automatically on non-trivial features, refactors, or bugfixes (per
  rules/AGENTS.md) unless you are already a dispatched worker or verifier, or
  whenever the user invokes /vix-workflow.
---

# `vix-workflow` Orchestrator

Coordinate work deterministically with `vix plan`, `vix dispatch`, `vix review`, and `vix fleet` so guardrails, parent nesting, TDD contracts, and cross-model verification are enforced in code instead of prose.

## 1. Decompose & Track Progress (`vix plan`)

1. Define acceptance criteria and exact verification command (`vix verify` or repo test suite) up front.
2. Initialize a live workflow board (shared across worktrees and visible in status bars / `vix plan watch`):
   ```bash
   vix plan init "<goal>"
   vix plan add "<step 1>" --brief "<what this slice owns>"
   vix plan add "<step 2>" --brief "<what follows next>"
   vix plan show
   ```
3. Choose execution shape:
   - Small/coupled change -> 1 agent directly in the feature branch.
   - 2+ independent slices -> parallel worktree workers via `vix dispatch` with **disjoint file ownership**.
   - Heavy tests/simulations/builds -> shard across online Tailscale PCs via `vix fleet run`.

## 2. Dispatch Nested Worktree Workers (`vix dispatch`)

`vix dispatch` deterministically enforces:
- `$VIX_AUTO_PROFILE_DIR` routing (refuses `-p personal` inside work repos for all tools; defaults `claude` to `$VIX_AUTO_PROFILE`, auto-routes `codex` when `agent-deck accounts` lists `[profiles.<name>.codex]`, and fails closed otherwise (always for `agy`, even with `-p`, since it ignores profile slots) unless `--allow-default` / `VIX_ALLOW_DEFAULT_TOOLS`).
- Automatic parent linking (`AGENTDECK_INSTANCE_ID` -> `--parent`, nesting workers under this session in `agent-deck`).
- Anti-recursion worker contract header (TDD Red -> Green -> Refactor + mandatory Empirical Proof Block).
- Optional live plan tracking (`--step <id>`) and fail-closed waiting (`--wait`).

```bash
vix dispatch claude -w "feat/<slice>" -t "vix-<slice>" \
  --step 1 --brief "<short summary>" \
  -m "<task, owned files, and exact verification command>" \
  --wait
```

Use `agy` or `codex` in place of `claude`, or `--message-file <path>` for long prompts.

## 3. Independent Cross-Model Verification (`vix review`)

Before merging or claiming completion:
1. Run `vix verify` (or the repo's full test + lint suite).
2. Run deterministic cross-model `/vix-verify` (auto-picks opposite CLI, forces read-only plan mode, enforces `$VIX_AUTO_PROFILE_DIR` routing, writes `.git/vix-reviewed-sha` on `PASS`):
   ```bash
   vix review --step <id> --note "<empirical proof summary>"
   ```
3. If `vix review` exits non-zero (`CHANGES_REQUIRED`): fix every `BLOCKER` and valid `MAJOR` finding (regression tests first), re-run `vix verify`, and re-run `vix review` until `PASS`.

## 4. Strike-2 Escalation

Before closing the task, check `checks/repeat-mistakes.md` (if present):
- **Strike 1:** Record the mistake class in the Strike-1 Watchlist.
- **Strike 2:** Add an executable deterministic check plus positive & negative TDD tests: repo-specific mistakes go into that code repo's own checks/CI/tests; universal cross-repo workflow or hygiene mistakes go into `vix` (`checks/rules/NN-<slug>.sh`).

## 5. Integrate & Clean Up

1. Integrate worker branches in clean, logical commits (follow the repo's `Co-Authored-By` policy; never push directly to `main`).
2. Remove temporary worktrees and stop finished temporary worker sessions (`agent-deck session stop ...`).
3. Present the unified Empirical Proof Block and `vix review` verdict to the user.
