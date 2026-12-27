## [0.5.3] - 2026-12-27

### Bug Fixes

- *(memory)* Announce each peer before syncing so a slow peer does not look hung ([#36](https://github.com/viplix3/vix/pull/36))
- *(common)* Expand ~ in the work folder and warn when it does not exist ([#37](https://github.com/viplix3/vix/pull/37))
## [0.5.2] - 2026-12-26

### Bug Fixes

- *(install)* Link vix rules and skills into every agent-deck Claude account ([#32](https://github.com/viplix3/vix/pull/32))
- *(fleet)* Say that status is waiting on the hub instead of sitting blank ([#33](https://github.com/viplix3/vix/pull/33))
- *(memory)* Explain SSH failures per peer, add check and status, honor ssh_config User ([#34](https://github.com/viplix3/vix/pull/34))
## [0.5.1] - 2026-12-25

### Bug Fixes

- *(account)* Serialize vix account add without flock; rule 06 for bare flock ([#29](https://github.com/viplix3/vix/pull/29))
- *(lock)* Name the live lock subshell as owner on Bash 3.2 ([#30](https://github.com/viplix3/vix/pull/30))

### Refactoring

- *(account)* Read slots via agent-deck instead of local TOML parsers ([#28](https://github.com/viplix3/vix/pull/28))
## [0.5.0] - 2026-12-23

### Features

- *(vixify)* /vixify prompt improver; rename vix skill to vix-workflow ([#25](https://github.com/viplix3/vix/pull/25))
## [0.4.0] - 2026-12-23

### Bug Fixes

- *(hooks)* Drain stdin before tool-guard's VIX_SKIP_HOOKS exit ([#23](https://github.com/viplix3/vix/pull/23))

### Chores

- *(guardrails)* Enable multi-TUI default, guard tmux kill-server, and fix SC2337 ([#20](https://github.com/viplix3/vix/pull/20))

### Features

- *(lib)* Add lib/vix-common.sh and unify secret scanning (P1-1) ([#21](https://github.com/viplix3/vix/pull/21))
- *(guardrails)* All-tool work-profile routing for agy and codex (P0-1) ([#22](https://github.com/viplix3/vix/pull/22))
## [0.3.0] - 2026-12-23

### Features

- *(cli)* Native remote-control bridging for agy and claude sessions ([#18](https://github.com/viplix3/vix/pull/18))
## [0.2.0] - 2026-12-23

### Bug Fixes

- *(install)* Link shared skills into ~/.agents/skills for Codex
- *(checks)* Preserve NUL filename boundaries in 04-no-em-dash.sh
- *(checks)* Detect late-NUL binary files before reporting hits
- *(cli)* Harden TOML slot detection, flock writes, and account tests
- Address all 22 Copilot review findings from PRs [#10](https://github.com/viplix3/vix/pull/10)-#13 ([#14](https://github.com/viplix3/vix/pull/14))
- *(release)* Parse Prepared-from across squash-merge paragraphs ([#16](https://github.com/viplix3/vix/pull/16))

### CI/CD

- *(release)* Require green CI on main before preparing releases

### Features

- *(rules)* Enable /vix workflow by default on non-trivial tasks
- *(vix)* Nest spawned agent-deck workers under parent session via --parent
- *(rules)* Forbid em-dashes and clarify Strike-2 repo scope
- *(checks)* Enforce no-em-dash rule with 04-no-em-dash.sh and TDD tests
- *(cli)* Add vix account add and ls to manage agent-deck profile slots
- *(cli)* Add deterministic vix plan, review, dispatch, fleet, and update commands ([#10](https://github.com/viplix3/vix/pull/10))
- *(hooks)* Add deterministic git and tool guardrail hooks with vix hooks CLI ([#11](https://github.com/viplix3/vix/pull/11))
- *(memory)* Add pure P2P cross-PC 2-tier memory store and Tailscale mesh sync ([#12](https://github.com/viplix3/vix/pull/12))
- *(hub)* Enable web remote_control and add --binary / --update-binary deploy options ([#13](https://github.com/viplix3/vix/pull/13))

### Refactoring

- *(vix)* Remove legacy VIX_WORK_DIR and VIX_WORK_ACCOUNT support
## [0.1.0] - 2026-12-22

### Bug Fixes

- *(join-hub)* Prevent inner ssh from consuming heredoc stdin
- *(install,agctl)* Keep agent-deck config.toml machine-local and improve agctl flags
- *(shell)* Resolve ShellCheck warnings across existing scripts
- *(ci)* Scan ci.yml for secrets and report filenames only
- *(release)* Install git-cliff into ~/.local/bin and queue publish runs
- *(hub,sync,skills)* Harden hub.env precedence, newline checks, sync locking, and polling
- *(checks,sync,docs)* Harden rules 01/03, fail closed on missing tests, and serialize lock recovery
- *(checks)* Use case pattern in 03-repo-hygiene.sh for ShellCheck
- *(sync)* Use crash-released python3 fcntl.flock fallback instead of lockdirs

### CI/CD

- Add v1 GitHub Actions workflow
- Add CodeRabbit configuration for automated PR reviews
- *(release)* Add prepare/publish release workflows and commit/base checks

### Documentation

- Add public GitHub clone URL in README
- *(rules)* Require Co-Authored-By trailers in agent commits
- *(rules)* Confirm Co-Authored-By per project and set policy for agent-ctl
- *(readme)* Put install and 2nd-PC token onboarding first
- *(readme)* Make multi-profile usage generic and remove in-flight notes

### Features

- *(hub)* Enable Tailscale & agent-deck auto-update timers and status-poll orchestration
- Add shared fleet-dispatch multi-PC skill and default hub auto-update restart drop-in
- Configure per-PC web UI over Tailscale Serve and macOS SSH PATH
- *(config)* Enable show_only_installed_tools in agent-deck
- *(release)* Add VERSION, cliff.toml, and .release helper scripts
- *(release)* Add one-line bootstrap installer and attach release assets
- *(rules)* Generalize global rules/AGENTS.md and link CLAUDE.md
- *(checks)* Add deterministic verification harness, rules, and Strike-2 ledger
- *(skills)* Add /vix orchestrator and /vix-verify independent verifier skills
- *(cli,hub)* Rename agctl to vix, add verify/hub-token, auto-discover hub, and make sync pull-only
- *(cli)* Support generic -p profiles and tool ls/attach/rm in vix

### Miscellaneous

- Public generic agent-ctl multi-agent & GCP hub toolkit

### Tests

- *(vix)* Add zero-dependency TDD test suite for CLI, install, checks, hub, and sync
- *(vix)* Isolate caller env overrides and cover hub, newline, and sync edge cases
