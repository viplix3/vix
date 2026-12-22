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

## Strike-1 Watchlist

*(Empty: add new Strike-1 incidents here; promote to `checks/rules/` on Strike 2.)*
