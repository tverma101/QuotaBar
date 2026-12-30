import { useEffect, useState } from "react"
import { isTauri } from "@tauri-apps/api/core"
import { SettingsButton, SettingsCaption, SettingsGroup, SettingsNotice, SettingsRow } from "@/components/settings/modern/settings-ui"
import {
  applySavedLayout, listSavedLayouts, removeSavedLayout, reviewSavedLayout, saveCurrentLayout, type SavedLayoutLibrary,
} from "@/lib/saved-layouts"

type Review = Awaited<ReturnType<typeof reviewSavedLayout>>

export function SavedLayoutsSection() {
  const [library, setLibrary] = useState<SavedLayoutLibrary>({ entries: [] })
  const [name, setName] = useState("")
  const [review, setReview] = useState<Review | null>(null)
  const [remove, setRemove] = useState(false)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState("")
  const [message, setMessage] = useState("")
  const available = isTauri()

  useEffect(() => {
    if (available) void run(async () => setLibrary(await listSavedLayouts()))
  }, [available])

  async function run(action: () => Promise<void>) {
    setError("")
    setMessage("")
    setBusy(true)
    try {
      await action()
    } catch (error) {
      console.error("Saved layout action failed")
      setError(error instanceof Error ? error.message : "Couldn’t read or save your layouts.")
    } finally {
      setBusy(false)
    }
  }

  function open(id: string | null) {
    setReview(null)
    setRemove(false)
    void run(async () => setReview(await reviewSavedLayout(id)))
  }

  if (!available) return null
  const selected = review?.id ? library.entries.find(entry => entry.id === review.id)?.name : "Previous Layout"
  return (
    <SettingsGroup title="Saved Layouts">
      <SettingsRow label="Layout Name">
        <input aria-label="Layout Name" value={name} maxLength={48} onChange={event => setName(event.target.value)}
          disabled={busy}
          className="w-36 rounded-md border border-hairline bg-control px-2 py-1 outline-none focus-visible:ring-2 focus-visible:ring-ring" />
      </SettingsRow>
      <SettingsButton disabled={busy || !name.trim()} onClick={() => void run(async () => {
        setLibrary(await saveCurrentLayout(name))
        setName("")
        setMessage("Layout saved on this PC.")
      })}>Save Current Layout</SettingsButton>
      {library.entries.map(entry =>
        <SettingsRow label={entry.name} key={entry.id}>
          <button disabled={busy} type="button" aria-label={`Review ${entry.name}`}
            className="modern-control modern-button" onClick={() => open(entry.id)}>Review</button>
        </SettingsRow>,
      )}
      {library.previous && <SettingsButton disabled={busy} onClick={() => open(null)}>Review Previous Layout</SettingsButton>}
      {review && (
        <>
          <SettingsNotice>{selected} · {review.providers} compatible {review.providers === 1 ? "provider" : "providers"}</SettingsNotice>
          {review.skipped > 0 && <SettingsCaption>{review.skipped} unavailable providers will be skipped.</SettingsCaption>}
          <SettingsButton disabled={busy || remove} onClick={() => void run(async () => {
            setLibrary(await applySavedLayout(review))
            setReview(null)
            setMessage("Layout applied. The layout it replaced is available under Previous Layout.")
          })}>Apply Saved Layout</SettingsButton>
          {review.id && (remove ? (
            <>
              <SettingsCaption>This removes the saved copy of {selected}.</SettingsCaption>
              <SettingsButton destructive disabled={busy} onClick={() => void run(async () => {
                setLibrary(await removeSavedLayout(review.id!))
                setReview(null)
                setRemove(false)
                setMessage("Saved layout removed.")
              })}>Confirm Removal</SettingsButton>
            </>
          ) : <SettingsButton destructive disabled={busy} onClick={() => setRemove(true)}>Remove Saved Layout…</SettingsButton>)}
          <SettingsButton disabled={busy} onClick={() => { setReview(null); setRemove(false) }}>Cancel Review</SettingsButton>
        </>
      )}
      <SettingsNotice error>{error}</SettingsNotice>
      <SettingsNotice>{message}</SettingsNotice>
    </SettingsGroup>
  )
}
