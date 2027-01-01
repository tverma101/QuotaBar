<!-- Use a concise plain-English title that names the changed behavior — what a
user sees or can do now. Keep function names, file names, and config keys out
of the title and Summary; put them in Validation only when they help. Use
Fixes #N only when this PR fully resolves the issue; use Refs #N for related or
partial work. External PRs require an open issue labeled `approved` and
assigned to the author. See CONTRIBUTING.md. -->

Fixes #

## Summary

<!-- One or two plain-English sentences: what the user sees now and what
should happen instead. One behavior only. If the size label is size:XXL, add
one line on why it can't be split. -->

## Validation

<!-- List each command you ran and what it printed (pass, fail, or the key
line). Name the test that covers this change. End with "Not checked:" and
anything you did not run or could not check, or "none". Never claim a check
you did not run. -->

## Manual check

<!-- Write "Not needed" only if nothing visible or interactive changes on the
menu-bar panel, dashboard, settings, history, share card, or Windows tray/UI;
then label the PR no-manual-check. Otherwise label it needs-manual-check,
leave it a draft, and write numbered steps for the named platform (macOS
headless panel or Windows), each ending with what the user should see. For
macOS panel changes, include the `quotabar-cli headless-panel` steps or
anonymized before/after screenshots. Remove the label once tried and write
what was seen. -->

Not needed

## Assumptions and limits

<!-- Optional: behavior left unsupported, trade-offs, or risks. Delete this section if there are none. -->

## Review checklist

- [ ] The PR links any required issue and stays within one behavior.
- [ ] The checks above were actually run; unrun checks say `Not checked:`.
- [ ] Verification covers the changed behavior and relevant inputs; tests are proportional to the change.
- [ ] Visual changes include anonymized before/after screenshots attached directly to GitHub.
- [ ] The PR is `size:L` or smaller, or says why it can't be split, and carries `needs-manual-check` or `no-manual-check`.
- [ ] No unrelated refactor, formatting, dependency change, private session link, credential, or personal path.

<!-- Add only when needed:
## Before merge

List concrete unmet checks, dependencies, or approvals. Keep unfinished PRs in draft.
-->
