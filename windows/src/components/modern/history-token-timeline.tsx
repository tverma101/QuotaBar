import { useEffect, useId, useMemo, useRef, useState } from "react"
import { Check, ChevronDown, Info, RotateCw } from "lucide-react"
import { Tooltip, TooltipContent, TooltipTrigger } from "@/components/ui/tooltip"
import { GroupCard } from "@/components/modern/mac-ui"
import { ShareBar } from "@/components/modern/share-bar"
import type { UsageDailyRow } from "@/lib/usage-daily"
import { formatMoney } from "@/lib/locale-format"
import { formatCompactTokens } from "@/lib/usage-history-summary"
import {
  TOKEN_TIMELINE_METRICS,
  TOKEN_TIMELINE_METRIC_EMPTY,
  TOKEN_TIMELINE_METRIC_MICRO,
  TOKEN_TIMELINE_METRIC_TITLE,
  TOKEN_TIMELINE_RANGES,
  buildTokenTimeline,
  formatCompactMoney,
  isSaturatedTokenCount,
  timelineDayKey,
  tokenTimelineSpan,
  type TokenTimelineBucket,
  type TokenTimelineMetric,
  type TokenTimelineRange,
} from "@/lib/history-token-timeline"
import { adaptiveTotalSpendColor } from "@/lib/total-spend"
import { cn } from "@/lib/utils"

const dateLabel = new Intl.DateTimeFormat(undefined, { month: "short", day: "numeric" })
const monthYearLabel = new Intl.DateTimeFormat(undefined, { month: "short", year: "numeric" })

const RANGE_CAPTION: Record<Exclude<TokenTimelineRange, "All Time">, string> = {
  "30 Days": "Last 30 Days",
  "90 Days": "Last 90 Days",
}

const METRIC_INFO_NOTE: Record<TokenTimelineMetric, string> = {
  tokens: "Saturated token totals are lower bounds.",
  cost: "Dollar totals are estimates where a provider records no cost; known subtotals are shown when cost data is incomplete.",
}

const METRICS: TokenTimelineMetric[] = [...TOKEN_TIMELINE_METRICS]

function bucketLabel(bucket: TokenTimelineBucket): string {
  const start = dateLabel.format(bucket.date)
  const end = dateLabel.format(bucket.end)
  return start === end ? start : `${start} – ${end}`
}

function formatPercent(percent: number): string {
  if (percent <= 0) return "0%"
  if (percent < 0.01) return "<1%"
  return `${Math.round(percent * 100)}%`
}

type TimelineSpan = ReturnType<typeof tokenTimelineSpan>

function tokensText(span: TimelineSpan): string {
  return `${span.saturated ? "≥" : ""}${formatCompactTokens(span.totalTokens)} tokens`
}

function costText(span: TimelineSpan): string | null {
  if (span.costUsd == null) return null
  return `${span.costIsLowerBound ? "≥" : ""}${formatCompactMoney(span.costUsd)}${span.hasEstimatedCost ? " Est." : ""}`
}

function parseDayKey(key: string): Date {
  const [y, m, d] = key.split("-").map(Number)
  return new Date(y, m - 1, d)
}

export function HistoryTokenTimeline({
  rows,
  day,
  onRefresh,
  refreshing = false,
}: {
  rows: UsageDailyRow[]
  day: number
  onRefresh?: () => void
  refreshing?: boolean
}) {
  const [metric, setMetric] = useState<TokenTimelineMetric>("tokens")
  const [metricMenuOpen, setMetricMenuOpen] = useState(false)
  const [range, setRange] = useState<TokenTimelineRange>("All Time")
  // Selection is keyed by bucket start date so a data refresh cannot silently
  // retarget an index-based pin, hover, or focus to a different bucket.
  const [pinnedKey, setPinnedKey] = useState<string | null>(null)
  const [hoverKey, setHoverKey] = useState<string | null>(null)
  const [focusKey, setFocusKey] = useState<string | null>(null)
  const columnRefs = useRef<(HTMLButtonElement | null)[]>([])
  const chartScrollRef = useRef<HTMLDivElement>(null)
  const scrollHintID = useId()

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
  const needsChartScroll = timeline.buckets.length > 90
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
    () => timeline.buckets.reduce((peak, bucket) => Math.max(peak, bucketMetricTotal(bucket)), 0) || 1,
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
  const rangeSpan = useMemo(
    () => tokenTimelineSpan(timeline, null, metric),
    [timeline, metric],
  )
  const activeBucket = active == null ? null : timeline.buckets[active]
  // The pinned bucket wins the tab stop over a stale focus position.
  const tabStop = hoverIndex ?? pinnedIndex ?? focusIndex ?? last
  const empty =
    metric === "tokens"
      ? !timeline.providers.some((provider) => provider.tokens > 0)
      : timeline.costUsd == null

  // When a long chart becomes visible, show the most recent activity. All earlier columns
  // remain reachable through horizontal scrolling or Left/Home on the chart buttons.
  useEffect(() => {
    const chart = chartScrollRef.current
    if (!empty && needsChartScroll && chart) chart.scrollLeft = chart.scrollWidth
  }, [empty, needsChartScroll, range, timeline.buckets.length])

  const changeRange = (next: TokenTimelineRange) => {
    setRange(next)
    clearSelection()
  }

  const changeMetric = (next: TokenTimelineMetric) => {
    setMetric(next)
    setMetricMenuOpen(false)
    clearSelection()
  }

  const stepFocus = (next: number) => {
    const clamped = Math.min(last, Math.max(0, next))
    const bucket = timeline.buckets[clamped]
    if (bucket) setFocusKey(timelineDayKey(bucket.date))
    columnRefs.current[clamped]?.focus()
  }

  const includedNames = rangeSpan.entries.map((entry) => entry.name)
  const info =
    includedNames.length > 0
      ? `Only includes ${includedNames.join(", ")}. ${METRIC_INFO_NOTE[metric]}`
      : METRIC_INFO_NOTE[metric]

  const rangeCaption =
    range === "All Time"
      ? timeline.firstUsageDayKey
        ? `Since ${monthYearLabel.format(parseDayKey(timeline.firstUsageDayKey))}`
        : "All Time"
      : RANGE_CAPTION[range]

  const figureMain =
    metric === "tokens"
      ? `${span.saturated ? "≥" : ""}${formatCompactTokens(span.totalTokens)}`
      : span.costUsd == null
        ? "—"
        : `${span.costIsLowerBound ? "≥" : ""}${formatMoney(span.costUsd, { sourceCurrency: "USD" })}`

  return (
    <section className="space-y-[4px]">
      <header className="flex items-center gap-1.5 px-[8px]">
        <div className="relative">
          <button
            type="button"
            className="flex items-center gap-1 rounded-[6px] font-mono text-[10px] font-semibold uppercase tracking-[0.1em] text-muted-foreground outline-none focus-visible:ring-2 focus-visible:ring-ring"
            aria-label={`Metric: ${TOKEN_TIMELINE_METRIC_TITLE[metric]}`}
            aria-expanded={metricMenuOpen}
            onClick={() => setMetricMenuOpen((o) => !o)}
          >
            {TOKEN_TIMELINE_METRIC_MICRO[metric]}
            <ChevronDown className="size-3.5 text-muted-foreground" strokeWidth={2.5} aria-hidden />
          </button>
          {metricMenuOpen ? (
            <div className="absolute left-0 top-full z-20 mt-1 min-w-[10rem] rounded-[10px] border border-hairline bg-popover p-[5px] shadow-[0_10px_30px_rgba(0,0,0,0.3)]">
              {METRICS.map((option) => (
                <button
                  key={option}
                  type="button"
                  className="flex h-[28px] w-full items-center gap-2 rounded-[6px] px-2 text-left text-[13px] transition-colors hover:bg-switch-on hover:text-white"
                  onClick={() => changeMetric(option)}
                >
                  <Check className={cn("size-3.5", option !== metric && "invisible")} aria-hidden />
                  {TOKEN_TIMELINE_METRIC_TITLE[option]}
                </button>
              ))}
            </div>
          ) : null}
        </div>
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
        {onRefresh ? (
          <button
            type="button"
            onClick={onRefresh}
            aria-disabled={refreshing}
            aria-label={refreshing ? "Refreshing history" : "Refresh History"}
            className="ml-auto flex size-6 items-center justify-center rounded-[6px] text-muted-foreground transition-colors hover:bg-control-hover hover:text-foreground focus-visible:outline-2 focus-visible:outline-ring aria-disabled:opacity-60"
          >
            <RotateCw className={cn("size-3.5", refreshing && "animate-spin")} strokeWidth={2} aria-hidden />
          </button>
        ) : null}
      </header>
      <GroupCard className="px-[14px] py-[12px]">
        {!empty ? (
          <p className="mb-[10px] flex items-baseline gap-2 leading-tight">
            <span className="text-[28px] font-light tabular-nums">{figureMain}</span>
            {metric === "tokens" ? (
              <span className="text-[13px] text-muted-foreground">tokens</span>
            ) : span.costUsd != null && span.hasEstimatedCost ? (
              <span className="text-[13px] text-muted-foreground">Est.</span>
            ) : null}
          </p>
        ) : null}
        <div className="mb-3 flex rounded-full bg-segment p-[3px]" role="group" aria-label="Period">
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
                    ? "bg-segment-selected font-semibold text-foreground shadow-[0_1px_3px_rgba(0,0,0,0.18)]"
                    : "font-medium text-muted-foreground hover:text-foreground",
                )}
                onClick={() => changeRange(choice)}
              >
                {choice}
              </button>
            )
          })}
        </div>
        {empty ? (
          <p className="py-6 text-center text-[13px] text-muted-foreground">{TOKEN_TIMELINE_METRIC_EMPTY[metric]}</p>
        ) : (
          <>
            {needsChartScroll && <p id={scrollHintID} className="mb-1 text-[11px] text-muted-foreground">Scroll horizontally to see older periods.</p>}
            <div
              ref={chartScrollRef}
              role="group"
              aria-describedby={needsChartScroll ? scrollHintID : undefined}
              aria-label={metric === "tokens" ? (timeline.weekly ? "Weekly token activity" : "Daily token activity") : timeline.weekly ? "Weekly cost activity" : "Daily cost activity"}
              className={cn("flex h-[96px] gap-[2px]", needsChartScroll && "box-content overflow-x-auto pb-1")}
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
                      needsChartScroll && "min-w-[4px] shrink-0",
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
            <div className="mt-2 flex items-baseline justify-between gap-2 whitespace-nowrap text-[12px]">
              {hoverReadout && hoverIndex != null ? (
                <>
                  <span className="font-semibold">{bucketLabel(timeline.buckets[hoverIndex])}</span>
                  <span className="shrink-0 tabular-nums text-muted-foreground">
                    {[
                      metric === "tokens" ? tokensText(hoverReadout) : costText(hoverReadout),
                      metric === "tokens" ? costText(hoverReadout) : tokensText(hoverReadout),
                    ]
                      .filter((part): part is string => part != null)
                      .join(" · ")}
                  </span>
                </>
              ) : (
                <>
                  <span className="font-semibold">{activeBucket ? bucketLabel(activeBucket) : rangeCaption}</span>
                  {metric === "tokens" ? (
                    costText(span) != null ? (
                      <span className="shrink-0 tabular-nums text-muted-foreground">{costText(span)}</span>
                    ) : null
                  ) : (
                    <span className="shrink-0 tabular-nums text-muted-foreground">{tokensText(span)}</span>
                  )}
                </>
              )}
            </div>
            <ShareBar
              className="mt-[10px]"
              slices={span.entries.map((entry) => ({
                id: entry.id,
                color: colors.get(entry.id) ?? adaptiveTotalSpendColor(entry.id),
                value: metric === "tokens" ? entry.tokens : (entry.costUsd ?? 0),
              }))}
            />
            <ul className="mt-[10px] space-y-[6px]">
              {span.entries.map((entry) => (
                <li key={entry.id} className="flex items-center gap-2 text-[13px]">
                  <span className="h-2 w-2 shrink-0 rounded-full" style={{ backgroundColor: colors.get(entry.id) ?? adaptiveTotalSpendColor(entry.id) }} />
                  <span className="min-w-0 flex-1 truncate">{entry.name}</span>
                  <span className="w-[76px] shrink-0 text-right font-medium tabular-nums text-foreground/85">
                    {metric === "tokens"
                      ? `${entry.saturated ? "≥" : ""}${formatCompactTokens(entry.tokens)}`
                      : `${entry.costIsLowerBound ? "≥" : ""}${entry.costUsd == null ? "—" : formatCompactMoney(entry.costUsd)}`}
                  </span>
                  <span className="w-[36px] shrink-0 text-right tabular-nums text-muted-foreground">{formatPercent(entry.percent)}</span>
                </li>
              ))}
            </ul>
          </>
        )}
      </GroupCard>
    </section>
  )
}
