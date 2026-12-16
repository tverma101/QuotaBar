import { describe, expect, it } from "vitest"
import { nextRefreshLabel } from "@/components/modern/modern-footer"

describe("nextRefreshLabel", () => {
  it.each([
    [null, "Paused"],
    [-2000, "Next refresh in 0s"],
    [1, "Next refresh in 1s"],
    [59000, "Next refresh in 59s"],
    [60000, "Next refresh in 1m"],
    [60001, "Next refresh in 2m"],
  ] as const)("formats a countdown offset of %s", (offset, expected) => {
    const now = 100_000
    expect(nextRefreshLabel(offset === null ? null : now + offset, now)).toBe(expected)
  })
})
