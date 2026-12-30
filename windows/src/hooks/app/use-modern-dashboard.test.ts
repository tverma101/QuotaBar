import { act, renderHook } from "@testing-library/react"
import { afterEach, expect, it, vi } from "vitest"
import type { DisplayPluginState } from "@/hooks/app/use-app-plugin-views"
import { useModernDashboard } from "@/hooks/app/use-modern-dashboard"
import { runPluginSettingsOperation } from "@/lib/plugin-settings-operation"
import { metricId } from "@/lib/metric-id"
import { EMPTY_MODERN_LAYOUT } from "@/lib/modern-layout"
import type { PluginMeta } from "@/lib/plugin-types"
import * as widgetData from "@/lib/widget-data"
import { useAppPluginStore } from "@/stores/app-plugin-store"
import { useModernLayoutStore } from "@/stores/modern-layout-store"

// Exercise the actual serialized JS settings path against synthetic storage.
const persisted = new Map<string, unknown>()
vi.mock("@tauri-apps/plugin-store", () => ({
  LazyStore: class {
    async get(key: string) { return persisted.get(key) }
    async set(key: string, value: unknown) { persisted.set(key, value) }
    async delete(key: string) { persisted.delete(key) }
    async save() {}
  },
}))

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
  persisted.clear()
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

it("keeps new dashboards on current metric defaults when a provider reports another line", async () => {
  useAppPluginStore.setState({
    pluginsMeta: [meta],
    pluginSettings: { order: [meta.id], disabled: [], trayLines: {} },
  })
  useModernLayoutStore.setState({ ...EMPTY_MODERN_LAYOUT, hydrated: true })
  const first = plugins(25)
  const { result, rerender } = renderHook(
    ({ displayPlugins }) => useModernDashboard(displayPlugins, 1),
    { initialProps: { displayPlugins: first } },
  )
  expect(result.current.placedMetricIds).toEqual([metricId(meta.id, "Weekly")])
  expect(useModernLayoutStore.getState().initialized).toBe(true)
  const expanded = plugins(75)
  expanded[0].data!.lines.push({
    type: "progress", label: "Monthly", used: 10, limit: 100, format: { kind: "percent" },
  })
  rerender({ displayPlugins: expanded })
  await act(async () => { await runPluginSettingsOperation(async () => {}) })

  expect(result.current.placedMetricIds).toEqual([
    metricId(meta.id, "Weekly"), metricId(meta.id, "Monthly"),
  ])
  expect(useAppPluginStore.getState().pluginSettings?.trayLines).toEqual({})
  expect(useModernLayoutStore.getState().placedMetricIds).toEqual([])
  await useModernLayoutStore.getState().persist()
  expect(persisted.get("modernLayout")).toMatchObject({ initialized: true, placedMetricIds: [] })
  expect(persisted.has("plugins")).toBe(false)
})

it("still imports a genuine persisted legacy dashboard selection", async () => {
  useAppPluginStore.setState({
    pluginsMeta: [meta],
    pluginSettings: { order: [meta.id], disabled: [], trayLines: {} },
  })
  useModernLayoutStore.setState({
    ...EMPTY_MODERN_LAYOUT, hydrated: true, initialized: true,
    placedMetricIds: [metricId(meta.id, "Weekly")],
  })
  const expanded = plugins(75)
  expanded[0].data!.lines.push({
    type: "progress", label: "Monthly", used: 10, limit: 100, format: { kind: "percent" },
  })
  const { result } = renderHook(() => useModernDashboard(expanded, 1))
  await act(async () => { await runPluginSettingsOperation(async () => {}) })

  expect(result.current.placedMetricIds).toEqual([metricId(meta.id, "Weekly")])
  expect(useAppPluginStore.getState().pluginSettings?.trayLines).toEqual({ [meta.id]: ["Weekly"] })
  expect(useModernLayoutStore.getState().placedMetricIds).toEqual([])
})

it("keeps a pin on a live-only meter until its provider answers", () => {
  const id = metricId(meta.id, "Live only")
  useAppPluginStore.setState({
    pluginsMeta: [meta],
    pluginSettings: { order: [meta.id], disabled: [] },
  })
  useModernLayoutStore.setState({
    ...EMPTY_MODERN_LAYOUT,
    hydrated: true,
    initialized: true,
    pinnedMetricIds: [id],
  })
  const waiting = [{ ...plugins(0)[0], data: null }]
  const { rerender } = renderHook(({ list }) => useModernDashboard(list, null), {
    initialProps: { list: waiting as DisplayPluginState[] },
  })
  expect(useModernLayoutStore.getState().pinnedMetricIds).toEqual([id])
  rerender({ list: plugins(10) })
  expect(useModernLayoutStore.getState().pinnedMetricIds).toEqual([])
})
