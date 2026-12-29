/** The UI may request a superset of the providers admitted to an automatic batch. */
export class AutomaticProbeStartError extends Error {
  constructor(
    readonly cause: unknown,
    private readonly admittedIds: string[],
    private readonly explicitPendingIds: () => ReadonlySet<string>,
  ) {
    super(cause instanceof Error ? cause.message : String(cause))
  }

  get failedIds(): string[] {
    const explicit = this.explicitPendingIds()
    return this.admittedIds.filter((id) => !explicit.has(id))
  }
}

export function probeStartFailedIds(error: unknown, requestedIds: string[]): string[] {
  return error instanceof AutomaticProbeStartError ? error.failedIds : requestedIds
}
