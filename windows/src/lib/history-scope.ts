import { familyName, providerFamily } from "@/lib/provider-family"
import type { UsageDailyRow } from "@/lib/usage-daily"

export type HistoryScope = "all" | `provider:${string}` | `source:${string}`
export type HistorySource = { id: string; family: string; name: string; familyLabel: string }

/** Stable account choices, including sources whose local registration was removed. */
export function historySources(
  rows: readonly UsageDailyRow[], showAccountIdentity: boolean, providerName?: (id: string) => string,
): HistorySource[] {
  const newest = new Map<string, UsageDailyRow>()
  for (const row of rows) {
    const existing = newest.get(row.instanceId)
    if (!existing || row.ingestedAtMs > existing.ingestedAtMs
      || (row.ingestedAtMs === existing.ingestedAtMs && row.dayKey > existing.dayKey)) {
      newest.set(row.instanceId, row)
    }
  }
  const families = new Map<string, number>()
  return [...newest].sort(([a], [b]) => a.localeCompare(b)).map(([id, row]) => {
    const family = providerFamily(id)
    const familyLabel = providerName?.(id) ?? familyName(family) ?? family
    const serial = (families.get(family) ?? 0) + 1
    families.set(family, serial)
    return {
      id, family, familyLabel,
      name: showAccountIdentity ? row.displayName : id === family ? familyLabel : `${familyLabel} Account ${serial}`,
    }
  })
}

export function scopedHistoryRows(
  rows: readonly UsageDailyRow[], sources: HistorySource[], scope: HistoryScope,
  hidden: ReadonlySet<string>, enabled: ReadonlySet<string> | null,
): UsageDailyRow[] {
  const accepted = new Map(sources.filter(source => !hidden.has(source.id) && (!enabled || enabled.has(source.id))
    && (scope === "all" || scope === `provider:${source.family}` || scope === `source:${source.id}`))
    .map(source => [source.id, source.name]))
  const selected: UsageDailyRow[] = []
  for (const row of rows) {
    const name = accepted.get(row.instanceId)
    if (name !== undefined) selected.push(row.displayName === name ? row : { ...row, displayName: name })
  }
  return selected
}
