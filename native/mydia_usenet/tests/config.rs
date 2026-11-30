use mydia_usenet::{ConfigError, EngineConfig};
use serde_json::{Value, json};
use usenet_dl::config::{DuplicateMethod, PostProcess};

fn input() -> Value {
    json!({
        "state_dir": "/config/usenet", "staging_dir": "/data/usenet",
        "api_port": 3031, "api_key": "internal-token-with-at-least-32-bytes",
        "par2_path": "/usr/bin/par2",
        "providers": [{"id": "primary", "host": "news.example.test",
            "username": "private-user", "password": "private-password"}]
    })
}

#[expect(
    clippy::expect_used,
    reason = "Invalid fixture input must fail the test immediately"
)]
fn parse(value: Value) -> EngineConfig {
    serde_json::from_value(value).expect("fixture configuration")
}

#[test]
fn managed_engine_cannot_take_over_acquisition_or_cleanup() {
    let config = parse(input()).into_upstream().unwrap();
    assert!(config.automation.rss_feeds.is_empty());
    assert!(config.automation.watch_folders.is_empty());
    assert!(config.notifications.scripts.is_empty());
    assert!(config.notifications.webhooks.is_empty());
    assert!(config.persistence.categories.is_empty());
    assert!(config.persistence.schedule_rules.is_empty());
    assert_eq!(config.download.default_post_process, PostProcess::Unpack);
    assert!(!config.download.delete_samples);
    assert!(!config.processing.cleanup.enabled);
    assert_eq!(
        config.processing.duplicate.methods,
        vec![DuplicateMethod::NzbHash]
    );
    assert!(config.server.api.bind_address.ip().is_loopback());
    assert!(config.server.api.api_key.is_some());
    assert!(!config.server.api.cors_enabled);
    assert!(!config.server.api.swagger_ui);
    assert!(config.servers.iter().all(|server| server.tls));
}

#[test]
fn upstream_only_features_cannot_be_smuggled_into_config() {
    for field in [
        "scripts",
        "watch_folders",
        "rss_feeds",
        "password_file",
        "tls",
    ] {
        let mut value = input();
        value[field] = json!([]);
        assert!(
            serde_json::from_value::<EngineConfig>(value).is_err(),
            "{field}"
        );
    }
}

#[test]
fn priorities_are_applied_to_engine_order_stably() {
    let mut value = input();
    value["providers"] = json!([
        {"id": "fallback", "host": "backup.test", "priority": 10},
        {"id": "first", "host": "first.test", "priority": 0},
        {"id": "second", "host": "second.test", "priority": 0}
    ]);
    let config = parse(value).into_upstream().unwrap();
    let hosts: Vec<_> = config
        .servers
        .iter()
        .map(|server| server.host.as_str())
        .collect();
    assert_eq!(hosts, ["first.test", "second.test", "backup.test"]);
}

#[test]
fn credentials_are_redacted_from_debug_output() {
    let config = parse(input());
    let debug = format!("{config:?} {:?}", config.providers);
    for secret in ["private-user", "private-password", "internal-token"] {
        assert!(!debug.contains(secret));
    }
}

#[test]
fn provider_identity_and_credentials_are_validated() {
    let mut value = input();
    let duplicate = value["providers"][0].clone();
    value["providers"].as_array_mut().unwrap().push(duplicate);
    assert_eq!(
        parse(value).into_upstream().unwrap_err(),
        ConfigError::InvalidProviderId
    );
    let mut value = input();
    value["providers"][0]["password"] = Value::Null;
    assert_eq!(
        parse(value).into_upstream().unwrap_err(),
        ConfigError::InvalidCredentials
    );
    let mut value = input();
    value["providers"][0]["host"] = json!("https://user:password@news.test");
    assert_eq!(
        parse(value).into_upstream().unwrap_err(),
        ConfigError::InvalidHost
    );
}

#[test]
fn invalid_paths_and_resource_values_are_rejected_before_startup() {
    for path in ["relative", "/", "/data/../config"] {
        let mut value = input();
        value["staging_dir"] = json!(path);
        assert_eq!(
            parse(value).into_upstream().unwrap_err(),
            ConfigError::InvalidPath("staging_dir")
        );
    }
    let mut value = input();
    value["staging_dir"] = json!("/config/usenet/jobs");
    assert_eq!(
        parse(value).into_upstream().unwrap_err(),
        ConfigError::OverlappingPaths
    );
    for field in ["max_concurrent_downloads", "speed_limit_bps", "api_port"] {
        let mut value = input();
        value[field] = json!(0);
        assert!(parse(value).into_upstream().is_err(), "{field}");
    }
    let mut value = input();
    value["api_key"] = json!("short");
    assert_eq!(
        parse(value).into_upstream().unwrap_err(),
        ConfigError::InvalidApiKey
    );
}

#[test]
fn operator_controls_reach_the_engine_without_disabling_disk_checks() {
    let mut value = input();
    value["direct_unpack"] = json!(true);
    value["speed_limit_bps"] = json!(1_048_576);
    value["max_concurrent_downloads"] = json!(2);
    value["min_free_space_bytes"] = json!(123_456);
    let config = parse(value).into_upstream().unwrap();
    assert!(config.processing.direct_unpack.enabled);
    assert!(config.processing.disk_space.enabled);
    assert_eq!(config.processing.disk_space.min_free_space, 123_456);
    assert_eq!(config.download.max_concurrent_downloads, 2);
    assert_eq!(config.download.speed_limit_bps, Some(1_048_576));
}
