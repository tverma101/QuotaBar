import { act, renderHook, waitFor } from "@testing-library/react"
import { afterEach, expect, it, vi } from "vitest"
import type { DisplayPluginState } from "@/hooks/app/use-app-plugin-views"
import { useModernDashboard } from "@/hooks/app/use-modern-dashboard"
import { metricId } from "@/lib/metric-id"
import { EMPTY_MODERN_LAYOUT } from "@/lib/modern-layout"
import type { PluginMeta } from "@/lib/plugin-types"
import { savePluginSettings } from "@/lib/settings"
import * as widgetData from "@/lib/widget-data"
import { useAppPluginStore } from "@/stores/app-plugin-store"
import { useModernLayoutStore } from "@/stores/modern-layout-store"

vi.mock("@/lib/settings", async (importOriginal) => {
  const actual = await importOriginal<typeof import("@/lib/settings")>()
  return {
    ...actual,
    savePluginSettings: vi.fn(async () => {}),
    saveModernLayout: vi.fn(async () => {}),
  }
})

const meta: PluginMeta = {
  id: "fixture",
  name: "Fixture",
  iconUrl: "",
  iconFilePath: "",
  lines: [{ type: "progress", label: "Weekly", scope: "overview" }],
  primaryCandidates: ["Weekly"],
}

function plugins(used: number): DisplayPluginState[] {
  return [{
    meta,
    data: {
      providerId: meta.id,
      displayName: meta.name,
      iconUrl: meta.iconUrl,
      lines: [{ type: "progress", label: "Weekly", used, limit: 100, format: { kind: "percent" } }],
    },
    loading: false,
    error: null,
    lastManualRefreshAt: null,
    lastUpdatedAt: null,
  }]
}

afterEach(() => {
  useAppPluginStore.getState().resetState()
  useModernLayoutStore.setState({ ...EMPTY_MODERN_LAYOUT, hydrated: false })
  vi.restoreAllMocks()
})

it("does not reseed pins from Classic tray lines after the user removes all pins", () => {
  const id = metricId(meta.id, "Weekly")
  useAppPluginStore.setState({
    pluginsMeta: [meta],
    pluginSettings: { order: [meta.id], disabled: [], trayLines: { [meta.id]: ["Weekly"] } },
  })
  useModernLayoutStore.setState({
    ...EMPTY_MODERN_LAYOUT,
    hydrated: true,
    initialized: true,
    metricOrderByProvider: { [meta.id]: [id] },
  })
  const { rerender } = renderHook(({ used }) => useModernDashboard(plugins(used), null), {
    initialProps: { used: 25 },
  })
  rerender({ used: 75 })
  expect(useModernLayoutStore.getState().pinnedMetricIds).toEqual([])
})

it("keeps Customize descriptors current and formats rows only on the dashboard", () => {
  useAppPluginStore.setState({
    pluginsMeta: [meta],
    pluginSettings: { order: [meta.id], disabled: [] },
  })
  const resolve = vi.spyOn(widgetData, "resolveWidgetData")
  const { result, rerender } = renderHook(
    ({ displayPlugins, now }: { displayPlugins: DisplayPluginState[]; now: number | null }) =>
      useModernDashboard(displayPlugins, now),
    { initialProps: { displayPlugins: plugins(25), now: null } },
  )

  expect(result.current.placedMetricIds).toEqual([metricId(meta.id, "Weekly")])
  expect(result.current.groups).toEqual([])
  expect(resolve).toHaveBeenCalledTimes(0)

  const refreshed = plugins(75)
  rerender({ displayPlugins: refreshed, now: null })
  expect(result.current.descriptors).toHaveLength(1)
  expect(resolve).toHaveBeenCalledTimes(0)

  rerender({ displayPlugins: refreshed, now: 1 })
  expect(result.current.groups[0]?.metrics[0]?.used).toBe(75)
  expect(result.current.spendOutputs.get(meta.id)).toBe(refreshed[0].data)
  expect(resolve).toHaveBeenCalledTimes(1)
})

it("does not turn freshly initialized default placements into explicit tray lines", async () => {
  useAppPluginStore.setState({
    pluginsMeta: [meta],
    pluginSettings: { order: [meta.id], disabled: [] },
  })
  useModernLayoutStore.setState({ ...EMPTY_MODERN_LAYOUT, hydrated: true })

  const { rerender } = renderHook(
    ({ displayPlugins }) => useModernDashboard(displayPlugins, 25),
    { initialProps: { displayPlugins: plugins(25) } },
  )

  expect(useModernLayoutStore.getState().initialized).toBe(true)
  expect(useModernLayoutStore.getState().placedMetricIds).toEqual([])

  // A probe result adds a runtime line, so descriptors change and the effect runs again.
  const changed = plugins(25)
  changed[0]!.data = {
    ...changed[0]!.data!,
    lines: [
      ...changed[0]!.data!.lines,
      { type: "text", label: "Today", value: "$1.00" },
    ],
  }
  rerender({ displayPlugins: changed })
  await act(async () => {})

  expect(useAppPluginStore.getState().pluginSettings?.trayLines ?? {}).toEqual({})
  expect(vi.mocked(savePluginSettings)).not.toHaveBeenCalled()
})

it("migrates legacy placed metrics once and clears them so later tray-line resets stick", async () => {
  const id = metricId(meta.id, "Weekly")
  useAppPluginStore.setState({
    pluginsMeta: [meta],
    pluginSettings: { order: [meta.id], disabled: [], trayLines: {} },
  })
  useModernLayoutStore.setState({
    ...EMPTY_MODERN_LAYOUT,
    hydrated: true,
    initialized: true,
    placedMetricIds: [id],
    pinnedMetricIds: [id],
    trayFocusProviderId: meta.id,
  })

  renderHook(() => useModernDashboard(plugins(25), 25))

  await waitFor(() => {
    expect(useAppPluginStore.getState().pluginSettings?.trayLines?.[meta.id]).toEqual(["Weekly"])
  })
  expect(useModernLayoutStore.getState().placedMetricIds).toEqual([])
  expect(vi.mocked(savePluginSettings)).toHaveBeenCalledWith(
    expect.objectContaining({ trayLines: { [meta.id]: ["Weekly"] } }),
  )

  // Showing all metrics again clears trayLines; the old legacy list must not come back.
  act(() => {
    useAppPluginStore.setState({
      pluginSettings: { order: [meta.id], disabled: [], trayLines: {} },
    })
  })
  await act(async () => {})

  expect(useAppPluginStore.getState().pluginSettings?.trayLines).toEqual({})
})

it("keeps the legacy placed metrics when saving migrated tray lines fails, then retries", async () => {
  const id = metricId(meta.id, "Weekly")
  vi.mocked(savePluginSettings).mockRejectedValue(new Error("disk full"))
  const consoleError = vi.spyOn(console, "error").mockImplementation(() => {})
  useAppPluginStore.setState({
    pluginsMeta: [meta],
    pluginSettings: { order: [meta.id], disabled: [], trayLines: {} },
  })
  useModernLayoutStore.setState({
    ...EMPTY_MODERN_LAYOUT,
    hydrated: true,
    initialized: true,
    placedMetricIds: [id],
    pinnedMetricIds: [id],
    trayFocusProviderId: meta.id,
  })

  const first = renderHook(() => useModernDashboard(plugins(25), 25))
  await waitFor(() => expect(consoleError).toHaveBeenCalled())
  expect(useModernLayoutStore.getState().placedMetricIds).toEqual([id])
  expect(useAppPluginStore.getState().pluginSettings?.trayLines).toEqual({})
  first.unmount()

  vi.mocked(savePluginSettings).mockImplementation(async () => {})
  renderHook(() => useModernDashboard(plugins(25), 25))
  await waitFor(() => {
    expect(useAppPluginStore.getState().pluginSettings?.trayLines?.[meta.id]).toEqual(["Weekly"])
  })
  expect(useModernLayoutStore.getState().placedMetricIds).toEqual([])
  consoleError.mockRestore()
})
