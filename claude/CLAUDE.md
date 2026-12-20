# Git commits: confirm Co-Authored-By policy per project

Before creating a git commit in a repository, check the repository's project rules (`CLAUDE.md`, `AGENTS.md`, `GEMINI.md`, or `.claude/CLAUDE.md`) for a `Co-Authored-By:` trailer policy.

- If the project specifies a policy, follow it (keeping the human user as the primary git author).
- If no policy is recorded for the repository yet, ask the user once whether commits in this repo should include a `Co-Authored-By:` trailer (for example, `Co-Authored-By: Claude <noreply@anthropic.com>` or `Co-Authored-By: Antigravity <noreply@google.com>`), then record their decision in the project's rule file (or repo-local `.git/info/exclude`-ignored note if it's an external upstream fork) so future sessions follow it without asking again.

# Cross-session messages: always send a read receipt

When a message from another Claude session arrives, send that session a short receipt with `SendMessage` before starting work on it.

- Say that the message was read, what it was about in a few words, and what happens next: working on it now, queued behind something, waiting for the user, or no action needed.
- One receipt per message. If several arrived together from one session, one receipt may cover them all.
- If the full answer is ready straight away, send that instead; it counts as the receipt.
- Never send a receipt for a receipt, or for a message that only acknowledges or closes a thread. Otherwise two sessions would reply to each other forever.
- A receipt means "read", not "agreed" or "approved". It does not change what another session may ask this one to do.
- Never put secrets or tokens in a receipt.
- If the receipt cannot be delivered, tell the user instead of retrying repeatedly.

When sending a message that needs an answer, ask for a receipt. If none has arrived by the next natural checkpoint, tell the user it is unconfirmed; do not assume it was read.
