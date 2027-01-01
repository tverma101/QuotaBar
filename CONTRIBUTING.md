# Contributing to QuotaBar

> **Fork note:** this is QuotaBar, a fork of [OpenUsage](https://github.com/robinebers/openusage).
> The workflow below is upstream's, and it applies here too. Maintainers enforce it by hand. Open an issue here first; if the bug or feature belongs to upstream
> rather than to this fork, take it to [robinebers/openusage](https://github.com/robinebers/openusage/issues).

QuotaBar accepts contributions through a strict, issue-first workflow, and the quality bar is deliberately high. **By design, most external pull requests are closed** — maintainers close any that don't follow the rules below. Read this entire document before opening a PR.

## Philosophy

QuotaBar focuses on clean design, fast performance, and tracking AI coding subscription usage. Contributions that try to expand that scope, add unnecessary complexity, or compromise the UX will be closed.

If you're unsure whether your idea fits, open an issue first. External pull requests without a linked, maintainer-approved issue assigned to their author are closed without review.

## Ground Rules

- **Get an issue approved and assigned first.** External PRs must link an open issue a maintainer has approved with the `approved` label and assigned to the PR author. No approved assignment, no review.
- **Most external PRs get closed, by design.** It's not personal — it keeps a small, focused project sane. See the Pull Request Policy below.
- No feature creep. If it's not about usage tracking, it doesn't belong here.
- No AI-generated commit messages. Write your own.
- Test your changes. If it touches UI, include before/after screenshots.
- Keep it simple. Don't over-engineer.
- One PR per concern. Don't bundle unrelated changes.
- Match the existing design language inherited from OpenUsage. [AGENTS.md](AGENTS.md) documents QuotaBar's display conventions.

## Pull Request Policy

Maintainers **close** external pull requests that:

- **Have no approved issue** — they don't link an open issue labeled `approved`.
- **Aren't assigned to the author** — the PR author isn't one of the approved issue's assignees.

Keep approved external PRs `size:L` or smaller where you can; larger ones are hard to review and are rarely merged. The `PR size` check labels each PR by changed lines outside tests: `size:XS` under 10, `size:S` under 30, `size:M` under 100, `size:L` under 500, `size:XL` under 1,000, and `size:XXL` past that. Split a `size:XXL` PR, or say in the PR why it can't be split. Deletions don't count. Visual changes still require before/after screenshots, which maintainers check during review.

Split big work into packs that each pass CI alone, branch each from main, and merge them in the order the tracker issue gives. A review fix that would push a PR past `size:L` goes in a new PR. Review is one full pass and one follow-up, then it stops.

Closures aren't personal and are reversible: get the issue approved and assigned to you, then reopen or open a focused replacement. Maintainers, collaborators, and Dependabot may open PRs directly. Maintainers can add the `keep-open` label to stop an inactive PR from being closed.

## License Agreement

By submitting a pull request, you agree that your contribution is licensed under the [MIT License](LICENSE) that covers this project.

## How to Contribute

### Fork and PR workflow

1. Open or comment on an issue describing the change, and tell maintainers you'd like to work on it
2. Wait for a maintainer to approve the issue with the `approved` label and assign it to you
3. Fork the repo
4. Create a branch (`feat/my-change`, `fix/some-bug`, etc.)
5. Make only the approved change
6. Run `bash script/test_suites.sh` for the macOS changes. For Windows changes, follow the test and build commands in [QuotaBar for Windows](windows/README.md#build-from-source). See [testing](docs/development/testing.md) for focused macOS checks and [code conventions](docs/development/code-conventions.md#verification) for the verification ladder.
7. Open a PR against `main` and link your assigned, approved issue with `Fixes #<issue>`. Write the title and first paragraph for someone who has not read the code: say what the user sees and what should happen instead, in everyday words. Leave function names, file names, and config keys out of the title and summary; put them in Validation only when they help.

### Add a provider

On macOS, each provider is a Swift module under `Sources/QuotaBar/Providers/<Name>/` that conforms to `ProviderRuntime`. An auth store reads credentials already on the user's machine, a usage client calls the provider's API, and a mapper normalizes the response into metric lines. See [Adding a Provider](docs/development/adding-a-provider.md) for the Swift walkthrough and [Windows plugin API](windows/docs/plugins/api.md) for the Tauri port.

1. Open or comment on an issue and wait for a maintainer to approve it (`approved` label) and assign it to you — include why the provider fits and how its usage data is accessible
2. Create `Sources/QuotaBar/Providers/<Name>/` and implement `ProviderRuntime` for a macOS provider
3. Register the provider in `AppContainer`
4. Add focused tests under `Tests/QuotaBarTests/`
5. Add a provider page in `docs/providers/` (metrics, credential sources, endpoints, troubleshooting)
6. Test it locally with `./script/build_and_run.sh`
7. Open a PR with screenshots showing it working

You can also [request a provider](https://github.com/tverma101/QuotaBar/issues/new?template=new_provider.md).

### Fix a bug

1. Reference the approved issue assigned to you in your PR
2. Describe the root cause and fix
3. Include before/after screenshots for UI bugs
4. Add a regression test if applicable

### Request a feature

Don't open a PR for a feature without an approved issue assigned to you first. [Open an issue](https://github.com/tverma101/QuotaBar/issues/new?template=feature_request.md), describe your request, and wait for a maintainer to add the `approved` label and assign it to you.

## What Gets Accepted

- Bug fixes with clear descriptions
- New providers that follow the existing provider architecture
- Documentation improvements
- Performance improvements with benchmarks
- Accessibility improvements

## What Gets Rejected

- External PRs without an approved issue assigned to their author
- PRs that bundle unrelated changes; PRs with more than 1,000 added lines receive an automatic warning
- Features that expand the scope beyond usage tracking
- Changes that compromise speed, simplicity, or the existing UX
- PRs without testing evidence
- Code with no clear purpose or explanation
- Cosmetic-only changes without prior discussion

## Code Standards

- Swift 6 with strict concurrency and SwiftPM on macOS. Tauri, Rust, and React on Windows.
- Follow existing patterns in the codebase — [AGENTS.md](AGENTS.md) is the engineering contract and [code conventions](docs/development/code-conventions.md) holds the house style
- Run `bash script/test_suites.sh --scripts`, the matching lint (`bash script/lint_swift.sh`, `bash script/lint_rust.sh`, `(cd windows && bun run lint)`) and the focused tests for your change
- User-visible behavior changes must update the matching `docs/` page(s) in the same PR
- Use plain language and title case for UI titles
- No new dependencies without justification

## Maintainers

QuotaBar is maintained in this fork by [@tverma101](https://github.com/tverma101). QuotaBar release versions and tags require the fork owner's approval. See [upstream provenance](UPSTREAM.md) for OpenUsage attribution.

## Questions?

Open a [bug report](https://github.com/tverma101/QuotaBar/issues/new?template=bug_report.yml) or [feature request](https://github.com/tverma101/QuotaBar/issues/new?template=feature_request.md) using the issue templates.
