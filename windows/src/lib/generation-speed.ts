import { modelLabels } from "@/lib/model-labels"
import { SpeedCurve, weightedMedianInPlace, type SpeedReply } from "@/lib/generation-speed-curve"
import { formatCountNumber, getEffectiveIntlLocale } from "@/lib/locale-format"

/** Which measurement leads a Token Speed card; the other stays visible beside it. */
export type SpeedFocus = "speed" | "responseTime"

export const SPEED_FOCUS_TITLE: Record<SpeedFocus, string> = { speed: "Speed", responseTime: "Response Time" }

export function otherFocus(focus: SpeedFocus): SpeedFocus {
  return focus === "speed" ? "responseTime" : "speed"
}

export const SPEED_PERIODS = ["Today", "Yesterday", "7 Days", "30 Days"] as const
export const MAX_SPEED_PERIOD_DAYS = 90
export type SpeedPeriod = "Today" | "Yesterday" | `${number} Days`

export function customSpeedPeriod(days: number): SpeedPeriod | null {
  if (!Number.isInteger(days) || days < 1 || days > MAX_SPEED_PERIOD_DAYS) return null
  return days === 1 ? "Today" : `${days} Days`
}

export function parseSpeedPeriod(value: unknown): SpeedPeriod | null {
  if (value === "Today" || value === "Yesterday") return value
  if (typeof value !== "string" || !/^[1-9][0-9]? Days$/.test(value)) return null
  return customSpeedPeriod(Number.parseInt(value, 10))
}

export function speedPeriodDays(period: SpeedPeriod): number {
  return period === "Today" || period === "Yesterday" ? 1 : Number.parseInt(period, 10)
}

export type SpeedSource = "claude" | "codex" | "cursor" | "antigravity" | "freebuff" | "devin" | "factory" | "muse" | "opencode" | "pi" | "zcode"

/** How one model's replies split into waiting and writing. */
type WritingEstimate = { tokensPerSecond: number; startSeconds: number; calls: number }

/** One tool's timing from `scan_generation_speed`. */
export type SpeedReading = {
  issue: "unavailable" | "unsupported" | null
  /**
   * Each timed response: finished at (ms), duration (ms), output tokens, index into `pointModels`, and
   * the part of the duration spent writing (ms), which is all of it unless `writing` names the model.
   */
  points: [number, number, number, number, number][]
  /** Empty when unattributed, tab-prefixed for a requested (not served) model. */
  pointModels: string[]
  /** Models whose wait was estimated and left out of their writing time. */
  writing?: Record<string, WritingEstimate>
  /** Saved catalog display names keyed by raw wire model ID. */
  modelDisplayNames?: Record<string, string>
}

export type CustomSpeedReading = {
  provider: { id: string; name: string; subscriptions: string[] }
  reading: SpeedReading
  subscriptionReadings?: Record<string, SpeedReading>
}

export type SpeedReport = Record<SpeedSource, SpeedReading> & {
  customProviders?: CustomSpeedReading[]
  customUnavailable?: boolean
}

export type SpeedScanWindow = { nowMs: number; todayMs: number; yesterdayMs: number; weekMs: number; historyMs: number }

/** Tools whose recorded time also covers waiting for the first token, so their speeds read low. */
const TIMES_WAITING: ReadonlySet<SpeedSource> = new Set<SpeedSource>(["claude", "cursor", "freebuff", "devin", "muse", "pi"])

/** What a model's speed covers, so a card that counts waiting isn't read as slow writing. */
export function speedUnit(source: SpeedSource | undefined, model: SpeedModel): string {
  if (model.estimated) return "tok/s est."
  return source && TIMES_WAITING.has(source) ? "tok/s incl. wait" : "tok/s"
}

/** What each tool's recorded interval covers. Only rates from the same tool compare directly. */
export const SPEED_SOURCES: Record<SpeedSource, { title: string; timing: string }> = {
  claude: { title: "Claude", timing: "Timed from request start to the last streamed line." },
  codex: {
    title: "Codex",
    timing: "Timed from Codex’s recorded reasoning and message spans, through the usage record when a response ends in a tool call.",
  },
  cursor: {
    title: "Grok Build",
    timing: "Timed from the start of each model call to the end of its reply, including reading its prompt. Runs without call logs use the whole run.",
  },
  antigravity: { title: "Antigravity", timing: "Timed from step creation to the end of generation." },
  freebuff: {
    title: "Freebuff",
    timing: "Timed from start to finish of each auto-run manager call, including reading its prompt. Chat turns record no timing.",
  },
  devin: { title: "Devin", timing: "Timed from request start to the finished reply, including waiting for the first token." },
  factory: { title: "Factory", timing: "Timed from first token to the end of the response." },
  muse: { title: "Muse Code", timing: "Timed using Muse Code’s recorded model-call duration, not just the streamed output." },
  opencode: {
    title: "OpenCode",
    timing: "Timed from first token to the end of the stream, counting reasoning tokens. Prompt reading and tool time are excluded.",
  },
  pi: { title: "Pi", timing: "Timed from request start to the finished reply." },
  zcode: { title: "ZCode", timing: "Timed from first token to completion, so waiting time is excluded." },
}

const SOURCE_BY_PROVIDER: Record<string, SpeedSource> = {
  claude: "claude",
  codex: "codex",
  cursor: "cursor",
  antigravity: "antigravity",
  "antigravity-cli": "antigravity",
  "antigravity-ide": "antigravity",
  freebuff: "freebuff",
  devin: "devin",
  factory: "factory",
  muse: "muse",
  opencode: "opencode",
  "opencode-go": "opencode",
  zai: "zcode",
}

/** The timing source behind a provider card, if its tool records one. */
export function speedSourceFor(baseProviderId: string): SpeedSource | null {
  return Object.prototype.hasOwnProperty.call(SOURCE_BY_PROVIDER, baseProviderId) ? SOURCE_BY_PROVIDER[baseProviderId] : null
}

function startOfDay(date: Date, offsetDays = 0): number {
  return new Date(date.getFullYear(), date.getMonth(), date.getDate() + offsetDays).getTime()
}

export function speedScanWindow(now: Date, days = 30): SpeedScanWindow {
  return {
    nowMs: now.getTime(),
    todayMs: startOfDay(now),
    yesterdayMs: startOfDay(now, -1),
    weekMs: startOfDay(now, -6),
    historyMs: startOfDay(now, -(days - 1)),
  }
}

export type SpeedModel = {
  id: string
  name: string
  requested: boolean
  samples: number
  /** Whether speeds leave out an estimated wait. */
  estimated: boolean
  /** The median reply, which a few odd replies can't skew, or the average of too few. */
  speed: number | null
  /** Average reply time in seconds. */
  responseTime: number | null
  /** Fractional change against yesterday, when both days have enough replies. */
  change: number | null
  curve: SpeedCurve
}

export type SpeedAnalytics = {
  samples: number
  /** Most used first, with unnamed replies last. */
  models: SpeedModel[]
}

/** Enough replies for a median to mean something. */
const MODEL_MINIMUM_SAMPLES = 3
/** The earlier day needs this many replies before a change is shown. */
const COMPARISON_MINIMUM_SAMPLES = 3

class Totals {
  tokens = 0
  seconds = 0
  samples = 0
  add(tokens: number, seconds: number) {
    this.tokens += tokens
    this.seconds += seconds
    this.samples += 1
  }
  get rate(): number | null {
    return this.tokens > 0 && this.seconds > 0 ? this.tokens / this.seconds : null
  }
}

export function analyzeSpeed(reading: SpeedReading, period: SpeedPeriod, now: Date): SpeedAnalytics {
  const start = startOfDay(now, period === "Yesterday" ? -1 : -(speedPeriodDays(period) - 1))
  const end = period === "Yesterday" ? startOfDay(now) : now.getTime() + 1
  const previousStart = period === "Today" ? startOfDay(now, -1) : null
  const writingMap = reading.writing
  const pointModels = reading.pointModels

  // Pre-resolve unique model IDs and estimation flags once so the per-point loop uses dense array indices.
  const idToSlot = new Map<string, number>()
  const slotIds: string[] = []
  const slotEstimated: boolean[] = []
  const indexToSlot = new Int32Array(pointModels.length)
  for (let i = 0; i < pointModels.length; i += 1) {
    const id = pointModels[i] ?? ""
    let slot = idToSlot.get(id)
    if (slot === undefined) {
      slot = slotIds.length
      idToSlot.set(id, slot)
      slotIds.push(id)
      slotEstimated.push(writingMap?.[id] != null)
    }
    indexToSlot[i] = slot
  }
  const fallbackSlot = (() => {
    let slot = idToSlot.get("")
    if (slot === undefined) {
      slot = slotIds.length
      idToSlot.set("", slot)
      slotIds.push("")
      slotEstimated.push(writingMap?.[""] != null)
    }
    return slot
  })()

  type Bucket = { totals: Totals; writing: Totals; replies: SpeedReply[]; totalWeight: number }
  const buckets: (Bucket | undefined)[] = new Array(slotIds.length)
  const previous: (Totals | undefined)[] = new Array(slotIds.length)
  let samples = 0
  let maxReplies = 0
  const points = reading.points
  for (let i = 0; i < points.length; i += 1) {
    const point = points[i]!
    const finishedMs = point[0]
    if (finishedMs >= start && finishedMs < end) {
      const modelIdx = point[3]
      const slot = modelIdx >= 0 && modelIdx < indexToSlot.length ? indexToSlot[modelIdx]! : fallbackSlot
      let entry = buckets[slot]
      if (!entry) {
        entry = { totals: new Totals(), writing: new Totals(), replies: [], totalWeight: 0 }
        buckets[slot] = entry
      }
      const tokens = point[2]
      const seconds = point[1] / 1000
      const writingSeconds = point[4] / 1000
      entry.totals.add(tokens, seconds)
      entry.writing.add(tokens, writingSeconds)
      // An estimated reply counts by its output, since a short one's timing is mostly the wait.
      const weight = slotEstimated[slot] ? tokens : 1
      entry.totalWeight += weight
      entry.replies.push({ finishedMs, speed: tokens / writingSeconds, seconds, weight })
      if (entry.replies.length > maxReplies) maxReplies = entry.replies.length
      samples += 1
    } else if (previousStart != null && finishedMs >= previousStart && finishedMs < start) {
      const modelIdx = point[3]
      const slot = modelIdx >= 0 && modelIdx < indexToSlot.length ? indexToSlot[modelIdx]! : fallbackSlot
      let totals = previous[slot]
      if (!totals) {
        totals = new Totals()
        previous[slot] = totals
      }
      totals.add(point[2], point[4] / 1000)
    }
  }

  const activeSlots: number[] = []
  const activeIds: string[] = []
  for (let slot = 0; slot < buckets.length; slot += 1) {
    if (buckets[slot]) {
      activeSlots.push(slot)
      activeIds.push(slotIds[slot]!)
    }
  }

  const labels = modelLabels(activeIds, reading.modelDisplayNames)
  const scratchSpeeds = maxReplies >= MODEL_MINIMUM_SAMPLES ? new Float64Array(maxReplies) : null
  const scratchWeights = maxReplies >= MODEL_MINIMUM_SAMPLES ? new Float64Array(maxReplies) : null
  const models: SpeedModel[] = activeSlots.map((slot) => {
    const id = slotIds[slot]!
    const { totals, writing, replies, totalWeight } = buckets[slot]!
    const prior = id ? previous[slot] : undefined
    const priorRate = prior && prior.samples >= COMPARISON_MINIMUM_SAMPLES ? prior.rate : null
    let speed: number | null
    if (replies.length >= MODEL_MINIMUM_SAMPLES && scratchSpeeds && scratchWeights) {
      for (let k = 0; k < replies.length; k += 1) {
        const reply = replies[k]!
        scratchSpeeds[k] = reply.speed
        scratchWeights[k] = reply.weight
      }
      speed = weightedMedianInPlace(scratchSpeeds, scratchWeights, replies.length, totalWeight)
    } else {
      speed = writing.rate
    }
    let pendingReplies: SpeedReply[] | undefined = replies
    let curve: SpeedCurve | undefined
    return {
      id,
      name: labels.get(id)!,
      requested: id.startsWith("\t"),
      samples: totals.samples,
      estimated: slotEstimated[slot]!,
      speed,
      responseTime: totals.seconds / totals.samples,
      change: priorRate && writing.rate ? writing.rate / priorRate - 1 : null,
      // Most cards display just one model. Build the other time series only when selected.
      get curve() {
        if (!curve) {
          curve = new SpeedCurve(pendingReplies ?? [], start, end)
          pendingReplies = undefined
        }
        return curve
      },
    }
  })
  models.sort(
    (a, b) => Number(a.id === "") - Number(b.id === "") || b.samples - a.samples || (a.id < b.id ? -1 : 1),
  )
  return { samples, models }
}

/** The model a card shows: the picked one while it has replies, otherwise the most used. */
export function shownModel(models: SpeedModel[], pickedId: string | null): SpeedModel | null {
  return models.find((model) => model.id === pickedId) ?? models[0] ?? null
}

export function formatSpeed(value: number): string {
  if (value < 0.1) return "<0.1"
  const digits = value >= 100 ? 0 : 1
  return new Intl.NumberFormat(getEffectiveIntlLocale(), {
    minimumFractionDigits: digits,
    maximumFractionDigits: digits,
  }).format(value)
}

export function formatSeconds(value: number): string {
  if (value >= 60) return `${Math.floor(value / 60)}m ${Math.floor(value % 60)}s`
  return `${new Intl.NumberFormat(getEffectiveIntlLocale(), { minimumFractionDigits: 1, maximumFractionDigits: 1 }).format(value)}s`
}

/** A measurement in its own terms, or a dash when there isn't one. */
export function formatReading(value: number | null, focus: SpeedFocus): string {
  if (value == null) return "—"
  return focus === "speed" ? formatSpeed(value) : formatSeconds(value)
}

export function formatResponses(count: number): string {
  return `${formatCountNumber(count)} ${count === 1 ? "response" : "responses"}`
}
