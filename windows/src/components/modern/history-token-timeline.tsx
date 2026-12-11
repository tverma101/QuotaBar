import { useMemo, useState } from "react"
import { GroupCard } from "@/components/modern/mac-ui"
import type { UsageDailyRow } from "@/lib/usage-daily"
import { formatCompactTokens } from "@/lib/usage-history-summary"
import { buildTokenTimeline, TOKEN_TIMELINE_RANGES, type TokenTimelineRange } from "@/lib/history-token-timeline"
import { adaptiveTotalSpendColor } from "@/lib/total-spend"
import { cn } from "@/lib/utils"

const dateLabel = new Intl.DateTimeFormat(undefined, { month: "short", day: "numeric" })
const bounds = { left: 36, right: 316, top: 8, bottom: 107 }

export function HistoryTokenTimeline({ rows, day }: { rows: UsageDailyRow[]; day: number }) {
  const [range, setRange] = useState<TokenTimelineRange>("All Time")
  const [selection, setSelection] = useState<number | null>(null)
  const [hover, setHover] = useState<number | null>(null)
  const timeline = useMemo(() => buildTokenTimeline(rows, new Date(day), range), [rows, day, range])
  const last = timeline.buckets.length - 1
  const max = useMemo(() => timeline.buckets.reduce((peak, row) => Math.max(peak, ...row.values.values()), 1), [timeline])
  const index = Math.min(last, hover ?? selection ?? last)
  const active = timeline.buckets[index]
  const span = bounds.right - bounds.left
  const x = (i: number) => last === 0 ? bounds.left + span / 2 : bounds.left + span * (i / last)
  const y = (value: number) => bounds.bottom - (bounds.bottom - bounds.top) * (value / max)
  const name = timeline.weekly ? "Weekly Tokens" : "Daily Tokens"
  const ticks = last > 2 ? [0, Math.round(last / 2), last] : [...timeline.buckets.keys()]
  const shapes = useMemo(() => timeline.providers.map(provider => {
    const points = timeline.buckets.map((bucket, i) => [x(i), y(bucket.values.get(provider.id) ?? 0)])
    // A cubic interpolation with horizontal tangents stays inside the adjoining token totals.
    const line = points.map(([px, py], i) => {
      if (i === 0) return `M${px},${py}`
      const [priorX, priorY] = points[i - 1]
      const mid = (priorX + px) / 2
      return ` C${mid},${priorY} ${mid},${py} ${px},${py}`
    }).join("")
    return { ...provider, color: adaptiveTotalSpendColor(provider.id), line }
  }), [timeline, max])

  const pointerIndex = (clientX: number, svg: SVGSVGElement) => {
    const rect = svg.getBoundingClientRect()
    if (rect.width <= 0) return index
    const local = (clientX - rect.left) / rect.width * 320
    return Math.min(last, Math.max(0, Math.round((local - bounds.left) / span * last)))
  }
  const startLabel = dateLabel.format(active.date)
  const endLabel = dateLabel.format(active.end)

  return <GroupCard className="space-y-2 px-[14px] py-[12px]">
    <h3 className="text-[13px] font-semibold">Token Activity</h3>
    <div aria-label="Period" role="group" className="flex rounded-full bg-segment p-[3px]">
      {TOKEN_TIMELINE_RANGES.map(choice => <button key={choice} type="button" aria-pressed={range === choice}
        onClick={() => { setRange(choice); setSelection(null); setHover(null) }}
        className={cn("flex-1 rounded-full py-[3px] text-[12px] font-medium outline-none focus-visible:ring-2 focus-visible:ring-ring",
          range === choice ? "bg-segment-selected font-semibold text-foreground" : "text-muted-foreground hover:text-foreground")}>
        {choice}
      </button>)}
    </div>
    {shapes.length === 0 ? <p className="py-10 text-center text-[12px] text-muted-foreground">No Recorded Tokens in This Period</p> : <>
      <svg viewBox="0 0 320 126" preserveAspectRatio="none" className="h-[132px] w-full select-none outline-none focus-visible:ring-2 focus-visible:ring-ring"
        role="slider" tabIndex={0} aria-label={`${name} by Provider`} aria-valuemin={1} aria-valuemax={last + 1} aria-valuenow={index + 1}
        aria-valuetext={`${startLabel}${startLabel === endLabel ? "" : `–${endLabel}`}. ${shapes.map(p => `${p.name} ${formatCompactTokens(active.values.get(p.id) ?? 0)} tokens`).join(", ")}`}
        onPointerMove={event => setHover(pointerIndex(event.clientX, event.currentTarget))}
        onPointerLeave={() => setHover(null)}
        onClick={event => setSelection(pointerIndex(event.clientX, event.currentTarget))}
        onKeyDown={event => {
          const delta = event.key === "ArrowLeft" || event.key === "ArrowDown" ? -1 : event.key === "ArrowRight" || event.key === "ArrowUp" ? 1 : 0
          if (!delta && event.key !== "Home" && event.key !== "End") return
          event.preventDefault()
          setHover(null)
          setSelection(event.key === "Home" ? 0 : event.key === "End" ? last : Math.max(0, Math.min(last, index + delta)))
        }}>
        {[0, 1 / 3, 2 / 3, 1].map(part => <g key={part}>
          <line x1={bounds.left} x2={bounds.right} y1={y(max * part)} y2={y(max * part)} stroke="var(--border)" />
          <text x={bounds.left - 5} y={y(max * part) + 3} textAnchor="end" fontSize={8} className="fill-muted-foreground">{formatCompactTokens(max * part)}</text>
        </g>)}
        {shapes.map(shape => <g key={shape.id}>
          <path d={`${shape.line} L${x(last)},${bounds.bottom} L${x(0)},${bounds.bottom} Z`} fill={shape.color} opacity={0.10} />
          <path d={shape.line} stroke={shape.color} fill="none" strokeWidth={1.5} strokeLinecap="round" vectorEffect="non-scaling-stroke" />
        </g>)}
        <line x1={x(index)} x2={x(index)} y1={bounds.top} y2={bounds.bottom} stroke="var(--muted-foreground)" strokeDasharray="2 3" opacity={0.6} />
        {shapes.map(shape => active.values.has(shape.id) && <circle key={shape.id} cx={x(index)} cy={y(active.values.get(shape.id)!)} r={2.4} fill={shape.color} />)}
        {ticks.map(i => <text key={i} x={x(i)} y={122} textAnchor={i === 0 && last > 0 ? "start" : i === last && last > 0 ? "end" : "middle"}
          fontSize={8} className="fill-muted-foreground">{dateLabel.format(timeline.buckets[i].end)}</text>)}
      </svg>
      <div className="flex justify-between gap-2 text-[11px]">
        <span className="font-semibold">{startLabel === endLabel ? startLabel : `${startLabel}–${endLabel}`}</span>
        <span className="text-muted-foreground">{name}</span>
      </div>
      <div className="grid grid-cols-[repeat(auto-fit,minmax(105px,1fr))] gap-x-3 gap-y-1">
        {shapes.map(shape => <div key={shape.id} className="flex min-w-0 items-center gap-1.5 text-[11px]">
          <span className="size-1.5 shrink-0 rounded-[2px]" style={{ backgroundColor: shape.color }} aria-hidden />
          <span className="min-w-0 flex-1 truncate text-muted-foreground">{shape.name}</span>
          <span className="tabular-nums">{formatCompactTokens(active.values.get(shape.id) ?? 0)}</span>
        </div>)}
      </div>
    </>}
  </GroupCard>
}
