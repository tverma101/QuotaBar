import { useEffect } from "react"
import { invoke, isTauri } from "@tauri-apps/api/core"
import { listen } from "@tauri-apps/api/event"
import { create } from "zustand"
import { loadPersistUsageHistory, watchPersistUsageHistory } from "@/lib/settings"
import type { UsageDailyRow } from "@/lib/usage-daily"

const REOPEN_FRESH_MS = 60_000
const MAX_CACHED_ROWS = 50_000
type HistoryState = {
  rows: UsageDailyRow[] | null
  status: "loading" | "disabled" | "ready" | "error"
  failedRefresh: boolean
}
const loading: HistoryState = { rows: null, status: "loading", failedRefresh: false }
const history = create<HistoryState>(() => loading)
let watchers: Promise<boolean> | undefined
let viewers = 0
let revision = 0
let loadedAt = 0
let activeRead: Promise<void> | undefined
let dirty = false
let timer: ReturnType<typeof setTimeout> | undefined

function invalidate(clear: boolean) {
  revision += 1
  loadedAt = 0
  dirty = true
  if (clear) history.setState(loading)
  if (!viewers || timer !== undefined) return
  timer = setTimeout(() => {
    timer = undefined
    if (viewers) void load()
  }, 150)
}

function watchHistory(): Promise<boolean> {
  watchers ??= Promise.allSettled([
    listen<string | null>("usage-daily:updated", event => invalidate(event.payload === "cleared")),
    watchPersistUsageHistory(() => invalidate(true)),
  ]).then(results => {
    if (results.every(result => result.status === "fulfilled")) return true
    console.error("Couldn’t subscribe to saved usage changes")
    return false
  })
  return watchers
}

function load(): Promise<void> {
  if (activeRead) return activeRead
  const started = revision
  dirty = false
  const operation = (async () => {
    try {
      const enabled = await loadPersistUsageHistory()
      if (started !== revision) return
      const rows = enabled ? await invoke<UsageDailyRow[]>("list_retained_usage_daily") : null
      if (started !== revision) return
      loadedAt = Date.now()
      history.setState({ rows, status: enabled ? "ready" : "disabled", failedRefresh: false })
    } catch (error) {
      console.error("Couldn’t load saved usage history", error)
      if (started !== revision) return
      if (history.getState().rows) history.setState({ failedRefresh: true })
      else history.setState({ status: "error" })
    }
  })()
  activeRead = operation
  void operation.finally(() => {
    activeRead = undefined
    if (!viewers && (history.getState().rows?.length ?? 0) > MAX_CACHED_ROWS) {
      history.setState(loading)
      loadedAt = 0
    }
    if (dirty && viewers && timer === undefined) void load()
  })
  return operation
}

/** A single local snapshot and at most one native query, shared across openings of History. */
export function useDailyHistory() {
  const state = history()
  useEffect(() => {
    if (!isTauri()) return
    let mounted = true
    viewers += 1
    void watchHistory().then(watching => {
      if (mounted && (!watching || !loadedAt || Date.now() - loadedAt >= REOPEN_FRESH_MS)) void load()
    })
    return () => {
      mounted = false
      viewers -= 1
      if (!viewers && (history.getState().rows?.length ?? 0) > MAX_CACHED_ROWS) {
        history.setState(loading)
        loadedAt = 0
      }
    }
  }, [])
  return { ...state, status: isTauri() ? state.status : "disabled" as const, retry: load }
}
