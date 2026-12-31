import { useEffect, useState } from "react"
import { ChevronDown, Loader2, RotateCw, TriangleAlert } from "lucide-react"
import { CopyUsageCard } from "@/components/modern/copy-usage-card"
import { LimitTiles, MONO_LABEL } from "@/components/modern/limit-tiles"
import { GroupCard, ProviderGlyph } from "@/components/modern/mac-ui"
import { TokenLine, isSpendMetric, isUsageTrend } from "@/components/modern/token-line"
import type { ProviderWidgetGroup } from "@/components/modern/widget-grouped-list"
import { WidgetRow } from "@/components/modern/widget-row"
import { displayMetricLabel } from "@/lib/metric-display"
import { meterFillFraction, meterSeverity, meterState } from "@/lib/meter-state"
import type { DisplayMode } from "@/lib/settings"
import type { SpendTrendDay } from "@/lib/spend-trend"
import type { ShareRow } from "@/lib/usage-share-card"
import { cn } from "@/lib/utils"
import type { WidgetData } from "@/lib/widget-data"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"
import { useModernLayoutStore } from "@/stores/modern-layout-store"

type ProviderCardProps = {
  group: ProviderWidgetGroup
  /** Saved daily cost for the trend. */
  costDays?: SpendTrendDay[]
  compact?: boolean
  displayMode?: DisplayMode
  nowMs?: number
  onRefreshPlugin?: (pluginId: string) => void
  onToggleResetTime?: () => void
  onFocusProvider?: (pluginId: string) => void
  index?: number
}

function shareRowsFor(metrics: WidgetData[], displayMode: DisplayMode, nowMs?: number): ShareRow[] {
  return metrics.flatMap<ShareRow>((metric) => {
    if (metric.loading || !metric.textValue) return []
    const label = displayMetricLabel(metric.label)
    if (metric.bounded && metric.used != null && metric.limit != null) {
      const severity = meterSeverity(meterState(metric, nowMs))
      return [{
        label, value: metric.textValue, detail: metric.textSecondary ?? undefined,
        bar: { fraction: meterFillFraction(metric, displayMode),
          color: severity === "critical" ? "#e6575c" : severity === "warning" ? "#d18b19" : "#4987e7" },
      }]
    }
    // Only export quantities from text rows. Provider messages and identity labels can contain account data.
    return /^(?:[≥~]\s*)?(?:[$€£¥]\s*)?[\d.,]+\s*[KMBT]?\s*(?:tokens?|credits?|hours?|available)?(?:\s*·\s*[\d.,]+\s*[KMBT]?\s*tokens?)?$/i.test(metric.textValue)
      ? [{ label, value: metric.textValue }]
      : []
  })
}

/**
 * One provider: its name, today's tokens beside the usage trend, then limits side by side. Everything
 * else waits behind More, but the token line always shows, wherever Customize places those rows.
 */
export function ProviderCard({
  group, costDays, compact, displayMode = "left", nowMs, onRefreshPlugin, onToggleResetTime, onFocusProvider, index = 0,
}: ProviderCardProps) {
  const expanded = useModernLayoutStore((state) => (state.expandedProviderIds ?? []).includes(group.pluginId))
  const toggleProviderExpanded = useModernLayoutStore((state) => state.toggleProviderExpanded)
  const showIdentity = useAppPreferencesStore((state) => state.showAccountIdentity)

  const all = [...group.metrics, ...group.onDemandMetrics]
  const spend = all.filter(isSpendMetric)
  const hasTokenLine = spend.some((metric) => metric.textValue)
  const trend = all.find((metric) => isUsageTrend(metric) && metric.barChartPoints?.length)
  // Keep Usage Trend standalone when no spend metric has a value for the combined token line.
  const isOther = (metric: WidgetData) => !isSpendMetric(metric) && !(hasTokenLine && isUsageTrend(metric))
  const more = group.onDemandMetrics.filter(isOther)
  const shown = [...group.metrics.filter(isOther), ...(expanded ? more : [])]
  // The message above already says why nothing is there.
  const explained = Boolean(group.warning || group.error)
  const limits = shown.filter((metric) => metric.bounded && !(explained && metric.used == null))
  const rows = shown.filter((metric) => !metric.bounded && !(explained && metric.loading))
  const shareRows = shareRowsFor(all.filter((metric) => shown.includes(metric) || isSpendMetric(metric)), displayMode, nowMs)
  const message = group.status === "error" ? group.error : group.warning
  const gap = compact ? "mt-[7px]" : "mt-[9px]"

  return (
    <section
      className="motion-card"
      style={{ ["--i" as string]: index }}
      aria-label={group.name}
      data-provider={group.pluginId}
    >
      <GroupCard className={compact ? "pb-[8px] pt-[5px]" : "pb-[11px] pt-[7px]"}>
        <header
          className="flex h-[18px] min-w-0 items-center gap-[6px] px-[12px]"
          onClick={onFocusProvider ? () => onFocusProvider(group.pluginId) : undefined}
        >
          <ProviderGlyph iconUrl={group.iconUrl} size={14} className="text-foreground/85" />
          <h3 className="min-w-0 truncate text-[13.5px] font-semibold tracking-[-0.01em]">{group.name}</h3>
          {group.plan ? <span className={cn(MONO_LABEL, "min-w-0 truncate")} title={group.plan}>{group.plan}</span> : null}
          {group.instanceLabel ? <ProviderAccountName label={group.instanceLabel} showIdentity={showIdentity} /> : null}
          {group.status === "loading" ? (
            <Loader2 className="size-3 shrink-0 animate-spin text-muted-foreground" aria-label="Refreshing" />
          ) : null}
          {group.status === "error" ? (
            <>
              <TriangleAlert className="size-3.5 shrink-0 fill-meter-warning text-surface" aria-label="Error" />
              {onRefreshPlugin ? (
                <button
                  type="button"
                  onClick={(event) => {
                    event.stopPropagation()
                    onRefreshPlugin(group.pluginId)
                  }}
                  className="ml-auto flex shrink-0 items-center gap-1 rounded-[6px] px-1 text-[11px] font-medium text-muted-foreground transition-colors hover:text-foreground"
                >
                  <RotateCw className="size-3" aria-hidden />
                  Refresh
                </button>
              ) : null}
            </>
          ) : null}
          <div className="ml-auto flex shrink-0 items-center gap-[4px]" onClick={(event) => event.stopPropagation()}>
            {group.status !== "error" && shareRows.length > 0 ? (
              <CopyUsageCard label={`Copy ${group.name} Screenshot`} card={() => ({
                title: group.name,
                subtitle: useAppPreferencesStore.getState().showAccountIdentity ? group.instanceLabel : undefined,
                rows: shareRows,
              })} />
            ) : null}
          </div>
        </header>
        {message ? (
          <p className="mt-[4px] px-[12px] text-[11px] leading-[15px] text-muted-foreground" role={group.status === "error" ? "alert" : "status"}>
            {message}
          </p>
        ) : null}
        {hasTokenLine ? (
          <div className="mt-[4px] px-[12px]">
            <TokenLine providerId={group.pluginId} provider={group.name} metrics={spend} trend={trend} costDays={costDays} />
          </div>
        ) : null}
        {limits.length > 0 ? (
          <div className={cn("px-[12px]", gap)}>
            <LimitTiles metrics={limits} displayMode={displayMode} nowMs={nowMs} onToggleResetTime={onToggleResetTime} />
          </div>
        ) : null}
        {rows.length > 0 ? (
          <div className="mt-[4px]">
            {rows.map((metric, i) => (
              <WidgetRow key={metric.metricId} data={metric} compact={compact} condensedTop={i > 0 && metric.kind !== "barChart"}
                onRefreshPlugin={onRefreshPlugin} />
            ))}
          </div>
        ) : null}
        {more.length > 0 ? (
          <button
            type="button"
            aria-expanded={expanded}
            aria-label={expanded ? `Show fewer ${group.name} metrics` : `Show more ${group.name} metrics`}
            onClick={() => toggleProviderExpanded(group.pluginId)}
            className={cn(MONO_LABEL, "-mb-[4px] mt-[4px] flex h-[16px] w-full items-center justify-center gap-1 outline-none transition-colors hover:text-foreground focus-visible:text-foreground")}
          >
            {expanded ? "Less" : "More"}
            <ChevronDown className={cn("size-3 transition-transform duration-200", expanded && "rotate-180")} strokeWidth={2} aria-hidden />
          </button>
        ) : null}
      </GroupCard>
    </section>
  )
}

function ProviderAccountName({ label, showIdentity }: { label: string; showIdentity: boolean }) {
  const [revealed, setRevealed] = useState(false)
  useEffect(() => {
    if (!revealed) return
    const hide = () => setRevealed(false)
    const timer = window.setTimeout(hide, 5000)
    window.addEventListener("blur", hide)
    return () => {
      window.clearTimeout(timer)
      window.removeEventListener("blur", hide)
    }
  }, [revealed])
  const className = "min-w-0 max-w-[120px] truncate rounded-full bg-control px-2 py-px text-[10px] font-medium text-muted-foreground"
  if (showIdentity) return <span className={className}>{label}</span>
  return (
    <button type="button" className={cn(className, "hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring")}
      aria-label={revealed ? `${label}. Hide Account Name` : "Reveal Account Name"}
      aria-pressed={revealed} onClick={(event) => {
        event.stopPropagation()
        setRevealed((value) => !value)
      }}>
      {revealed ? label : "Account"}
    </button>
  )
}
