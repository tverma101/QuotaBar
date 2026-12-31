import {
  DndContext,
  KeyboardSensor,
  PointerSensor,
  closestCenter,
  type DragEndEvent,
  useSensor,
  useSensors,
  useDroppable,
} from "@dnd-kit/core"
import {
  SortableContext,
  arrayMove,
  sortableKeyboardCoordinates,
  useSortable,
  verticalListSortingStrategy,
} from "@dnd-kit/sortable"
import { CSS } from "@dnd-kit/utilities"
import { ChevronRight, Settings, Star } from "lucide-react"
import { useEffect } from "react"
import { useShallow } from "zustand/react/shallow"
import { GripLines, GroupCard, MacSwitch, ProviderGlyph, SectionHeader } from "@/components/modern/mac-ui"
import { displayMetricLabel } from "@/lib/metric-display"
import { cn } from "@/lib/utils"
import { useModernLayoutStore } from "@/stores/modern-layout-store"
import type { CustomizeAccount } from "@/lib/customization"

export type CustomizeProvider = {
  id: string
  name: string
  iconUrl?: string
  enabled: boolean
  metricCount: number
  /** A login or local usage for this provider exists on this PC. */
  setupFound?: boolean
  family?: string
  accounts?: CustomizeAccount[]
}

export type CustomizeMetric = {
  id: string
  lineLabel: string
  placed: boolean
  onDemand: boolean
  pinnable: boolean
}

function useListSensors() {
  return useSensors(
    useSensor(PointerSensor, { activationConstraint: { distance: 4 } }),
    useSensor(KeyboardSensor, { coordinateGetter: sortableKeyboardCoordinates }),
  )
}

function rowPadding(compact?: boolean) {
  return compact ? "py-[6px]" : "py-[9px]"
}

function SortableProviderRow({
  provider,
  compact,
  onToggle,
  onOpen,
}: {
  provider: CustomizeProvider
  compact?: boolean
  onToggle: () => void
  onOpen: () => void
}) {
  const { attributes, listeners, setNodeRef, transform, transition, isDragging } = useSortable({
    id: provider.id,
    disabled: { draggable: !provider.enabled, droppable: !provider.enabled },
  })
  return (
    <li
      ref={setNodeRef}
      style={{ transform: CSS.Transform.toString(transform), transition }}
      className={cn(
        "relative flex items-center gap-[10px] px-[12px] transition-colors hover:bg-surface-hover",
        compact ? "py-[4px]" : "py-[6px]",
        isDragging && "z-10 rounded-[10px] bg-surface-hover shadow-lg",
      )}
    >
      <button
        type="button"
        className="-m-1 shrink-0 cursor-grab touch-none p-1 active:cursor-grabbing"
        aria-label={`Reorder ${provider.name}`}
        {...attributes}
        {...listeners}
        disabled={!provider.enabled}
      >
        <GripLines />
      </button>
      <button
        type="button"
        onClick={onOpen}
        className={cn(
          "flex min-w-0 flex-1 items-center gap-[10px] rounded-sm text-left focus-visible:outline-2 focus-visible:outline-ring",
          !provider.enabled && "opacity-45",
        )}
        aria-label={`${provider.name} metrics`}
        data-panel-focus-key={`customize-provider:${provider.id}`}
      >
        <ProviderGlyph iconUrl={provider.iconUrl} size={compact ? 15 : 17} className="text-foreground" />
        <span className="min-w-0 flex-1">
          <span className={cn("block truncate font-semibold", compact ? "text-[13px]" : "text-[14px]")} title={provider.name}>{provider.name}</span>
          <span className={cn("block text-muted-foreground", compact ? "text-[11px]" : "text-[12px]")}>
            {(provider.accounts?.length ?? 0) > 1
              ? (() => {
                const accounts = provider.accounts!
                const enabledCount = accounts.filter((account) => account.enabled).length
                const noun = provider.family === "Claude" ? "sources" : "accounts"
                return `${enabledCount} of ${accounts.length} ${noun} enabled`
              })()
              : `${provider.metricCount} ${provider.metricCount === 1 ? "metric" : "metrics"}`}
            {provider.enabled || !provider.setupFound ? null : " · Setup Found"}
          </span>
        </span>
      </button>
      <button type="button" onClick={onOpen} className={cn("-mx-1 shrink-0 p-1 text-muted-foreground/70", !provider.enabled && "opacity-60")} aria-hidden tabIndex={-1}>
        <ChevronRight className="size-4" strokeWidth={2.25} />
      </button>
      <MacSwitch
        checked={provider.enabled}
        onCheckedChange={onToggle}
        label={`Show ${provider.name}`}
        compact={compact}
        className={cn(!provider.enabled && "opacity-60")}
      />
    </li>
  )
}

export function CustomizeProviderList({
  providers,
  compact,
  onToggleProvider,
  onReorder,
  onOpenProvider,
  onOpenSettings,
}: {
  providers: CustomizeProvider[]
  compact?: boolean
  onToggleProvider: (id: string) => void
  onReorder: (order: string[]) => void
  onOpenProvider: (id: string) => void
  onOpenSettings: () => void
}) {
  const sensors = useListSensors()
  // Only enabled providers are draggable. Passing just the enabled subset to `onReorder` lets
  // `handleReorder` weave them into their original slots via `reorderSubsetPreservingRest`,
  // keeping disabled and dormant providers at their exact relative positions.
  const enabledProviders = providers.filter((p) => p.enabled)
  const availableProviders = providers.filter((p) => !p.enabled)
  const enabledIds = enabledProviders.map((p) => p.id)
  const onDragEnd = (event: DragEndEvent) => {
    const { active, over } = event
    if (!over || active.id === over.id) return
    const from = enabledIds.indexOf(String(active.id))
    const to = enabledIds.indexOf(String(over.id))
    if (from >= 0 && to >= 0) onReorder(arrayMove(enabledIds, from, to))
  }

  return (
    <div className={cn("flex flex-col", compact ? "gap-[8px]" : "gap-[14px]")}>
      <DndContext sensors={sensors} collisionDetection={closestCenter} onDragEnd={onDragEnd}>
        <SortableContext items={enabledIds} strategy={verticalListSortingStrategy}>
          {[
            { title: "Enabled", items: enabledProviders },
            { title: "Available", items: availableProviders },
          ].map(({ title, items }) => items.length > 0 ? (
            <section key={title}>
              <SectionHeader>{title}</SectionHeader>
              <GroupCard className="overflow-hidden py-[4px]">
                <ul aria-label={`${title} Providers`}>
                  {items.map((provider) => (
                    <SortableProviderRow
                      key={provider.id}
                      provider={provider}
                      compact={compact}
                      onToggle={() => onToggleProvider(provider.id)}
                      onOpen={() => onOpenProvider(provider.id)}
                    />
                  ))}
                </ul>
              </GroupCard>
            </section>
          ) : null)}
        </SortableContext>
      </DndContext>
      <GroupCard>
        <button
          type="button"
          onClick={onOpenSettings}
          data-panel-focus-key="customize-settings"
          className={cn("flex w-full items-center gap-[12px] rounded-[12px] px-[14px] text-left transition-colors hover:bg-surface-hover", rowPadding(compact))}
        >
          <Settings className="size-[18px] shrink-0 text-foreground/80" strokeWidth={1.75} aria-hidden />
          <span className="min-w-0 flex-1">
            <span className={cn("block font-semibold", compact ? "text-[13px]" : "text-[14px]")}>Settings</span>
            <span className={cn("block truncate text-muted-foreground", compact ? "text-[11px]" : "text-[12px]")}>
              Notifications, appearance and more
            </span>
          </span>
          <ChevronRight className="size-4 shrink-0 text-muted-foreground/70" strokeWidth={2.25} aria-hidden />
        </button>
      </GroupCard>
    </div>
  )
}

const DIVIDER_ID = "__on-demand__"
const EMPTY_ALWAYS_ID = "__empty-always__"
const EMPTY_ON_DEMAND_ID = "__empty-on-demand__"

function SortableMetricRow({
  metric,
  compact,
  roundTop,
  roundBottom,
  pinned,
  onTogglePin,
  onTogglePlaced,
}: {
  metric: CustomizeMetric
  compact?: boolean
  roundTop: boolean
  roundBottom: boolean
  pinned: boolean
  onTogglePin: () => void
  onTogglePlaced: (placed: boolean) => void
}) {
  const label = displayMetricLabel(metric.lineLabel)
  const { attributes, listeners, setNodeRef, transform, transition, isDragging } = useSortable({ id: metric.id })
  return (
    <li
      ref={setNodeRef}
      style={{ transform: CSS.Transform.toString(transform), transition }}
      className={cn(
        "relative flex items-center gap-[10px] px-[12px]",
        rowPadding(compact),
        roundTop && "rounded-t-[12px] pt-[12px]",
        roundBottom && "rounded-b-[12px] pb-[12px]",
        isDragging && "z-10 rounded-[10px] bg-surface-hover shadow-lg",
      )}
    >
      <button
        type="button"
        className="-m-1 shrink-0 cursor-grab touch-none p-1 active:cursor-grabbing"
        aria-label={`Reorder ${label}`}
        {...attributes}
        {...listeners}
      >
        <GripLines />
      </button>
      <span className={cn("min-w-0 flex-1 truncate", compact ? "text-[13px]" : "text-[14px]", !metric.placed && "text-muted-foreground")} title={label}>
        {label}
      </span>
      {metric.pinnable || pinned ? (
        <button
          type="button"
          aria-label={`Pin ${label} to tray`}
          aria-pressed={pinned}
          onClick={onTogglePin}
          className={cn(
            "grid size-7 shrink-0 place-items-center rounded-[6px] hover:bg-control-hover focus-visible:outline-2 focus-visible:outline-ring",
            pinned ? "text-primary" : "text-muted-foreground",
          )}
        >
          <Star className={cn("size-4", pinned && "fill-current")} aria-hidden />
        </button>
      ) : null}
      <MacSwitch checked={metric.placed} onCheckedChange={onTogglePlaced} label={`Show ${label}`} compact={compact} />
    </li>
  )
}

function SectionDivider({ compact }: { compact?: boolean }) {
  const { setNodeRef } = useSortable({ id: DIVIDER_ID, disabled: true })
  return (
    <div ref={setNodeRef} className={compact ? "pt-[8px]" : "pt-[14px]"}>
      <SectionHeader>On Demand</SectionHeader>
    </div>
  )
}

function EmptyMetricSection({ id }: { id: string }) {
  const { setNodeRef, isOver } = useDroppable({ id })
  return (
    <li ref={setNodeRef} className={cn("rounded-[8px] border border-dashed border-hairline px-3 py-2 text-[12px] text-muted-foreground", isOver && "bg-control-hover")}>
      Drag metrics here
    </li>
  )
}

export function CustomizeAccountControls({ accounts, current, family, showIdentity, onSelect, onToggle }: {
  accounts: CustomizeAccount[]
  current: string
  family: string
  showIdentity: boolean
  onSelect: (id: string) => void
  onToggle: (enabled: boolean) => void
}) {
  if (accounts.length < 2) return null
  const label = family === "Claude" ? "Source" : "Account"
  return (
    <div>
      <SectionHeader>{label}</SectionHeader>
      <GroupCard className="divide-y divide-hairline px-3">
        <label className="flex items-center justify-between gap-2 py-2 text-[13px]">
          {family} {label}
          <select value={current} onChange={(event) => onSelect(event.target.value)} className="min-w-0 max-w-[55%] rounded-[5px] border border-hairline bg-chrome px-2 py-1 focus-visible:ring-2 focus-visible:ring-ring">
            {accounts.map((item, index) => (
              <option key={item.id} value={item.id}>{showIdentity ? item.name : `${label} ${index + 1}`}</option>
            ))}
          </select>
        </label>
        <div className="flex items-center justify-between gap-2 py-2 text-[13px]">
          <span>Show This {label}</span>
          <MacSwitch checked={accounts.find((item) => item.id === current)?.enabled ?? false}
            label={`Show This ${label}`} onCheckedChange={onToggle} />
        </div>
      </GroupCard>
    </div>
  )
}

/**
 * One provider's metrics, split like macOS into Always Visible and On Demand.
 * A single sortable list with a fixed divider: dragging a row across the
 * "On Demand" header moves it between the sections.
 */
export function CustomizeProviderDetail({
  metrics,
  compact,
  onTogglePlaced,
  onArrange,
  onTogglePin,
}: {
  metrics: CustomizeMetric[]
  compact?: boolean
  onTogglePlaced: (metricId: string, placed: boolean) => void
  onArrange: (order: string[], onDemandIds: string[]) => void
  onTogglePin?: (id: string) => void
}) {
  const sensors = useListSensors()
  const { pinnedMetricIds, pinLimitNotice, togglePin, clearPinNotice } = useModernLayoutStore(
    useShallow((state) => ({
      pinnedMetricIds: state.pinnedMetricIds,
      pinLimitNotice: state.pinLimitNotice,
      togglePin: state.togglePin,
      clearPinNotice: state.clearPinNotice,
    })),
  )
  useEffect(() => () => clearPinNotice(), [clearPinNotice])
  useEffect(() => {
    if (!pinLimitNotice) return
    const timer = window.setTimeout(clearPinNotice, 2_500)
    return () => window.clearTimeout(timer)
  }, [pinLimitNotice, clearPinNotice])
  const always = metrics.filter((m) => !m.onDemand)
  const onDemand = metrics.filter((m) => m.onDemand)
  const ids = [...always.map((m) => m.id), DIVIDER_ID, ...onDemand.map((m) => m.id)]

  const onDragEnd = (event: DragEndEvent) => {
    const { active, over } = event
    if (!over || active.id === over.id) return
    const from = ids.indexOf(String(active.id))
    if (from < 0) return
    let next: string[]
    if (over.id === EMPTY_ALWAYS_ID || over.id === EMPTY_ON_DEMAND_ID) {
      next = ids.filter((id) => id !== active.id)
      const divider = next.indexOf(DIVIDER_ID)
      next.splice(divider + (over.id === EMPTY_ON_DEMAND_ID ? 1 : 0), 0, String(active.id))
    } else {
      const to = ids.indexOf(String(over.id))
      if (to < 0) return
      next = arrayMove(ids, from, to)
    }
    const divider = next.indexOf(DIVIDER_ID)
    onArrange(
      next.filter((id) => id !== DIVIDER_ID),
      next.slice(divider + 1),
    )
  }

  if (metrics.length === 0) {
    return <p className="py-8 text-center text-[13px] text-muted-foreground">This provider has no metrics yet.</p>
  }

  function metricRows(items: CustomizeMetric[], section: string, emptyId: string) {
    return (
      <GroupCard>
        <ul aria-label={section}>
          {items.length === 0 ? <EmptyMetricSection id={emptyId} /> : null}
          {items.map((metric, index) => (
            <SortableMetricRow
              key={metric.id}
              metric={metric}
              compact={compact}
              roundTop={index === 0}
              roundBottom={index === items.length - 1}
              pinned={pinnedMetricIds.includes(metric.id)}
              onTogglePin={() => (onTogglePin ?? togglePin)(metric.id)}
              onTogglePlaced={(placed) => onTogglePlaced(metric.id, placed)}
            />
          ))}
        </ul>
      </GroupCard>
    )
  }

  const promotesOnDemand = !always.some((m) => m.placed) && onDemand.some((m) => m.placed)

  return (
    <div>
      <SectionHeader>Always Visible</SectionHeader>
      <DndContext sensors={sensors} collisionDetection={closestCenter} onDragEnd={onDragEnd}>
        <SortableContext items={ids} strategy={verticalListSortingStrategy}>
          {metricRows(always, "Always Visible Metrics", EMPTY_ALWAYS_ID)}
          <SectionDivider compact={compact} />
          {metricRows(onDemand, "On Demand Metrics", EMPTY_ON_DEMAND_ID)}
        </SortableContext>
      </DndContext>
      {promotesOnDemand ? (
        <p className="px-2 pt-2 text-[11px] text-muted-foreground">
          At least one metric stays visible on the dashboard card. Enable an Always Visible metric above to tuck these behind More.
        </p>
      ) : null}
      <p role="status" className="px-2 pt-2 text-[12px] text-foreground empty:p-0">{pinLimitNotice}</p>
    </div>
  )
}
