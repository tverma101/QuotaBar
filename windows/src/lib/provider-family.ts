const FAMILY_NAMES: Record<string, string> = { claude: "Claude", codex: "Codex" }

/** The provider an account belongs to: `codex:work` → `codex`. */
export function providerFamily(instanceId: string): string {
  return instanceId.split(":", 1)[0]!
}

/** Name for a row that stands for several accounts, or null when this provider's accounts stay apart. */
export function familyName(family: string): string | null {
  return FAMILY_NAMES[family] ?? null
}

/**
 * Folds several accounts of one family into a single item in the place of the first.
 * `merge` gets the family's accounts; everything else is kept as it is.
 */
export function foldFamilies<T>(
  items: T[],
  idOf: (item: T) => string,
  merge: (family: string, name: string, accounts: T[]) => T,
): T[] {
  const byFamily = new Map<string, T[]>()
  for (const item of items) {
    const family = providerFamily(idOf(item))
    byFamily.set(family, [...(byFamily.get(family) ?? []), item])
  }
  const emitted = new Set<string>()
  return items.flatMap((item) => {
    const family = providerFamily(idOf(item))
    const name = familyName(family)
    const accounts = byFamily.get(family)!
    if (name == null || accounts.length < 2) return [item]
    if (emitted.has(family)) return []
    emitted.add(family)
    return [merge(family, name, accounts)]
  })
}
