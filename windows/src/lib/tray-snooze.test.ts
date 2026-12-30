import { expect, it } from "vitest"
import type { ProgressLine } from "@/lib/primary-progress-line"
import { nextSnoozeReset, traySnoozeStatus } from "@/lib/tray-snooze"
import { DEFAULT_TRAY_SNOOZE, normalizeTraySnooze } from "@/lib/tray-snooze-preferences"

const now = Date.parse("2026-12-28T14:00:00Z")
const reset = now + 1000
const meter = (used: number, at = reset): ProgressLine => ({
  type: "progress", label: "Session", used, limit: 100, format: { kind: "percent" },
  resetsAt: new Date(at).toISOString(),
})

it("snoozes only eligible accounts and drops expired readings on reset", () => {
  const settings = { ...DEFAULT_TRAY_SNOOZE, enabled: true, threshold: 10 as const, excluded: ["codex:work"] }
  expect(traySnoozeStatus(settings, "codex:personal", [meter(90)], now)).toEqual({ snoozed: true, wakesAt: reset })
  expect(traySnoozeStatus(settings, "codex:personal", [meter(89)], now).snoozed).toBe(false)
  expect(traySnoozeStatus(settings, "codex:personal", [meter(100)], reset).snoozed).toBe(false)
  expect(traySnoozeStatus(settings, "codex:work", [meter(100)], now).snoozed).toBe(false)
})

it("keeps manual snooze independent of the threshold and wakes on the soonest reset", () => {
  const settings = { ...DEFAULT_TRAY_SNOOZE, manualUntil: { claude: reset } }
  expect(traySnoozeStatus(settings, "claude", [], now)).toEqual({ snoozed: true, wakesAt: reset })
  expect(traySnoozeStatus(settings, "claude", [meter(100)], reset).snoozed).toBe(false)
  expect(nextSnoozeReset([meter(10, now), meter(33, reset + 2000), meter(80)], now)).toBe(reset)
  expect(normalizeTraySnooze({ manualUntil: { claude: 0 } }).manualUntil).toEqual({})
})
