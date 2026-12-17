import { useId, useState } from "react"
import { Loader2, RotateCw, TriangleAlert } from "lucide-react"
import type { PluginMeta, PluginOutput } from "@/lib/plugin-types"
import type { DisplayMode } from "@/lib/settings"
import { metricIdPrefix, parseMetricId } from "@/lib/metric-id"
import { StatCell, WidgetRow } from "@/components/modern/widget-row"
import { CardDisclosure } from "@/components/card-disclosure"
import { GroupCard, ProviderGlyph } from "@/components/modern/mac-ui"
import type { WidgetData } from "@/lib/widget-data"
import { placeholderWidgetData } from "@/lib/widget-data"
import { descriptorLabel } from "@/lib/metric-registry"
import { isSpendTile } from "@/lib/metric-display"
import { cn } from "@/lib/utils"

export type ProviderGroupStatus = "ready" | "loading" | "error"

export type ProviderWidgetGroup = {
  pluginId: string
  name: string
  instanceLabel?: string
  iconUrl?: string
  brandColor?: string
  plan?: string
  status: ProviderGroupStatus
  error?: string | null
  /** Rows above the fold. */
  metrics: WidgetData[]
  /** Rows behind the provider's bottom disclosure. */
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
  onFocusProvider,
  onOpenCustomize,
}: WidgetGroupedListProps) {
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
    <div className={cn("flex flex-col motion-stagger", compact ? "gap-[14px]" : "gap-[22px]", className)}>
      {groups.map((group, index) => (
        <ProviderSection
          key={group.pluginId}
          group={group}
          compact={compact}
          displayMode={displayMode}
          nowMs={nowMs}
          onRefreshPlugin={onRefreshPlugin}
          onFocusProvider={onFocusProvider}
          index={index}
        />
      ))}
    </div>
  )
}

type CardRow =
  | { kind: "metric"; data: WidgetData; condensedTop: boolean }
  /** Two or more consecutive spend tiles, laid side by side as one stat strip (macOS `spendStrip`). */
  | { kind: "spendStrip"; items: WidgetData[]; followsDisclosure: boolean }

/**
 * Card rows for one side of the disclosure: runs of two or more spend tiles fold into a strip, and a
 * text row directly under another text row pulls up so one-liners read as a cluster. Neither rule
 * crosses the disclosure, matching macOS `groupingSpendStrips` / `condensedTextRowOffsets`.
 */
export function groupCardRows(metrics: WidgetData[], followsDisclosure = false): CardRow[] {
  const rows: CardRow[] = []
  let run: WidgetData[] = []
  const flush = () => {
    if (run.length >= 2) {
      rows.push({ kind: "spendStrip", items: run, followsDisclosure: followsDisclosure && rows.length === 0 })
    } else {
      for (const data of run) rows.push({ kind: "metric", data, condensedTop: condensed(data) })
    }
    run = []
  }
  const condensed = (data: WidgetData) => {
    const index = metrics.indexOf(data)
    return index > 0 && !metrics[index - 1].bounded && !data.bounded
  }
  for (const data of metrics) {
    if (data.spendTile) {
      run.push(data)
    } else {
      flush()
      rows.push({ kind: "metric", data, condensedTop: condensed(data) })
    }
  }
  flush()
  return rows
}

function SpendStrip({
  items,
  followsDisclosure,
  compact,
}: {
  items: WidgetData[]
  followsDisclosure: boolean
  compact?: boolean
}) {
  return (
    <div
      className={cn(
        "relative grid gap-x-2 px-4",
        compact ? "gap-y-[5px] pb-[5px]" : "gap-y-[7px] pb-[7px]",
        followsDisclosure ? (compact ? "pt-[3px]" : "pt-[4px]") : compact ? "pt-[5px]" : "pt-[7px]",
      )}
      // As many cells per line as fit without squeezing their figures; the rest wrap.
      style={{ gridTemplateColumns: `repeat(auto-fill, minmax(${items.length === 2 ? 108 : 84}px, 1fr))` }}
      data-spend-strip=""
    >
      {followsDisclosure ? null : <span aria-hidden className="absolute inset-x-4 top-0 h-px bg-hairline" />}
      {items.map((data) => <StatCell key={data.metricId} data={data} compact={compact} />)}
    </div>
  )
}

function CardRows({
  rows,
  compact,
  displayMode,
  nowMs,
  onRefreshPlugin,
}: {
  rows: CardRow[]
  compact?: boolean
  displayMode?: DisplayMode
  nowMs?: number
  onRefreshPlugin?: (pluginId: string) => void
}) {
  return rows.map((row) =>
    row.kind === "spendStrip" ? (
      <SpendStrip
        key={`spend-strip:${row.items.map((item) => item.metricId).join(",")}`}
        items={row.items}
        followsDisclosure={row.followsDisclosure}
        compact={compact}
      />
    ) : (
      <WidgetRow
        key={row.data.metricId}
        data={row.data}
        compact={compact}
        displayMode={displayMode}
        nowMs={nowMs}
        condensedTop={row.condensedTop}
        onRefreshPlugin={onRefreshPlugin}
      />
    ),
  )
}

/**
 * One provider card (macOS `ProviderSectionView`): the header sits inside the card, Always Visible
 * rows follow, and a centered MORE / LESS disclosure at the bottom reveals the On Demand rows below it.
 */
function ProviderSection({
  group,
  compact,
  displayMode,
  nowMs,
  onRefreshPlugin,
  onFocusProvider,
  index = 0,
}: {
  group: ProviderWidgetGroup
  compact?: boolean
  displayMode?: DisplayMode
  nowMs?: number
  onRefreshPlugin?: (pluginId: string) => void
  onFocusProvider?: (pluginId: string) => void
  index?: number
}) {
  const [expanded, setExpanded] = useState(false)
  const onDemandId = useId()
  const hasOnDemand = group.onDemandMetrics.length > 0

  return (
    <section
      className="motion-card"
      style={{ ["--i" as string]: index }}
      aria-label={group.name}
      data-provider={group.pluginId}
    >
      <GroupCard className={compact ? "py-px" : "py-[2px]"}>
        <header
          className={cn(
            "flex min-w-0 items-center gap-[7px] px-4",
            compact ? "pt-[8px] pb-[4px]" : "pt-[10px] pb-[5px]",
          )}
        >
          <ProviderGlyph iconUrl={group.iconUrl} size={compact ? 14 : 16} className="shrink-0 text-foreground/85" />
          <div className="flex min-w-0 items-baseline gap-[6px]">
            <h3 className={cn("min-w-0 truncate font-semibold", compact ? "text-[15px] leading-[18px]" : "text-[16px] leading-[19px]")}>
              {onFocusProvider ? (
                <button
                  type="button"
                  className="block max-w-full truncate rounded-sm text-left hover:text-primary focus-visible:outline-2 focus-visible:outline-ring"
                  onClick={() => onFocusProvider(group.pluginId)}
                >
                  {group.name}
                </button>
              ) : group.name}
            </h3>
            {group.plan ? (
              <span
                className={cn(
                  "min-w-0 truncate font-mono font-semibold uppercase tracking-[0.8px] text-muted-foreground",
                  compact ? "text-[8.5px] leading-[12px]" : "text-[9.5px] leading-[13px]",
                )}
              >
                {group.plan}
              </span>
            ) : null}
          </div>
          {group.instanceLabel ? (
            <span className="min-w-0 max-w-[120px] truncate rounded-full bg-control px-2 py-px text-[10px] font-medium text-muted-foreground">
              {group.instanceLabel}
            </span>
          ) : null}
          <div className="ml-auto flex shrink-0 items-center gap-0.5">
            {group.status === "loading" ? (
              <Loader2 className="size-3 animate-spin text-muted-foreground" role="img" aria-label="Refreshing" />
            ) : null}
            {group.status === "error" ? (
              <>
                <TriangleAlert className="size-3.5 fill-meter-warning text-surface" role="img" aria-label="Error" />
                {onRefreshPlugin ? (
                  <button
                    type="button"
                    aria-label={`Refresh ${group.name}`}
                    onClick={() => onRefreshPlugin(group.pluginId)}
                    className="flex min-h-6 min-w-6 items-center justify-center rounded-sm text-muted-foreground hover:bg-control-hover hover:text-foreground focus-visible:outline-2 focus-visible:outline-ring"
                  >
                    <RotateCw className="size-3" aria-hidden />
                  </button>
                ) : null}
              </>
            ) : null}
          </div>
        </header>
        {group.status === "error" && group.error ? (
          <p className={cn("wrap-anywhere px-4 text-muted-foreground", compact ? "py-[4px] text-[11px]" : "py-[6px] text-[12px]")} role="alert">
            {group.error}
          </p>
        ) : null}
        <CardRows
          rows={groupCardRows(group.metrics)}
          compact={compact}
          displayMode={displayMode}
          nowMs={nowMs}
          onRefreshPlugin={onRefreshPlugin}
        />
        {hasOnDemand ? (
          <>
            <CardDisclosure
              expanded={expanded}
              onToggle={() => setExpanded((value) => !value)}
              controls={onDemandId}
              providerName={group.name}
              compact={compact}
            />
            <div id={onDemandId} hidden={!expanded}>
              {expanded ? (
                <CardRows
                  rows={groupCardRows(group.onDemandMetrics, true)}
                  compact={compact}
                  displayMode={displayMode}
                  nowMs={nowMs}
                  onRefreshPlugin={onRefreshPlugin}
                />
              ) : null}
            </div>
          </>
        ) : null}
      </GroupCard>
    </section>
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
        if (isSpendTile(baseProviderId, data.label)) data = { ...data, spendTile: true }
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
        metrics,
        onDemandMetrics,
      }
    })
    .filter((g): g is ProviderWidgetGroup => g !== null)
}
