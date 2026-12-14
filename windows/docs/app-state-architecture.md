# App State Architecture

## Source of truth stores
- `app-ui-store`: UI view state (`activeView`, `showAbout`)
- `app-plugin-store`: plugin metadata + persisted plugin settings
- `app-preferences-store`: persisted user preferences (display/theme/tray/system)

## Derived values
- `displayPlugins` + `navPlugins` are computed by `useAppPluginViews`.
- `settingsPlugins` is computed by `useSettingsPluginList`.
- `autoUpdateNextAt` is runtime scheduling state from `useProbe`.
- `selectedPlugin` is computed by `useAppPluginViews`.

Automatic probes check both the existing quota interval and local midnight. A midnight probe does not move the quota deadline. On Windows power resume, focus, or visibility changes, an overdue schedule runs at most one pass rather than replaying missed intervals. Windows sends the wake signal through a native broadcast; it is not polled. Disabled providers and providers already in flight are skipped.

The app runs at most four probes concurrently, even when several batches overlap. Requests for the same provider instance share one queued probe that uses the newest request and completes every waiting batch. Local account store changes are serialized across processes, including migration of legacy files.

If a newer request supersedes a running probe, the older probe still completes its batch but does not publish results or write snapshots or daily usage. Plugin daily rows are held until the result is accepted. Native daily scans check again after scanning, before writing.

With usage history enabled, a shorter scan keeps the daily token totals already saved for that provider instance. A scan can add days, raise a daily total, or refresh the details for a day with the same token count. The history retention setting still controls how long those days appear in All Time.
A refresh of the same source and token count preserves saved costs and token breakdowns when those fields are temporarily unavailable.
Daily and per-model totals use 64-bit counters so busy days can retain more than 2.1 billion tokens.
History accepts valid calendar dates from provider scans. Rows with invalid dates are skipped and logged.

The rolling usage comparisons read the full current and prior date windows across all accounts.
Clearing or pruning usage history updates the quota snapshots and daily token totals in one transaction.
Claude and Codex reuse their own pi daily totals while the local inputs and pricing remain unchanged.
If a pi receipt's token breakdown disagrees with its reported total, History keeps the reported total and uses a cost only when the receipt supplies one.

## Main data flow
1. `App.tsx` composes hooks and owns cross-domain orchestration.
2. Source stores are updated from bootstrap/settings/probe actions.
3. Derived hooks recompute view models from source state.
4. `App.tsx` passes derived values directly to `AppShell` and `AppContent`.
5. `AppShell` and `AppContent` render from those direct props and source stores.

## Guardrails
- Keep source-of-truth state in dedicated stores (`app-ui-store`, `app-plugin-store`, `app-preferences-store`).
- Keep derived values computed in domain hooks and passed directly to composition components.
- Avoid effect-based mirroring of derived values into a separate store.
- Keep derivations pure and colocated with domain hooks.
