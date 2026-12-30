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
const SMALL_MEDIAN_LIMIT = 24

function insertionSortPairs(speeds: Float64Array, weights: Float64Array, count: number) {
  for (let i = 1; i < count; i += 1) {
    const s = speeds[i]!
    const w = weights[i]!
    let j = i - 1
    while (j >= 0 && speeds[j]! > s) {
      speeds[j + 1] = speeds[j]!
      weights[j + 1] = weights[j]!
      j -= 1
    }
    speeds[j + 1] = s
    weights[j + 1] = w
  }
}

function medianOfThree(speeds: Float64Array, lo: number, hi: number): number {
  const mid = (lo + hi) >>> 1
  const a = speeds[lo]!
  const b = speeds[mid]!
  const c = speeds[hi - 1]!
  if (a < b) {
    if (b < c) return b
    return a < c ? c : a
  }
  if (a < c) return a
  return b < c ? c : b
}

/**
 * Exact O(N) weighted median over parallel typed buffers (mutates `speeds[0..count)` and
 * `weights[0..count)` in place). Matches sorting ascending and scanning until cumulative weight
 * crosses `totalWeight / 2`, averaging with the next higher speed on an exact half split.
 */
export function weightedMedianInPlace(
  speeds: Float64Array,
  weights: Float64Array,
  count: number,
  totalWeight: number,
): number | null {
  if (count <= 0) return null
  if (count === 1) return speeds[0]!
  const half = totalWeight / 2
  if (count <= SMALL_MEDIAN_LIMIT || !(totalWeight > 0)) {
    insertionSortPairs(speeds, weights, count)
    let covered = 0
    for (let i = 0; i < count; i += 1) {
      covered += weights[i]!
      if (covered > half) return speeds[i]!
      if (covered === half) return (speeds[i]! + (i + 1 < count ? speeds[i + 1]! : speeds[i]!)) / 2
    }
    return null
  }

  let lo = 0
  let hi = count
  let belowWeight = 0
  let hasNextAbove = false
  let nextAbove = 0

  while (lo < hi) {
    if (hi - lo <= SMALL_MEDIAN_LIMIT) {
      // Insertion sort only the tiny remaining partition.
      for (let i = lo + 1; i < hi; i += 1) {
        const s = speeds[i]!
        const w = weights[i]!
        let j = i - 1
        while (j >= lo && speeds[j]! > s) {
          speeds[j + 1] = speeds[j]!
          weights[j + 1] = weights[j]!
          j -= 1
        }
        speeds[j + 1] = s
        weights[j + 1] = w
      }
      let covered = belowWeight
      for (let i = lo; i < hi; i += 1) {
        covered += weights[i]!
        if (covered > half) return speeds[i]!
        if (covered === half) {
          const next = i + 1 < hi ? speeds[i + 1]! : hasNextAbove ? nextAbove : speeds[i]!
          return (speeds[i]! + next) / 2
        }
      }
      return null
    }

    const pivot = medianOfThree(speeds, lo, hi)
    // 3-way Dutch National Flag partition: [lo..lt) < pivot, [lt..gt) == pivot, [gt..hi) > pivot.
    let lt = lo
    let i = lo
    let gt = hi
    let wLt = 0
    let wEq = 0
    let maxLt = -Infinity
    while (i < gt) {
      const s = speeds[i]!
      const w = weights[i]!
      if (s < pivot) {
        wLt += w
        if (s > maxLt) maxLt = s
        if (i !== lt) {
          speeds[i] = speeds[lt]!
          weights[i] = weights[lt]!
          speeds[lt] = s
          weights[lt] = w
        }
        lt += 1
        i += 1
      } else if (s > pivot) {
        gt -= 1
        if (i !== gt) {
          speeds[i] = speeds[gt]!
          weights[i] = weights[gt]!
          speeds[gt] = s
          weights[gt] = w
        }
      } else {
        wEq += w
        i += 1
      }
    }

    const afterLt = belowWeight + wLt
    if (afterLt > half) {
      hasNextAbove = true
      nextAbove = pivot
      hi = lt
    } else if (afterLt === half) {
      return (maxLt + pivot) / 2
    } else {
      const afterEq = afterLt + wEq
      if (afterEq > half) {
        return pivot
      }
      if (afterEq === half) {
        let next = hasNextAbove ? nextAbove : pivot
        if (gt < hi) {
          let minGt = speeds[gt]!
          for (let k = gt + 1; k < hi; k += 1) {
            if (speeds[k]! < minGt) minGt = speeds[k]!
          }
          next = minGt
        }
        return (pivot + next) / 2
      }
      belowWeight = afterEq
      lo = gt
    }
  }
  return null
}

/** The median speed: half of the replies' weight is at or below it, halfway between two that split it evenly. */
export function typicalSpeed(replies: SpeedReply[]): number | null {
  const count = replies.length
  if (count === 0) return null
  if (count === 1) return replies[0]!.speed
  const speeds = new Float64Array(count)
  const weights = new Float64Array(count)
  let totalWeight = 0
  for (let i = 0; i < count; i += 1) {
    const reply = replies[i]!
    speeds[i] = reply.speed
    weights[i] = reply.weight
    totalWeight += reply.weight
  }
  return weightedMedianInPlace(speeds, weights, count, totalWeight)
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
    const count = replies.length
    if (step <= 0 || count === 0) {
      this.samples = []
      return
    }
    let alreadySorted = true
    for (let i = 1; i < count; i += 1) {
      if (replies[i]!.finishedMs < replies[i - 1]!.finishedMs) {
        alreadySorted = false
        break
      }
    }
    const sorted = alreadySorted ? replies : [...replies].sort((a, b) => a.finishedMs - b.finishedMs)
    const minimum = count >= BUSY_REPLY_COUNT ? BUSY_MINIMUM : 1
    // Prefix sums turn per-window responseTime into O(1) and avoid allocating 57 window slices.
    const secondsPrefix = new Float64Array(count + 1)
    for (let i = 0; i < count; i += 1) {
      secondsPrefix[i + 1] = secondsPrefix[i]! + sorted[i]!.seconds
    }
    const scratchSpeeds = new Float64Array(count)
    const scratchWeights = new Float64Array(count)
    const samples: SpeedSample[] = new Array(INTERVALS + 1)
    const reachSpan = REACH * step
    let low = 0
    let high = 0
    for (let index = 0; index <= INTERVALS; index += 1) {
      const ms = startMs + index * step
      const from = ms - reachSpan
      const to = ms + reachSpan
      while (low < count && sorted[low]!.finishedMs < from) low += 1
      if (high < low) high = low
      while (high < count && sorted[high]!.finishedMs <= to) high += 1
      const nearCount = high - low
      if (nearCount < minimum) {
        samples[index] = { ms, speed: null, responseTime: null }
        continue
      }
      let totalWeight = 0
      for (let k = 0; k < nearCount; k += 1) {
        const reply = sorted[low + k]!
        scratchSpeeds[k] = reply.speed
        scratchWeights[k] = reply.weight
        totalWeight += reply.weight
      }
      samples[index] = {
        ms,
        speed: weightedMedianInPlace(scratchSpeeds, scratchWeights, nearCount, totalWeight),
        responseTime: (secondsPrefix[high]! - secondsPrefix[low]!) / nearCount,
      }
    }
    this.samples = samples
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
