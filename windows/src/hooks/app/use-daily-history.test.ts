import { act, renderHook, waitFor } from "@testing-library/react"
import { expect, it, vi } from "vitest"
import { useDailyHistory } from "@/hooks/app/use-daily-history"
import type { UsageDailyRow } from "@/lib/usage-daily"

const native = vi.hoisted(() => ({
  invoke: vi.fn(),
  listen: vi.fn(),
  allowed: true,
  persistChanged: undefined as (() => void) | undefined,
  updated: undefined as ((evt: { payload: string | null }) => void) | undefined,
}))
vi.mock("@tauri-apps/api/core", () => ({ invoke: native.invoke, isTauri: () => true }))
vi.mock("@tauri-apps/api/event", () => ({
  listen: async (_name: string, fn: typeof native.updated) => {
    native.listen()
    native.updated = fn
    return () => {}
  },
}))
vi.mock("@/lib/settings", () => ({
  loadPersistUsageHistory: async () => native.allowed,
  watchPersistUsageHistory: async (fn: () => void) => {
    native.persistChanged = fn
    return () => {}
  },
}))

it("shares one saved-history read, reopens from memory, and discards rows on a clear or privacy change", async () => {
  const row: UsageDailyRow = {
    instanceId: "codex", dayKey: "2026-12-28", displayName: "Codex",
    totalTokens: 70, inputTokens: 50, outputTokens: 20, costUsd: null, source: "codex_logs", ingestedAtMs: 1,
  }
  native.invoke.mockResolvedValue([row])
  const first = renderHook(() => useDailyHistory())
  const second = renderHook(() => useDailyHistory())
  await waitFor(() => expect(first.result.current.rows).toEqual([row]))
  expect(second.result.current.rows).toBe(first.result.current.rows)
  expect(native.invoke).toHaveBeenCalledTimes(1)
  first.unmount()
  second.unmount()
  const reopened = renderHook(() => useDailyHistory())
  expect(reopened.result.current.rows).toEqual([row])
  expect(native.listen).toHaveBeenCalledTimes(1)
  expect(native.invoke).toHaveBeenCalledTimes(1)

  native.invoke.mockResolvedValue([])
  act(() => native.updated?.({ payload: "cleared" }))
  expect(reopened.result.current.rows).toBeNull()
  await waitFor(() => expect(reopened.result.current.rows).toEqual([]))
  expect(native.invoke).toHaveBeenCalledTimes(2)

  native.allowed = false
  act(() => native.persistChanged?.())
  await waitFor(() => expect(reopened.result.current.status).toBe("disabled"))
  expect(native.invoke).toHaveBeenCalledTimes(2)
})
