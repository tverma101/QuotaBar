import { renderHook } from "@testing-library/react"
import { afterEach, expect, it, vi } from "vitest"
import type { DisplayPluginState } from "@/hooks/app/use-app-plugin-views"
import { useModernDashboard } from "@/hooks/app/use-modern-dashboard"
import { metricId } from "@/lib/metric-id"
import type { PluginMeta } from "@/lib/plugin-types"
import * as widgetData from "@/lib/widget-data"
import { useAppPluginStore } from "@/stores/app-plugin-store"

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
  vi.restoreAllMocks()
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
