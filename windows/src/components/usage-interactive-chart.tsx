import { useCallback, useMemo, useRef, useState } from "react"
import { timelineDayKey } from "@/lib/history-token-timeline"
import { cn, formatCountNumber } from "@/lib/utils"

export type InteractiveChartPoint = {
  key: string
  label: string
  value: number
  detail?: string
  /** Epoch ms — when set on line charts, points share a real time axis. */
  at?: number
}

export type InteractiveChartSeries = {
  id: string
  name: string
  color: string
  points: InteractiveChartPoint[]
}

export type ChartRangeKey = "1" | "7" | "14" | "30" | "all"

const DEFAULT_RANGE_OPTIONS: ChartRangeKey[] = ["1", "7", "14", "30", "all"]

const VB_W = 480
const VB_H = 160
const PAD_X = 20
const PAD_Y = 16
const INNER_W = VB_W - PAD_X * 2
const INNER_H = VB_H - PAD_Y * 2

type HoverTarget = { seriesId: string; key: string; x: number }

type UsageInteractiveChartProps = {
  series: InteractiveChartSeries[]
  mode: "line" | "bar"
  yMax?: number
  yFormat?: (value: number) => string
  emptyMessage?: string
  className?: string
  /** Override range filtering (e.g. quota snapshots keyed by epoch ms). */
  rangeFilterKey?: (key: string, rangeDays: number | null) => boolean
  /** Default selected range button. */
  defaultRange?: ChartRangeKey
  /** Which range buttons to show (e.g. daily chart includes 1d). */
  rangeOptions?: ChartRangeKey[]
}

function filterByRange(
  points: InteractiveChartPoint[],
  range: ChartRangeKey,
  rangeFilterKey?: UsageInteractiveChartProps["rangeFilterKey"]
): InteractiveChartPoint[] {
  if (range === "all" || points.length === 0) return points
  if (range === "1") {
    if (rangeFilterKey) {
      return points.filter((p) => rangeFilterKey(p.key, 1))
    }
    const today = timelineDayKey(new Date())
    return points.filter((p) => p.key === today)
  }
  const days = Number(range)
  if (rangeFilterKey) {
    return points.filter((p) => rangeFilterKey(p.key, days))
  }
  const cutoff = new Date()
  cutoff.setHours(0, 0, 0, 0)
  cutoff.setDate(cutoff.getDate() - days)
  const cutoffKey = timelineDayKey(cutoff)
  return points.filter((p) => p.key >= cutoffKey)
}

function clientXToSvgX(svg: SVGSVGElement, clientX: number): number {
  const pt = svg.createSVGPoint()
  pt.x = clientX
  pt.y = 0
  const ctm = svg.getScreenCTM()
  if (!ctm) return 0
  return pt.matrixTransform(ctm.inverse()).x
}

function timeDomain(series: InteractiveChartSeries[]): { min: number; max: number } | null {
  let min = Number.POSITIVE_INFINITY
  let max = Number.NEGATIVE_INFINITY
  let found = false
  for (const s of series) {
    for (const p of s.points) {
      if (p.at == null || !Number.isFinite(p.at)) continue
      found = true
      min = Math.min(min, p.at)
      max = Math.max(max, p.at)
    }
  }
  if (!found) return null
  if (min === max) return { min: min - 60_000, max: max + 60_000 }
  return { min, max }
}

function pointX(
  p: InteractiveChartPoint,
  index: number,
  count: number,
  domain: { min: number; max: number } | null
): number {
  if (domain && p.at != null && Number.isFinite(p.at)) {
    const span = Math.max(1, domain.max - domain.min)
    const ratio = Math.max(0, Math.min(1, (p.at - domain.min) / span))
    return PAD_X + ratio * INNER_W
  }
  if (count <= 1) return PAD_X
  return PAD_X + (index / (count - 1)) * INNER_W
}

function findNearestHover(
  series: InteractiveChartSeries[],
  svgX: number,
  domain: { min: number; max: number } | null
): HoverTarget | null {
  let best: (HoverTarget & { dist: number }) | null = null
  for (const s of series) {
    const count = s.points.length
    for (let i = 0; i < count; i++) {
      const p = s.points[i]!
      const x = pointX(p, i, count, domain)
      const dist = Math.abs(svgX - x)
      if (!best || dist < best.dist) {
        best = { seriesId: s.id, key: p.key, x, dist }
      }
    }
  }
  return best ? { seriesId: best.seriesId, key: best.key, x: best.x } : null
}

function findNearestBarHover(
  series: InteractiveChartSeries[],
  svgX: number,
  keys: string[],
): HoverTarget | null {
  if (keys.length === 0 || series.length === 0) return null
  const slotW = keys.length <= 1 ? INNER_W : INNER_W / keys.length

  let bestSlot = 0
  let bestDist = Number.POSITIVE_INFINITY
  for (let i = 0; i < keys.length; i++) {
    const centerX = PAD_X + (i + 0.5) * slotW
    const dist = Math.abs(svgX - centerX)
    if (dist < bestDist) {
      bestDist = dist
      bestSlot = i
    }
  }

  const key = keys[bestSlot]!
  const x = PAD_X + (bestSlot + 0.5) * slotW
  for (const s of series) {
    if (s.points.some((p) => p.key === key)) return { seriesId: s.id, key, x }
  }
  return null
}

function barChartDayKeys(series: InteractiveChartSeries[]): string[] {
  const keys = new Set<string>()
  for (const s of series) {
    for (const p of s.points) keys.add(p.key)
  }
  return [...keys].sort()
}

export function UsageInteractiveChart({
  series,
  mode,
  yMax,
  yFormat = (v) => `${v.toFixed(1)}%`,
  emptyMessage = "No data yet.",
  className,
  rangeFilterKey,
  defaultRange = "30",
  rangeOptions = DEFAULT_RANGE_OPTIONS,
}: UsageInteractiveChartProps) {
  const [range, setRange] = useState<ChartRangeKey>(defaultRange)
  const [hover, setHover] = useState<HoverTarget | null>(null)
  const svgRef = useRef<SVGSVGElement>(null)

  const filteredSeries = useMemo(
    () =>
      series
        .map((s) => ({
          ...s,
          points: filterByRange(s.points, range, rangeFilterKey),
        }))
        .filter((s) => s.points.length > 0),
    [series, range, rangeFilterKey]
  )

  const maxY = useMemo(() => {
    const vals = filteredSeries.flatMap((s) => s.points.map((p) => p.value))
    if (vals.length === 0) return yMax ?? 100
    return yMax ?? Math.max(1, ...vals)
  }, [filteredSeries, yMax])

  const domain = useMemo(() => timeDomain(filteredSeries), [filteredSeries])
  const barDayKeys = useMemo(
    () => (mode === "bar" ? barChartDayKeys(filteredSeries) : []),
    [filteredSeries, mode],
  )
  // Point positions and polyline strings only change with the data, range, and
  // size — recomputing them in render made every hover move re-layout the chart.
  const lineGeometry = useMemo(() => {
    const geometry = new Map<string, { poly: string; points: { x: number; y: number }[] }>()
    if (mode !== "line") return geometry
    for (const s of filteredSeries) {
      const pts = s.points
      const points = pts.map((p, i) => ({
        x: pointX(p, i, pts.length, domain),
        y: VB_H - PAD_Y - (p.value / maxY) * INNER_H,
      }))
      geometry.set(s.id, {
        poly: points.map((point) => `${point.x.toFixed(1)},${point.y.toFixed(1)}`).join(" "),
        points,
      })
    }
    return geometry
  }, [filteredSeries, domain, maxY, mode])
  const barDayIndex = useMemo(
    () => new Map(barDayKeys.map((key, index) => [key, index])),
    [barDayKeys],
  )
  const pointIndexBySeries = useMemo(() => {
    const bySeries = new Map<string, Map<string, number>>()
    if (mode !== "bar") return bySeries
    for (const s of filteredSeries) {
      const indexByKey = new Map<string, number>()
      s.points.forEach((point, index) => indexByKey.set(point.key, index))
      bySeries.set(s.id, indexByKey)
    }
    return bySeries
  }, [filteredSeries, mode])

  const onPointer = useCallback(
    (clientX: number) => {
      const svg = svgRef.current
      if (!svg || filteredSeries.length === 0) return
      const svgX = clientXToSvgX(svg, clientX)
      const hit =
        mode === "bar"
          ? findNearestBarHover(filteredSeries, svgX, barDayKeys)
          : findNearestHover(filteredSeries, svgX, domain)
      if (!hit) return
      // Moving inside the same bar or nearest point should not re-render the chart.
      setHover((previous) =>
        previous && previous.seriesId === hit.seriesId && previous.key === hit.key ? previous : hit
      )
    },
    [filteredSeries, domain, mode, barDayKeys],
  )

  const hasAnyData = series.some((s) => s.points.length > 0)
  if (!hasAnyData) {
    return (
      <p className={cn("text-xs text-muted-foreground rounded-md border border-border bg-muted/30 px-3 py-2", className)}>
        {emptyMessage}
      </p>
    )
  }
  if (filteredSeries.length === 0) {
    return (
      <div className={cn("rounded-md border border-border bg-muted/20 p-3 space-y-2", className)}>
        <div className="flex flex-wrap gap-1">
          {rangeOptions.map((key) => (
            <button
              key={key}
              type="button"
              onClick={() => setRange(key)}
              className={cn(
                "rounded-md px-2 py-0.5 text-[11px] font-medium transition-colors",
                range === key
                  ? "bg-primary text-primary-foreground"
                  : "bg-muted text-muted-foreground hover:text-foreground"
              )}
            >
              {key === "all" ? "All" : `${key}d`}
            </button>
          ))}
        </div>
        <p className="text-xs text-muted-foreground">
          No data in this range{range === "1" ? " (today only — refresh providers to capture today)" : ""}.
        </p>
      </div>
    )
  }

  const active = hover
    ? filteredSeries.find((s) => s.id === hover.seriesId)?.points.find((p) => p.key === hover.key)
    : undefined

  return (
    <div className={cn("rounded-md border border-border bg-muted/20 p-3 space-y-2", className)}>
      <div className="flex flex-wrap items-center justify-between gap-2">
        <div className="flex flex-wrap gap-1">
          {rangeOptions.map((key) => (
            <button
              key={key}
              type="button"
              onClick={() => setRange(key)}
              className={cn(
                "rounded-md px-2 py-0.5 text-[11px] font-medium transition-colors",
                range === key
                  ? "bg-primary text-primary-foreground"
                  : "bg-muted text-muted-foreground hover:text-foreground"
              )}
            >
              {key === "all" ? "All" : `${key}d`}
            </button>
          ))}
        </div>
        <div className="text-[11px] tabular-nums text-muted-foreground min-h-[1rem]">
          {active ? (
            <span>
              <span className="text-foreground font-medium">{active.label}</span>
              {" · "}
              {yFormat(active.value)}
              {active.detail ? ` · ${active.detail}` : ""}
            </span>
          ) : range === "1" && mode === "bar" ? (
            <span>Today so far — one bar per account</span>
          ) : (
            <span>Hover or drag across the chart</span>
          )}
        </div>
      </div>

      <svg
        ref={svgRef}
        viewBox={`0 0 ${VB_W} ${VB_H}`}
        preserveAspectRatio="none"
        className="w-full h-[180px] touch-none select-none"
        role="img"
        onMouseLeave={() => setHover(null)}
        onMouseMove={(e) => onPointer(e.clientX)}
        onTouchMove={(e) => {
          const touch = e.touches[0]
          if (touch) onPointer(touch.clientX)
        }}
      >
        <line
          x1={PAD_X}
          y1={VB_H - PAD_Y}
          x2={VB_W - PAD_X}
          y2={VB_H - PAD_Y}
          stroke="var(--border)"
          strokeWidth={1}
        />
        <text x={PAD_X} y={PAD_Y - 2} fontSize={10} className="fill-muted-foreground">
          {yFormat(maxY)}
        </text>
        <text x={PAD_X} y={VB_H - 2} fontSize={10} className="fill-muted-foreground">
          {yFormat(0)}
        </text>

        {filteredSeries.map((s, seriesIndex) => {
          const pts = s.points
          if (pts.length === 0) return null

          if (mode === "line") {
            const geometry = lineGeometry.get(s.id)
            if (!geometry) return null
            return (
              <g key={s.id}>
                <polyline
                  fill="none"
                  stroke={s.color}
                  strokeWidth={2.5}
                  strokeLinejoin="round"
                  strokeLinecap="round"
                  points={geometry.poly}
                />
                {pts.map((p, i) => {
                  const point = geometry.points[i]!
                  const activePoint = hover?.seriesId === s.id && hover.key === p.key
                  return (
                    <circle
                      key={`${s.id}-${i}-${p.key}`}
                      cx={point.x}
                      cy={point.y}
                      r={activePoint ? 5 : 3}
                      fill={s.color}
                      opacity={activePoint ? 1 : 0.85}
                    />
                  )
                })}
              </g>
            )
          }

          const slotCount = barDayKeys.length
          const singleDaySlot = slotCount === 1
          const slotW = singleDaySlot ? INNER_W : INNER_W / Math.max(1, slotCount)
          const gap = singleDaySlot ? 0 : Math.min(3, slotW * 0.2)
          const seriesCount = filteredSeries.length
          const indexByKey = pointIndexBySeries.get(s.id)
          if (!indexByKey) return null

          let slotInnerW: number
          let barInnerW: number
          if (singleDaySlot) {
            const groupW = Math.min(INNER_W * 0.72, Math.max(48, seriesCount * 28))
            barInnerW = Math.max(4, (groupW - Math.max(0, seriesCount - 1) * 2) / seriesCount)
            slotInnerW = groupW
          } else {
            slotInnerW = Math.max(2, slotW - gap)
            barInnerW = Math.max(2, (slotInnerW - Math.max(0, seriesCount - 1) * 1) / seriesCount)
          }

          return (
            <g key={s.id}>
              {barDayKeys.map((dayKey) => {
                const i = indexByKey.get(dayKey)
                if (i == null) return null
                const p = s.points[i]!
                const val = p.value
                const h = val > 0 ? Math.max(2, (val / maxY) * INNER_H) : 1
                const slotIndex = barDayIndex.get(dayKey)!
                const slotX = singleDaySlot
                  ? PAD_X + (INNER_W - slotInnerW) / 2
                  : PAD_X + slotIndex * slotW + gap / 2
                const groupPad = singleDaySlot ? 0 : Math.max(0, (slotInnerW - barInnerW * seriesCount) / 2)
                const x = slotX + groupPad + seriesIndex * (barInnerW + (singleDaySlot ? 2 : 1))
                const y = VB_H - PAD_Y - h
                const activeBar = hover?.seriesId === s.id && hover.key === dayKey
                return (
                  <rect
                    key={`${s.id}-${dayKey}`}
                    x={x}
                    y={y}
                    width={barInnerW}
                    height={h}
                    rx={2}
                    fill={s.color}
                    opacity={activeBar ? 1 : 0.8}
                  />
                )
              })}
            </g>
          )
        })}

        {hover && active ? (
          <line
            x1={hover.x}
            y1={PAD_Y}
            x2={hover.x}
            y2={VB_H - PAD_Y}
            stroke="var(--foreground)"
            strokeOpacity={0.25}
            strokeDasharray="3 3"
          />
        ) : null}
      </svg>

      <div className="flex flex-wrap gap-x-3 gap-y-1 text-[11px] text-foreground/85">
        {filteredSeries.map((s) => (
          <span key={s.id} className="inline-flex items-center gap-1">
            <span className="inline-block h-2 w-2 shrink-0 rounded-full" style={{ background: s.color }} aria-hidden />
            <span>{s.name}</span>
          </span>
        ))}
      </div>
    </div>
  )
}

export function formatTokenValue(value: number): string {
  return `${formatCountNumber(value)} tok`
}
