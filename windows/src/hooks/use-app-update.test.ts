import { renderHook, act } from "@testing-library/react"
import { describe, expect, it, vi, beforeEach, afterAll } from "vitest"

const { checkMock, relaunchMock, listenMock, listeners } = vi.hoisted(() => {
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
    checkMock: vi.fn(),
    relaunchMock: vi.fn(),
    listenMock,
    listeners,
  }
})

vi.mock("@tauri-apps/api/event", () => ({
  listen: listenMock,
}))

vi.mock("@tauri-apps/plugin-updater", () => ({
  check: checkMock,
}))

vi.mock("@tauri-apps/plugin-process", () => ({
  relaunch: relaunchMock,
}))

import { useAppUpdate } from "@/hooks/use-app-update"

declare global {
  // eslint-disable-next-line no-var
  var isTauri: boolean | undefined
}

describe("useAppUpdate", () => {
  const originalIsTauri = globalThis.isTauri

  beforeEach(() => {
    checkMock.mockReset()
    relaunchMock.mockReset()
    listeners.clear()
    listenMock.mockClear()
    // `@tauri-apps/api/core` considers `globalThis.isTauri` the runtime flag.
    globalThis.isTauri = true
  })

  afterAll(() => {
    if (originalIsTauri === undefined) {
      delete globalThis.isTauri
    } else {
      globalThis.isTauri = originalIsTauri
    }
  })

  it("does not check or subscribe on unsupported Tauri platforms", async () => {
    const { result } = renderHook(() => useAppUpdate(false))
    await act(() => result.current.checkForUpdates())
    expect(result.current.updateStatus.status).toBe("idle")
    expect(checkMock).not.toHaveBeenCalled()
    expect(listenMock).not.toHaveBeenCalled()
  })

  it("will not install a different version under a stale automatic claim", async () => {
    const install = vi.fn()
    checkMock.mockResolvedValue({ version: "1.4.0", download: vi.fn(), install, close: vi.fn() })
    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    expect(await result.current.installVersion("1.2.0")).toBe("skipped")
    expect(install).not.toHaveBeenCalled()
    expect(result.current.updateStatus).toEqual({ status: "ready", version: "1.4.0" })
  })

  it("starts checking on mount", async () => {
    checkMock.mockReturnValue(new Promise(() => {})) // never resolves
    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    expect(result.current.updateStatus).toEqual({ status: "checking" })
  })

  it("releases a wake listener that was still registering when the panel unmounted", async () => {
    let finish!: (unlisten: () => void) => void
    const unlisten = vi.fn()
    listenMock.mockImplementationOnce(() => new Promise((resolve) => { finish = resolve }))
    checkMock.mockResolvedValue(null)
    const { unmount } = renderHook(() => useAppUpdate(true))
    unmount()
    await act(async () => { finish(unlisten) })
    expect(unlisten).toHaveBeenCalledOnce()
  })

  it("bounds the feed check separately from the larger installer download", async () => {
    const download = vi.fn()
    checkMock.mockResolvedValue({ version: "1.2.3", download, close: vi.fn() })
    renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    expect(checkMock).toHaveBeenCalledWith({ timeout: 30_000 })
    expect(download).toHaveBeenCalledWith(expect.any(Function), { timeout: 300_000 })
  })

  it("stays idle when not running in Tauri", async () => {
    globalThis.isTauri = false

    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())

    expect(checkMock).not.toHaveBeenCalled()
    expect(result.current.updateStatus).toEqual({ status: "idle" })
  })

  it("ignores a manual re-check while a check is already in flight", async () => {
    let resolveCheck: ((value: null) => void) | undefined
    checkMock.mockReturnValue(new Promise<null>((resolve) => { resolveCheck = resolve }))

    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    expect(result.current.updateStatus).toEqual({ status: "checking" })

    await act(() => result.current.checkForUpdates())
    expect(checkMock).toHaveBeenCalledTimes(1)

    resolveCheck?.(null)
    await act(() => Promise.resolve())
  })

  it("clears a pending up-to-date timeout on re-check", async () => {
    vi.useFakeTimers()
    const clearTimeoutSpy = vi.spyOn(window, "clearTimeout")

    // First check: no update -> schedules up-to-date timeout.
    checkMock.mockResolvedValueOnce(null)
    // Second check: hang so we can observe "checking".
    let resolveSecond: ((value: null) => void) | undefined
    checkMock.mockReturnValueOnce(new Promise<null>((resolve) => { resolveSecond = resolve }))

    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    await act(() => Promise.resolve())
    expect(result.current.updateStatus).toEqual({ status: "up-to-date" })

    act(() => { void result.current.checkForUpdates() })
    await act(() => Promise.resolve())
    expect(clearTimeoutSpy).toHaveBeenCalled()
    expect(result.current.updateStatus).toEqual({ status: "checking" })

    // Cleanup: resolve second check so the hook can settle.
    resolveSecond?.(null)
    await act(() => Promise.resolve())

    clearTimeoutSpy.mockRestore()
    vi.useRealTimers()
  })

  it("auto-downloads when update is available and transitions to ready", async () => {
    const downloadMock = vi.fn(async (onEvent: (event: any) => void) => {
      onEvent({ event: "Started", data: { contentLength: 1000 } })
      onEvent({ event: "Progress", data: { chunkLength: 500 } })
      onEvent({ event: "Progress", data: { chunkLength: 500 } })
      onEvent({ event: "Finished", data: {} })
    })
    checkMock.mockResolvedValue({ version: "1.0.0", download: downloadMock, install: vi.fn(), close: vi.fn(async () => {}) })

    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    await act(() => Promise.resolve()) // extra tick for download to complete

    expect(downloadMock).toHaveBeenCalled()
    expect(result.current.updateStatus).toEqual({ status: "ready", version: "1.0.0" })
  })

  it("re-checks when ready so a resolved channel can clear the banner", async () => {
    const downloadMock = vi.fn(async (onEvent: (event: any) => void) => {
      onEvent({ event: "Finished", data: {} })
    })
    checkMock.mockResolvedValue({ version: "1.0.0", download: downloadMock, install: vi.fn(), close: vi.fn(async () => {}) })

    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    await act(() => Promise.resolve())
    expect(result.current.updateStatus.status).toBe("ready")

    checkMock.mockClear()
    checkMock.mockResolvedValue(null)
    await act(() => result.current.checkForUpdates())
    expect(checkMock).toHaveBeenCalled()
    expect(result.current.updateStatus.status).toBe("up-to-date")
  })

  it("installs from the downloaded handle after the same version is offered again", async () => {
    const downloaded = { version: "1.0.0", download: vi.fn(), install: vi.fn(), close: vi.fn(async () => {}) }
    const duplicate = { version: "1.0.0", download: vi.fn(), install: vi.fn(), close: vi.fn(async () => {}) }
    checkMock.mockResolvedValueOnce(downloaded).mockResolvedValueOnce(duplicate)

    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    await act(() => result.current.checkForUpdates())
    expect(result.current.updateStatus).toEqual({ status: "ready", version: "1.0.0" })
    expect(duplicate.close).toHaveBeenCalledOnce()
    expect(duplicate.download).not.toHaveBeenCalled()

    await act(() => result.current.triggerInstall())
    expect(downloaded.install).toHaveBeenCalledOnce()
    expect(duplicate.install).not.toHaveBeenCalled()
    expect(relaunchMock).toHaveBeenCalledOnce()
  })

  it("keeps a downloaded update ready after a transient check failure", async () => {
    const downloaded = { version: "1.0.0", download: vi.fn(), install: vi.fn(), close: vi.fn(async () => {}) }
    checkMock.mockResolvedValueOnce(downloaded).mockRejectedValueOnce(new Error("network error"))

    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    await act(() => result.current.checkForUpdates())
    expect(result.current.updateStatus).toEqual({ status: "ready", version: "1.0.0" })

    await act(() => result.current.triggerInstall())
    expect(downloaded.install).toHaveBeenCalledOnce()
  })

  it("releases the withdrawn downloaded update and does not install it", async () => {
    const withdrawn = { version: "1.0.0", download: vi.fn(), install: vi.fn(), close: vi.fn(async () => {}) }
    checkMock.mockResolvedValueOnce(withdrawn).mockResolvedValueOnce(null)
    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    expect(result.current.updateStatus.status).toBe("ready")
    await act(() => result.current.checkForUpdates())
    expect(result.current.updateStatus.status).toBe("up-to-date")
    expect(withdrawn.close).toHaveBeenCalledOnce()
    await act(() => result.current.triggerInstall())
    expect(withdrawn.install).not.toHaveBeenCalled()
  })

  it("releases the superseded installer before downloading the next", async () => {
    const old = { version: "1.0.0", download: vi.fn(), install: vi.fn(), close: vi.fn(async () => {}) }
    const newer = { version: "1.1.0", download: vi.fn(), install: vi.fn(), close: vi.fn(async () => {}) }
    checkMock.mockResolvedValueOnce(old).mockResolvedValueOnce(newer)
    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    await act(() => result.current.checkForUpdates())
    expect(old.close).toHaveBeenCalledOnce()
    expect(old.close.mock.invocationCallOrder[0]).toBeLessThan(newer.download.mock.invocationCallOrder[0])
    expect(newer.close).not.toHaveBeenCalled()
    expect(result.current.updateStatus).toEqual({ status: "ready", version: "1.1.0" })
  })

  it("releases failed downloads instead of retaining abandoned native handles", async () => {
    const failed = { version: "1.0.0", download: vi.fn().mockRejectedValue(new Error("transfer failed")), install: vi.fn(), close: vi.fn(async () => {}) }
    checkMock.mockResolvedValue(failed)
    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    expect(result.current.updateStatus.status).toBe("error")
    expect(failed.close).toHaveBeenCalledOnce()
  })

  it("releases a check result that arrives after unmount", async () => {
    const late = { version: "1.0.0", download: vi.fn(), install: vi.fn(), close: vi.fn(async () => {}) }
    let finish!: (value: typeof late) => void
    checkMock.mockReturnValue(new Promise<typeof late>((resolve) => { finish = resolve }))
    const { unmount } = renderHook(() => useAppUpdate(true))
    unmount()
    await act(async () => { finish(late) })
    expect(late.download).not.toHaveBeenCalled()
    expect(late.close).toHaveBeenCalledOnce()
  })

  it("releases a ready installer when the hook unmounts", async () => {
    const downloaded = { version: "1.0.0", download: vi.fn(), install: vi.fn(), close: vi.fn(async () => {}) }
    checkMock.mockResolvedValue(downloaded)
    const { result, unmount } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    expect(result.current.updateStatus.status).toBe("ready")
    expect(downloaded.close).not.toHaveBeenCalled()
    unmount()
    expect(downloaded.close).toHaveBeenCalledOnce()
  })

  it("waits until a pending native download settles before closing on unmount", async () => {
    let finish!: () => void
    const downloaded = { version: "1.0.0", download: vi.fn(() => new Promise<void>((r) => { finish = r })), install: vi.fn(), close: vi.fn(async () => {}) }
    checkMock.mockResolvedValue(downloaded)
    const { result, unmount } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    expect(result.current.updateStatus.status).toBe("downloading")
    unmount()
    expect(downloaded.close).not.toHaveBeenCalled()
    await act(async () => { finish() })
    expect(downloaded.close).toHaveBeenCalledOnce()
  })

  it("does not replace an installing handle with a re-check result", async () => {
    let finishCheck!: (value: typeof newer) => void
    let finishInstall!: () => void
    const old = { version: "1.0.0", download: vi.fn(), install: vi.fn(() => new Promise<void>((r) => { finishInstall = r })), close: vi.fn(async () => {}) }
    const newer = { version: "1.1.0", download: vi.fn(), install: vi.fn(), close: vi.fn(async () => {}) }
    checkMock.mockResolvedValueOnce(old).mockReturnValueOnce(new Promise<typeof newer>((r) => { finishCheck = r }))
    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    act(() => { void result.current.checkForUpdates() })
    act(() => { void result.current.triggerInstall() })
    expect(result.current.updateStatus.status).toBe("installing")
    await act(async () => { finishCheck(newer) })
    expect(newer.download).not.toHaveBeenCalled()
    expect(newer.close).toHaveBeenCalledOnce()
    expect(old.close).not.toHaveBeenCalled()
    expect(result.current.updateStatus.status).toBe("installing")
    await act(async () => { finishInstall() })
    expect(result.current.updateStatus.status).toBe("idle")
    expect(old.close).toHaveBeenCalledOnce()
  })

  it("discards a delayed re-check even if install already finished", async () => {
    const old = { version: "1.0.0", download: vi.fn(), install: vi.fn(), close: vi.fn(async () => {}) }
    const newer = { version: "1.1.0", download: vi.fn(), install: vi.fn(), close: vi.fn(async () => {}) }
    let finishCheck!: (value: typeof newer) => void
    checkMock.mockResolvedValueOnce(old).mockReturnValueOnce(new Promise<typeof newer>((r) => { finishCheck = r }))
    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    act(() => { void result.current.checkForUpdates() })
    await act(() => result.current.triggerInstall())
    expect(result.current.updateStatus.status).toBe("idle")
    await act(async () => { finishCheck(newer) })
    expect(newer.download).not.toHaveBeenCalled()
    expect(newer.close).toHaveBeenCalledOnce()
    expect(old.close).toHaveBeenCalledOnce()
    expect(result.current.updateStatus.status).toBe("idle")
  })

  it("shows up-to-date then returns to idle when check returns null", async () => {
    vi.useFakeTimers()
    checkMock.mockResolvedValue(null)
    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    await act(() => Promise.resolve())
    expect(result.current.updateStatus).toEqual({ status: "up-to-date" })
    await act(async () => {
      vi.advanceTimersByTime(3000)
    })
    expect(result.current.updateStatus).toEqual({ status: "idle" })
    vi.useRealTimers()
  })

  it("transitions to error when check throws", async () => {
    checkMock.mockRejectedValue(new Error("network error"))
    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    await act(() => Promise.resolve())
    expect(result.current.updateStatus).toEqual({ status: "error", message: "Update check failed" })
  })

  it("reports indeterminate progress when content length is unknown", async () => {
    let resolveDownload: (() => void) | null = null
    const downloadMock = vi.fn((onEvent: (event: any) => void) => {
      onEvent({ event: "Started", data: { contentLength: null } })
      return new Promise<void>((resolve) => { resolveDownload = resolve })
    })
    checkMock.mockResolvedValue({ version: "1.0.0", download: downloadMock, install: vi.fn(), close: vi.fn(async () => {}) })

    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())

    expect(result.current.updateStatus).toEqual({ status: "downloading", progress: -1 })

    // Clean up: resolve the download
    await act(async () => { resolveDownload?.() })
  })

  it("ignores progress chunks when total content length is unknown", async () => {
    let resolveDownload: (() => void) | null = null
    const downloadMock = vi.fn((onEvent: (event: any) => void) => {
      onEvent({ event: "Started", data: { contentLength: null } })
      onEvent({ event: "Progress", data: { chunkLength: 500 } })
      return new Promise<void>((resolve) => { resolveDownload = resolve })
    })
    checkMock.mockResolvedValue({ version: "1.0.0", download: downloadMock, install: vi.fn(), close: vi.fn(async () => {}) })

    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())

    expect(result.current.updateStatus).toEqual({ status: "downloading", progress: -1 })

    await act(async () => { resolveDownload?.() })
  })

  it("transitions to error on download failure", async () => {
    const downloadMock = vi.fn().mockRejectedValue(new Error("download failed"))
    checkMock.mockResolvedValue({ version: "1.0.0", download: downloadMock, install: vi.fn(), close: vi.fn(async () => {}) })

    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    await act(() => Promise.resolve()) // extra tick for error to propagate

    expect(result.current.updateStatus).toEqual({ status: "error", message: "Download failed" })
  })

  it("installs and relaunches when ready", async () => {
    const installMock = vi.fn().mockResolvedValue(undefined)
    const downloadMock = vi.fn(async (onEvent: (event: any) => void) => {
      onEvent({ event: "Finished", data: {} })
    })
    relaunchMock.mockResolvedValue(undefined)
    checkMock.mockResolvedValue({ version: "1.0.0", download: downloadMock, install: installMock, close: vi.fn(async () => {}) })

    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    await act(() => Promise.resolve()) // wait for download to complete
    expect(result.current.updateStatus.status).toBe("ready")

    await act(() => result.current.triggerInstall())
    expect(installMock).toHaveBeenCalled()
    expect(relaunchMock).toHaveBeenCalled()
    expect(result.current.updateStatus).toEqual({ status: "idle" })
  })

  it("transitions to error on install failure", async () => {
    const installMock = vi.fn().mockRejectedValue(new Error("install failed"))
    const downloadMock = vi.fn(async (onEvent: (event: any) => void) => {
      onEvent({ event: "Finished", data: {} })
    })
    checkMock.mockResolvedValue({ version: "1.0.0", download: downloadMock, install: installMock, close: vi.fn(async () => {}) })

    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    await act(() => Promise.resolve()) // wait for download

    await act(() => result.current.triggerInstall())
    expect(result.current.updateStatus).toEqual({ status: "error", message: "Install failed" })
  })

  it("does not update state after unmount during check", async () => {
    const resolveRef: { current: ((val: any) => void) | null } = { current: null }
    checkMock.mockReturnValue(new Promise((resolve) => { resolveRef.current = resolve }))

    const { result, unmount } = renderHook(() => useAppUpdate(true))
    const statusAtUnmount = result.current.updateStatus
    unmount()
    resolveRef.current?.({ version: "1.0.0", download: vi.fn(), install: vi.fn(), close: vi.fn(async () => {}) })
    await act(() => Promise.resolve())
    expect(result.current.updateStatus).toEqual(statusAtUnmount)
  })

  it("does not update state after unmount when check rejects", async () => {
    const rejectRef: { current: ((error: unknown) => void) | null } = { current: null }
    checkMock.mockReturnValue(new Promise((_, reject) => { rejectRef.current = reject }))

    const { result, unmount } = renderHook(() => useAppUpdate(true))
    const statusAtUnmount = result.current.updateStatus
    unmount()
    rejectRef.current?.(new Error("network error"))
    await act(() => Promise.resolve())
    expect(result.current.updateStatus).toEqual(statusAtUnmount)
  })

  it("ignores download events after unmount", async () => {
    let emitEvent: ((event: any) => void) | null = null
    let resolveDownload: (() => void) | null = null
    const downloadMock = vi.fn((onEvent: (event: any) => void) => {
      emitEvent = onEvent
      return new Promise<void>((resolve) => { resolveDownload = resolve })
    })
    checkMock.mockResolvedValue({ version: "1.0.0", download: downloadMock, install: vi.fn(), close: vi.fn(async () => {}) })

    const { result, unmount } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    const statusAtUnmount = result.current.updateStatus
    unmount()

    emitEvent?.({ event: "Started", data: { contentLength: 100 } })
    emitEvent?.({ event: "Progress", data: { chunkLength: 50 } })
    emitEvent?.({ event: "Finished", data: {} })
    await act(async () => { resolveDownload?.() })

    expect(result.current.updateStatus).toEqual(statusAtUnmount)
  })

  it("does not trigger install when not in ready state", async () => {
    vi.useFakeTimers()
    checkMock.mockResolvedValue(null)
    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    await act(() => Promise.resolve())

    await act(() => result.current.triggerInstall())
    // Install ignored (we're not ready)
    expect(result.current.updateStatus).toEqual({ status: "up-to-date" })
    vi.useRealTimers()
  })

  it("does not trigger install while downloading", async () => {
    let resolveDownload: (() => void) | null = null
    const installMock = vi.fn().mockResolvedValue(undefined)
    const downloadMock = vi.fn((onEvent: (event: any) => void) => {
      onEvent({ event: "Started", data: { contentLength: 100 } })
      return new Promise<void>((resolve) => { resolveDownload = resolve })
    })
    checkMock.mockResolvedValue({ version: "1.0.0", download: downloadMock, install: installMock, close: vi.fn(async () => {}) })

    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    await act(() => Promise.resolve())
    expect(result.current.updateStatus.status).toBe("downloading")

    await act(() => result.current.triggerInstall())
    expect(installMock).not.toHaveBeenCalled()

    // Cleanup: resolve download
    await act(async () => { resolveDownload?.() })
  })

  it("prevents concurrent install attempts", async () => {
    let resolveInstall: (() => void) | null = null
    const installMock = vi.fn(() => new Promise<void>((resolve) => { resolveInstall = resolve }))
    const downloadMock = vi.fn(async (onEvent: (event: any) => void) => {
      onEvent({ event: "Finished", data: {} })
    })
    relaunchMock.mockResolvedValue(undefined)
    checkMock.mockResolvedValue({ version: "1.0.0", download: downloadMock, install: installMock, close: vi.fn(async () => {}) })

    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    await act(() => Promise.resolve()) // wait for download

    act(() => { void result.current.triggerInstall() })
    act(() => { void result.current.triggerInstall() })
    await act(() => Promise.resolve())

    expect(result.current.updateStatus).toEqual({ status: "installing" })
    expect(installMock).toHaveBeenCalledTimes(1)

    await act(async () => { resolveInstall?.() })
  })

  it("re-checks when the network comes back online after an error and on power resume", async () => {
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {})
    checkMock
      .mockRejectedValueOnce(new Error("offline at startup"))
      .mockResolvedValueOnce(null)
      .mockResolvedValueOnce({
        version: "2.0.0",
        download: vi.fn(async () => {}),
        install: vi.fn(),
        close: vi.fn(async () => {}),
      })

    const { result } = renderHook(() => useAppUpdate(true))
    await act(() => Promise.resolve())
    await act(() => Promise.resolve())
    expect(result.current.updateStatus).toEqual({ status: "error", message: "Update check failed" })

    await act(async () => {
      window.dispatchEvent(new Event("online"))
      await Promise.resolve()
      await Promise.resolve()
    })
    expect(checkMock).toHaveBeenCalledTimes(2)
    expect(result.current.updateStatus).toEqual({ status: "up-to-date" })

    await act(async () => {
      for (const cb of listeners.get("refresh:power-resume") ?? []) cb()
      await Promise.resolve()
      await Promise.resolve()
    })
    expect(checkMock).toHaveBeenCalledTimes(3)
    expect(result.current.updateStatus).toEqual({ status: "ready", version: "2.0.0" })
    errorSpy.mockRestore()
  })

  it("checks again when the PC wakes during a check that then fails", async () => {
    let rejectFirst: (error: Error) => void = () => {}
    checkMock.mockImplementationOnce(() => new Promise((_, reject) => { rejectFirst = reject }))
    checkMock.mockResolvedValue(null)
    const { result, unmount } = renderHook(() => useAppUpdate(true))
    await act(async () => {})
    await act(async () => { listeners.get("refresh:power-resume")?.forEach((cb) => cb()) })
    expect(checkMock).toHaveBeenCalledTimes(1)
    await act(async () => { rejectFirst(new Error("network changed")) })
    expect(checkMock).toHaveBeenCalledTimes(2)
    expect(result.current.updateStatus.status).toBe("up-to-date")
    unmount()
  })
})
