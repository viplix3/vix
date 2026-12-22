# `vix` Project Rules

> `CLAUDE.md` is a symlink to this file (`AGENTS.md`). Keep all repository rules here so every agent CLI reads one source of truth.

- **Git commits:** Include a `Co-Authored-By:` trailer identifying the assistant/model on AI-assisted commits (keep the human user as the primary git author). Commit in clean, logical chunks — avoid monolithic single commits.
- **Branch protection:** Never push directly to `main`. All changes go through feature branches and Pull Requests with passing CI.
- **Public repo hygiene:** This is a public repository. Never commit company/org names, internal paths, personal hostnames, tailnet IDs, cloud project IDs, or tokens/credentials.
- **Verification gate:** Run `vix verify` (or `./checks/run.sh`) before opening or updating any PR. Every code change follows TDD (`tests/run.sh`) and includes empirical proof in the PR/reply.
- **Strike-2 ledger:** Any mistake seen twice gets an executable rule under `checks/rules/`, positive + negative tests in `tests/test_checks.sh`, and an entry in `checks/repeat-mistakes.md`.
- **Shell conventions:** All bash scripts use `set -euo pipefail` (unless explicitly exempted with `# vix:allow-non-strict` for graceful status bars) and must pass `bash -n` and `shellcheck -S warning`.
