import { renderHook, act } from "@testing-library/react"
import { describe, expect, it } from "vitest"
import { useProbeState } from "@/hooks/app/use-probe-state"

describe("useProbeState", () => {
  it("updates pluginStatesRef synchronously when marking plugins loading", () => {
    const { result } = renderHook(() => useProbeState({}))

    let loadingImmediatelyAfterSet: boolean | undefined
    act(() => {
      result.current.setLoadingForPlugins(["codex"])
      loadingImmediatelyAfterSet =
        result.current.pluginStatesRef.current.codex?.loading
    })

    expect(loadingImmediatelyAfterSet).toBe(true)
    expect(result.current.pluginStates.codex?.loading).toBe(true)
  })

  it("updates pluginStatesRef synchronously when finalizing stale loading", () => {
    const { result } = renderHook(() => useProbeState({}))

    let loadingImmediatelyAfterFinalize: boolean | undefined
    act(() => {
      result.current.setLoadingForPlugins(["codex"])
      result.current.finalizeStaleProbeLoading(["codex"])
      loadingImmediatelyAfterFinalize =
        result.current.pluginStatesRef.current.codex?.loading
    })

    expect(loadingImmediatelyAfterFinalize).toBe(false)
    expect(result.current.pluginStates.codex?.loading).toBe(false)
    expect(result.current.pluginStates.codex?.error).toBe("Probe did not return data")
  })

  it("keeps a finalize when another plugin's result lands in the same batch", () => {
    const { result } = renderHook(() => useProbeState({}))

    act(() => {
      result.current.setLoadingForPlugins(["a", "b"])
      // Batch-complete finalizes both, then a late result for "a" from a
      // still-active batch updates state from the ref in the same tick.
      result.current.finalizeStaleProbeLoading(["a", "b"])
      result.current.handleProbeResult({
        providerId: "a",
        displayName: "A",
        lines: [],
        iconUrl: "",
      })
    })

    expect(result.current.pluginStates.a?.loading).toBe(false)
    expect(result.current.pluginStates.a?.data?.providerId).toBe("a")
    expect(result.current.pluginStates.b?.loading).toBe(false)
    expect(result.current.pluginStates.b?.error).toBe("Probe did not return data")
  })

  it("clears the manual-refresh marker when finalize ends a result-less manual refresh", () => {
    const { result } = renderHook(() => useProbeState({}))

    act(() => {
      // Mirror startManualRefresh: marker first, then loading.
      result.current.manualRefreshIdsRef.current.add("codex")
      result.current.setLoadingForPlugins(["codex"])
      // Batch completes with no result for codex (dropped/timed-out probe).
      result.current.finalizeStaleProbeLoading(["codex"])
    })

    expect(result.current.manualRefreshIdsRef.current.has("codex")).toBe(false)
  })
})
