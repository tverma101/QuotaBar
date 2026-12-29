import { ModelName } from "@/components/modern/model-name"
import { speedSourceFor } from "@/lib/generation-speed"
import { useEffect, useMemo, useRef, useState } from "react"
import { History, X } from "lucide-react"
import { HistoryTokenTimeline } from "@/components/modern/history-token-timeline"
import { HistoryScopeControl } from "@/components/modern/history-scope-control"
import { GroupCard } from "@/components/modern/mac-ui"
import { useDailyHistory } from "@/hooks/app/use-daily-history"
import { historySources, scopedHistoryRows, type HistoryScope } from "@/lib/history-scope"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"
import { useUsagePresentationStore } from "@/stores/usage-presentation-store"
import { rowsForModel, type ModelFilter } from "@/lib/usage-history-summary"
import { UsageHistoryDetails } from "@/components/modern/usage-history-details"

export function UsageHistoryView({
  nowMs,
  onOpenSettings,
  providerName,
  enabledProviders,
}: {
  nowMs: number
  onOpenSettings: () => void
  providerName?: (id: string) => string
  enabledProviders?: { meta: { id: string } }[]
}) {
  const showTurnedOffUsage = useUsagePresentationStore((s) => s.showTurnedOffUsage)
  const showAccountIdentity = useAppPreferencesStore((s) => s.showAccountIdentity)
  const hiddenSources = useUsagePresentationStore(s => s.hiddenHistorySources)
  const setSourceVisible = useUsagePresentationStore(s => s.setHistorySourceVisible)
  const [model, setModel] = useState<ModelFilter | null>(null)
  const clearModel = useRef<HTMLButtonElement>(null)
  const [scope, setScope] = useState<HistoryScope>("all")
  const [saving, setSaving] = useState(false)
  const [notice, setNotice] = useState("")
  const { rows, status, failedRefresh, retry } = useDailyHistory()
  const sources = useMemo(() => historySources(rows ?? [], showAccountIdentity, providerName), [rows, showAccountIdentity, providerName])
  const hidden = useMemo(() => new Set(hiddenSources), [hiddenSources])
  const enabled = useMemo(() => showTurnedOffUsage || !enabledProviders ? null
    : new Set(enabledProviders.map(({ meta }) => meta.id)), [enabledProviders, showTurnedOffUsage])
  const selected = scope === "all" || sources.some(source => scope === `source:${source.id}` || scope === `provider:${source.family}`)
    ? scope : "all"
  const visibleRows = useMemo(() => rows && scopedHistoryRows(rows, sources, selected, hidden, enabled),
    [rows, sources, selected, hidden, enabled])

  const day = new Date(nowMs).setHours(0, 0, 0, 0)
  const subset = useMemo(() => visibleRows && model ? rowsForModel(visibleRows, model) : null, [visibleRows, model])
  const activeModel = subset?.length ? model : null
  const activeModelLabel = useMemo(() => {
    if (!activeModel || !subset) return null
    for (const row of subset) {
      const displayName = row.models?.[0]?.displayName
      if (displayName) return displayName
    }
    return activeModel.id
  }, [activeModel, subset])
  const reportRows = activeModel ? subset : visibleRows
  const source = activeModel && speedSourceFor(activeModel.family)
  useEffect(() => {
    if (activeModel) clearModel.current?.focus()
    else if (model && visibleRows) setModel(null)
  }, [activeModel, model, visibleRows])
  const filter = sources.length > 0 && (
    <HistoryScopeControl sources={sources} scope={selected} onSelect={scope => { setScope(scope); setModel(null) }} hidden={hidden} busy={saving} notice={notice}
      onVisibility={(id, visible) => {
        setSaving(true)
        setNotice("")
        void setSourceVisible(id, visible).catch(error => {
          console.error("Couldn’t save usage source visibility", error)
          setNotice("Couldn’t save this usage source choice.")
        }).finally(() => setSaving(false))
      }} />
  )
  if (status === "loading" || status === "error") {
    return (
      <GroupCard className="px-6 py-8 text-center text-sm">
        <p role={status === "error" ? "alert" : "status"}>
          {status === "error" ? "Couldn’t load usage history." : "Loading usage history…"}
        </p>
        {status === "error" && <button className="modern-control modern-button mt-2" type="button" onClick={() => void retry()}>Try Again</button>}
      </GroupCard>
    )
  }

  if (!reportRows?.length) {
    const persistEnabled = status === "ready"
    return (
      <div className="flex flex-col gap-3">
      {filter}
      <GroupCard className="flex flex-col items-center px-6 py-8 text-center">
        <History className="size-6 text-muted-foreground" strokeWidth={1.75} aria-hidden />
        <p className="mt-2 text-[14px] font-semibold">{persistEnabled ? (sources.length ? "No Usage in This Selection" : "No Usage History Yet") : "Usage History Is Off"}</p>
        <p className="mt-1 text-[12px] leading-[1.35] text-muted-foreground">
          {persistEnabled
            ? (sources.length ? "Choose another source or restore its saved usage." : "Spend and token totals appear here once providers report daily usage.")
            : "Turn on Save History in Privacy & History to keep daily totals on this PC."}
        </p>
        {!persistEnabled ? (
          <button
            type="button"
            onClick={onOpenSettings}
            className="mt-3 rounded-[7px] bg-control px-3 py-1 text-[12px] font-medium transition-colors hover:bg-control-hover"
          >
            Open Settings
          </button>
        ) : null}
      </GroupCard>
      </div>
    )
  }

  return (
    <div className="flex flex-col gap-[14px]">
      {filter}
      {failedRefresh && <p role="status" className="px-2 text-[12px] text-muted-foreground">Couldn’t refresh. Showing the previous totals.</p>}
      {activeModel && (
        <div className="mx-1 flex min-w-0 items-baseline gap-2 text-left text-[12px]">
          <ModelName key={activeModel.id} source={source === "zcode" ? "zai" : source ?? activeModel.family}
            model={activeModel.id} automatic={activeModelLabel ?? activeModel.id} />
          <button ref={clearModel} type="button" onClick={() => setModel(null)}
            aria-label={`Clear Model Filter: ${activeModelLabel ?? activeModel.id}`}
            className="flex shrink-0 items-center gap-1 rounded-md p-1 text-[12px] focus-visible:ring-2 focus-visible:ring-ring">
            Clear <X className="size-3.5" aria-hidden />
          </button>
        </div>
      )}
      <HistoryTokenTimeline rows={reportRows} day={day} providerName={providerName}>
        {(rows, title, pinned) => (
          <UsageHistoryDetails rows={rows} day={day} title={title} pinned={pinned} onModel={activeModel ? undefined : setModel} />
        )}
      </HistoryTokenTimeline>
    </div>
  )
}
