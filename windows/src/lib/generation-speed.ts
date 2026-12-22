import { SpeedCurve, median, type SpeedReply } from "@/lib/generation-speed-curve"
import { formatCountNumber, getEffectiveIntlLocale } from "@/lib/locale-format"

/** Which measurement leads a Token Speed card; the other stays visible beside it. */
export type SpeedFocus = "speed" | "responseTime"

export const SPEED_FOCUS_TITLE: Record<SpeedFocus, string> = { speed: "Speed", responseTime: "Response Time" }

export function otherFocus(focus: SpeedFocus): SpeedFocus {
  return focus === "speed" ? "responseTime" : "speed"
}

export const SPEED_PERIODS = ["Today", "7 Days", "30 Days"] as const
export type SpeedPeriod = (typeof SPEED_PERIODS)[number]

const PERIOD_DAYS: Record<SpeedPeriod, number> = { Today: 1, "7 Days": 7, "30 Days": 30 }

export type SpeedSource = "claude" | "codex" | "antigravity" | "freebuff" | "muse" | "opencode" | "zcode"

type StreamingEstimate = { tokensPerSecond: number; startSeconds: number; calls: number }

/** One tool's timing from `scan_generation_speed`. */
export type SpeedReading = {
  issue: "unavailable" | "unsupported" | null
  /** Each timed response: finished at (ms), duration (ms), output tokens, index into `pointModels`. */
  points: [number, number, number, number][]
  /** Empty when unattributed, tab-prefixed for a requested (not served) model. */
  pointModels: string[]
  streaming?: { today: StreamingEstimate | null; yesterday: StreamingEstimate | null; week: StreamingEstimate | null }
}

export type SpeedReport = Record<SpeedSource, SpeedReading>

export type SpeedScanWindow = { nowMs: number; todayMs: number; yesterdayMs: number; weekMs: number; historyMs: number }

/** What each tool's recorded interval covers. Only rates from the same tool compare directly. */
export const SPEED_SOURCES: Record<SpeedSource, { title: string; timing: string }> = {
  claude: { title: "Claude", timing: "Timed from request start to the last streamed line." },
  codex: {
    title: "Codex",
    timing: "Timed from Codex’s recorded reasoning and message spans, through the usage record when a response ends in a tool call.",
  },
  antigravity: { title: "Antigravity", timing: "Timed from step creation to the end of generation." },
  freebuff: {
    title: "Freebuff",
    timing: "Timed from start to finish of each auto-run manager call, including reading its prompt. Chat turns record no timing.",
  },
  muse: { title: "Muse Code", timing: "Timed using Muse Code’s recorded model-call duration, not just the streamed output." },
  opencode: {
    title: "OpenCode",
    timing: "Timed from first token to the end of the stream, counting reasoning tokens. Prompt reading and tool time are excluded.",
  },
  zcode: { title: "ZCode", timing: "Timed from first token to completion, so waiting time is excluded." },
}

const SOURCE_BY_PROVIDER: Record<string, SpeedSource> = {
  claude: "claude",
  codex: "codex",
  antigravity: "antigravity",
  "antigravity-cli": "antigravity",
  "antigravity-ide": "antigravity",
  freebuff: "freebuff",
  muse: "muse",
  "opencode-go": "opencode",
  zai: "zcode",
}

/** The timing source behind a provider card, if its tool records one. */
export function speedSourceFor(baseProviderId: string): SpeedSource | null {
  return SOURCE_BY_PROVIDER[baseProviderId] ?? null
}

function startOfDay(date: Date, offsetDays = 0): number {
  return new Date(date.getFullYear(), date.getMonth(), date.getDate() + offsetDays).getTime()
}

export function speedScanWindow(now: Date): SpeedScanWindow {
  return {
    nowMs: now.getTime(),
    todayMs: startOfDay(now),
    yesterdayMs: startOfDay(now, -1),
    weekMs: startOfDay(now, -6),
    historyMs: startOfDay(now, -(PERIOD_DAYS["30 Days"] - 1)),
  }
}

export type SpeedModel = {
  id: string
  name: string
  requested: boolean
  samples: number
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
  /** Writing speed with start-up and prompt reading separated out, when the source needs it. */
  streaming: StreamingEstimate | null
  streamingSpansWeek: boolean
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

/** Drops routing prefixes (`openrouter/deepseek-v4-flash`), since the card already names the provider. */
function modelName(id: string): string {
  const raw = id.replace(/^\t/, "")
  return raw.slice(raw.lastIndexOf("/") + 1) || raw || "Unattributed"
}

export function analyzeSpeed(reading: SpeedReading, period: SpeedPeriod, now: Date): SpeedAnalytics {
  const start = startOfDay(now, -(PERIOD_DAYS[period] - 1))
  const end = now.getTime() + 1
  const previousStart = period === "Today" ? startOfDay(now, -1) : null
  const byModel = new Map<string, { totals: Totals; replies: SpeedReply[] }>()
  const previous = new Map<string, Totals>()
  let samples = 0
  for (const [finishedMs, durationMs, tokens, model] of reading.points) {
    const id = reading.pointModels[model] ?? ""
    const seconds = durationMs / 1000
    if (finishedMs >= start && finishedMs < end) {
      const entry = byModel.get(id) ?? { totals: new Totals(), replies: [] }
      entry.totals.add(tokens, seconds)
      entry.replies.push({ finishedMs, speed: tokens / seconds, seconds })
      byModel.set(id, entry)
      samples += 1
    } else if (previousStart != null && finishedMs >= previousStart && finishedMs < start) {
      const totals = previous.get(id) ?? new Totals()
      totals.add(tokens, seconds)
      previous.set(id, totals)
    }
  }

  const models = [...byModel].map(([id, { totals, replies }]): SpeedModel => {
    const prior = id ? previous.get(id) : undefined
    const priorRate = prior && prior.samples >= COMPARISON_MINIMUM_SAMPLES ? prior.rate : null
    return {
      id,
      name: modelName(id),
      requested: id.startsWith("\t"),
      samples: totals.samples,
      speed: replies.length >= MODEL_MINIMUM_SAMPLES ? median(replies.map((reply) => reply.speed)) : totals.rate,
      responseTime: totals.seconds / totals.samples,
      change: priorRate && totals.rate ? totals.rate / priorRate - 1 : null,
      curve: new SpeedCurve(replies, start, end),
    }
  })
  models.sort(
    (a, b) => Number(a.id === "") - Number(b.id === "") || b.samples - a.samples || (a.id < b.id ? -1 : 1),
  )
  const own = period === "Today" ? (reading.streaming?.today ?? null) : null
  return {
    samples,
    models,
    streaming: own ?? reading.streaming?.week ?? null,
    streamingSpansWeek: own == null,
  }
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
