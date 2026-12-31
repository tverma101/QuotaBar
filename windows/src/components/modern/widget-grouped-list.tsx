import { useMemo } from "react"
import { useRetainedSpend } from "@/hooks/app/use-retained-spend"
import { useUsagePresentationStore } from "@/stores/usage-presentation-store"
import { dailySpendTrend } from "@/lib/spend-trend"
import type { PluginMeta, PluginOutput } from "@/lib/plugin-types"
import type { DisplayMode } from "@/lib/settings"
import { metricIdPrefix, parseMetricId } from "@/lib/metric-id"
import { ProviderCard } from "@/components/modern/provider-card"
import { GroupCard } from "@/components/modern/mac-ui"
import type { WidgetData } from "@/lib/widget-data"
import { placeholderWidgetData } from "@/lib/widget-data"
import { descriptorLabel } from "@/lib/metric-registry"
import { cn } from "@/lib/utils"

export type ProviderGroupStatus = "ready" | "loading" | "error"

export type ProviderWidgetGroup = {
  pluginId: string
  /** Why live data is missing or stale, such as a rate limit. */
  warning?: string | null
  name: string
  instanceLabel?: string
  iconUrl?: string
  brandColor?: string
  plan?: string
  status: ProviderGroupStatus
  error?: string | null
  /** Rows above the fold. */
  metrics: WidgetData[]
  /** Rows behind the provider's More button. Its token rows still show on the card. */
  onDemandMetrics: WidgetData[]
}

type ProviderRuntimeState = {
  data: PluginOutput | null
  loading: boolean
  error: string | null
}

type WidgetGroupedListProps = {
  groups: ProviderWidgetGroup[]
  compact?: boolean
  className?: string
  displayMode?: DisplayMode
  nowMs?: number
  onRefreshPlugin?: (pluginId: string) => void
  onToggleResetTime?: () => void
  onFocusProvider?: (pluginId: string) => void
  onOpenCustomize?: () => void
}

export function WidgetGroupedList({
  groups,
  compact,
  className,
  displayMode,
  nowMs,
  onRefreshPlugin,
  onToggleResetTime,
  onFocusProvider,
  onOpenCustomize,
}: WidgetGroupedListProps) {
  const showsCost = useUsagePresentationStore((s) => groups.some((group) => s.costFocusedCards.includes(group.pluginId)))
  const { rows } = useRetainedSpend(showsCost, 30)
  const day = nowMs === undefined ? undefined : new Date(nowMs).setHours(0, 0, 0, 0)
  const costDays = useMemo(() => {
    if (!showsCost || !rows) return null
    const now = day === undefined ? new Date() : new Date(day)
    return new Map([...new Set(rows.map((row) => row.instanceId))]
      .map((id) => [id, dailySpendTrend(rows.filter((row) => row.instanceId === id), "cost", 30, now)]))
  }, [showsCost, rows, day])
  if (groups.length === 0) {
    return (
      <GroupCard className="px-4 py-6 text-center">
        <p className="text-[13px] font-semibold">No Metrics on the Dashboard</p>
        <p className="mt-1 text-[12px] text-muted-foreground">Turn on a provider or a metric in Customize.</p>
        {onOpenCustomize ? (
          <button
            type="button"
            onClick={onOpenCustomize}
            className="mt-3 rounded-[7px] bg-control px-3 py-1 text-[12px] font-medium transition-colors hover:bg-control-hover"
          >
            Open Customize
          </button>
        ) : null}
      </GroupCard>
    )
  }

  return (
    <div className={cn("flex flex-col motion-stagger", compact ? "gap-[5px]" : "gap-[8px]", className)}>
      {groups.map((group, index) => (
        <ProviderCard
          key={group.pluginId}
          group={group}
          costDays={costDays?.get(group.pluginId)}
          compact={compact}
          displayMode={displayMode}
          nowMs={nowMs}
          onRefreshPlugin={onRefreshPlugin}
          onToggleResetTime={onToggleResetTime}
          onFocusProvider={onFocusProvider}
          index={index}
        />
      ))}
    </div>
  )
}

function badgeError(output: PluginOutput | null): string | null {
  const badge = output?.lines.find((line) => line.type === "badge" && line.label === "Error")
  return badge && badge.type === "badge" ? (badge.text ?? null) : null
}

export function buildProviderWidgetGroups(args: {
  placedMetricIds: string[]
  providerOrder: string[]
  metricOrderByProvider: Record<string, string[]>
  widgetDataById: Map<string, WidgetData>
  getMeta: (pluginId: string) => PluginMeta | undefined
  /** Probe state per provider; without it every placed metric shows (placeholder when missing). */
  getState?: (pluginId: string) => ProviderRuntimeState | undefined
  isOnDemand?: (metricId: string, baseProviderId: string, lineLabel: string) => boolean
  isBounded?: (metricId: string) => boolean
}): ProviderWidgetGroup[] {
  const {
    placedMetricIds,
    providerOrder,
    metricOrderByProvider,
    widgetDataById,
    getMeta,
    getState,
    isOnDemand,
    isBounded,
  } = args

  const placedSet = new Set(placedMetricIds)
  const providersWithMetrics = new Set<string>()
  for (const id of placedMetricIds) {
    const pluginId = parseMetricId(id)?.pluginId
    if (pluginId) providersWithMetrics.add(pluginId)
  }

  const order =
    providerOrder.length > 0
      ? providerOrder.filter((p) => providersWithMetrics.has(p))
      : Array.from(providersWithMetrics)

  for (const p of providersWithMetrics) {
    if (!order.includes(p)) order.push(p)
  }

  return order
    .map((pluginId): ProviderWidgetGroup | null => {
      const meta = getMeta(pluginId)
      if (!meta) return null
      const state = getState?.(pluginId)
      const error = state?.error ?? badgeError(state?.data ?? null)
      const hasData = Boolean(state?.data?.lines.length) && !error
      const status: ProviderGroupStatus = error ? "error" : state?.loading ? "loading" : "ready"
      const baseProviderId = meta.baseProviderId ?? meta.id
      const orderIds =
        metricOrderByProvider[pluginId] ??
        placedMetricIds.filter((id) => id.startsWith(metricIdPrefix(pluginId)))
      const metrics: WidgetData[] = []
      const onDemandMetrics: WidgetData[] = []
      for (const id of orderIds) {
        if (!placedSet.has(id)) continue
        const label = descriptorLabel(id)
        let data = widgetDataById.get(id)
        // Once a provider has answered, optional rows it did not report stay hidden (macOS).
        if (!data && hasData) continue
        data ??= placeholderWidgetData({
          metricId: id,
          label,
          displayName: meta.name,
          bounded: isBounded?.(id),
        })
        if (isOnDemand?.(id, baseProviderId, label)) onDemandMetrics.push(data)
        else metrics.push(data)
      }
      if (metrics.length === 0 && onDemandMetrics.length === 0) return null
      // A provider always keeps at least one row above the fold.
      if (metrics.length === 0) metrics.push(...onDemandMetrics.splice(0))
      let name = meta.name
      if (meta.instanceLabel && name.endsWith(` (${meta.instanceLabel})`)) {
        name = name.slice(0, -(meta.instanceLabel.length + 3))
      }
      return {
        pluginId,
        name,
        instanceLabel: meta.instanceLabel,
        iconUrl: meta.iconUrl,
        brandColor: meta.brandColor,
        plan: state?.data?.plan,
        status,
        error,
        warning: state?.data?.warning ?? null,
        metrics,
        onDemandMetrics,
      }
    })
    .filter((g): g is ProviderWidgetGroup => g !== null)
}
