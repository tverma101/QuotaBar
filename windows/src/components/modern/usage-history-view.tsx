import { useEffect, useMemo, useState } from "react"
import { invoke } from "@tauri-apps/api/core"
import { History } from "lucide-react"
import { HistoryTokenTimeline } from "@/components/modern/history-token-timeline"
import { GroupCard, ProviderGlyph } from "@/components/modern/mac-ui"
import { formatMoney } from "@/lib/locale-format"
import type { UsageDailyRow } from "@/lib/usage-daily"
import { loadPersistUsageHistory } from "@/lib/settings"
import { formatCompactTokens, summarizeUsageHistory, type UsagePeriodTotal, type UsageHistorySummary } from "@/lib/usage-history-summary"
import { formatCompactMoney } from "@/lib/history-token-timeline"
import { cn } from "@/lib/utils"

const money = (usd: number) => Math.abs(usd) >= 1000 ? formatCompactMoney(usd) : formatMoney(usd, { sourceCurrency: "USD" })

function PeriodColumn({ title, total, compact }: { title: string; total: UsagePeriodTotal; compact?: boolean }) {
  return (
    <div className="min-w-0 flex-1 space-y-[3px] px-3 py-[11px]">
      <p className={cn("truncate font-medium text-muted-foreground", compact ? "text-[10px]" : "text-[11px]")}>{title}</p>
      <p className={cn("truncate font-semibold tabular-nums", compact ? "text-[15px]" : "text-[16px]")}>{money(total.cost)}</p>
      <p className="truncate text-[10px] text-muted-foreground tabular-nums">{formatCompactTokens(total.tokens)} tokens</p>
    </div>
  )
}

export function UsageHistoryView({
  nowMs,
  compact,
  getProviderIcon,
  onOpenSettings,
}: {
  nowMs: number
  compact?: boolean
  getProviderIcon: (providerId: string) => string | undefined
  onOpenSettings: () => void
}) {
  const [rows, setRows] = useState<UsageDailyRow[] | null>(null)
  const [status, setStatus] = useState<"loading" | "disabled" | "ready" | "error">("loading")

  useEffect(() => {
    let cancelled = false
    void (async () => {
      try {
        const enabled = await loadPersistUsageHistory()
        if (cancelled) return
        if (!enabled) {
          setStatus("disabled")
          return
        }
        const retained = await invoke<UsageDailyRow[]>("list_retained_usage_daily")
        if (cancelled) return
        setRows(retained)
        setStatus("ready")
      } catch (error) {
        console.error("Load retained usage history:", error)
        if (!cancelled) setStatus("error")
      }
    })()
    return () => {
      cancelled = true
    }
  }, [])

  const day = new Date(nowMs).setHours(0, 0, 0, 0)
  const summary = useMemo(() => rows && summarizeUsageHistory(rows, new Date(day)), [rows, day])
  if (status === "loading" || status === "error") {
    return (
      <GroupCard className="px-[14px] py-6 text-center text-sm">
        <p role={status === "error" ? "alert" : "status"}>
          {status === "error" ? "Couldn’t load usage history. Go back and try again." : "Loading usage history…"}
        </p>
      </GroupCard>
    )
  }

  if (!summary?.lifetime.sinceDayKey) {
    const persistEnabled = status === "ready"
    return (
      <GroupCard className="flex flex-col items-center px-[14px] py-6 text-center">
        <History className="size-5 text-muted-foreground" strokeWidth={1.75} aria-hidden />
        <p className="mt-1.5 text-[16px] font-semibold">{persistEnabled ? "No Local Usage" : "Usage History Is Off"}</p>
        <p className="mt-1 text-[12px] leading-[1.35] text-muted-foreground">
          {persistEnabled
            ? "Usage appears after your tools log activity while QuotaBar is running."
            : "Turn on usage history in Settings under Privacy & Data to keep daily totals on this PC."}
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
    )
  }

  return <UsageHistoryReport summary={summary} rows={rows} day={day} compact={compact} getProviderIcon={getProviderIcon} />
}

export function UsageHistoryReport({ summary, rows, day, compact, getProviderIcon }: {
  summary: UsageHistorySummary
  rows: UsageDailyRow[] | null
  day: number
  compact?: boolean
  getProviderIcon: (providerId: string) => string | undefined
}) {
  return (
    <div className={cn("flex flex-col", compact ? "gap-[14px]" : "gap-[22px]")}>
      {rows && <HistoryTokenTimeline rows={rows} day={day} />}

      <GroupCard className="flex [&>*+*]:relative [&>*+*]:before:absolute [&>*+*]:before:inset-y-[10px] [&>*+*]:before:left-0 [&>*+*]:before:w-px [&>*+*]:before:bg-hairline">
        <PeriodColumn title="Today" total={summary.today} compact={compact} />
        <PeriodColumn title="7 Days" total={summary.days7} compact={compact} />
      </GroupCard>

      {summary.providers.map((provider) => {
        const share = summary.lifetime.cost > 0 ? provider.cost / summary.lifetime.cost : 0
        const percentage = share < 0.01 ? "<1%" : `${Math.round(share * 100)}%`
        return (
          <GroupCard key={provider.instanceId} className="space-y-[3px] p-[14px]">
            <div className={cn("flex items-center gap-2", compact ? "text-[15px]" : "text-[16px]")}>
              <ProviderGlyph iconUrl={getProviderIcon(provider.instanceId)} size={compact ? 14 : 16} className="text-muted-foreground" />
              <h3 className="min-w-0 flex-1 truncate font-semibold">{provider.displayName}</h3>
              <p className="shrink-0 font-bold tabular-nums">{money(provider.cost)}</p>
            </div>
            <p className="truncate text-[11px] text-muted-foreground tabular-nums">
              {formatCompactTokens(provider.tokens)} tokens
              {share > 0 && share < 0.9995 ? ` · ${percentage} of all-time cost` : null}
            </p>
          </GroupCard>
        )
      })}

      <p className="px-2 text-[11px] text-muted-foreground">Estimated from local logs, not provider billing.</p>
    </div>
  )
}
