import { act, renderHook, waitFor } from "@testing-library/react"
import { afterEach, expect, it, vi } from "vitest"
import type { DisplayPluginState } from "@/hooks/app/use-app-plugin-views"
import { useModernDashboard } from "@/hooks/app/use-modern-dashboard"
import { metricId } from "@/lib/metric-id"
import { EMPTY_MODERN_LAYOUT } from "@/lib/modern-layout"
import { useModernCustomize } from "@/hooks/app/use-modern-customize"
import { useSettingsPluginActions } from "@/hooks/app/use-settings-plugin-actions"
import { runPluginSettingsOperation } from "@/lib/plugin-settings-operation"
import { loadPluginSettings, loadModernLayout, saveModernLayout, type PluginSettings } from "@/lib/settings"
import type { PluginMeta } from "@/lib/plugin-types"
import * as widgetData from "@/lib/widget-data"
import { useAppPluginStore } from "@/stores/app-plugin-store"
import { hydrateModernLayoutStore, useModernLayoutStore } from "@/stores/modern-layout-store"

// Exercise the application migration and reset hooks against a disposable settings store.
const { storeState, saveMock } = vi.hoisted(() => ({
  storeState: new Map<string, unknown>(),
  saveMock: vi.fn(),
}))
vi.mock("@tauri-apps/api/core", () => ({ invoke: vi.fn(), isTauri: () => false }))
vi.mock("@tauri-apps/plugin-store", () => ({
  LazyStore: class {
    async get(key: string) { return storeState.get(key) }
    async set(key: string, value: unknown) { storeState.set(key, value) }
    async delete(key: string) { storeState.delete(key) }
    async save() { await saveMock() }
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
  storeState.clear()
  saveMock.mockReset()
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
  expect(storeState.get("modernLayout")).toMatchObject({ initialized: true, placedMetricIds: [] })
  expect(storeState.has("plugins")).toBe(false)
})

it("still imports a genuine persisted legacy dashboard selection", async () => {
  storeState.set("plugins", { order: [meta.id], disabled: [], trayLines: {} })
  storeState.set("modernLayout", {
    ...EMPTY_MODERN_LAYOUT, initialized: true, placedMetricIds: [metricId(meta.id, "Weekly")],
  })
  const loaded = await loadPluginSettings()
  await hydrateModernLayoutStore()
  useAppPluginStore.setState({ pluginsMeta: [meta], pluginSettings: loaded })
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

it("preserves a pin on a live-only meter across transient refreshes", () => {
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
  // Dormant/live-only pins survive refreshes when a provider omits them temporarily.
  expect(useModernLayoutStore.getState().pinnedMetricIds).toEqual([id])
})

it("consumes legacy placement on migration retry before a later provider reset", async () => {
  const id = metricId(meta.id, "Weekly")
  storeState.set("plugins", { order: [meta.id], disabled: [], trayLines: {} })
  storeState.set("modernLayout", {
    ...EMPTY_MODERN_LAYOUT, initialized: true, placedMetricIds: [id],
    metricOrderByProvider: { [meta.id]: [id] },
  })
  saveMock.mockRejectedValueOnce(new Error("disk unavailable"))
  const loaded = await loadPluginSettings()
  expect((storeState.get("modernLayout") as typeof EMPTY_MODERN_LAYOUT).placedMetricIds).toEqual([id])
  await hydrateModernLayoutStore()
  useAppPluginStore.setState({ pluginsMeta: [meta], pluginSettings: loaded })
  const { result } = renderHook(() => {
    useModernDashboard(plugins(25), null)
    const actions = useSettingsPluginActions({
      pluginSettings: useAppPluginStore.getState().pluginSettings,
      pluginsMeta: [meta], setPluginSettings: useAppPluginStore.getState().setPluginSettings,
      setLoadingForPlugins: vi.fn(), setErrorForPlugins: vi.fn(),
      startBatch: vi.fn().mockResolvedValue([]), scheduleTrayIconUpdate: vi.fn(),
    })
    return useModernCustomize(actions.applyPluginCustomization)
  })
  await waitFor(() => expect((storeState.get("plugins") as PluginSettings).trayLines).toEqual({ [meta.id]: ["Weekly"] }))
  await act(async () => { await runPluginSettingsOperation(() => {}) })

  await act(async () => {
    result.current.resetProvider(meta.id)
    await runPluginSettingsOperation(() => {})
  })
  await act(async () => { await runPluginSettingsOperation(() => {}) })
  expect(useAppPluginStore.getState().pluginSettings?.trayLines).toEqual({})
  expect(useModernLayoutStore.getState().placedMetricIds).toEqual([])
  expect((await loadModernLayout()).placedMetricIds).toEqual([])
  expect((await loadPluginSettings()).trayLines).toEqual({})
})
