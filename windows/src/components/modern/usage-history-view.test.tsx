import { fireEvent, render, screen } from "@testing-library/react"
import { describe, expect, it, vi } from "vitest"
import type { UsageDailyRow } from "@/lib/usage-daily"

const retainedRows: UsageDailyRow[] = []

vi.mock("@tauri-apps/api/core", () => ({
  invoke: vi.fn(async () => retainedRows.slice()),
}))

vi.mock("@/lib/settings", () => ({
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
    expect(screen.queryByText(/Est\./)).toBeNull()
  })

  it("refreshes retained data in place and makes token lower bounds visible", async () => {
    retainedRows.splice(0, retainedRows.length, row("cursor_billing", 0))
    render(<UsageHistoryView nowMs={nowMs} onOpenSettings={() => {}} />)
    const refresh = await screen.findByRole("button", { name: "Refresh History" })
    retainedRows.splice(0, retainedRows.length, {
      ...row("cursor_billing", 2.5), totalTokens: 870, tokenCountSaturated: true,
    })
    fireEvent.click(refresh)
    expect(await screen.findAllByText("≥870 tokens")).not.toHaveLength(0)
    expect(await screen.findByRole("button", { name: "Refresh History" })).toBeEnabled()
  })
})
