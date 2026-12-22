---
name: vix
description: >-
  Orchestrate multi-agent, cross-subscription, and multi-PC engineering tasks
  with strict TDD, worktree isolation, empirical proof blocks, independent
  cross-model verification (/vix-verify), and Strike-2 deterministic checks.
  Use automatically on non-trivial features, refactors, or bugfixes (per
  rules/AGENTS.md), or whenever the user invokes /vix.
---

# `vix` Orchestrator

Coordinate implementation across subscriptions (`agy`, `claude-personal`, `claude-work`, `codex`) and remote PCs (`fleet-dispatch`) so nothing ships without TDD, empirical proof, and an independent verifier pass.

## 1. Decompose & Route

1. **Define done up front:** State acceptance criteria and the exact verification command (`vix verify` or repo test suite) before touching code.
2. **Choose execution shape:**
   - Small/coupled change -> 1 worker directly in the feature branch.
   - 2+ independent modules/files -> parallel workers in isolated git worktrees (`agent-deck launch . -w <branch> -b ...`) with **disjoint file ownership**.
   - Heavy tests/simulations/builds -> shard across online PCs via `fleet-dispatch`.
3. **Subscription routing guardrail:**
   - Inside `$VIX_WORK_DIR` (or `$AGENT_CTL_WORK_DIR`, default `~/dev/work`) or any proprietary repo -> **only `claude-work` (`--account work`), `agy`, or `codex`**. Never send proprietary code to `claude-personal`.
   - Personal / public repos -> `agy`, `claude-personal`, or `codex`.

## 2. Worker Contract (Include in Every Worker Prompt)

Every worker launched via `agent-deck launch` or subagent MUST follow:

1. **Strict TDD (Red -> Green -> Refactor):**
   - Write or update failing test(s) first and run them to confirm **Red**.
   - Write the minimum implementation to pass (**Green**).
   - Refactor only while green; do not touch unrelated code.
2. **Deterministic verification:** Run `vix verify` (or the repo's test + lint suite) before handing back.
3. **Mandatory Empirical Proof Block** in the handback:
   ```markdown
   ### Empirical Proof
   - **Red:** `<exact test command>` -> `<observed failure summary>`
   - **Green:** `<exact test / verify command>` -> `<observed pass output + counts>`
   - **Behavioral check:** `<real CLI/runtime command>` -> `<observed output>`
   - **Files changed:** `<git diff --stat>`
   - **Not verified / risks:** `<explicit gaps>`
   ```
   Reject any worker handback that lacks real command output or relies solely on mocks/typechecks.

## 3. Dispatching Workers via `agent-deck`

```bash
# Example: launch a worktree-isolated Claude worker visible on the phone/web hub
agent-deck launch . -c claude --account personal --auto-mode --trust-folder \
  -w "feat/<slice>" -b \
  -t "vix-<slice>" \
  -m "<task, owned files, TDD requirement, and required Empirical Proof Block>"

# Wait until worker returns to idle ("waiting"); fail closed on errors or unexpected states
while true; do
  status="$(agent-deck session show "vix-<slice>" --json | jq -er '.status')" || exit 1
  case "$status" in
    running|starting) sleep 2 ;;
    waiting) break ;;
    *) echo "Unexpected worker status: $status" >&2; exit 1 ;;
  esac
done
agent-deck session output "vix-<slice>" --json
```

Use `-c antigravity` for Antigravity workers, `-c claude --account work` for work repos, or `-c codex` for Codex.

## 4. Independent Verifier Gate (`/vix-verify`)

Before merging or declaring the task done:

1. Run `vix verify` (if the repo has `checks/run.sh`) plus any task-specific tests.
2. Invoke `/vix-verify` on a **different model/agent** than the implementer (e.g., `agy` implements -> `claude-personal`/`claude-work` verifies; Claude implements -> `agy` verifies), strictly read-only.
3. If the verifier returns `VERDICT: CHANGES_REQUIRED`:
   - Fix every `BLOCKER` and valid `MAJOR` finding (adding regression tests first).
   - Re-run `vix verify` and re-run `/vix-verify` until `VERDICT: PASS`.

## 5. Strike-2 Escalation

Before closing the task, check `checks/repeat-mistakes.md` (if present):
- **Strike 1:** Record the mistake class in the Strike-1 Watchlist.
- **Strike 2:** Add an executable check under `checks/rules/NN-<slug>.sh`, add positive + negative TDD tests proving it catches the failure, and move the entry to Graduated Deterministic Checks.

## 6. Integrate & Clean Up

1. Integrate worker branches in clean, logical commits (follow the repo's `Co-Authored-By` rule and never push directly to protected `main`).
2. Remove temporary worktrees and stop finished temporary worker sessions (`agent-deck session stop ...`).
3. Present the unified Empirical Proof Block and `/vix-verify` verdict to the user.
