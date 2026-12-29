# App State Architecture

## Source of truth stores
- `app-ui-store`: UI view state (`activeView`, `showAbout`)
- `app-plugin-store`: plugin metadata + persisted plugin settings
- `app-preferences-store`: persisted user preferences (display/theme/tray/system)

Modern dashboard metric selection comes from shared plugin settings (`trayLines`). A new layout does not populate the legacy placed-metric migration field from the metrics available at its first probe; new metrics remain visible according to the shared defaults, rather than being excluded by a previously seeded selection.

## Derived values
- `displayPlugins` + `navPlugins` are computed by `useAppPluginViews`.
- `settingsPlugins` is computed by `useSettingsPluginList`.
- `autoUpdateNextAt` is runtime scheduling state from `useProbe`.
- `selectedPlugin` is computed by `useAppPluginViews`.

Automatic probes check both the existing quota interval and local midnight. A midnight probe does not move the quota deadline. Settings edits that keep the same enabled providers and interval (for example tray-line changes) also do not move the quota deadline; changing the interval, the enabled set, or a manual refresh re-bases it. On Windows power resume, focus, or visibility changes, an overdue schedule runs at most one pass rather than replaying missed intervals. Windows sends the wake signal through a native broadcast; it is not polled. Disabled providers and providers already in flight are skipped.

Automatic probe dispatch (startup, timer, or enabling providers) rechecks the latest enabled set after the event listeners are ready. A provider turned off while a batch waits is skipped without changing its saved usage. Each loading request has a local ownership revision; automatic dispatch, skip cleanup and rejection only affect providers still owned by that request. Newer explicit or automatic requests keep their loading state, and a missed native completion cannot leave a stale explicit ownership flag suppressing future automatic failures. Explicit single-account actions and the existing manual Refresh All path remain available. Refresh All still captures its enabled selection at click time and is not covered by this automatic-only dispatch check. Once a batch has been accepted by the native probe coordinator, its queued work can still begin after disablement and an already-running probe is not cancelled.

The app runs at most four probes concurrently, even when several batches overlap. Requests for the same provider instance share one queued probe that uses the newest request and completes every waiting batch. Local account store changes are serialized across processes, including migration of legacy files.

If a newer request supersedes a running probe, the older probe still completes its batch but does not publish results or write snapshots or daily usage. Plugin daily rows are held until the result is accepted. Native daily scans check again after scanning, before writing.

The frontend registers its probe listeners once and routes events to the latest callbacks, so a settings edit mid-refresh cannot drop results while listeners re-register. A batch's requested providers are recorded before the batch starts, so a batch that finishes (or has every provider filtered out) before the start call returns still clears loading for those providers.

Provider card manual refresh cooldowns expire at the displayed deadline, including when it falls between clock ticks. A new refresh starts its own cooldown.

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
