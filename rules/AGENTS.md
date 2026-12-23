# Global Agent Rules (`vix`)

Shared rules linked across Claude Code (`CLAUDE.md`), Antigravity (`GEMINI.md`), and Codex (`AGENTS.md`). Keep this file concise; detailed orchestration lives in skills (`/vix-workflow`, `/vix-verify`, `/fleet-dispatch`).

## 1. Verification-First Engineering

- **Default `/vix-workflow`:** On any non-trivial feature, refactor, or bugfix, follow the `/vix-workflow` skill automatically unless you are already a dispatched worker or verifier (no need for the user to type it): stay single-agent on small/coupled edits, or dispatch worktree-isolated workers (`vix <tool> --bg --parent <id> -w <branch> -b ...`) / remote shards (`fleet-dispatch`) when work splits cleanly into independent pieces, always gated by TDD, Empirical Proof, and `/vix-verify`.
- **Strict TDD:** For any code change or bugfix, write or update a failing test first, run it to observe the failure (**Red**), write the minimum implementation to make it pass (**Green**), then refactor only while green.
- **Empirical proof required:** Never claim work is done based on compilation, mocks alone, or reading code. Include an **Empirical Proof Block** with the exact verification commands run, observed output/behavior, and anything NOT verified.
- **Independent verification (`/vix-verify`):** Non-trivial changes must be reviewed by a separate read-only agent (preferably cross-model / cross-subscription) before merging. Do not mark work complete until blockers are resolved and verification passes.
- **Strike-2 Rule:** The first time an agent makes a workflow or quality mistake, fix it and note it. The **second** time the same class of mistake occurs, add an executable deterministic check and a negative test proving it catches the failure (never rely on prose reminders alone): repo-specific mistakes go into that code repo's own checks/CI/tests; universal cross-repo workflow or hygiene mistakes go into `vix` (`checks/rules/NN-<slug>.sh`).
- **Worktree isolation:** Parallel workers editing the same repository must run in isolated git worktrees (`-w <branch> -b`) with disjoint file ownership.

## 2. Profile & Security Guardrails

- Inside `$VIX_AUTO_PROFILE_DIR` (default `~/dev/work`) or any proprietary/work repository, always route `claude` and `codex` to `$VIX_AUTO_PROFILE` (default `work`, e.g. `claude-work` or `--account work`). `agy`/`antigravity` cannot be profile-isolated (it always uses its default `~/.gemini` login, even with `-p`), so use it there only when the user has opted in via `--allow-default` / `VIX_ALLOW_DEFAULT_TOOLS=agy`. Never send proprietary code to personal accounts unless explicitly instructed.
- Never print, echo, or commit secrets, tokens, or private keys.

## 3. Git Commits: Confirm `Co-Authored-By` Policy Per Project

Before creating a git commit in a repository, check the repository's project rules (`AGENTS.md`, `CLAUDE.md`, `GEMINI.md`, or `.claude/CLAUDE.md`) for a `Co-Authored-By:` trailer policy.

- If the project specifies a policy, follow it (keeping the human user as the primary git author).
- If no policy is recorded for the repository yet, ask the user once whether commits in this repo should include a `Co-Authored-By:` trailer (for example, `Co-Authored-By: Claude <noreply@anthropic.com>` or `Co-Authored-By: Antigravity <noreply@google.com>`), then record their decision in the project's rule file (or `.git/info/exclude`-ignored note for an external upstream fork) so future sessions follow it without asking again.

## 4. Cross-Session Messages: Always Send a Read Receipt

When a message from another agent session arrives, send that session a short receipt before starting work on it:

- State that the message was read, summarize what it was about in a few words, and say what happens next (working on it now, queued, waiting on user, or no action needed).
- One receipt per message (one may cover several that arrived together). If the full answer is ready immediately, send that instead.
- Never send a receipt for a receipt or for an acknowledgement/close message (avoid infinite loops).
- Never put secrets or tokens in a receipt. If delivery fails, tell the user instead of retrying blindly.

## 5. Writing Style

- **No em-dashes:** Never use em-dashes (U+2014) anywhere in replies, commits, PRs, docs, comments, or code. Use commas, colons, parentheses, or ASCII hyphens (`-`) instead.
