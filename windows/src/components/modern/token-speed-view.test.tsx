import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { beforeEach, expect, it, vi } from "vitest"

const { invoke, saveView } = vi.hoisted(() => ({ invoke: vi.fn(), saveView: vi.fn(async () => {}) }))
vi.mock("@tauri-apps/api/core", () => ({ invoke }))
vi.mock("@/lib/settings", () => ({
  DEFAULT_TOKEN_SPEED_MODEL_LIMIT: 3,
  loadTokenSpeedModelLimit: async () => 3,
  saveTokenSpeedModelLimit: async () => {},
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
    report: null, scannedAt: null, scannedSources: "", loading: false, failed: false, focus: "speed", period: "Today", modelLimit: null,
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

it("updates model row counts without remounting the screen or rescanning timing", async () => {
  invoke.mockImplementation(async (_command, { window }) => {
    const pointModels = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot"]
    return {
      claude: {
        ...empty,
        pointModels,
        points: pointModels.map((_, index) => [window.nowMs, 2000, 100, index, 2000]),
      },
    }
  })
  const claude = { baseProviderId: "claude", name: "Claude" }
  render(<TokenSpeedView providers={[claude]} />)
  const card = await screen.findByRole("region", { name: "Claude" })
  expect(within(card).getAllByRole("button", { pressed: false })).toHaveLength(2)
  expect(within(card).queryByRole("button", { name: /echo/ })).toBeNull()

  await act(() => useGenerationSpeedStore.getState().setModelLimit(5))
  expect(within(card).getByRole("button", { name: /echo/ })).toBeVisible()
  expect(within(card).queryByRole("button", { name: /foxtrot/ })).toBeNull()
  expect(invoke).toHaveBeenCalledTimes(1)
})
