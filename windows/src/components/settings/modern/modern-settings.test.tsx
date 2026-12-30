import type { ComponentProps } from "react"
import { cleanup, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import { I18nProvider } from "@/components/i18n-provider"
import { SETTINGS_PAGES } from "@/lib/settings-pages"
import { SettingsPage } from "@/pages/settings"
import { useModernLayoutStore } from "@/stores/modern-layout-store"

const { invoke, isTauri, confirm, resetAllUserPreferences } = vi.hoisted(() => ({
  invoke: vi.fn(), isTauri: vi.fn(), confirm: vi.fn(), resetAllUserPreferences: vi.fn(),
}))
vi.mock("@tauri-apps/api/core", () => ({ invoke, isTauri }))
vi.mock("@tauri-apps/plugin-dialog", () => ({ confirm }))
vi.mock("@/lib/settings", async (importOriginal) => ({
  ...await importOriginal<typeof import("@/lib/settings")>(), resetAllUserPreferences,
}))
// This jsdom test supplies native writes through invoke; native store reads
// must also be isolated, including Modern layout's serialized persistence.
vi.mock("@tauri-apps/plugin-store", () => ({
  LazyStore: class {
    async get() { return undefined }
  },
}))

type Props = ComponentProps<typeof SettingsPage>

const plugin = (id: string, name: string, baseProviderId = id) =>
  ({ id, baseProviderId, name, enabled: true, primaryCandidates: [], trayReadoutLabels: ["Session", "Weekly"], trayLines: ["Session"] })

function renderPage(settingsPage?: Props["settingsPage"], overrides: Partial<Props> = {}) {
  const callbacks = new Proxy({} as Record<string, unknown>, {
    get: (target, key: string) => (target[key] ??= vi.fn()),
  })
  const props = {
    plugins: [plugin("claude", "Claude"), plugin("codex", "Codex"), plugin("claude:work", "Work", "claude")],
    autoUpdateInterval: 15, themeMode: "dark", uiLayout: "modern", modernDensity: "regular",
    displayMode: "used", resetTimerDisplayMode: "relative", timeFormatMode: "auto", appLocale: "en",
    displayCurrency: "auto", menubarIconStyle: "provider", preferMenubarWeeklyLimit: false,
    traySettingsPreview: { bars: [], providerBars: [], providerIconUrls: {}, providerPercentText: "42%" },
    globalShortcut: "CommandOrControl+Shift+U", startHidden: false, startOnLogin: false,
    usageAlertEnabled: true, usageAlertThreshold: 20, customUsageAlertThreshold: null, usageAlertSound: "default",
    usagePaceAlertEnabled: false, usageSpikeAlertEnabled: false, usageSpikeAlertThresholdPct: 50,
    uiScale: "normal", showAccountIdentity: true, cursorRequestsLineAvailable: null,
    ...Object.fromEntries([
      "onReorder", "onToggle", "onTrayLineToggle", "onAddProviderAccount", "onUpdateProviderAccountCredentials",
      "onRenameProviderAccount", "onRemoveProviderAccount", "onDisplayModeChange", "onShowAccountIdentityChange",
      "onMenubarIconStyleChange", "onSetTrayReadout", "onOpenSettingsPage", "onStartHiddenChange",
    ].map((name) => [name, callbacks[name]])),
    presentation: "modern", settingsPage, ...overrides,
  } as unknown as Props
  render(<I18nProvider><SettingsPage {...props} /></I18nProvider>)
  return props
}

beforeEach(() => {
  isTauri.mockReturnValue(true)
  invoke.mockImplementation((command: string) => Promise.resolve(
    command === "get_platform" ? "windows"
      : command === "sign_in_to_codex" ? { instanceId: "codex:registered", label: "Account" }
        : command.startsWith("list_") ? [] : null,
  ))
})
afterEach(() => {
  cleanup()
  vi.clearAllMocks()
  useModernLayoutStore.getState().setSuppressCodexTray(false)
})

describe("ModernSettings", () => {
  it("lists every page and opens the one chosen", async () => {
    const props = renderPage()
    expect(screen.getAllByRole("button")).toHaveLength(SETTINGS_PAGES.length)
    await userEvent.click(screen.getByRole("button", { name: "Usage & Spend" }))
    expect(props.onOpenSettingsPage).toHaveBeenCalledExactlyOnceWith("usage")
  })

  it("names each dropdown and switch after its row", async () => {
    const usage = renderPage("usage")
    await userEvent.selectOptions(screen.getByRole("combobox", { name: "Show Usage As" }), "Left")
    expect(usage.onDisplayModeChange).toHaveBeenCalledWith("left")
    cleanup()
    const general = renderPage("general")
    await userEvent.click(screen.getByRole("switch", { name: "Start Hidden" }))
    expect(general.onStartHiddenChange).toHaveBeenCalledWith(true)
    expect(await screen.findByRole("switch", { name: "Always Update" })).toBeInTheDocument()
    cleanup()
    const privacy = renderPage("privacy")
    await userEvent.click(screen.getByRole("switch", { name: "Hide Account Names" }))
    expect(privacy.onShowAccountIdentityChange).toHaveBeenCalledWith(false)
  })

  it("checks, reports progress, and installs the downloaded Windows version in General", async () => {
    const onUpdateCheck = vi.fn()
    const onUpdateInstall = vi.fn()
    const show = (updateStatus: Props["updateStatus"]) =>
      renderPage("general", { updateStatus, onUpdateCheck, onUpdateInstall })
    const checkButton = () => screen.findByRole("button", { name: "Check for Updates" })
    show({ status: "idle" })
    await userEvent.click(await checkButton())
    expect(onUpdateCheck).toHaveBeenCalledTimes(1)
    cleanup()
    show({ status: "downloading", progress: 35 })
    expect(await checkButton()).toBeDisabled()
    expect(screen.getByRole("status")).toHaveTextContent("35%")
    cleanup()
    show({ status: "error", message: "Update check failed" })
    expect(await checkButton()).toBeEnabled()
    expect(screen.getByRole("alert")).toHaveTextContent("Try again")
    cleanup()
    show({ status: "ready", version: "1.2.3" })
    await userEvent.click(await screen.findByRole("button", { name: "Update Now" }))
    expect(screen.getByRole("status")).toHaveTextContent("1.2.3")
    expect(onUpdateInstall).toHaveBeenCalledTimes(1)
  })

  it("keeps Windows update actions off other platforms", async () => {
    invoke.mockResolvedValue("linux")
    renderPage("general", { updateStatus: { status: "idle" }, onUpdateCheck: vi.fn() })
    await waitFor(() => expect(invoke).toHaveBeenCalledWith("get_platform"))
    expect(screen.queryByRole("switch", { name: "Always Update" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Check for Updates" })).not.toBeInTheDocument()
  })

  it("changes what the tray follows and hides all Codex accounts", async () => {
    const props = renderPage("tray")
    await userEvent.click(screen.getByRole("switch", { name: "Hide All Codex Accounts" }))
    expect(useModernLayoutStore.getState().suppressCodexTray).toBe(true)
    await userEvent.click(screen.getByRole("button", { name: "Configure Tray Readout: Claude · Session" }))
    const picker = screen.getByRole("dialog", { name: "Tray readout" })
    await userEvent.click(within(picker).getByRole("radio", { name: "Weekly" }))
    await userEvent.click(within(picker).getByRole("button", { name: "Apply" }))
    expect(props.onSetTrayReadout).toHaveBeenCalledExactlyOnceWith("claude", "Weekly")
    expect(props.onMenubarIconStyleChange).not.toHaveBeenCalled()
  })

  it("signs in to another Codex account from Add Account", async () => {
    const props = renderPage("accounts")
    await userEvent.click(screen.getByRole("button", { name: "Add Account" }))
    await userEvent.click(await screen.findByRole("menuitem", { name: "Codex" }))
    await userEvent.click(await screen.findByRole("button", { name: "Sign In to Codex…" }))
    await waitFor(() => expect(props.onAddProviderAccount).toHaveBeenCalledWith("codex",
      expect.objectContaining({ registeredInstanceId: "codex:registered" })))
  })

  it("offers removal only for added accounts, and asks first", async () => {
    const props = renderPage("accounts")
    await userEvent.click(screen.getByRole("button", { name: "Options for Claude" }))
    expect(await screen.findByRole("menuitem", { name: "Rename…" })).toBeInTheDocument()
    expect(screen.queryByRole("menuitem", { name: "Remove Account…" })).not.toBeInTheDocument()
    await userEvent.keyboard("{Escape}")
    await userEvent.click(screen.getByRole("button", { name: "Options for Work" }))
    await userEvent.click(await screen.findByRole("menuitem", { name: "Remove Account…" }))
    const dialog = await screen.findByRole("alertdialog", { name: "Remove Work?" })
    expect(props.onRemoveProviderAccount).not.toHaveBeenCalled()
    await userEvent.click(within(dialog).getByRole("button", { name: "Remove account" }))
    expect(props.onRemoveProviderAccount).toHaveBeenCalledExactlyOnceWith("claude:work")
  })

  it("keeps saved history reachable while saving is off", async () => {
    const props = renderPage("privacy")
    expect(await screen.findByRole("button", { name: "Export to Folder…" })).toBeEnabled()
    expect(screen.getByRole("switch", { name: "Save History" })).not.toBeChecked()
    expect(screen.getByRole("button", { name: "Clear History…" })).toBeInTheDocument()
    await userEvent.click(screen.getByRole("button", { name: "View Saved History" }))
    expect(props.onOpenSettingsPage).toHaveBeenCalledWith("history")
  })

  it("waits for native confirmation before clearing saved history", async () => {
    confirm.mockResolvedValueOnce(false).mockResolvedValueOnce(true)
    renderPage("privacy")
    const clearHistory = await screen.findByRole("button", { name: "Clear History…" })
    await userEvent.click(clearHistory)
    expect(confirm).toHaveBeenCalledOnce()
    expect(invoke).not.toHaveBeenCalledWith("clear_usage_history")
    await userEvent.click(clearHistory)
    await waitFor(() => expect(invoke).toHaveBeenCalledWith("clear_usage_history"))
  })

  it("waits for native confirmation before resetting settings", async () => {
    confirm.mockResolvedValueOnce(false).mockResolvedValueOnce(true)
    renderPage("tools")
    const resetSettings = screen.getByRole("button", { name: "Reset All Settings…" })
    await userEvent.click(resetSettings)
    expect(confirm).toHaveBeenCalledOnce()
    expect(resetAllUserPreferences).not.toHaveBeenCalled()
    await userEvent.click(resetSettings)
    await waitFor(() => expect(resetAllUserPreferences).toHaveBeenCalledOnce())
  })
})
