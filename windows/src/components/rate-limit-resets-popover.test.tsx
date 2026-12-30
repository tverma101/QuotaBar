import { act, fireEvent, render, screen, waitFor } from "@testing-library/react"
import { useState } from "react"
import { beforeEach, describe, expect, it, vi } from "vitest"

const { invoke, isTauri } = vi.hoisted(() => ({ invoke: vi.fn(), isTauri: vi.fn(() => true) }))
vi.mock("@tauri-apps/api/core", () => ({ invoke, isTauri }))

import { RateLimitResetsValue, remainingResetCount } from "@/components/rate-limit-resets-popover"

const DAY_MS = 86_400_000
const expiry = (days: number) => new Date(Date.now() + days * DAY_MS).toISOString()

beforeEach(() => {
  invoke.mockReset()
  isTauri.mockReturnValue(true)
})

describe("remainingResetCount", () => {
  it("subtracts only claimed credits still listed in the latest snapshot", () => {
    const a = expiry(10)
    const b = expiry(20)
    expect(remainingResetCount(2, [a, b], new Set([a]))).toBe(1)
    expect(remainingResetCount(1, [b], new Set([a]))).toBe(1)
    expect(remainingResetCount(1, [a], new Set([a]))).toBe(0)
    expect(remainingResetCount(0, [], new Set([a]))).toBe(0)
  })
})

describe("RateLimitResetsValue claiming", () => {
  it("keeps the resetting row visible without a contradictory empty state", async () => {
    let finish: (outcome: string) => void = () => {}
    invoke.mockImplementationOnce(() => new Promise((resolve) => { finish = resolve as (outcome: string) => void }))
    const a = expiry(10)
    const b = expiry(20)
    const { container, rerender } = render(
      <RateLimitResetsValue countLabel="2 available" expiries={[a, b]} pluginId="codex" />,
    )
    fireEvent.mouseEnter(container.firstElementChild as HTMLElement)
    fireEvent.click(screen.getAllByRole("button", { name: "Use" })[0]!)
    expect(await screen.findByText("Use this reset?")).toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "Reset" }))
    expect(invoke).toHaveBeenCalledWith(
      "codex_claim_reset_credit",
      expect.objectContaining({ expiresAtIso: a }),
    )

    rerender(<RateLimitResetsValue countLabel="0 available" expiries={[]} pluginId="codex" />)
    expect(screen.getByText("Resetting your usage…")).toBeInTheDocument()
    expect(screen.queryByText("You have no rate limit resets")).toBeNull()

    await act(async () => { finish("success") })
    await waitFor(() => expect(screen.getByText("Reset claimed. Enjoy!")).toBeInTheDocument())
    expect(screen.queryByText("Resetting your usage…")).toBeNull()
    expect(screen.getByText("You have no rate limit resets")).toBeInTheDocument()
  })

  it("does not subtract a claimed reset from a refreshed count again", async () => {
    invoke.mockResolvedValue("success")
    const a = expiry(10)
    function Host() {
      const [state, setState] = useState({ countLabel: "1 available", expiries: [a] })
      return (
        <RateLimitResetsValue
          countLabel={state.countLabel}
          expiries={state.expiries}
          pluginId="codex"
          onClaimed={() => setState({ countLabel: "1 available", expiries: [] })}
        />
      )
    }
    const { container } = render(<Host />)
    fireEvent.mouseEnter(container.firstElementChild as HTMLElement)
    fireEvent.click(screen.getAllByRole("button", { name: "Use" })[0]!)
    fireEvent.click(screen.getByRole("button", { name: "Reset" }))
    await waitFor(() => expect(screen.getByText("Reset claimed. Enjoy!")).toBeInTheDocument())
    expect(screen.getByText("Expiry times unavailable")).toBeInTheDocument()
    expect(screen.queryByText("You have no rate limit resets")).toBeNull()
  })

  it("clears the nothing-to-reset guard after the popover closes", async () => {
    invoke.mockResolvedValue("nothing_to_reset")
    const a = expiry(10)
    const { container } = render(
      <RateLimitResetsValue countLabel="1 available" expiries={[a]} pluginId="codex" />,
    )
    const outer = container.firstElementChild as HTMLElement
    fireEvent.mouseEnter(outer)
    fireEvent.click(screen.getAllByRole("button", { name: "Use" })[0]!)
    fireEvent.click(screen.getByRole("button", { name: "Reset" }))
    await waitFor(() => expect(screen.getByText("Your usage doesn't need a reset yet")).toBeInTheDocument())
    expect(screen.getAllByRole("button", { name: "Use" })[0]).toBeDisabled()

    fireEvent.mouseLeave(outer)
    await waitFor(() => expect(screen.queryByText("Your usage doesn't need a reset yet")).not.toBeInTheDocument())
    fireEvent.mouseEnter(outer)
    expect(screen.getAllByRole("button", { name: "Use" })[0]).toBeEnabled()
  })
})
