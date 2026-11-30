//! The managed Usenet engine boundary.
//!
//! Mydia owns acquisition, configuration, library import, and deletion. This
//! crate translates a restricted configuration into the pinned download engine.
//! The executable is supervised by Mydia and registered as its native NZB client.

mod config;

pub use config::{ConfigError, EngineConfig, Provider};
