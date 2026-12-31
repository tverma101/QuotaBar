import { beforeEach, describe, expect, it, vi } from "vitest"

vi.mock("@/lib/settings", () => ({
  loadModernLayout: vi.fn(),
  saveModernLayout: vi.fn().mockResolvedValue(undefined),
}))

import { saveModernLayout } from "@/lib/settings"
import { metricId } from "@/lib/metric-id"
import { EMPTY_MODERN_LAYOUT } from "@/lib/modern-layout"
import type { MetricDescriptor } from "@/lib/metric-registry"
import { useModernLayoutStore } from "@/stores/modern-layout-store"

const claudeSession = metricId("claude", "Session")
const claudeWeekly = metricId("claude", "Weekly")
const antigravityWeekly = metricId("antigravity", "Weekly")
const cursorCredits = metricId("cursor", "Credits")

function desc(pluginId: string, lineLabel: string): MetricDescriptor {
  return {
    id: metricId(pluginId, lineLabel),
    pluginId,
    lineLabel,
    manifest: { type: "progress", label: lineLabel, scope: "overview" },
    displayName: pluginId,
    bounded: true,
  }
}

const descriptors = [
  desc("claude", "Session"),
  desc("claude", "Weekly"),
  desc("antigravity", "Weekly"),
  desc("cursor", "Credits"),
]

describe("modern-layout-store tray readout", () => {
  beforeEach(() => {
    useModernLayoutStore.setState({
      ...EMPTY_MODERN_LAYOUT,
      hydrated: true,
      pinLimitNotice: null,
      initialized: true,
      pinnedMetricIds: [claudeSession, cursorCredits],
      trayFocusProviderId: "claude",
    })
  })

  it("applyTrayReadout focuses the plugin and pins its meter first", () => {
    useModernLayoutStore.getState().applyTrayReadout("antigravity", "Weekly")
    const state = useModernLayoutStore.getState()
    expect(state.trayFocusProviderId).toBe("antigravity")
    expect(state.pinnedMetricIds[0]).toBe(antigravityWeekly)
    expect(state.pinnedMetricIds).toContain(claudeSession)
    expect(state.pinnedMetricIds).toContain(cursorCredits)
  })

  it("applyTrayReadout leaves an already-pinned only meter in place", () => {
    useModernLayoutStore.getState().applyTrayReadout("cursor", "Credits")
    const state = useModernLayoutStore.getState()
    expect(state.trayFocusProviderId).toBe("cursor")
    expect(state.pinnedMetricIds).toEqual([claudeSession, cursorCredits])
  })

  it("applyTrayReadout reorders sibling pins within the provider group", () => {
    useModernLayoutStore.setState({
      pinnedMetricIds: [claudeSession, claudeWeekly, cursorCredits],
    })
    useModernLayoutStore.getState().applyTrayReadout("claude", "Weekly")
    const state = useModernLayoutStore.getState()
    expect(state.trayFocusProviderId).toBe("claude")
    expect(state.pinnedMetricIds).toEqual([claudeWeekly, claudeSession, cursorCredits])
  })

  it("keeps the focused provider when removing one of its two pins", () => {
    useModernLayoutStore.setState({ pinnedMetricIds: [cursorCredits, claudeSession, claudeWeekly] })
    useModernLayoutStore.getState().togglePin(claudeSession)
    expect(useModernLayoutStore.getState().pinnedMetricIds).toEqual([cursorCredits, claudeWeekly])
    expect(useModernLayoutStore.getState().trayFocusProviderId).toBe("claude")

    useModernLayoutStore.getState().togglePin(claudeWeekly)
    expect(useModernLayoutStore.getState().trayFocusProviderId).toBe("cursor")
  })
})

describe("modern-layout-store descriptor sync", () => {
  beforeEach(() => {
    useModernLayoutStore.setState({
      ...EMPTY_MODERN_LAYOUT,
      hydrated: true,
      pinLimitNotice: null,
      initialized: true,
      pinnedMetricIds: [claudeSession],
      trayFocusProviderId: "claude",
    })
    vi.mocked(saveModernLayout).mockClear()
  })

  it("writes once when descriptors add metrics, then not again for the same descriptors", () => {
    const store = useModernLayoutStore.getState()
    store.syncDescriptors(descriptors)
    expect(saveModernLayout).toHaveBeenCalledTimes(1)
    const after = useModernLayoutStore.getState()
    expect(after.metricOrderByProvider.claude).toEqual([claudeSession, claudeWeekly])

    useModernLayoutStore.getState().syncDescriptors(descriptors)
    useModernLayoutStore.getState().syncDescriptors([...descriptors])
    expect(saveModernLayout).toHaveBeenCalledTimes(1)
    expect(useModernLayoutStore.getState().metricOrderByProvider).toBe(after.metricOrderByProvider)
  })

  it("does not rewrite the layout when the focused provider is focused again", () => {
    useModernLayoutStore.getState().setTrayFocusProvider("claude")
    expect(saveModernLayout).not.toHaveBeenCalled()
    useModernLayoutStore.getState().setTrayFocusProvider("cursor")
    expect(saveModernLayout).toHaveBeenCalledTimes(1)
    expect(useModernLayoutStore.getState().trayFocusProviderId).toBe("cursor")
  })

  it("preserves dormant pins when a live metric disappears and still prunes retired metrics", () => {
    const retired = metricId("antigravity", "Gemini Flash")
    useModernLayoutStore.setState({ pinnedMetricIds: [claudeSession, retired] })
    useModernLayoutStore.getState().syncDescriptors(descriptors)
    expect(useModernLayoutStore.getState().pinnedMetricIds).toEqual([claudeSession])
    expect(saveModernLayout).toHaveBeenCalledTimes(1)

    vi.mocked(saveModernLayout).mockClear()
    useModernLayoutStore.getState().syncDescriptors(descriptors.filter((d) => d.id !== claudeSession))
    expect(saveModernLayout).not.toHaveBeenCalled()
    expect(useModernLayoutStore.getState().pinnedMetricIds).toEqual([claudeSession])
  })

  it("trims over-cap persisted pins to 2 per provider and persists card expansion", () => {
    const extra = metricId("claude", "Sonnet")
    useModernLayoutStore.getState().setFromPersisted({
      ...EMPTY_MODERN_LAYOUT,
      initialized: true,
      pinnedMetricIds: [claudeSession, claudeWeekly, extra, cursorCredits],
    })
    expect(useModernLayoutStore.getState().pinnedMetricIds).toEqual([claudeSession, claudeWeekly, cursorCredits])

    vi.mocked(saveModernLayout).mockClear()
    useModernLayoutStore.getState().toggleProviderExpanded("claude")
    expect(useModernLayoutStore.getState().expandedProviderIds).toEqual(["claude"])
    expect(saveModernLayout).toHaveBeenCalledTimes(1)

    useModernLayoutStore.getState().toggleProviderExpanded("claude")
    expect(useModernLayoutStore.getState().expandedProviderIds).toEqual([])
    expect(saveModernLayout).toHaveBeenCalledTimes(2)
  })

  it("logs a failed background layout save", async () => {
    vi.mocked(saveModernLayout).mockRejectedValueOnce(new Error("disk full"))
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {})

    useModernLayoutStore.getState().setTrayFocusProvider("cursor")

    await vi.waitFor(() => {
      expect(errorSpy).toHaveBeenCalledWith(
        "Failed to save modern layout:",
        expect.any(Error),
      )
    })
    errorSpy.mockRestore()
  })
})
