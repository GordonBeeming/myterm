//! The conversation host: agent sessions that are read and driven as ordered events instead of
//! terminal output.

pub mod agent;
mod artifacts;
mod az;
pub mod claude;
pub mod codex;
mod connection;
pub mod environment;
pub mod events;
mod fanout;
mod folders;
mod forward;
mod gh;
pub mod grok;
mod host;
mod images;
mod link;
mod membership;
mod open;
mod process;
mod processes;
pub mod protocol;
mod rpc;
pub mod scripted;
mod setup;
mod status;
pub mod store;
pub mod supervisor;
mod util;

pub use connection::serve;
pub use host::{Config, Host};
pub use link::{move_now, Moved, Stays};
pub use util::free_space;
