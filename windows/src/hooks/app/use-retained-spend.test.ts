import { act, renderHook } from "@testing-library/react"
import { afterEach, expect, it, vi } from "vitest"
import { useRetainedSpend } from "./use-retained-spend"

const { invoke, listen, load, watch } = vi.hoisted(() => ({
  invoke: vi.fn(async () => []),
  listen: vi.fn<(name: string, change: () => void) => Promise<() => void>>(),
  load: vi.fn(async () => true),
  watch: vi.fn<(change: () => void) => Promise<() => void>>(),
}))

vi.mock("@tauri-apps/api/core", () => ({ isTauri: () => true, invoke }))
vi.mock("@tauri-apps/api/event", () => ({ listen }))
vi.mock("@/lib/settings", () => ({ loadPersistUsageHistory: load, watchPersistUsageHistory: watch }))

afterEach(() => vi.useRealTimers())

it("reloads on saved-history changes and wider ranges, without reading on unrelated renders", async () => {
  vi.useFakeTimers()
  listen.mockResolvedValue(() => {})
  watch.mockResolvedValue(() => {})
  const advance = () => act(async () => { await vi.advanceTimersByTimeAsync(200) })
  const { result, rerender } = renderHook(({ days }) => useRetainedSpend(true, days), { initialProps: { days: 30 } })
  await advance()
  expect(invoke).toHaveBeenCalledTimes(1)
  expect(invoke).toHaveBeenLastCalledWith("list_usage_daily", { days: 30 })
  expect(result.current.rows).toEqual([])

  rerender({ days: 30 })
  await advance()
  expect(invoke).toHaveBeenCalledTimes(1)

  rerender({ days: 90 })
  expect(result.current.rows).toBeNull()
  const saved = listen.mock.calls[0][1]
  act(() => { saved(); saved() })
  await advance()
  expect(invoke).toHaveBeenCalledTimes(2)
  expect(invoke).toHaveBeenLastCalledWith("list_usage_daily", { days: 90 })

  load.mockResolvedValue(false)
  act(() => watch.mock.calls[0][0]())
  expect(result.current.rows).toBeNull()
  await advance()
  expect(invoke).toHaveBeenCalledTimes(2)
})
