# Repeat Mistakes Ledger (Strike-2 Rule)

> **Policy:** The first time an agent makes a mistake, fix it and log Strike 1 here.
> The **second** time the same class of mistake occurs, graduate it immediately into an
> executable check under `checks/rules/NN-<slug>.sh` with positive & negative TDD tests in
> `tests/test_checks.sh`. Prose alone does not prevent regressions; deterministic checks do.

## Graduated Deterministic Checks

| Rule | Failure Class | Guarded By |
| --- | --- | --- |
| `01-strict-bash.sh` | Shell scripts silently continuing on errors or unset vars | `checks/rules/01-strict-bash.sh` |
| `02-no-secrets.sh` | Accidental tokens/private keys committed or echoed into logs | `checks/rules/02-no-secrets.sh` |
| `03-repo-hygiene.sh` | Diverging `CLAUDE.md`/`AGENTS.md`, malformed `SKILL.md` frontmatter, or non-executable rules | `checks/rules/03-repo-hygiene.sh` |
| `04-no-em-dash.sh` | Unicode em-dashes (U+2014) in repo docs, comments, or code | `checks/rules/04-no-em-dash.sh` |
| `05-single-secret-pattern.sh` | Copy-pasted secret regexes drifting across hooks, checks, CI, and scripts | `checks/rules/05-single-secret-pattern.sh` |
| `06-flock-via-vix-with-lock.sh` | Hand-rolled `flock` locking without a working no-flock fallback: racy `mkdir`/ABA reclaim (PR #14), then `vix account add` running unlocked without flock (stock macOS), losing concurrent updates | `checks/rules/06-flock-via-vix-with-lock.sh` (bare `flock` outside `vix_with_lock` fails unless marked `# vix:allow-flock (<reason>)`); `tests/test_checks.sh` section 8; no-flock concurrency test in `tests/test_vix_cli.sh`; on Bash 3.2 (no `BASHPID`) the lock names the live subshell, not its parent (`tests/test_common.sh`) |
| (removed at root for routing) | Local awk/`tomllib` re-implementation of agent-deck's `config.toml` slot parsing drifting from agent-deck (4 review rounds in PR #21/#22). Closed in PR #28: `vix account add|ls` also read slots via `agent-deck accounts`; `add` keeps only a strict-syntax check (`tomllib`, else an awk guard for inline tables) | Routing parser deleted: slot lookup goes through `vix_has_account_slot` (`agent-deck accounts --json`); `tests/test_common.sh` fails if `vix_profile_slot_dir` returns and proves a `config.toml` slot agent-deck does not list is ignored; `tests/test_vix_cli.sh` section 13 emulates `agent-deck accounts` (strict and lenient) and proves `add` refuses what strict TOML rejects |

## Strike-1 Watchlist

| Incident | Failure Class | Guard / Mitigation |
| --- | --- | --- |
| `tool-guard.sh` exited on `VIX_SKIP_HOOKS=1` before reading stdin (CI flake on main after PR #22) | Stdin-fed hooks exiting early make the writer hit EPIPE / SIGPIPE, which fails pipelines under `pipefail` intermittently | Drain stdin first; deterministic slow-writer test in `tests/test_hooks.sh` (promote to `checks/rules/` if seen again) |
| Paused another session's SIL containers with `docker pause` while pausing my own tests (2026-12-26, about 15 s, then unpaused) | Acting on shared-machine processes or containers without proving they are mine (several agent sessions share one Docker daemon) | Check `docker inspect` mounts and names, or `ps --forest` parents, before pausing or stopping; pause own work by holding the shared heavy lock and SIGSTOP on own process groups (promote to a vix helper that only touches tagged own containers if seen again) |
