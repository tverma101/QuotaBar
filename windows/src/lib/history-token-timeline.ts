import type { UsageDailyRow } from "@/lib/usage-daily"

export const TOKEN_TIMELINE_RANGES = ["30 Days", "90 Days", "All Time"] as const
export type TokenTimelineRange = (typeof TOKEN_TIMELINE_RANGES)[number]

export function timelineDayKey(date: Date): string {
  const month = String(date.getMonth() + 1).padStart(2, "0")
  const day = String(date.getDate()).padStart(2, "0")
  return `${date.getFullYear()}-${month}-${day}`
}

function fromKey(key: string): Date {
  const [year, month, day] = key.split("-").map(Number)
  return new Date(year, month - 1, day)
}

function offset(date: Date, days: number): Date {
  return new Date(date.getFullYear(), date.getMonth(), date.getDate() + days)
}

function dayNumber(date: Date): number {
  return Date.UTC(date.getFullYear(), date.getMonth(), date.getDate()) / 86_400_000
}

export function buildTokenTimeline(rows: UsageDailyRow[], today: Date, range: TokenTimelineRange) {
  const todayKey = timelineDayKey(today)
  const byDay = new Map<string, Map<string, number>>()
  const names = new Map<string, string>()
  for (const row of rows) {
    if (row.dayKey > todayKey || !/^\d{4}-\d{2}-\d{2}$/.test(row.dayKey) || timelineDayKey(fromKey(row.dayKey)) !== row.dayKey) continue
    if (row.totalTokens == null || !Number.isFinite(row.totalTokens) || row.totalTokens <= 0) continue
    const family = row.instanceId.split(":", 1)[0]
    names.set(family, family === "codex" ? "Codex" : family === "claude" ? "Claude" : row.displayName)
    const values = byDay.get(row.dayKey) ?? new Map<string, number>()
    values.set(family, (values.get(family) ?? 0) + row.totalTokens)
    byDay.set(row.dayKey, values)
  }
  const first = [...byDay.keys()].sort()[0]
  const start = range === "30 Days" ? offset(today, -29) : range === "90 Days" ? offset(today, -89) : first ? fromKey(first) : today
  const length = dayNumber(today) - dayNumber(start)
  const weekly = length >= 90
  const group = weekly ? 7 : 1
  const buckets = []
  const totals = new Map<string, number>()
  for (let index = 0; index <= length;) {
    const count = index === 0 ? length % group + 1 : group
    const values = new Map<string, number>()
    for (let step = index; step < index + count; step += 1) {
      const day = byDay.get(timelineDayKey(offset(start, step)))
      for (const [id, tokens] of day ?? []) {
        values.set(id, (values.get(id) ?? 0) + tokens)
        totals.set(id, (totals.get(id) ?? 0) + tokens)
      }
    }
    buckets.push({ date: offset(start, index), end: offset(start, index + count - 1), values })
    index += count
  }
  const providers = [...totals].sort(([a, x], [b, y]) => y - x || a.localeCompare(b))
    .map(([id]) => ({ id, name: names.get(id) ?? id }))
  return { weekly, buckets, providers }
}
