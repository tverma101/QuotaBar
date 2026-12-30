import { useRef, useState } from "react"
import { Pencil } from "lucide-react"
import { useModelLabels, useModelNames, validModelName } from "@/stores/model-name-store"

export function ModelName({ source, model, automatic, requested = false }: {
  source: string; model: string; automatic: string; requested?: boolean
}) {
  const label = useModelLabels(source)(model, automatic)
  const [editing, setEditing] = useState(false)
  const [draft, setDraft] = useState("")
  const [saving, setSaving] = useState(false)
  const [error, setError] = useState(false)
  const { status, load, save } = useModelNames()
  const opener = useRef<HTMLButtonElement>(null)
  function close() {
    setEditing(false)
    opener.current?.focus({ preventScroll: true })
  }
  async function submit(next: string | null) {
    if (saving) return
    setSaving(true)
    setError(false)
    try {
      await save(source, model, next)
      close()
    } catch (failure) {
      console.error("Couldn’t save model name", failure)
      setError(true)
    } finally {
      setSaving(false)
    }
  }
  return (
    <div className="min-w-0 flex-1 text-[12px]">
      <div className="flex min-w-0 items-center gap-1">
        <span className="min-w-0 truncate">{label}{requested ? " · requested" : ""}</span>
        {!!model && !!source && (
          <button ref={opener} type="button" aria-label="Edit Model Name" aria-expanded={editing}
            disabled={saving} className="shrink-0 rounded p-1 hover:bg-foreground/10 focus-visible:ring-2 focus-visible:ring-ring"
            onClick={() => { setDraft(label); setError(false); setEditing(!editing) }}>
            <Pencil className="size-3" aria-hidden />
          </button>
        )}
      </div>
      {editing && (
        <form className="mt-2 space-y-2 text-left font-normal text-foreground" onSubmit={event => {
          event.preventDefault()
          if (validModelName(draft)) void submit(draft)
        }} onKeyDown={event => {
          if (event.key === "Escape" && !event.nativeEvent.isComposing) {
            event.preventDefault()
            if (!saving) close()
          }
        }}>
          <p>Recorded Model ID</p>
          <p className="select-text break-all font-mono text-[11px] text-muted-foreground">{model.replace(/^\t/, "")}</p>
          <input autoFocus aria-label="Display Name" className="modern-control w-full min-w-0 px-2" value={draft}
            onChange={event => setDraft(event.target.value)} disabled={status !== "ready" || saving} />
          <p className="text-muted-foreground">This name stays on this PC. Usage and prices stay the same.</p>
          {draft && !validModelName(draft) && <p role="status">Use 1–80 characters on one line.</p>}
          {error && <p role="alert">Couldn’t save this name. The existing names are unchanged.</p>}
          {status === "error" && <p role="alert">Couldn’t load names. <button type="button" onClick={() => void load()}>Try Again</button></p>}
          <div className="flex items-center justify-between gap-1">
            <button type="button" className="modern-control modern-button" disabled={status !== "ready" || saving} onClick={() => void submit(null)}>Use Default</button>
            <button type="button" className="modern-control modern-button" disabled={saving} onClick={close}>Cancel</button>
            <button type="submit" className="modern-control modern-button" disabled={status !== "ready" || saving || !validModelName(draft)}>Save</button>
          </div>
        </form>
      )}
    </div>
  )
}
