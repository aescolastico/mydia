use mydia_usenet::EngineConfig;
use serde_json::json;
use usenet_dl::config::Config;

pub fn config(root: &std::path::Path) -> Config {
    std::fs::create_dir_all(root.join("state")).unwrap();
    let input: EngineConfig = serde_json::from_value(json!({
        "state_dir": root.join("state"), "staging_dir": root.join("staging"),
        "api_port": 3031, "api_key": "fixture-key-with-at-least-32-bytes",
        "par2_path": "/usr/bin/par2", "min_free_space_bytes": 0,
        "providers": [{"id": "fixture", "host": "fixture.invalid"}]
    }))
    .unwrap();
    let mut config = input.into_upstream().unwrap();
    // Queue/extraction tests use no providers; these do not prove NNTP transfer behavior.
    config.servers.clear();
    config
}

pub fn nzb(parts: usize) -> Vec<u8> {
    use std::fmt::Write;
    let mut segments = String::new();
    for part in 1..=parts {
        write!(
            segments,
            "<segment bytes=\"4\" number=\"{part}\">part-{part}@fixture.test</segment>"
        )
        .unwrap();
    }
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<nzb xmlns="http://www.newzbin.com/DTD/2003/nzb">
<head><meta type="password">fixture-password</meta></head>
<file poster="fixture@test" date="1700000000" subject='"clip.mkv" yEnc'>
<groups><group>alt.binaries.test</group></groups><segments>{segments}</segments>
</file></nzb>"#
    )
    .into_bytes()
}
