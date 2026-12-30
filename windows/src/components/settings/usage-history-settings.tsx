import { useCallback, useEffect, useMemo, useRef, useState } from "react"
import { invoke, isTauri } from "@tauri-apps/api/core"
import { Button } from "@/components/ui/button"
import { Checkbox } from "@/components/ui/checkbox"
import { UsageDailyChart, usageDailyInstanceOptions } from "@/components/usage-daily-chart"
import { UsageHistoryChart, usageHistoryInstanceOptions } from "@/components/usage-history-chart"
import { exportUsageHistoryToFolder } from "@/lib/history-export"
import {
  DEFAULT_USAGE_HISTORY_RETENTION_DAYS,
  USAGE_HISTORY_RETENTION_OPTIONS,
  loadPersistUsageHistory,
  loadUsageHistoryRetentionDays,
  savePersistUsageHistory,
  saveUsageHistoryRetentionDays,
} from "@/lib/settings"
import type { UsageDailyRow, UsageDailyExport } from "@/lib/usage-daily"
import type { UsageHistoryRow } from "@/lib/usage-history"
import { formatCountNumber, getEffectiveIntlLocale } from "@/lib/locale-format"
import { cn } from "@/lib/utils"

const timestampFormatters = new Map<string, Intl.DateTimeFormat>()

function formatTimestamp(ms: number, locale: string): string {
  let formatter = timestampFormatters.get(locale)
  if (!formatter) {
    formatter = new Intl.DateTimeFormat(locale)
    timestampFormatters.set(locale, formatter)
  }
  return formatter.format(ms)
}

/** Saved-history state and actions, shared by the Classic and Modern Settings. */
export function useUsageHistorySettings() {
  const [persist, setPersist] = useState(false);
  const [retentionDays, setRetentionDays] = useState(DEFAULT_USAGE_HISTORY_RETENTION_DAYS);
  const [hydrated, setHydrated] = useState(false);
  const [rows, setRows] = useState<UsageHistoryRow[]>([]);
  const [dailyRows, setDailyRows] = useState<UsageDailyRow[]>([]);
  const [msg, setMsg] = useState<string | null>(null);
  const [exportMsg, setExportMsg] = useState<string | null>(null);
  const [exporting, setExporting] = useState(false);
  const requestSeq = useRef(0);

  const reload = useCallback(async () => {
    if (!isTauri()) return;
    const seq = ++requestSeq.current;
    setMsg(null);
    try {
      const [data, daily] = await Promise.all([
        invoke<UsageHistoryRow[]>("list_usage_history", { limit: 500 }),
        invoke<UsageDailyRow[]>("list_usage_daily", { days: 60 }),
      ]);
      if (seq !== requestSeq.current) return;
      setRows(data ?? []);
      setDailyRows(daily ?? []);
    } catch (e) {
      if (seq !== requestSeq.current) return;
      console.error("list_usage_history:", e);
      setMsg(e instanceof Error ? e.message : String(e));
    }
  }, []);

  useEffect(() => {
    void Promise.all([loadPersistUsageHistory(), loadUsageHistoryRetentionDays()])
      .then(([p, retention]) => {
        setPersist(p);
        setRetentionDays(retention);
        setHydrated(true);
      })
      .catch((e) => {
        console.error("loadPersistUsageHistory:", e);
        setHydrated(true);
      });
  }, []);

  useEffect(() => {
    if (!hydrated) return;
    void reload();
  }, [hydrated, reload]);

  const changePersist = async (checked: boolean) => {
    const prev = persist;
    setPersist(checked);
    try {
      await savePersistUsageHistory(checked);
      await reload();
    } catch (e) {
      console.error(e);
      setPersist(prev);
    }
  };

  const changeRetention = async (days: number) => {
    const prev = retentionDays;
    setRetentionDays(days);
    try {
      await saveUsageHistoryRetentionDays(days);
    } catch (e) {
      console.error(e);
      setRetentionDays(prev);
    }
  };

  const exportAll = async () => {
    setExportMsg(null);
    setMsg(null);
    setExporting(true);
    try {
      const [retainedRows, dailyExport] = await Promise.all([
        invoke<UsageHistoryRow[]>("list_retained_usage_history"),
        invoke<UsageDailyExport>("list_retained_usage_daily_export"),
      ]);
      const { projected: retainedDailyRows, original: rawDailyRows } = dailyExport;
      if (retainedRows.length === 0 && retainedDailyRows.length === 0) {
        setExportMsg("There is no saved history to export.");
        return;
      }
      const result = await exportUsageHistoryToFolder(
        retainedRows.map((r) => ({
          capturedAtMs: r.capturedAtMs,
          instanceId: r.instanceId,
          displayName: r.displayName,
          primaryPercent: r.primaryPercent,
          plan: r.plan,
        })),
        retainedDailyRows,
        rawDailyRows,
      );
      if (result) {
        setExportMsg(
          `Exported ${result.files.length} files to ${result.directory} (see quotabar-export-summary-*.txt)`,
        );
      }
    } catch (e) {
      console.error(e);
      setMsg(e instanceof Error ? e.message : String(e));
    } finally {
      setExporting(false);
    }
  };

  const clear = async () => {
    if (!isTauri()) return;
    try {
      const { confirm } = await import("@tauri-apps/plugin-dialog");
      if (!(await confirm("Delete all saved usage history on this device?", {
        title: "Clear History",
        kind: "warning",
      }))) return;
      await invoke("clear_usage_history");
      // Drop any reload that started before the clear finished so it cannot
      // repopulate the panel with rows that no longer exist.
      requestSeq.current += 1;
      setRows([]);
      setDailyRows([]);
    } catch (e) {
      console.error(e);
      setMsg(e instanceof Error ? e.message : String(e));
    }
  };

  return {
    persist, retentionDays, hydrated, rows, dailyRows, msg, exportMsg, exporting,
    reload, setPersist: changePersist, setRetention: changeRetention, exportAll, clear,
  };
}

export type UsageHistorySettings = ReturnType<typeof useUsageHistorySettings>

export function UsageHistoryDetails({
  history: { rows, dailyRows },
  accountNames,
  showAccountIdentity,
}: {
  history: UsageHistorySettings
  accountNames: ReadonlyMap<string, string>
  showAccountIdentity: boolean
}) {
  const [chartInstanceFilter, setChartInstanceFilter] = useState<string>("all")
  // The same numbers as the account filter, so a hidden name still matches its rows.
  const accountNumber = (id: string) => instanceIdsForChart.indexOf(id) + 1;
  const locale = getEffectiveIntlLocale()
  const instanceIdsForChart = useMemo(() => {
    const ids = new Set([
      ...usageHistoryInstanceOptions(rows),
      ...usageDailyInstanceOptions(dailyRows),
    ]);
    return Array.from(ids).sort();
  }, [rows, dailyRows]);

  useEffect(() => {
    if (chartInstanceFilter === "all") return;
    if (!instanceIdsForChart.includes(chartInstanceFilter)) {
      setChartInstanceFilter("all");
    }
  }, [chartInstanceFilter, instanceIdsForChart]);

  return (
    <>
          {dailyRows.some(row => row.source === "antigravity_legacy_overlap") && (
            <p className="text-xs text-muted-foreground">Overlapping older Antigravity records differ. Token counts are lower bounds; costs come from the selected observation and are uncertain. Export includes original records.</p>
          )}
          {rows.length > 0 || dailyRows.length > 0 ? (
            <div className="flex flex-wrap items-center gap-2 text-sm">
              <label className="flex items-center gap-2 text-foreground/90">
                <span className="text-muted-foreground">Chart account</span>
                <select
                  className={cn(
                    "min-w-[10rem] rounded-md border border-border px-2 py-1.5 text-xs font-medium outline-none focus:border-ring",
                    "bg-secondary text-secondary-foreground",
                  )}
                  value={chartInstanceFilter}
                  onChange={(e) => setChartInstanceFilter(e.target.value)}
                >
                  <option value="all">All accounts</option>
                  {instanceIdsForChart.map((id, index) => (
                    <option key={id} value={id}>
                      {showAccountIdentity
                        ? accountNames.get(id) ?? rows.find((row) => row.instanceId === id)?.displayName
                          ?? dailyRows.find((row) => row.instanceId === id)?.displayName ?? "Deleted account"
                        : `Account ${index + 1}`}
                    </option>
                  ))}
                </select>
              </label>
            </div>
          ) : null}
          <div className="space-y-4">
            <div>
              <h4 className="text-sm font-medium mb-1">Quota over time</h4>
              <UsageHistoryChart rows={rows} instanceFilter={chartInstanceFilter} />
            </div>
            <div>
              <h4 className="text-sm font-medium mb-1">Daily tokens</h4>
              <p className="text-xs text-muted-foreground mb-2">
                Each bar = one calendar day of tokens (local logs). 1d shows today only (not hourly). 7d+ compares days. Providers without recorded daily usage use the quota chart above.
              </p>
              <UsageDailyChart rows={dailyRows} instanceFilter={chartInstanceFilter} />
            </div>
          </div>
          <div className="max-h-64 overflow-auto rounded-md border border-border text-xs">
            <table className="w-full border-collapse">
              <thead className="sticky top-0 bg-muted/80 backdrop-blur-sm">
                <tr className="text-left text-muted-foreground">
                  <th className="p-2 font-medium">Time</th>
                  <th className="p-2 font-medium">Account</th>
                  <th
                    className="p-2 font-medium max-w-[14rem]"
                    title="Highest percent-style progress row from that snapshot (same heuristic as charts). Not a bill or invoice total."
                  >
                    Usage
                  </th>
                  <th className="p-2 font-medium">Plan</th>
                </tr>
              </thead>
              <tbody>
                {rows.length === 0 ? (
                  <tr>
                    <td colSpan={4} className="p-3 text-muted-foreground">
                      No rows yet. Turn on saving, then wait for a successful refresh.
                    </td>
                  </tr>
                ) : (
                  rows.map((r) => (
                    <tr key={r.id} className="border-t border-border/60">
                      <td className="p-2 whitespace-nowrap font-mono">
                        {formatTimestamp(r.capturedAtMs, locale)}
                      </td>
                      <td className="p-2">
                        <div className="font-medium">
                          {showAccountIdentity ? r.displayName : `Account ${accountNumber(r.instanceId)}`}
                        </div>
                        {showAccountIdentity ? <div className="text-muted-foreground">{r.instanceId}</div> : null}
                      </td>
                      <td className="p-2 align-top">
                        <div className="tabular-nums font-medium text-foreground">
                          {r.primaryPercent.toFixed(1)}%
                        </div>
                        <div className="mt-1 space-y-0.5 text-muted-foreground font-normal normal-case">
                          {r.inputTokens != null || r.outputTokens != null ? (
                            <div>
                              In {r.inputTokens != null ? formatCountNumber(r.inputTokens) : "—"} · Out{" "}
                              {r.outputTokens != null ? formatCountNumber(r.outputTokens) : "—"}
                            </div>
                          ) : null}
                          {r.cost != null ? (
                            <div
                              className="text-foreground/90"
                              title="Dollar snapshot from a dollars-type progress row. For Cursor’s Credits row, this is dollars remaining on that bar (limit − used there), not the same as the % columns."
                            >
                              ≈ ${r.cost.toFixed(2)}
                            </div>
                          ) : null}
                          {r.quotaSummary ? (
                            <div className="line-clamp-2 break-words" title={r.quotaSummary}>
                              {r.quotaSummary}
                            </div>
                          ) : null}
                        </div>
                      </td>
                      <td className="p-2 text-muted-foreground">{r.plan ?? "—"}</td>
                    </tr>
                  ))
                )}
              </tbody>
            </table>
          </div>
    </>
  )
}

export function UsageHistorySection({
  accountNames,
  showAccountIdentity,
}: {
  accountNames: ReadonlyMap<string, string>;
  showAccountIdentity: boolean;
}) {
  const history = useUsageHistorySettings()
  const { persist, retentionDays, hydrated, msg, exportMsg, exporting } = history

  return (
    <section>
      <h3 className="text-lg font-semibold mb-0">Usage history</h3>
      <p className="text-sm text-muted-foreground mb-2">
        Optional local SQLite history on this device — never uploaded. With saving enabled:{" "}
        <strong>quota snapshots</strong> after each successful refresh (~one per account per 32s), plus{" "}
        <strong>daily token totals</strong> from providers that record local usage. Cost is included in
        the export when a provider records it.
      </p>
      <label className="flex items-center gap-2 text-sm select-none text-foreground mb-3">
        <Checkbox
          checked={persist}
          disabled={!isTauri()}
          onCheckedChange={(checked) => void history.setPersist(checked === true)}
        />
        Save usage snapshots after successful refreshes
      </label>
      {persist && hydrated ? (
        <div className="mb-3">
          <p className="text-sm text-muted-foreground mb-2">
            Keep snapshots for — older rows are pruned after each save.
          </p>
          <div className="bg-muted/50 rounded-lg p-1">
            <div
              className="flex flex-wrap gap-1"
              role="radiogroup"
              aria-label="Usage history retention"
            >
              {USAGE_HISTORY_RETENTION_OPTIONS.map((option) => {
                const isActive = option.value === retentionDays;
                return (
                  <Button
                    key={option.value}
                    type="button"
                    role="radio"
                    aria-checked={isActive}
                    variant={isActive ? "default" : "outline"}
                    size="sm"
                    className="flex-1 min-w-[4.5rem]"
                    onClick={() => void history.setRetention(option.value)}
                  >
                    {option.label}
                  </Button>
                );
              })}
            </div>
          </div>
        </div>
      ) : null}
      {!isTauri() ? (
        <p className="text-xs text-muted-foreground">History is only available in the desktop app.</p>
      ) : null}
      {msg ? <p className="text-xs text-destructive mb-2">{msg}</p> : null}
      {exportMsg ? <p className="text-xs text-foreground/80 mb-2">{exportMsg}</p> : null}
      {hydrated && isTauri() ? (
        <div className="space-y-2">
          {!persist ? (
            <p className="text-xs text-muted-foreground">Collection is off. You can still export or clear previously saved history.</p>
          ) : null}
          <div className="flex flex-wrap items-center gap-2">
            <Button type="button" variant="outline" size="sm" onClick={() => void history.reload()}>
              Refresh list
            </Button>
            <Button
              type="button"
              variant="outline"
              size="sm"
              disabled={exporting}
              onClick={() => void history.exportAll()}
            >
              {exporting ? "Exporting…" : "Export to folder…"}
            </Button>
            <Button
              type="button"
              variant="outline"
              size="sm"
              className="text-destructive border-destructive/50 hover:bg-destructive/10"
              onClick={() => void history.clear()}
            >
              Clear history
            </Button>
          </div>
          <UsageHistoryDetails history={history} accountNames={accountNames} showAccountIdentity={showAccountIdentity} />
        </div>
      ) : null}
    </section>
  );
}
