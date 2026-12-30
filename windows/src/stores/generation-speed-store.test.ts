import { beforeEach, expect, it, vi } from "vitest"
import type { SpeedReport, SpeedSource } from "@/lib/generation-speed"
import type { TokenSpeedView } from "@/lib/settings"
import { useGenerationSpeedStore } from "./generation-speed-store"

const { invoke, loadView, loadLimit, saveView, saveLimit } = vi.hoisted(() => ({
  invoke: vi.fn(),
  loadView: vi.fn(),
  loadLimit: vi.fn(),
  saveView: vi.fn(),
  saveLimit: vi.fn(),
}))
vi.mock("@tauri-apps/api/core", () => ({ invoke }))
vi.mock("@/lib/settings", () => ({
  loadTokenSpeedView: loadView,
  loadTokenSpeedModelLimit: loadLimit,
  saveTokenSpeedView: saveView,
  saveTokenSpeedModelLimit: saveLimit,
}))

function deferred<T>() {
  let resolve!: (value: T) => void
  const result = new Promise<T>((finish) => { resolve = finish })
  return { result, resolve }
}

const state = useGenerationSpeedStore.getState
const emptyReading = { issue: null, points: [], pointModels: [] }
const report = Object.fromEntries(
  ["claude", "codex", "antigravity", "freebuff", "muse", "opencode", "zcode"].map((source) => [source, emptyReading]),
) as SpeedReport

beforeEach(() => {
  vi.resetAllMocks()
  saveView.mockResolvedValue(undefined)
  saveLimit.mockResolvedValue(undefined)
  useGenerationSpeedStore.setState({
    report: null, scannedAt: null, scannedSources: "", loading: false, failed: false,
    focus: "speed", period: "7 Days", modelLimit: null,
  })
})

it("coalesces 64 concurrent opens and refreshes for the same set of sources", async () => {
  const scan = deferred<SpeedReport>()
  invoke.mockReturnValue(scan.result)
  const requests = Array.from({ length: 64 }, (_, index) =>
    state().load(index % 2 ? ["claude", "codex"] : ["codex", "claude", "codex"], index % 4 === 0))
  await Promise.resolve()
  expect(invoke).toHaveBeenCalledTimes(1)
  expect(invoke).toHaveBeenCalledWith("scan_generation_speed", expect.objectContaining({ sources: ["codex", "claude"] }))
  scan.resolve(report)
  await Promise.all(requests)
  expect(state()).toMatchObject({ report, loading: false, scannedSources: "claude,codex" })
})

it("runs one scan at a time and skips superseded source changes", async () => {
  const first = deferred<SpeedReport>()
  const last = deferred<SpeedReport>()
  invoke.mockReturnValueOnce(first.result).mockReturnValueOnce(last.result)
  const running = state().load(["claude"])
  await Promise.resolve()

  const changes: SpeedSource[] = ["muse", "zcode", "freebuff", "codex"]
  const queued = changes.map((source) => state().load([source]))
  expect(invoke).toHaveBeenCalledTimes(1)
  first.resolve(report)
  await Promise.resolve()
  expect(invoke).toHaveBeenCalledTimes(2)
  expect(invoke).toHaveBeenLastCalledWith("scan_generation_speed", expect.objectContaining({ sources: ["codex"] }))
  expect(state().report).toBeNull()
  last.resolve(report)
  await Promise.all([running, ...queued])
  expect(state()).toMatchObject({ report, loading: false, scannedSources: "codex" })
})

it("preserves edits made while restoring the saved focus and period", async () => {
  const stored = deferred<TokenSpeedView>()
  loadView.mockReturnValue(stored.result)
  loadLimit.mockResolvedValue(3)
  saveView.mockImplementation(async (changes) => ({ focus: "responseTime", period: "30 Days", ...changes }))
  const opening = state().restoreView()
  const reopening = state().restoreView()
  state().setPeriod("Today")
  stored.resolve({ focus: "responseTime", period: "30 Days" })
  await Promise.all([opening, reopening])
  expect(loadView).toHaveBeenCalledTimes(1)
  expect(state()).toMatchObject({ focus: "responseTime", period: "Today" })
  expect(saveView).toHaveBeenCalledExactlyOnceWith({ period: "Today" })
})

it("preserves a CLI model limit written while an older value is loading", async () => {
  const stored = deferred<number>()
  loadLimit.mockReturnValue(stored.result)
  loadView.mockResolvedValue({ focus: "speed", period: "Today" })
  const opening = state().restoreView()
  await state().setModelLimit(10)
  stored.resolve(3)
  await opening
  expect(state().modelLimit).toBe(10)
})
