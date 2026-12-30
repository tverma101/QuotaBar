import { useEffect, useState } from "react"
import { invoke, isTauri } from "@tauri-apps/api/core"

const NONE: ReadonlySet<string> = new Set()

/** Providers with a login or local usage on this PC. Checked each time Customize opens; never enables one. */
export function useLocalSetups(active: boolean): ReadonlySet<string> {
  const [found, setFound] = useState(NONE)
  useEffect(() => {
    if (!active || !isTauri()) return
    let cancelled = false
    invoke<string[]>("detect_local_setups")
      .then((ids) => { if (!cancelled) setFound(new Set(ids)) })
      .catch((error) => console.error("Failed to look for provider setups:", error))
    return () => { cancelled = true }
  }, [active])
  return found
}
