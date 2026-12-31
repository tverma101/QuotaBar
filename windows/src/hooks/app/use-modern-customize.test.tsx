import { act, renderHook } from "@testing-library/react"
import { beforeEach, describe, expect, it, vi } from "vitest"
import { useModernCustomize, type PluginCustomization } from "@/hooks/app/use-modern-customize"
import { groupCustomizeProviders, trayVisibleSettings } from "@/lib/customization"
import { metricId } from "@/lib/metric-id"
import { EMPTY_MODERN_LAYOUT, normalizeModernLayout } from "@/lib/modern-layout"
import type { PluginMeta } from "@/lib/plugin-types"
import type { PluginSettings } from "@/lib/settings"
import { useAppPluginStore } from "@/stores/app-plugin-store"
import { useModernLayoutStore } from "@/stores/modern-layout-store"

vi.mock("@/lib/settings", async (importOriginal) => ({
  ...await importOriginal<typeof import("@/lib/settings")>(),
  saveModernLayout: vi.fn().mockResolvedValue(undefined),
}))

const session = metricId("codex", "Session")
const work = metricId("codex-work", "Session")
const weekly = metricId("claude", "Weekly")
const settings = (): PluginSettings => ({
  order: ["copilot", "claude", "codex", "codex-work"],
  disabled: ["codex-work"],
  trayLines: { codex: ["__NONE__"] },
  providerInstances: { "codex-work": { baseProviderId: "codex", label: "Work" } },
  providerLabels: { codex: "Primary" },
})
const plugins = ["claude", "codex", "copilot"].map((id) => ({
  id, name: id, lines: [{ type: "progress", label: "Session", scope: "overview" }],
})) as PluginMeta[]

function apply(changes: PluginCustomization) {
  const current = useAppPluginStore.getState().pluginSettings
  if (current) useAppPluginStore.getState().setPluginSettings({ ...current, ...changes })
}

describe("modern customization", () => {
  beforeEach(() => {
    useAppPluginStore.setState({ pluginSettings: settings(), pluginsMeta: plugins })
    useModernLayoutStore.getState().setFromPersisted({
      ...EMPTY_MODERN_LAYOUT,
      initialized: true,
      pinnedMetricIds: [session],
    })
  })

  it("makes a family toggle one undo step while preserving earlier account choices", () => {
    const { result } = renderHook(() => useModernCustomize(apply))
    act(() => result.current.setEnabled(["codex", "codex-work"], false))
    expect(useAppPluginStore.getState().pluginSettings?.disabled).toEqual(["codex-work", "codex"])

    act(() => result.current.undo())
    expect(useAppPluginStore.getState().pluginSettings?.disabled).toEqual(["codex-work"])
    expect(useModernLayoutStore.getState().pinnedMetricIds).toEqual([session])
  })

  it("undoes tray pins and row placement independently", () => {
    const { result } = renderHook(() => useModernCustomize(apply))
    act(() => result.current.setMetricPlaced(session, () => apply({ trayLines: { codex: ["Session"] } })))
    act(() => result.current.togglePin(weekly))
    act(() => result.current.undo())
    expect(useModernLayoutStore.getState().pinnedMetricIds).toEqual([session])
    expect(useAppPluginStore.getState().pluginSettings?.trayLines).toEqual({ codex: ["Session"] })

    act(() => result.current.undo())
    expect(useAppPluginStore.getState().pluginSettings?.trayLines).toEqual({ codex: ["__NONE__"] })
  })

  it("can undo a provider reset without losing earlier undo steps", () => {
    const { result } = renderHook(() => useModernCustomize(apply))
    act(() => result.current.arrange("codex", [session], { [session]: true }))
    act(() => result.current.togglePin(session))
    act(() => result.current.togglePin(weekly))
    act(() => result.current.resetProvider("codex"))
    expect(useModernLayoutStore.getState().pinnedMetricIds).toEqual([weekly, session])
    expect(useModernLayoutStore.getState().onDemandOverrides).toEqual({})
    expect(useAppPluginStore.getState().pluginSettings?.trayLines).toEqual({})
    act(() => result.current.undo())
    expect(useModernLayoutStore.getState().pinnedMetricIds).toEqual([weekly])
    expect(useModernLayoutStore.getState().onDemandOverrides).toEqual({ [session]: true })
    expect(useAppPluginStore.getState().pluginSettings?.trayLines).toEqual({ codex: ["__NONE__"] })
    act(() => result.current.undo())
    expect(useModernLayoutStore.getState().pinnedMetricIds).toEqual([])
    expect(useAppPluginStore.getState().pluginSettings?.disabled).toEqual(["codex-work"])
  })

  it("restores the default layout while preserving account records and labels, and is undoable", () => {
    const registered = settings()
    registered.order.push("claude-work")
    registered.providerInstances!["claude-work"] = { baseProviderId: "claude", label: "Work" }
    useAppPluginStore.getState().setPluginSettings(registered)
    const { result } = renderHook(() => useModernCustomize(apply))
    act(() => result.current.setTrayVisible("claude", false))
    expect(useModernLayoutStore.getState().hiddenTrayProviderIds).toEqual(["claude"])

    act(() => result.current.resetAll())
    expect(useAppPluginStore.getState().pluginSettings).toEqual({
      ...registered,
      order: ["claude", "claude-work", "codex", "codex-work", "copilot"],
      disabled: ["claude-work", "copilot"],
      trayLines: {},
    })
    expect(useModernLayoutStore.getState().hiddenTrayProviderIds).toEqual([])
    expect(useModernLayoutStore.getState().pinnedMetricIds).toContain(work)

    // Reset All is undoable so an accidental click can be recovered immediately.
    act(() => result.current.undo())
    expect(useAppPluginStore.getState().pluginSettings).toEqual(registered)
    expect(useModernLayoutStore.getState().hiddenTrayProviderIds).toEqual(["claude"])
    expect(useModernLayoutStore.getState().pinnedMetricIds).toEqual([session])
  })

  it("applies curated catalog defaults on provider reset while leaving tray visibility untouched (matching macOS)", () => {
    const claudeWithSonnet: PluginMeta = {
      id: "claude",
      name: "Claude",
      lines: [
        { type: "progress", label: "Session", scope: "overview" },
        { type: "progress", label: "Weekly", scope: "overview" },
        { type: "progress", label: "Sonnet", scope: "overview" },
      ],
    }
    useAppPluginStore.setState({
      pluginSettings: {
        ...settings(),
        trayLines: { claude: ["Session", "Weekly", "Sonnet"] },
      },
      pluginsMeta: [claudeWithSonnet, ...plugins.slice(1)],
    })
    const { result } = renderHook(() => useModernCustomize(apply))
    act(() => result.current.setTrayVisible("claude", false))
    expect(useModernLayoutStore.getState().hiddenTrayProviderIds).toEqual(["claude"])

    act(() => result.current.resetProvider("claude"))
    // Curated catalog defaults keep Session + Weekly visible and hide default-off Sonnet;
    // tray visibility stays untouched (matching macOS per-provider reset).
    expect(useAppPluginStore.getState().pluginSettings?.trayLines?.claude).toEqual(["Session", "Weekly"])
    expect(useModernLayoutStore.getState().hiddenTrayProviderIds).toEqual(["claude"])

    act(() => result.current.undo())
    expect(useAppPluginStore.getState().pluginSettings?.trayLines?.claude).toEqual(["Session", "Weekly", "Sonnet"])
    expect(useModernLayoutStore.getState().hiddenTrayProviderIds).toEqual(["claude"])
  })

  it("preserves newly added providers in place when undoing a provider reorder", () => {
    const { result } = renderHook(() => useModernCustomize(apply))
    act(() => result.current.reorder(["claude", "copilot"], (subset) => {
      const current = useAppPluginStore.getState().pluginSettings!
      apply({ order: [subset[0], subset[1], ...current.order.filter((id) => !subset.includes(id))] })
    }))
    // Simulate a new provider inserted in the middle before Undo runs.
    const mid = useAppPluginStore.getState().pluginSettings!
    useAppPluginStore.getState().setPluginSettings({
      ...mid,
      order: ["claude", "zai", "copilot", "codex", "codex-work"],
    })
    act(() => result.current.undo())
    expect(useAppPluginStore.getState().pluginSettings?.order).toEqual([
      "copilot",
      "claude",
      "zai",
      "codex",
      "codex-work",
    ])
  })

  it("preserves dormant pins through descriptor reconciliation while pruning retired IDs", () => {
    const retiredAntigravity = metricId("antigravity", "Gemini Flash")
    const retiredZai = metricId("zai", "Z.Code Tokens")
    useModernLayoutStore.setState({
      pinnedMetricIds: [session, retiredAntigravity, retiredZai],
    })
    useModernLayoutStore.getState().syncDescriptors([], ["codex"])
    expect(useModernLayoutStore.getState().pinnedMetricIds).toEqual([session])
    // Even without passing disabledIds, dormant pins survive transient descriptor gaps.
    useModernLayoutStore.getState().syncDescriptors([])
    expect(useModernLayoutStore.getState().pinnedMetricIds).toEqual([session])
  })

  it("filters every Codex account and individual hidden providers from tray input only", () => {
    const before = settings()
    before.order.push("codex-new")
    before.providerInstances!["codex-new"] = { baseProviderId: "codex", label: "New" }
    expect(trayVisibleSettings(before, ["claude"], true).disabled)
      .toEqual(["codex-work", "claude", "codex", "codex-new"])
    expect(before.disabled).toEqual(["codex-work"])
    expect(normalizeModernLayout({ hiddenTrayProviderIds: ["claude", 5], suppressCodexTray: true }))
      .toMatchObject({ hiddenTrayProviderIds: ["claude"], suppressCodexTray: true })
  })

  it("keeps the family at its first position with mixed activation", () => {
    const groups = groupCustomizeProviders([
      { id: "codex", name: "Primary", family: "Codex", enabled: false },
      { id: "claude", name: "Claude", family: "Claude", enabled: true },
      { id: "codex-work", name: "Work", family: "Codex", enabled: true },
    ])
    expect(groups.map(({ id, name, enabled }) => [id, name, enabled]))
      .toEqual([["codex", "Codex", true], ["claude", "Claude", true]])
  })
})
