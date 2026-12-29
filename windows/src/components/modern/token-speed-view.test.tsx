import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { beforeEach, expect, it, vi } from "vitest"

const { invoke, saveView } = vi.hoisted(() => ({ invoke: vi.fn(), saveView: vi.fn(async () => {}) }))
vi.mock("@tauri-apps/api/core", () => ({ invoke }))
vi.mock("@/lib/settings", () => ({
  loadTokenSpeedView: async () => ({ focus: "speed", period: "Today" }),
  saveTokenSpeedView: saveView,
}))

import { TokenSpeedView } from "@/components/modern/token-speed-view"
import { useGenerationSpeedStore } from "@/stores/generation-speed-store"

const empty = { issue: null, points: [], pointModels: [] }
const report = async (_command: string, args: { window: { nowMs: number } }) => {
  const now = args.window.nowMs
  return {
    claude: {
      issue: null,
      points: [[now, 1000, 100, 0, 500], [now, 1000, 100, 0, 500], [now, 1000, 100, 0, 500], [now, 2000, 80, 1, 2000]],
      pointModels: ["opus", "haiku"],
      writing: { opus: { tokensPerSecond: 200, startSeconds: 0.5, calls: 80 } },
    },
    codex: { ...empty, issue: "unavailable" },
    antigravity: empty, freebuff: empty, muse: empty, opencode: empty, zcode: empty,
  }
}
const providers = ["claude", "codex", "cursor", "freebuff"].map((baseProviderId) => ({ baseProviderId }))
const figures = () => [...document.querySelectorAll("[data-figure]")].map((node) => node.textContent)

beforeEach(() => {
  invoke.mockReset()
  saveView.mockClear()
  useGenerationSpeedStore.setState({
    report: null, scannedAt: null, scannedSources: "", loading: false, failed: false, focus: "speed", period: "Today",
  })
})

it("shows one model at a time and switches when another is clicked", async () => {
  invoke.mockImplementation(report)
  render(<TokenSpeedView providers={providers} />)
  const card = await screen.findByRole("region", { name: "Claude" })
  expect(invoke).toHaveBeenCalledWith("scan_generation_speed", expect.objectContaining({ sources: ["claude", "codex", "freebuff"] }))
  expect(figures()).toEqual(["200tok/s est.", "1.0savg response"])

  fireEvent.click(within(card).getByRole("button", { name: /haiku/ }))
  expect(figures()).toEqual(["40.0tok/s incl. wait", "2.0savg response"])
  expect(within(card).getByRole("button", { name: /haiku/ })).toHaveAttribute("aria-pressed", "true")

  fireEvent.click(within(card).getByRole("button", { name: /Swap Focus to Response Time/ }))
  expect(figures()).toEqual(["2.0savg response", "40.0tok/s incl. wait"])
  expect(saveView).toHaveBeenCalledWith({ focus: "responseTime", period: "Today" })

  // A tool whose history can't be read says so; one that never recorded timing isn't listed.
  expect(screen.getByText("Couldn’t Read Timing")).toBeInTheDocument()
  expect(screen.queryByText("Freebuff")).toBeNull()
})

it("keeps the last results when a refresh fails", async () => {
  invoke.mockImplementationOnce(report).mockRejectedValueOnce("denied")
  const error = vi.spyOn(console, "error").mockImplementation(() => {})
  render(<TokenSpeedView providers={providers} />)
  await screen.findByRole("region", { name: "Claude" })
  fireEvent.click(screen.getByRole("button", { name: "Refresh Token Speed" }))
  expect(await screen.findByRole("alert")).toHaveTextContent("Showing the previous results")
  expect(screen.getByRole("region", { name: "Claude" })).toBeInTheDocument()
  error.mockRestore()
})

it("reuses a fresh result when the screen reopens", async () => {
  invoke.mockImplementation(report)
  const first = render(<TokenSpeedView providers={providers} />)
  await screen.findByRole("region", { name: "Claude" })
  first.unmount()
  render(<TokenSpeedView providers={providers} />)
  await waitFor(() => expect(screen.getByRole("region", { name: "Claude" })).toBeInTheDocument())
  expect(invoke).toHaveBeenCalledTimes(1)
})

it.each(["success", "failure"])("keeps a newly requested fresh source when an obsolete scan ends in %s", async (outcome) => {
  const claudeOnly = [{ baseProviderId: "claude" }]
  const codexOnly = [{ baseProviderId: "codex" }]
  type Report = Awaited<ReturnType<typeof report>>
  let finish!: (value: Report) => void
  let fail!: (reason: Error) => void
  const delayed = new Promise<Report>((resolve, reject) => { finish = resolve; fail = reject })
  invoke.mockImplementationOnce(report).mockReturnValueOnce(delayed)

  const { rerender } = render(<TokenSpeedView providers={claudeOnly} />)
  await screen.findByRole("region", { name: "Claude" })
  rerender(<TokenSpeedView providers={codexOnly} />)
  await waitFor(() => expect(invoke).toHaveBeenCalledTimes(2))
  rerender(<TokenSpeedView providers={claudeOnly} />)
  await screen.findByRole("region", { name: "Claude" })
  expect(screen.getByRole("button", { name: "Refresh Token Speed" })).toBeEnabled()

  await act(async () => {
    if (outcome === "failure") fail(new Error("obsolete source failed"))
    else {
      const obsolete = await report("scan_generation_speed", { window: { nowMs: Date.now() } })
      finish({ ...obsolete, claude: { ...obsolete.claude, points: [], pointModels: [] } })
    }
  })
  expect(screen.getByRole("region", { name: "Claude" })).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Refresh Token Speed" })).toBeEnabled()
  expect(screen.queryByRole("alert")).toBeNull()
  expect(useGenerationSpeedStore.getState().scannedSources).toBe("claude")
  expect(invoke).toHaveBeenCalledTimes(2)
})

it("keeps a pending manual refresh for the same source when reopening", async () => {
  const claudeOnly = [{ baseProviderId: "claude" }]
  type Report = Awaited<ReturnType<typeof report>>
  let finish!: (value: Report) => void
  invoke.mockImplementationOnce(report).mockReturnValueOnce(new Promise<Report>((resolve) => { finish = resolve }))
  const first = render(<TokenSpeedView providers={claudeOnly} />)
  await screen.findByRole("region", { name: "Claude" })
  fireEvent.click(screen.getByRole("button", { name: "Refresh Token Speed" }))
  expect(screen.getByRole("button", { name: "Reading Local Timing" })).toBeDisabled()
  first.unmount()
  render(<TokenSpeedView providers={claudeOnly} />)
  expect(screen.getByRole("button", { name: "Reading Local Timing" })).toBeDisabled()
  await act(async () => {
    const fresh = await report("scan_generation_speed", { window: { nowMs: Date.now() } })
    finish({ ...fresh, claude: { ...fresh.claude, points: [], pointModels: [] } })
  })
  expect(screen.getByText("No Timed Responses")).toBeInTheDocument()
  expect(screen.getByRole("button", { name: "Refresh Token Speed" })).toBeEnabled()
  expect(invoke).toHaveBeenCalledTimes(2)
})

it("ignores unsupported provider IDs named after inherited object members", async () => {
  invoke.mockImplementation(report)
  render(<TokenSpeedView providers={[{ baseProviderId: "constructor" }, { baseProviderId: "toString" }, { baseProviderId: "__proto__" }, { baseProviderId: "claude" }]} />)
  await screen.findByRole("region", { name: "Claude" })
  expect(invoke).toHaveBeenCalledExactlyOnceWith("scan_generation_speed", expect.objectContaining({ sources: ["claude"] }))
})
