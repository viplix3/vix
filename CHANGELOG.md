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
