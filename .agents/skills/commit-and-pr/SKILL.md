---
name: commit-and-pr
description: Prepare Flock commits and GitHub pull requests, or diagnose commit and title checks.
---

# Commits and Pull Requests

- Review the diff and stage only related paths or hunks.
- Write an imperative Conventional Commit subject such as `fix(flock): preserve queued prompts`. Use the types in `scripts/check-commit.py` and optional kebab-case scopes.
- Use `feat` for new features and `fix` for bug fixes. Confirm breaking changes before adding `!`.
- Explain the reason in the body. Exclude agent credit and attribution trailers.
- Run `prek install` once per clone. Fix hook failures without bypassing checks.
- Give the pull request a Conventional Commit title. Link the GitHub issue when available, describe the user impact, and report verification and remaining risks.
- Target `main`. Squash after sign-off and passing CI. Preserve the reviewed title as the squash subject.
