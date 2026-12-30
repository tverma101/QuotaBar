# Diagnose a Problem

A coding agent such as Claude Code or Codex can find out why QuotaBar is misbehaving on your computer, and write a bug report
if one is needed.

## Start

- **macOS:** run `quotabar triage`. Install the Terminal Helper in Settings first.
- **Windows and Linux:** run `quotabar-cli triage`.
- **Windows, without a terminal:** open **Settings → Tools & Support**, select **Copy Agent Prompt**, and paste it into your agent.

The command saves a short file and shows how to start your agent with it. It does not start an agent, contact a provider, or
send anything.

## What the Agent Gets

The file lists your QuotaBar version, operating system, the folders for QuotaBar's data and logs, and which coding tools are
installed. Your home folder is written as `~`. It holds no sign-ins, account names, or usage. The Windows prompt also has the
recent log with private details removed.

The agent then follows the [triage playbook](../.github/triage/PLAYBOOK.md). It may read logs and local usage files, and
what it reads goes to the company that runs your agent. The playbook tells it to leave credentials alone, ask before it
changes anything, and show you a report before you post it.

## Without an Agent

Use the [bug report form](https://github.com/tverma101/QuotaBar/issues/new?template=bug_report.yml).
