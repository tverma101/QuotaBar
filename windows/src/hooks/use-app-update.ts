import { useState, useEffect, useCallback, useRef } from "react"
import { updaterEnabled } from "@/lib/updater-enabled"
import { listen } from "@tauri-apps/api/event"
import { check, type Update } from "@tauri-apps/plugin-updater"
import { relaunch } from "@tauri-apps/plugin-process"

export type UpdateStatus =
  | { status: "idle" }
  | { status: "checking" }
  | { status: "up-to-date" }
  | { status: "downloading"; progress: number } // 0-100, or -1 if indeterminate
  | { status: "installing" }
  | { status: "ready"; version: string }
  | { status: "error"; message: string }

export type InstallResult = "skipped" | "installed" | "failed"

interface UseAppUpdateReturn {
  installVersion: (version: string) => Promise<InstallResult>
  updateStatus: UpdateStatus
  triggerInstall: () => void
  checkForUpdates: () => void
}

// Each Tauri Update owns a native metadata resource and potentially the entire downloaded
// installer. Dropping its JavaScript reference alone does not release either resource.
async function closeUpdate(update: Update) {
  try {
    await update.close()
  } catch (error) {
    console.error("Failed to close update:", error)
  }
}

export function useAppUpdate(windows: boolean): UseAppUpdateReturn {
  const enabled = updaterEnabled(windows)
  const [updateStatus, setUpdateStatus] = useState<UpdateStatus>({ status: "idle" })
  const statusRef = useRef<UpdateStatus>({ status: "idle" })
  const updateRef = useRef<Update | null>(null)
  const mountedRef = useRef(true)
  const inFlightRef = useRef({ checking: false, downloading: false, installing: false })
  const recheckRef = useRef(false)
  const checkRef = useRef<(() => Promise<void>) | null>(null)
  const upToDateTimeoutRef = useRef<number | null>(null)

  const setStatus = useCallback((next: UpdateStatus) => {
    statusRef.current = next
    if (!mountedRef.current) return
    setUpdateStatus(next)
  }, [])

  const checkForUpdates = useCallback(async () => {
    if (!enabled || !mountedRef.current) return
    // Waking from sleep often interrupts a check that is about to fail. Try again after it.
    if (inFlightRef.current.checking && !inFlightRef.current.downloading) recheckRef.current = true
    if (inFlightRef.current.checking || inFlightRef.current.downloading || inFlightRef.current.installing) return
    // Keep a ready banner sticky until install — but allow a later check to clear it
    // when the channel reports no update (#882 resolved banner).
    const stickyReady = statusRef.current.status === "ready"
    const previous = updateRef.current

    // Clear any pending up-to-date timeout
    if (upToDateTimeoutRef.current !== null) {
      clearTimeout(upToDateTimeoutRef.current)
      upToDateTimeoutRef.current = null
    }
    inFlightRef.current.checking = true
    recheckRef.current = false
    let failed = false
    if (!stickyReady) setStatus({ status: "checking" })
    try {
      const update = await check({ timeout: 30_000 })
      // The ready banner permits a manual install during a re-check. Never replace its
      // native handle or progress with a result that arrives after that install starts.
      if (!mountedRef.current || inFlightRef.current.installing || updateRef.current !== previous) {
        if (update) await closeUpdate(update)
        return
      }
      if (!update) {
        updateRef.current = null
        setStatus({ status: "up-to-date" })
        upToDateTimeoutRef.current = window.setTimeout(() => {
          upToDateTimeoutRef.current = null
          if (mountedRef.current) setStatus({ status: "idle" })
        }, 3000)
        if (previous) await closeUpdate(previous)
        return
      }
      if (update) {
        if (stickyReady && statusRef.current.status === "ready") {
          if (update.version === statusRef.current.version) {
            // Each check returns a fresh handle. Keep the one that downloaded the installer.
            await closeUpdate(update)
            return
          }
        }
        updateRef.current = update
        inFlightRef.current.downloading = true
        setStatus({ status: "downloading", progress: -1 })

        let totalBytes: number | null = null
        let downloadedBytes = 0

        try {
          if (previous) await closeUpdate(previous)
          if (!mountedRef.current) return
          await update.download((event) => {
            if (!mountedRef.current || updateRef.current !== update || !inFlightRef.current.downloading) return
            if (event.event === "Started") {
              totalBytes = event.data.contentLength ?? null
              downloadedBytes = 0
              setStatus({
                status: "downloading",
                progress: totalBytes ? 0 : -1,
              })
            } else if (event.event === "Progress") {
              downloadedBytes += event.data.chunkLength
              if (totalBytes && totalBytes > 0) {
                const pct = Math.min(100, Math.round((downloadedBytes / totalBytes) * 100))
                setStatus({ status: "downloading", progress: pct })
              }
            }
          }, { timeout: 5 * 60_000 }) // The installer can take longer than the feed check.
          if (mountedRef.current) {
            setStatus({ status: "ready", version: update.version })
          }
        } catch (err) {
          console.error("Update download failed:", err)
          setStatus({ status: "error", message: "Download failed" })
        } finally {
          inFlightRef.current.downloading = false
          if (!mountedRef.current || statusRef.current.status !== "ready") {
            updateRef.current = null
            await closeUpdate(update)
          }
        }
      }
    } catch (err) {
      if (!mountedRef.current) return
      failed = true
      console.error("Update check failed:", err)
      if (!stickyReady) setStatus({ status: "error", message: "Update check failed" })
    } finally {
      inFlightRef.current.checking = false
      if (failed && recheckRef.current) void checkRef.current?.()
    }
  }, [enabled, setStatus])
  checkRef.current = checkForUpdates

  useEffect(() => {
    if (!enabled) return
    mountedRef.current = true
    let cancelled = false
    let unlistenResume: (() => void) | null = null
    void checkForUpdates()

    // Check every 15 minutes
    const intervalId = setInterval(() => {
      void checkForUpdates()
    }, 15 * 60 * 1000)

    // A laptop can start offline or sleep through an entire interval.
    const onOnline = () => void checkForUpdates()
    window.addEventListener("online", onOnline)
    void listen("refresh:power-resume", () => {
      if (!cancelled) void checkForUpdates()
    }).then((unlisten) => {
      if (cancelled) unlisten()
      else unlistenResume = unlisten
    }).catch((error) => console.error("Could not listen for update checks on wake", error))

    return () => {
      cancelled = true
      mountedRef.current = false
      clearInterval(intervalId)
      window.removeEventListener("online", onOnline)
      unlistenResume?.()
      if (upToDateTimeoutRef.current !== null) {
        clearTimeout(upToDateTimeoutRef.current)
      }
      // An in-flight download or install is responsible for releasing its own resource
      // when it settles; closing during native IPC could invalidate an active installer.
      const update = updateRef.current
      if (update && !inFlightRef.current.downloading && !inFlightRef.current.installing) {
        updateRef.current = null
        void closeUpdate(update)
      }
    }
  }, [enabled, checkForUpdates])

  const installVersion = useCallback(async (version?: string): Promise<InstallResult> => {
    const update = updateRef.current
    if (!enabled || !mountedRef.current || !update || statusRef.current.status !== "ready") return "skipped"
    if (version !== undefined && update.version !== version) return "skipped"
    if (inFlightRef.current.installing || inFlightRef.current.downloading) return "skipped"

    try {
      inFlightRef.current.installing = true
      setStatus({ status: "installing" })
      await update.install()
      await relaunch()
      setStatus({ status: "idle" })
      return "installed"
    } catch (err) {
      console.error("Update install failed:", err)
      setStatus({ status: "error", message: "Install failed" })
      return "failed"
    } finally {
      updateRef.current = null
      await closeUpdate(update)
      inFlightRef.current.installing = false
    }
  }, [enabled, setStatus])

  // Ignore click events. Only the automatic path supplies a specific version.
  const triggerInstall = useCallback(async () => { await installVersion() }, [installVersion])
  return { updateStatus, triggerInstall, installVersion, checkForUpdates }
}
