import { useEffect, useRef } from "react"
import { updaterEnabled } from "@/lib/updater-enabled"
import { invoke } from "@tauri-apps/api/core"
import { listen } from "@tauri-apps/api/event"
import { getCurrentWindow } from "@tauri-apps/api/window"
import type { InstallResult, UpdateStatus } from "@/hooks/use-app-update"
import { claimAutoUpdate, releaseAutoUpdate } from "@/lib/settings"
import { useAppUiStore } from "@/stores/app-ui-store"
import { useAlwaysUpdateStore } from "@/stores/always-update-store"

const WINDOW_POLL_MS = 60_000

/** A manual update is always available from the prompt. Automatic installs wait for a hidden panel. */
export function useAlwaysUpdate(
  updateStatus: UpdateStatus,
  installVersion: (version: string) => Promise<InstallResult>,
  windows: boolean,
) {
  const enabled = updaterEnabled(windows)
  const alwaysUpdate = useAlwaysUpdateStore((state) => state.alwaysUpdate && !state.saving)
  const load = useAlwaysUpdateStore((state) => state.load)
  const readyVersion = updateStatus.status === "ready" ? updateStatus.version : null
  const pending = useRef<Promise<void> | null>(null)

  useEffect(() => {
    if (enabled) void load()
  }, [enabled, load])

  useEffect(() => {
    if (!enabled || !alwaysUpdate || !readyVersion) return
    let cancelled = false
    let done = false
    let unlistenHide: (() => void) | undefined
    let requested = false

    const allowed = () => {
      const state = useAlwaysUpdateStore.getState()
      // An account draft would be lost with the restart.
      return !cancelled && !done && state.alwaysUpdate && !state.saving &&
        useAppUiStore.getState().viewHolds === 0
    }

    const canInstall = async () => {
      if (!allowed() || await invoke<boolean>("is_codex_sign_in_active")) return false
      return !(await getCurrentWindow().isVisible()) && allowed()
    }

    const tryInstall = async () => {
      if (!(await canInstall()) || !allowed()) return
      if (!(await claimAutoUpdate(readyVersion))) {
        done = true
        return
      }
      let attempted = false
      let installed = false
      try {
        // The user can reopen the window or change the preference during the disk write.
        if (!(await canInstall()) || !allowed()) return
        const result = await installVersion(readyVersion)
        attempted = result !== "skipped"
        installed = result === "installed"
        done = attempted
      } finally {
        if (!installed) await releaseAutoUpdate(readyVersion, attempted)
      }
    }

    const requestInstall = () => {
      if (!allowed() || requested) return
      requested = true
      // Serialize the cleanup of an old claim with any replacement version.
      const next = (pending.current ?? Promise.resolve()).then(async () => {
        requested = false
        await tryInstall()
      }).catch((error) => console.error("Automatic update failed:", error))
      pending.current = next
      void next.finally(() => {
        if (pending.current === next) pending.current = null
      })
    }

    // WebView2 can throttle hidden-page timers. Subscribe before checking visibility
    // and check again after registration so a hide during IPC cannot be missed.
    void listen("panel:did-hide", requestInstall).then((unlisten) => {
      if (cancelled) unlisten()
      else {
        unlistenHide = unlisten
        requestInstall()
      }
    }).catch((error) => console.error("Could not listen for panel hide", error))
    const onVisibilityChange = () => {
      if (document.hidden) requestInstall()
    }
    document.addEventListener("visibilitychange", onVisibilityChange)
    const timer = setInterval(requestInstall, WINDOW_POLL_MS)
    requestInstall()
    return () => {
      cancelled = true
      unlistenHide?.()
      document.removeEventListener("visibilitychange", onVisibilityChange)
      clearInterval(timer)
    }
  }, [enabled, alwaysUpdate, readyVersion, installVersion])
}
