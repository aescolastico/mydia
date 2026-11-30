#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    reason = "Integration fixture helpers fail immediately on setup or contract errors"
)]

mod support;

use std::sync::atomic::Ordering;
use support::{Server, config, nzb, terminal};
use usenet_dl::{DownloadOptions, Status, UsenetDownloader};

#[tokio::test]
async fn extracts_zip_to_staging_and_keeps_archive_until_mydia_cleanup() {
    use std::io::Write;
    let dir = tempfile::tempdir().unwrap();
    let engine = UsenetDownloader::new(config(dir.path())).await.unwrap();
    let id = engine
        .add_nzb_content(&nzb(1), "fixture", DownloadOptions::default())
        .await
        .unwrap();
    let archive = dir.path().join("release.zip");
    let mut zip = zip::ZipWriter::new(std::fs::File::create(&archive).unwrap());
    zip.start_file("clip.mkv", zip::write::FileOptions::default())
        .unwrap();
    zip.write_all(b"fixture media").unwrap();
    zip.finish().unwrap();
    let passwords =
        usenet_dl::extraction::PasswordList::collect(None, None, None, None, true).await;
    let output = dir.path().join("extracted");
    std::fs::create_dir(&output).unwrap();
    usenet_dl::extraction::extract_archive(id, &archive, &output, &passwords, &engine.db)
        .await
        .unwrap();
    assert_eq!(
        std::fs::read(output.join("clip.mkv")).unwrap(),
        b"fixture media"
    );
    assert!(archive.exists());
    engine.shutdown().await.unwrap();
}

#[tokio::test]
#[ignore = "requires the packaged par2 executable; run explicitly in the release-toolchain container"]
async fn repairs_corrupted_bytes_with_real_par2() {
    use usenet_dl::ParityHandler;
    let dir = tempfile::tempdir().unwrap();
    let media = dir.path().join("clip.mkv");
    let original = b"fixture media bytes".repeat(256);
    std::fs::write(&media, &original).unwrap();
    let output = std::process::Command::new("par2")
        .current_dir(dir.path())
        .args(["c", "-q", "-s64", "-r25", "release.par2", "clip.mkv"])
        .output()
        .expect("par2 must be packaged for this test");
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let mut damaged = original.clone();
    damaged[..64].fill(0);
    std::fs::write(&media, damaged).unwrap();
    let handler = usenet_dl::CliParityHandler::from_path().unwrap();
    let parity = dir.path().join("release.par2");
    let verified = handler.verify(&parity).await.unwrap();
    assert!(!verified.is_complete);
    assert!(verified.repairable, "{verified:?}");
    assert!(handler.repair(&parity).await.unwrap().success);
    assert_eq!(std::fs::read(&media).unwrap(), original);
    assert!(handler.verify(&parity).await.unwrap().is_complete);
}

#[tokio::test]
#[ignore = "requires the packaged 7z executable; run explicitly in the release-toolchain container"]
async fn nzb_password_unlocks_7z_and_wrong_password_fails() {
    let dir = tempfile::tempdir().unwrap();
    let engine = UsenetDownloader::new(config(dir.path())).await.unwrap();
    let id = engine
        .add_nzb_content(&nzb(1), "fixture", DownloadOptions::default())
        .await
        .unwrap();
    std::fs::write(dir.path().join("clip.mkv"), b"fixture media").unwrap();
    let created = std::process::Command::new("7z")
        .current_dir(dir.path())
        .args(["a", "-pfixture-password", "release.7z", "clip.mkv"])
        .output()
        .unwrap();
    assert!(created.status.success());
    let archive = dir.path().join("release.7z");
    let output = dir.path().join("extracted");
    std::fs::create_dir(&output).unwrap();
    let wrong =
        usenet_dl::extraction::PasswordList::collect(None, None, Some("wrong"), None, false).await;
    assert!(
        usenet_dl::extraction::extract_archive(id, &archive, &output, &wrong, &engine.db)
            .await
            .is_err()
    );
    let password = engine.db.get_cached_password(id).await.unwrap().unwrap();
    let correct =
        usenet_dl::extraction::PasswordList::collect(None, None, Some(&password), None, true).await;
    usenet_dl::extraction::extract_archive(id, &archive, &output, &correct, &engine.db)
        .await
        .unwrap();
    assert_eq!(
        std::fs::read(output.join("clip.mkv")).unwrap(),
        b"fixture media"
    );
    engine.shutdown().await.unwrap();
}

#[tokio::test]
async fn queue_identity_pause_and_nzb_password_survive_restart() {
    let dir = tempfile::tempdir().unwrap();
    let config = config(dir.path());
    let engine = UsenetDownloader::new(config.clone()).await.unwrap();
    let id = engine
        .add_nzb_content(&nzb(1), "fixture", DownloadOptions::default())
        .await
        .unwrap();
    engine.pause(id).await.unwrap();
    engine.shutdown().await.unwrap();
    drop(engine);
    let restored = UsenetDownloader::new(config).await.unwrap();
    let row = restored.db.get_download(id).await.unwrap().unwrap();
    assert_eq!(row.status, Status::Paused.to_i32());
    assert_eq!(
        restored
            .db
            .get_cached_password(id)
            .await
            .unwrap()
            .as_deref(),
        Some("fixture-password")
    );
    restored.resume(id).await.unwrap();
    assert_eq!(
        restored.db.get_download(id).await.unwrap().unwrap().status,
        Status::Queued.to_i32()
    );
    restored.shutdown().await.unwrap();
}

#[tokio::test]
async fn downloads_real_yenc_and_only_completes_after_processing() {
    let dir = tempfile::tempdir().unwrap();
    let provider = Server::start(false, false).await;
    let mut config = config(dir.path());
    config.servers = vec![provider.config.clone()];
    let engine = support::engine(config).await;
    let id = engine
        .add_nzb_content(&nzb(1), "fixture", DownloadOptions::default())
        .await
        .unwrap();
    let processor = engine.start_queue_processor();
    let row = terminal(&engine, id).await;
    assert_eq!(row.status, Status::Complete.to_i32(), "{row:?}");
    assert!(provider.requests.load(Ordering::SeqCst) > 0);
    let output = std::path::Path::new(&row.destination).join("clip.mkv");
    assert_eq!(std::fs::read(output).unwrap(), b"abcdefgh");
    processor.abort();
    engine.shutdown().await.unwrap();
}

#[tokio::test]
async fn missing_article_is_fetched_from_fallback_provider() {
    let dir = tempfile::tempdir().unwrap();
    let primary = Server::start(true, false).await;
    let fallback = Server::start(false, false).await;
    let mut config = config(dir.path());
    config.servers = vec![primary.config.clone(), fallback.config.clone()];
    let engine = support::engine(config).await;
    let id = engine
        .add_nzb_content(&nzb(1), "fixture", DownloadOptions::default())
        .await
        .unwrap();
    let processor = engine.start_queue_processor();
    let row = terminal(&engine, id).await;
    processor.abort();
    engine.shutdown().await.unwrap();
    assert!(primary.requests.load(Ordering::SeqCst) > 0);
    assert!(
        fallback.requests.load(Ordering::SeqCst) > 0,
        "fallback must be tried after primary returns 430"
    );
    assert_eq!(row.status, Status::Complete.to_i32(), "{row:?}");
}

#[tokio::test]
async fn resume_preserves_bytes_of_already_downloaded_articles() {
    let dir = tempfile::tempdir().unwrap();
    let mut config = config(dir.path());
    let engine = UsenetDownloader::new(config.clone()).await.unwrap();
    let id = engine
        .add_nzb_content(&nzb(2), "fixture", DownloadOptions::default())
        .await
        .unwrap();
    let articles = engine.db.get_articles(id).await.unwrap();
    let first = articles
        .iter()
        .find(|article| article.segment_number == 1)
        .unwrap();
    engine
        .db
        .update_article_status(first.id, usenet_dl::db::article_status::DOWNLOADED)
        .await
        .unwrap();
    let partial = config.download.temp_dir.join(format!("download_{id}"));
    std::fs::create_dir_all(&partial).unwrap();
    std::fs::write(partial.join("clip.mkv"), b"abcd\0\0\0\0").unwrap();
    engine.shutdown().await.unwrap();
    drop(engine);

    let provider = Server::start(false, true).await;
    config.servers = vec![provider.config.clone()];
    let restored = support::engine(config).await;
    let processor = restored.start_queue_processor();
    let row = terminal(&restored, id).await;
    processor.abort();
    restored.shutdown().await.unwrap();
    assert_eq!(row.status, Status::Complete.to_i32(), "{row:?}");
    assert_eq!(
        provider.requests.load(Ordering::SeqCst),
        1,
        "completed articles should not be fetched again"
    );
    assert_eq!(
        std::fs::read(std::path::Path::new(&row.destination).join("clip.mkv")).unwrap(),
        b"abcdefgh"
    );
}

#[tokio::test]
async fn nzb_zip_transfer_extracts_before_completion_and_retains_owned_files() {
    use std::io::{Cursor, Write};
    for direct_unpack in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let mut zip = zip::ZipWriter::new(Cursor::new(Vec::new()));
        zip.start_file("Movie.2026.mkv", zip::write::FileOptions::default())
            .unwrap();
        zip.write_all(b"fixture media payload").unwrap();
        let bytes = zip.finish().unwrap().into_inner();
        let provider = Server::with_payload(false, false, Some(bytes)).await;
        let mut config = config(dir.path());
        config.servers = vec![provider.config.clone()];
        config.processing.direct_unpack.enabled = direct_unpack;
        let engine = support::engine(config).await;
        let nzb = String::from_utf8(nzb(1))
            .unwrap()
            .replace("clip.mkv", "release.zip");
        let id = engine
            .add_nzb_content(nzb.as_bytes(), "fixture", DownloadOptions::default())
            .await
            .unwrap();
        let processor = engine.start_queue_processor();
        let row = terminal(&engine, id).await;
        assert_eq!(row.status, Status::Complete.to_i32(), "{row:?}");
        assert_eq!(
            std::fs::read(std::path::Path::new(&row.destination).join("Movie.2026.mkv")).unwrap(),
            b"fixture media payload"
        );
        let owned = dir.path().join(format!("staging/incomplete/download_{id}"));
        assert!(owned.join("release.zip").exists());
        assert!(row.completed_at.is_some());
        engine.cancel(id).await.unwrap();
        assert!(!owned.exists());
        processor.abort();
        engine.shutdown().await.unwrap();
    }
}

#[tokio::test]
async fn missing_articles_without_parity_are_terminal_and_files_are_kept() {
    let dir = tempfile::tempdir().unwrap();
    let provider = Server::start(true, false).await;
    let mut config = config(dir.path());
    config.servers = vec![provider.config.clone()];
    let engine = support::engine(config).await;
    let id = engine
        .add_nzb_content(&nzb(1), "fixture", DownloadOptions::default())
        .await
        .unwrap();
    let processor = engine.start_queue_processor();
    let row = terminal(&engine, id).await;
    assert_eq!(row.status, Status::Failed.to_i32());
    assert!(
        dir.path()
            .join(format!("staging/incomplete/download_{id}"))
            .exists()
    );
    processor.abort();
    engine.shutdown().await.unwrap();
}

#[tokio::test]
async fn pause_and_cancel_interrupt_a_stalled_provider_handshake() {
    use std::sync::Arc;
    use std::time::Duration;
    let dir = tempfile::tempdir().unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        tokio::time::sleep(Duration::from_mins(1)).await;
        drop(socket);
    });
    let mut cfg = config(dir.path());
    cfg.servers.push(usenet_dl::config::ServerConfig {
        host: "127.0.0.1".into(),
        port,
        tls: true,
        username: None,
        password: None,
        connections: 1,
        priority: 0,
        pipeline_depth: 1,
    });
    let engine = Arc::new(UsenetDownloader::new(cfg).await.unwrap());
    let id = engine
        .add_nzb_content(&nzb(1), "stalled", DownloadOptions::default())
        .await
        .unwrap();
    let processor = engine.start_queue_processor();
    tokio::time::sleep(Duration::from_millis(200)).await;
    tokio::time::timeout(Duration::from_secs(2), engine.pause(id))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        engine.db.get_download(id).await.unwrap().unwrap().status,
        Status::Paused.to_i32()
    );
    engine.resume(id).await.unwrap();
    tokio::time::sleep(Duration::from_millis(200)).await;
    tokio::time::timeout(Duration::from_secs(2), engine.remove(id, true))
        .await
        .unwrap()
        .unwrap();
    assert!(engine.db.get_download(id).await.unwrap().is_none());
    processor.abort();
    server.abort();
    engine.shutdown().await.unwrap();
}
