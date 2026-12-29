import { ChevronsUpDown } from "lucide-react"
import { GroupCard } from "@/components/modern/mac-ui"
import type { HistoryScope, HistorySource } from "@/lib/history-scope"

export function HistoryScopeControl({ scope, sources, hidden, busy, notice, onSelect, onVisibility }: {
  scope: HistoryScope
  sources: HistorySource[]
  hidden: ReadonlySet<string>
  busy: boolean
  notice: string
  onSelect: (scope: HistoryScope) => void
  onVisibility: (id: string, visible: boolean) => void
}) {
  const providers = new Map(sources.map(source => [source.family, source.familyLabel]))
  const source = sources.find(source => scope === `source:${source.id}`)
  return (
    <GroupCard className="px-3 py-2.5">
      <label className="flex items-center justify-between gap-2 text-[13px] font-medium">
        <span>Usage Source</span>
        <span className="modern-control relative inline-flex max-w-[65%] min-w-0">
        <select aria-label="Usage Source" className="modern-select min-w-0" value={scope}
          onChange={event => onSelect(event.currentTarget.value as HistoryScope)}>
          <option value="all">All Providers</option>
          <optgroup label="Providers">
            {[...providers].map(([id, label]) => <option key={id} value={`provider:${id}`}>{label}</option>)}
          </optgroup>
          <optgroup label="Individual Sources">
            {sources.map(row => <option key={row.id} value={`source:${row.id}`}>{row.name}</option>)}
          </optgroup>
        </select>
        <ChevronsUpDown aria-hidden className="pointer-events-none absolute right-1.5 top-1/2 size-2.5 -translate-y-1/2 text-muted-foreground" />
        </span>
      </label>
      {source && (
        <button type="button" disabled={busy} className="modern-control modern-button mt-2 w-full"
          onClick={() => onVisibility(source.id, hidden.has(source.id))}>
          {hidden.has(source.id) ? "Restore Saved Usage" : "Hide from Usage Reports"}
        </button>
      )}
      {notice && <p role="alert" className="mt-2 text-[12px] text-destructive">{notice}</p>}
    </GroupCard>
  )
}
