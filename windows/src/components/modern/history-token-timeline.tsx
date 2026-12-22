import { useEffect, useMemo, useRef, useState } from "react"
import { Info } from "lucide-react"
import { Tooltip, TooltipContent, TooltipTrigger } from "@/components/ui/tooltip"
import { GroupCard } from "@/components/modern/mac-ui"
import { SpendHero } from "@/components/modern/spend-hero"
import { useSpendFocus } from "@/hooks/app/use-spend-focus"
import type { UsageDailyRow } from "@/lib/usage-daily"
import { formatCompactMoney, formatMoney } from "@/lib/locale-format"
import { formatCompactTokens } from "@/lib/usage-history-summary"
import {
  TOKEN_TIMELINE_RANGES,
  buildTokenTimeline,
  isSaturatedTokenCount,
  timelineDayKey,
  tokenTimelineRows,
  tokenTimelineSpan,
  type TokenTimelineBucket,
  type TokenTimelineRange,
} from "@/lib/history-token-timeline"
import { TOTAL_SPEND_METRIC_TITLE, adaptiveTotalSpendColor } from "@/lib/total-spend"
import { cn } from "@/lib/utils"

const dateLabel = new Intl.DateTimeFormat(undefined, { month: "short", day: "numeric" })
const monthYearLabel = new Intl.DateTimeFormat(undefined, { month: "short", year: "numeric" })

const RANGE_CAPTION: Record<Exclude<TokenTimelineRange, "All Time">, string> = {
  "30 Days": "Last 30 Days",
  "90 Days": "Last 90 Days",
}

const INFO_NOTE =
  "Dollar totals are estimates where a provider records no cost; known subtotals are shown when cost data is incomplete. Saturated token totals are lower bounds."

function bucketLabel(bucket: TokenTimelineBucket): string {
  const start = dateLabel.format(bucket.date)
  const end = dateLabel.format(bucket.end)
  return start === end ? start : `${start} – ${end}`
}

type TimelineSpan = ReturnType<typeof tokenTimelineSpan>

function tokensText(span: TimelineSpan): string {
  return `${span.saturated ? "≥" : ""}${formatCompactTokens(span.totalTokens)} tokens`
}

function costText(span: TimelineSpan): string | null {
  if (span.costUsd == null) return null
  return `${span.costIsLowerBound ? "≥" : ""}${formatCompactMoney(span.costUsd)} Est.`
}

function parseDayKey(key: string): Date {
  const [y, m, d] = key.split("-").map(Number)
  return new Date(y, m - 1, d)
}

export function HistoryTokenTimeline({ rows, day }: { rows: UsageDailyRow[]; day: number }) {
  const { focus: metric, swapFocus } = useSpendFocus()
  const [range, setRange] = useState<TokenTimelineRange>("All Time")
  // Selection is keyed by bucket start date so a data refresh cannot silently
  // retarget an index-based pin, hover, or focus to a different bucket.
  const [pinnedKey, setPinnedKey] = useState<string | null>(null)
  const [hoverKey, setHoverKey] = useState<string | null>(null)
  const [focusKey, setFocusKey] = useState<string | null>(null)
  const columnRefs = useRef<(HTMLButtonElement | null)[]>([])

  const clearSelection = () => {
    setPinnedKey(null)
    setHoverKey(null)
    setFocusKey(null)
  }

  // A refresh (new rows or day) rebuilds every bucket; drop stale selection.
  useEffect(() => {
    clearSelection()
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [rows, day, range, metric])

  const timeline = useMemo(() => buildTokenTimeline(rows, new Date(day), range), [rows, day, range])
  const last = Math.max(0, timeline.buckets.length - 1)
  const indexForKey = (key: string | null): number | null => {
    if (key == null) return null
    const index = timeline.buckets.findIndex((bucket) => timelineDayKey(bucket.date) === key)
    return index >= 0 ? index : null
  }
  const pinnedIndex = indexForKey(pinnedKey)
  const hoverIndex = indexForKey(hoverKey)
  const focusIndex = indexForKey(focusKey)
  const orderedProviders = useMemo(() => {
    if (metric === "tokens") return timeline.providers
    return [...timeline.providers].sort(
      (a, b) => (b.costUsd ?? 0) - (a.costUsd ?? 0) || a.name.localeCompare(b.name),
    )
  }, [timeline, metric])
  const colors = useMemo(
    () => new Map(orderedProviders.map((provider) => [provider.id, adaptiveTotalSpendColor(provider.id)])),
    [orderedProviders],
  )
  const bucketMetricTotal = (bucket: TokenTimelineBucket): number =>
    metric === "tokens"
      ? [...bucket.values.values()].reduce((a, b) => a + b, 0)
      : [...bucket.costValues.values()].reduce((a, b) => a + b, 0)
  const max = useMemo(
    () => timeline.buckets.reduce((peak, bucket) => Math.max(peak, bucketMetricTotal(bucket)), 1),
    // bucketMetricTotal depends on metric and timeline only.
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [timeline, metric],
  )

  // Only a click (pin) moves the figure, share bar, and legend. Pointing at a column just highlights
  // it and reads its totals in the caption, so sweeping the mouse never reshuffles the card.
  const active = pinnedIndex
  const span = tokenTimelineSpan(timeline, active, metric)
  const hoverReadout = hoverIndex != null && hoverIndex !== pinnedIndex
    ? tokenTimelineSpan(timeline, hoverIndex, metric)
    : null
  const activeBucket = active == null ? null : timeline.buckets[active]
  // The pinned bucket wins the tab stop over a stale focus position.
  const tabStop = hoverIndex ?? pinnedIndex ?? focusIndex ?? last
  const empty = timeline.providers.length === 0

  const changeRange = (next: TokenTimelineRange) => {
    setRange(next)
    clearSelection()
  }

  const stepFocus = (next: number) => {
    const clamped = Math.min(last, Math.max(0, next))
    const bucket = timeline.buckets[clamped]
    if (bucket) setFocusKey(timelineDayKey(bucket.date))
    columnRefs.current[clamped]?.focus()
  }

  const info =
    timeline.providers.length > 0
      ? `Only includes ${timeline.providers.map((provider) => provider.name).join(", ")}. ${INFO_NOTE}`
      : INFO_NOTE

  const rangeCaption =
    range === "All Time"
      ? timeline.firstUsageDayKey
        ? `Since ${monthYearLabel.format(parseDayKey(timeline.firstUsageDayKey))}`
        : "All Time"
      : RANGE_CAPTION[range]

  const totals = {
    tokens: span.totalTokens > 0 ? { value: span.totalTokens, lowerBound: span.saturated } : null,
    cost: span.costUsd != null ? { value: span.costUsd, lowerBound: span.costIsLowerBound } : null,
  }
  const legend = tokenTimelineRows(timeline, active, metric, (id) => colors.get(id) ?? adaptiveTotalSpendColor(id))
  const exact = [
    totals.cost ? `${totals.cost.lowerBound ? "≥" : ""}${formatMoney(totals.cost.value, { sourceCurrency: "USD" })}` : null,
    totals.tokens ? `${totals.tokens.lowerBound ? "≥" : ""}${totals.tokens.value.toLocaleString()} tokens` : null,
  ].filter((part) => part != null).join(" · ")

  const periodPicker = (
    <div className="flex rounded-full bg-segment p-[3px]" role="group" aria-label="Period">
      {TOKEN_TIMELINE_RANGES.map((choice) => {
        const selected = range === choice
        return (
          <button
            key={choice}
            type="button"
            aria-pressed={selected}
            className={cn(
              "flex-1 rounded-full px-2 py-[5px] text-[13px] transition-colors outline-none focus-visible:ring-2 focus-visible:ring-ring",
              selected
                ? "bg-segment-selected font-semibold text-foreground ring-1 ring-hairline shadow-[0_1px_3px_rgba(0,0,0,0.18)]"
                : "font-medium text-muted-foreground hover:text-foreground",
            )}
            onClick={() => changeRange(choice)}
          >
            {choice}
          </button>
        )
      })}
    </div>
  )

  return (
    <section className="space-y-[4px]">
      <header className="flex items-center gap-1.5 px-[8px]">
        <h3 className="font-mono text-[10px] font-semibold uppercase tracking-[0.1em] text-muted-foreground">
          {TOTAL_SPEND_METRIC_TITLE[metric]}
        </h3>
        <Tooltip>
          <TooltipTrigger
            render={(props) => (
              <span {...props} className="flex cursor-default text-muted-foreground" aria-label="Token Activity info">
                <Info className="size-4" strokeWidth={1.75} />
              </span>
            )}
          />
          <TooltipContent side="top" className="max-w-[220px] text-xs">
            {info}
          </TooltipContent>
        </Tooltip>
      </header>
      <GroupCard className="px-[14px] py-[12px]">
        {empty ? (
          <>
            {periodPicker}
            <p className="py-6 text-center text-[13px] text-muted-foreground">No usage data for this period</p>
          </>
        ) : (
          <SpendHero focus={metric} totals={totals} rows={legend} exact={exact} onSwap={swapFocus}>
            {periodPicker}
            <div
              role="group"
              aria-label={metric === "tokens" ? (timeline.weekly ? "Weekly token activity" : "Daily token activity") : timeline.weekly ? "Weekly cost activity" : "Daily cost activity"}
              className="flex h-[96px] gap-[2px]"
            >
              {timeline.buckets.map((bucket, index) => {
                const total = bucketMetricTotal(bucket)
                const label = bucketLabel(bucket)
                const bucketKey = timelineDayKey(bucket.date)
                const tokensTotal = [...bucket.values.values()].reduce((a, b) => a + b, 0)
                const bucketSaturated = bucket.saturated.size > 0 || isSaturatedTokenCount(tokensTotal)
                const columnLabel =
                  metric === "tokens"
                    ? `${label}: ${bucketSaturated ? "≥" : ""}${formatCompactTokens(total)} tokens`
                    : bucket.costUsd == null
                      ? `${label}: No cost data`
                      : `${label}: ${bucket.costIsLowerBound ? "≥" : ""}${formatCompactMoney(total)}`
                return (
                  <button
                    key={bucketKey}
                    type="button"
                    ref={(el) => {
                      columnRefs.current[index] = el
                    }}
                    tabIndex={index === tabStop ? 0 : -1}
                    aria-pressed={pinnedIndex === index}
                    aria-label={columnLabel}
                    className={cn(
                      "flex h-full min-w-0 flex-1 items-end rounded-[3px] outline-none transition-opacity focus-visible:ring-2 focus-visible:ring-ring",
                      hoverIndex === index && "bg-foreground/[0.08]",
                    )}
                    style={{ opacity: active == null || active === index ? 1 : 0.35 }}
                    onMouseEnter={() => setHoverKey(bucketKey)}
                    onMouseLeave={() => setHoverKey((current) => (current === bucketKey ? null : current))}
                    onFocus={() => {
                      setHoverKey(bucketKey)
                      setFocusKey(bucketKey)
                    }}
                    onBlur={() => setHoverKey((current) => (current === bucketKey ? null : current))}
                    onClick={() => setPinnedKey((current) => (current === bucketKey ? null : bucketKey))}
                    onKeyDown={(event) => {
                      const delta =
                        event.key === "ArrowLeft" || event.key === "ArrowDown"
                          ? -1
                          : event.key === "ArrowRight" || event.key === "ArrowUp"
                            ? 1
                            : 0
                      if (!delta && event.key !== "Home" && event.key !== "End") return
                      event.preventDefault()
                      stepFocus(event.key === "Home" ? 0 : event.key === "End" ? last : index + delta)
                    }}
                  >
                    {total > 0 ? (
                      <span className="flex w-full flex-col-reverse overflow-hidden rounded-[2px]" style={{ height: `${(total / max) * 100}%` }}>
                        {orderedProviders.map((provider) => {
                          const value = metric === "tokens" ? (bucket.values.get(provider.id) ?? 0) : (bucket.costValues.get(provider.id) ?? 0)
                          if (value <= 0) return null
                          return (
                            <span
                              key={provider.id}
                              className="block w-full"
                              style={{ height: `${(value / total) * 100}%`, minHeight: 2, backgroundColor: colors.get(provider.id) }}
                            />
                          )
                        })}
                      </span>
                    ) : (
                      <span className="block h-[2px] w-full rounded-full bg-track" />
                    )}
                  </button>
                )
              })}
            </div>
            <div className="flex items-baseline justify-between gap-2 whitespace-nowrap text-[12px]">
              <span className="font-semibold">
                {hoverReadout && hoverIndex != null
                  ? bucketLabel(timeline.buckets[hoverIndex])
                  : activeBucket ? bucketLabel(activeBucket) : rangeCaption}
              </span>
              {hoverReadout ? (
                <span className="shrink-0 tabular-nums text-muted-foreground">
                  {(metric === "tokens"
                    ? [tokensText(hoverReadout), costText(hoverReadout)]
                    : [costText(hoverReadout), tokensText(hoverReadout)]
                  ).filter((part) => part != null).join(" · ")}
                </span>
              ) : null}
            </div>
          </SpendHero>
        )}
      </GroupCard>
    </section>
  )
}
