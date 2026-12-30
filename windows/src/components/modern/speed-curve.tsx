import { useEffect, useMemo, useRef, useState } from "react"
import { formatReading, SPEED_FOCUS_TITLE, type SpeedFocus } from "@/lib/generation-speed"
import { SpeedPlot, smoothPath, speedAxisTicks, type SpeedCurve } from "@/lib/generation-speed-curve"
import { getEffectiveIntlLocale } from "@/lib/locale-format"

const HEIGHT = 90
const DEFAULT_WIDTH = 304

type CurveLabel = {
  name: string
  strong: boolean
  value: string
  point: { x: number; y: number }
  x: number
  y: number
  width: number
}

type TextSpot = { x: number; y: number }

/** Close enough to place 10px labels without measuring them in the DOM. */
const textWidth = (text: string) => text.length * 5.4

/**
 * A Token Speed card's line: the shown model's readings across the period, with the fastest and slowest
 * moments named and its headline value dashed. Moving the pointer along it reads any moment.
 */
export function SpeedCurveChart({ curve, focus, typical }: { curve: SpeedCurve; focus: SpeedFocus; typical: number }) {
  const ref = useRef<SVGSVGElement>(null)
  const [width, setWidth] = useState(DEFAULT_WIDTH)
  const [hovered, setHovered] = useState<number | null>(null)

  useEffect(() => {
    const element = ref.current
    if (!element || typeof ResizeObserver === "undefined") return
    const observer = new ResizeObserver(([entry]) => {
      if (entry && entry.contentRect.width > 0) setWidth(entry.contentRect.width)
    })
    observer.observe(element)
    return () => observer.disconnect()
  }, [])
  useEffect(() => setHovered(null), [curve])

  const locale = getEffectiveIntlLocale()
  const plot = useMemo(() => new SpeedPlot(curve, focus, typical, width), [curve, focus, typical, width])
  const ticks = useMemo(() => speedAxisTicks(curve, locale), [curve, locale])
  const extremes = useMemo(() => curve.extremes(focus), [curve, focus])
  // Build the date formatter once per curve shape instead of on every pointer move.
  const when = useMemo(() => {
    const formatter = new Intl.DateTimeFormat(
      locale,
      curve.days <= 1.1
        ? { hour: "numeric", minute: "2-digit" }
        : curve.days <= 8
          ? { weekday: "short", hour: "numeric" }
          : { month: "short", day: "numeric" },
    )
    return (ms: number) => formatter.format(ms)
  }, [locale, curve.days])
  const typicalName = focus === "speed" ? "typical" : "average"
  const { labels, typicalSpot } = useMemo((): { labels: CurveLabel[]; typicalSpot: TextSpot | null } => {
    if (!extremes) return { labels: [], typicalSpot: null }
    const readAt = (index: number) => formatReading(curve.samples[index]![focus], focus)
    const clampText = (x: number, text: string) => {
      const half = textWidth(text) / 2
      return Math.min(Math.max(x, half), Math.max(half, width - half))
    }
    // When both ends read the same there is no fastest moment to point at.
    const varies = readAt(extremes.fastest) !== readAt(extremes.slowest)
    const labels = varies
      ? [
          { index: extremes.fastest, name: "fastest", strong: true },
          { index: extremes.slowest, name: "slowest", strong: false },
        ].map(({ index, name, strong }) => {
          const point = plot.points[index]!
          const text = `${readAt(index)} ${name}`
          // Higher on the graph is fast for speed and slow for reply time, so side follows height.
          const above = (focus === "speed") === strong
          return { name, strong, value: readAt(index), point, x: clampText(point.x, text), y: point.y + (above ? -12 : 12), width: textWidth(text) }
        })
      : []
    // On a steady line everything is typical, and the word would only crowd it.
    const typicalSpot = varies && plot.lineHeight >= 12 ? plot.openSpot(textWidth(typicalName), labels) : null
    return { labels, typicalSpot }
  }, [extremes, plot, focus, width, curve, typicalName, locale])
  if (!extremes) return null

  const read = (index: number) => formatReading(curve.samples[index]![focus], focus)
  const clamp = (x: number, text: string) => {
    const half = textWidth(text) / 2
    return Math.min(Math.max(x, half), Math.max(half, width - half))
  }
  const hoveredMs = hovered == null ? null : curve.samples[hovered]!.ms
  const hoveredPoint = hovered == null ? null : plot.points[hovered]
  const hoveredX = hovered == null ? 0 : plot.x(hovered / Math.max(1, curve.samples.length - 1))
  const hoveredValue = hovered == null ? "" : hoveredPoint ? read(hovered) : "No replies"
  const hoveredWhen = hoveredMs == null ? "" : when(hoveredMs)

  return (
    <svg
      ref={ref}
      role="img"
      aria-label={`${SPEED_FOCUS_TITLE[focus]} Over Time. Fastest ${read(extremes.fastest)} ${when(curve.samples[extremes.fastest]!.ms)}, slowest ${read(extremes.slowest)} ${when(curve.samples[extremes.slowest]!.ms)}, ${typicalName} ${formatReading(typical, focus)}`}
      width="100%"
      height={HEIGHT}
      className="block text-[10px] tabular-nums"
      onPointerMove={(event) => setHovered(plot.indexAt(event.clientX - event.currentTarget.getBoundingClientRect().left))}
      onPointerLeave={() => setHovered(null)}
    >
      <line x1={0} x2={width} y1={plot.typicalY} y2={plot.typicalY} className="stroke-foreground/30" strokeDasharray="2 4" />
      {plot.runs.slice(1).map((run, index) => {
        const before = plot.runs[index]!
        const from = before[before.length - 1]!
        return (
          <line key={index} x1={from.x} y1={from.y} x2={run[0]!.x} y2={run[0]!.y} className="stroke-meter-normal/60"
            strokeWidth={1.5} strokeLinecap="round" strokeDasharray="1 4" />
        )
      })}
      {plot.runs.map((run, index) =>
        run.length === 1 ? (
          <circle key={index} cx={run[0]!.x} cy={run[0]!.y} r={3} className="fill-meter-normal" />
        ) : (
          <path key={index} d={smoothPath(run)} className="fill-none stroke-meter-normal" strokeWidth={2.25} strokeLinecap="round" strokeLinejoin="round" />
        ),
      )}
      {labels.map((label) => (
        <circle key={label.name} cx={label.point.x} cy={label.point.y} r={4.25} strokeWidth={2}
          className={label.strong ? "fill-foreground stroke-card" : "fill-muted-foreground stroke-card"} />
      ))}
      {hovered != null ? (
        <>
          <line x1={hoveredX} x2={hoveredX} y1={SpeedPlot.top - 6} y2={SpeedPlot.bottom + 14} className="stroke-foreground/25" />
          {hoveredPoint ? <circle cx={hoveredPoint.x} cy={hoveredPoint.y} r={4.25} strokeWidth={2} className="fill-foreground stroke-card" /> : null}
          <text data-readout x={clamp(hoveredX, `${hoveredValue} ${hoveredWhen}`)} y={SpeedPlot.top - 9} textAnchor="middle" className="fill-muted-foreground">
            <tspan className={hoveredPoint ? "fill-foreground font-semibold" : undefined}>{hoveredValue}</tspan> {hoveredWhen}
          </text>
        </>
      ) : (
        <>
          {labels.map((label) => (
            <text key={label.name} x={label.x} y={label.y} textAnchor="middle" dominantBaseline="central" className="fill-muted-foreground">
              <tspan className={label.strong ? "fill-foreground font-semibold" : undefined}>{label.value}</tspan> {label.name}
            </text>
          ))}
          {typicalSpot ? (
            <text x={typicalSpot.x} y={typicalSpot.y} textAnchor="middle" dominantBaseline="central" className="fill-muted-foreground">
              {typicalName}
            </text>
          ) : null}
        </>
      )}
      {ticks.map((tick) => {
        const active = hoveredMs != null && hoveredMs >= tick.startMs && hoveredMs < tick.endMs
        return (
          <text key={tick.startMs} x={clamp(plot.x(tick.position), tick.label)} y={HEIGHT - 6} textAnchor="middle" dominantBaseline="central"
            className={active ? "fill-foreground font-semibold" : "fill-muted-foreground"} opacity={tick.hasReplies || active ? 1 : 0.45}>
            {tick.label}
          </text>
        )
      })}
    </svg>
  )
}
