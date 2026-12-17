import { describe, expect, it } from "vitest"
import { displayMetricLabel, isDefaultOnDemand, isMetricOnDemand, isSpendTile, spendTileTitle } from "@/lib/metric-display"

describe("displayMetricLabel", () => {
  it("title-cases plain labels and keeps small words lowercase", () => {
    expect(displayMetricLabel("Total usage")).toBe("Total Usage")
    expect(displayMetricLabel("Usage trend")).toBe("Usage Trend")
    expect(displayMetricLabel("Weekly — Claude and GPT Models")).toBe("Weekly — Claude and GPT Models")
  })

  it("uses the macOS names for renamed rows", () => {
    expect(displayMetricLabel("Extra usage spent")).toBe("Extra Usage")
    expect(displayMetricLabel("On-demand")).toBe("On-Demand")
    expect(displayMetricLabel("Weekly quota")).toBe("Weekly")
    expect(displayMetricLabel("Daily quota")).toBe("Daily")
    expect(displayMetricLabel("Extra usage balance")).toBe("Extra Balance")
  })

  it("leaves model ids and mixed-case words alone", () => {
    expect(displayMetricLabel("gpt-5.5 tokens")).toBe("gpt-5.5 Tokens")
    expect(displayMetricLabel("Last 30 Days")).toBe("Last 30 Days")
  })
})

describe("On Demand defaults", () => {
  it("puts spend rows behind the caret except for Freebuff", () => {
    expect(isDefaultOnDemand("claude", "Today")).toBe(true)
    expect(isDefaultOnDemand("codex", "Last 30 Days")).toBe(true)
    expect(isDefaultOnDemand("freebuff", "Today")).toBe(false)
  })

  it("keeps subscription quotas Always Visible and token or spend usage On Demand", () => {
    for (const label of ["Weekly quota", "Daily quota"]) expect(isDefaultOnDemand("devin", label)).toBe(false)
    for (const label of ["Session", "Weekly"]) {
      expect(isDefaultOnDemand("claude", label)).toBe(false)
      expect(isDefaultOnDemand("codex", label)).toBe(false)
    }
    for (const label of ["Today", "Yesterday", "Last 30 Days", "Extra usage balance"]) {
      expect(isDefaultOnDemand("devin", label)).toBe(true)
    }
    expect(isDefaultOnDemand("openrouter", "This Month")).toBe(true)
  })

  it("keeps the period rows that are a provider's core usage above the fold, as on macOS", () => {
    for (const label of ["Today", "This Week", "This Month"]) expect(isDefaultOnDemand("hermes", label)).toBe(false)
    expect(isDefaultOnDemand("hermes", "Usage Trend")).toBe(true)
    expect(isDefaultOnDemand("muse", "Last 30 Days")).toBe(false)
  })

  it("follows the macOS per-provider list", () => {
    expect(isDefaultOnDemand("claude", "Sonnet")).toBe(true)
    expect(isDefaultOnDemand("claude", "Session")).toBe(false)
    expect(isDefaultOnDemand("cursor", "On-demand")).toBe(true)
  })

  it("lets a saved override win over the default", () => {
    expect(isMetricOnDemand("claude::Sonnet", "claude", "Sonnet", { "claude::Sonnet": false })).toBe(false)
    expect(isMetricOnDemand("claude::Session", "claude", "Session", { "claude::Session": true })).toBe(true)
    expect(isMetricOnDemand("claude:work::Sonnet", "claude", "Sonnet", {})).toBe(true)
  })
})

describe("spend tiles", () => {
  it("strips only the local spend tiles, not OpenRouter or Hermes period rows", () => {
    expect(isSpendTile("devin", "Today")).toBe(true)
    expect(isSpendTile("claude", "Last 30 Days")).toBe(true)
    expect(isSpendTile("openrouter", "Today")).toBe(false)
    expect(isSpendTile("hermes", "Today")).toBe(false)
    expect(isSpendTile("devin", "Weekly quota")).toBe(false)
  })

  it("titles the rolling windows as macOS does", () => {
    expect(spendTileTitle("Last 30 Days")).toBe("30 Days")
    expect(spendTileTitle("Yesterday")).toBe("Yesterday")
  })
})
