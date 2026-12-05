use super::*;
use tokio::sync::broadcast::{Receiver, error::TryRecvError};

fn multi_batch_nzb() -> String {
    let mut nzb = nntp_rs::parse_nzb(SAMPLE_NZB).unwrap();
    nzb.files[0].segments = (1..=200)
        .map(|number| nntp_rs::NzbSegment {
            number,
            bytes: 4,
            message_id: format!("part-{number}@fixture.test"),
        })
        .collect();
    nzb.to_xml()
}

async fn assert_no_acquisition(downloader: &UsenetDownloader, events: &mut Receiver<Event>) {
    for table in [
        "downloads",
        "download_workspaces",
        "download_files",
        "download_articles",
        "passwords",
    ] {
        let count: i64 = sqlx::query_scalar(&format!("SELECT COUNT(*) FROM {table}"))
            .fetch_one(downloader.db.pool())
            .await
            .unwrap();
        assert_eq!(count, 0, "failed ingestion left rows in {table}");
    }

    assert!(downloader.queue_state.queue.lock().await.is_empty());
    assert!(matches!(events.try_recv(), Err(TryRecvError::Empty)));

    // Persisted queued rows are also the restart source of truth.
    downloader.restore_queue().await.unwrap();
    assert!(downloader.queue_state.queue.lock().await.is_empty());
}

async fn assert_workspace_can_be_reused(
    downloader: &UsenetDownloader,
    options: DownloadOptions,
    events: &mut Receiver<Event>,
) {
    let workspace = options.workspace_path.clone();
    let id = downloader
        .add_nzb_content(multi_batch_nzb().as_bytes(), "fixture", options)
        .await
        .unwrap();

    assert_eq!(downloader.db.get_all_downloads().await.unwrap().len(), 1);
    assert_eq!(downloader.db.workspace(id).await.unwrap(), workspace);
    assert_eq!(downloader.db.get_download_files(id).await.unwrap().len(), 1);
    assert_eq!(
        downloader.db.get_pending_articles(id).await.unwrap().len(),
        200
    );
    assert_eq!(
        downloader
            .db
            .get_cached_password(id)
            .await
            .unwrap()
            .as_deref(),
        Some("testpass123")
    );
    assert_eq!(downloader.queue_state.queue.lock().await.len(), 1);
    assert!(matches!(events.try_recv(), Ok(Event::Queued { id: queued, .. }) if queued == id));
}

#[tokio::test]
async fn duplicate_message_id_in_later_batch_rolls_back_the_whole_acquisition() {
    let (downloader, temp_dir) = create_test_downloader().await;
    let mut events = downloader.subscribe();
    let options = DownloadOptions {
        workspace_path: Some(temp_dir.path().join("owned")),
        ..DownloadOptions::default()
    };
    // Numbering is valid; the duplicate message ID fails only after the first
    // 166-article INSERT succeeds. This is an independent ingestion regression,
    // not evidence of the cause of a historical live database error.
    let content = multi_batch_nzb().replace("part-167@fixture.test", "part-1@fixture.test");
    nntp_rs::parse_nzb(&content).unwrap().validate().unwrap();
    let error = downloader
        .add_nzb_content(content.as_bytes(), "fixture", options.clone())
        .await
        .unwrap_err();
    assert!(matches!(error, Error::Database(_)));
    assert_no_acquisition(&downloader, &mut events).await;
    assert_workspace_can_be_reused(&downloader, options, &mut events).await;
}

#[tokio::test]
async fn password_failure_rolls_back_files_articles_and_workspace() {
    let (downloader, temp_dir) = create_test_downloader().await;
    let mut events = downloader.subscribe();
    let options = DownloadOptions {
        workspace_path: Some(temp_dir.path().join("owned")),
        ..DownloadOptions::default()
    };
    sqlx::query(
        "CREATE TRIGGER reject_fixture_password BEFORE INSERT ON passwords
         BEGIN SELECT RAISE(ABORT, 'fixture password insert rejected'); END",
    )
    .execute(downloader.db.pool())
    .await
    .unwrap();

    let error = downloader
        .add_nzb_content(multi_batch_nzb().as_bytes(), "fixture", options.clone())
        .await
        .unwrap_err();
    assert!(matches!(error, Error::Database(_)));
    assert_no_acquisition(&downloader, &mut events).await;

    sqlx::query("DROP TRIGGER reject_fixture_password")
        .execute(downloader.db.pool())
        .await
        .unwrap();
    assert_workspace_can_be_reused(&downloader, options, &mut events).await;
}
