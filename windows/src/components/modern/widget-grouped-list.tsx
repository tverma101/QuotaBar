import { useState } from "react"
import { ChevronDown, Loader2, RotateCw, TriangleAlert } from "lucide-react"
import type { PluginMeta, PluginOutput } from "@/lib/plugin-types"
import type { AccountCardFamily } from "@/lib/modern-layout"
import type { DisplayMode } from "@/lib/settings"
import { metricIdPrefix, parseMetricId } from "@/lib/metric-id"
import { WidgetRow } from "@/components/modern/widget-row"
import { GroupCard, ProviderGlyph } from "@/components/modern/mac-ui"
import type { WidgetData } from "@/lib/widget-data"
import { placeholderWidgetData } from "@/lib/widget-data"
import { descriptorLabel } from "@/lib/metric-registry"
import { cn } from "@/lib/utils"

export type ProviderGroupStatus = "ready" | "loading" | "error"

export type ProviderWidgetGroup = {
  pluginId: string
  name: string
  family?: AccountCardFamily
  instanceLabel?: string
  iconUrl?: string
  brandColor?: string
  plan?: string
  status: ProviderGroupStatus
  error?: string | null
  /** Rows above the fold. */
  metrics: WidgetData[]
  /** Rows behind the provider's caret. */
  onDemandMetrics: WidgetData[]
}

type ProviderRuntimeState = {
  data: PluginOutput | null
  loading: boolean
  error: string | null
}

type WidgetGroupedListProps = {
  groups: ProviderWidgetGroup[]
  combineAccounts?: Partial<Record<AccountCardFamily, boolean>>
  showAccountIdentity?: boolean
  compact?: boolean
  className?: string
  displayMode?: DisplayMode
  onToggleDisplayMode?: () => void
  onToggleResetMode?: () => void
  nowMs?: number
  onRefreshPlugin?: (pluginId: string) => void
  onFocusProvider?: (pluginId: string) => void
  onOpenCustomize?: () => void
}

export function WidgetGroupedList({
  groups,
  combineAccounts,
  showAccountIdentity = true,
  compact,
  className,
  displayMode,
  onToggleDisplayMode,
  onToggleResetMode,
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

  const cards = new Map<string, ProviderWidgetGroup[]>()
  for (const group of groups) {
    const family = group.family
    const key = family && combineAccounts?.[family] !== false ? family : group.pluginId
    const card = cards.get(key)
    const visibleGroup = showAccountIdentity ? group : { ...group, instanceLabel: undefined }
    if (card) card.push(visibleGroup)
    else cards.set(key, [visibleGroup])
  }

  const sectionProps = {
    compact, displayMode, onToggleDisplayMode, onToggleResetMode, nowMs, onRefreshPlugin, onFocusProvider,
  }

  return (
    <div className={cn("flex flex-col motion-stagger", compact ? "gap-[14px]" : "gap-[22px]", className)}>
      {[...cards].map(([key, sections], index) => (
        <div key={key} className="motion-card" style={{ ["--i" as string]: index }}>
          <GroupCard className={compact ? "py-px" : "py-0.5"}>
            {sections.length === 1 ? (
              <ProviderSection group={sections[0]} {...sectionProps} />
            ) : (
              <AccountCard sections={sections} {...sectionProps} />
            )}
          </GroupCard>
        </div>
      ))}
    </div>
  )
}

function MetricRows({
  metrics,
  compact,
  displayMode,
  onToggleDisplayMode,
  onToggleResetMode,
  nowMs,
  onRefreshPlugin,
  previousIsText = false,
}: {
  metrics: WidgetData[]
  compact?: boolean
  displayMode?: DisplayMode
  onToggleDisplayMode?: () => void
  onToggleResetMode?: () => void
  nowMs?: number
  onRefreshPlugin?: (pluginId: string) => void
  previousIsText?: boolean
}) {
  return metrics.map((m, i) => {
    const prev = i === 0 ? null : metrics[i - 1]
    const prevText = i === 0 ? previousIsText : !prev!.bounded && prev!.kind !== "barChart"
    const isText = !m.bounded && m.kind !== "barChart"
    return (
      <WidgetRow
        key={m.metricId}
        data={m}
        compact={compact}
        displayMode={displayMode}
        onToggleDisplayMode={onToggleDisplayMode}
        onToggleResetMode={onToggleResetMode}
        nowMs={nowMs}
        condensedTop={isText && prevText}
        onRefreshPlugin={onRefreshPlugin}
      />
    )
  })
}

type ProviderSectionProps = Omit<WidgetGroupedListProps, "groups" | "combineAccounts" | "showAccountIdentity" | "onOpenCustomize" | "className">

function AccountCard({ sections, compact, ...sectionProps }: ProviderSectionProps & {
  sections: ProviderWidgetGroup[]
}) {
  const [open, setOpen] = useState(false)
  const first = sections[0]
  const family = first.family === "codex" ? "Codex" : "Claude"
  const accounts = first.family === "claude" ? "Sources" : "Accounts"
  const needsAttention = sections.some((section) => section.status === "error")
  const refreshing = sections.some((section) => section.status === "loading")
  return (
    <section aria-label={family}>
      <header className="flex items-center gap-[7px] px-[14px] pb-1 pt-[14px]">
        <ProviderGlyph iconUrl={first.iconUrl} size={compact ? 14 : 16} className="text-muted-foreground" />
        <h3 className={cn("font-semibold", compact ? "text-[15px]" : "text-[16px]")}>{family}</h3>
        {refreshing ? <Loader2 className="size-3 animate-spin text-muted-foreground" aria-label="Updating" /> : null}
        {needsAttention ? <TriangleAlert className="size-3.5 text-meter-warning" aria-label="Account needs attention" /> : null}
      </header>
      <button
        type="button"
        aria-expanded={open}
        onClick={() => setOpen(!open)}
        className="flex w-full items-center justify-between gap-2 px-[14px] py-[6px] text-left text-[12px] font-medium text-muted-foreground"
      >
        {accounts} ({sections.length})
        <ChevronDown className={cn("size-3", open && "rotate-180")} aria-hidden />
      </button>
      {open ? sections.map((group, index) => (
        <ProviderSection
          key={group.pluginId}
          group={group}
          accountLabel={group.instanceLabel || `${family} ${index + 1}`}
          compact={compact}
          {...sectionProps}
        />
      )) : null}
    </section>
  )
}

function ProviderSection({
  group,
  compact,
  displayMode,
  onToggleDisplayMode,
  onToggleResetMode,
  nowMs,
  onRefreshPlugin,
  onFocusProvider,
  accountLabel,
}: ProviderSectionProps & { group: ProviderWidgetGroup; accountLabel?: string }) {
  const [expanded, setExpanded] = useState(false)
  const last = group.metrics[group.metrics.length - 1]
  const lastIsText = Boolean(last && !last.bounded && last.kind !== "barChart")

  return (
    <section
      aria-label={accountLabel ?? group.name}
      data-provider={group.pluginId}
    >
      <header
        className="flex min-w-0 items-center gap-[7px] px-[14px] pb-[6px] pt-[14px]"
        onClick={onFocusProvider ? () => onFocusProvider(group.pluginId) : undefined}
      >
        <ProviderGlyph iconUrl={group.iconUrl} size={compact ? 14 : 16} className="text-muted-foreground" />
        <h3 className={cn("min-w-0 truncate font-semibold tracking-[-0.01em]", compact ? "text-[15px] leading-[18px]" : "text-[16px] leading-[19px]")}>
          {accountLabel ?? group.name}
        </h3>
        {group.plan ? (
          <span className={cn("min-w-0 truncate font-mono uppercase tracking-[0.8px] text-muted-foreground", compact ? "text-[8.5px]" : "text-[9.5px]")}>
            {group.plan}
          </span>
        ) : null}
        {group.instanceLabel && !accountLabel ? (
          <span className="min-w-0 max-w-[120px] truncate rounded-full bg-control px-2 py-px text-[10px] font-medium text-muted-foreground">
            {group.instanceLabel}
          </span>
        ) : null}
        {group.status === "loading" ? (
          <Loader2 className="size-3 shrink-0 animate-spin text-muted-foreground" aria-label="Updating" />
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
                className="flex shrink-0 items-center gap-1 rounded-[6px] px-1 text-[11px] font-medium text-muted-foreground transition-colors hover:text-foreground"
              >
                <RotateCw className="size-3" aria-hidden />
                Refresh
              </button>
            ) : null}
          </>
        ) : null}
      </header>
      {group.status === "error" && group.error ? (
        <p className={cn("px-[14px] text-muted-foreground", compact ? "py-[4px] text-[11px]" : "py-[6px] text-[12px]")} role="alert">
          {group.error}
        </p>
      ) : null}
      <MetricRows
        metrics={group.metrics}
        compact={compact}
        displayMode={displayMode}
        onToggleDisplayMode={onToggleDisplayMode}
        onToggleResetMode={onToggleResetMode}
        nowMs={nowMs}
        onRefreshPlugin={onRefreshPlugin}
      />
      {group.onDemandMetrics.length > 0 ? (
        <button
          type="button"
          aria-expanded={expanded}
          aria-label={expanded ? `Show fewer ${accountLabel ?? group.name} metrics` : `Show more ${accountLabel ?? group.name} metrics`}
          onClick={() => setExpanded((v) => !v)}
          className="mx-4 flex w-[calc(100%-32px)] items-center justify-center gap-1 border-t border-hairline py-[7px] font-mono text-[9px] font-semibold uppercase tracking-wider text-muted-foreground hover:text-foreground"
        >
          {expanded ? "Less" : "More"}
          <ChevronDown className={cn("size-2.5 transition-transform duration-200", expanded && "rotate-180")} strokeWidth={2} aria-hidden />
        </button>
      ) : null}
      {expanded ? (
        <MetricRows
          metrics={group.onDemandMetrics}
          compact={compact}
          displayMode={displayMode}
          onToggleDisplayMode={onToggleDisplayMode}
          onToggleResetMode={onToggleResetMode}
          nowMs={nowMs}
          onRefreshPlugin={onRefreshPlugin}
          previousIsText={lastIsText}
        />
      ) : null}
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
        family: baseProviderId === "codex" || baseProviderId === "claude" ? baseProviderId : undefined,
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
