import { useEffect, useRef } from "react"
import { isTauri } from "@tauri-apps/api/core"
import { getCurrentWindow } from "@tauri-apps/api/window"
import type { UpdateStatus } from "@/hooks/use-app-update"
import { claimAutoUpdate, clearLaunchHiddenOnce } from "@/lib/settings"
import { useAlwaysUpdateStore } from "@/stores/always-update-store"

const WINDOW_POLL_MS = 60 * 1000

/** With Always Update on, installs a ready update once the QuotaBar window is closed. */
export function useAlwaysUpdate(updateStatus: UpdateStatus, triggerInstall: () => void) {
  const alwaysUpdate = useAlwaysUpdateStore((state) => state.alwaysUpdate)
  const load = useAlwaysUpdateStore((state) => state.load)
  const triggerInstallRef = useRef(triggerInstall)
  triggerInstallRef.current = triggerInstall
  const claimedRef = useRef(false)
  const failed = updateStatus.status === "error"
  const readyVersion = updateStatus.status === "ready" ? updateStatus.version : null

  useEffect(() => {
    if (isTauri()) void load()
  }, [load])

  useEffect(() => {
    if (!alwaysUpdate || !readyVersion) return
    let done = false
    const tryInstall = async () => {
      if (done) return
      try {
        if (await getCurrentWindow().isVisible()) return
        if (done) return
        done = true
        if (await claimAutoUpdate(readyVersion)) {
          claimedRef.current = true
          triggerInstallRef.current()
        } else console.warn(`Update ${readyVersion} was already installed automatically once; asking instead.`)
      } catch (error) {
        console.error("Automatic update failed:", error)
      }
    }
    void tryInstall()
    const timer = setInterval(() => void tryInstall(), WINDOW_POLL_MS)
    return () => {
      done = true
      clearInterval(timer)
    }
  }, [alwaysUpdate, readyVersion])

  useEffect(() => {
    if (!failed || !claimedRef.current) return
    claimedRef.current = false
    void clearLaunchHiddenOnce().catch((error) => console.error("Clear hidden launch failed:", error))
  }, [failed])
}
