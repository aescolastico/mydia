//! Private, authenticated process boundary owned by Mydia.
use axum::{
    Json, Router,
    extract::{DefaultBodyLimit, Path, Query, Request, State},
    http::StatusCode,
    middleware::{self, Next},
    response::Response,
    routing::{get, post},
};
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::io::Write;
use std::{collections::HashMap, sync::Arc};
use tokio::sync::{Mutex, RwLock};
use usenet_dl::{DownloadId, DownloadOptions, Event, Status, UsenetDownloader};

mod api_error;
mod api_files;
mod api_ownership;
use api_error::{ApiResult, failure, invalid_input};

#[cfg(test)]
mod api_tests;

#[derive(Clone, Copy)]
struct Stage {
    name: &'static str,
    percent: Option<f32>,
}

#[derive(Clone)]
struct Host {
    engine: Arc<UsenetDownloader>,
    key: Arc<String>,
    stages: Arc<RwLock<HashMap<i64, Stage>>>,
    mutations: Arc<Mutex<()>>,
    download_root: std::path::PathBuf,
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    // Read secrets from stdin, never argv, logs, or an on-disk config file.
    let mut input = String::new();
    std::io::stdin().read_line(&mut input)?;
    let config: mydia_usenet::EngineConfig = serde_json::from_str(&input)?;
    let testing = std::env::args().any(|arg| arg == "--test");
    let mut config = config.into_upstream()?;
    if testing {
        return test_providers(&config).await;
    }
    let state_dir = config
        .persistence
        .database_path
        .parent()
        .ok_or("invalid state directory")?;
    tokio::fs::create_dir_all(state_dir).await?;
    tokio::fs::create_dir_all(&config.download.download_dir).await?;
    let state_dir = tokio::fs::canonicalize(state_dir).await?;
    let staging_dir = tokio::fs::canonicalize(
        config
            .download
            .temp_dir
            .parent()
            .ok_or("invalid staging directory")?,
    )
    .await?;
    if state_dir.starts_with(&staging_dir) || staging_dir.starts_with(&state_dir) {
        return Err("state and staging overlap".into());
    }
    let state_lock = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(state_dir.join("engine.lock"))?;
    state_lock.try_lock()?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&state_dir, std::fs::Permissions::from_mode(0o700))?;
    }
    config.persistence.database_path = state_dir.join("engine.sqlite3");
    config.download.temp_dir = staging_dir.join("incomplete");
    config.download.download_dir = staging_dir.clone();
    let address = config.server.api.bind_address;
    let key = config
        .server
        .api
        .api_key
        .clone()
        .ok_or("missing authentication")?;
    // Bind before restoring jobs so a port conflict cannot start a second engine.
    let listener = tokio::net::TcpListener::bind(address).await?;
    let engine = Arc::new(UsenetDownloader::new(config).await?);
    let host = Host {
        engine: engine.clone(),
        key: Arc::new(key),
        stages: Arc::default(),
        download_root: staging_dir,
        mutations: Arc::default(),
    };
    track_stages(&host);
    let space_guard = guard_space(engine.clone());
    let processor = engine.start_queue_processor();
    let app = Router::new()
        .route(
            "/health",
            get(|| async { Json(json!({"version":env!("CARGO_PKG_VERSION")})) }),
        )
        .route("/downloads", get(list).post(add))
        .route("/downloads/:id", get(status).delete(remove))
        .route("/downloads/:id/files", get(api_files::list))
        .route("/owners/:id", get(api_ownership::lookup))
        .route("/downloads/:id/pause", post(pause))
        .route("/downloads/:id/resume", post(resume))
        .layer(DefaultBodyLimit::max(32 * 1024 * 1024))
        .layer(middleware::from_fn_with_state(host.clone(), authenticate))
        .with_state(host);
    let (stop_tx, stop_rx) = tokio::sync::oneshot::channel();
    std::thread::spawn(move || {
        let mut line = String::new();
        let _ = std::io::stdin().read_line(&mut line);
        let _ = stop_tx.send(());
    });
    axum::serve(listener, app)
        .with_graceful_shutdown(async {
            tokio::select! { _ = stop_rx => {}, _ = tokio::signal::ctrl_c() => {} }
        })
        .await?;
    space_guard.abort();
    processor.abort();
    engine.shutdown().await?;
    Ok(())
}
async fn authenticate(
    State(host): State<Host>,
    request: Request,
    next: Next,
) -> Result<Response, StatusCode> {
    let provided = request
        .headers()
        .get("authorization")
        .and_then(|v| v.to_str().ok());
    if provided != Some(format!("Bearer {}", host.key).as_str()) {
        return Err(StatusCode::UNAUTHORIZED);
    }
    Ok(next.run(request).await)
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Add {
    nzb: String,
    name: String,
    download_id: String,
    #[serde(default)]
    replace_failed_id: Option<String>,
}
fn valid_download_id(id: &str) -> bool {
    id.len() == 36
        && id.bytes().enumerate().all(|(index, byte)| {
            if [8, 13, 18, 23].contains(&index) {
                byte == b'-'
            } else {
                byte.is_ascii_hexdigit()
            }
        })
}

async fn add(State(host): State<Host>, Json(input): Json<Add>) -> ApiResult {
    let _guard = host.mutations.lock().await;
    if input.name.is_empty() || input.name.contains(['/', '\\']) {
        return Err(invalid_input(
            "invalid_name",
            "Download title is empty or contains a path separator",
        ));
    }
    if !valid_download_id(&input.download_id) {
        return Err(invalid_input(
            "invalid_download_id",
            "A valid Mydia download UUID is required",
        ));
    }
    let workspace = host.download_root.join(&input.download_id);
    let hash = format!("{:x}", Sha256::digest(input.nzb.as_bytes()));
    if let Some(row) = host
        .engine
        .db
        .get_all_downloads()
        .await
        .map_err(failure)?
        .into_iter()
        .find(|row| row.nzb_hash.as_deref() == Some(hash.as_str()))
    {
        let owner = host
            .engine
            .db
            .workspace(DownloadId(row.id))
            .await
            .map_err(failure)?;
        if owner.as_ref() == Some(&workspace) {
            return Ok(Json(json!({"id":row.id.to_string()})));
        }
        let state = Status::from_i32(row.status);
        if state == Status::Failed
            && input.replace_failed_id.as_deref() == Some(row.id.to_string().as_str())
        {
            // Mydia confirmed there is no tracked owner. Only this exact failed
            // job may be retired, while holding the same lock as resume/remove.
            // Preserve its files; the replacement gets its own UUID workspace.
            host.engine
                .remove(DownloadId(row.id), false)
                .await
                .map_err(failure)?;
            host.stages.write().await.remove(&row.id);
        } else {
            let owner_id = owner
                .as_ref()
                .and_then(|path| path.file_name())
                .and_then(|name| name.to_str())
                .filter(|id| valid_download_id(id));
            return Err((
                StatusCode::CONFLICT,
                Json(json!({
                    "code": "acquisition_conflict",
                    "error": "This NZB already belongs to another download; remove that download before grabbing it again",
                    "existing_id": row.id.to_string(), "owner_download_id": owner_id,
                    "state": state
                })),
            ));
        }
    }
    let id = host
        .engine
        .add_nzb_content(
            input.nzb.as_bytes(),
            &input.name,
            DownloadOptions {
                workspace_path: Some(workspace),
                ..DownloadOptions::default()
            },
        )
        .await
        .map_err(failure)?;
    Ok(Json(json!({"id":id.0.to_string()})))
}
async fn list(State(host): State<Host>) -> ApiResult {
    let mut rows = Vec::new();
    for row in host.engine.db.get_all_downloads().await.map_err(failure)? {
        rows.push(snapshot(&host, row).await);
    }
    Ok(Json(json!(rows)))
}
async fn status(State(host): State<Host>, Path(id): Path<i64>) -> ApiResult {
    let row = host
        .engine
        .db
        .get_download(DownloadId(id))
        .await
        .map_err(failure)?
        .ok_or((
            StatusCode::NOT_FOUND,
            Json(json!({"error":"Download not found"})),
        ))?;
    Ok(Json(snapshot(&host, row).await))
}
async fn snapshot(host: &Host, row: usenet_dl::db::Download) -> Value {
    let stage = host
        .stages
        .read()
        .await
        .get(&row.id)
        .copied()
        .unwrap_or(Stage {
            name: "verifying",
            percent: None,
        });
    let status = Status::from_i32(row.status);
    json!({"id":row.id.to_string(), "name":row.name, "state":status,
        "stage":if status == Status::Processing { Some(stage.name) } else { None },
        "stage_percent": if status == Status::Processing { stage.percent } else { None },
        "progress": row.progress, "size":row.size_bytes, "downloaded":row.downloaded_bytes,
        "speed":if status == Status::Downloading { row.speed_bps } else { 0 }, "path":if status == Status::Complete { Some(row.destination) } else { None },
        "error":row.error_message, "added_at":row.created_at, "completed_at":row.completed_at})
}
async fn pause(State(host): State<Host>, Path(id): Path<i64>) -> ApiResult {
    let _guard = host.mutations.lock().await;
    host.engine.pause(DownloadId(id)).await.map_err(failure)?;
    Ok(Json(json!({"ok":true})))
}
async fn resume(State(host): State<Host>, Path(id): Path<i64>) -> ApiResult {
    let _guard = host.mutations.lock().await;
    host.engine.resume(DownloadId(id)).await.map_err(failure)?;
    Ok(Json(json!({"ok":true})))
}
#[derive(Deserialize)]
struct Remove {
    #[serde(default)]
    delete_files: bool,
    #[serde(default)]
    only_failed: bool,
}
async fn remove(
    State(host): State<Host>,
    Path(id): Path<i64>,
    Query(options): Query<Remove>,
) -> ApiResult {
    let _guard = host.mutations.lock().await;
    if options.only_failed {
        let row = host
            .engine
            .db
            .get_download(DownloadId(id))
            .await
            .map_err(failure)?;
        match row {
            None => return Ok(Json(json!({"ok":true, "removed":false}))),
            Some(row) if row.status != Status::Failed.to_i32() => {
                return Ok(Json(json!({"ok":true, "removed":false})));
            }
            _ => {}
        }
    }
    host.engine
        .remove(DownloadId(id), options.delete_files)
        .await
        .map_err(failure)?;
    host.stages.write().await.remove(&id);
    Ok(Json(json!({"ok":true})))
}

async fn test_providers(config: &usenet_dl::Config) -> Result<(), Box<dyn std::error::Error>> {
    let mut results = Vec::new();
    for server in &config.servers {
        let pool = nntp_rs::NntpPool::new(server.clone().into(), 1).await;
        let ok = match pool {
            Ok(pool) => matches!(
                tokio::time::timeout(std::time::Duration::from_secs(15), pool.get()).await,
                Ok(Ok(_))
            ),
            Err(_) => false,
        };
        results.push(ok);
    }
    writeln!(
        std::io::stdout(),
        "{}",
        json!({"providers": results, "ok": results.iter().all(|ok| *ok)})
    )?;
    Ok(())
}

fn track_stages(host: &Host) {
    let mut events = host.engine.subscribe();
    let stages = host.stages.clone();
    tokio::spawn(async move {
        loop {
            match events.recv().await {
                Ok(event) => {
                    let stage = match event {
                        Event::Verifying { id, .. } => Some((id, "verifying", None)),
                        Event::Repairing { id, .. } => Some((id, "repairing", None)),
                        Event::Extracting { id, percent, .. } => {
                            Some((id, "extracting", Some(percent)))
                        }
                        Event::Complete { id, .. } => Some((id, "complete", Some(100.0))),
                        _ => None,
                    };
                    if let Some((id, stage, percent)) = stage {
                        stages.write().await.insert(
                            id.0,
                            Stage {
                                name: stage,
                                percent,
                            },
                        );
                    }
                }
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {}
                Err(_) => break,
            }
        }
    });
}

fn guard_space(guard_engine: Arc<UsenetDownloader>) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        loop {
            tokio::time::sleep(std::time::Duration::from_secs(2)).await;
            let config = guard_engine.get_config();
            let low = usenet_dl::utils::get_available_space(&config.download.download_dir)
                .map_or(true, |free| {
                    free < config.processing.disk_space.min_free_space
                });
            if low && let Ok(rows) = guard_engine.db.get_all_downloads().await {
                for row in rows {
                    if matches!(
                        Status::from_i32(row.status),
                        Status::Downloading | Status::Queued
                    ) {
                        let id = DownloadId(row.id);
                        if guard_engine.pause(id).await.is_ok() {
                            let _ = guard_engine
                                .db
                                .set_error(id, "Low disk space; free space and resume")
                                .await;
                        }
                    }
                }
            }
        }
    })
}
