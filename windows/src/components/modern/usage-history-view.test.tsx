import { render, screen, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { describe, expect, it, vi } from "vitest"
import type { UsageDailyRow } from "@/lib/usage-daily"

const retainedRows: UsageDailyRow[] = []

vi.mock("@tauri-apps/api/core", () => ({
  invoke: vi.fn(async () => retainedRows),
}))

vi.mock("@/lib/settings", async (original) => ({
  ...(await original<typeof import("@/lib/settings")>()),
  loadPersistUsageHistory: vi.fn(async () => true),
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
    expect(screen.getByText("Estimated from local logs, not provider billing.")).toBeInTheDocument()
  })

  it("acknowledges billing rows instead of denying provider billing", async () => {
    retainedRows.splice(0, retainedRows.length, row("cursor_billing", 2.5))
    render(<UsageHistoryView nowMs={nowMs} onOpenSettings={() => {}} />)
    expect(
      await screen.findByText("Includes recorded provider billing where available; other totals are estimates from local logs."),
    ).toBeInTheDocument()
    expect(screen.queryByText("Estimated from local logs, not provider billing.")).toBeNull()
  })
})

describe("UsageHistoryView accounts", () => {
  it("shares one card between Codex accounts and opens each account's total", async () => {
    const user = userEvent.setup()
    retainedRows.splice(0, retainedRows.length,
      { ...row("codex_logs", 2), instanceId: "codex", displayName: "Codex — Home" },
      { ...row("codex_logs", 3), instanceId: "codex:work", displayName: "Codex — Work" },
      row("cursor_transcripts", 1),
    )
    render(<UsageHistoryView nowMs={nowMs} onOpenSettings={() => {}} />)
    const card = await screen.findByRole("button", { name: /2 accounts/ })
    expect(within(card).getByText("$5.00")).toBeInTheDocument()
    expect(card).toHaveTextContent("800 tokens")
    expect(screen.queryByText("Codex — Work")).toBeNull()

    await user.click(card)
    expect(screen.getByText("Codex — Work").closest("li")).toHaveTextContent("Codex — Work$3.00400 tokens")
    expect(screen.getByText("Codex — Home").closest("li")).toHaveTextContent("Codex — Home$2.00400 tokens")
  })
})

it.each([1_050_000,1_099_999])("uses conservative overlap counts and uncertain cost throughout History (%s)", async tokens => {
  retainedRows.splice(0,retainedRows.length,{...row("antigravity_legacy_overlap",0.12),instanceId:"antigravity",displayName:"Antigravity",totalTokens:tokens})
  const { container } = render(<UsageHistoryView nowMs={nowMs} onOpenSettings={()=>{}} />)
  expect(await screen.findByText(/Overlapping older Antigravity records differ/)).toBeInTheDocument()
  expect(container.textContent).toContain("≥1M")
  expect(container.textContent).toContain("~$0.12")
  expect(container.textContent).not.toContain("≥1.1M")
})
