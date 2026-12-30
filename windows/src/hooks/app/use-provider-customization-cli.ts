import { useEffect, useRef } from "react"
import { invoke } from "@tauri-apps/api/core"
import { listen } from "@tauri-apps/api/event"
import type { PluginCustomization } from "@/hooks/app/use-modern-customize"
import { isMetricOnDemand } from "@/lib/metric-display"
import { buildMetricDescriptors, type MetricDescriptor } from "@/lib/metric-registry"
import { applyDashboardMetricToggle } from "@/lib/modern-layout"
import { getProviderDisplayName, loadTokenSpeedModelLimit, TOKEN_SPEED_MODEL_LIMITS } from "@/lib/settings"
import { useGenerationSpeedStore } from "@/stores/generation-speed-store"
import { useAppPluginStore } from "@/stores/app-plugin-store"
import { useModernLayoutStore } from "@/stores/modern-layout-store"

const schema = "quotabar.customize.v1"

type Request = { action: string; id?: string; value?: string }
type Job = { id: string; request: Request }
type Apply = (changes: PluginCustomization) => Promise<void> | undefined

export async function applyProviderCustomization(request: Request, apply: Apply, states?: Parameters<typeof buildMetricDescriptors>[2]) {
  const { pluginsMeta, pluginSettings } = useAppPluginStore.getState()
  if (!pluginSettings) throw new Error("QuotaBar is opening. Try again in a moment.")
  // Retired base ID remains an alias for old CLI clients, but never remap an extra account.
  if (pluginsMeta.some(p => p.id === "antigravity") && !pluginsMeta.some(p => p.id === "antigravity-cli")) {
    if (request.id === "antigravity-cli" && request.action !== "metric") {
      request = { ...request, id:"antigravity" }
    } else if (request.action === "metric" && request.id?.startsWith("antigravity-cli::")) {
      request = { ...request, id: "antigravity" + request.id.slice("antigravity-cli".length) }
    }
  }
  const descriptors = buildMetricDescriptors(pluginsMeta, { ...pluginSettings, disabled: [] }, states)
  const currentLayout = useModernLayoutStore.getState
  const describe = (id: string, includeMetrics: boolean) => {
    const settings = useAppPluginStore.getState().pluginSettings ?? pluginSettings
    const layout = currentLayout()
    const labels = settings.trayLines?.[id]
    const metrics = includeMetrics ? descriptors.filter(metric => metric.pluginId === id).map(metric => ({
      id: metric.id,
      title: metric.lineLabel,
      visible: !labels?.length || labels.includes(metric.lineLabel),
      onDemand: isMetricOnDemand(metric.id, settings.providerInstances?.[id]?.baseProviderId ?? id,
        metric.lineLabel, layout.onDemandOverrides),
      pinned: layout.pinnedMetricIds.includes(metric.id),
      pinnable: metric.bounded,
    })) : undefined
    return { id, name: getProviderDisplayName(id, settings, pluginsMeta), enabled: !settings.disabled.includes(id),
      menuBarVisible: !layout.hiddenTrayProviderIds?.includes(id), metrics }
  }
  if (request.action === "list") return pluginSettings.order.map(id => describe(id, false))
  let metric: MetricDescriptor | undefined
  if (request.action === "metric") {
    metric = descriptors.find(item => item.id === request.id)
    if (!metric) throw new Error("Unknown metric ID.")
  }
  const id = metric?.pluginId ?? request.id
  if (!id || !pluginSettings.order.includes(id)) throw new Error("Unknown provider ID. Run 'quotabar-cli customize list'.")
  const layout = currentLayout()
  switch (request.action) {
    case "show": break
    case "enable":
    case "disable": {
      const disabled = new Set(pluginSettings.disabled)
      if (request.action === "enable") disabled.delete(id)
      else disabled.add(id)
      if (disabled.size !== pluginSettings.disabled.length) await apply({ disabled: Array.from(disabled) })
      break
    }
    case "menu-bar":
      layout.setTrayProviderVisible(id, request.value === "show")
      await currentLayout().persist()
      break
    case "metric": {
      if (!metric) throw new Error("Unknown metric ID.")
      switch (request.value) {
        case "show":
        case "hide": {
          const labels = descriptors.filter(item => item.pluginId === id).map(item => item.lineLabel)
          const next = applyDashboardMetricToggle(pluginSettings, id, metric.lineLabel, request.value === "show", labels)
          await apply({ trayLines: next.trayLines })
          break
        }
        case "always":
        case "on-demand":
          layout.setMetricOnDemand(metric.id, request.value === "on-demand")
          await currentLayout().persist()
          break
        case "pin":
        case "unpin":
          if (request.value === "pin" && !metric.bounded) throw new Error("This metric cannot be pinned.")
          if (layout.pinnedMetricIds.includes(metric.id) !== (request.value === "pin")) {
            if (!layout.togglePin(metric.id)) throw new Error("Pin limit reached.")
            await currentLayout().persist()
          }
          break
        default: throw new Error("Unknown metric action.")
      }
      break
    }
    default: throw new Error("Unknown provider action.")
  }
  return [describe(id, true)]
}

const modelLimitId = "token-speed-model-limit"

export async function applyDesktopSettings(request: Request) {
  if (request.action !== "settings-list" && request.id !== modelLimitId) throw new Error("Unknown setting ID.")
  let value
  switch (request.action) {
    case "settings-list":
    case "settings-get":
      value = await loadTokenSpeedModelLimit()
      break
    case "settings-set": {
      const limit = TOKEN_SPEED_MODEL_LIMITS.find((item) => String(item) === request.value)
      if (limit === undefined) throw new Error("Choose 3, 4, 5, 10 or 20 model rows.")
      await useGenerationSpeedStore.getState().setModelLimit(limit)
      value = limit
      break
    }
    default: throw new Error("Unknown settings action.")
  }
  return [{ id: modelLimitId, title: "Token Speed Model Limit", value: String(value), choices: TOKEN_SPEED_MODEL_LIMITS.map(String) }]
}

export function useProviderCustomizationCLI(ready: boolean, apply: Apply, trayChanged: () => void, states: Parameters<typeof buildMetricDescriptors>[2]) {
  const handlers = useRef({ apply, trayChanged, states })
  handlers.current = { apply, trayChanged, states }
  useEffect(() => {
    if (!ready) return
    let cancelled = false
    let stop: (() => void) | undefined
    let pending = Promise.resolve()
    const drain = () => {
      pending = pending.then(async () => {
        if (cancelled) return
        const jobs = await invoke<Job[]>("take_provider_customization")
        for (const job of jobs) {
          let response: object
          try {
            if (job.request.action.startsWith("settings-")) {
              response = { schema, settings: await applyDesktopSettings(job.request) }
            } else {
              const providers = await applyProviderCustomization(job.request, handlers.current.apply, handlers.current.states)
              if (!["list", "show"].includes(job.request.action)) handlers.current.trayChanged()
              response = { schema, providers }
            }
          } catch (error) {
            response = { schema, error: error instanceof Error ? error.message : String(error) }
          }
          await invoke("reply_provider_customization", { id: job.id, response }).catch(error => {
            console.warn("Could not return the CLI customization response", error)
          })
        }
      }).catch(error => console.warn("Could not read CLI customization requests", error))
    }
    void listen("provider-customization:pending", drain).then(unlisten => {
      if (cancelled) unlisten()
      else { stop = unlisten; drain() }
    }).catch(error => console.warn("Could not listen for CLI customization requests", error))
    return () => { cancelled = true; stop?.() }
  }, [ready])
}
