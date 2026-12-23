import type { KeyboardEvent, ReactNode } from "react"

export function SettingsRadioGroup({
  label,
  className,
  activation = "automatic",
  children,
}: {
  label: string
  className?: string
  activation?: "automatic" | "manual"
  children: ReactNode
}) {
  function moveSelection(event: KeyboardEvent<HTMLDivElement>) {
    const forward = event.key === "ArrowDown" || event.key === "ArrowRight"
    const backward = event.key === "ArrowUp" || event.key === "ArrowLeft"
    const home = event.key === "Home"
    const end = event.key === "End"
    if (!forward && !backward && !home && !end) return

    const items = Array.from(event.currentTarget.querySelectorAll<HTMLButtonElement>(
      'button[role="radio"]:not(:disabled)',
    ))
    const current = items.findIndex((item) => item === event.target || item.contains(event.target as Node))
    if (current < 0) return

    event.preventDefault()
    const next = home ? 0 : end ? items.length - 1 :
      (current + (forward ? 1 : -1) + items.length) % items.length
    items[next].focus()
    if (activation === "automatic") items[next].click()
  }

  return (
    <div role="radiogroup" aria-label={label} className={className} onKeyDown={moveSelection}>
      {children}
    </div>
  )
}
