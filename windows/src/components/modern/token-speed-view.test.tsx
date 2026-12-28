import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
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
    antigravity: empty, freebuff: empty, muse: empty, opencode: empty, pi: empty, zcode: empty,
  }
}
const providers = ["Claude", "Codex", "Cursor", "Freebuff"].map((name) => ({ baseProviderId: name.toLowerCase(), name }))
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
  expect(invoke).toHaveBeenCalledWith("scan_generation_speed", expect.objectContaining({ sources: ["claude", "codex", "freebuff", "pi"] }))
  expect(figures()).toEqual(["200tok/s est.", "1.0savg response"])

  fireEvent.click(within(card).getByRole("button", { name: /haiku/ }))
  expect(figures()).toEqual(["40.0tok/s incl. wait", "2.0savg response"])
  expect(within(card).getByRole("button", { name: /haiku/ })).toHaveAttribute("aria-pressed", "true")

  fireEvent.click(within(card).getByRole("button", { name: /Swap Focus to Response Time/ }))
  expect(figures()).toEqual(["2.0savg response", "40.0tok/s incl. wait"])
  expect(saveView).toHaveBeenCalledWith({ focus: "responseTime", period: "Today" })

})

it("mounts providers without timed responses only while their disclosure is open", async () => {
  invoke.mockImplementation(report)
  render(<TokenSpeedView providers={providers} />)
  await screen.findByRole("region", { name: "Claude" })
  const other = screen.getByRole("button", { name: "Other Providers" })
  expect(other).toHaveAttribute("aria-expanded", "false")
  expect(screen.queryByText("Freebuff")).not.toBeInTheDocument()
  expect(screen.queryByText("Cursor")).not.toBeInTheDocument()
  expect(screen.queryByText("Couldn’t Read Timing")).not.toBeInTheDocument()
  fireEvent.click(other)
  expect(other).toHaveAttribute("aria-expanded", "true")
  expect(screen.getByText("Couldn’t Read Timing")).toBeInTheDocument()
  expect(screen.getByText("Freebuff").parentElement).toHaveTextContent("No Timed Responses")
  expect(screen.getByText("Cursor").parentElement).toHaveTextContent("Timing Unavailable")
  expect(screen.queryByText("Pi")).toBeNull()
  fireEvent.click(other)
  expect(screen.queryByText("Freebuff")).not.toBeInTheDocument()
  expect(invoke).toHaveBeenCalledTimes(1)
})

it("shows Pi with timing even though it has no dashboard provider", async () => {
  invoke.mockImplementation(async (_command, args) => ({
    ...(await report(_command, args)),
    pi: { ...empty, points: [[args.window.nowMs, 2000, 60, 0, 2000]], pointModels: ["model"] },
  }))
  render(<TokenSpeedView providers={[]} />)
  const card = await screen.findByRole("region", { name: "Pi" })
  expect(within(card).getByText("tok/s incl. wait")).toBeInTheDocument()
  expect(invoke).toHaveBeenCalledWith("scan_generation_speed", expect.objectContaining({ sources: ["pi"] }))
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
