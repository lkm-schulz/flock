# Contributing to Flock

- Search existing issues and pull requests before filing a bug or requesting a feature through GitHub Issues.
- Contributions via pull requests are welcome. Follow the development guidelines below.
- Review and verify every change, including AI-generated code.
- We close low-quality pull requests. Authors who repeatedly submit low-quality pull requests will be blocked.

## Engineering Principles

- Give each component a clear responsibility and a stable interface. Keep provider-specific behavior behind integration boundaries.
- Preserve drafts, message order, and session state through interruptions, reconnects, and upgrades.
- Distinguish cancellation, retries, and genuine failures. Show actionable errors.
- Preserve keyboard focus and reading position. Measure responsiveness with long conversations.
- Cover behavior and failure paths through public interfaces. Reproduce logic bugs with a failing test before fixing them.

## Commits and Pull Requests

- Use Conventional Commits for commit subjects and PR titles. Explain the reason for the change.
- Target `main` with one focused change. Follow the [pull request template](.github/pull_request_template.md), link related issues, and omit unused sections.
- Include before and after screenshots for visual changes and comparable measurements for performance claims.
- The maintainer reviews workflow changes and approves CI runs for external forks. Contributors can run the same checks locally.
- Resolve review feedback and pass CI before a maintainer squash-merges the PR.

## Writing Good Issues

- For bugs, include reproduction steps, expected and actual behavior, macOS and Flock versions, and the affected provider and version.
- For features, describe the workflow, the obstacle, and the desired outcome.
- Remove credentials, private paths, and conversation content from logs and screenshots.

## Development Environment

- Install the macOS development tools, Python 3.13, and prek. Run `prek install` in each clone.
- See [Architecture](docs/architecture.md) for session ownership and [Design Rationale](docs/design-rationale.md) for design constraints.

## Building and Testing

- Run `prek run --all-files`, `swift build --disable-keychain --disable-netrc --force-resolved-versions`, and `swift test --disable-keychain --disable-netrc --force-resolved-versions --no-parallel`.
- Follow [Testing in Isolation](docs/testing.md) before testing sessions, terminals, or agent settings.
- Check visual changes in narrow and wide windows, in light and dark mode.

## Releases

- On pushes to `main` by the repository owner, Release Please opens or updates the release PR when changes warrant a release.
- The maintainer reviews the version and changelog before merging the release PR manually.
- Merging the release PR triggers a tagged build, tests, and publication of the Apple silicon DMG and SHA-256 checksum.
- The `release` environment holds the `SPARKLE_PUBLIC_KEY` variable and `SPARKLE_PRIVATE_KEY` secret for signing the update archive and feed.
- Reuse the previous signed service when backend inputs match. Test changes to the service with both idle and busy sessions in an isolated environment.
- To retry a failed draft, run the Release workflow from `main` with the tag of the draft release.
