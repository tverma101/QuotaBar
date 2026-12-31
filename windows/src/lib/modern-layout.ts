import { metricId, metricIdPrefix, migrateMetricId, parseMetricId } from "@/lib/metric-id"
import type { PluginSettings } from "@/lib/settings"
import type { MetricDescriptor } from "@/lib/metric-registry"
import { isMetricOnDemand } from "@/lib/metric-display"
import {
  SHARED_MAX_PINS_PER_PROVIDER,
  sharedDefaultPinnedMetricIds,
} from "@/lib/customization-client"
import { migrateAntigravityLineLabel } from "@/lib/antigravity-label-migration"
import { migrateCursorLineLabel } from "@/lib/cursor-label-migration"

export const MAX_PINS_PER_PROVIDER = SHARED_MAX_PINS_PER_PROVIDER

export type ModernLayoutState = {
  placedMetricIds: string[]
  providerOrder: string[]
  metricOrderByProvider: Record<string, string[]>
  pinnedMetricIds: string[]
  /** Which provider logo/readout to use for single-provider tray icon styles (Plugin, Pie, Logo). */
  trayFocusProviderId: string | null
  /** Customize overrides of the default Always Visible / On Demand split (true = On Demand). */
  onDemandOverrides: Record<string, boolean>
  /** Dashboard provider cards currently expanded past the More caret (persisted across restarts). */
  expandedProviderIds?: string[]
  hiddenTrayProviderIds?: string[]
  suppressCodexTray?: boolean
  initialized: boolean
}

export const EMPTY_MODERN_LAYOUT: ModernLayoutState = {
  placedMetricIds: [],
  providerOrder: [],
  metricOrderByProvider: {},
  pinnedMetricIds: [],
  trayFocusProviderId: null,
  onDemandOverrides: {},
  expandedProviderIds: [],
  hiddenTrayProviderIds: [],
  suppressCodexTray: false,
  initialized: false,
}

export const DEFAULT_PINNED_METRIC_IDS: string[] = sharedDefaultPinnedMetricIds()

export function countPinsForProvider(pinnedIds: string[], pluginId: string): number {
  let count = 0
  const prefix = metricIdPrefix(pluginId)
  for (const id of pinnedIds) {
    if (migrateMetricId(id).startsWith(prefix)) count += 1
  }
  return count
}

export function canPinMetric(pinnedIds: string[], metricIdValue: string): boolean {
  const parsed = parseMetricId(metricIdValue)
  if (!parsed) return false
  const normalized = migrateMetricId(metricIdValue)
  if (pinnedIds.some((id) => migrateMetricId(id) === normalized)) return true
  return countPinsForProvider(pinnedIds, parsed.pluginId) < MAX_PINS_PER_PROVIDER
}

/**
 * Deduplicate and enforce `MAX_PINS_PER_PROVIDER` across every provider in `pinnedIds`.
 * When `metricOrderByProvider` / `onDemandOverrides` are supplied, over-cap pins for a provider
 * are trimmed in strip order (Always Visible in metric order first, then On Demand in metric order)
 * while dormant providers keep their saved order capped at `MAX_PINS_PER_PROVIDER`.
 */
export function normalizePinnedMetricIds(
  pinnedIds: readonly string[],
  options?: {
    metricOrderByProvider?: Record<string, string[]>
    onDemandOverrides?: Record<string, boolean>
    baseProviderFor?: (pluginId: string) => string
  },
): string[] {
  const unique: string[] = []
  const seen = new Set<string>()
  for (const raw of pinnedIds) {
    const normalized = migrateMetricId(raw)
    if (!parseMetricId(normalized) || seen.has(normalized)) continue
    seen.add(normalized)
    unique.push(normalized)
  }

  const byProvider = new Map<string, string[]>()
  for (const id of unique) {
    const parsed = parseMetricId(id)
    if (!parsed) continue
    const list = byProvider.get(parsed.pluginId) ?? []
    list.push(id)
    byProvider.set(parsed.pluginId, list)
  }

  const allowed = new Set<string>()
  for (const [pluginId, ids] of byProvider) {
    if (ids.length <= MAX_PINS_PER_PROVIDER) {
      for (const id of ids) allowed.add(id)
      continue
    }
    const order = options?.metricOrderByProvider?.[pluginId]
    const overrides = options?.onDemandOverrides
    if (order?.length || overrides) {
      const rank = new Map((order ?? []).map((id, idx) => [id, idx]))
      const baseId = options?.baseProviderFor?.(pluginId)
        ?? (pluginId.includes(":") ? pluginId.slice(0, pluginId.indexOf(":")) : pluginId)
      const sorted = [...ids].sort((a, b) => {
        const parsedA = parseMetricId(a)
        const parsedB = parseMetricId(b)
        const onDemandA = parsedA && overrides ? Number(isMetricOnDemand(a, baseId, parsedA.lineLabel, overrides)) : 0
        const onDemandB = parsedB && overrides ? Number(isMetricOnDemand(b, baseId, parsedB.lineLabel, overrides)) : 0
        if (onDemandA !== onDemandB) return onDemandA - onDemandB
        const rankA = rank.get(a) ?? Number.MAX_SAFE_INTEGER
        const rankB = rank.get(b) ?? Number.MAX_SAFE_INTEGER
        return rankA - rankB
      })
      for (const id of sorted.slice(0, MAX_PINS_PER_PROVIDER)) allowed.add(id)
    } else {
      for (const id of ids.slice(0, MAX_PINS_PER_PROVIDER)) allowed.add(id)
    }
  }

  return unique.filter((id) => allowed.has(id))
}

export function normalizeModernLayout(raw: unknown): ModernLayoutState {
  if (!raw || typeof raw !== "object") return { ...EMPTY_MODERN_LAYOUT }
  const o = raw as Record<string, unknown>
  const strArray = (v: unknown): string[] =>
    Array.isArray(v) ? v.filter((x): x is string => typeof x === "string") : []
  const migrateStoredMetricId = (id: string): string => {
    const normalized = migrateMetricId(id)
    const parsed = parseMetricId(normalized)
    if (!parsed) return normalized
    return metricId(
      parsed.pluginId,
      migrateCursorLineLabel(
        parsed.pluginId,
        migrateAntigravityLineLabel(parsed.pluginId, parsed.lineLabel),
      ),
    )
  }
  const metricIdArray = (v: unknown): string[] => strArray(v).map(migrateStoredMetricId)
  const metricOrder: Record<string, string[]> = {}
  if (o.metricOrderByProvider && typeof o.metricOrderByProvider === "object") {
    for (const [k, v] of Object.entries(o.metricOrderByProvider as Record<string, unknown>)) {
      metricOrder[k] = metricIdArray(v)
    }
  }
  const onDemandOverrides: Record<string, boolean> = {}
  if (o.onDemandOverrides && typeof o.onDemandOverrides === "object") {
    for (const [k, v] of Object.entries(o.onDemandOverrides as Record<string, unknown>)) {
      if (typeof v === "boolean") onDemandOverrides[migrateStoredMetricId(k)] = v
    }
  }
  const rawPins = metricIdArray(o.pinnedMetricIds)
  return {
    placedMetricIds: metricIdArray(o.placedMetricIds),
    providerOrder: strArray(o.providerOrder),
    metricOrderByProvider: metricOrder,
    pinnedMetricIds: normalizePinnedMetricIds(rawPins, {
      metricOrderByProvider: metricOrder,
      onDemandOverrides,
    }),
    trayFocusProviderId:
      typeof o.trayFocusProviderId === "string" ? o.trayFocusProviderId : null,
    onDemandOverrides,
    expandedProviderIds: [...new Set(strArray(o.expandedProviderIds))],
    hiddenTrayProviderIds: strArray(o.hiddenTrayProviderIds),
    suppressCodexTray: o.suppressCodexTray === true,
    initialized: o.initialized === true,
  }
}

/** Convert the retired base CLI card's placement to the combined provider. The caller
 * retains the original layout separately; never reassign an additional account's metrics. */
export function migrateCombinedAntigravityLayout(state: ModernLayoutState, preferLegacy = false): ModernLayoutState {
  const legacy = "antigravity-cli", canonical = "antigravity"
  const id = (value: string) => value === legacy ? canonical : value
  const retiredExtra = (value: string) => value.startsWith(`${legacy}:`) || value.startsWith(`${canonical}:`)
  const isLegacy = (value: string) => value === legacy || retiredExtra(value)
  const retiredMetric = (value: string) => retiredExtra(parseMetricId(value)?.pluginId ?? "")
  const metric = (value: string) => {
    const parsed = parseMetricId(value)
    return parsed?.pluginId === legacy ? metricId(canonical, parsed.lineLabel) : value
  }
  const unique = (values: string[]) => [...new Set(values)]
  const hasLegacy = state.providerOrder.some(isLegacy) || isLegacy(state.trayFocusProviderId ?? "")
    || state.hiddenTrayProviderIds?.some(isLegacy) || Object.keys(state.metricOrderByProvider).some(isLegacy)
    || [...state.placedMetricIds, ...state.pinnedMetricIds, ...Object.keys(state.onDemandOverrides)]
       .some(value => isLegacy(parseMetricId(value)?.pluginId ?? ""))
  if (!hasLegacy) return state
  const metricOrderByProvider = { ...state.metricOrderByProvider }
  for (const providerId of Object.keys(metricOrderByProvider)) {
    if (retiredExtra(providerId)) delete metricOrderByProvider[providerId]
  }
  if (metricOrderByProvider[legacy]) {
    const appMetrics = metricOrderByProvider[canonical] ?? []
    const cliMetrics = metricOrderByProvider[legacy].map(metric)
    metricOrderByProvider[canonical] = unique(preferLegacy ? [...cliMetrics, ...appMetrics] : [...appMetrics, ...cliMetrics])
    delete metricOrderByProvider[legacy]
  }
  const onDemandOverrides: Record<string, boolean> = {}
  for (const [key, value] of Object.entries(state.onDemandOverrides)) {
    if (retiredMetric(key)) continue
    const mapped = metric(key)
    if (!(mapped in onDemandOverrides) || (preferLegacy ? key !== mapped : key === mapped)) onDemandOverrides[mapped] = value
  }
  const pinnedMetricIds: string[] = []
  const activePins = state.pinnedMetricIds.filter(value => !retiredMetric(value)
    && (!preferLegacy || parseMetricId(value)?.pluginId !== canonical))
  for (const pinned of unique(activePins.map(metric))) {
    if (canPinMetric(pinnedMetricIds, pinned)) pinnedMetricIds.push(pinned)
  }
  const hidden = (state.hiddenTrayProviderIds ?? []).filter(value => !retiredExtra(value))
  // An explicit existing app choice wins if both cards were placed; otherwise
  // carry the CLI choice over. In either case, the original layout is retained.
  const hiddenTrayProviderIds = preferLegacy
    ? unique([...hidden.filter(value => value !== legacy && value !== canonical), ...(hidden.includes(legacy) ? [canonical] : [])])
    : state.providerOrder.includes(canonical)
      ? hidden.filter(value => value !== legacy)
      : unique(hidden.map(id))
  return {
    ...state,
    placedMetricIds: unique(state.placedMetricIds.filter(value => !retiredMetric(value)).map(metric)),
    providerOrder: unique(state.providerOrder.filter(value => !retiredExtra(value)
      && (!preferLegacy || value !== canonical || !state.providerOrder.includes(legacy))).map(id)),
    metricOrderByProvider,
    pinnedMetricIds,
    trayFocusProviderId: state.trayFocusProviderId && !retiredExtra(state.trayFocusProviderId) ? id(state.trayFocusProviderId) : null,
    onDemandOverrides,
    hiddenTrayProviderIds,
  }
}

/** Seed pinned metrics from legacy trayLines on first switch to Modern. */
export function pinnedIdsFromTrayLines(trayLines: Record<string, string[]> | undefined): string[] {
  if (!trayLines) return []
  const out: string[] = []
  for (const [pluginId, lines] of Object.entries(trayLines)) {
    if (!Array.isArray(lines) || lines[0] === "__NONE__") continue
    for (const label of lines) {
      if (label === "__NONE__") continue
      const id = metricId(pluginId, label)
      if (!canPinMetric(out, id)) continue
      out.push(id)
    }
  }
  return out
}

/**
 * Dashboard-visible metrics — matches Classic `ProviderDetailPage` `allowedLabels` logic:
 * - trayLines unset → all metrics for enabled providers
 * - `__NONE__` → none
 * - explicit list → those labels only
 */
export function placedIdsFromPluginSettings(
  pluginSettings: PluginSettings,
  descriptors: MetricDescriptor[],
): string[] {
  const disabled = new Set(pluginSettings.disabled)
  const byPlugin = new Map<string, MetricDescriptor[]>()
  for (const d of descriptors) {
    const list = byPlugin.get(d.pluginId) ?? []
    list.push(d)
    byPlugin.set(d.pluginId, list)
  }

  const out: string[] = []
  for (const instanceId of pluginSettings.order) {
    if (disabled.has(instanceId)) continue
    const items = byPlugin.get(instanceId)
    if (!items?.length) continue

    const raw = pluginSettings.trayLines?.[instanceId]
    if (raw == null || raw.length === 0) {
      out.push(...items.map((d) => d.id))
      continue
    }
    if (raw[0] === "__NONE__") continue
    for (const label of raw) {
      if (label === "__NONE__") continue
      const id = metricId(instanceId, label)
      if (items.some((d) => d.id === id)) out.push(id)
    }
  }
  return out
}

export function providerOrderFromPluginSettings(
  pluginSettings: PluginSettings,
  descriptors: MetricDescriptor[],
): string[] {
  const disabled = new Set(pluginSettings.disabled)
  const known = new Set(descriptors.map((d) => d.pluginId))
  const order: string[] = []
  for (const id of pluginSettings.order) {
    if (disabled.has(id) || !known.has(id)) continue
    if (!order.includes(id)) order.push(id)
  }
  for (const id of known) {
    if (!order.includes(id)) order.push(id)
  }
  return order
}

export function isDashboardMetricPlaced(
  metricIdValue: string,
  pluginSettings: PluginSettings,
  descriptors: MetricDescriptor[],
): boolean {
  return placedIdsFromPluginSettings(pluginSettings, descriptors).includes(metricIdValue)
}

function effectiveDashboardLabels(
  pluginSettings: PluginSettings,
  pluginId: string,
  allLabels: string[],
): string[] {
  const raw = pluginSettings.trayLines?.[pluginId]
  if (raw == null || raw.length === 0) return [...allLabels]
  if (raw[0] === "__NONE__") return []
  return raw.filter((l) => l !== "__NONE__")
}

function trayLinesAfterDashboardLabels(
  prev: Record<string, string[]>,
  pluginId: string,
  labels: string[],
  allLabels: string[],
): Record<string, string[]> {
  const next = { ...prev }
  if (labels.length === 0) {
    next[pluginId] = ["__NONE__"]
  } else if (
    labels.length === allLabels.length &&
    allLabels.every((l) => labels.includes(l))
  ) {
    delete next[pluginId]
  } else {
    next[pluginId] = labels
  }
  return next
}

/** Toggle one dashboard metric; keeps Classic provider detail + Modern Customize in sync. */
export function applyDashboardMetricToggle(
  pluginSettings: PluginSettings,
  pluginId: string,
  lineLabel: string,
  checked: boolean,
  allLabels: string[],
): PluginSettings {
  const current = effectiveDashboardLabels(pluginSettings, pluginId, allLabels)
  let next: string[]
  if (checked) {
    next = current.includes(lineLabel) ? current : [...current, lineLabel]
  } else {
    next = current.filter((l) => l !== lineLabel)
  }
  return {
    ...pluginSettings,
    trayLines: trayLinesAfterDashboardLabels(
      pluginSettings.trayLines ?? {},
      pluginId,
      next,
      allLabels,
    ),
  }
}

/** Show all / hide all metrics for a provider on the Modern dashboard (and Classic detail). */
export function applyProviderDashboardMetrics(
  pluginSettings: PluginSettings,
  pluginId: string,
  allLabels: string[],
  enabled: boolean,
): PluginSettings {
  const labels = enabled ? [...allLabels] : []
  return {
    ...pluginSettings,
    trayLines: trayLinesAfterDashboardLabels(
      pluginSettings.trayLines ?? {},
      pluginId,
      labels,
      allLabels,
    ),
  }
}

export function parseMetricPluginId(metricIdValue: string): string | null {
  return parseMetricId(metricIdValue)?.pluginId ?? null
}

/**
 * One-time bridge: users who customized Modern dashboard before tray-line sync
 * keep their placed metrics by writing them into shared trayLines.
 */
export function migrateModernPlacedToTrayLines(
  pluginSettings: PluginSettings,
  placedMetricIds: string[],
): PluginSettings {
  if (placedMetricIds.length === 0) return pluginSettings
  if (pluginSettings.trayLines && Object.keys(pluginSettings.trayLines).length > 0) {
    return pluginSettings
  }

  const byPlugin = new Map<string, string[]>()
  for (const id of placedMetricIds) {
    const parsed = parseMetricId(id)
    if (!parsed) continue
    const list = byPlugin.get(parsed.pluginId) ?? []
    if (!list.includes(parsed.lineLabel)) list.push(parsed.lineLabel)
    byPlugin.set(parsed.pluginId, list)
  }
  if (byPlugin.size === 0) return pluginSettings

  const trayLines = { ...(pluginSettings.trayLines ?? {}) }
  for (const [pluginId, labels] of byPlugin) {
    trayLines[pluginId] = labels
  }
  return { ...pluginSettings, trayLines }
}
