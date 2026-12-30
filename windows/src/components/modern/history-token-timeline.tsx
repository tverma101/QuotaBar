import { useEffect, useId, useLayoutEffect, useMemo, useRef, useState, type ReactNode } from "react"
import { Info } from "lucide-react"
import { Tooltip, TooltipContent, TooltipTrigger } from "@/components/ui/tooltip"
import { GroupCard } from "@/components/modern/mac-ui"
import { PeriodSegments } from "@/components/modern/period-segments"
import { SpendHero } from "@/components/modern/spend-hero"
import { useSpendFocus } from "@/hooks/app/use-spend-focus"
import type { UsageDailyRow } from "@/lib/usage-daily"
import { formatCompactMoney, formatCountNumber, formatMoney, getEffectiveIntlLocale } from "@/lib/locale-format"
import { formatCompactTokens, conservativeTokenDisplayValue } from "@/lib/usage-history-summary"
import {
  TOKEN_TIMELINE_RANGES,
  indexTokenTimeline,
  selectedUsageRows,
  tokenTimelineFromIndex,
  isSaturatedTokenCount,
  timelineDayKey,
  tokenTimelineRows,
  tokenTimelineSpan,
  type TokenTimelineBucket,
  type TokenTimelineRange,
} from "@/lib/history-token-timeline"
import { TOTAL_SPEND_METRIC_TITLE, adaptiveTotalSpendColor } from "@/lib/total-spend"
import { cn } from "@/lib/utils"
import { CopyUsageCard } from "@/components/modern/copy-usage-card"
import { historyShareChart, spendShareCard } from "@/lib/usage-share-card"
import { providerFamily } from "@/lib/provider-family"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"

// Keep even a long, dense chart's narrowest columns individually visible. The outer
// viewport scrolls rather than squeezing columns down to a handful of subpixels.
const MIN_COLUMN_WIDTH = 6
const COLUMN_GAP = 2

type ScrollAnchor = { key: string; offset: number }
type ChartGeometry = { viewportWidth: number; scrollWidth: number }

function viewportEdge(chart: HTMLElement): number {
  return chart.getBoundingClientRect().left + chart.clientLeft
}

function bucketAt(content: HTMLElement, index: number): HTMLElement {
  return content.children[index] as HTMLElement
}

// Locate the first visible bucket in chronological order (binary search, not a layout read of
// every historical button on each scroll event). Record its date, not a raw scroll pixel.
function visibleAnchor(chart: HTMLElement, content: HTMLElement): ScrollAnchor | null {
  const edge = viewportEdge(chart)
  let low = 0
  let high = content.children.length
  while (low < high) {
    const mid = (low + high) >>> 1
    if (bucketAt(content, mid).getBoundingClientRect().right <= edge) low = mid + 1
    else high = mid
  }
  if (low === content.children.length) return null
  const bucket = bucketAt(content, low)
  return { key: bucket.dataset.bucketKey!, offset: edge - bucket.getBoundingClientRect().left }
}

function anchorPosition(chart: HTMLElement, content: HTMLElement, anchor: ScrollAnchor): number | null {
  const count = content.children.length
  if (count === 0) return null
  let low = 0
  let high = count
  while (low < high) {
    const mid = (low + high) >>> 1
    if (bucketAt(content, mid).dataset.bucketKey! < anchor.key) low = mid + 1
    else high = mid
  }
  // The date may disappear or weekly boundaries move after a refresh. Use the nearest
  // remaining bucket instead of abruptly jumping back to the newest one.
  let index = Math.min(low, count - 1)
  if (low > 0 && low < count) {
    const target = Date.parse(anchor.key)
    const before = Date.parse(bucketAt(content, low - 1).dataset.bucketKey!)
    const after = Date.parse(bucketAt(content, low).dataset.bucketKey!)
    if (target - before <= after - target) index = low - 1
  }
  const rect = bucketAt(content, index).getBoundingClientRect()
  const offset = Math.max(-COLUMN_GAP, Math.min(anchor.offset, Math.max(0, rect.width - 1)))
  return chart.scrollLeft + rect.left - viewportEdge(chart) + offset
}

type DateLabels = { day: Intl.DateTimeFormat; monthYear: Intl.DateTimeFormat }
const dateLabelsByLocale = new Map<string, DateLabels>()

function dateLabels(): DateLabels {
  const locale = getEffectiveIntlLocale()
  let labels = dateLabelsByLocale.get(locale)
  if (!labels) {
    labels = {
      day: new Intl.DateTimeFormat(locale, { month: "short", day: "numeric" }),
      monthYear: new Intl.DateTimeFormat(locale, { month: "short", year: "numeric" }),
    }
    dateLabelsByLocale.set(locale, labels)
  }
  return labels
}

const RANGE_CAPTION: Record<Exclude<TokenTimelineRange, "All Time">, string> = {
  "30 Days": "Last 30 Days",
  "90 Days": "Last 90 Days",
}

const INFO_NOTE =
  "Confirmed billing is shown when available; ≈ marks estimates or unverified costs. Known subtotals are shown when cost data is incomplete. Saturated token totals are lower bounds."

function bucketLabel(bucket: TokenTimelineBucket): string {
  const start = dateLabels().day.format(bucket.date)
  const end = dateLabels().day.format(bucket.end)
  return start === end ? start : `${start} – ${end}`
}

type TimelineSpan = ReturnType<typeof tokenTimelineSpan>

function tokensText(span: TimelineSpan): string {
  return `${span.saturated || span.historyOverlap ? "≥" : ""}${formatCompactTokens(span.totalTokens, span.saturated || span.historyOverlap === true)} tokens`
}

function costText(span: TimelineSpan): string | null {
  if (span.costUsd == null) return null
  return `${span.historyOverlap ? "~" : span.costIsLowerBound ? "≥" : ""}${formatCompactMoney(span.costUsd)}${span.hasEstimatedCost ? " Est." : ""}`
}

function parseDayKey(key: string): Date {
  const [y, m, d] = key.split("-").map(Number)
  return new Date(y, m - 1, d)
}

export function HistoryTokenTimeline({
  rows, day, providerName, children,
}: {
  rows: UsageDailyRow[]
  day: number
  providerName?: (id: string) => string
  children?: (rows: UsageDailyRow[], title: string, pinned: boolean) => ReactNode
}) {
  const { focus: metric, swapFocus } = useSpendFocus()
  const [range, setRange] = useState<TokenTimelineRange>("All Time")
  // Selection is keyed by bucket start date so a data refresh cannot silently
  // retarget an index-based pin, hover, or focus to a different bucket.
  const [pin, setPin] = useState<{ key: string; end: number } | null>(null)
  const [hoverKey, setHoverKey] = useState<string | null>(null)
  const [focusKey, setFocusKey] = useState<string | null>(null)
  const columnRefs = useRef<(HTMLButtonElement | null)[]>([])
  const chartRef = useRef<HTMLDivElement>(null)
  const chartContentRef = useRef<HTMLDivElement>(null)
  const scrollHintID = useId()
  const [chartOverflows, setChartOverflows] = useState(false)
  const followLatest = useRef(true)
  const anchorRef = useRef<ScrollAnchor | null>(null)
  const geometryRef = useRef<ChartGeometry | null>(null)

  const clearSelection = () => {
    setPin(null)
    setHoverKey(null)
    setFocusKey(null)
  }

  const index = useMemo(() => indexTokenTimeline(rows, new Date(day)), [rows, day])
  const timeline = useMemo(() => tokenTimelineFromIndex(index, range), [index, range])
  const last = Math.max(0, timeline.buckets.length - 1)
  const indices = useMemo(() => new Map(timeline.buckets.map((bucket, index) => [timelineDayKey(bucket.date), index])), [timeline])
  const indexForKey = (key: string | null): number | null => key === null ? null : indices.get(key) ?? null
  // A refreshed day keeps its pin. A daily/weekly regroup must not silently
  // repurpose a pin for a different span with the same start date.
  const candidate = indexForKey(pin?.key ?? null)
  const pinnedIndex = candidate != null && timeline.buckets[candidate].end.getTime() === pin?.end ? candidate : null
  useEffect(() => {
    if (pin && pinnedIndex == null) setPin(null)
  }, [pin, pinnedIndex])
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
  const activeBucket = active == null ? null : timeline.buckets[active]
  const showDetails = Boolean(children)
  const detailRows = useMemo(() => showDetails ? selectedUsageRows(index, range, activeBucket) : [],
    [showDetails, index, range, activeBucket])
  // The pinned bucket wins the tab stop over a stale focus position.
  const tabStop = hoverIndex ?? pinnedIndex ?? focusIndex ?? last
  const empty = !timeline.providers.some((provider) => provider.tokens > 0 || provider.costUsd != null)

  const chartMinWidth = timeline.buckets.length * MIN_COLUMN_WIDTH
    + Math.max(0, timeline.buckets.length - 1) * COLUMN_GAP

  useLayoutEffect(() => {
    const chart = chartRef.current
    const content = chartContentRef.current
    if (!chart || !content) {
      // Empty ranges have no scroll viewport. When data returns, start at the newest period.
      followLatest.current = true
      anchorRef.current = null
      geometryRef.current = null
      setChartOverflows(false)
      return
    }

    let active = true
    const updateViewport = () => {
      if (!active) return
      const geometry = { viewportWidth: chart.clientWidth, scrollWidth: chart.scrollWidth }
      geometryRef.current = geometry
      const end = Math.max(0, geometry.scrollWidth - geometry.viewportWidth)
      setChartOverflows(end > 0)
      // A first render, range change, or resize while at the end follows the newest bucket.
      // When browsing older history, restore the actual date at the left edge even if a
      // backfill prepended buckets or the panel changed the width of every column.
      const position = followLatest.current
        ? end
        : anchorRef.current ? anchorPosition(chart, content, anchorRef.current) : null
      if (position != null) chart.scrollLeft = Math.max(0, Math.min(end, position))
      if (end === 0) followLatest.current = true
      anchorRef.current = visibleAnchor(chart, content)
    }

    updateViewport()
    const observer = new ResizeObserver(updateViewport)
    observer.observe(chart)
    observer.observe(content)
    return () => {
      active = false
      observer.disconnect()
    }
  }, [empty, range, timeline])

  const changeRange = (next: TokenTimelineRange) => {
    if (next !== range) {
      followLatest.current = true
      anchorRef.current = null
    }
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
        ? `Since ${dateLabels().monthYear.format(parseDayKey(timeline.firstUsageDayKey))}`
        : "All Time"
      : RANGE_CAPTION[range]

  const totals = {
    tokens: span.totalTokens > 0 ? { value: span.totalTokens, lowerBound: span.saturated || span.historyOverlap === true } : null,
    cost: span.costUsd != null ? { value: span.costUsd, lowerBound: span.costIsLowerBound && !span.historyOverlap,
      estimated: span.hasEstimatedCost, ...(span.historyOverlap ? {uncertain:true} : {}) } : null,
  }
  const legend = tokenTimelineRows(timeline, active, metric, (id) => colors.get(id) ?? adaptiveTotalSpendColor(id))
  const exact = [
    totals.cost ? `${span.historyOverlap ? "~" : totals.cost.lowerBound ? "≥" : ""}${formatMoney(totals.cost.value, { sourceCurrency: "USD" })}${totals.cost.estimated ? " Est." : ""}` : null,
    totals.tokens ? `${totals.tokens.lowerBound ? "≥" : ""}${formatCountNumber(conservativeTokenDisplayValue(totals.tokens.value, totals.tokens.lowerBound))} tokens` : null,
  ].filter((part) => part != null).join(" · ")

  const periodPicker = <PeriodSegments options={TOKEN_TIMELINE_RANGES} selected={range} onSelect={changeRange} />

  return (
    <>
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
        {!empty ? (
          <CopyUsageCard label="Copy Usage History Screenshot" card={() => spendShareCard({
            title: "Usage History",
            period: activeBucket ? bucketLabel(activeBucket) : rangeCaption,
            totals, rows: legend, focus: metric,
            chart: historyShareChart(activeBucket ? [activeBucket] : timeline.buckets, metric, colors),
            nameFor: (row) => useAppPreferencesStore.getState().showAccountIdentity
              ? row.name : providerName?.(row.id) ?? providerFamily(row.id),
          })} />
        ) : null}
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
            <div>
              {chartOverflows ? (
                <p id={scrollHintID} className="mb-1 text-[11px] text-muted-foreground">
                  Scroll horizontally to see older periods.
                </p>
              ) : null}
              <div
                ref={chartRef}
                dir="ltr"
                role="group"
                aria-describedby={chartOverflows ? scrollHintID : undefined}
                aria-label={metric === "tokens" ? (timeline.weekly ? "Weekly token activity" : "Daily token activity") : timeline.weekly ? "Weekly cost activity" : "Daily cost activity"}
                className="min-w-0 max-w-full overflow-x-auto"
                onScroll={(event) => {
                  const chart = event.currentTarget
                  const geometry = geometryRef.current
                  // A browser-induced scroll clamp during resize may arrive before the
                  // observer. Do not overwrite the old anchor with the new geometry.
                  if (!geometry || geometry.viewportWidth !== chart.clientWidth
                    || geometry.scrollWidth !== chart.scrollWidth) return
                  followLatest.current = chart.scrollWidth - chart.clientWidth - chart.scrollLeft <= 1
                  if (chartContentRef.current) anchorRef.current = visibleAnchor(chart, chartContentRef.current)
                }}
              >
                <div
                  ref={chartContentRef}
                  className="flex h-[96px] gap-[2px]"
                  style={{ minWidth: `max(100%, ${chartMinWidth}px)` }}
                >
                  {timeline.buckets.map((bucket, index) => {
                    const total = bucketMetricTotal(bucket)
                    const label = bucketLabel(bucket)
                    const bucketKey = timelineDayKey(bucket.date)
                    const tokensTotal = [...bucket.values.values()].reduce((a, b) => a + b, 0)
                    const bucketSaturated = bucket.saturated.size > 0 || isSaturatedTokenCount(tokensTotal) || Boolean(bucket.historyOverlap?.size)
                    const columnLabel =
                      metric === "tokens"
                        ? `${label}: ${bucketSaturated ? "≥" : ""}${formatCompactTokens(total, bucketSaturated)} tokens`
                        : bucket.costUsd == null
                          ? `${label}: No cost data`
                          : `${label}: ${bucket.historyOverlap?.size ? "~" : bucket.costIsLowerBound ? "≥" : ""}${formatCompactMoney(total)}${bucket.hasEstimatedCost ? " estimated" : ""}`
                    return (
                      <button
                        key={bucketKey}
                        type="button"
                        data-bucket-key={bucketKey}
                        ref={(el) => {
                          columnRefs.current[index] = el
                        }}
                        tabIndex={index === tabStop ? 0 : -1}
                        aria-pressed={pinnedIndex === index}
                        aria-label={columnLabel}
                        className={cn(
                          "flex h-full min-w-0 flex-1 items-end rounded-[3px] outline-none transition-opacity focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-ring",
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
                        onClick={() => setPin(pinnedIndex === index ? null : { key: bucketKey, end: bucket.end.getTime() })}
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
              </div>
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
              ) : activeBucket ? (
                <button type="button" className="rounded text-[12px] font-medium text-primary focus-visible:ring-2 focus-visible:ring-ring"
                  onClick={clearSelection}>Back to {range}</button>
              ) : null}
            </div>
          </SpendHero>
        )}
      </GroupCard>
    </section>
    {children?.(detailRows, activeBucket ? bucketLabel(activeBucket) : rangeCaption, !!activeBucket)}
    </>
  )
}
