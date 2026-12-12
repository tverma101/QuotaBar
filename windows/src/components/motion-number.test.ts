import { describe, expect, it } from "vitest"
import { formatMetricFrame, splitMetricText } from "@/components/motion-number"

describe("splitMetricText", () => {
  it("splits percents and money", () => {
    expect(splitMetricText("12.5%")).toEqual({
      prefix: "",
      n: 12.5,
      decimals: 1,
      decimal: ".",
      suffix: "%",
    })
    expect(splitMetricText("$3.20")).toEqual({
      prefix: "$",
      n: 3.2,
      decimals: 2,
      decimal: ".",
      suffix: "",
    })
  })

  it("parses thousands-grouped counts instead of reading the comma as a decimal", () => {
    expect(splitMetricText("1,234 requests left")).toEqual({
      prefix: "",
      n: 1234,
      decimals: 0,
      suffix: " requests left",
      grouping: ",",
    })
    expect(splitMetricText("$1,234.56 left")?.n).toBe(1234.56)
    expect(splitMetricText("$1,234.56 left")?.decimals).toBe(2)
    expect(splitMetricText("1,234,567 tokens")?.n).toBe(1234567)
  })

  it("keeps decimal-comma percents decimal", () => {
    expect(splitMetricText("12,5%")?.n).toBe(12.5)
    expect(splitMetricText("12,5%")?.decimals).toBe(1)
  })

  it.each(["1,234 requests left", "$1,234.56 left", "1.234,56 €", "1\u202f234 tokens", "-1,234", "12,5%", "$0.004", "7"])(
    "formats the final value of %s the way it was written",
    (text) => {
      const parts = splitMetricText(text)!
      expect(formatMetricFrame(parts.n, parts)).toBe(text)
    },
  )

  it("leaves text it cannot read unambiguously alone", () => {
    expect(splitMetricText("1.2.3")).toBeNull()
    expect(splitMetricText("3 / 10")).toBeNull()
  })

  it("returns null when there is no number", () => {
    expect(splitMetricText("No usage data")).toBeNull()
  })
})
