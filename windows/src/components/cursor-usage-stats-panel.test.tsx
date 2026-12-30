import { act, render, screen } from "@testing-library/react"
import { beforeEach, expect, it, vi } from "vitest"

const { invoke, isTauri } = vi.hoisted(() => ({ invoke: vi.fn(), isTauri: vi.fn(() => true) }))
vi.mock("@tauri-apps/api/core", () => ({ invoke, isTauri }))

import { CursorUsageStatsPanel } from "@/components/cursor-usage-stats-panel"

type UsageStatsPayload = {
  since: string
  until: string
  group: string
  rows: Array<{ key: string; input: number; output: number; cacheWrite: number; cacheHit: number; totalTokens: number; costUsd: number }>
  totals: { key: string; input: number; output: number; cacheWrite: number; cacheHit: number; totalTokens: number; costUsd: number }
}

type Deferred<T> = {
  promise: Promise<T>
  resolve: (value: T) => void
  reject: (reason?: unknown) => void
}

function deferred<T>(): Deferred<T> {
  let resolve!: (value: T) => void
  let reject!: (reason?: unknown) => void
  const promise = new Promise<T>((res, rej) => {
    resolve = res
    reject = rej
  })
  return { promise, resolve, reject }
}

function payload(key: string, totalTokens: number): UsageStatsPayload {
  const row = { key, input: totalTokens, output: 0, cacheWrite: 0, cacheHit: 0, totalTokens, costUsd: 1 }
  return {
    since: "20261101",
    until: "20261130",
    group: "model",
    rows: [row],
    totals: { ...row, key: "Total" },
  }
}

beforeEach(() => {
  invoke.mockReset()
  isTauri.mockReturnValue(true)
})

it("keeps the newest response when range requests overlap", async () => {
  const first = deferred<UsageStatsPayload>()
  const second = deferred<UsageStatsPayload>()
  invoke.mockImplementationOnce(() => first.promise).mockImplementationOnce(() => second.promise)
  render(<CursorUsageStatsPanel />)
  expect(invoke).toHaveBeenCalledTimes(1)

  act(() => {
    screen.getByRole("button", { name: "7D" }).click()
  })
  expect(invoke).toHaveBeenCalledTimes(2)

  await act(async () => {
    second.resolve(payload("new-model", 222))
    await second.promise
  })
  expect(screen.getByText("new-model")).toBeInTheDocument()

  await act(async () => {
    first.resolve(payload("old-model", 111))
    await first.promise
  })
  expect(screen.queryByText("old-model")).toBeNull()
  expect(screen.getByText("new-model")).toBeInTheDocument()
  expect(screen.queryByText("Loading…")).toBeNull()
})

it("ignores a failed response that arrives after unmount", async () => {
  const pending = deferred<UsageStatsPayload>()
  invoke.mockImplementationOnce(() => pending.promise)
  const error = vi.spyOn(console, "error").mockImplementation(() => {})
  const { unmount } = render(<CursorUsageStatsPanel />)
  unmount()
  await act(async () => {
    pending.reject(new Error("late failure"))
    await pending.promise.catch(() => {})
  })
  expect(error).not.toHaveBeenCalled()
  error.mockRestore()
})
