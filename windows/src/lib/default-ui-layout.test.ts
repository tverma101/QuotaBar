import { afterEach, expect, it, vi } from "vitest"

afterEach(() => {
  vi.unstubAllGlobals()
  vi.resetModules()
})

it.each([
  ["Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36", "modern"],
  ["Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/605.1.15 (KHTML, like Gecko)", "modern"],
  ["Mozilla/5.0 (X11; Ubuntu; Linux x86_64) AppleWebKit/605.1.15 (KHTML, like Gecko)", "modern"],
  ["Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15", "classic"],
])("starts %s in %s", async (userAgent, layout) => {
  vi.resetModules()
  vi.stubGlobal("navigator", { userAgent })
  expect((await import("@/lib/settings")).DEFAULT_UI_LAYOUT).toBe(layout)
})
