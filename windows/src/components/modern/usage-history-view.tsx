import { useMemo, useState } from "react"
import { ChevronDown, ChevronRight, History } from "lucide-react"
import { HistoryTokenTimeline } from "@/components/modern/history-token-timeline"
import { HistoryScopeControl } from "@/components/modern/history-scope-control"
import { GroupCard } from "@/components/modern/mac-ui"
import { useSpendFocus } from "@/hooks/app/use-spend-focus"
import { formatCompactMoney, formatMoney } from "@/lib/locale-format"
import { useDailyHistory } from "@/hooks/app/use-daily-history"
import { historySources, scopedHistoryRows, type HistoryScope } from "@/lib/history-scope"
import type { TotalSpendMetric } from "@/lib/total-spend"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"
import { useUsagePresentationStore } from "@/stores/usage-presentation-store"
import {
  formatCompactTokens,
  summarizeUsageHistory,
  type UsageHistoryProvider,
  type UsagePeriodTotal,
} from "@/lib/usage-history-summary"

const money = (usd: number) => formatMoney(usd, { sourceCurrency: "USD" })

function costText(total: UsagePeriodTotal): string {
  if (!total.costKnown) return "No cost data"
  return `${total.costIncomplete ? "≥" : ""}${money(total.cost)}`
}

function tokensText(total: UsagePeriodTotal): string {
  return `${formatCompactTokens(total.tokens)} tokens`
}

/** Both amounts as text, the one in focus first. */
function amounts(total: UsagePeriodTotal, focus: TotalSpendMetric): [string, string] {
  return focus === "cost" ? [costText(total), tokensText(total)] : [tokensText(total), costText(total)]
}

function PeriodColumn({ title, total, focus }: { title: string; total: UsagePeriodTotal; focus: TotalSpendMetric }) {
  // Three columns share the card's width, so these are the compact amounts.
  const tokens = <>{formatCompactTokens(total.tokens)} <span className="text-[11px] font-normal text-muted-foreground">tokens</span></>
  const cost = total.costKnown ? `${total.costIncomplete ? "≥" : ""}${formatCompactMoney(total.cost)}` : "No cost data"
  const [lead, other] = focus === "cost" ? [cost, tokens] : [tokens, cost]
  return (
    <div className="min-w-0 flex-1">
      <p className="truncate text-[12px] font-semibold">{title}</p>
      <p className="truncate text-[15px] font-bold tabular-nums">{lead}</p>
      <p className="truncate text-[11px] text-muted-foreground tabular-nums">{other}</p>
    </div>
  )
}

/** One provider's totals. When several accounts share the card, its name opens each account's own. */
function ProviderCard({ provider, focus }: { provider: UsageHistoryProvider; focus: TotalSpendMetric }) {
  const [expanded, setExpanded] = useState(false)
  const [lead, other] = amounts(provider, focus)
  const [todayLead, todayOther] = amounts(provider.today, focus)
  const Chevron = expanded ? ChevronDown : ChevronRight
  const hasAccounts = provider.accounts.length > 0
  const header = (
    <>
      <span className="flex items-baseline gap-2">
        <span className="flex min-w-0 flex-1 items-center gap-1 text-[14px] font-semibold">
          <span className="truncate" title={provider.displayName}>{provider.displayName}</span>
          {hasAccounts ? <Chevron className="size-3.5 shrink-0 text-muted-foreground" strokeWidth={2.5} aria-hidden /> : null}
        </span>
        <span className="shrink-0 text-[14px] font-bold tabular-nums">{lead}</span>
      </span>
      <span className="block text-[12px] text-muted-foreground tabular-nums">
        {other}
        {hasAccounts ? ` · ${provider.accounts.length} accounts` : null}
      </span>
    </>
  )
  return (
    <GroupCard className="px-[14px] py-[12px]">
      {hasAccounts ? (
        <button
          type="button"
          aria-expanded={expanded}
          className="block w-full rounded-[6px] text-left outline-none focus-visible:ring-2 focus-visible:ring-ring"
          onClick={() => setExpanded((open) => !open)}
        >
          {header}
        </button>
      ) : (
        header
      )}
      {expanded ? (
        <ul className="mt-2 space-y-[6px] pl-4 text-[12px]">
          {provider.accounts.map((account) => {
            const [accountLead, accountOther] = amounts(account, focus)
            return (
              <li key={account.instanceId} className="flex items-baseline gap-2 tabular-nums">
                <span className="min-w-0 flex-1 truncate" title={account.displayName}>{account.displayName}</span>
                <span className="shrink-0">{accountLead}</span>
                <span className="shrink-0 text-right text-[11px] text-muted-foreground">{accountOther}</span>
              </li>
            )
          })}
        </ul>
      ) : null}
      <div className="mt-2 flex items-baseline gap-2 text-[12px] tabular-nums">
        <p className="flex-1 font-semibold">Today</p>
        <p>{todayLead}</p>
        <p className="text-[11px] text-muted-foreground">{todayOther}</p>
      </div>
    </GroupCard>
  )
}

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
  const { focus } = useSpendFocus()
  const showTurnedOffUsage = useUsagePresentationStore((s) => s.showTurnedOffUsage)
  const showAccountIdentity = useAppPreferencesStore((s) => s.showAccountIdentity)
  const hiddenSources = useUsagePresentationStore(s => s.hiddenHistorySources)
  const setSourceVisible = useUsagePresentationStore(s => s.setHistorySourceVisible)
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
  const summary = useMemo(() => visibleRows && summarizeUsageHistory(visibleRows, new Date(day)), [visibleRows, day])
  const filter = sources.length > 0 && (
    <HistoryScopeControl sources={sources} scope={selected} onSelect={setScope} hidden={hidden} busy={saving} notice={notice}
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

  if (!summary?.lifetime.sinceDayKey) {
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
      {visibleRows && <HistoryTokenTimeline rows={visibleRows} day={day} providerName={providerName} />}

      <GroupCard className="flex gap-3 px-[14px] py-[12px]">
        <PeriodColumn title="Today" total={summary.today} focus={focus} />
        <PeriodColumn title="7 Days" total={summary.days7} focus={focus} />
        <PeriodColumn title="30 Days" total={summary.days30} focus={focus} />
      </GroupCard>

      {summary.providers.map((provider) => (
        <ProviderCard key={provider.instanceId} provider={provider} focus={focus} />
      ))}

      <p className="px-2 text-[11px] text-muted-foreground">
        {visibleRows?.some((row) => row.source === "cursor_billing")
          ? "Includes recorded provider billing where available; other totals are estimates from local logs."
          : "Estimated from local logs, not provider billing."}
      </p>
    </div>
  )
}
