import { useEffect, useMemo, useState } from "react"
import { invoke } from "@tauri-apps/api/core"
import { History } from "lucide-react"
import { HistoryTokenTimeline } from "@/components/modern/history-token-timeline"
import { GroupCard } from "@/components/modern/mac-ui"
import { formatMoney } from "@/lib/locale-format"
import type { UsageDailyRow } from "@/lib/usage-daily"
import { loadPersistUsageHistory } from "@/lib/settings"
import { formatCompactTokens, summarizeUsageHistory, type UsagePeriodTotal } from "@/lib/usage-history-summary"
import { cn } from "@/lib/utils"

const money = (usd: number) => formatMoney(usd, { sourceCurrency: "USD" })

function Est({ className }: { className?: string }) {
  return <span className={cn("font-semibold text-muted-foreground", className)}>Est.</span>
}

function costText(total: UsagePeriodTotal): string {
  if (!total.costKnown) return "No cost data"
  return `${total.costIncomplete ? "≥" : ""}${money(total.cost)}`
}

function tokensText(total: UsagePeriodTotal): string {
  return `${total.tokenCountSaturated ? "≥" : ""}${formatCompactTokens(total.tokens)} tokens`
}

function PeriodColumn({ title, total }: { title: string; total: UsagePeriodTotal }) {
  return (
    <div className="min-w-0 flex-1">
      <p className="truncate text-[12px] font-semibold">
        {title} {total.hasEstimatedCost ? <Est className="text-[11px]" /> : null}
      </p>
      <p className="truncate text-[15px] font-bold tabular-nums">{costText(total)}</p>
      <p className="truncate text-[11px] text-muted-foreground tabular-nums">{tokensText(total)}</p>
    </div>
  )
}

export function UsageHistoryView({
  nowMs,
  onOpenSettings,
}: {
  nowMs: number
  onOpenSettings: () => void
}) {
  const [rows, setRows] = useState<UsageDailyRow[] | null>(null)
  const [status, setStatus] = useState<"loading" | "disabled" | "ready" | "error">("loading")
  const [refreshVersion, setRefreshVersion] = useState(0)
  const [refreshing, setRefreshing] = useState(false)
  const [refreshError, setRefreshError] = useState(false)

  const refreshHistory = () => {
    if (refreshing) return
    setRefreshing(true)
    setRefreshError(false)
    setRefreshVersion((version) => version + 1)
  }

  const refreshButton = (
    <button type="button" onClick={refreshHistory} aria-disabled={refreshing}
      className="self-end rounded-[7px] bg-control px-3 py-1 text-[12px] font-medium transition-colors hover:bg-control-hover focus-visible:outline-2 focus-visible:outline-ring aria-disabled:opacity-60"
    >
      {refreshing ? "Refreshing history…" : "Refresh History"}
    </button>
  )

  useEffect(() => {
    let cancelled = false
    void (async () => {
      try {
        const enabled = await loadPersistUsageHistory()
        if (cancelled) return
        if (!enabled) {
          setRows(null)
          setStatus("disabled")
          return
        }
        const retained = await invoke<UsageDailyRow[]>("list_retained_usage_daily")
        if (cancelled) return
        setRows(retained)
        setStatus("ready")
      } catch (error) {
        console.error("Load retained usage history:", error)
        if (!cancelled) {
          if (refreshVersion === 0) setStatus("error")
          else setRefreshError(true)
        }
      } finally {
        if (!cancelled) setRefreshing(false)
      }
    })()
    return () => {
      cancelled = true
    }
  }, [refreshVersion])

  const day = new Date(nowMs).setHours(0, 0, 0, 0)
  const summary = useMemo(() => rows && summarizeUsageHistory(rows, new Date(day)), [rows, day])
  if (status === "loading" || status === "error") {
    return (
      <GroupCard className="flex flex-col items-center gap-3 px-6 py-8 text-center text-sm">
        <p role={status === "error" ? "alert" : "status"}>
          {status === "error" ? "Couldn’t load usage history." : "Loading usage history…"}
        </p>
        {status === "error" ? refreshButton : null}
        {refreshError ? <p role="alert">Couldn’t refresh usage history.</p> : null}
      </GroupCard>
    )
  }

  if (!summary?.lifetime.sinceDayKey) {
    const persistEnabled = status === "ready"
    return (
      <GroupCard className="flex flex-col items-center px-6 py-8 text-center">
        <History className="size-6 text-muted-foreground" strokeWidth={1.75} aria-hidden />
        <p className="mt-2 text-[14px] font-semibold">{persistEnabled ? "No Usage History Yet" : "Usage History Is Off"}</p>
        <p className="mt-1 text-[12px] leading-[1.35] text-muted-foreground">
          {persistEnabled
            ? "Spend and token totals appear here once providers report daily usage."
            : "Turn on usage history in Settings under Advanced to keep daily totals on this PC."}
        </p>
        {persistEnabled ? (
          <div className="mt-3">
            {refreshButton}
            {refreshError ? <p className="mt-1 text-[12px]" role="alert">Couldn’t refresh usage history.</p> : null}
          </div>
        ) : (
          <button
            type="button"
            onClick={onOpenSettings}
            className="mt-3 rounded-[7px] bg-control px-3 py-1 text-[12px] font-medium transition-colors hover:bg-control-hover"
          >
            Open Settings
          </button>
        )}
      </GroupCard>
    )
  }

  return (
    <div className="flex flex-col gap-[14px]">
      {refreshError ? <p role="alert" className="text-[12px]">Couldn’t refresh usage history. Showing the last loaded data.</p> : null}
      {rows && <HistoryTokenTimeline rows={rows} day={day} onRefresh={refreshHistory} refreshing={refreshing} />}

      <GroupCard className="flex gap-3 px-[14px] py-[12px]">
        <PeriodColumn title="Today" total={summary.today} />
        <PeriodColumn title="7 Days" total={summary.days7} />
        <PeriodColumn title="30 Days" total={summary.days30} />
      </GroupCard>

      {summary.providers.map((provider) => (
        <GroupCard key={provider.instanceId} className="px-[14px] py-[12px]">
          <div className="flex items-baseline gap-2">
            <p className="min-w-0 flex-1 truncate text-[14px] font-semibold" title={provider.displayName}>{provider.displayName}</p>
            <p className="shrink-0 text-[12px] text-muted-foreground tabular-nums">{tokensText(provider)}</p>
            <p className="shrink-0 text-[13px] font-bold tabular-nums">
              {provider.hasEstimatedCost ? <Est className="mr-1 text-[11px]" /> : null}
              {costText(provider)}
            </p>
          </div>
          <div className="mt-2 flex items-start justify-between gap-2">
            <p className="text-[12px] font-semibold">Today</p>
            <div className="text-right tabular-nums">
              <p className="text-[13px]">{costText(provider.today)}</p>
              <p className="text-[11px] text-muted-foreground">{tokensText(provider.today)}</p>
            </div>
          </div>
        </GroupCard>
      ))}

      <p className="px-2 text-[11px] text-muted-foreground">
        {rows?.some((row) => row.source === "cursor_billing")
          ? "Includes recorded provider billing where available; other totals are estimates from local logs."
          : "Estimated from local logs, not provider billing."}
      </p>
    </div>
  )
}
