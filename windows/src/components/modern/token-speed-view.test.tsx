import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { beforeEach, expect, it, vi } from "vitest"

const { invoke, saveView } = vi.hoisted(() => ({ invoke: vi.fn(), saveView: vi.fn(async () => {}) }))
vi.mock("@tauri-apps/api/core", () => ({ invoke }))
vi.mock("@/lib/settings", async (original) => ({
  ...(await original<typeof import("@/lib/settings")>()),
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
const providers = ["claude", "codex", "cursor", "freebuff"].map((baseProviderId) => ({ baseProviderId }))
const figures = () => [...document.querySelectorAll("[data-figure]")].map((node) => node.textContent)

beforeEach(() => {
  invoke.mockReset()
  saveView.mockClear()
  useGenerationSpeedStore.setState({
    report: null, scannedAt: null, scannedSources: "", scannedDays: 0, loading: false, failed: false, focus: "speed", period: "Today",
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

it("shows grouped custom TPS and Pi from the same scan", async () => {
  invoke.mockImplementation(async (command, args) => ({
    ...await report(command, args),
    pi: { ...empty, points: [[args.window.nowMs, 2000, 80, 0, 2000]], pointModels: ["pi-model"] },
    customProviders: [{
      provider: { id: "proxy", name: "Local Proxy", subscriptions: ["personal", "team"] },
      reading: { ...empty, points: [[args.window.nowMs, 1000, 160, 0, 1000]], pointModels: ["remote/model"] },
      subscriptionReadings: {
        team: { ...empty, points: [[args.window.nowMs, 1000, 80, 0, 1000]], pointModels: ["team/served-model"] },
        personal: empty,
      },
    }],
  }))
  render(<TokenSpeedView providers={[]} />)
  const custom = await screen.findByRole("region", { name: "Local Proxy" })
  expect(within(custom).getByText("160")).toBeInTheDocument()
  expect(within(custom).getByText("tok/s")).toBeInTheDocument()
  expect(within(screen.getByRole("region", { name: "Pi" })).getByText("tok/s incl. wait")).toBeInTheDocument()
  const selector = within(custom).getByRole("combobox", { name: "Local Proxy Subscription" })
  expect(within(selector).queryByText("team")).toBeNull()
  fireEvent.change(selector, { target: { value: "team" } })
  expect(within(custom).getByText("80.0")).toBeInTheDocument()
  expect(within(custom).getByText("served-model")).toBeInTheDocument()
  fireEvent.change(selector, { target: { value: "personal" } })
  expect(screen.getByText("No Timed Responses in This Period")).toBeInTheDocument()
  expect(invoke).toHaveBeenCalledTimes(1)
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
