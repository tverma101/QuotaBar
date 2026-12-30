import { renderHook, act } from "@testing-library/react"
import { describe, expect, it, vi, beforeEach } from "vitest"
import type { PluginOutput } from "@/lib/plugin-types"

const { listeners, invokeMock, listenMock } = vi.hoisted(() => ({
  listeners: new Map<string, (event: { payload: any }) => void>(),
  invokeMock: vi.fn(),
  listenMock: vi.fn(),
}))

vi.mock("@tauri-apps/api/event", () => ({
  listen: listenMock,
}))

vi.mock("@tauri-apps/api/core", () => ({
  invoke: invokeMock,
}))

import { useProbeEvents } from "@/hooks/use-probe-events"

describe("useProbeEvents", () => {
  beforeEach(() => {
    listeners.clear()
    invokeMock.mockReset()
    listenMock.mockReset()
    listenMock.mockImplementation(async (event: string, cb: (event: { payload: any }) => void) => {
      listeners.set(event, cb)
      return () => listeners.delete(event)
    })
  })

  it("starts batch and returns plugin ids", async () => {
    invokeMock.mockImplementation(async (_cmd: string, args: any) => ({
      batchId: args.batchId,
      pluginIds: args.pluginIds ?? [],
    }))
    const onResult = vi.fn()
    const onBatchComplete = vi.fn()
    const { result } = renderHook(() => useProbeEvents({ onResult, onBatchComplete }))

    const ids = await act(() => result.current.startBatch(["a", "b"]))
    expect(invokeMock).toHaveBeenCalledWith("start_probe_batch", expect.objectContaining({ pluginIds: ["a", "b"] }))
    expect(ids).toEqual(["a", "b"])
  })

  it("sends probe targets for provider account instances", async () => {
    const probeTargets = [
      { instanceId: "claude:work", baseProviderId: "claude", label: "Work" },
      { instanceId: "claude:personal", baseProviderId: "claude", label: "Personal" },
    ]
    invokeMock.mockImplementation(async (_cmd: string, args: any) => ({
      batchId: args.batchId,
      pluginIds: args.probeTargets.map((target: { instanceId: string }) => target.instanceId),
    }))
    const { result } = renderHook(() =>
      useProbeEvents({
        onResult: vi.fn(),
        onBatchComplete: vi.fn(),
        getProbeTargets: () => probeTargets,
      })
    )

    const ids = await act(() => result.current.startBatch(["claude:work", "claude:personal"]))

    expect(invokeMock).toHaveBeenCalledWith(
      "start_probe_batch",
      expect.objectContaining({
        pluginIds: ["claude:work", "claude:personal"],
        probeTargets,
      })
    )
    expect(ids).toEqual(["claude:work", "claude:personal"])
  })

  it("starts batch without plugin ids and uses fallback id", async () => {
    const originalCrypto = globalThis.crypto
    // @ts-expect-error test fallback path
    delete globalThis.crypto
    try {
      invokeMock.mockImplementation(async (_cmd: string, args: any) => ({
        batchId: args.batchId,
        pluginIds: args.pluginIds ?? [],
      }))
      const { result } = renderHook(() =>
        useProbeEvents({ onResult: vi.fn(), onBatchComplete: vi.fn() })
      )
      const ids = await act(() => result.current.startBatch())
      expect(ids).toEqual([])
      expect(invokeMock).toHaveBeenCalledWith(
        "start_probe_batch",
        expect.objectContaining({ batchId: expect.stringMatching(/^batch-/) })
      )
    } finally {
      if (originalCrypto === undefined) {
        // @ts-expect-error cleanup undefined crypto
        delete globalThis.crypto
      } else {
        globalThis.crypto = originalCrypto
      }
    }
  })

  it("uses crypto randomUUID when available", async () => {
    const originalCrypto = globalThis.crypto
    // @ts-expect-error test randomUUID path
    globalThis.crypto = { randomUUID: vi.fn(() => "uuid-123") }
    try {
      invokeMock.mockImplementation(async (_cmd: string, args: any) => ({
        batchId: args.batchId,
        pluginIds: args.pluginIds ?? [],
      }))
      const { result } = renderHook(() =>
        useProbeEvents({ onResult: vi.fn(), onBatchComplete: vi.fn() })
      )
      await act(() => result.current.startBatch())
      expect(globalThis.crypto?.randomUUID).toHaveBeenCalled()
      expect(invokeMock).toHaveBeenCalledWith(
        "start_probe_batch",
        expect.objectContaining({ batchId: "uuid-123" })
      )
    } finally {
      globalThis.crypto = originalCrypto
    }
  })

  it("starts batch after unmount without waiting for listeners", async () => {
    invokeMock.mockImplementation(async (_cmd: string, args: any) => ({
      batchId: args.batchId,
      pluginIds: args.pluginIds ?? [],
    }))
    const { result, unmount } = renderHook(() =>
      useProbeEvents({ onResult: vi.fn(), onBatchComplete: vi.fn() })
    )
    const start = result.current.startBatch
    unmount()
    const ids = await act(() => start())
    expect(ids).toEqual([])
    expect(invokeMock).toHaveBeenCalled()
  })

  it("routes probe events to active batch", async () => {
    let lastArgs: any = null
    invokeMock.mockImplementation(async (_cmd: string, args: any) => {
      lastArgs = args
      return { batchId: args.batchId, pluginIds: args.pluginIds ?? [] }
    })
    const onResult = vi.fn()
    const onBatchComplete = vi.fn()
    const { result } = renderHook(() => useProbeEvents({ onResult, onBatchComplete }))

    await act(() => result.current.startBatch(["a"]))
    const batchId = lastArgs.batchId

    const output = { providerId: "a", displayName: "A", lines: [], iconUrl: "" } satisfies PluginOutput
    const resultListener = listeners.get("probe:result")
    const completeListener = listeners.get("probe:batch-complete")
    resultListener?.({ payload: { batchId, output } })
    expect(onResult).toHaveBeenCalledWith(output)

    completeListener?.({ payload: { batchId } })
    expect(onBatchComplete).toHaveBeenCalledTimes(1)
    expect(onBatchComplete).toHaveBeenCalledWith(["a"])

    resultListener?.({ payload: { batchId, output } })
    expect(onResult).toHaveBeenCalledTimes(1)
  })

  it("ignores events for inactive batch", async () => {
    invokeMock.mockImplementation(async (_cmd: string, args: any) => ({
      batchId: args.batchId,
      pluginIds: args.pluginIds ?? [],
    }))
    const onResult = vi.fn()
    const onBatchComplete = vi.fn()
    const { result } = renderHook(() => useProbeEvents({ onResult, onBatchComplete }))

    await act(() => result.current.startBatch(["a"]))
    const output = { providerId: "a", displayName: "A", lines: [], iconUrl: "" } satisfies PluginOutput
    const resultListener = listeners.get("probe:result")
    const completeListener = listeners.get("probe:batch-complete")
    resultListener?.({ payload: { batchId: "other", output } })
    completeListener?.({ payload: { batchId: "other" } })

    // Unknown (backend-initiated) batches still deliver results; batch-complete
    // reports null so callers can finalize plugins stuck in loading.
    expect(onResult).toHaveBeenCalledWith(output)
    // "a" is still refreshing in our own batch, so it is not stale.
    expect(onBatchComplete).toHaveBeenCalledWith(null, new Set(["a"]))
  })

  it("finalizes requested plugins when batch-complete arrives before the start invoke resolves", async () => {
    let lastArgs: any = null
    invokeMock.mockImplementation(async (_cmd: string, args: any) => {
      lastArgs = args
      // Mirror the backend empty-selection path: it emits batch-complete
      // before the start command returns.
      listeners.get("probe:batch-complete")?.({ payload: { batchId: args.batchId } })
      return { batchId: args.batchId, pluginIds: [] }
    })
    const onResult = vi.fn()
    const onBatchComplete = vi.fn()
    const { result } = renderHook(() => useProbeEvents({ onResult, onBatchComplete }))

    await act(() => result.current.startBatch(["a"]))

    expect(lastArgs.batchId).toBeTruthy()
    expect(onBatchComplete).toHaveBeenCalledWith(["a"])
  })

  it("keeps delivering batch events when callback identities change mid-batch", async () => {
    let lastArgs: any = null
    invokeMock.mockImplementation(async (_cmd: string, args: any) => {
      lastArgs = args
      return { batchId: args.batchId, pluginIds: args.pluginIds ?? [] }
    })
    const onResultA = vi.fn()
    const onBatchCompleteA = vi.fn()
    const onResultB = vi.fn()
    const onBatchCompleteB = vi.fn()
    const { result, rerender } = renderHook(
      (props: { onResult: typeof onResultA; onBatchComplete: typeof onBatchCompleteA }) =>
        useProbeEvents(props),
      { initialProps: { onResult: onResultA, onBatchComplete: onBatchCompleteA } }
    )

    await act(() => result.current.startBatch(["a"]))
    const batchId = lastArgs.batchId

    // Simulate slow listener re-registration if the hook tears listeners
    // down when callback identities change (as they do on settings edits).
    let resolveDeferredListen: (() => void) | null = null
    listenMock.mockImplementationOnce(
      (event: string, cb: (event: { payload: any }) => void) =>
        new Promise<() => void>((resolve) => {
          resolveDeferredListen = () => {
            listeners.set(event, cb)
            resolve(() => listeners.delete(event))
          }
        })
    )

    rerender({ onResult: onResultB, onBatchComplete: onBatchCompleteB })

    const output = { providerId: "a", displayName: "A", lines: [], iconUrl: "" } satisfies PluginOutput
    listeners.get("probe:result")?.({ payload: { batchId, output } })
    listeners.get("probe:batch-complete")?.({ payload: { batchId } })

    expect(onResultB).toHaveBeenCalledWith(output)
    expect(onBatchCompleteB).toHaveBeenCalledWith(["a"])
    resolveDeferredListen?.()
  })

  it("rejects when invoke fails", async () => {
    invokeMock.mockRejectedValueOnce(new Error("boom"))
    const { result } = renderHook(() =>
      useProbeEvents({ onResult: vi.fn(), onBatchComplete: vi.fn() })
    )

    await expect(result.current.startBatch(["a"])).rejects.toThrow("boom")
  })

  it("cancels before listeners are ready", async () => {
    const unlisten = vi.fn()
    const ref: { resolve: ((val: () => void) => void) | null } = { resolve: null }
    listenMock.mockImplementationOnce(() => new Promise((resolve) => {
      ref.resolve = resolve
    }))
    const { unmount } = renderHook(() =>
      useProbeEvents({ onResult: vi.fn(), onBatchComplete: vi.fn() })
    )
    unmount()
    ref.resolve?.(unlisten)
    await Promise.resolve()
    expect(unlisten).toHaveBeenCalled()
  })

  it("still starts a batch when listener registration fails", async () => {
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {})
    listenMock.mockRejectedValueOnce(new Error("listeners unavailable"))
    invokeMock.mockImplementation(async (_cmd: string, args: any) => ({
      batchId: args.batchId,
      pluginIds: args.pluginIds ?? [],
    }))
    const { result } = renderHook(() =>
      useProbeEvents({ onResult: vi.fn(), onBatchComplete: vi.fn() })
    )

    const ids = await act(() => result.current.startBatch(["a"]))

    expect(ids).toEqual(["a"])
    expect(invokeMock).toHaveBeenCalledWith(
      "start_probe_batch",
      expect.objectContaining({ pluginIds: ["a"] })
    )
    expect(errorSpy).toHaveBeenCalledWith(
      "Failed to register probe listeners:",
      expect.any(Error)
    )
    errorSpy.mockRestore()
  })

  it("cancels after first listener is ready", async () => {
    const unlistenFirst = vi.fn()
    const unlistenSecond = vi.fn()
    const ref: { resolve: ((val: () => void) => void) | null } = { resolve: null }
    listenMock
      .mockImplementationOnce(async () => unlistenFirst)
      .mockImplementationOnce(() => new Promise((resolve) => {
        ref.resolve = resolve
      }))
    const { unmount } = renderHook(() =>
      useProbeEvents({ onResult: vi.fn(), onBatchComplete: vi.fn() })
    )
    await Promise.resolve()
    unmount()
    ref.resolve?.(unlistenSecond)
    await Promise.resolve()
    expect(unlistenFirst).toHaveBeenCalled()
    expect(unlistenSecond).toHaveBeenCalled()
  })

  it("does not finalize a provider a newer batch is still refreshing", async () => {
    invokeMock.mockImplementation(async (_cmd: string, args: any) => ({
      batchId: args.batchId,
      pluginIds: args.pluginIds ?? [],
    }))
    const onBatchComplete = vi.fn()
    const { result } = renderHook(() => useProbeEvents({ onResult: vi.fn(), onBatchComplete }))
    await act(() => result.current.startBatch(["a", "b"]))
    await act(() => result.current.startBatch(["b"]))
    const [older, newer] = invokeMock.mock.calls.map(([, args]) => args.batchId)

    listeners.get("probe:batch-complete")?.({ payload: { batchId: older } })
    expect(onBatchComplete).toHaveBeenLastCalledWith(["a"])
    listeners.get("probe:batch-complete")?.({ payload: { batchId: newer } })
    expect(onBatchComplete).toHaveBeenLastCalledWith(["b"])
  })

  it("unregisters the first listener when registering the second fails", async () => {
    const unlistenFirst = vi.fn()
    const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {})
    listenMock
      .mockResolvedValueOnce(unlistenFirst)
      .mockRejectedValueOnce(new Error("batch listener failed"))

    const { unmount } = renderHook(() =>
      useProbeEvents({ onResult: vi.fn(), onBatchComplete: vi.fn() })
    )
    await act(async () => {})

    expect(unlistenFirst).toHaveBeenCalledTimes(1)
    expect(errorSpy).toHaveBeenCalledWith(
      "Failed to register probe listeners:",
      expect.any(Error),
    )

    unmount()
    expect(unlistenFirst).toHaveBeenCalledTimes(1)
    errorSpy.mockRestore()
  })
})
