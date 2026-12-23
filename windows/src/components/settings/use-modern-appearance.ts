import { useState } from "react"
import type { ModernAppearance } from "@/lib/modern-appearance"
import { saveModernAppearance } from "@/lib/settings"
import { useAppPreferencesStore } from "@/stores/app-preferences-store"

export function useModernAppearance() {
  const appearance = useAppPreferencesStore((state) => state.modernAppearance)
  const setAppearance = useAppPreferencesStore((state) => state.setModernAppearance)
  const [message, setMessage] = useState("")

  function change(next: ModernAppearance) {
    setAppearance(next)
    setMessage("")
    void saveModernAppearance(next).catch((error) => {
      console.error("Failed to save panel appearance:", error)
      setMessage("Could not save the panel appearance.")
    })
  }

  return { appearance, message, change }
}
