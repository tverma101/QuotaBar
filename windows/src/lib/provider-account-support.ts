/** These read only this computer's own data, so a saved login would never be used. */
const LOCAL_ONLY_PROVIDERS = new Set([
  "antigravity", "antigravity-cli", "freebuff", "hermes", "jetbrains-ai-assistant", "muse",
])

export function supportsSavedCredentials(baseProviderId: string): boolean {
  return !LOCAL_ONLY_PROVIDERS.has(baseProviderId)
}
