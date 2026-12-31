import { beforeEach, describe, expect, it, vi } from "vitest"
import fixture from "../../../Tests/Fixtures/portable-layout-profile.json"
import { applyProfile, chooseProfile, exportProfile } from "@/lib/portable-profile-actions"
import { metricId } from "@/lib/metric-id"
import { parseProfile } from "@/lib/portable-profile"
import type { PluginMeta } from "@/lib/plugin-types"
import { useAppPluginStore } from "@/stores/app-plugin-store"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"
import { useModernLayoutStore } from "@/stores/modern-layout-store"
import { useUsagePresentationStore } from "@/stores/usage-presentation-store"

const io = vi.hoisted(() => ({
  read: vi.fn(),
  commit: vi.fn(),
  saveAs: vi.fn(),
  write: vi.fn(),
}))
vi.mock("@tauri-apps/api/core", () => ({
  invoke: (command: string, ...args: unknown[]) =>
    command === "read_portable_profile" ? io.read() : io.commit(command, ...args),
  isTauri: () => true,
}))
vi.mock("@tauri-apps/plugin-dialog", () => ({ save: io.saveAs }))
vi.mock("@tauri-apps/plugin-fs", () => ({ writeTextFile: io.write }))

const profileFile = "C:/Profiles/Synthetic.json"
const claude: PluginMeta = {
  id: "claude", name: "Claude",
  lines: [
    { type: "progress", label: "Session", scope: "overview" },
    { type: "progress", label: "Weekly", scope: "overview" },
  ],
}

function useFixture(document: unknown) {
  io.read.mockResolvedValue(JSON.stringify(document))
}

beforeEach(() => {
  vi.resetAllMocks()
  useAppPluginStore.setState(useAppPluginStore.getInitialState(), true)
  useAppPreferencesStore.setState(useAppPreferencesStore.getInitialState(), true)
  useModernLayoutStore.setState(useModernLayoutStore.getInitialState(), true)
  useUsagePresentationStore.setState(useUsagePresentationStore.getInitialState(), true)
  useAppPluginStore.setState({
    pluginsMeta: [claude],
    pluginSettings: {
      order: ["codex:one", "claude", "codex:two"],
      disabled: [],
      providerInstances: {
        "codex:one": { baseProviderId: "codex", label: "First Account" },
        "codex:two": { baseProviderId: "codex", label: "Second Account" },
      },
    },
  })
  useModernLayoutStore.setState({ hydrated: true, initialized: true, suppressCodexTray: false })
  io.saveAs.mockResolvedValue(profileFile)
  useFixture(fixture)
})

describe("portable customization profiles", () => {
  it("previews the shared fixture and commits supported choices in one settings write", async () => {
    const preview = await chooseProfile()
    expect(preview).toMatchObject({ settings: 4, providers: 1, metrics: 2, skipped: 4 })
    expect(io.commit).not.toHaveBeenCalled()
    expect(useAppPreferencesStore.getState().modernDensity).toBe("regular")
    await applyProfile(preview!)
    expect(io.commit).toHaveBeenCalledOnce()
    expect(io.commit).toHaveBeenCalledWith("save_settings_changes", {
      changes: expect.arrayContaining([
        { operation: "set", key: "modernDensity", value: "compact" },
        { operation: "set", key: "totalSpendPeriods", value: { first: "Today", middle: "14 Days", last: "30 Days" } },
      ]),
    })
    expect(useAppPluginStore.getState().pluginSettings).toMatchObject({
      order: ["claude", "codex:one", "codex:two"], disabled: [], trayLines: { claude: ["Weekly"] },
    })
    expect(useModernLayoutStore.getState()).toMatchObject({
      hiddenTrayProviderIds: ["claude"],
      onDemandOverrides: { [metricId("claude", "Weekly")]: true, [metricId("claude", "Session")]: false },
      pinnedMetricIds: [metricId("claude", "Weekly")],
      suppressCodexTray: false,
    })
    expect(useUsagePresentationStore.getState().spendPeriods?.middle).toBe("14 Days")
  })

  it("leaves in-memory settings and layout unchanged when the settings transaction fails", async () => {
    const preview = await chooseProfile()
    const plugins = useAppPluginStore.getState().pluginSettings
    const layout = useModernLayoutStore.getState()
    io.commit.mockRejectedValueOnce(new Error("Storage failure"))
    await expect(applyProfile(preview!)).rejects.toThrow("Storage failure")
    expect(useAppPluginStore.getState().pluginSettings).toBe(plugins)
    expect(useModernLayoutStore.getState()).toBe(layout)
    expect(useAppPreferencesStore.getState().modernDensity).toBe("regular")
  })

  it("requires a new preview when an ambiguous account becomes eligible", async () => {
    const preview = await chooseProfile()
    const plugins = useAppPluginStore.getState().pluginSettings!
    useAppPluginStore.setState({ pluginSettings: { ...plugins, order: ["claude", "codex:one"] } })
    const reviewed = await applyProfile(preview!)
    expect(reviewed).toMatchObject({ providers: 2, skipped: 3 })
    expect(io.commit).not.toHaveBeenCalled()
    await applyProfile(reviewed!)
    expect(useAppPluginStore.getState().pluginSettings?.disabled).toEqual(["codex:one"])
  })

  it("exports stable metric and provider IDs without account labels", async () => {
    expect(await exportProfile()).toBe(true)
    const payload = String(io.write.mock.calls[0][1])
    expect(payload).not.toContain("codex:")
    expect(payload).not.toContain("First Account")
    const document = parseProfile(payload)
    expect(document.settings?.["hide-account-names"]).toBeUndefined()
    expect(document.windowsDefaultSpendPeriods).toBe(true)
    expect(document.providers?.map(({ id }) => id)).toEqual(["claude"])
    expect(document.providers?.[0].metrics.map(({ id }) => id)).toEqual(["claude.session", "claude.weekly"])
  })

  it("skips long macOS ranges while rejecting malformed periods", async () => {
    useFixture({ schema: fixture.schema, settings: { "middle-period": "3653-days", "last-period": "30-days" } })
    await expect(chooseProfile()).resolves.toMatchObject({ settings: 1, skipped: 1 })
    useFixture({ schema: fixture.schema, settings: { "last-period": "-5-days" } })
    await expect(chooseProfile()).rejects.toThrow("invalid spend period")
    expect(io.commit).not.toHaveBeenCalled()
  })

  it("rejects duplicate rows and surfaces errors from the native picker", async () => {
    useFixture({ ...fixture, providers: [fixture.providers[0], fixture.providers[0]] })
    await expect(chooseProfile()).rejects.toThrow("lists a provider or metric twice")
    io.read.mockRejectedValue("Choose a profile under 256 KB.")
    await expect(chooseProfile()).rejects.toThrow("under 256 KB")
    expect(io.commit).not.toHaveBeenCalled()
  })

  it("counts macOS-only onDemandOnEnable and explicitlyEnabled metric flags in skipped", async () => {
    useFixture({
      schema: fixture.schema,
      providers: [
        {
          id: "claude",
          enabled: true,
          menuBarVisible: true,
          metrics: [
            { id: "claude.weekly", visible: true, onDemand: true, pinned: false, explicitlyEnabled: true },
            { id: "claude.session", visible: false, onDemand: false, pinned: false, onDemandOnEnable: true },
          ],
        },
      ],
    })
    await expect(chooseProfile()).resolves.toMatchObject({
      providers: 1,
      metrics: 2,
      skipped: 2,
    })
  })
})
