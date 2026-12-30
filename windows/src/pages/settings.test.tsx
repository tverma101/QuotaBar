import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import type { ReactNode } from "react"
import userEvent from "@testing-library/user-event"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"

const tauriMocks = vi.hoisted(() => ({
  invoke: vi.fn<(command: string, args?: unknown) => Promise<unknown>>(() => Promise.resolve()),
  isTauri: vi.fn(() => false),
}))

const settingsMocks = vi.hoisted(() => ({
  resetAllUserPreferences: vi.fn(() => Promise.resolve()),
  loadPersistUsageHistory: vi.fn(() => Promise.resolve(false)),
  loadUsageHistoryRetentionDays: vi.fn(() => Promise.resolve(90)),
}))

const notificationMocks = vi.hoisted(() => ({ sendNotificationAsync: vi.fn<() => Promise<void>>() }))

const autostartMocks = vi.hoisted(() => ({
  disable: vi.fn(() => Promise.resolve()),
}))

let latestOnDragEnd: ((event: any) => void) | undefined

vi.mock("@dnd-kit/core", () => ({
  DndContext: ({ children, onDragEnd }: { children: ReactNode; onDragEnd?: (event: any) => void }) => {
    latestOnDragEnd = onDragEnd
    return <div data-testid="dnd-context">{children}</div>
  },
  closestCenter: vi.fn(),
  PointerSensor: class { },
  KeyboardSensor: class { },
  useSensor: vi.fn((_sensor: any, options?: any) => ({ sensor: _sensor, options })),
  useSensors: vi.fn((...sensors: any[]) => sensors),
}))

vi.mock("@dnd-kit/sortable", () => ({
  arrayMove: (items: any[], from: number, to: number) => {
    const next = [...items]
    const [moved] = next.splice(from, 1)
    next.splice(to, 0, moved)
    return next
  },
  SortableContext: ({ children }: { children: ReactNode }) => <div>{children}</div>,
  sortableKeyboardCoordinates: vi.fn(),
  useSortable: () => ({
    attributes: {},
    listeners: {},
    setNodeRef: vi.fn(),
    transform: null,
    transition: undefined,
    isDragging: false,
  }),
  verticalListSortingStrategy: vi.fn(),
}))

vi.mock("@dnd-kit/utilities", () => ({
  CSS: { Transform: { toString: () => "" } },
}))

vi.mock("@/lib/notification", () => notificationMocks)

vi.mock("@tauri-apps/plugin-opener", () => ({
  openUrl: vi.fn(() => Promise.resolve()),
}))

vi.mock("@tauri-apps/api/core", () => ({
  invoke: tauriMocks.invoke,
  isTauri: tauriMocks.isTauri,
}))

vi.mock("@tauri-apps/plugin-autostart", () => ({
  disable: autostartMocks.disable,
}))

vi.mock("@tauri-apps/plugin-dialog", () => ({
  confirm: vi.fn(() => Promise.resolve(true)),
}))

vi.mock("@/lib/settings", async (importOriginal) => {
  const actual = await importOriginal<typeof import("@/lib/settings")>()
  return {
    ...actual,
    resetAllUserPreferences: settingsMocks.resetAllUserPreferences,
    loadPersistUsageHistory: settingsMocks.loadPersistUsageHistory,
    loadUsageHistoryRetentionDays: settingsMocks.loadUsageHistoryRetentionDays,
  }
})

import { openUrl } from "@tauri-apps/plugin-opener"
import { SettingsPage } from "@/pages/settings"
import { useAlwaysUpdateStore } from "@/stores/always-update-store"
import { I18nProvider } from "@/components/i18n-provider"

function renderSettings(props: React.ComponentProps<typeof SettingsPage>) {
  return render(
    <I18nProvider>
      <SettingsPage {...props} />
    </I18nProvider>,
  )
}

const defaultProps = {
  plugins: [{ id: "a", baseProviderId: "a", name: "Alpha", enabled: true, primaryCandidates: [], trayReadoutLabels: [], trayLines: [] }],
  onReorder: vi.fn(),
  onToggle: vi.fn(),
  onTrayLineToggle: vi.fn(),
  onAddProviderAccount: vi.fn(),
  onUpdateProviderAccountCredentials: vi.fn(),
  onRenameProviderAccount: vi.fn(),
  onRemoveProviderAccount: vi.fn(),
  autoUpdateInterval: 15 as const,
  onAutoUpdateIntervalChange: vi.fn(),
  themeMode: "system" as const,
  onThemeModeChange: vi.fn(),
  uiLayout: "classic" as const,
  onUILayoutChange: vi.fn(),
  modernDensity: "regular" as const,
  onModernDensityChange: vi.fn(),
  displayMode: "used" as const,
  onDisplayModeChange: vi.fn(),
  resetTimerDisplayMode: "relative" as const,
  onResetTimerDisplayModeChange: vi.fn(),
  timeFormatMode: "auto" as const,
  onTimeFormatModeChange: vi.fn(),
  appLocale: "auto" as const,
  onAppLocaleChange: vi.fn(),
  displayCurrency: "auto" as const,
  onDisplayCurrencyChange: vi.fn(),
  menubarIconStyle: "provider" as const,
  onMenubarIconStyleChange: vi.fn(),
  preferMenubarWeeklyLimit: false,
  onPreferMenubarWeeklyLimitChange: vi.fn(),
  traySettingsPreview: {
    bars: [{ id: "a", items: [{ label: "Primary", fraction: 0.7 }] }],
    providerBars: [{ id: "a", items: [{ label: "Primary", fraction: 0.7 }] }],
    providerIconUrl: "icon-a",
    providerIconUrls: { a: "icon-a" },
    providerPercentText: "70%",
  },
  globalShortcut: null,
  onGlobalShortcutChange: vi.fn(),
  startHidden: false,
  onStartHiddenChange: vi.fn(),
  startOnLogin: false,
  onStartOnLoginChange: vi.fn(),
  usageAlertEnabled: false,
  onUsageAlertEnabledChange: vi.fn(),
  usageAlertThreshold: 20 as const,
  onUsageAlertThresholdChange: vi.fn(),
  customUsageAlertThreshold: null,
  onUsageAlertCustomThresholdChange: vi.fn(),
  usageAlertSound: "Basso" as const,
  onUsageAlertSoundChange: vi.fn(),
  usagePaceAlertEnabled: true,
  onUsagePaceAlertEnabledChange: vi.fn(),
  usageSpikeAlertEnabled: false,
  onUsageSpikeAlertEnabledChange: vi.fn(),
  usageSpikeAlertThresholdPct: 50 as const,
  onUsageSpikeAlertThresholdPctChange: vi.fn(),
  uiScale: "normal" as const,
  onUIScaleChange: vi.fn(),
  showAccountIdentity: true,
  onShowAccountIdentityChange: vi.fn(),
  cursorRequestsLineAvailable: null,
  onSetTrayReadout: vi.fn(),
}

afterEach(() => {
  cleanup()
})

beforeEach(() => {
  tauriMocks.invoke.mockResolvedValue(undefined)
  tauriMocks.isTauri.mockReturnValue(false)
  settingsMocks.resetAllUserPreferences.mockResolvedValue(undefined)
  settingsMocks.loadPersistUsageHistory.mockResolvedValue(false)
  settingsMocks.loadUsageHistoryRetentionDays.mockResolvedValue(90)
  autostartMocks.disable.mockResolvedValue(undefined)
  notificationMocks.sendNotificationAsync.mockResolvedValue(undefined)
})

describe("SettingsPage", () => {
  it("uses a single tab stop and Arrow keys for usage display mode", async () => {
    const onDisplayModeChange = vi.fn()
    renderSettings({ ...defaultProps, onDisplayModeChange })
    const used = screen.getByRole("radio", { name: "Used" })
    const left = screen.getByRole("radio", { name: "Left" })
    expect(used).toHaveAttribute("tabindex", "0")
    expect(left).toHaveAttribute("tabindex", "-1")
    used.focus()
    await userEvent.keyboard("{ArrowRight}")
    expect(left).toHaveFocus()
    expect(onDisplayModeChange).toHaveBeenCalledExactlyOnceWith("left")
  })

  it("labels provider switches and keeps keyboard focus after checked values change", () => {
    const view = renderSettings(defaultProps)
    const alpha = screen.getByRole("checkbox", { name: "Show Alpha" })
    const startHidden = screen.getByRole("checkbox", { name: "Start hidden" })
    alpha.focus()
    view.rerender(<I18nProvider><SettingsPage {...defaultProps}
      plugins={[{ ...defaultProps.plugins[0], enabled: false }]}
    /></I18nProvider>)
    expect(alpha).toHaveFocus()
    expect(alpha).not.toBeChecked()
    startHidden.focus()
    view.rerender(<I18nProvider><SettingsPage {...defaultProps}
      plugins={[{ ...defaultProps.plugins[0], enabled: false }]}
      startHidden
    /></I18nProvider>)
    expect(startHidden).toHaveFocus()
    expect(startHidden).toBeChecked()
  })

  it("labels alert controls and announces notification outcomes", async () => {
    renderSettings({ ...defaultProps, usageAlertEnabled: true, usageAlertThreshold: "custom" })
    expect(screen.getByRole("spinbutton", { name: "Custom threshold (%)" })).toBeVisible()
    expect(screen.getByRole("combobox", { name: "Sound" })).toBeVisible()
    const send = screen.getByRole("button", { name: "Send Test Notification" })
    await userEvent.click(send)
    await waitFor(() => expect(screen.getByRole("status")).toHaveTextContent("Test sent"))
    notificationMocks.sendNotificationAsync.mockRejectedValueOnce(new Error("Notification permission denied"))
    await userEvent.click(send)
    expect(await screen.findByRole("alert")).toHaveTextContent("Notification permission denied")
  })

  it("resets panel scroll on a compact Settings tab change", () => {
    render(<div data-panel-scroll data-testid="panel-scroll"><I18nProvider>
      <SettingsPage {...defaultProps} compactSettings />
    </I18nProvider></div>)
    const scroll = screen.getByTestId("panel-scroll")
    const settingsTabs = screen.getByRole("navigation", { name: "Settings sections" })
    scroll.scrollTop = 120
    fireEvent.click(within(settingsTabs).getByRole("button", { name: "General" }))
    expect(scroll.scrollTop).toBe(120)
    fireEvent.click(within(settingsTabs).getByRole("button", { name: /tray/i }))
    expect(scroll.scrollTop).toBe(0)
  })

  it("edits the active tray readout without changing the icon style", async () => {
    const onSetTrayReadout = vi.fn()
    const onMenubarIconStyleChange = vi.fn()
    renderSettings({
      ...defaultProps,
      plugins: [{ ...defaultProps.plugins[0], trayReadoutLabels: ["Session", "Weekly"], trayLines: ["Weekly"] }],
      onSetTrayReadout,
      onMenubarIconStyleChange,
    })
    await userEvent.click(screen.getByRole("button", { name: "Configure Tray Readout" }))
    const picker = screen.getByRole("dialog", { name: "Tray readout" })
    expect(within(picker).getByRole("radio", { name: "Weekly" })).toBeChecked()
    await userEvent.click(within(picker).getByRole("radio", { name: "Session" }))
    await userEvent.click(within(picker).getByRole("button", { name: "Apply" }))
    expect(onSetTrayReadout).toHaveBeenCalledExactlyOnceWith("a", "Session")
    expect(onMenubarIconStyleChange).not.toHaveBeenCalled()
  })

  it("connects a Codex account directly from General Settings", async () => {
    tauriMocks.isTauri.mockReturnValue(true)
    tauriMocks.invoke.mockImplementation((command) => Promise.resolve(
      command === "sign_in_to_codex" ? { instanceId: "codex:registered", label: "Account" } : undefined,
    ))
    const onAddProviderAccount = vi.fn()
    renderSettings({
      ...defaultProps, onAddProviderAccount,
      plugins: [{ id: "codex", baseProviderId: "codex", name: "Codex", enabled: true, primaryCandidates: [], trayReadoutLabels: [], trayLines: [] }],
    })
    expect(screen.getByRole("heading", { name: "Codex Accounts" })).toBeInTheDocument()
    await userEvent.click(screen.getByRole("button", { name: "Sign In to Codex…" }))
    await waitFor(() => expect(onAddProviderAccount).toHaveBeenCalledWith("codex", {
      label: "Account", registeredInstanceId: "codex:registered",
      accessToken: "", refreshToken: "", sessionKey: "",
    }))
  })

  it("toggles plugins", async () => {
    const onToggle = vi.fn()
    renderSettings({
      ...defaultProps,
      plugins: [
          { id: "b", baseProviderId: "b", name: "Beta", enabled: false, primaryCandidates: [], trayReadoutLabels: [], trayLines: [] },
        ],
      onToggle,
    })
    const checkboxes = screen.getAllByRole("checkbox")
    await userEvent.click(checkboxes[checkboxes.length - 1])
    expect(onToggle).toHaveBeenCalledWith("b")
  })

  it("reorders plugins on drag end", () => {
    const onReorder = vi.fn()
    renderSettings({
      ...defaultProps,
      plugins: [
          { id: "a", baseProviderId: "a", name: "Alpha", enabled: true, primaryCandidates: [], trayReadoutLabels: [], trayLines: [] },
          { id: "b", baseProviderId: "b", name: "Beta", enabled: true, primaryCandidates: [], trayReadoutLabels: [], trayLines: [] },
        ],
      onReorder,
    })
    latestOnDragEnd?.({ active: { id: "a" }, over: { id: "b" } })
    expect(onReorder).toHaveBeenCalledWith(["b", "a"])
  })

  it("ignores invalid drag end", () => {
    const onReorder = vi.fn()
    renderSettings({
      ...defaultProps,
      onReorder,
    })
    latestOnDragEnd?.({ active: { id: "a" }, over: null })
    latestOnDragEnd?.({ active: { id: "a" }, over: { id: "a" } })
    expect(onReorder).not.toHaveBeenCalled()
  })

  it("shows account controls and submits inline account forms", async () => {
    const user = userEvent.setup()
    const onAddProviderAccount = vi.fn()
    const onUpdateProviderAccountCredentials = vi.fn()
    const onRenameProviderAccount = vi.fn()
    const onRemoveProviderAccount = vi.fn()
    renderSettings({
      ...defaultProps,
      plugins: [
          { id: "claude", baseProviderId: "claude", name: "Claude", enabled: true, primaryCandidates: [], trayReadoutLabels: [], trayLines: [] },
          {
            id: "claude:work",
            baseProviderId: "claude",
            instanceLabel: "Work",
            name: "Claude (Work)",
            enabled: true,
            primaryCandidates: [],
            trayReadoutLabels: [],
            trayLines: [],
          },
        ],
      onAddProviderAccount,
      onUpdateProviderAccountCredentials,
      onRenameProviderAccount,
      onRemoveProviderAccount,
    })

    await user.click(screen.getByRole("button", { name: "Add account" }))
    await user.type(screen.getByLabelText("Access token"), "claude-work-token")
    await user.click(screen.getByRole("button", { name: "Save" }))

    await user.click(screen.getAllByRole("button", { name: "Set credentials" })[1])
    await user.clear(screen.getByLabelText("Account label"))
    await user.type(screen.getByLabelText("Account label"), "Work")
    await user.type(screen.getByLabelText("Access token"), "updated-token")
    await user.click(screen.getByRole("button", { name: "Save" }))

    await user.click(screen.getAllByRole("button", { name: "Rename" })[1])
    await user.clear(screen.getByLabelText("Account label"))
    await user.type(screen.getByLabelText("Account label"), "Personal")
    await user.click(screen.getByRole("button", { name: "Save" }))

    await user.click(screen.getByRole("button", { name: "Remove account" }))
    const removal = screen.getByRole("alertdialog", { name: "Remove Claude (Work)?" })
    expect(onRemoveProviderAccount).not.toHaveBeenCalled()
    await user.click(within(removal).getByRole("button", { name: "Cancel" }))
    expect(onRemoveProviderAccount).not.toHaveBeenCalled()
    await user.click(screen.getByRole("button", { name: "Remove account" }))
    await user.click(within(screen.getByRole("alertdialog")).getByRole("button", { name: "Remove account" }))


    expect(onAddProviderAccount).toHaveBeenCalledWith("claude", {
      label: "Work",
      accessToken: "claude-work-token",
      refreshToken: "",
      sessionKey: "",
    })
    expect(onUpdateProviderAccountCredentials).toHaveBeenCalledWith("claude:work", {
      label: "Work",
      accessToken: "updated-token",
      refreshToken: "",
      sessionKey: "",
    })
    expect(onRenameProviderAccount).toHaveBeenCalledWith("claude:work", "Personal")
    expect(onRemoveProviderAccount).toHaveBeenCalledWith("claude:work")
    expect(screen.getAllByRole("button", { name: "Add account" })).toHaveLength(1)
    expect(screen.getAllByRole("button", { name: "Remove account" })).toHaveLength(1)
  })

  it("keeps the account and named dialog open when removing saved credentials fails", async () => {
    const user = userEvent.setup()
    const onRemoveProviderAccount = vi.fn()
      .mockRejectedValueOnce(new Error("Saved credentials could not be removed."))
      .mockResolvedValueOnce(undefined)
    renderSettings({
      ...defaultProps,
      onRemoveProviderAccount,
      plugins: [{ id: "claude:work", baseProviderId: "claude", name: "Claude (Work)", enabled: true,
        primaryCandidates: [], trayReadoutLabels: [], trayLines: [] }],
    })

    await user.click(screen.getByRole("button", { name: "Remove account" }))
    let dialog = screen.getByRole("alertdialog", { name: "Remove Claude (Work)?" })
    await user.click(within(dialog).getByRole("button", { name: "Remove account" }))
    expect(await within(dialog).findByRole("alert")).toHaveTextContent("Saved credentials could not be removed.")
    expect(onRemoveProviderAccount).toHaveBeenCalledExactlyOnceWith("claude:work")
    dialog = screen.getByRole("alertdialog", { name: "Remove Claude (Work)?" })
    await user.click(within(dialog).getByRole("button", { name: "Remove account" }))
    await waitFor(() => expect(screen.queryByRole("alertdialog")).not.toBeInTheDocument())
  })

  it("retains the add form and entered data if saving fails", async () => {
    const user = userEvent.setup()
    const onAddProviderAccount = vi.fn()
      .mockRejectedValueOnce(new Error("could not save"))
      .mockResolvedValueOnce(undefined)
    renderSettings({
      ...defaultProps,
      onAddProviderAccount,
      plugins: [{ id: "claude", baseProviderId: "claude", name: "Claude", enabled: true,
        primaryCandidates: [], trayReadoutLabels: [], trayLines: [] }],
    })

    await user.click(screen.getByRole("button", { name: "Add account" }))
    await user.type(screen.getByLabelText("Access token"), "sample")
    await user.click(screen.getByRole("button", { name: "Save" }))
    expect(await screen.findByRole("alert")).toHaveTextContent("couldn’t be saved")
    expect(screen.getByLabelText("Access token")).toHaveValue("sample")
    await user.click(screen.getByRole("button", { name: "Save" }))
    await waitFor(() => expect(screen.queryByLabelText("Access token")).not.toBeInTheDocument())
    expect(onAddProviderAccount).toHaveBeenCalledTimes(2)
  })

  it("loads and exposes saved history controls while collection is off", async () => {
    tauriMocks.isTauri.mockReturnValue(true)
    tauriMocks.invoke.mockImplementation((command) => Promise.resolve(
      command === "list_usage_history" || command === "list_usage_daily" ? [] : undefined,
    ))
    renderSettings(defaultProps)
    expect(await screen.findByRole("button", { name: "Export to folder…" })).toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Clear history" })).toBeInTheDocument()
    await waitFor(() => expect(tauriMocks.invoke).toHaveBeenCalledWith("list_usage_history", { limit: 500 }))
  })

  it("renames the base account and clears the label when empty", async () => {
    const user = userEvent.setup()
    const onRenameProviderAccount = vi.fn()
    renderSettings({
      ...defaultProps,
      plugins: [
        { id: "claude", baseProviderId: "claude", name: "Claude", enabled: true, primaryCandidates: [], trayReadoutLabels: [], trayLines: [] },
      ],
      onRenameProviderAccount,
    })

    expect(screen.queryByRole("button", { name: "Remove account" })).not.toBeInTheDocument()
    await user.click(screen.getByRole("button", { name: "Rename" }))
    expect(screen.getByText("Leave empty to show the provider name only.")).toBeInTheDocument()
    await user.type(screen.getByLabelText("Account label"), "Work CIP")
    await user.click(screen.getByRole("button", { name: "Save" }))
    expect(onRenameProviderAccount).toHaveBeenCalledWith("claude", "Work CIP")

    await user.click(screen.getByRole("button", { name: "Rename" }))
    await user.clear(screen.getByLabelText("Account label"))
    await user.click(screen.getByRole("button", { name: "Save" }))
    expect(onRenameProviderAccount).toHaveBeenLastCalledWith("claude", "")
  })

  it("does not show the raw provider id under a labeled base account", () => {
    renderSettings({
      ...defaultProps,
      plugins: [
        {
          id: "claude",
          baseProviderId: "claude",
          instanceLabel: "Work CIP",
          name: "Claude (Work CIP)",
          enabled: true,
          primaryCandidates: [],
          trayReadoutLabels: [],
          trayLines: [],
        },
        {
          id: "claude:work",
          baseProviderId: "claude",
          instanceLabel: "Work",
          name: "Claude (Work)",
          enabled: true,
          primaryCandidates: [],
          trayReadoutLabels: [],
          trayLines: [],
        },
      ],
    })

    expect(screen.getByText("Claude (Work CIP)")).toBeInTheDocument()
    expect(screen.getByText("Claude (Work)")).toBeInTheDocument()
    expect(screen.getByText("claude")).toBeInTheDocument()
    expect(screen.getAllByText("claude")).toHaveLength(1)
  })

  it("does not prefill credentials with a base display label", async () => {
    const user = userEvent.setup()
    const onUpdateProviderAccountCredentials = vi.fn()
    renderSettings({
      ...defaultProps,
      plugins: [
        {
          id: "claude",
          baseProviderId: "claude",
          instanceLabel: "Work CIP",
          name: "Claude (Work CIP)",
          enabled: true,
          primaryCandidates: [],
          trayReadoutLabels: [],
          trayLines: [],
        },
      ],
      onUpdateProviderAccountCredentials,
    })

    await user.click(screen.getByRole("button", { name: "Set credentials" }))
    expect(screen.getByLabelText("Account label")).toHaveValue("Claude")
    await user.type(screen.getByLabelText("Access token"), "tok")
    await user.click(screen.getByRole("button", { name: "Save" }))
    expect(onUpdateProviderAccountCredentials).toHaveBeenCalledWith("claude", {
      label: "Claude",
      accessToken: "tok",
      refreshToken: "",
      sessionKey: "",
    })
  })

  it("opens GitHub tutorial when adding a Claude account", async () => {
    const user = userEvent.setup()
    vi.mocked(openUrl).mockClear()
    renderSettings({
      ...defaultProps,
      plugins: [
          { id: "claude", baseProviderId: "claude", name: "Claude", enabled: true, primaryCandidates: [], trayReadoutLabels: [], trayLines: [] },
        ],
    })
    await user.click(screen.getByRole("button", { name: "Add account" }))
    await user.click(screen.getByRole("button", { name: "Step-by-step: where to copy tokens (opens GitHub)" }))
    expect(openUrl).toHaveBeenCalledWith(
      "https://github.com/tverma101/QuotaBar/blob/HEAD/windows/docs/providers/multi-account-credentials.md"
    )
  })

  it("updates auto-update interval", async () => {
    const onAutoUpdateIntervalChange = vi.fn()
    renderSettings({
      ...defaultProps,
      onAutoUpdateIntervalChange,
    })
    await userEvent.click(screen.getByText("30 min"))
    expect(onAutoUpdateIntervalChange).toHaveBeenCalledWith(30)
  })

  it("shows auto-update helper text", () => {
    renderSettings({ ...defaultProps })
    expect(screen.getByText("How obsessive are you")).toBeInTheDocument()
  })

  it("renders app theme section with theme options", () => {
    renderSettings({ ...defaultProps })
    expect(screen.getByText("App Theme")).toBeInTheDocument()
    expect(screen.getByText("How it looks around here")).toBeInTheDocument()
    expect(screen.getByText("System")).toBeInTheDocument()
    expect(screen.getByText("Light")).toBeInTheDocument()
    expect(screen.getByText("Dark")).toBeInTheDocument()
    expect(screen.getByText("Glass")).toBeInTheDocument()
  })

  it("updates theme mode", async () => {
    const onThemeModeChange = vi.fn()
    renderSettings({
      ...defaultProps,
      onThemeModeChange,
    })
    await userEvent.click(screen.getByText("Dark"))
    expect(onThemeModeChange).toHaveBeenCalledWith("dark")
  })

  it("updates glass theme mode", async () => {
    const onThemeModeChange = vi.fn()
    renderSettings({
      ...defaultProps,
      onThemeModeChange,
    })
    await userEvent.click(screen.getByText("Glass"))
    expect(onThemeModeChange).toHaveBeenCalledWith("glass")
  })

  it("updates display mode", async () => {
    const onDisplayModeChange = vi.fn()
    renderSettings({
      ...defaultProps,
      onDisplayModeChange,
    })
    await userEvent.click(screen.getByRole("radio", { name: "Left" }))
    expect(onDisplayModeChange).toHaveBeenCalledWith("left")
  })

  it("updates reset timer display mode", async () => {
    const onResetTimerDisplayModeChange = vi.fn()
    renderSettings({
      ...defaultProps,
      onResetTimerDisplayModeChange,
    })
    await userEvent.click(screen.getByRole("radio", { name: /Absolute/ }))
    expect(onResetTimerDisplayModeChange).toHaveBeenCalledWith("absolute")
  })

  it("renders renamed usage section heading", () => {
    renderSettings({ ...defaultProps })
    expect(screen.getByText("Usage Mode")).toBeInTheDocument()
  })

  it("renders reset timers section heading", () => {
    renderSettings({ ...defaultProps })
    expect(screen.getByText("Reset Timers")).toBeInTheDocument()
  })

  it("renders time format section heading", () => {
    renderSettings({ ...defaultProps })
    expect(screen.getByText("Time Format")).toBeInTheDocument()
    expect(screen.getByText("12-hour or 24-hour clock")).toBeInTheDocument()
  })

  it("updates time format mode to 12h", async () => {
    const onTimeFormatModeChange = vi.fn()
    renderSettings({
      ...defaultProps,
      onTimeFormatModeChange,
    })
    await userEvent.click(screen.getByRole("radio", { name: "12-hour" }))
    expect(onTimeFormatModeChange).toHaveBeenCalledWith("12h")
  })

  it("updates time format mode to 24h", async () => {
    const onTimeFormatModeChange = vi.fn()
    renderSettings({
      ...defaultProps,
      onTimeFormatModeChange,
    })
    await userEvent.click(screen.getByRole("radio", { name: "24-hour" }))
    expect(onTimeFormatModeChange).toHaveBeenCalledWith("24h")
  })

  it("renders menubar icon section", () => {
    renderSettings({ ...defaultProps })
    expect(screen.getByText("Tray / menu bar icon")).toBeInTheDocument()
    expect(
      screen.getByText(/What shows next to the clock/i),
    ).toBeInTheDocument()
  })

  it("clicking Battery bars triggers onMenubarIconStyleChange(\"bars\")", async () => {
    const onMenubarIconStyleChange = vi.fn()
    renderSettings({
      ...defaultProps,
      onMenubarIconStyleChange,
    })
    await userEvent.click(screen.getByRole("radio", { name: "Battery bars" }))
    expect(onMenubarIconStyleChange).toHaveBeenCalledWith("bars")
  })

  it("clicking Pie chart triggers onMenubarIconStyleChange(\"donut\")", async () => {
    const onMenubarIconStyleChange = vi.fn()
    renderSettings({
      ...defaultProps,
      onMenubarIconStyleChange,
    })
    await userEvent.click(screen.getByRole("radio", { name: "Pie chart" }))
    expect(onMenubarIconStyleChange).toHaveBeenCalledWith("donut")
  })

  it("opens tray readout dialog with per-plugin meters", async () => {
    const onMenubarIconStyleChange = vi.fn()
    const onSetTrayReadout = vi.fn()
    const user = userEvent.setup()
    renderSettings({
      ...defaultProps,
      menubarIconStyle: "bars",
      plugins: [
        {
          id: "claude",
          baseProviderId: "claude",
          name: "Claude",
          enabled: true,
          primaryCandidates: ["Session"],
          trayReadoutLabels: ["Session", "Weekly", "Fable", "Sonnet", "Claude Design", "Extra usage spent"],
          trayLines: ["Session"],
        },
        {
          id: "antigravity",
          baseProviderId: "antigravity",
          name: "Antigravity",
          enabled: true,
          primaryCandidates: ["Session", "Weekly"],
          trayReadoutLabels: [
            "Session",
            "Weekly",
            "Session — Claude and GPT Models",
            "Weekly — Claude and GPT Models",
          ],
          trayLines: ["Session"],
        },
      ],
      onMenubarIconStyleChange,
      onSetTrayReadout,
    })
    await user.click(screen.getByRole("radio", { name: "Pie chart" }))
    expect(screen.getByRole("dialog", { name: "Tray readout" })).toBeInTheDocument()
    await user.click(screen.getByRole("radio", { name: "Antigravity" }))
    expect(screen.getByRole("radio", { name: "Session — Claude and GPT Models" })).toBeInTheDocument()
    await user.click(screen.getByRole("radio", { name: /^Weekly$/ }))
    await user.click(screen.getByRole("button", { name: "Apply" }))
    expect(onSetTrayReadout).toHaveBeenCalledWith("antigravity", "Weekly")
    expect(onMenubarIconStyleChange).toHaveBeenCalledWith("donut")
  })

  it("uses arrows to explore tray styles without opening the picker", async () => {
    const onMenubarIconStyleChange = vi.fn()
    renderSettings({
      ...defaultProps,
      menubarIconStyle: "bars",
      plugins: [{ ...defaultProps.plugins[0], trayReadoutLabels: ["Session", "Weekly"], trayLines: ["Weekly"] }],
      onMenubarIconStyleChange,
    })
    const bars = screen.getByRole("radio", { name: "Battery bars" })
    const pie = screen.getByRole("radio", { name: "Pie chart" })
    bars.focus()
    await userEvent.keyboard("{ArrowLeft}")
    expect(pie).toHaveFocus()
    expect(bars).toBeChecked()
    expect(screen.queryByRole("dialog", { name: "Tray readout" })).not.toBeInTheDocument()
    expect(onMenubarIconStyleChange).not.toHaveBeenCalled()
    await userEvent.keyboard("{Enter}")
    expect(screen.getByRole("dialog", { name: "Tray readout" })).toBeVisible()
  })

  it("clicking Logo fill and All logos triggers tray style changes", async () => {
    const onMenubarIconStyleChange = vi.fn()
    renderSettings({
      ...defaultProps,
      onMenubarIconStyleChange,
    })
    await userEvent.click(screen.getByRole("radio", { name: "Logo fill" }))
    await userEvent.click(screen.getByRole("radio", { name: "All logos" }))
    expect(onMenubarIconStyleChange).toHaveBeenCalledWith("logoBar")
    expect(onMenubarIconStyleChange).toHaveBeenCalledWith("logoGrid")
  })

  it("does not render removed bar icon controls", () => {
    renderSettings({ ...defaultProps })
    expect(screen.queryByText("Bar Icon")).not.toBeInTheDocument()
    expect(screen.queryByText("Show percentage")).not.toBeInTheDocument()
  })

  it("toggles menubar weekly limit preference", async () => {
    const onPreferMenubarWeeklyLimitChange = vi.fn()
    renderSettings({
      ...defaultProps,
      onPreferMenubarWeeklyLimitChange,
    })

    await userEvent.click(screen.getByText("Prefer weekly limits when available"))
    expect(onPreferMenubarWeeklyLimitChange).toHaveBeenCalledWith(true)
  })

  it("toggles start on login checkbox", async () => {
    const onStartOnLoginChange = vi.fn()
    renderSettings({
      ...defaultProps,
      onStartOnLoginChange,
    })
    await userEvent.click(screen.getByText("Start on login"))
    expect(onStartOnLoginChange).toHaveBeenCalledWith(true)
  })

  it("groups compact settings without hiding classic controls", async () => {
    const user = userEvent.setup()
    renderSettings({ ...defaultProps, compactSettings: true })

    const settingsSections = screen.getByRole("navigation", { name: "Settings sections" })
    expect(screen.queryByRole("checkbox", { name: "Start hidden" })).toBeNull()
    const advanced = within(settingsSections).getByRole("button", { name: "Advanced" })
    await user.click(advanced)
    expect(advanced).toHaveAttribute("aria-pressed", "true")
    expect(screen.getByRole("checkbox", { name: "Start hidden" })).toBeVisible()
    expect(screen.queryByText("Allow product polls")).toBeNull()
  })

  it("toggles start hidden checkbox", async () => {
    const onStartHiddenChange = vi.fn()
    renderSettings({
      ...defaultProps,
      onStartHiddenChange,
    })
    await userEvent.click(screen.getByRole("checkbox", { name: "Start hidden" }))
    expect(onStartHiddenChange).toHaveBeenCalledWith(true)
  })

  it("toggles account identity visibility", async () => {
    const onShowAccountIdentityChange = vi.fn()
    renderSettings({
      ...defaultProps,
      showAccountIdentity: false,
      onShowAccountIdentityChange,
    })
    await userEvent.click(screen.getByText("Show account identity"))
    expect(onShowAccountIdentityChange).toHaveBeenCalledWith(true)
  })

  it("clears the OS global shortcut when resetting all settings", async () => {
    tauriMocks.isTauri.mockReturnValue(true)
    useAlwaysUpdateStore.setState({ alwaysUpdate: true })
    renderSettings({ ...defaultProps })

    await userEvent.click(screen.getByRole("button", { name: "Reset all settings" }))

    await waitFor(() => {
      expect(settingsMocks.resetAllUserPreferences).toHaveBeenCalled()
      expect(useAlwaysUpdateStore.getState().alwaysUpdate).toBe(false)
      expect(tauriMocks.invoke).toHaveBeenCalledWith("update_global_shortcut", {
        shortcut: null,
      })
    })
  })

  it("reloads usage-history controls after reset so persist matches defaults", async () => {
    settingsMocks.loadPersistUsageHistory.mockResolvedValue(true)
    vi.spyOn(window, "confirm").mockReturnValue(true)
    renderSettings({ ...defaultProps })

    await waitFor(() => {
      expect(
        screen.getByRole("checkbox", {
          name: "Save usage snapshots after successful refreshes",
        }),
      ).toBeChecked()
    })

    settingsMocks.loadPersistUsageHistory.mockResolvedValue(false)
    await userEvent.click(screen.getByRole("button", { name: "Reset all settings" }))

    await waitFor(() => {
      expect(settingsMocks.resetAllUserPreferences).toHaveBeenCalled()
      expect(
        screen.getByRole("checkbox", {
          name: "Save usage snapshots after successful refreshes",
        }),
      ).not.toBeChecked()
    })
  })

  it("shows Windows update controls in settings and triggers check or install", async () => {
    tauriMocks.isTauri.mockReturnValue(true)
    tauriMocks.invoke.mockImplementation(async (command: string) =>
      command === "get_platform" ? "windows" : undefined
    )
    useAlwaysUpdateStore.setState({ alwaysUpdate: false })
    const onUpdateCheck = vi.fn()
    const onUpdateInstall = vi.fn()

    const { rerender } = renderSettings({
      ...defaultProps,
      updateStatus: { status: "idle" },
      onUpdateCheck,
      onUpdateInstall,
    })

    const checkBtn = await screen.findByRole("button", { name: "Check for Updates" })
    await userEvent.click(checkBtn)
    expect(onUpdateCheck).toHaveBeenCalledTimes(1)

    rerender(
      <SettingsPage
        {...defaultProps}
        updateStatus={{ status: "ready", version: "0.7.11" }}
        onUpdateCheck={onUpdateCheck}
        onUpdateInstall={onUpdateInstall}
      />,
    )

    const installBtn = await screen.findByRole("button", { name: "Update Now" })
    expect(screen.getByText("Version 0.7.11 is ready to install.")).toBeInTheDocument()
    await userEvent.click(installBtn)
    expect(onUpdateInstall).toHaveBeenCalledTimes(1)
  })
})
