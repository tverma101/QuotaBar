import { parseMetricId } from "@/lib/metric-id"
import { normalizeModernLayout, type ModernLayoutState } from "@/lib/modern-layout"
import { runPluginSettingsOperation } from "@/lib/plugin-settings-operation"
import { exportProfilePreferences, parseProfile, previewProfilePreferences, PROFILE_SCHEMA, type PortableProfile } from "@/lib/portable-profile"
import { loadSavedLayouts, saveProfileSettings, saveSavedLayouts, type PluginSettings } from "@/lib/settings"
import { useAppPluginStore } from "@/stores/app-plugin-store"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"
import { useModernLayoutStore } from "@/stores/modern-layout-store"
import { useUsagePresentationStore } from "@/stores/usage-presentation-store"

const MAX_LAYOUTS = 8
type Snapshot = {
  profile: PortableProfile
  glass: boolean
  plugins: Pick<PluginSettings, "order" | "disabled" | "trayLines">
  layout: ModernLayoutState
}
export type SavedLayout = { id: string; name: string; snapshot: Snapshot }
export type SavedLayoutLibrary = { entries: SavedLayout[]; previous?: Snapshot }
type Review = { id: string | null; saved: Snapshot; matched: string[]; providers: number; skipped: number }

function object(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error("Couldn’t read your saved layouts.")
  return value as Record<string, unknown>
}

function strings(value: unknown): string[] {
  if (!Array.isArray(value) || value.some(item => typeof item !== "string")) throw new Error("A saved layout is invalid.")
  return [...new Set(value)]
}

function readSnapshot(raw: unknown): Snapshot {
  const value = object(raw)
  const plugins = object(value.plugins)
  return {
    profile: parseProfile(JSON.stringify(value.profile)),
    glass: value.glass === true,
    plugins: {
      order: strings(plugins.order),
      disabled: strings(plugins.disabled),
      trayLines: Object.fromEntries(Object.entries(object(plugins.trayLines ?? {})).map(([id, rows]) => [id, strings(rows)])),
    },
    layout: normalizeModernLayout(value.layout),
  }
}

export async function listSavedLayouts(): Promise<SavedLayoutLibrary> {
  const stored = await loadSavedLayouts()
  if (stored === undefined) return { entries: [] }
  const value = object(stored)
  if (!Array.isArray(value.entries) || value.entries.length > MAX_LAYOUTS) throw new Error("Couldn’t read your saved layouts.")
  const entries = value.entries.map(raw => {
    const { id, name, snapshot } = object(raw)
    if (typeof id !== "string" || typeof name !== "string") throw new Error("A saved layout is invalid.")
    return { id, name, snapshot: readSnapshot(snapshot) }
  })
  return { entries, previous: value.previous === undefined ? undefined : readSnapshot(value.previous) }
}

function state() {
  const { pluginSettings: plugins } = useAppPluginStore.getState()
  const layout = useModernLayoutStore.getState()
  if (!plugins || !layout.hydrated) throw new Error("QuotaBar is opening. Try again in a moment.")
  return { plugins, layout, preferences: useAppPreferencesStore.getState(), usage: useUsagePresentationStore.getState() }
}

function snapshot(current: ReturnType<typeof state>): Snapshot {
  const { layout, plugins, preferences, usage } = current
  return {
    profile: { schema: PROFILE_SCHEMA, ...exportProfilePreferences(preferences, usage) },
    glass: preferences.themeMode === "glass",
    plugins: { order: plugins.order, disabled: plugins.disabled, trayLines: plugins.trayLines ?? {} },
    layout: {
      initialized: layout.initialized, placedMetricIds: [], providerOrder: layout.providerOrder,
      metricOrderByProvider: layout.metricOrderByProvider, pinnedMetricIds: layout.pinnedMetricIds,
      onDemandOverrides: layout.onDemandOverrides, hiddenTrayProviderIds: layout.hiddenTrayProviderIds,
      trayFocusProviderId: layout.trayFocusProviderId,
    },
  }
}

export function saveCurrentLayout(name: string): Promise<SavedLayoutLibrary> {
  return runPluginSettingsOperation(async () => {
    const library = await listSavedLayouts()
    const title = name.trim()
    if (!title || Array.from(title).length > 48) throw new Error("Use a name from 1 to 48 characters.")
    if (library.entries.some(entry => entry.name.toLocaleLowerCase() === title.toLocaleLowerCase())) {
      throw new Error("A saved layout already uses that name.")
    }
    if (library.entries.length >= MAX_LAYOUTS) throw new Error("Keep up to eight saved layouts.")
    library.entries.push({ id: crypto.randomUUID(), name: title, snapshot: snapshot(state()) })
    await saveSavedLayouts(library)
    return library
  })
}

export function removeSavedLayout(id: string): Promise<SavedLayoutLibrary> {
  return runPluginSettingsOperation(async () => {
    const library = await listSavedLayouts()
    library.entries = library.entries.filter(entry => entry.id !== id)
    await saveSavedLayouts(library)
    return library
  })
}

function savedSnapshot(library: SavedLayoutLibrary, id: string | null) {
  const saved = id === null ? library.previous : library.entries.find(entry => entry.id === id)?.snapshot
  if (!saved) throw new Error("That saved layout is unavailable.")
  return saved
}

function review(current: ReturnType<typeof state>, library: SavedLayoutLibrary, id: string | null): Review {
  const saved = savedSnapshot(library, id)
  const active = new Set(current.plugins.order)
  const matched = saved.plugins.order.filter(provider => active.has(provider))
  return { id, saved, matched, providers: matched.length, skipped: saved.plugins.order.length - matched.length }
}

export async function reviewSavedLayout(id: string | null): Promise<Review> {
  const library = await listSavedLayouts()
  return review(state(), library, id)
}

export function applySavedLayout(reviewed: Review): Promise<SavedLayoutLibrary> {
  return runPluginSettingsOperation(async () => {
    const library = await listSavedLayouts()
    const current = state()
    const latest = review(current, library, reviewed.id)
    if (latest.matched.join("\0") !== reviewed.matched.join("\0") || JSON.stringify(latest.saved) !== JSON.stringify(reviewed.saved)) {
      throw new Error("Available choices changed. Review this layout again.")
    }
    const saved = latest.saved
    const listed = latest.matched
    const affected = new Set(listed)
    const pluginOrder = [...listed, ...current.plugins.order.filter(id => !affected.has(id))]
    const trayLines = { ...current.plugins.trayLines }
    for (const id of listed) {
      const lines = saved.plugins.trayLines?.[id]
      if (lines) trayLines[id] = lines
      else delete trayLines[id]
    }
    const plugins = {
      ...current.plugins, order: pluginOrder, trayLines,
      disabled: [...current.plugins.disabled.filter(id => !affected.has(id)), ...saved.plugins.disabled.filter(id => affected.has(id))],
    }
    const belongs = (id: string) => affected.has(parseMetricId(id)?.pluginId ?? "")
    const mergeMetrics = (before: string[], after: string[]) => [...after.filter(belongs), ...before.filter(id => !belongs(id))]
    const mergeValues = <T>(before: Record<string, T>, after: Record<string, T>, match: (id: string) => boolean) =>
      Object.fromEntries([...Object.entries(before).filter(([id]) => !match(id)), ...Object.entries(after).filter(([id]) => match(id))])
    const layout = {
      initialized: current.layout.initialized, placedMetricIds: current.layout.placedMetricIds, providerOrder: pluginOrder,
      metricOrderByProvider: mergeValues(current.layout.metricOrderByProvider, saved.layout.metricOrderByProvider, id => affected.has(id)),
      onDemandOverrides: mergeValues(current.layout.onDemandOverrides, saved.layout.onDemandOverrides, belongs),
      pinnedMetricIds: mergeMetrics(current.layout.pinnedMetricIds, saved.layout.pinnedMetricIds),
      hiddenTrayProviderIds: [...(current.layout.hiddenTrayProviderIds ?? []).filter(id => !affected.has(id)),
        ...(saved.layout.hiddenTrayProviderIds ?? []).filter(id => affected.has(id))],
      suppressCodexTray: current.layout.suppressCodexTray,
      trayFocusProviderId: saved.layout.trayFocusProviderId && affected.has(saved.layout.trayFocusProviderId)
        ? saved.layout.trayFocusProviderId : current.layout.trayFocusProviderId,
    } satisfies ModernLayoutState
    const changes = previewProfilePreferences(saved.profile, current.preferences, current.usage)
    if (saved.glass) changes.preferences.themeMode = "glass"
    library.previous = snapshot(current)
    await saveProfileSettings(changes.preferences, changes.usage, plugins, layout, library)
    useModernLayoutStore.getState().setFromPersisted(layout)
    useAppPluginStore.getState().setPluginSettings(plugins)
    useAppPreferencesStore.setState(changes.preferences)
    useUsagePresentationStore.setState(changes.usage)
    return library
  })
}
