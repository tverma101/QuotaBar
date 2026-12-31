import { ArrowUpDown } from "lucide-react"
import { SpendBreakdown } from "@/components/modern/spend-breakdown"
import { UsageSparkline } from "@/components/usage-sparkline"
import { getDateTimeFormatter, formatShortMoney } from "@/lib/locale-format"
import type { BarChartPoint } from "@/lib/plugin-types"
import { splitSpendText } from "@/lib/spend-text"
import type { SpendTrendDay } from "@/lib/spend-trend"
import { TOTAL_SPEND_METRIC_TITLE, otherMetric, type TotalSpendMetric } from "@/lib/total-spend"
import type { WidgetData } from "@/lib/widget-data"
import { useUsagePresentationStore } from "@/stores/usage-presentation-store"

const PERIOD: Record<string, string> = { today: "today", yesterday: "yesterday", "last 30 days": "30 days" }
const keyOf = (data: WidgetData) => data.label.trim().toLowerCase()

export const isSpendMetric = (data: WidgetData) => !data.bounded && keyOf(data) in PERIOD
export const isUsageTrend = (data: WidgetData) => data.kind === "barChart" && keyOf(data) === "usage trend"

function amountIn(metric: WidgetData, focus: TotalSpendMetric): { text: string; shown: TotalSpendMetric } | null {
  const amounts = splitSpendText(metric.textValue ?? "")
  const shown = amounts[focus] ? focus : otherMetric(focus)
  return amounts[shown] ? { text: amounts[shown], shown } : null
}

function costPoints(days: SpendTrendDay[]): BarChartPoint[] {
  const format = getDateTimeFormatter({ month: "short", day: "numeric" })
  return days.map((day) => ({ label: format.format(day.date), value: day.value, valueLabel: formatShortMoney(day.value) }))
}

/**
 * One amount beside the usage trend. Pressing the amount flips this card between tokens and API cost. Other periods wait in the trend's hover, or show beside the amount when there is no trend.
 */
export function TokenLine({ providerId, provider, metrics, trend, costDays = [] }: {
  providerId: string
  provider: string
  metrics: WidgetData[]
  trend?: WidgetData
  /** Saved daily cost, for the trend while API cost is in focus. */
  costDays?: SpendTrendDay[]
}) {
  const focus: TotalSpendMetric = useUsagePresentationStore((s) => s.costFocusedCards.includes(providerId)) ? "cost" : "tokens"
  const swapCardFocus = useUsagePresentationStore((s) => s.swapCardFocus)
  const swapFocus = () => void swapCardFocus(providerId).catch((error) => console.error("Save card focus:", error))
  const reported = metrics.flatMap((metric) => {
    const amount = amountIn(metric, focus)
    return amount ? [{ metric, ...amount, period: PERIOD[keyOf(metric)]! }] : []
  })
  const lead = reported.find((item) => item.period === "today") ?? reported[0]
  if (!lead) return null
  const rest = reported.filter((item) => item !== lead)
  const unit = (shown: TotalSpendMetric) => shown === "tokens" ? " tokens" : " API cost"
  const hasCostTrend = focus === "cost" && costDays.some((day) => day.value > 0)
  const points = hasCostTrend ? costPoints(costDays) : trend?.barChartPoints
  const others = rest.map((item) => `${item.period[0]!.toUpperCase()}${item.period.slice(1)} ${item.text}${unit(item.shown)}`).join(" · ")
  return (
    <div className="flex items-end gap-[14px]" data-token-line>
      <button
        type="button"
        onClick={swapFocus}
        aria-label={`${provider}: ${lead.text}${unit(lead.shown)} ${lead.period}. Swap Focus to ${TOTAL_SPEND_METRIC_TITLE[otherMetric(focus)]}`}
        className="group shrink-0 rounded-[4px] outline-none focus-visible:ring-2 focus-visible:ring-ring"
      >
        <SpendBreakdown rows={lead.metric.modelBreakdown} className="flex cursor-pointer items-baseline gap-[5px] tabular-nums">
          <span className="text-[24px] font-light leading-[24px] tracking-[-0.03em]" data-figure="focused">{lead.text}</span>
          <span className="flex items-center gap-[3px] text-[11px] text-muted-foreground group-hover:text-foreground">
            {lead.period}
            <ArrowUpDown className="size-[10px]" strokeWidth={2} aria-hidden />
          </span>
        </SpendBreakdown>
      </button>
      {points?.length ? (
        <div className="min-w-0 flex-1">
          <UsageSparkline label={hasCostTrend ? "Daily API Cost" : trend!.label} points={points}
            note={[others, hasCostTrend ? null : trend!.barChartNote].filter(Boolean).join(". ")}
            variant="mac" barsOnly />
        </div>
      ) : rest.length > 0 ? (
        <span className="ml-auto min-w-0 truncate text-[11px] text-muted-foreground" title={others}>
          {rest[rest.length - 1]!.text} {rest[rest.length - 1]!.period}
        </span>
      ) : null}
    </div>
  )
}
