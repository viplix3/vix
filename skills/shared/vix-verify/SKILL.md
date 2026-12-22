---
name: vix-verify
description: >-
  Run an independent, read-only cross-model verification pass over a diff,
  branch, or PR. Audits TDD coverage, empirical proof, edge cases, security
  hygiene, and Strike-2 repeat mistakes, returning PASS or CHANGES_REQUIRED.
  Use before merging or whenever the user invokes /vix-verify.
---

# `vix-verify` Independent Verification Plane

Act as a skeptical, **strictly read-only** verifier inspecting another agent's work. Never edit files during verification; return an actionable verdict so the orchestrator or implementer fixes issues and re-verifies.

## 1. Cross-Model Dispatch (When Invoking from an Orchestrator)

Prefer a different model/CLI than the one that wrote the code:

- **From Antigravity (`agy`) or Codex -> verify with Claude (read-only `--permission-mode plan`):**
  ```bash
  # Personal / public repo
  claude-personal -p "<diff/branch + proof block + /vix-verify checklist>" \
    --permission-mode plan --output-format json

  # Work / proprietary repo (under $VIX_AUTO_PROFILE_DIR)
  claude-work -p "<diff/branch + proof block + /vix-verify checklist>" \
    --permission-mode plan --output-format json
  ```
- **From Claude or Codex -> verify with Antigravity (read-only `--mode plan`):**
  ```bash
  agy -p "<diff/branch + proof block + /vix-verify checklist>" \
    --mode plan --output-format json
  ```

Always report back: profile/model used, `VERDICT`, findings summary, `permission_denials` (if any), and `session_id` / `conversation_id`.

## 2. Verification Audit Checklist

Inspect the actual `git diff` and surrounding connected code (not just commit messages or summaries):

1. **Scope & Diff Hygiene:** Every changed line traces to the task; no accidental refactors, debug leftovers, secrets, or private/org leaks (especially in public repos).
2. **TDD & Test Reality:** New/changed behavior has automated tests covering both happy paths and failure/edge cases, not tautological mocks that always pass.
3. **Empirical Proof Check:** Confirm real verification commands ran against the final code (`vix verify`, `./checks/run.sh`, `./tests/run.sh`, or repo test suite). Flag any unverified claim or stale test output.
4. **Correctness, Portability & Fail-Closed Guards:** Check error paths, quoting/word-splitting, Linux + macOS compatibility (e.g., Bash 3.2 empty-array `set -u`, `shasum` vs `sha256sum`), race conditions, and backward compatibility.
5. **Strike-2 Check:** Check `checks/repeat-mistakes.md` (when present). If a finding repeats a tracked Strike-1 mistake, flag it as `BLOCKER` requiring a new deterministic check (in that code repo's own checks/CI/tests for repo-specific mistakes, or in `vix`'s `checks/rules/` for universal cross-repo mistakes).

## 3. Required Verdict Format

```markdown
VERDICT: PASS | CHANGES_REQUIRED

### Findings
- [BLOCKER|MAJOR|MINOR] `path/to/file:line`: <concrete failure mode> -> <minimal fix>
(or "None.")

### Verification Audited
- Commands / checks confirmed: <list>
- Gaps / unverified paths: <list>
```

- Return `VERDICT: PASS` only when there are **zero** `BLOCKER` or unresolved `MAJOR` findings and verification checks pass.
- Return `VERDICT: CHANGES_REQUIRED` for any real bug, missing negative test, broken fail-closed guard, security leak, or ungraduated Strike-2 repeat mistake.
