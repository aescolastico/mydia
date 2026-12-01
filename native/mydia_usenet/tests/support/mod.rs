use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use mydia_usenet::EngineConfig;
use serde_json::json;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;
use tokio::task::{JoinHandle, JoinSet};
use tokio_rustls::{TlsAcceptor, rustls};
use usenet_dl::config::{Config, ServerConfig};
use usenet_dl::{DownloadId, Status, UsenetDownloader};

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
    // Test-only transport: never connect to a public provider or require an account.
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

pub struct Server {
    pub config: ServerConfig,
    pub requests: Arc<AtomicUsize>,
    task: JoinHandle<()>,
}

impl Server {
    pub async fn start(missing: bool, multipart: bool) -> Self {
        Self::with_payload(missing, multipart, None).await
    }
    pub async fn with_payload(missing: bool, multipart: bool, payload: Option<Vec<u8>>) -> Self {
        Self::with_faults(missing, multipart, payload, 0, 0).await
    }
    pub async fn with_faults(
        missing: bool,
        multipart: bool,
        payload: Option<Vec<u8>>,
        delay_ms: u64,
        transient_requests: usize,
    ) -> Self {
        let payload = payload.map(Arc::new);
        let _ = rustls::crypto::ring::default_provider().install_default();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let requests = Arc::new(AtomicUsize::new(0));
        let count = requests.clone();
        let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
        let tls = rustls::ServerConfig::builder()
            .with_no_client_auth()
            .with_single_cert(
                vec![cert.cert.der().clone()],
                rustls::pki_types::PrivatePkcs8KeyDer::from(cert.key_pair.serialize_der()).into(),
            )
            .unwrap();
        let acceptor = TlsAcceptor::from(Arc::new(tls));
        let task = tokio::spawn(async move {
            let mut connections = JoinSet::new();
            loop {
                tokio::select! {
                    accepted = listener.accept() => {
                        let Ok((stream, _)) = accepted else { break };
                        let count = count.clone();
                        let acceptor = acceptor.clone();
                        let payload = payload.clone();
                        connections.spawn(async move {
                            if let Ok(stream) = acceptor.accept(stream).await {
                                let _ = serve(stream, missing, multipart, count, payload, delay_ms, transient_requests).await;
                            }
                        });
                    }
                    _ = connections.join_next(), if !connections.is_empty() => {}
                }
            }
        });
        Self {
            config: ServerConfig {
                host: "127.0.0.1".into(),
                port,
                tls: true,
                username: None,
                password: None,
                connections: 1,
                priority: 0,
                pipeline_depth: 1,
            },
            requests,
            task,
        }
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        self.task.abort();
    }
}

async fn serve(
    stream: tokio_rustls::server::TlsStream<tokio::net::TcpStream>,
    missing: bool,
    multipart: bool,
    requests: Arc<AtomicUsize>,
    payload: Option<Arc<Vec<u8>>>,
    delay_ms: u64,
    transient_requests: usize,
) -> std::io::Result<()> {
    let (reader, mut writer) = tokio::io::split(stream);
    let mut lines = BufReader::new(reader).lines();
    writer.write_all(b"200 fixture ready\r\n").await?;
    while let Some(line) = lines.next_line().await? {
        let verb = line.split_whitespace().next().unwrap_or("");
        match verb {
            "AUTHINFO" if line.starts_with("AUTHINFO USER") => {
                writer.write_all(b"381 password required\r\n").await?;
            }
            "AUTHINFO" => writer.write_all(b"281 authenticated\r\n").await?,
            "CAPABILITIES" => {
                writer
                    .write_all(b"101 capabilities\r\nVERSION 2\r\nREADER\r\n.\r\n")
                    .await?;
            }
            "MODE" => writer.write_all(b"200 reader ready\r\n").await?,
            "DATE" => writer.write_all(b"111 20261129000000\r\n").await?,
            "BODY" | "ARTICLE" => {
                let request = requests.fetch_add(1, Ordering::SeqCst);
                tokio::time::sleep(Duration::from_millis(delay_ms)).await;
                if request < transient_requests {
                    writer
                        .write_all(b"400 temporary service failure\r\n")
                        .await?;
                } else if missing {
                    writer.write_all(b"430 no such article\r\n").await?;
                } else {
                    let code = if verb == "BODY" { "222" } else { "220" };
                    writer
                        .write_all(format!("{code} 0 <part@fixture.test> article\r\n").as_bytes())
                        .await?;
                    if verb == "ARTICLE" {
                        writer.write_all(b"Subject: fixture\r\n\r\n").await?;
                    }
                    let body = match &payload {
                        Some(payload) => encode_article(payload),
                        None => article(multipart, line.contains("part-2")),
                    };
                    writer.write_all(&body).await?;
                    writer.write_all(b".\r\n").await?;
                }
            }
            "QUIT" => {
                writer.write_all(b"205 goodbye\r\n").await?;
                break;
            }
            _ => writer.write_all(b"500 unsupported command\r\n").await?,
        }
    }
    Ok(())
}

fn article(multipart: bool, second: bool) -> Vec<u8> {
    let (header, bytes): (String, &[u8]) = if multipart {
        let (part, begin, end, bytes): (u8, u8, u8, &[u8]) = if second {
            (2, 5, 8, b"efgh")
        } else {
            (1, 1, 4, b"abcd")
        };
        (
            format!(
                "=ybegin part={part} total=2 line=128 size=8 name=clip.mkv\r\n=ypart begin={begin} end={end}\r\n"
            ),
            bytes,
        )
    } else {
        (
            "=ybegin line=128 size=8 name=clip.mkv\r\n".into(),
            b"abcdefgh",
        )
    };
    let mut body = header.into_bytes();
    for &byte in bytes {
        let encoded = byte.wrapping_add(42);
        if [0, 10, 13, 61].contains(&encoded) {
            body.extend([b'=', encoded.wrapping_add(64)]);
        } else {
            body.push(encoded);
        }
    }
    body.extend(format!("\r\n=yend size={}\r\n", bytes.len()).bytes());
    body
}

pub async fn terminal(engine: &UsenetDownloader, id: DownloadId) -> usenet_dl::db::Download {
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let row = engine.db.get_download(id).await.unwrap().unwrap();
            if [Status::Complete.to_i32(), Status::Failed.to_i32()].contains(&row.status) {
                break row;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap_or_else(|error| panic!("engine did not finish: {error}"))
}

pub async fn engine(config: Config) -> UsenetDownloader {
    let mut pools = Vec::new();
    for server in &config.servers {
        let mut transport: nntp_rs::ServerConfig = server.clone().into();
        // Isolated loopback fixture only. Production has no insecure TLS setting.
        transport.allow_insecure_tls = true;
        pools.push(nntp_rs::NntpPool::new(transport, 1).await.unwrap());
    }
    UsenetDownloader::with_pools(config, pools).await.unwrap()
}

fn encode_article(bytes: &[u8]) -> Vec<u8> {
    let mut body =
        format!("=ybegin line=128 size={} name=release.zip\r\n", bytes.len()).into_bytes();
    for &byte in bytes {
        let encoded = byte.wrapping_add(42);
        if [0, 10, 13, 61].contains(&encoded) {
            body.extend([b'=', encoded.wrapping_add(64)]);
        } else {
            body.push(encoded);
        }
    }
    body.extend(format!("\r\n=yend size={}\r\n", bytes.len()).bytes());
    body
}
