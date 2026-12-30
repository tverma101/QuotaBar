import { useMemo } from "react"
import { timelineDayKey } from "@/lib/history-token-timeline"
import { isEstimatedUsageCost, type UsageDailyRow } from "@/lib/usage-daily"
import { getEffectiveIntlLocale } from "@/lib/locale-format"
import {
  UsageInteractiveChart,
  formatTokenValue,
  type InteractiveChartSeries,
} from "@/components/usage-interactive-chart"
const CHART_STROKES = [
  "var(--chart-1)",
  "var(--chart-2)",
  "var(--chart-3)",
  "var(--chart-4)",
  "var(--chart-5)",
]

function sourceLabel(source: string): string {
  if (source === "cursor_transcripts") return "estimated from agent transcripts"
  if (source === "cursor_billing_csv") return "from recorded billing CSV"
  if (source === "cursor_events") return "estimated at API rates, not billed"
  if (source === "cursor_billing") return "legacy usage export (cost unverified)"
  if (source === "local_logs" || source === "ccusage") return "from local CLI logs"
  return source
}

function buildSeriesMap(rows: UsageDailyRow[], instanceFilter: string): Map<string, UsageDailyRow[]> {
  const filtered =
    instanceFilter === "all" ? rows : rows.filter((r) => r.instanceId === instanceFilter)
  const byId = new Map<string, UsageDailyRow[]>()
  for (const r of filtered) {
    const list = byId.get(r.instanceId) ?? []
    list.push(r)
    byId.set(r.instanceId, list)
  }
  for (const list of byId.values()) {
    list.sort((a, b) => a.dayKey.localeCompare(b.dayKey))
  }
  return byId
}

type UsageDailyChartProps = {
  rows: UsageDailyRow[]
  instanceFilter: string
  className?: string
}

export function UsageDailyChart({ rows, instanceFilter, className }: UsageDailyChartProps) {
  const locale = getEffectiveIntlLocale()
  const series = useMemo((): InteractiveChartSeries[] => {
    const map = buildSeriesMap(rows, instanceFilter)
    const entries = [...map.entries()].sort((a, b) => a[0].localeCompare(b[0]))
    return entries.map(([id, pts], idx) => ({
      id,
      name: pts[0]?.displayName ?? id,
      color: CHART_STROKES[idx % CHART_STROKES.length],
      points: pts.map((r) => ({
        key: r.dayKey,
        label: formatDayLabel(r.dayKey, locale),
        value: r.totalTokens ?? 0,
        detail: [
          sourceLabel(r.source),
          r.costUsd != null ? `${isEstimatedUsageCost(r) ? "~" : ""}$${r.costUsd.toFixed(2)}` : null,
        ]
          .filter(Boolean)
          .join(" · "),
      })),
    }))
  }, [rows, instanceFilter, locale])

  return (
    <UsageInteractiveChart
      className={className}
      series={series}
      mode="bar"
      yFormat={formatTokenValue}
      defaultRange="7"
      rangeOptions={["1", "7", "14", "30", "all"]}
      emptyMessage="No daily token history yet — refresh a provider that records local daily usage."
    />
  )
}

function formatDayLabel(dayKey: string, locale: string): string {
  const today = timelineDayKey(new Date())
  if (dayKey === today) return `Today (${dayKey})`
  const yesterday = new Date()
  yesterday.setDate(yesterday.getDate() - 1)
  const yesterdayKey = timelineDayKey(yesterday)
  if (dayKey === yesterdayKey) return `Yesterday (${dayKey})`
  const [y, m, d] = dayKey.split("-").map(Number)
  if (!y || !m || !d) return dayKey
  return new Date(y, m - 1, d).toLocaleDateString(locale, {
    month: "short",
    day: "numeric",
    year: y !== new Date().getFullYear() ? "numeric" : undefined,
  })
}

export function usageDailyInstanceOptions(rows: UsageDailyRow[]): string[] {
  const ids = new Set<string>()
  for (const r of rows) {
    ids.add(r.instanceId)
  }
  return Array.from(ids).sort()
}
