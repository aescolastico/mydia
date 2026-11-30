use std::collections::HashSet;
use std::fmt;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::{Component, Path, PathBuf};

use serde::Deserialize;
use usenet_dl::config::{Config, DuplicateAction, DuplicateMethod, PostProcess, ServerConfig};

/// Only settings owned by Mydia can cross the process boundary. In particular,
/// callers cannot inject upstream scripts, URLs, schedules, or watched folders.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct EngineConfig {
    pub state_dir: PathBuf,
    pub staging_dir: PathBuf,
    pub providers: Vec<Provider>,
    pub api_port: u16,
    pub api_key: String,
    /// Explicit bundled repair tool; never silently fall back to no-op repair.
    pub par2_path: PathBuf,
    #[serde(default = "default_concurrency")]
    pub max_concurrent_downloads: usize,
    #[serde(default)]
    pub speed_limit_bps: Option<u64>,
    #[serde(default = "default_reserve")]
    pub min_free_space_bytes: u64,
    #[serde(default)]
    pub direct_unpack: bool,
}

/// Stable provider IDs belong to Mydia, not positional indices in engine config.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Provider {
    pub id: String,
    pub host: String,
    #[serde(default = "default_nntp_port")]
    pub port: u16,
    pub username: Option<String>,
    pub password: Option<String>,
    #[serde(default = "default_connections")]
    pub connections: usize,
    #[serde(default)]
    pub priority: u16,
}

const fn default_concurrency() -> usize {
    3
}
const fn default_connections() -> usize {
    10
}
const fn default_nntp_port() -> u16 {
    563
}
const fn default_reserve() -> u64 {
    5_000_000_000
}

/// Errors identify fields without echoing credentials or untrusted values.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub enum ConfigError {
    #[error("{0} must be an absolute normalized path other than the filesystem root")]
    InvalidPath(&'static str),
    #[error("state and staging directories must not overlap")]
    OverlappingPaths,
    #[error("at least one provider is required")]
    NoProviders,
    #[error("provider IDs must be nonempty and unique")]
    InvalidProviderId,
    #[error("provider host must be a hostname or IP address without credentials or a URL")]
    InvalidHost,
    #[error("{0} must be greater than zero")]
    ZeroValue(&'static str),
    #[error("the internal API key must contain at least 32 non-whitespace bytes")]
    InvalidApiKey,
    #[error("provider username and password must be supplied together and nonempty")]
    InvalidCredentials,
}

impl EngineConfig {
    /// Validate and translate without starting threads, touching disk, or dialing
    /// providers. Runtime preflight must additionally verify tool availability.
    pub fn into_upstream(self) -> Result<Config, ConfigError> {
        self.validate()?;
        let mut providers = self.providers;
        // The pinned upstream engine iterates vector order, not priority values.
        // Stable sorting also preserves operator order among equal priorities.
        providers.sort_by_key(|provider| provider.priority);

        let mut config = Config {
            servers: providers.into_iter().map(Provider::into_upstream).collect(),
            ..Config::default()
        };
        config.persistence.database_path = self.state_dir.join("engine.sqlite3");
        config.download.download_dir = self.staging_dir.join("complete");
        config.download.temp_dir = self.staging_dir.join("incomplete");
        config.download.max_concurrent_downloads = self.max_concurrent_downloads;
        config.download.speed_limit_bps = self.speed_limit_bps;
        // Mydia's import/removal policy owns cleanup, including failed job data.
        config.download.default_post_process = PostProcess::Unpack;
        config.download.delete_samples = false;
        config.processing.cleanup.enabled = false;
        config.processing.cleanup.delete_samples = false;
        config.processing.disk_space.enabled = true;
        config.processing.disk_space.min_free_space = self.min_free_space_bytes;
        config.processing.direct_unpack.enabled = self.direct_unpack;
        // Same-title releases can be different acquisitions. Only identical NZB
        // bytes are an engine duplicate; Mydia owns semantic duplicate policy.
        config.processing.duplicate.action = DuplicateAction::Block;
        config.processing.duplicate.methods = vec![DuplicateMethod::NzbHash];
        config.tools.par2_path = Some(self.par2_path);
        config.server.api.bind_address =
            SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), self.api_port);
        config.server.api.api_key = Some(self.api_key);
        config.server.api.cors_enabled = false;
        config.server.api.cors_origins.clear();
        config.server.api.swagger_ui = false;
        // Empty defaults deliberately leave automation and notifications inert.
        // The eventual host starts only the transfer queue and private API.
        Ok(config)
    }

    fn validate(&self) -> Result<(), ConfigError> {
        for (field, path) in [
            ("state_dir", &self.state_dir),
            ("staging_dir", &self.staging_dir),
            ("par2_path", &self.par2_path),
        ] {
            validate_path(field, path)?;
        }
        if self.state_dir.starts_with(&self.staging_dir)
            || self.staging_dir.starts_with(&self.state_dir)
        {
            return Err(ConfigError::OverlappingPaths);
        }
        if self.api_port == 0 {
            return Err(ConfigError::ZeroValue("api_port"));
        }
        if self.max_concurrent_downloads == 0 {
            return Err(ConfigError::ZeroValue("max_concurrent_downloads"));
        }
        if self.speed_limit_bps == Some(0) {
            return Err(ConfigError::ZeroValue("speed_limit_bps"));
        }
        if self.api_key.len() < 32 || self.api_key.bytes().any(|byte| byte.is_ascii_whitespace()) {
            return Err(ConfigError::InvalidApiKey);
        }
        if self.providers.is_empty() {
            return Err(ConfigError::NoProviders);
        }
        let mut ids = HashSet::new();
        for provider in &self.providers {
            if provider.id.trim().is_empty() || !ids.insert(provider.id.trim()) {
                return Err(ConfigError::InvalidProviderId);
            }
            provider.validate()?;
        }
        Ok(())
    }
}

impl Provider {
    fn validate(&self) -> Result<(), ConfigError> {
        if self.host.is_empty()
            || self
                .host
                .chars()
                .any(|ch| ch.is_whitespace() || matches!(ch, '/' | '\\' | '@' | '?' | '#'))
        {
            return Err(ConfigError::InvalidHost);
        }
        if self.port == 0 {
            return Err(ConfigError::ZeroValue("provider port"));
        }
        if self.connections == 0 {
            return Err(ConfigError::ZeroValue("provider connections"));
        }
        match (&self.username, &self.password) {
            (None, None) => Ok(()),
            (Some(user), Some(password)) if !user.trim().is_empty() && !password.is_empty() => {
                Ok(())
            }
            _ => Err(ConfigError::InvalidCredentials),
        }
    }

    fn into_upstream(self) -> ServerConfig {
        ServerConfig {
            host: self.host,
            port: self.port,
            tls: true,
            username: self.username,
            password: self.password,
            connections: self.connections,
            priority: i32::from(self.priority),
            pipeline_depth: 10,
        }
    }
}

fn validate_path(field: &'static str, path: &Path) -> Result<(), ConfigError> {
    if !path.is_absolute()
        || path.parent().is_none()
        || path
            .components()
            .any(|part| matches!(part, Component::ParentDir | Component::CurDir))
    {
        return Err(ConfigError::InvalidPath(field));
    }
    Ok(())
}

// Upstream Config derives Debug including credentials. Do not log the translated
// config. Our input structs redact the complete credential-bearing payload.
impl fmt::Debug for Provider {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Provider").finish_non_exhaustive()
    }
}

impl fmt::Debug for EngineConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("EngineConfig").finish_non_exhaustive()
    }
}
