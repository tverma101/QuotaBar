import { useEffect, useMemo, useState } from "react"
import { ChevronDown, Gauge, Loader2, RotateCw } from "lucide-react"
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
  providers: { baseProviderId: string; name: string; iconUrl?: string }[]
  compact?: boolean
}) {
  const { report, scannedAt, scannedDays, loading, failed, focus, period, load, restoreView, setFocus, setPeriod } =
    useGenerationSpeedStore(useShallow((s) => s))
  const [showsOtherProviders, setShowsOtherProviders] = useState(false)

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

  const entries = useMemo(() => {
    if (!report || !scannedAt || !coversPeriod) return []
    return (sourceKey.split(",") as SpeedSource[])
      .flatMap((source) => {
        const reading = report[source]
        if (!reading || (source === "pi" && reading.points.length === 0 && reading.issue == null)) return []
        return [{ source, reading, analytics: analyzeSpeed(reading, period, scannedAt) }]
      })
  }, [report, scannedAt, sourceKey, period, coversPeriod])
  const active = entries.filter(({ analytics }) => analytics.samples > 0)
  const quiet = new Map(entries.filter(({ analytics }) => analytics.samples === 0).map(({ source, reading }) => [source, reading]))
  if (quiet.has("pi")) providerRows.set("pi", { title: "Pi", source: "pi" })
  const custom = useMemo(() => report && scannedAt && coversPeriod
    ? (report.customProviders ?? []).map(bundle => ({
      ...bundle, analytics: analyzeSpeed(bundle.reading, period, scannedAt),
    }))
    : [], [report, scannedAt, coversPeriod, period])
  const customActive = custom.filter(({ analytics }) => analytics.samples > 0)
  const customQuiet = custom.filter(({ analytics }) => analytics.samples === 0)
  const hasTimedResponses = active.length > 0 || customActive.length > 0
  const statusRows: { id: string; title: string; iconUrl?: string; reading?: SpeedReading }[] = report && coversPeriod
    ? [
        ...[...providerRows].flatMap(([id, row]) => {
          const reading = row.source ? quiet.get(row.source) : undefined
          if (row.source && !reading) return []
          return [{ id, title: row.title, iconUrl: row.iconUrl, reading }]
        }),
        ...customQuiet.map(({ provider, reading }) => ({ id: `custom:${provider.id}`, title: provider.name, reading })),
      ]
    : []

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

      {statusRows.length > 0 ? (
        <div className="space-y-[9px] px-2 py-1">
          <button
            type="button"
            aria-expanded={showsOtherProviders}
            onClick={() => setShowsOtherProviders((shown) => !shown)}
            className="flex w-full items-center justify-between gap-2 text-left text-[13px] font-medium text-muted-foreground hover:text-foreground"
          >
            Other Providers
            <ChevronDown aria-hidden className={cn("size-3.5", showsOtherProviders && "rotate-180")} />
          </button>
          {showsOtherProviders && statusRows.map(({ id, title, iconUrl, reading }) => (
            <div key={id} className="flex items-center gap-2 text-[13px]">
              <ProviderGlyph iconUrl={iconUrl} size={14} className="text-foreground/85" />
              <span className="min-w-0 flex-1 truncate font-medium">{title}</span>
              <span className="shrink-0 text-[12px] text-muted-foreground">
                {reading ? quietStatus(reading) : "Timing Unavailable"}
              </span>
            </div>
          ))}
        </div>
      ) : null}
      {report?.customUnavailable ? <p role="alert" className="px-2 text-[12px] text-muted-foreground">Couldn’t read custom timing.</p> : null}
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
  return reading.points.length > 0 ? "None This Period" : "No Timed Responses"
}
