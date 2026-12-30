import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { beforeEach, expect, it, vi } from "vitest"

const { invoke, readView, writeView } = vi.hoisted(() => ({
  invoke: vi.fn(),
  readView: vi.fn(),
  writeView: vi.fn(),
}))
vi.mock("@tauri-apps/api/core", () => ({ invoke, isTauri: () => false }))
vi.mock("@tauri-apps/plugin-store", () => ({
  LazyStore: class {
    async get(key: string) { return key === "tokenSpeedView" ? readView() : undefined }
    async set(key: string, value: unknown) { if (key === "tokenSpeedView") writeView(value) }
    async save() {}
  },
}))
vi.mock("@/lib/settings", async (original) => ({
  ...(await original<typeof import("@/lib/settings")>()),
  loadLocalModelNames: async () => [],
  saveLocalModelNames: async (source: string, model: string, name: string | null) => name ? [{ source, model, name }] : [],
}))

import { TokenSpeedView } from "@/components/modern/token-speed-view"
import { useGenerationSpeedStore } from "@/stores/generation-speed-store"
import { DEFAULT_TOKEN_SPEED_VIEW, loadTokenSpeedView, resetAllUserPreferences } from "@/lib/settings"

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
    cursor: empty, devin: empty, factory: empty,
  }
}
const providers = ["Claude", "Codex", "Cursor", "Freebuff"].map((name) => ({ baseProviderId: name.toLowerCase(), name }))
const figures = () => [...document.querySelectorAll("[data-figure]")].map((node) => node.textContent)

beforeEach(() => {
  invoke.mockReset()
  let stored: unknown = { focus: "speed", period: "Today" }
  readView.mockReset().mockImplementation(async () => stored)
  writeView.mockReset().mockImplementation((view) => { stored = view })
  useGenerationSpeedStore.setState({
    report: null, scannedAt: null, scannedSources: "", scannedDays: 0, loading: false, failed: false, focus: "speed", period: "Today", modelLimit: null,
  })
})

it("shows one model at a time and switches when another is clicked", async () => {
  invoke.mockImplementation(report)
  render(<TokenSpeedView providers={providers} />)
  const card = await screen.findByRole("region", { name: "Claude" })
  expect(invoke).toHaveBeenCalledWith("scan_generation_speed", expect.objectContaining({ sources: ["claude", "codex", "cursor", "freebuff", "pi"] }))
  expect(figures()).toEqual(["200tok/s est.", "1.0savg response"])

  fireEvent.click(within(card).getByRole("button", { name: /haiku/ }))
  expect(figures()).toEqual(["40.0tok/s incl. wait", "2.0savg response"])
  expect(within(card).getByRole("button", { name: /haiku/ })).toHaveAttribute("aria-pressed", "true")

  fireEvent.click(within(card).getByRole("button", { name: /Swap Focus to Response Time/ }))
  expect(figures()).toEqual(["2.0savg response", "40.0tok/s incl. wait"])
  await waitFor(() => expect(writeView).toHaveBeenCalledWith({ focus: "responseTime", period: "Today" }))

})

it("mounts providers without timed responses only while their disclosure is open", async () => {
  invoke.mockImplementation(report)
  render(<TokenSpeedView providers={[...providers, { baseProviderId: "copilot", name: "Copilot" }]} />)
  await screen.findByRole("region", { name: "Claude" })
  const other = screen.getByRole("button", { name: "Other Providers" })
  expect(other).toHaveAttribute("aria-expanded", "false")
  expect(screen.queryByText("Freebuff")).not.toBeInTheDocument()
  expect(screen.queryByText("Copilot")).not.toBeInTheDocument()
  expect(screen.queryByText("Couldn’t Read Timing")).not.toBeInTheDocument()
  fireEvent.click(other)
  expect(other).toHaveAttribute("aria-expanded", "true")
  expect(screen.getByText("Couldn’t Read Timing")).toBeInTheDocument()
  expect(screen.getByText("Freebuff").parentElement).toHaveTextContent("No Timed Responses")
  expect(screen.getByText("Grok Build").parentElement).toHaveTextContent("No Timed Responses")
  expect(screen.getByText("Copilot").parentElement).toHaveTextContent("Timing Unavailable")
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
  expect(useGenerationSpeedStore.getState().scannedSources).toBe("claude,pi")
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

it("lets a user inspect, change and restore a model name without rescanning or merging its readings", async () => {
  invoke.mockImplementation(report)
  render(<TokenSpeedView providers={providers} />)
  const card = within(await screen.findByRole("region", { name: "Claude" }))
  const rename = () => fireEvent.click(card.getByRole("button", { name: "Edit Model Name" }))
  rename()
  expect(card.getByText("Recorded Model ID")).toBeInTheDocument()
  const input = card.getByRole("textbox", { name: "Display Name" })
  expect(input).toHaveValue("opus")
  fireEvent.change(input, { target: { value: "   " } })
  expect(card.getByRole("button", { name: "Save" })).toBeDisabled()
  fireEvent.change(input, { target: { value: "  My Fast Model  " } })
  fireEvent.click(card.getByRole("button", { name: "Save" }))
  await waitFor(() => expect(card.getAllByText("My Fast Model")).toHaveLength(2))
  expect(figures()).toEqual(["200tok/s est.", "1.0savg response"])
  expect(card.getByRole("button", { name: /haiku/ })).toBeInTheDocument()
  rename()
  fireEvent.click(card.getByRole("button", { name: "Use Default" }))
  await waitFor(() => expect(card.getAllByText("opus")).toHaveLength(2))
  expect(invoke).toHaveBeenCalledTimes(1)
})

it("merges an explicit click while an older hydration is delayed", async () => {
  let finish!: (view: unknown) => void
  readView.mockReturnValueOnce(new Promise((resolve) => { finish = resolve }))
  readView.mockResolvedValue({ focus: "speed", period: "30 Days" })
  invoke.mockImplementation(report)
  render(<TokenSpeedView providers={providers} />)
  await screen.findByRole("region", { name: "Claude" })
  fireEvent.click(screen.getByRole("button", { name: /Swap Focus to Response Time/ }))
  await waitFor(() => expect(writeView).toHaveBeenCalledWith({ focus: "responseTime", period: "30 Days" }))
  await act(async () => finish({ focus: "speed", period: "30 Days" }))
  expect(useGenerationSpeedStore.getState()).toMatchObject({ focus: "responseTime", period: "30 Days" })
})


it("orders Reset All after an earlier preference edit even when its disk read is delayed", async () => {
  invoke.mockImplementation(report)
  const first = render(<TokenSpeedView providers={providers} />)
  await screen.findByRole("region", { name: "Claude" })
  let finish!: (view: unknown) => void
  readView.mockReturnValueOnce(new Promise((resolve) => { finish = resolve }))
  fireEvent.click(screen.getByRole("button", { name: /Swap Focus to Response Time/ }))
  await waitFor(() => expect(readView).toHaveBeenCalledTimes(2))
  first.unmount()
  const reset = resetAllUserPreferences()
  await act(async () => { finish({ focus: "speed", period: "Today" }); await reset })
  expect(writeView).toHaveBeenLastCalledWith(DEFAULT_TOKEN_SPEED_VIEW)
  render(<TokenSpeedView providers={providers} />)
  await waitFor(() => expect(useGenerationSpeedStore.getState()).toMatchObject(DEFAULT_TOKEN_SPEED_VIEW))
  await expect(loadTokenSpeedView()).resolves.toEqual(DEFAULT_TOKEN_SPEED_VIEW)
})


it("serializes two explicit field edits without restoring a stale preference pair", async () => {
  invoke.mockImplementation(report)
  render(<TokenSpeedView providers={providers} />)
  await screen.findByRole("region", { name: "Claude" })
  let finish!: (view: unknown) => void
  readView.mockReturnValueOnce(new Promise((resolve) => { finish = resolve }))
  fireEvent.click(screen.getByRole("button", { name: /Swap Focus to Response Time/ }))
  fireEvent.click(screen.getByRole("button", { name: "30 Days" }))
  await act(async () => finish({ focus: "speed", period: "Today" }))
  await waitFor(() => expect(writeView).toHaveBeenLastCalledWith({ focus: "responseTime", period: "30 Days" }))
  expect(useGenerationSpeedStore.getState()).toMatchObject({ focus: "responseTime", period: "30 Days" })
})

it("ignores unsupported provider IDs named after inherited object members", async () => {
  invoke.mockImplementation(report)
  render(<TokenSpeedView providers={[{ baseProviderId: "constructor" }, { baseProviderId: "toString" }, { baseProviderId: "__proto__" }, { baseProviderId: "claude" }]} />)
  await screen.findByRole("region", { name: "Claude" })
  expect(invoke).toHaveBeenCalledExactlyOnceWith("scan_generation_speed", expect.objectContaining({ sources: ["claude", "pi"] }))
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
})

it("scans once for a longer saved period and shares a scan already running", async () => {
  readView.mockResolvedValue({ focus: "speed", period: "60 Days" })
  invoke.mockImplementation(report)
  render(<TokenSpeedView providers={providers} />)
  await screen.findByRole("region", { name: "Claude" })
  expect(invoke).toHaveBeenCalledTimes(1)
  expect(useGenerationSpeedStore.getState().scannedDays).toBe(60)

  invoke.mockClear()
  const { load } = useGenerationSpeedStore.getState()
  await act(async () => { await Promise.all([load(["claude"], false, 90), load(["claude"], false, 30)]) })
  expect(invoke).toHaveBeenCalledTimes(1)
})
