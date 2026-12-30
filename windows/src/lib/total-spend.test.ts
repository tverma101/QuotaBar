import { describe, expect, it } from "vitest"
import type { PluginOutput } from "@/lib/plugin-types"
import {
  aggregateTotalSpend,
  metricFromStored,
  metricToStored,
  parseDollarsFromValue,
  parseTokensFromValue,
  spendCapableProviders,
  sumAmounts,
  totalSpendRows,
  type TotalSpendProvider,
} from "@/lib/total-spend"

const claude: TotalSpendProvider = { id: "claude", displayName: "Claude", brandColor: "#DE7356" }
const codex: TotalSpendProvider = { id: "codex", displayName: "Codex", brandColor: "#10A37F" }
const cursor: TotalSpendProvider = { id: "cursor", displayName: "Cursor" }

function output(lines: PluginOutput["lines"]): PluginOutput {
  return {
    providerId: "x",
    displayName: "X",
    lines,
    iconUrl: "",
  }
}

describe("total-spend parsing", () => {
  it("parses dollars and tokens from value strings", () => {
    expect(parseDollarsFromValue("$2.50 · 100K tokens")).toBe(2.5)
    expect(parseTokensFromValue("$2.50 · 100K tokens")).toBe(100_000)
    expect(parseTokensFromValue("1.2M tokens")).toBe(1_200_000)
    expect(parseDollarsFromValue("no money")).toBe(0)
    expect(parseDollarsFromValue("$12,405.67 · 4B tokens")).toBe(12405.67)
    expect(parseDollarsFromValue("$1.4K · 41M tokens")).toBe(1400)
    expect(parseTokensFromValue("$13.00 · 4.2B tokens")).toBe(4_200_000_000)
    expect(parseTokensFromValue("1.3T tokens")).toBe(1_300_000_000_000)
    expect(parseTokensFromValue("2,345,000 tokens")).toBe(2_345_000)
  })

  it("parses billion-token values as emitted by local-history providers", () => {
    expect(parseTokensFromValue("1.2B tokens")).toBe(1_200_000_000)
    expect(parseTokensFromValue("$2.50 · 12B tokens")).toBe(12_000_000_000)
    expect(parseTokensFromValue("1.2 b tokens")).toBe(1_200_000_000)
    expect(parseTokensFromValue("~1.2B tokens")).toBe(1_200_000_000)
    expect(parseTokensFromValue("~$3.00 · ~1.2B tokens")).toBe(1_200_000_000)
    expect(parseTokensFromValue("0B tokens")).toBe(0)
    expect(parseTokensFromValue("9".repeat(300) + "B tokens")).toBe(0)
    expect(parseTokensFromValue("9007199B tokens")).toBe(9_007_199_000_000_000)
    expect(parseTokensFromValue("12,345 tokens")).toBe(12_345)
  })

  it("retains every emitted billion tenth and the exact safe-integer boundary", () => {
    for (let tenth = 10; tenth < 100; tenth++) {
      expect(parseTokensFromValue((tenth / 10).toFixed(1) + "B tokens")).toBe(tenth * 100_000_000)
    }
    expect(parseTokensFromValue("9007199.254740991B tokens")).toBe(Number.MAX_SAFE_INTEGER)
    expect(parseTokensFromValue("9007199.254740992B tokens")).toBe(0)
    expect(parseTokensFromValue("1.0000000001B tokens")).toBe(0)
    expect(parseTokensFromValue("1.0000000010B tokens")).toBe(1_000_000_001)
  })

  it.each([
    "~-1.2B tokens", "~~1.2B tokens", "-1.2B tokens", "−1.2B tokens", "- 1.2B tokens", "1e3B tokens",
    "1e+21B tokens", "1,234B tokens", "0.5.2B tokens", "prefix2B tokens",
    "1.2B tokensXYZ", "$3.00 · -1.2B tokens", "9007200B tokens",
    "9".repeat(299) + "B tokens",
  ])("rejects malformed or unsafe billion count %s", (value) => {
    expect(parseTokensFromValue(value)).toBe(0)
  })

  it("round-trips stored metric keys", () => {
    expect(metricFromStored("apiSpend")).toBe("cost")
    expect(metricFromStored("tokens")).toBe("tokens")
    // The retired Cost/MTok choice reads as cost.
    expect(metricFromStored("costPerMtok")).toBe("cost")
    expect(metricToStored("cost")).toBe("apiSpend")
  })
})

describe("aggregateTotalSpend", () => {
  it("keeps unassigned tokens and fractional costs from the native receipt even with History off", () => {
    const total = aggregateTotalSpend({
      providers: [codex], period: "Today",
      outputs: { codex: output([{
        type: "text", label: "Today", value: "≥$1.25 · 4B tokens",
        usage: { tokens: 4_000_000_009, costUsd: 1.249, costIncomplete: true },
        modelBreakdown: [{ model: "route/model", tokens: 4_000_000_007, costUsd: 1.249, percent: 100 }],
      }]) },
    })
    expect(total.slices[0]).toMatchObject({ amountUSD: 1.249, tokenCount: 4_000_000_009 })
    expect(totalSpendRows(total, "tokens")[0]).toMatchObject({
      tokens: { value: 4_000_000_009 }, cost: { value: 1.249, lowerBound: true },
    })
  })

  it("combines live spend and turned-off history using the actual local dates", () => {
    const row = (instanceId: string, dayKey: string, costUsd: number | null) => ({
      instanceId, dayKey, displayName: instanceId, costUsd, totalTokens: 500,
      inputTokens: null, outputTokens: null, source: "local_logs", ingestedAtMs: 0,
    })
    const args = {
      providers: [claude],
      outputs: { claude: output([{ type: "text", label: "Today", value: "$2.00" }]) },
      dailyRows: [
        row("claude", "2026-12-28", 1), row("codex", "2026-12-28", null),
        row("codex", "2026-12-27", 4), row("codex", "2026-12-20", 77),
        row("codex", "2026-12-15", 5), row("codex", "2026-12-14", 100),
        row("codex", "2026-12-29", 200),
      ],
      now: new Date(2026, 11, 28),
    }
    const today = aggregateTotalSpend({ ...args, period: "Today" })
    expect(today.slices.map(({ provider, amountUSD }) => [provider.id, amountUSD])).toEqual([["claude", 2], ["codex", 0]])
    const codexWeek = totalSpendRows(aggregateTotalSpend({ ...args, period: "7 Days" }), "cost").find((entry) => entry.id === "codex")
    expect(codexWeek).toMatchObject({ tokens: { value: 1000 }, cost: { value: 4, lowerBound: true } })
    const fortnight = aggregateTotalSpend({ ...args, period: "14 Days" })
    expect(fortnight.slices.map(({ provider, amountUSD }) => [provider.id, amountUSD])).toEqual([
      ["claude", 1], ["codex", 86],
    ])
  })

  it("sums dollars and tokens across providers from modelBreakdown", () => {
    const outputs = {
      claude: output([
        {
          type: "text",
          label: "Today",
          value: "$2.50 · 100K tokens",
          subtitle: "Estimated",
          modelBreakdown: [
            { model: "opus", tokens: 100_000, costUsd: 2.5, percent: 100 },
          ],
        },
      ]),
      cursor: output([
        {
          type: "text",
          label: "Today",
          value: "$7.25 · 500K tokens",
          modelBreakdown: [
            { model: "auto", tokens: 500_000, costUsd: 7.25, percent: 100 },
          ],
        },
      ]),
      codex: output([{ type: "text", label: "Session", value: "40%" }]),
    }

    const total = aggregateTotalSpend({
      period: "Today",
      providers: [claude, codex, cursor],
      outputs,
    })

    expect(total.slices.map((s) => s.provider.id).sort()).toEqual(["claude", "cursor"])
    expect(total.slices.reduce((n, s) => n + s.amountUSD, 0)).toBeCloseTo(9.75)
    expect(total.slices.reduce((n, s) => n + s.tokenCount, 0)).toBe(600_000)

    expect(totalSpendRows(total, "cost").map((row) => row.id)).toEqual(["cursor", "claude"])
    expect(total.slices.some((slice) => slice.estimated)).toBe(true)
  })

  it("retains billion-token provider fallback in the 30-day total and ranking", () => {
    const grok = { id: "grok", displayName: "Grok" }
    const antigravity = { id: "antigravity", displayName: "Antigravity" }
    const line = (value: string) => output([{ type: "text", label: "Last 30 Days", value }])
    const total = aggregateTotalSpend({
      period: "Last 30 Days",
      providers: [grok, antigravity, codex],
      outputs: { grok: line("$3.00 · 1.2B tokens"), antigravity: line("2B tokens"), codex: line("1M tokens") },
    })
    const rows = totalSpendRows(total, "tokens")
    expect(rows.map((row) => row.id)).toEqual(["antigravity", "grok", "codex"])
    expect(sumAmounts(rows.map((row) => row.tokens))?.value).toBe(3_201_000_000)
    expect(rows[0]?.cost).toBeNull()
  })

  it("retains Hermes partial measured token fallback with an empty model breakdown", () => {
    const hermes = { id: "hermes", displayName: "Hermes" }
    const total = aggregateTotalSpend({
      period: "Today",
      providers: [hermes],
      outputs: { hermes: output([{ type: "text", label: "Today", value: "~1.2B tokens", modelBreakdown: [] }]) },
    })
    expect(total.slices[0]?.tokenCount).toBe(1_200_000_000)
    expect(totalSpendRows(total, "tokens")[0]?.cost).toBeNull()
  })

  it("excludes providers without the period line", () => {
    const outputs = {
      claude: output([
        {
          type: "text",
          label: "Today",
          value: "$1.00",
          modelBreakdown: [{ model: "a", tokens: 1, costUsd: 1, percent: 100 }],
        },
      ]),
      codex: output([
        {
          type: "text",
          label: "Yesterday",
          value: "$3.00",
          modelBreakdown: [{ model: "b", tokens: 1, costUsd: 3, percent: 100 }],
        },
      ]),
    }
    const total = aggregateTotalSpend({
      period: "Today",
      providers: [claude, codex],
      outputs,
    })
    expect(total.slices.map((s) => s.provider.id)).toEqual(["claude"])
  })

  it("falls back to parsing $X.XX from value when breakdown lacks cost", () => {
    const outputs = {
      claude: output([
        {
          type: "text",
          label: "Today",
          value: "$4.00 · 50K tokens",
        },
      ]),
    }
    const total = aggregateTotalSpend({
      period: "Today",
      providers: [claude],
      outputs,
    })
    expect(total.slices[0]?.amountUSD).toBe(4)
    expect(total.slices[0]?.tokenCount).toBe(50_000)
  })

  it("shows both amounts per provider, ranked by the focus, with a missing one unknown", () => {
    const line = (value: string) => output([{ type: "text", label: "Today", value }])
    const total = aggregateTotalSpend({
      period: "Today",
      providers: [claude, codex, cursor],
      outputs: { claude: line("$50.00 · 100K tokens"), codex: line("2M tokens"), cursor: line("$1.00 · 900K tokens") },
    })
    const byCost = totalSpendRows(total, "cost")
    expect(byCost.map((row) => row.id)).toEqual(["claude", "cursor", "codex"])
    expect(byCost[2]).toMatchObject({ cost: null, tokens: { value: 2_000_000 } })
    expect(totalSpendRows(total, "tokens").map((row) => row.id)).toEqual(["codex", "cursor", "claude"])
    expect(sumAmounts(byCost.map((row) => row.cost))?.value).toBe(51)
    expect(sumAmounts(byCost.map((row) => row.tokens))?.value).toBe(3_000_000)
    expect(sumAmounts([null, null])).toBeNull()
  })

  it("folds Claude and Codex accounts into one line and leaves other providers apart", () => {
    const line = (value: string) => output([{ type: "text", label: "Today", value }])
    const total = aggregateTotalSpend({
      period: "Today",
      providers: [
        { id: "codex", displayName: "Codex — Home" },
        cursor,
        { id: "codex:work", displayName: "Codex — Work" },
        { id: "claude:solo", displayName: "Claude — Solo" },
      ],
      outputs: {
        codex: line("$2.00 · 10K tokens"),
        cursor: line("$4.00 · 10K tokens"),
        "codex:work": line("$3.00 · 20K tokens"),
        "claude:solo": line("$1.00 · 10K tokens"),
      },
    })
    const rows = totalSpendRows(total, "cost")
    expect(rows.map((row) => row.name)).toEqual(["Codex", "Cursor", "Claude — Solo"])
    expect(rows[0]).toMatchObject({ cost: { value: 5 }, tokens: { value: 30_000 } })
    expect(rows[0]!.accounts?.map((row) => row.name)).toEqual(["Codex — Work", "Codex — Home"])
    expect(rows[2]!.accounts).toBeUndefined()
  })

  it("marks spend-capable providers that have period tiles", () => {
    const outputs = {
      claude: output([
        {
          type: "text",
          label: "Today",
          value: "$0.00 · 0 tokens",
          modelBreakdown: [],
        },
      ]),
      codex: output([{ type: "badge", label: "Status", text: "ok" }]),
    }
    const capable = spendCapableProviders([claude, codex], outputs)
    expect(capable.map((p) => p.id)).toEqual(["claude"])
  })
})

it("keeps precise local history through a rounded card, rotated logs and an expired account", () => {
  const day = {
    instanceId: "codex", dayKey: "2026-12-28", displayName: "Codex", totalTokens: 3_999_999_997,
    costUsd: 2.25, costIncomplete: true, inputTokens: null, outputTokens: null, source: "local_logs", ingestedAtMs: 0,
  }
  for (const value of ["$2.25 · 4B tokens", "$1.00 · 100 tokens", null]) {
    const result = aggregateTotalSpend({
      period: "Today", dailyRows: [day], now: new Date(2026, 11, 28), providers: [codex],
      outputs: { codex: value ? output([{ type: "text", label: "Today", value }]) : null },
    })
    expect(totalSpendRows(result, "tokens")[0]).toMatchObject({
      tokens: { value: 3_999_999_997 }, cost: { value: 2.25, lowerBound: true },
    })
  }
})

it("distinguishes an explicit zero-dollar local day from unpriced usage", () => {
  const outputs = { codex: output([{ type: "text", label: "Today", value: "$0.00 · 10 tokens" }]) }
  const result = aggregateTotalSpend({ period: "Today", providers: [codex], outputs })
  expect(totalSpendRows(result, "cost")[0]?.cost).toEqual({ value: 0 })
})
