//! Panic hook: restore terminal (raw mode / alternate screen / cursor) before printing panic;
//! then wait for a key so the user can read the message (best-effort).

use crossterm::cursor::Show;
use crossterm::execute;
use crossterm::terminal::{disable_raw_mode, LeaveAlternateScreen};
use std::io::{self, IsTerminal, Read, Write};
use std::sync::atomic::{AtomicBool, Ordering};

/// True only while the TUI or picker owns the terminal (raw mode + alternate
/// screen). Plain commands must never block waiting for a key after a panic.
static INTERACTIVE: AtomicBool = AtomicBool::new(false);

pub fn set_interactive(active: bool) {
    INTERACTIVE.store(active, Ordering::SeqCst);
}

fn should_wait_for_key(interactive: bool, stdin_is_terminal: bool) -> bool {
    interactive && stdin_is_terminal
}

/// Best-effort restore so panics don't leave the terminal unusable.
pub fn restore_terminal() {
    let _ = disable_raw_mode();
    let mut out = io::stderr();
    let _ = execute!(out, LeaveAlternateScreen, Show);
    let _ = out.flush();
}

fn press_any_key() {
    let _ = io::stderr().write_all(b"\nPress any key to exit...\n");
    let _ = io::stderr().flush();

    #[cfg(unix)]
    {
        if let Ok(mut f) = std::fs::File::open("/dev/tty") {
            let mut buf = [0u8; 1];
            let _ = f.read_exact(&mut buf);
        } else {
            let mut buf = [0u8; 1];
            let _ = io::stdin().read_exact(&mut buf);
        }
    }
    #[cfg(windows)]
    {
        let mut buf = [0u8; 1];
        let _ = io::stdin().read_exact(&mut buf);
    }
}

pub fn install() {
    let original = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        restore_terminal();
        original(info);
        if should_wait_for_key(INTERACTIVE.load(Ordering::SeqCst), io::stdin().is_terminal()) {
            press_any_key();
        }
    }));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn waits_for_a_key_only_in_an_interactive_tui() {
        assert!(should_wait_for_key(true, true));
        assert!(!should_wait_for_key(true, false));
        assert!(!should_wait_for_key(false, true));
        assert!(!should_wait_for_key(false, false));
    }
}
