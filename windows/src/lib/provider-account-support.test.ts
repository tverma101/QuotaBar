import { readFileSync, readdirSync } from "node:fs"
import { expect, it } from "vitest"
import { supportsSavedCredentials } from "@/lib/provider-account-support"

it("offers saved logins exactly for the plugins that read them", () => {
  const reads = /readProviderCredential|credentials\.get|readProviderApiKey|providerKey/
  for (const id of readdirSync("plugins")) {
    let source = ""
    try { source = readFileSync(`plugins/${id}/plugin.js`, "utf8") } catch { continue }
    // Antigravity checks the account only to refuse extra ones.
    if (id === "mock") continue
    expect([id, supportsSavedCredentials(id)]).toEqual([id, reads.test(source)])
  }
})
