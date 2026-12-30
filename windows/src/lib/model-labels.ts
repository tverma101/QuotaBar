/** Omit a route only when its final component identifies exactly one model.
 * Explicit catalog labels take precedence so opaque legacy keys stay resolved.
 * The raw ID remains the filter, persistence, and aggregation key. */
export function modelLabels(
  ids: Iterable<string>,
  preferred?: Readonly<Record<string, string>>,
): Map<string, string> {
  const labels = new Map<string, string>()
  const counts = new Map<string, number>()
  for (const id of ids) {
    if (labels.has(id)) continue
    const raw = id.replace(/^\t/, "")
    const label = id === "" ? "Unattributed" : preferred?.[id] || raw.slice(raw.lastIndexOf("/") + 1) || raw
    labels.set(id, label)
    counts.set(label, (counts.get(label) ?? 0) + 1)
  }
  for (const [id, label] of labels) {
    if (id !== "" && !preferred?.[id] && counts.get(label)! > 1) {
      labels.set(id, id.replace(/^\t/, "") || label)
    }
  }
  return labels
}
