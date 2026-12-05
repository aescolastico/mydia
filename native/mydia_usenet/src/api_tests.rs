#![allow(clippy::unwrap_used, reason = "Test setup and contract assertions")]

use super::*;

const OWNER: &str = "11111111-1111-4111-8111-111111111111";
const REPLACEMENT: &str = "22222222-2222-4222-8222-222222222222";
const NZB: &str = r#"<?xml version="1.0"?><nzb xmlns="http://www.newzbin.com/DTD/2003/nzb">
<file poster="fixture@test" date="1700000000" subject='"clip.mkv" yEnc'>
<groups><group>alt.binaries.test</group></groups><segments>
<segment bytes="4" number="1">part-1@fixture.test</segment>
</segments></file></nzb>"#;

async fn host(root: &std::path::Path) -> Host {
    let mut config = usenet_dl::Config::default();
    config.servers.clear();
    config.persistence.database_path = root.join("state/engine.sqlite3");
    config.download.download_dir = root.join("staging");
    config.download.temp_dir = root.join("staging/incomplete");
    config.processing.disk_space.enabled = false;
    Host {
        engine: Arc::new(UsenetDownloader::new(config).await.unwrap()),
        key: Arc::new("test-key".into()),
        stages: Arc::default(),
        mutations: Arc::default(),
        download_root: root.join("staging"),
    }
}

fn input(owner: &str, replace: Option<String>) -> Json<Add> {
    Json(Add {
        nzb: NZB.into(),
        name: "fixture".into(),
        download_id: owner.into(),
        replace_failed_id: replace,
    })
}

#[tokio::test]
async fn same_owner_is_idempotent_and_other_owners_cannot_take_active_jobs() {
    let dir = tempfile::tempdir().unwrap();
    let host = host(dir.path()).await;
    let Json(first) = add(State(host.clone()), input(OWNER, None)).await.unwrap();
    let Json(replay) = add(State(host.clone()), input(OWNER, None)).await.unwrap();
    assert_eq!(first, replay);
    let id = first["id"].as_str().unwrap().to_string();

    let (status, Json(error)) = add(State(host.clone()), input(REPLACEMENT, Some(id.clone())))
        .await
        .unwrap_err();
    assert_eq!(status, StatusCode::CONFLICT);
    assert_eq!(error["code"], "acquisition_conflict");
    assert_eq!(error["existing_id"], id);
    assert_eq!(error["owner_download_id"], OWNER);
    assert_eq!(error["state"], "queued");
    assert_eq!(host.engine.db.get_all_downloads().await.unwrap().len(), 1);
    host.engine.shutdown().await.unwrap();
}

#[tokio::test]
async fn only_an_explicit_matching_failed_job_can_be_replaced_and_its_files_survive() {
    for managed in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let host = host(dir.path()).await;
        let old = host
            .engine
            .add_nzb_content(
                NZB.as_bytes(),
                "fixture",
                DownloadOptions {
                    workspace_path: managed.then(|| host.download_root.join(OWNER)),
                    ..DownloadOptions::default()
                },
            )
            .await
            .unwrap();
        host.engine
            .db
            .update_status(old, Status::Failed.to_i32())
            .await
            .unwrap();
        let old_path = host
            .engine
            .db
            .payload_path(old, &host.download_root.join("incomplete"))
            .await
            .unwrap();
        std::fs::create_dir_all(&old_path).unwrap();
        std::fs::write(old_path.join("evidence.rar"), b"retained bytes").unwrap();

        for replacement in [None, Some("9999".into())] {
            let (status, Json(error)) = add(State(host.clone()), input(REPLACEMENT, replacement))
                .await
                .unwrap_err();
            assert_eq!(status, StatusCode::CONFLICT);
            assert_eq!(error["state"], "failed");
            assert_eq!(
                error["owner_download_id"],
                if managed { json!(OWNER) } else { Value::Null }
            );
        }

        let Json(replacement) = add(
            State(host.clone()),
            input(REPLACEMENT, Some(old.0.to_string())),
        )
        .await
        .unwrap();
        let new = DownloadId(replacement["id"].as_str().unwrap().parse().unwrap());
        assert_ne!(new, old);
        assert!(host.engine.db.get_download(old).await.unwrap().is_none());
        assert_eq!(
            host.engine.db.workspace(new).await.unwrap(),
            Some(host.download_root.join(REPLACEMENT))
        );
        assert_eq!(
            std::fs::read(old_path.join("evidence.rar")).unwrap(),
            b"retained bytes"
        );
        assert_eq!(host.engine.db.get_all_downloads().await.unwrap().len(), 1);
        host.engine.shutdown().await.unwrap();
    }
}
