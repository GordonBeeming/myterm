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
mod gh;
mod host;
mod images;
mod open;
mod process;
pub mod protocol;
pub mod scripted;
mod setup;
mod status;
pub mod store;
pub mod supervisor;
mod util;

pub use connection::serve;
pub use host::{Config, Host};
