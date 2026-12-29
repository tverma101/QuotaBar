/** The UI may request a superset of the providers admitted to an automatic batch. */
export class AutomaticProbeStartError extends Error {
  constructor(
    readonly cause: unknown,
    private readonly admittedIds: string[],
    private readonly ownsLoading: (id: string) => boolean,
  ) {
    super(cause instanceof Error ? cause.message : String(cause))
  }

  get failedIds(): string[] {
    return this.admittedIds.filter(this.ownsLoading)
  }
}

export function probeStartFailedIds(error: unknown, requestedIds: string[]): string[] {
  return error instanceof AutomaticProbeStartError ? error.failedIds : requestedIds
}
