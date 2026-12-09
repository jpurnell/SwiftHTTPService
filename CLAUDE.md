# SwiftHTTPService — Development Guidelines

This project follows the Design-First TDD workflow defined in `guidelines/`.

## Session Start

Read documents in this order for full context recovery:
1. `project/master_plan.md` (the planning companion; see below) — Vision and priorities
2. `guidelines/rules/coding_rules.md` — Forbidden patterns, safety rules
3. `guidelines/rules/test_driven_development.md` — Testing contract
4. `guidelines/rules/correct_answers.md` — What an assertion must assert
5. `project/checklists/CURRENT_*.md` — Active tasks (if any)
6. Latest file in `project/summaries/` — Where we left off (if any)

For quick recovery (same-day, simple bug fixes), read only items 5-6.

## After Cloning

`.githooks/` is tracked, but `core.hooksPath` is per-clone git config and cannot
be committed — git will not let a repository enable its own hooks. So a fresh
clone has the hook files and does not run them, until:

```bash
./scripts/bootstrap.sh
```

That sets `core.hooksPath` and checks that `swift` and `quality-gate` are
present, since the hooks need both. It is idempotent. If you would rather not
run a script, `git config core.hooksPath .githooks` is the part that matters.

## Development Workflow

```
0. DESIGN   → Propose architecture (design_proposal.md)
1. RED      → Write failing tests first
2. GREEN    → Minimum code to pass
3. REFACTOR → Clean up, keep tests green
4. DOCUMENT → DocC comments and examples
5. VERIFY   → Run quality-gate (zero warnings/errors)
```

## Key Rules

- No force unwraps (`!`), no `try!`, no force casts (`as!`)
- Guard clauses for all validation; early returns over nested ifs
- Division safety: always check for zero before dividing
- Swift 6 strict concurrency compliance
- All public APIs require DocC documentation

## Quality Gate

Run `quality-gate` before every commit. All checks must pass.

## References

- Full guidelines: `guidelines/README.md`
- Coding rules: `guidelines/rules/coding_rules.md`
- TDD contract: `guidelines/rules/test_driven_development.md`
- Session workflow: `guidelines/rules/session_workflow.md`

## Companion repository

The reasoning — master plan, proposals, checklists, summaries — lives in a separate **private**
repository, `SwiftHTTPService-project`, cloned as a sibling of this one. It is not part of this repository.
`project/` here is a symlink to it and is git-ignored, so nothing in it can be committed to this repository
by accident. See `guidelines/rules/project_companion_repo.md`.
