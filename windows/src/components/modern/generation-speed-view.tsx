import { useCallback, useEffect, useRef, useState } from "react"
import { invoke } from "@tauri-apps/api/core"
import { Gauge, Loader2, RotateCw } from "lucide-react"
import { GroupCard } from "@/components/modern/mac-ui"
import { cn } from "@/lib/utils"

const SOURCES = {
  claude: "Claude Code",
  codex: "Codex",
  antigravity: "Antigravity",
  freebuff: "Freebuff",
  muse: "Muse Code",
  opencode: "OpenCode",
  pi: "Pi",
  zcode: "ZCode",
}
const PERIODS = { today: "Today", yesterday: "Yesterday", week: "7 Days" } as const
type Period = keyof typeof PERIODS
type Totals = { tokens: number; seconds: number; samples: number }
type Reading = Record<Period, Totals> & {
  issue: "unavailable" | "unsupported" | null
  models: Record<Period, Record<string, Totals>>
}
type Report = Record<keyof typeof SOURCES, Reading> & {
  customProviders: { provider: { id: string; name: string }; reading: Reading }[]
  customUnavailable: boolean
}

let pendingScan: Promise<Report> | undefined

function readReport() {
  pendingScan ??= invoke<Report>("read_generation_speed").finally(() => { pendingScan = undefined })
  return pendingScan
}

const rateFormat = new Intl.NumberFormat(undefined, { maximumFractionDigits: 1 })
const formatRate = (totals: Totals) => rateFormat.format(totals.tokens / totals.seconds)

function RateCard({ name, reading, period }: { name: string; reading: Reading; period: Period }) {
  const totals = reading[period]
  const models = Object.entries(reading.models[period])
    .filter(([, model]) => model.seconds > 0)
    .sort(([, a], [, b]) => b.samples - a.samples)
  return (
    <GroupCard className="space-y-2 px-4 py-3">
      <div className="flex items-baseline justify-between gap-2">
        <h3 className="min-w-0 truncate text-base font-semibold">{name}</h3>
        <p className="shrink-0 text-[11px] text-muted-foreground">{totals.samples} {totals.samples === 1 ? "response" : "responses"}</p>
      </div>
      <div className="flex items-baseline gap-1.5">
        <strong className="text-2xl font-semibold tabular-nums">{formatRate(totals)}</strong>
        <span className="text-[12px] text-muted-foreground">tokens/s</span>
      </div>
      {reading.issue ? <p className="text-[11px] text-muted-foreground">Partial timing history</p> : null}
      {models.length > 1 ? (
        <ul className="space-y-1 border-t border-hairline pt-2 text-[12px]">
          {models.map(([name, model]) => (
            <li key={name} className="flex justify-between gap-2">
              <span className="min-w-0 truncate text-muted-foreground">{name || "Unattributed"}</span>
              <span className="shrink-0 tabular-nums">{formatRate(model)} tokens/s</span>
            </li>
          ))}
        </ul>
      ) : null}
    </GroupCard>
  )
}

export function GenerationSpeedView({ period, onPeriodChange, refreshRequest = 0 }: {
  period: Period
  onPeriodChange: (period: Period) => void
  refreshRequest?: number
}) {
  const [report, setReport] = useState<Report | null>(null)
  const [busy, setBusy] = useState(true)
  const [failed, setFailed] = useState(false)
  const mounted = useRef(false)
  const request = useRef<Promise<Report> | null>(null)
  const load = useCallback(async () => {
    if (request.current) return
    setBusy(true)
    setFailed(false)
    const pending = readReport()
    request.current = pending
    try {
      const current = await pending
      if (mounted.current) setReport(current)
    } catch (error) {
      console.error("Read local token speed:", error)
      if (mounted.current) setFailed(true)
    } finally {
      request.current = null
      if (mounted.current) setBusy(false)
    }
  }, [])
  useEffect(() => {
    mounted.current = true
    void load()
    return () => { mounted.current = false }
  }, [load, refreshRequest])

  const sources = report ? [
    ...(Object.keys(SOURCES) as (keyof typeof SOURCES)[]).map(id => ({ id, name: SOURCES[id], reading: report[id] })),
    ...report.customProviders.map(({ provider, reading }) => ({ ...provider, id: `custom:${provider.id}`, reading })),
  ] : []
  const active = sources.filter(({ reading }) => reading[period].seconds > 0)
  const quiet = sources.filter(({ reading }) => reading[period].seconds <= 0)

  return (
    <div className="flex flex-col gap-[10px]">
      <div className="flex items-center gap-2">
        <div aria-label="Speed period" role="group" className="modern-report-tabs flex flex-1 gap-0.5 rounded-full bg-segment p-[3px]">
          {(Object.keys(PERIODS) as Period[]).map(id => (
            <button
              key={id}
              type="button"
              aria-pressed={period === id}
              onClick={() => onPeriodChange(id)}
              className="flex-1 rounded-full px-1 py-1 text-[11.5px] font-semibold text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring aria-pressed:bg-foreground aria-pressed:text-background"
            >
              {PERIODS[id]}
            </button>
          ))}
        </div>
        <button
          type="button"
          aria-label="Refresh Token Speed"
          disabled={busy}
          onClick={() => void load()}
          className={cn("modern-panel-button grid size-7 shrink-0 place-items-center rounded-full bg-control text-foreground outline-none hover:bg-control-hover focus-visible:ring-2 focus-visible:ring-ring", busy && "opacity-50")}
        >
          {busy ? <Loader2 className="size-3.5 animate-spin" aria-hidden /> : <RotateCw className="size-3.5" aria-hidden />}
        </button>
      </div>
      {busy && !report ? <GroupCard className="p-6 text-center text-xs text-muted-foreground"><p role="status">Reading Local Timing…</p></GroupCard> : null}
      {failed || report?.customUnavailable ? (
        <GroupCard className="px-4 py-3 text-xs text-muted-foreground">
          <p role="alert">{failed ? (report ? "Refresh failed. Showing the previous results." : "Couldn’t read local timing.") : "Couldn’t read custom provider timing."}</p>
        </GroupCard>
      ) : null}
      {report && active.length === 0 ? (
        <GroupCard className="flex flex-col items-center gap-1.5 px-4 py-5 text-center">
          <Gauge className="size-5 text-muted-foreground" aria-hidden />
          <h3 className="text-base font-semibold">No Timed Responses</h3>
          <p className="text-xs text-muted-foreground">Responses appear here once a supported tool records timing in this period.</p>
        </GroupCard>
      ) : null}
      {active.map(({ id, name, reading }) => <RateCard key={id} name={name} reading={reading} period={period} />)}
      {quiet.length > 0 ? (
        <GroupCard className="space-y-2 px-4 py-3">
          {quiet.map(({ id, name, reading }) => (
            <div key={id} className="flex justify-between gap-2 text-[12px]">
              <span className="font-medium">{name}</span>
              <span className="text-muted-foreground">{reading.issue ? "Timing unavailable" : "No timed responses"}</span>
            </div>
          ))}
        </GroupCard>
      ) : null}
      {active.length > 0 ? <p className="px-1 text-[11px] text-muted-foreground">Rates use timed output tokens. Compare models that use the same timing source.</p> : null}
    </div>
  )
}
