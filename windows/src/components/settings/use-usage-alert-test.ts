import { useState } from "react"
import { sendNotificationAsync } from "@/lib/notification"
import type { UsageAlertSound } from "@/lib/settings"

export function useUsageAlertTest(usageAlertSound: UsageAlertSound) {
  const [usageAlertTestMessage, setUsageAlertTestMessage] = useState<{ text: string; error?: boolean } | null>(null);
  const send = () => {
    setUsageAlertTestMessage(null);
    void sendNotificationAsync({
      title: "Usage Alert Test",
      body: "If you see this in the notification menu, alerts work. You should hear the selected sound.",
      sound: usageAlertSound,
      attachments: [{ id: "icon", url: "asset:///icon.png" }],
    })
      .then(() =>
        setUsageAlertTestMessage({ text: "Test sent. Check your system’s notification center." })
      )
      .catch((error) => {
        console.error("Failed to send test notification:", error)
        const msg =
          error instanceof Error ? error.message : "Failed to send notification"
        setUsageAlertTestMessage({ text: msg, error: true })
      })
  };

  return { message: usageAlertTestMessage, send };
}
