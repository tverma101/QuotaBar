<!-- Use a concise title that names the changed behavior. Use Fixes #N only
when this PR fully resolves the issue; use Refs #N for related or partial work.
External PRs require an open issue labeled `approved` and assigned to the author.
See CONTRIBUTING.md. -->

Fixes #

## Summary

<!-- What changed, and why does it matter? Keep it to one or two plain-English sentences. -->

## Validation

<!-- List the checks actually run and what they showed. For bugs, include the
reproduction and observed result. Mark anything not run as `NOT RUN`. Link
evidence when it helps review. -->

## Assumptions and limits

<!-- Optional: behavior left unsupported, trade-offs, or risks. Delete this section if there are none. -->

## Review checklist

- [ ] The PR links any required issue and stays within one behavior.
- [ ] The checks above were actually run; unrun checks say `NOT RUN`.
- [ ] Provider, pricing, or accounting behavior changes land in the shared Rust engine first (or the PR explains the approved platform exception), with fixtures/goldens updated and shared-provider fixture checks green.
- [ ] Verification covers the changed behavior and relevant inputs; tests are proportional to the change.
- [ ] Visual changes include anonymized before/after screenshots attached directly to GitHub.
- [ ] No unrelated refactor, formatting, dependency change, private session link, credential, or personal path.

<!-- Add only when needed:
## Before merge

List concrete unmet checks, dependencies, or approvals. Keep unfinished PRs in draft.
-->
