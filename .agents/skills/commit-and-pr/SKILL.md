---
name: commit-and-pr
description: Write Flock commit messages and pull requests. Use when committing, opening or updating a PR, changing a title, or diagnosing a rejected commit or PR title.
---

# Commits and Pull Requests

Flock checks commit subjects and pull request titles with [check-commit.py](../../../scripts/check-commit.py).
The local `commit-msg` hook checks each commit.
[CI](../../../.github/workflows/ci.yml) checks the PR title and the subjects of all non-merge commits on the branch.

## Subject

```text
<type>[(<scope>)][!]: <subject>
```

- Use `build`, `chore`, `ci`, `docs`, `feat`, `fix`, `init`, `perf`, `refactor`, `revert`, `style`, or `test`.
- Use `feat` for user-visible features and `fix` for bug fixes. Release Please uses commit types to determine version bumps and changelog entries.
- Choose a lowercase kebab-case scope for the affected component, such as `fix(codex): preserve queued prompts`. Check recent subjects with `git log --format=%s -30`. Use `repo` for repository tooling and `deps` for dependency updates. Omit the scope for changes across components.
- Confirm breaking changes before adding `!` immediately before the colon. Use one space after the colon.
- Start the subject with an imperative verb. Aim for three to seven words. Use lowercase except for proper names and identifiers. Use the names people see in the app.
- Summarize related changes in one phrase. Omit version numbers and lists of implementation steps.

## Body

Omit the body when the subject suffices.
Explain constraints and trade-offs that a future maintainer cannot infer from the diff.
Keep each paragraph or bullet on one line.
Omit branch history, temporary commit IDs, and agent attribution from commits and PR descriptions.

## Committing

1. Run `prek install` once per clone. Review `git status` and `git diff` and stage related paths or hunks together.
2. Check `git diff --cached` before committing. Split unrelated changes into separate commits.
3. Run `git commit`. If a hook rejects a commit, fix the cause and retry without bypassing the hook.

To check a message before committing, save the message to a file and run `python3 scripts/check-commit.py <file>`.

## Pull Requests

- Use the commit subject format for the title. The reviewed title becomes the squash commit subject on `main`.
- Read the [PR template](../../../.github/pull_request_template.md) before writing or editing a description, including when passing a body to the GitHub CLI. Replace every placeholder, remove unused sections, and check the rendered description.
- Link a GitHub issue on the first line when applicable. Write `Closes #123` to close the issue on merge or `Part of #123` for a partial change. Omit the line when no issue applies.
- Push with `git push -u origin <branch>`. Open a draft with `gh pr create --draft --base main --title "<title>" --body-file <file>` when requested or directed by the repository or workspace instructions.
- Update the description with `gh pr edit <number> --body-file <file>`. Retitle with `gh pr edit <number> --title "<title>"`.
- Resolve review findings while the PR is a draft. CI skips drafts, and GitHub counts a skipped check as passed.
- Wait for maintainer sign-off before marking the draft ready or merging. Run `gh pr ready <number>` to start CI, fix any failures, and wait for every required check to run and pass on the current head. A maintainer may need to approve workflow runs from external forks.
- Squash with the reviewed title and description. Use `gh pr merge <number> --squash --subject "<title> (#<number>)" --body-file <file>`.

## PR Descriptions

Write for the reviewer and the future maintainer reading the squash commit.
Make the description understandable without the issue or diff.
Keep each paragraph or bullet on one line and large features within 450 words excluding links.
A short description can be one unheaded sentence.
Use level-two headings for longer descriptions and include only sections that add information.

- **Summary**. State the change and its effect in one or two present-tense sentences. Always include a summary.
- **Context**. Explain the problem with the current behavior when the motivation needs explanation.
- **Solution**. Describe the design, trade-offs, and limitations that matter for assessing correctness.
- **Testing**. Give the checks, results, and significant gaps in up to five one-line conclusions. Follow [Development.md](../../../Development.md) for visual and performance evidence. Redact private paths, credentials, and session content. Omit routine CI status and raw logs.
- **Rollout**. Include required actions, migration steps, or deployment order only when the change requires them.

### Short Example

Documents how to reopen an archived session from the keyboard.

### Longer Example

This fictional example illustrates a change with no migration steps.

```markdown
## Summary

Flock restores unsent drafts after an app restart.

## Context

Closing a window currently discards prompts that the user has started writing.

## Solution

The app saves drafts by session ID. Reopening a session restores the draft in the composer without sending a prompt to the agent.

## Testing

Verified that drafts survive a restart and stay separate across sessions. Recovery after a write failure remains untested.
```
