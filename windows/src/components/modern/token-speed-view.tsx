import { useEffect, useMemo } from "react"
import { Gauge, Loader2, RotateCw } from "lucide-react"
import { useShallow } from "zustand/react/shallow"
import { GroupCard, ProviderGlyph } from "@/components/modern/mac-ui"
import { PeriodSegments } from "@/components/modern/period-segments"
import { SpeedCard } from "@/components/modern/speed-card"
import {
  SPEED_PERIODS,
  SPEED_SOURCES,
  analyzeSpeed,
  otherFocus,
  speedSourceFor,
  type SpeedReading,
  type SpeedSource,
} from "@/lib/generation-speed"
import { cn } from "@/lib/utils"
import { useGenerationSpeedStore } from "@/stores/generation-speed-store"

/** Output tokens per second from the timing local tools already record. Reads files only. */
export function TokenSpeedView({
  providers,
  compact,
}: {
  /** Enabled providers in dashboard order. */
  providers: { baseProviderId: string; name: string; iconUrl?: string }[]
  compact?: boolean
}) {
  const { report, scannedAt, loading, failed, focus, period, load, restoreView, setFocus, setPeriod } =
    useGenerationSpeedStore(useShallow((s) => s))

  const icons = new Map<SpeedSource, string | undefined>()
  const providerRows = new Map<string, { title: string; iconUrl?: string; source: SpeedSource | null }>()
  for (const provider of providers) {
    const source = speedSourceFor(provider.baseProviderId)
    const id = source ?? provider.baseProviderId
    if (providerRows.has(id)) continue
    providerRows.set(id, { title: source ? SPEED_SOURCES[source].title : provider.name, iconUrl: provider.iconUrl, source })
    if (source) icons.set(source, provider.iconUrl)
  }
  const sources: SpeedSource[] = [...icons.keys(), "pi"]
  const sourceKey = sources.join()

  useEffect(() => void restoreView(), [restoreView])
  useEffect(() => {
    void load(sourceKey ? (sourceKey.split(",") as SpeedSource[]) : [])
  }, [load, sourceKey])

  const entries = useMemo(() => {
    if (!report || !scannedAt) return []
    return (sourceKey.split(",") as SpeedSource[])
      .flatMap((source) => {
        const reading = report[source]
        if (!reading || (source === "pi" && reading.points.length === 0 && reading.issue == null)) return []
        return [{ source, reading, analytics: analyzeSpeed(reading, period, scannedAt) }]
      })
  }, [report, scannedAt, sourceKey, period])
  const active = entries.filter(({ analytics }) => analytics.samples > 0)
  const quiet = new Map(entries.filter(({ analytics }) => analytics.samples === 0).map(({ source, reading }) => [source, reading]))
  if (quiet.has("pi")) providerRows.set("pi", { title: "Pi", source: "pi" })
  const statusRows = report ? [...providerRows].flatMap(([id, row]) => {
    const reading = row.source ? quiet.get(row.source) : undefined
    if (row.source && !reading) return []
    return [{ id, ...row, status: reading ? quietStatus(reading) : "Timing Unavailable" }]
  }) : []

  return (
    <div className={cn("flex flex-col", compact ? "gap-[8px]" : "gap-[14px]")}>
      <div className="flex items-center gap-2">
        <PeriodSegments className="flex-1" options={SPEED_PERIODS} selected={period} compact={compact} onSelect={setPeriod} />
        <button
          type="button"
          disabled={loading}
          aria-label={loading ? "Reading Local Timing" : "Refresh Token Speed"}
          className="flex size-[30px] shrink-0 items-center justify-center rounded-full bg-control outline-none transition-colors hover:bg-control-hover focus-visible:ring-2 focus-visible:ring-ring"
          onClick={() => void load(sources, true)}
        >
          {loading ? <Loader2 className="size-4 animate-spin" aria-hidden /> : <RotateCw className="size-4" strokeWidth={2.25} aria-hidden />}
        </button>
      </div>

      {failed ? (
        <p role="alert" className="px-2 text-[12px] text-muted-foreground">
          {report ? "Refresh failed. Showing the previous results." : "Couldn’t read local timing."}
        </p>
      ) : null}
      {!report && loading ? (
        <GroupCard className="px-6 py-8 text-center text-[13px] text-muted-foreground">
          <p role="status">Reading Local Timing…</p>
        </GroupCard>
      ) : null}
      {report && active.length === 0 ? (
        <GroupCard className="flex flex-col items-center px-6 py-8 text-center">
          <Gauge className="size-6 text-muted-foreground" strokeWidth={1.75} aria-hidden />
          <p className="mt-2 text-[14px] font-semibold">No Timed Responses</p>
          <p className="mt-1 text-[12px] leading-[1.35] text-muted-foreground">
            Timed responses from your enabled providers appear here once they finish in this period.
          </p>
        </GroupCard>
      ) : null}

      {active.map(({ source, reading, analytics }) => (
        <SpeedCard key={source} source={source} iconUrl={icons.get(source)} issue={reading.issue} analytics={analytics}
          focus={focus} compact={compact} onSwap={() => setFocus(otherFocus(focus))} />
      ))}

      {statusRows.length > 0 ? (
        <GroupCard className="space-y-[9px] px-[14px] py-[12px]">
          {statusRows.map(({ id, title, iconUrl, status }) => (
            <div key={id} className="flex items-center gap-2 text-[13px]">
              <ProviderGlyph iconUrl={iconUrl} size={14} className="text-foreground/85" />
              <span className="min-w-0 flex-1 truncate font-medium">{title}</span>
              <span className="shrink-0 text-[12px] text-muted-foreground">{status}</span>
            </div>
          ))}
        </GroupCard>
      ) : null}
      {active.length > 0 ? (
        <p className="px-2 text-[11px] text-muted-foreground">
          Rates use timed output tokens. Speeds marked incl. wait count waiting too, so they read lower.
        </p>
      ) : null}
    </div>
  )
}

function quietStatus(reading: SpeedReading): string {
  if (reading.issue === "unsupported") return "Timing Unavailable"
  if (reading.issue === "unavailable") return "Couldn’t Read Timing"
  return reading.points.length > 0 ? "None This Period" : "No Timed Responses"
}
