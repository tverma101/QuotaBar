/** Set by the refresh engine while a long first scan carries on in the background. */
export function isHistoryPending(message: string | null | undefined): boolean {
  return /^Still reading your local history/.test(message ?? "")
}
