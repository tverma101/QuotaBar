import { parseMetricId } from "@/lib/metric-id"
import type { PluginMeta, PluginOutput } from "@/lib/plugin-types"
import { isProgressLine, resolveTrayProgressLines, type ProgressLine } from "@/lib/primary-progress-line"
import type { PluginSettings, UILayout } from "@/lib/settings"
import type { TraySnoozePreferences } from "@/lib/tray-snooze-preferences"

export function traySnoozeMeters({
  meta, data, settings, pinnedIds, layout, preferWeeklyLimit,
}: {
  meta: PluginMeta | null
  data: PluginOutput | null
  settings: PluginSettings
  pinnedIds: string[]
  layout: UILayout
  preferWeeklyLimit: boolean
}): ProgressLine[] {
  if (!meta || !data) return []
  if (layout === "modern") {
    const labels = new Set(pinnedIds.flatMap((id) => {
      const metric = parseMetricId(id)
      return metric?.pluginId === meta.id ? [metric.lineLabel] : []
    }))
    const pinned = data.lines.filter(isProgressLine).filter((line) => labels.has(line.label))
    if (pinned.length > 0) return pinned
  }
  return resolveTrayProgressLines({ meta, data, pluginSettings: settings, instanceId: meta.id, preferWeeklyLimit })
}

function resetTime(line: ProgressLine): number | null {
  const value = Date.parse(line.resetsAt ?? "")
  return Number.isFinite(value) ? value : null
}

export function nextSnoozeReset(lines: ProgressLine[], now: number): number | null {
  const resets = lines.map(resetTime).filter((reset): reset is number => reset !== null && reset > now)
  return resets.length ? Math.min(...resets) : null
}

export function traySnoozeStatus(
  preferences: TraySnoozePreferences, id: string, lines: ProgressLine[], now: number,
): { snoozed: boolean; wakesAt: number | null } {
  const until = Object.prototype.hasOwnProperty.call(preferences.manualUntil, id) ? preferences.manualUntil[id] : 0
  if (until > now) return { snoozed: true, wakesAt: until }
  if (!preferences.enabled || preferences.excluded.includes(id)) return { snoozed: false, wakesAt: null }

  let snoozed = false
  let wakesAt: number | null = null
  for (const line of lines) {
    const reset = resetTime(line)
    if (reset !== null && reset <= now) continue
    if (!Number.isFinite(line.used) || !Number.isFinite(line.limit) || line.limit <= 0) continue
    const remaining = line.limit - line.used
    const remainingPct = 100 * (remaining / line.limit)
    const rounded = line.format.kind === "percent" ? Math.round(remainingPct)
      : line.format.kind === "dollars" ? Math.round(remaining * 100) : Math.round(remaining)
    if (rounded <= 0 || remainingPct <= preferences.threshold) {
      snoozed = true
      if (reset !== null) wakesAt = wakesAt === null ? reset : Math.min(wakesAt, reset)
    }
  }
  return { snoozed, wakesAt }
}
