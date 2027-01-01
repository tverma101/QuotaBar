//! Tracks whether a long-running local history scan outlasted the probe that started it.

use std::cell::Cell;

pub(super) const PENDING_WARNING: &str =
    "Still reading your local history. Tokens will appear in a moment.";

thread_local!(static PENDING: Cell<bool> = const { Cell::new(false) });

/// Clears the flag before a probe starts on this thread.
pub(super) fn begin_probe() {
    PENDING.set(false);
}

/// Whether a scan outlasted the probe that just ran on this thread.
pub(super) fn is_pending() -> bool {
    PENDING.get()
}
