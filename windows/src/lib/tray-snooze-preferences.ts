export const SNOOZE_THRESHOLDS = [0, 5, 10, 15, 20] as const
export type SnoozeThreshold = (typeof SNOOZE_THRESHOLDS)[number]

export type TraySnoozePreferences = {
  enabled: boolean
  threshold: SnoozeThreshold
  excluded: string[]
  manualUntil: Record<string, number>
}

export const DEFAULT_TRAY_SNOOZE: TraySnoozePreferences = {
  enabled: false, threshold: 0, excluded: [], manualUntil: {},
}

export function normalizeTraySnooze(stored?: Partial<TraySnoozePreferences>): TraySnoozePreferences {
  return {
    enabled: stored?.enabled === true,
    threshold: SNOOZE_THRESHOLDS.find((value) => value === stored?.threshold) ?? 0,
    excluded: Array.isArray(stored?.excluded)
      ? [...new Set(stored.excluded.filter((id) => typeof id === "string" && id.length > 0))]
      : [],
    manualUntil: Object.fromEntries(Object.entries(stored?.manualUntil ?? {})
      .filter(([, until]) => Number.isFinite(until) && until > Date.now())),
  }
}
