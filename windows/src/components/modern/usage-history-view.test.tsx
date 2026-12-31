import { useAppPreferencesStore } from "@/stores/app-preferences-store"
import { render, screen, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { describe, expect, it, vi } from "vitest"
import type { UsageDailyRow } from "@/lib/usage-daily"

const retainedRows: UsageDailyRow[] = []

vi.mock("@/hooks/app/use-daily-history", () => ({
  useDailyHistory: () => ({ rows: retainedRows, status: "ready", failedRefresh: false, retry: vi.fn() }),
}))
vi.mock("@/lib/settings", async (original) => ({
  ...(await original<typeof import("@/lib/settings")>()),
  loadLocalModelNames: async () => [],
}))

import { UsageHistoryView } from "./usage-history-view"

const nowMs = new Date(2026, 11, 11, 13).getTime()

function row(source: string, costUsd: number | null): UsageDailyRow {
  return {
    instanceId: "cursor",
    dayKey: "2026-12-11",
    displayName: "Cursor",
    totalTokens: 400,
    inputTokens: null,
    outputTokens: null,
    costUsd,
    source,
    ingestedAtMs: 0,
  }
}

describe("UsageHistoryView cost copy", () => {
  it("shows No cost data instead of $0.00 when no row records cost", async () => {
    retainedRows.splice(0, retainedRows.length, row("cursor_transcripts", null))
    render(<UsageHistoryView nowMs={nowMs} onOpenSettings={() => {}} />)
    expect(await screen.findAllByText("No cost data")).not.toHaveLength(0)
    expect(screen.queryByText("$0.00")).toBeNull()
    expect(screen.getByText("Costs are estimates or unverified, not confirmed provider billing.")).toBeInTheDocument()
  })

  it("acknowledges billing rows instead of denying provider billing", async () => {
    retainedRows.splice(0, retainedRows.length, row("cursor_billing_csv", 2.5))
    render(<UsageHistoryView nowMs={nowMs} onOpenSettings={() => {}} />)
    expect(
      await screen.findByText("Includes recorded provider billing where available; ≈ marks estimates or unverified costs."),
    ).toBeInTheDocument()
    expect(screen.queryByText("Costs are estimates or unverified, not confirmed provider billing.")).toBeNull()
  })
  it.each(["cursor_billing", "cursor_events"])("does not call %s provider billing", async (source) => {
    retainedRows.splice(0, retainedRows.length, row(source, 2.5))
    render(<UsageHistoryView nowMs={nowMs} onOpenSettings={() => {}} />)
    expect(await screen.findByText("Costs are estimates or unverified, not confirmed provider billing.")).toBeInTheDocument()
    expect(screen.getAllByText("≈$2.50").length).toBeGreaterThan(0)
    expect(screen.queryByText(/Includes recorded provider billing/)).toBeNull()
  })

})

describe("UsageHistoryView accounts", () => {
  it("shares one card between Codex accounts and opens each account's total", async () => {
    useAppPreferencesStore.setState({ totalSpendMetric: "apiSpend" })
    const user = userEvent.setup()
    retainedRows.splice(0, retainedRows.length,
      { ...row("codex_logs", 2), instanceId: "codex", displayName: "Codex — Home" },
      { ...row("codex_logs", 3), instanceId: "codex:work", displayName: "Codex — Work" },
      row("cursor_transcripts", 1),
    )
    render(<UsageHistoryView nowMs={nowMs} onOpenSettings={() => {}} />)
    const card = await screen.findByRole("button", { name: /2 accounts/ })
    expect(within(card).getByText("≈$5.00")).toBeInTheDocument()
    expect(card).toHaveTextContent("800 tokens")
    expect(screen.queryByText("Codex — Work")).toBeNull()

    await user.click(card)
    const accounts = within(card.parentElement!)
    expect(accounts.getByText("Codex Account 2", { selector: "li span" }).closest("li")).toHaveTextContent("Codex Account 2≈$3.00400 tokens")
    expect(accounts.getByText("Codex", { selector: "li span" }).closest("li")).toHaveTextContent("Codex≈$2.00400 tokens")
  })
})

it("keeps provider, account, model and source notes on the committed range, never the hovered day", async () => {
  const user = userEvent.setup()
  const detail = (dayKey: string, name: string, totalTokens: number, instanceId = "codex"): UsageDailyRow => ({
    ...row("local_logs", 1), dayKey, totalTokens, instanceId, displayName: "Private Account",
    models: [{ name, totalTokens, costUsd: 1 }],
  })
  retainedRows.splice(0, retainedRows.length,
    detail("2026-12-11", "route-a/fast", 400),
    detail("2026-12-11", "route-a/fast", 200, "codex:work"),
    detail("2026-12-10", "route-b/fast", 300),
    { ...detail("2026-10-20", "legacy", 800), source: "cursor_billing" },
  )
  const { container } = render(<UsageHistoryView nowMs={nowMs} onOpenSettings={() => {}} />)
  expect(screen.getByText("legacy")).toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "30 Days" }))
  const breakdown = () => within(screen.getByRole("region", { name: /Breakdown for/ }))
  expect(screen.queryByText("legacy")).toBeNull()
  expect(screen.queryByText(/Includes recorded provider billing/)).toBeNull()
  expect(breakdown().getByRole("button", { name: /900 tokens/ })).toBeInTheDocument()
  expect(breakdown().getByText("route-a/fast")).toBeInTheDocument()
  expect(breakdown().getByText("route-b/fast")).toBeInTheDocument()
  const first = container.querySelector<HTMLButtonElement>('[data-bucket-key="2026-12-10"]')!
  await user.hover(first)
  expect(breakdown().getByRole("button", { name: /900 tokens/ })).toBeInTheDocument()
  await user.click(first)
  expect(screen.queryByRole("button", { name: /2 accounts/ })).toBeNull()
  expect(breakdown().getByText("fast")).toBeInTheDocument()
  expect(breakdown().getByRole("button", { name: /Filter by route-b\/fast/ })).toHaveTextContent("300 tokens")
  expect(screen.queryByText("Private Account")).toBeNull()
  await user.click(screen.getByRole("button", { name: "Back to 30 Days" }))
  await user.click(breakdown().getByRole("button", { name: /Filter by route-a\/fast/ }))
  const clear = screen.getByRole("button", { name: /Clear Model Filter: route-a\/fast/ })
  expect(clear).toHaveFocus()
  expect(breakdown().getByRole("button", { name: /600 tokens/ })).toBeInTheDocument()
  expect(breakdown().getByRole("button", { name: /2 accounts/ })).toHaveTextContent("$2.00")
  await user.click(clear)
  expect(breakdown().getByRole("button", { name: /900 tokens/ })).toBeInTheDocument()
})

it("keeps unknown costs, hides no measured tokens, and expands long model lists with the keyboard", async () => {
  const user = userEvent.setup()
  retainedRows.splice(0, retainedRows.length, {
    ...row("local_logs", 2), costIncomplete: true, totalTokens: 550,
    models: Array.from({ length: 5 }, (_, i) => ({ name: `model-${i}`, totalTokens: 100, costUsd: i === 4 ? null : 0.5 })),
  })
  render(<UsageHistoryView nowMs={nowMs} onOpenSettings={() => {}} />)
  const section = within(screen.getByRole("region", { name: /Breakdown for/ }))
  expect(section.getByText("≥≈$2.00")).toBeInTheDocument()
  expect(section.getByText("50 tokens without model detail")).toBeInTheDocument()
  expect(section.queryByText("model-4")).toBeNull()
  section.getByRole("button", { name: "Show All 5 Models" }).focus()
  await user.keyboard("{Enter}")
  expect(section.getByRole("button", { name: /Filter by model-4/ })).toHaveTextContent("No cost data")
})

it("shows resolved Freebuff catalog names in Usage History while keeping the recorded model ID", async () => {
  const user = userEvent.setup()
  const legacy = "deepseek/deepseek-v4-flash"
  retainedRows.splice(0, retainedRows.length, {
    ...row("local_logs", null),
    instanceId: "freebuff",
    displayName: "Freebuff",
    totalTokens: 500,
    models: [{ name: legacy, displayName: "DeepSeek V4.1 Flash", totalTokens: 500, costUsd: null, costIncomplete: true }],
  })
  render(<UsageHistoryView nowMs={nowMs} onOpenSettings={() => {}} />)
  const section = within(screen.getByRole("region", { name: /Breakdown for/ }))
  expect(section.getByText("DeepSeek V4.1 Flash")).toBeInTheDocument()
  await user.click(section.getByRole("button", { name: /Filter by deepseek\/deepseek-v4-flash/ }))
  expect(screen.getByRole("button", { name: /Clear Model Filter: DeepSeek V4\.1 Flash/ })).toBeInTheDocument()
  await user.click(screen.getByRole("button", { name: "Edit Model Name" }))
  expect(screen.getByText(legacy)).toBeInTheDocument()
})

it.each([1_050_000,1_099_999])("uses conservative overlap counts and uncertain cost throughout History (%s)", async tokens => {
  retainedRows.splice(0,retainedRows.length,{...row("antigravity_legacy_overlap",0.12),instanceId:"antigravity",displayName:"Antigravity",totalTokens:tokens})
  const { container } = render(<UsageHistoryView nowMs={nowMs} onOpenSettings={()=>{}} />)
  expect(await screen.findByText(/Overlapping older Antigravity records differ/)).toBeInTheDocument()
  expect(container.textContent).toContain("≥1M")
  expect(container.textContent).toContain("~$0.12")
  expect(container.textContent).not.toContain("≥1.1M")
})
