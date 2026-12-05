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

#[tokio::test]
async fn fast_fail_is_terminal_not_a_user_pause() {
    let dir = tempfile::tempdir().unwrap();
    let provider = Server::with_faults(true, false, None, 15, 0).await;
    let mut cfg = config(dir.path());
    cfg.servers = vec![provider.config.clone()];
    let engine = support::engine(cfg).await;
    let id = engine
        .add_nzb_content(&nzb(200), "missing", DownloadOptions::default())
        .await
        .unwrap();
    let processor = engine.start_queue_processor();
    let row = terminal(&engine, id).await;
    assert_eq!(row.status, Status::Failed.to_i32());
    assert!(row.error_message.unwrap().contains("no recovery data"));
    assert!(
        provider.requests.load(Ordering::SeqCst) < 200,
        "must stop hopeless plain-file jobs early"
    );
    assert!(engine.db.has_active_pending_articles(id).await.unwrap());
    processor.abort();
    engine.shutdown().await.unwrap();
}

#[tokio::test]
async fn recovery_files_are_not_aborted_from_a_small_sample() {
    let dir = tempfile::tempdir().unwrap();
    let provider = Server::with_faults(true, false, None, 15, 0).await;
    let mut cfg = config(dir.path());
    cfg.servers = vec![provider.config.clone()];
    let engine = support::engine(cfg).await;
    let input = String::from_utf8(nzb(20))
        .unwrap()
        .replace("clip.mkv", "release.par2");
    let id = engine
        .add_nzb_content(
            input.as_bytes(),
            "missing parity",
            DownloadOptions::default(),
        )
        .await
        .unwrap();
    let processor = engine.start_queue_processor();
    let row = terminal(&engine, id).await;
    assert_eq!(row.status, Status::Failed.to_i32());
    assert_eq!(
        engine
            .db
            .count_articles_by_status(id, usenet_dl::db::article_status::FAILED)
            .await
            .unwrap(),
        20
    );
    assert!(!engine.db.has_any_pending_articles(id).await.unwrap());
    processor.abort();
    engine.shutdown().await.unwrap();
}

#[tokio::test]
async fn transient_provider_failure_is_retried_and_completes() {
    let dir = tempfile::tempdir().unwrap();
    let provider = Server::with_faults(false, false, None, 0, 1).await;
    let mut cfg = config(dir.path());
    cfg.servers = vec![provider.config.clone()];
    let engine = support::engine(cfg).await;
    let id = engine
        .add_nzb_content(&nzb(1), "transient", DownloadOptions::default())
        .await
        .unwrap();
    let processor = engine.start_queue_processor();
    let row = terminal(&engine, id).await;
    assert_eq!(row.status, Status::Complete.to_i32(), "{row:?}");
    assert_eq!(provider.requests.load(Ordering::SeqCst), 2);
    processor.abort();
    engine.shutdown().await.unwrap();
}

#[tokio::test]
async fn provider_outage_is_a_resumable_hold_not_missing_content() {
    let dir = tempfile::tempdir().unwrap();
    let primary = Server::with_faults(false, false, None, 0, 100).await;
    let fallback = Server::start(true, false).await;
    let mut cfg = config(dir.path());
    cfg.servers = vec![primary.config.clone(), fallback.config.clone()];
    let engine = support::engine(cfg).await;
    let id = engine
        .add_nzb_content(&nzb(1), "outage", DownloadOptions::default())
        .await
        .unwrap();
    let processor = engine.start_queue_processor();
    let row = tokio::time::timeout(std::time::Duration::from_secs(10), async {
        loop {
            let row = engine.db.get_download(id).await.unwrap().unwrap();
            if row.status == Status::Paused.to_i32() && row.error_message.is_some() {
                break row;
            }
            assert_ne!(
                row.status,
                Status::Failed.to_i32(),
                "an unavailable primary cannot prove the article is missing"
            );
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    assert!(row.error_message.unwrap().contains("provider or storage"));
    assert_eq!(primary.requests.load(Ordering::SeqCst), 3);
    assert_eq!(
        engine
            .db
            .count_articles_by_status(id, usenet_dl::db::article_status::FAILED)
            .await
            .unwrap(),
        0
    );
    processor.abort();
    engine.resume(id).await.unwrap();
    assert!(
        engine
            .db
            .get_download(id)
            .await
            .unwrap()
            .unwrap()
            .error_message
            .is_none()
    );
    engine.shutdown().await.unwrap();
}

#[tokio::test]
#[ignore = "requires sqlite3 for a deterministic lost-checkpoint fixture"]
async fn uncommitted_article_is_retried_instead_of_silently_paused() {
    checkpoint_fixture(1, Status::Complete, 2).await;
}

#[tokio::test]
#[ignore = "requires sqlite3 for a deterministic lost-checkpoint fixture"]
async fn persistent_checkpoint_failure_stops_with_a_resumable_reason() {
    checkpoint_fixture(100, Status::Paused, 3).await;
}

async fn checkpoint_fixture(drops: u32, expected: Status, requests: usize) {
    let dir = tempfile::tempdir().unwrap();
    let provider = Server::start(false, false).await;
    let mut cfg = config(dir.path());
    cfg.servers = vec![provider.config.clone()];
    let db_path = cfg.persistence.database_path.clone();
    let engine = support::engine(cfg).await;
    let id = engine
        .add_nzb_content(&nzb(1), "checkpoint", DownloadOptions::default())
        .await
        .unwrap();
    let sql = format!(
        "CREATE TABLE fixture_checkpoint (remaining INTEGER); INSERT INTO fixture_checkpoint VALUES ({drops}); CREATE TRIGGER drop_checkpoint BEFORE UPDATE OF status ON download_articles WHEN NEW.status=1 AND (SELECT remaining FROM fixture_checkpoint)>0 BEGIN UPDATE fixture_checkpoint SET remaining=remaining-1; SELECT RAISE(IGNORE); END;"
    );
    let setup = std::process::Command::new("sqlite3")
        .arg(db_path)
        .arg(sql)
        .output()
        .unwrap();
    assert!(
        setup.status.success(),
        "{}",
        String::from_utf8_lossy(&setup.stderr)
    );
    let processor = engine.start_queue_processor();
    let row = tokio::time::timeout(std::time::Duration::from_secs(10), async {
        loop {
            let row = engine.db.get_download(id).await.unwrap().unwrap();
            if row.status == expected.to_i32()
                && (expected != Status::Paused || row.error_message.is_some())
            {
                break row;
            }
            assert_ne!(
                row.status,
                Status::Failed.to_i32(),
                "persistence failure must not blacklist a release"
            );
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(provider.requests.load(Ordering::SeqCst), requests);
    if expected == Status::Complete {
        assert_eq!(
            std::fs::read(std::path::Path::new(&row.destination).join("clip.mkv")).unwrap(),
            b"abcdefgh"
        );
    } else {
        assert!(
            row.error_message
                .unwrap()
                .contains("pending articles after retries")
        );
    }
    processor.abort();
    engine.shutdown().await.unwrap();
}

#[tokio::test]
async fn managed_zip_uses_uuid_payload_and_extracted_without_publication_move() {
    use std::io::{Cursor, Write};
    for direct_unpack in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let mut zip = zip::ZipWriter::new(Cursor::new(Vec::new()));
        zip.start_file("Movie.2026.mkv", zip::write::FileOptions::default())
            .unwrap();
        zip.write_all(b"fixture media payload").unwrap();
        let bytes = zip.finish().unwrap().into_inner();
        let provider = Server::with_payload(false, false, Some(bytes)).await;
        let mut settings = config(dir.path());
        settings.servers = vec![provider.config.clone()];
        settings.processing.direct_unpack.enabled = direct_unpack;
        let engine = support::engine(settings).await;
        let nzb = String::from_utf8(nzb(1))
            .unwrap()
            .replace("clip.mkv", "release.zip");
        let owned = dir
            .path()
            .join("staging/12345678-1234-1234-1234-123456789abc");
        let id = engine
            .add_nzb_content(
                nzb.as_bytes(),
                "fixture",
                DownloadOptions {
                    workspace_path: Some(owned.clone()),
                    ..DownloadOptions::default()
                },
            )
            .await
            .unwrap();
        let processor = engine.start_queue_processor();
        let row = terminal(&engine, id).await;
        assert_eq!(row.status, Status::Complete.to_i32(), "{row:?}");
        assert_eq!(
            std::fs::read(std::path::Path::new(&row.destination).join("Movie.2026.mkv")).unwrap(),
            b"fixture media payload"
        );
        assert!(owned.join("payload/release.zip").exists());
        assert_eq!(
            std::path::PathBuf::from(&row.destination),
            owned.join("extracted")
        );
        assert!(!dir.path().join("staging/complete").exists());
        // Reopen the engine to prove path custody does not depend on its event cache.
        processor.abort();
        engine.shutdown().await.unwrap();
        let mut reopened_config = config(dir.path());
        reopened_config.servers = vec![provider.config.clone()];
        let engine = support::engine(reopened_config).await;
        assert_eq!(engine.db.workspace(id).await.unwrap(), Some(owned.clone()));
        let neighbor = dir.path().join("staging/neighbor");
        std::fs::create_dir_all(&neighbor).unwrap();
        std::fs::write(neighbor.join("Movie.2026.mkv"), b"neighbor").unwrap();
        assert!(row.completed_at.is_some());
        engine.cancel(id).await.unwrap();
        assert!(!owned.exists());
        assert!(neighbor.join("Movie.2026.mkv").exists());
        processor.abort();
        engine.shutdown().await.unwrap();
    }
}

#[tokio::test]
async fn same_title_managed_jobs_keep_separate_workspaces_and_respect_file_removal() {
    use std::io::Write;

    let dir = tempfile::tempdir().unwrap();
    let settings = config(dir.path());
    let engine = UsenetDownloader::new(settings.clone()).await.unwrap();
    let mut jobs = Vec::new();

    for (workspace_id, content) in [
        ("12345678-1234-1234-1234-123456789abc", "first"),
        ("12345678-1234-1234-1234-123456789def", "second"),
    ] {
        let workspace = dir.path().join("staging").join(workspace_id);
        let input = String::from_utf8(nzb(1))
            .unwrap()
            .replace("fixture-password", content)
            .replace("clip.mkv", "release.zip");
        let id = engine
            .add_nzb_content(
                input.as_bytes(),
                "same title",
                DownloadOptions {
                    workspace_path: Some(workspace.clone()),
                    ..DownloadOptions::default()
                },
            )
            .await
            .unwrap();
        let payload = workspace.join("payload");
        std::fs::create_dir_all(&payload).unwrap();
        let archive = std::fs::File::create(payload.join("release.zip")).unwrap();
        let mut zip = zip::ZipWriter::new(archive);
        zip.start_file("clip.mkv", zip::write::FileOptions::default())
            .unwrap();
        zip.write_all(content.as_bytes()).unwrap();
        zip.finish().unwrap();

        engine.start_post_processing(id).await.unwrap();
        let row = engine.db.get_download(id).await.unwrap().unwrap();
        assert_eq!(row.status, Status::Complete.to_i32(), "{row:?}");
        assert_eq!(
            std::path::PathBuf::from(&row.destination),
            workspace.join("extracted")
        );
        assert_eq!(
            engine.db.workspace(id).await.unwrap(),
            Some(workspace.clone())
        );
        jobs.push((id, workspace, content));
    }

    assert_ne!(jobs[0].0, jobs[1].0);
    for (id, workspace, content) in &jobs {
        assert_eq!(
            engine.db.get_download(*id).await.unwrap().unwrap().name,
            "same title"
        );
        assert!(workspace.join("payload/release.zip").is_file());
        assert_eq!(
            std::fs::read(workspace.join("extracted/clip.mkv")).unwrap(),
            content.as_bytes()
        );
    }

    engine.remove(jobs[0].0, false).await.unwrap();
    assert!(engine.db.get_download(jobs[0].0).await.unwrap().is_none());
    assert!(jobs[0].1.join("payload/release.zip").is_file());
    assert_eq!(
        std::fs::read(jobs[0].1.join("extracted/clip.mkv")).unwrap(),
        b"first"
    );
    assert!(jobs[1].1.join("payload/release.zip").is_file());
    assert_eq!(
        std::fs::read(jobs[1].1.join("extracted/clip.mkv")).unwrap(),
        b"second"
    );

    engine.remove(jobs[1].0, true).await.unwrap();
    assert!(engine.db.get_download(jobs[1].0).await.unwrap().is_none());
    assert!(!jobs[1].1.exists());
    assert!(jobs[0].1.join("payload/release.zip").is_file());
    assert_eq!(
        std::fs::read(jobs[0].1.join("extracted/clip.mkv")).unwrap(),
        b"first"
    );
    assert!(settings.download.download_dir.is_dir());
    engine.shutdown().await.unwrap();
}

#[tokio::test]
async fn workspace_conflict_cannot_leave_an_unowned_queued_download() {
    let dir = tempfile::tempdir().unwrap();
    let provider = Server::start(false, false).await;
    let mut settings = config(dir.path());
    settings.servers = vec![provider.config.clone()];
    let engine = support::engine(settings).await;
    let owned = dir
        .path()
        .join("staging/12345678-1234-1234-1234-123456789abc");
    let options = DownloadOptions {
        workspace_path: Some(owned.clone()),
        ..DownloadOptions::default()
    };
    let first = engine
        .add_nzb_content(&nzb(1), "first", options.clone())
        .await
        .unwrap();
    let second = String::from_utf8(nzb(1))
        .unwrap()
        .replace("clip.mkv", "other.mkv");
    assert!(
        engine
            .add_nzb_content(second.as_bytes(), "second", options)
            .await
            .is_err()
    );
    let downloads = engine.db.get_all_downloads().await.unwrap();
    assert_eq!(downloads.len(), 1);
    assert_eq!(downloads[0].id, first.0);
    assert_eq!(engine.db.workspace(first).await.unwrap(), Some(owned));
    engine.shutdown().await.unwrap();
}

#[tokio::test]
async fn corrupt_archive_never_reports_completion_or_removes_payload() {
    let dir = tempfile::tempdir().unwrap();
    let provider = Server::with_payload(false, false, Some(b"not a zip archive".to_vec())).await;
    let mut settings = config(dir.path());
    settings.servers = vec![provider.config.clone()];
    let engine = support::engine(settings).await;
    let content = String::from_utf8(nzb(1))
        .unwrap()
        .replace("clip.mkv", "release.zip");
    let owned = dir
        .path()
        .join("staging/12345678-1234-1234-1234-123456789abc");
    let id = engine
        .add_nzb_content(
            content.as_bytes(),
            "corrupt",
            DownloadOptions {
                workspace_path: Some(owned.clone()),
                ..DownloadOptions::default()
            },
        )
        .await
        .unwrap();
    let processor = engine.start_queue_processor();
    let row = terminal(&engine, id).await;
    assert_eq!(row.status, Status::Failed.to_i32(), "{row:?}");
    assert!(row.completed_at.is_none());
    assert!(row.error_message.is_some());
    assert!(owned.join("payload/release.zip").exists());
    processor.abort();
    engine.shutdown().await.unwrap();
}
