import type { ReactNode } from "react"
import { ChevronDown } from "lucide-react"
import { FocusFigures } from "@/components/modern/focus-figures"
import { ProviderGlyph } from "@/components/modern/mac-ui"
import { ShareBar } from "@/components/modern/share-bar"
import { SpendLegend, SPEND_UNIT } from "@/components/modern/spend-hero"
import { Tooltip, TooltipContent, TooltipTrigger } from "@/components/ui/tooltip"
import { getDateTimeFormatter } from "@/lib/locale-format"
import { formatSpendAmount, type SpendAmount, type SpendRow } from "@/lib/spend-rows"
import type { SpendTrendDay } from "@/lib/spend-trend"
import { TOTAL_SPEND_METRIC_TITLE, otherMetric, type TotalSpendMetric } from "@/lib/total-spend"
import { cn } from "@/lib/utils"
import { useUsagePresentationStore } from "@/stores/usage-presentation-store"

/**
 * The dashboard's spend card: the total beside a month of daily activity, a share bar, and a strip
 * of providers that opens into the full breakdown.
 */
export function SpendTrendHero({ focus, totals, rows, trend, exact, compact, iconFor, onSwap, children }: {
  focus: TotalSpendMetric
  totals: Record<TotalSpendMetric, SpendAmount>
  /** Already in display order. */
  rows: SpendRow[]
  /** Empty without saved history. */
  trend: SpendTrendDay[]
  /** Exact amounts for the figures' tooltip. */
  exact: string
  compact?: boolean
  iconFor?: (id: string) => string | undefined
  onSwap: () => void
  children?: ReactNode
}) {
  const expanded = useUsagePresentationStore((s) => s.showProviderBreakdown)
  const setExpanded = useUsagePresentationStore((s) => s.setShowProviderBreakdown)
  const companion = otherMetric(focus)
  const label = [focus, companion].map((metric) => `${formatSpendAmount(totals[metric], metric)} ${SPEND_UNIT[metric]}`).join(", ")
  return (
    <div className={compact ? "space-y-[7px]" : "space-y-[9px]"}>
      {children}
      <div className="flex items-end gap-3">
        <div className="min-w-0 flex-1">
          <Tooltip>
            <TooltipTrigger
              render={(props) => (
                <FocusFigures
                  {...props}
                  figures={[
                    { main: formatSpendAmount(totals[focus], focus), unit: "" },
                    { main: formatSpendAmount(totals[companion], companion), unit: SPEND_UNIT[companion] },
                  ]}
                  label={`${label}. Swap Focus to ${TOTAL_SPEND_METRIC_TITLE[companion]}`}
                  dense
                  onSwap={onSwap}
                />
              )}
            />
            <TooltipContent side="top" className="max-w-[240px] text-xs">{exact}</TooltipContent>
          </Tooltip>
        </div>
        {trend.some((day) => day.value > 0) ? <SpendTrend days={trend} focus={focus} compact={compact} /> : null}
      </div>
      <ShareBar className="h-[4px]" slices={rows.map((row) => ({ id: row.id, color: row.color, value: row[focus]?.value ?? 0 }))} />
      <button
        type="button"
        aria-expanded={expanded}
        aria-label={expanded ? "Hide Provider Breakdown" : "Show Provider Breakdown"}
        className="flex w-full items-center gap-2 rounded-[4px] text-left text-[12px] outline-none focus-visible:ring-2 focus-visible:ring-ring"
        onClick={() => void setExpanded(!expanded).catch((error) => console.error("Save Show Provider Breakdown:", error))}
      >
        {expanded ? (
          <span className="flex-1 font-mono text-[9.5px] font-semibold uppercase tracking-[0.9px] text-muted-foreground">By Provider</span>
        ) : (
          <span className="flex min-w-0 flex-1 flex-wrap gap-x-[10px] gap-y-1">
            {rows.map((row) => (
              <span key={row.id} className="flex items-center gap-1 tabular-nums" title={row.name}>
                <span className="flex" style={{ color: row.color }}><ProviderGlyph iconUrl={iconFor?.(row.id)} size={12} /></span>
                {formatSpendAmount(row[focus], focus, true)}
              </span>
            ))}
          </span>
        )}
        <ChevronDown className={cn("size-3.5 shrink-0 text-muted-foreground transition-transform", expanded && "rotate-180")} strokeWidth={2} aria-hidden />
      </button>
      {expanded ? <SpendLegend rows={rows} focus={focus} /> : null}
    </div>
  )
}

function SpendTrend({ days, focus, compact }: { days: SpendTrendDay[]; focus: TotalSpendMetric; compact?: boolean }) {
  const max = Math.max(...days.map((day) => day.value))
  const peak = days.find((day) => day.value === max)!
  const date = (day: SpendTrendDay) => getDateTimeFormatter({ month: "short", day: "numeric" }).format(day.date)
  return (
    <div
      role="img"
      aria-label={`${TOTAL_SPEND_METRIC_TITLE[focus]} over ${days.length} days, peak ${formatSpendAmount({ value: max }, focus)} on ${date(peak)}`}
      className="w-[132px] shrink-0"
    >
      <div className={cn("flex items-end gap-[1.5px]", compact ? "h-[30px]" : "h-[36px]")}>
        {days.map((day, index) => (
          <span
            key={day.date.getTime()}
            className={cn("min-w-0 flex-1 rounded-[1px] bg-meter-normal", index < days.length - 1 && "opacity-60")}
            style={{ height: day.value > 0 ? `${Math.max(6, (day.value / max) * 100)}%` : "1px" }}
          />
        ))}
      </div>
      <div className="mt-[3px] flex justify-between font-mono text-[9px] leading-none text-muted-foreground">
        <span>{date(days[0]!)}</span>
        <span>Today</span>
      </div>
    </div>
  )
}
