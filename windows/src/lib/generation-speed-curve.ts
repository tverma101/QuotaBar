import type { SpeedFocus } from "@/lib/generation-speed"

export type SpeedReply = {
  finishedMs: number
  speed: number
  seconds: number
  /** How much the reply counts towards a typical speed. */
  weight: number
}

export type SpeedSample = {
  ms: number
  /** Median tokens per second of the nearby replies; null when there were too few to read. */
  speed: number | null
  /** Average reply time of the same replies, in seconds. */
  responseTime: number | null
}

const INTERVALS = 56
/** How many sample steps on each side of a moment count as "around" it. */
const REACH = 2
/** One odd reply must not become the fastest moment of a busy period. */
const BUSY_REPLY_COUNT = 30
const BUSY_MINIMUM = 3
const DAY_MS = 86_400_000

/** The median speed: half of the replies' weight is at or below it, halfway between two that split it evenly. */
export function typicalSpeed(replies: SpeedReply[]): number | null {
  const sorted = [...replies].sort((a, b) => a.speed - b.speed)
  const half = sorted.reduce((sum, reply) => sum + reply.weight, 0) / 2
  let covered = 0
  for (const [index, { speed, weight }] of sorted.entries()) {
    covered += weight
    if (covered > half) return speed
    if (covered === half) return (speed + (sorted[index + 1]?.speed ?? speed)) / 2
  }
  return null
}

/**
 * A model's speed across a period, read from the replies themselves: each sample sums up the replies
 * that finished around that moment, so any spot on the line is a measurement.
 */
export class SpeedCurve {
  readonly samples: SpeedSample[]

  constructor(
    replies: SpeedReply[],
    readonly startMs: number,
    readonly endMs: number,
  ) {
    const step = (endMs - startMs) / INTERVALS
    if (step <= 0 || replies.length === 0) {
      this.samples = []
      return
    }
    const sorted = [...replies].sort((a, b) => a.finishedMs - b.finishedMs)
    const minimum = sorted.length >= BUSY_REPLY_COUNT ? BUSY_MINIMUM : 1
    let low = 0
    let high = 0
    this.samples = Array.from({ length: INTERVALS + 1 }, (_, index) => {
      const ms = startMs + index * step
      while (low < sorted.length && sorted[low]!.finishedMs < ms - REACH * step) low += 1
      high = Math.max(high, low)
      while (high < sorted.length && sorted[high]!.finishedMs <= ms + REACH * step) high += 1
      const near = sorted.slice(low, high)
      if (near.length < minimum) return { ms, speed: null, responseTime: null }
      return {
        ms,
        speed: typicalSpeed(near),
        responseTime: near.reduce((sum, reply) => sum + reply.seconds, 0) / near.length,
      }
    })
  }

  get days(): number {
    return (this.endMs - this.startMs) / DAY_MS
  }

  /** Indices of the fastest and slowest samples. Fastest is the highest speed or the shortest reply. */
  extremes(focus: SpeedFocus): { fastest: number; slowest: number } | null {
    let low = -1
    let high = -1
    let count = 0
    this.samples.forEach((sample, index) => {
      const value = sample[focus]
      if (value == null) return
      count += 1
      if (low < 0 || value < this.samples[low]![focus]!) low = index
      if (high < 0 || value > this.samples[high]![focus]!) high = index
    })
    if (count < 2) return null
    return focus === "speed" ? { fastest: high, slowest: low } : { fastest: low, slowest: high }
  }
}

export type SpeedTick = { label: string; position: number; startMs: number; endMs: number; hasReplies: boolean }

/** Labels under the line: hours for one day, weekday letters for about a week, dates beyond that. */
export function speedAxisTicks(curve: SpeedCurve, locale: string): SpeedTick[] {
  const length = curve.endMs - curve.startMs
  if (length <= 0) return []
  const byHour = curve.days <= 1.1
  const byWeekday = !byHour && curve.days <= 8
  const step = byHour ? Math.max(1, Math.ceil((curve.days * 24) / 5)) : byWeekday ? 1 : Math.ceil(curve.days / 5)
  const format = new Intl.DateTimeFormat(
    locale,
    byHour ? { hour: "numeric" } : byWeekday ? { weekday: "narrow" } : { month: "numeric", day: "numeric" },
  )
  const ticks: SpeedTick[] = []
  let start = new Date(curve.startMs)
  while (start.getTime() < curve.endMs) {
    const next = new Date(start)
    // Local calendar steps, so a clock change keeps labels on real days and hours.
    if (byHour) next.setHours(next.getHours() + step)
    else next.setDate(next.getDate() + step)
    if (next <= start) break
    const startMs = start.getTime()
    const endMs = Math.min(next.getTime(), curve.endMs)
    // A weekday names its whole day, so it's centered; an hour or a date names where it starts.
    const anchor = byWeekday ? (startMs + endMs) / 2 : startMs
    ticks.push({
      label: format.format(start),
      position: (anchor - curve.startMs) / length,
      startMs,
      endMs,
      hasReplies: curve.samples.some((sample) => sample.speed != null && sample.ms >= startMs && sample.ms < endMs),
    })
    start = next
  }
  return ticks
}

export type PlotPoint = { x: number; y: number }

const PLOT_TOP = 18
const PLOT_BOTTOM = 58
const PLOT_INSET = 5
/** A steady source should look steady instead of having its noise stretched to full height. */
const MINIMUM_SPAN = 0.3

/** Places a curve's samples on the card. */
export class SpeedPlot {
  static readonly top = PLOT_TOP
  static readonly bottom = PLOT_BOTTOM
  readonly typicalY: number
  readonly points: (PlotPoint | null)[]
  /** Consecutive samples with a reading, split where there were no replies. */
  readonly runs: PlotPoint[][]

  constructor(
    curve: SpeedCurve,
    focus: SpeedFocus,
    typical: number,
    readonly width: number,
  ) {
    const values = curve.samples.map((sample) => sample[focus])
    const read = [...values.filter((value) => value != null), typical]
    const low = Math.min(...read)
    const high = Math.max(...read)
    const span = Math.max(high - low, typical * MINIMUM_SPAN, Number.MIN_VALUE)
    const y = (value: number) =>
      (PLOT_TOP + PLOT_BOTTOM) / 2 - ((value - (low + high) / 2) / span) * (PLOT_BOTTOM - PLOT_TOP)
    this.typicalY = y(typical)
    const last = Math.max(1, values.length - 1)
    this.points = values.map((value, index) => (value == null ? null : { x: this.x(index / last), y: y(value) }))
    this.runs = []
    this.points.forEach((point, index) => {
      if (!point) return
      if (index > 0 && this.points[index - 1]) this.runs[this.runs.length - 1]!.push(point)
      else this.runs.push([point])
    })
  }

  /** A fraction of the period as an x position. */
  x(fraction: number): number {
    return PLOT_INSET + Math.max(0, this.width - PLOT_INSET * 2) * fraction
  }

  indexAt(x: number): number | null {
    const usable = this.width - PLOT_INSET * 2
    if (usable <= 0 || this.points.length === 0) return null
    const last = this.points.length - 1
    return Math.min(last, Math.max(0, Math.round(((x - PLOT_INSET) / usable) * last)))
  }

  get lineHeight(): number {
    const ys = this.runs.flat().map((point) => point.y)
    return ys.length ? Math.max(...ys) - Math.min(...ys) : 0
  }

  /** Where text of `width` fits on the dashed line without touching the line or a label. */
  openSpot(width: number, taken: { x: number; y: number; width: number }[]): PlotPoint | null {
    const line = this.runs.flat()
    const height = 12
    for (let x = width / 2; x <= this.width - width / 2; x += 6) {
      for (const y of [this.typicalY - height / 2 - 1, this.typicalY + height / 2 + 1]) {
        if (y + height / 2 > PLOT_BOTTOM + 12) continue
        const hitsLabel = taken.some(
          (label) => Math.abs(label.x - x) < (label.width + width) / 2 + 4 && Math.abs(label.y - y) < height + 2,
        )
        const hitsLine = line.some(
          (point) => Math.abs(point.x - x) < width / 2 + 4 && Math.abs(point.y - y) < height / 2 + 2,
        )
        if (!hitsLabel && !hitsLine) return { x, y }
      }
    }
    return null
  }
}

/** A monotone curve through every point as an SVG path: it never rises or dips past a real reading. */
export function smoothPath(run: PlotPoint[]): string {
  if (run.length === 0) return ""
  const slopes = run.slice(1).map((point, index) => (point.y - run[index]!.y) / Math.max(point.x - run[index]!.x, 1e-9))
  const tangents = run.map((_, index) => {
    if (index === 0) return slopes[0] ?? 0
    if (index === run.length - 1) return slopes[index - 1]!
    const before = slopes[index - 1]!
    const after = slopes[index]!
    return before * after <= 0 ? 0 : (2 * before * after) / (before + after)
  })
  const n = (value: number) => Number(value.toFixed(2))
  let path = `M${n(run[0]!.x)} ${n(run[0]!.y)}`
  for (let index = 0; index < run.length - 1; index += 1) {
    const start = run[index]!
    const end = run[index + 1]!
    const third = (end.x - start.x) / 3
    path += `C${n(start.x + third)} ${n(start.y + tangents[index]! * third)} ${n(end.x - third)} ${n(end.y - tangents[index + 1]! * third)} ${n(end.x)} ${n(end.y)}`
  }
  return path
}
