#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    reason = "Integration fixture helpers fail immediately on setup or contract errors"
)]

mod support;

use support::{config, nzb};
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
