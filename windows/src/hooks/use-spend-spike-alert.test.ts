import { renderHook } from "@testing-library/react"
import { afterEach, beforeEach, expect, it, vi } from "vitest"

const { notify } = vi.hoisted(() => ({ notify: vi.fn().mockResolvedValue(undefined) }))
vi.mock("@/lib/notification", () => ({ sendNotificationAsync: notify }))
vi.mock("@tauri-apps/api/core", () => ({ invoke: vi.fn(), isTauri: () => false }))
vi.mock("@/stores/app-preferences-store", () => ({
  useAppPreferencesStore: (pick: (s: object) => unknown) =>
    pick({ usageSpikeAlertEnabled: true, usageSpikeAlertThresholdPct: 50, usageAlertSound: "off" }),
}))
vi.mock("@/lib/settings", () => ({ loadPersistUsageHistory: vi.fn() }))

import { useSpendSpikeAlert } from "@/hooks/use-spend-spike-alert"
import type { WeeklyRollupResult } from "@/lib/weekly-rollup"

const spike = { windowDays: 7, costDeltaPct: 80, current: { costUsd: 40 } } as WeeklyRollupResult

beforeEach(() => {
  const saved = new Map<string, string>()
  vi.stubGlobal("localStorage", {
    getItem: (key: string) => saved.get(key) ?? null,
    setItem: (key: string, value: string) => saved.set(key, value),
  })
  notify.mockReset().mockResolvedValue(undefined)
  vi.useFakeTimers()
})
afterEach(() => {
  vi.useRealTimers()
  vi.unstubAllGlobals()
})

it("alerts once a week, even after a restart", () => {
  const check = () => renderHook(() => useSpendSpikeAlert("stamp")).result.current.checkSpendSpike
  check()(spike)
  check()(spike)
  expect(notify).toHaveBeenCalledTimes(1)
  vi.setSystemTime(Date.now() + 8 * 24 * 60 * 60_000)
  check()(spike)
  expect(notify).toHaveBeenCalledTimes(2)
})
