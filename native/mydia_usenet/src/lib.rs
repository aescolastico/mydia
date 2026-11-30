//! The managed Usenet engine boundary.
//!
//! Mydia owns acquisition, configuration, library import, and deletion. This
//! crate translates a restricted configuration into the pinned download engine.
//! It is not registered with the application until the compatibility gates pass.

mod config;

pub use config::{ConfigError, EngineConfig, Provider};
