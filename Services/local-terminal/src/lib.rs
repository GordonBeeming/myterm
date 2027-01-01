#![cfg_attr(not(test), deny(clippy::print_stderr))]

/// Writes a line to the error log. `eprintln!` panics when it cannot write, so a full disk would
/// end whichever thread had something to report.
#[macro_export]
macro_rules! log_error {
    ($($message:tt)*) => {
        $crate::write_log(&format!($($message)*))
    };
}

/// Behind `log_error!`. Whole lines, so that two threads' messages do not mix.
pub fn write_log(message: &str) {
    use std::io::Write;
    // There is nowhere left to report that the log itself cannot be written.
    let _ = std::io::stderr().write_all(format!("{message}\n").as_bytes());
}

pub mod agent_hooks;
pub mod conversation;
pub mod enrollment;
pub mod layout_key;
pub mod release;
pub mod process_end;
pub mod update_journal;
