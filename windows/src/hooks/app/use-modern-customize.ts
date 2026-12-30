import { useRef } from "react"
import {
  defaultCustomizationPins,
  defaultCustomizationSettings,
} from "@/lib/customization"
import { metricIdPrefix, parseMetricId } from "@/lib/metric-id"
import { buildMetricDescriptors } from "@/lib/metric-registry"
import { EMPTY_MODERN_LAYOUT } from "@/lib/modern-layout"
import type { PluginSettings } from "@/lib/settings"
import { useAppPluginStore } from "@/stores/app-plugin-store"
import { useModernLayoutStore } from "@/stores/modern-layout-store"

export type PluginCustomization = Partial<Pick<PluginSettings, "order" | "disabled" | "trayLines">>

type ApplyPluginCustomization = (changes: PluginCustomization) => void

const MAX_UNDO_STEPS = 30
const pluginState = useAppPluginStore.getState
const layoutState = useModernLayoutStore.getState

export function useModernCustomize(applyPluginCustomization: ApplyPluginCustomization) {
  const undoHistory = useRef<(() => void)[]>([])
  const apply = useRef(applyPluginCustomization)
  apply.current = applyPluginCustomization

  const record = (undo: () => void) => {
    undoHistory.current.push(undo)
    if (undoHistory.current.length > MAX_UNDO_STEPS) undoHistory.current.shift()
  }

  function setEnabled(ids: string[], enabled: boolean) {
    const settings = pluginState().pluginSettings
    if (!settings) return
    const before = new Set(settings.disabled)
    const changed = ids.filter((id) => before.has(id) === enabled)
    if (changed.length === 0) return
    const next = new Set(before)
    for (const id of changed) {
      if (enabled) next.delete(id)
      else next.add(id)
    }
    apply.current({ disabled: [...next] })
    record(() => {
      const current = pluginState().pluginSettings
      if (!current) return
      const restored = new Set(current.disabled)
      for (const id of changed) {
        if (!current.order.includes(id)) continue
        if (before.has(id)) restored.add(id)
        else restored.delete(id)
      }
      apply.current({ disabled: [...restored] })
    })
  }

  function reorder(order: string[], applyOrder: (ids: string[]) => void) {
    const before = pluginState().pluginSettings?.order
    if (!before) return
    applyOrder(order)
    record(() => {
      const current = pluginState().pluginSettings?.order ?? []
      const known = new Set(current)
      const restored = before.filter((id) => known.has(id))
      apply.current({ order: [...new Set([...restored, ...current])] })
    })
  }

  function setMetricPlaced(metricId: string, edit: () => void) {
    const providerId = parseMetricId(metricId)?.pluginId
    const before = providerId ? pluginState().pluginSettings?.trayLines?.[providerId] : undefined
    edit()
    if (providerId) record(() => {
      const current = pluginState().pluginSettings
      if (!current?.order.includes(providerId)) return
      const trayLines = { ...current.trayLines }
      if (before) trayLines[providerId] = before
      else delete trayLines[providerId]
      apply.current({ trayLines })
    })
  }

  function arrange(providerId: string, order: string[], onDemand: Record<string, boolean>) {
    const before = layoutState()
    const prefix = metricIdPrefix(providerId)
    before.setProviderArrangement(providerId, order, onDemand)
    record(() => {
      const current = layoutState()
      const metricOrderByProvider = { ...current.metricOrderByProvider }
      if (before.metricOrderByProvider[providerId]) {
        metricOrderByProvider[providerId] = before.metricOrderByProvider[providerId]
      } else {
        delete metricOrderByProvider[providerId]
      }
      const onDemandOverrides = Object.fromEntries(
        Object.entries(current.onDemandOverrides).filter(([id]) => !id.startsWith(prefix)),
      )
      for (const [id, value] of Object.entries(before.onDemandOverrides)) {
        if (id.startsWith(prefix)) onDemandOverrides[id] = value
      }
      useModernLayoutStore.setState({ metricOrderByProvider, onDemandOverrides })
      void current.persist().catch((error) => console.error("Failed to save modern layout:", error))
    })
  }

  function togglePin(id: string) {
    const { togglePin, pinnedMetricIds, trayFocusProviderId } = layoutState()
    if (!togglePin(id)) return
    record(() => {
      useModernLayoutStore.setState({ pinnedMetricIds, trayFocusProviderId, pinLimitNotice: null })
      void layoutState().persist().catch((error) => console.error("Failed to save modern layout:", error))
    })
  }

  function setTrayVisible(providerId: string, visible: boolean) {
    layoutState().setTrayProviderVisible(providerId, visible)
    record(() => layoutState().setTrayProviderVisible(providerId, !visible))
  }

  function resetProvider(providerId: string) {
    const { pluginSettings, pluginsMeta } = pluginState()
    if (!pluginSettings) return
    const beforeLayout = layoutState()
    const previousTrayLines = pluginSettings.trayLines?.[providerId]
    const prefix = metricIdPrefix(providerId)
    const trayLines = { ...pluginSettings.trayLines }
    delete trayLines[providerId]
    const defaults = buildMetricDescriptors(pluginsMeta, { ...pluginSettings, disabled: [] })
    const pins = defaultCustomizationPins(pluginSettings, defaults)
      .filter((id) => parseMetricId(id)?.pluginId === providerId)
    layoutState().resetProviderLayout(providerId, pins)
    apply.current({ trayLines })
    record(() => {
      const currentSettings = pluginState().pluginSettings
      if (!currentSettings?.order.includes(providerId)) return
      const current = layoutState()
      const metricOrderByProvider = { ...current.metricOrderByProvider }
      if (beforeLayout.metricOrderByProvider[providerId]) {
        metricOrderByProvider[providerId] = beforeLayout.metricOrderByProvider[providerId]
      } else {
        delete metricOrderByProvider[providerId]
      }
      const onDemandOverrides = {
        ...Object.fromEntries(Object.entries(current.onDemandOverrides).filter(([id]) => !id.startsWith(prefix))),
        ...Object.fromEntries(Object.entries(beforeLayout.onDemandOverrides).filter(([id]) => id.startsWith(prefix))),
      }
      const otherPins = current.pinnedMetricIds.filter((id) => !id.startsWith(prefix))
      const existingPins = new Set(otherPins)
      const previousPinOrder = beforeLayout.pinnedMetricIds.filter((id) => id.startsWith(prefix) || existingPins.has(id))
      const pinnedMetricIds = [...new Set([...previousPinOrder, ...otherPins])]
      useModernLayoutStore.setState({ metricOrderByProvider, onDemandOverrides, pinnedMetricIds, pinLimitNotice: null })
      void current.persist().catch((error) => console.error("Failed to save modern layout:", error))

      const restoredTrayLines = { ...currentSettings.trayLines }
      if (previousTrayLines) restoredTrayLines[providerId] = previousTrayLines
      else delete restoredTrayLines[providerId]
      apply.current({ trayLines: restoredTrayLines })
    })
  }

  function resetAll() {
    const { pluginSettings, pluginsMeta } = pluginState()
    if (!pluginSettings) return
    undoHistory.current = []
    const defaults = defaultCustomizationSettings(pluginSettings, pluginsMeta.map((plugin) => plugin.id))
    const descriptors = buildMetricDescriptors(pluginsMeta, { ...defaults, disabled: [] })
    layoutState().setFromPersisted({
      ...EMPTY_MODERN_LAYOUT,
      initialized: true,
      pinnedMetricIds: defaultCustomizationPins(defaults, descriptors),
    })
    void layoutState().persist().catch((error) => console.error("Failed to save modern layout:", error))
    apply.current({ order: defaults.order, disabled: defaults.disabled, trayLines: defaults.trayLines })
  }

  return {
    setEnabled, reorder, setMetricPlaced, arrange, togglePin, setTrayVisible, resetProvider, resetAll,
    undo: () => undoHistory.current.pop()?.(),
  }
}
