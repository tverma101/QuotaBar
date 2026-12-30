import { act, renderHook } from "@testing-library/react"
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest"
import type { UpdateStatus } from "@/hooks/use-app-update"

const { isVisible, invoke, claimAutoUpdate, releaseAutoUpdate, loadAlwaysUpdate, listenMock, listeners } = vi.hoisted(() => {
  const listeners = new Map<string, Set<() => void>>()
  const listenMock = vi.fn(async (event: string, cb: () => void) => {
    let set = listeners.get(event)
    if (!set) {
      set = new Set()
      listeners.set(event, set)
    }
    set.add(cb)
    return () => {
      set?.delete(cb)
    }
  })
  return {
    isVisible: vi.fn(),
    invoke: vi.fn(),
    claimAutoUpdate: vi.fn(),
    releaseAutoUpdate: vi.fn(async () => {}),
    loadAlwaysUpdate: vi.fn(),
    listenMock,
    listeners,
  }
})
vi.mock("@tauri-apps/api/core", () => ({ isTauri: () => true, invoke }))
vi.mock("@tauri-apps/api/event", () => ({ listen: listenMock }))
vi.mock("@tauri-apps/api/window", () => ({ getCurrentWindow: () => ({ isVisible }) }))
vi.mock("@/lib/settings", () => ({ claimAutoUpdate, releaseAutoUpdate, loadAlwaysUpdate, saveAlwaysUpdate: vi.fn() }))

import { useAlwaysUpdate } from "@/hooks/use-always-update"
import { useAlwaysUpdateStore } from "@/stores/always-update-store"

const ready: UpdateStatus = { status: "ready", version: "1.2.0" }

async function start(status: UpdateStatus = ready, outcome = "installed") {
  const install = vi.fn().mockResolvedValue(outcome)
  const view = renderHook((current: UpdateStatus) => useAlwaysUpdate(current, install, true), { initialProps: status })
  await act(() => vi.advanceTimersByTimeAsync(0))
  return { install, view }
}

describe("useAlwaysUpdate", () => {
  beforeEach(() => {
    vi.useFakeTimers()
    listeners.clear()
    listenMock.mockClear()
    releaseAutoUpdate.mockClear()
    useAlwaysUpdateStore.setState({ alwaysUpdate: null })
    loadAlwaysUpdate.mockReset().mockResolvedValue(true)
    claimAutoUpdate.mockReset().mockResolvedValue(true)
    isVisible.mockReset().mockResolvedValue(false)
    invoke.mockReset().mockResolvedValue(false)
  })
  afterEach(() => vi.useRealTimers())

  it("installs a ready update once while the window is closed", async () => {
    const { install } = await start()
    await act(() => vi.advanceTimersByTimeAsync(180_000))
    expect(claimAutoUpdate).toHaveBeenCalledWith("1.2.0")
    expect(install).toHaveBeenCalledTimes(1)
  })

  it("waits for an open window to close", async () => {
    isVisible.mockResolvedValue(true)
    const { install } = await start()
    await act(() => vi.advanceTimersByTimeAsync(120_000))
    expect(install).not.toHaveBeenCalled()
    isVisible.mockResolvedValue(false)
    await act(() => vi.advanceTimersByTimeAsync(60_000))
    expect(install).toHaveBeenCalledTimes(1)
  })

  it("waits for Codex browser sign-in to finish after the panel has hidden", async () => {
    invoke.mockResolvedValue(true)
    const { install } = await start()
    await act(() => vi.advanceTimersByTimeAsync(120_000))
    expect(invoke).toHaveBeenCalledWith("is_codex_sign_in_active")
    expect(claimAutoUpdate).not.toHaveBeenCalled()
    expect(install).not.toHaveBeenCalled()

    invoke.mockResolvedValue(false)
    await act(() => vi.advanceTimersByTimeAsync(60_000))
    expect(install).toHaveBeenCalledExactlyOnceWith("1.2.0")
  })

  it("installs immediately when panel:did-hide fires instead of waiting for the 60s timer", async () => {
    isVisible.mockResolvedValue(true)
    const { install } = await start()
    expect(install).not.toHaveBeenCalled()

    isVisible.mockResolvedValue(false)
    await act(async () => {
      for (const cb of listeners.get("panel:did-hide") ?? []) cb()
      await Promise.resolve()
    })
    expect(claimAutoUpdate).toHaveBeenCalledWith("1.2.0")
    expect(install).toHaveBeenCalledTimes(1)
  })

  it("retries after a transient claimAutoUpdate failure instead of permanently latching", async () => {
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {})
    claimAutoUpdate.mockRejectedValueOnce(new Error("store busy")).mockResolvedValueOnce(true)
    const { install } = await start()
    expect(install).not.toHaveBeenCalled()

    await act(() => vi.advanceTimersByTimeAsync(60_000))
    expect(claimAutoUpdate).toHaveBeenCalledTimes(2)
    expect(install).toHaveBeenCalledTimes(1)
    errorSpy.mockRestore()
  })

  it("does nothing unless the user chose it", async () => {
    loadAlwaysUpdate.mockResolvedValue(false)
    const { install } = await start()
    expect(install).not.toHaveBeenCalled()
  })

  it("forgets the hidden launch when its install fails", async () => {
    const { install } = await start(ready, "failed")
    expect(install).toHaveBeenCalledExactlyOnceWith("1.2.0")
    expect(releaseAutoUpdate).toHaveBeenCalledExactlyOnceWith("1.2.0", true)
  })

  it("does not repeat a version that was already tried", async () => {
    claimAutoUpdate.mockResolvedValue(false)
    const { install } = await start()
    await act(() => vi.advanceTimersByTimeAsync(180_000))
    expect(install).not.toHaveBeenCalled()
    expect(claimAutoUpdate).toHaveBeenCalledTimes(1)
  })
  it("rechecks visibility after saving the claim and retries after another hide", async () => {
    isVisible.mockResolvedValueOnce(false).mockResolvedValue(true)
    const { install } = await start()
    expect(install).not.toHaveBeenCalled()
    expect(releaseAutoUpdate).toHaveBeenCalledExactlyOnceWith("1.2.0", false)
    isVisible.mockResolvedValue(false)
    await act(async () => {
      for (const cb of listeners.get("panel:did-hide") ?? []) { cb(); cb() }
    })
    expect(install).toHaveBeenCalledExactlyOnceWith("1.2.0")
    expect(claimAutoUpdate).toHaveBeenCalledTimes(2)
  })

  it("cancels a saved claim when the preference changes during a write", async () => {
    let finish!: (success: boolean) => void
    claimAutoUpdate.mockImplementationOnce(() => new Promise<boolean>((resolve) => { finish = resolve }))
    const { install } = await start()
    await act(async () => {
      useAlwaysUpdateStore.setState({ alwaysUpdate: false })
      finish(true)
    })
    expect(install).not.toHaveBeenCalled()
    expect(releaseAutoUpdate).toHaveBeenCalledExactlyOnceWith("1.2.0", false)
  })

  it("finishes releasing a stale claim before installing a new offer", async () => {
    let finish!: (success: boolean) => void
    claimAutoUpdate.mockImplementationOnce(() => new Promise<boolean>((resolve) => { finish = resolve }))
    const { install, view } = await start()
    view.rerender({ status: "ready", version: "1.3.0" })
    await act(async () => { finish(true) })
    expect(releaseAutoUpdate).toHaveBeenCalledExactlyOnceWith("1.2.0", false)
    expect(install).toHaveBeenCalledExactlyOnceWith("1.3.0")
    expect(releaseAutoUpdate.mock.invocationCallOrder[0]).toBeLessThan(install.mock.invocationCallOrder[0])
  })

  it("does not start or subscribe outside the supported Windows shell", async () => {
    const install = vi.fn()
    renderHook(() => useAlwaysUpdate(ready, install, false))
    await act(() => vi.advanceTimersByTimeAsync(60_000))
    expect(install).not.toHaveBeenCalled()
    expect(loadAlwaysUpdate).not.toHaveBeenCalled()
    expect(listenMock).not.toHaveBeenCalled()
  })

  it("shares the preference read and keeps a later saved choice", async () => {
    let finish!: (choice: boolean) => void
    loadAlwaysUpdate.mockImplementation(() => new Promise<boolean>((resolve) => { finish = resolve }))
    const store = useAlwaysUpdateStore.getState()
    const a = store.load()
    const b = store.load()
    expect(loadAlwaysUpdate).toHaveBeenCalledTimes(1)
    await store.save(false)
    finish(true)
    await Promise.all([a, b])
    expect(useAlwaysUpdateStore.getState().alwaysUpdate).toBe(false)
  })

})
