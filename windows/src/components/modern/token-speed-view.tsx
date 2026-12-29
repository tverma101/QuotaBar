import { useEffect, useMemo, useState } from "react"
import { Gauge, Loader2, RotateCw } from "lucide-react"
import { useShallow } from "zustand/react/shallow"
import { GroupCard, ProviderGlyph } from "@/components/modern/mac-ui"
import { SpeedPeriodPicker } from "@/components/modern/speed-period-picker"
import { SpeedCard } from "@/components/modern/speed-card"
import { CustomSpeedSection } from "@/components/modern/custom-speed-section"
import {
  SPEED_SOURCES,
  analyzeSpeed,
  otherFocus,
  speedSourceFor,
  speedPeriodDays,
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
  providers: { baseProviderId: string; iconUrl?: string }[]
  compact?: boolean
}) {
  const { report, scannedAt, scannedDays, loading, failed, focus, period, load, restoreView, setFocus, setPeriod } =
    useGenerationSpeedStore(useShallow((s) => s))

  const icons = new Map<SpeedSource, string | undefined>()
  for (const provider of providers) {
    const source = speedSourceFor(provider.baseProviderId)
    if (source && !icons.has(source)) icons.set(source, provider.iconUrl)
  }
  icons.set("pi", undefined)
  const sources = [...icons.keys()]
  const sourceKey = sources.join()
  const requestedDays = Math.max(30, speedPeriodDays(period))
  const coversPeriod = scannedDays >= speedPeriodDays(period)

  // Scan once the saved period is known, so a longer saved period doesn't start a second scan.
  // A slow settings read doesn't hold the report back for long.
  const [restored, setRestored] = useState(false)
  useEffect(() => {
    let active = true
    const done = () => { if (active) setRestored(true) }
    const timer = setTimeout(done, 150)
    void restoreView().then(done)
    return () => { active = false; clearTimeout(timer) }
  }, [restoreView])
  useEffect(() => {
    if (restored) void load(sourceKey.split(",") as SpeedSource[], false, requestedDays)
  }, [load, sourceKey, requestedDays, restored])

  // Only tools with timing or a read problem are listed, so a provider that never recorded any adds nothing.
  const entries = useMemo(() => {
    if (!report || !scannedAt || !coversPeriod) return []
    return (sourceKey.split(",") as SpeedSource[])
      .flatMap((source) => {
        const reading = report[source]
        return reading && (reading.points.length > 0 || reading.issue != null)
          ? [{ source, reading, analytics: analyzeSpeed(reading, period, scannedAt) }]
          : []
      })
  }, [report, scannedAt, sourceKey, period, coversPeriod])
  const active = entries.filter(({ analytics }) => analytics.samples > 0)
  const quiet = entries.filter(({ analytics }) => analytics.samples === 0)
  const custom = useMemo(() => report && scannedAt && coversPeriod
    ? (report.customProviders ?? []).map(bundle => ({
      ...bundle, analytics: analyzeSpeed(bundle.reading, period, scannedAt),
    }))
    : [], [report, scannedAt, coversPeriod, period])
  const customActive = custom.filter(({ analytics }) => analytics.samples > 0)
  const customQuiet = custom.filter(({ analytics }) => analytics.samples === 0)
  const hasTimedResponses = active.length > 0 || customActive.length > 0

  return (
    <div className={cn("flex flex-col", compact ? "gap-[8px]" : "gap-[14px]")}>
      <div className="flex items-center gap-2">
        <SpeedPeriodPicker period={period} compact={compact} onSelect={setPeriod} />
        <button
          type="button"
          disabled={loading}
          aria-label={loading ? "Reading Local Timing" : "Refresh Token Speed"}
          className="flex size-[30px] shrink-0 items-center justify-center rounded-full bg-control outline-none transition-colors hover:bg-control-hover focus-visible:ring-2 focus-visible:ring-ring"
          onClick={() => void load(sources, true, requestedDays)}
        >
          {loading ? <Loader2 className="size-4 animate-spin" aria-hidden /> : <RotateCw className="size-4" strokeWidth={2.25} aria-hidden />}
        </button>
      </div>

      {failed ? (
        <p role="alert" className="px-2 text-[12px] text-muted-foreground">
          {report && coversPeriod ? "Refresh failed. Showing the previous results." : "Couldn’t read local timing."}
        </p>
      ) : null}
      {(!report || !coversPeriod) && loading ? (
        <GroupCard className="px-6 py-8 text-center text-[13px] text-muted-foreground">
          <p role="status">Reading Local Timing…</p>
        </GroupCard>
      ) : null}
      {report && coversPeriod && !hasTimedResponses ? (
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
      {scannedAt && customActive.map(bundle => (
        <CustomSpeedSection key={`custom:${bundle.provider.id}`} bundle={bundle} combined={bundle.analytics}
          period={period} scannedAt={scannedAt} focus={focus} compact={compact} onFocus={setFocus} />
      ))}

      {quiet.length > 0 || customQuiet.length > 0 || report?.customUnavailable ? (
        <GroupCard className="space-y-[9px] px-[14px] py-[12px]">
          {quiet.map(({ source, reading }) => (
            <div key={source} className="flex items-center gap-2 text-[13px]">
              <ProviderGlyph iconUrl={icons.get(source)} size={14} className="text-foreground/85" />
              <span className="min-w-0 flex-1 truncate font-medium">{SPEED_SOURCES[source].title}</span>
              <span className="shrink-0 text-[12px] text-muted-foreground">{quietStatus(reading)}</span>
            </div>
          ))}
          {customQuiet.map(({ provider, reading }) => (
            <div key={`custom:${provider.id}`} className="flex items-center gap-2 text-[13px]">
              <ProviderGlyph size={14} className="text-foreground/85" />
              <span className="min-w-0 flex-1 truncate font-medium">{provider.name}</span>
              <span className="shrink-0 text-[12px] text-muted-foreground">{quietStatus(reading)}</span>
            </div>
          ))}
          {report?.customUnavailable ? <p role="alert" className="text-[12px] text-muted-foreground">Couldn’t read custom timing.</p> : null}
        </GroupCard>
      ) : null}
      {hasTimedResponses ? (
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
  return "None This Period"
}
