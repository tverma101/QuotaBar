import { useState, type PointerEvent } from "react"
import { getDateTimeFormatter } from "@/lib/locale-format"
import { formatSpendAmount } from "@/lib/spend-rows"
import type { SpendTrendBar } from "@/lib/spend-trend"
import { TOTAL_SPEND_METRIC_TITLE, otherMetric, type TotalSpendMetric } from "@/lib/total-spend"
import { cn } from "@/lib/utils"

/** The period's bars in each metric, covering the same days. */
export type SpendTrendBars = Record<TotalSpendMetric, SpendTrendBar[]>

const day = (date: Date) => getDateTimeFormatter({ month: "short", day: "numeric" }).format(date)
const barLabel = (bar: SpendTrendBar) => bar.end > bar.date ? `${day(bar.date)} – ${day(bar.end)}` : day(bar.date)

/**
 * The spend card's daily bars. Pointing at one singles it out, and the line under the chart reads that
 * day and both its amounts instead of the date range.
 */
export function SpendTrendChart({ trend, focus, compact }: { trend: SpendTrendBars; focus: TotalSpendMetric; compact?: boolean }) {
  const bars = trend[focus]
  // A fraction still fits when a refresh or a new period changes the number of bars.
  const [pointer, setPointer] = useState<number | null>(null)
  const max = Math.max(...bars.map((bar) => bar.value))
  const peak = bars.find((bar) => bar.value === max)!
  const start = day(bars[0]!.date)
  const pointed = pointer === null ? null : Math.min(Math.max(Math.floor(pointer * bars.length), 0), bars.length - 1)
  // An unpriced day names only its tokens.
  const amounts = (index: number) => [focus, otherMetric(focus)].flatMap((metric) => {
    const { value } = trend[metric][index]!
    return value > 0 ? [formatSpendAmount({ value }, metric)] : []
  }).join(" · ") || "No usage"
  const read = (event: PointerEvent<HTMLDivElement>) => {
    const box = event.currentTarget.getBoundingClientRect()
    if (box.width > 0) setPointer((event.clientX - box.left) / box.width)
  }
  return (
    <div
      role="img"
      aria-label={`${TOTAL_SPEND_METRIC_TITLE[focus]} from ${start} to today, peak ${formatSpendAmount({ value: max }, focus)} on ${barLabel(peak)}`}
      className="w-[132px] shrink-0"
      onPointerDown={read}
      onPointerMove={read}
      onPointerLeave={() => setPointer(null)}
    >
      <div className={cn("flex items-end gap-[1.5px]", compact ? "h-[30px]" : "h-[36px]")}>
        {bars.map((bar, index) => (
          <span
            key={bar.date.getTime()}
            className={cn("min-w-0 flex-1 rounded-[1px] bg-meter-normal",
              pointed === null ? !bar.counted && "opacity-60" : index !== pointed && "opacity-35")}
            style={{ height: bar.value > 0 ? `${Math.max(6, (bar.value / max) * 100)}%` : "1px" }}
          />
        ))}
      </div>
      <div className={cn("mt-[3px] flex justify-between gap-1 whitespace-nowrap font-mono text-[9px] leading-none",
        pointed === null ? "text-muted-foreground" : "text-foreground")}>
        <span className="min-w-0 truncate">{pointed === null ? start : barLabel(bars[pointed]!)}</span>
        <span>{pointed === null ? "Today" : amounts(pointed)}</span>
      </div>
    </div>
  )
}
