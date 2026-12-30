# Capture Logs for a Bug Report

Use this when QuotaBar is not working and you need to share diagnostic information. If you use a coding agent, it can do this for you: see [Diagnose a Problem](../../docs/triage.md).

- Audience: non-technical users
- Time: about two minutes
- Platform: Windows (also applies to the Tauri Linux desktop app)

## 1. Set the log level to Debug

Open Settings and find the log controls in the Advanced or Tools & Support section. Set **Log Level** to **Debug**.

## 2. Reproduce the issue once

Repeat the action that fails, then return to Settings.

## 3. Copy and review the recent log

Select **Copy Recent Log** (Modern layout) or **Copy log tail** (Classic layout). This copies a short diagnostics report, not the raw log file.

The report masks common secret patterns, replaces account instance IDs with anonymous account numbers, masks common absolute filesystem paths, and omits the absolute log file path. Redaction is best-effort: paste into a local text editor first and remove any remaining personal information or credentials.

Do not attach raw log files or your local log path to a public issue.

## 4. Report the issue

After reviewing the report, open a [QuotaBar GitHub issue](https://github.com/tverma101/QuotaBar/issues/new/choose), paste the report, and include:

- What you expected and what happened instead
- When it happened (local time and timezone)
- Which provider was affected

If the app cannot start, describe the problem without logs; the maintainer may request additional information privately. Report vulnerabilities through the [security policy](../../SECURITY.md), not public issues.

## 5. Restore the log level

Set the log level back to your previous value after reproducing the issue.
