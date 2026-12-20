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

#[tokio::test]
async fn historical_file_hints_preserve_owned_source_paths_and_hide_raw_subjects() {
    let dir = tempfile::tempdir().unwrap();
    let host = host(dir.path()).await;
    let mut request = input(OWNER, None);
    request.nzb = NZB.replace(
        "\"clip.mkv\" yEnc",
        "[Our.Living.World.S01E02.2160p.mkv] - \"\" yEnc",
    );
    let Json(added) = add(State(host.clone()), request).await.unwrap();
    let id = DownloadId(added["id"].as_str().unwrap().parse().unwrap());
    host.engine
        .db
        .rename_download_file(id, 0, "file_opaque")
        .await
        .unwrap();
    let source = host.download_root.join(OWNER).join("payload/file_opaque");
    std::fs::create_dir_all(source.parent().unwrap()).unwrap();
    std::fs::write(&source, b"retained payload").unwrap();

    let Json(manifest) = api_files::list(State(host.clone()), Path(id.0))
        .await
        .unwrap();
    assert_eq!(
        manifest["workspace_path"],
        json!(host.download_root.join(OWNER))
    );
    assert_eq!(
        manifest["files"],
        json!([{
            "path": source,
            "name_hint": "Our.Living.World.S01E02.2160p.mkv"
        }])
    );
    assert!(!manifest.to_string().contains("subject"));
    assert_eq!(std::fs::read(&source).unwrap(), b"retained payload");

    host.engine
        .db
        .rename_download_file(id, 0, "../outside")
        .await
        .unwrap();
    let Json(manifest) = api_files::list(State(host.clone()), Path(id.0))
        .await
        .unwrap();
    assert_eq!(manifest["files"], json!([]));
    host.engine.shutdown().await.unwrap();
}

#[tokio::test]
async fn file_hints_never_invent_ownership_for_legacy_jobs() {
    let dir = tempfile::tempdir().unwrap();
    let host = host(dir.path()).await;
    let id = host
        .engine
        .add_nzb_content(NZB.as_bytes(), "legacy", DownloadOptions::default())
        .await
        .unwrap();
    host.engine
        .db
        .rename_download_file(id, 0, "file_opaque")
        .await
        .unwrap();
    let Json(manifest) = api_files::list(State(host.clone()), Path(id.0))
        .await
        .unwrap();
    assert_eq!(manifest, json!({"workspace_path": null, "files": []}));
    let (status, _) = api_files::list(State(host.clone()), Path(id.0 + 1))
        .await
        .unwrap_err();
    assert_eq!(status, StatusCode::NOT_FOUND);
    host.engine.shutdown().await.unwrap();
}

#[tokio::test]
async fn acquisition_lookup_distinguishes_absence_from_an_accepted_owned_job() {
    let dir = tempfile::tempdir().unwrap();
    let host = host(dir.path()).await;
    let Json(absent) = api_ownership::lookup(State(host.clone()), Path(OWNER.into()))
        .await
        .unwrap();
    assert_eq!(
        absent,
        json!({"id": null, "state": null, "workspace_path": null})
    );

    let Json(added) = add(State(host.clone()), input(OWNER, None)).await.unwrap();
    let Json(found) = api_ownership::lookup(State(host.clone()), Path(OWNER.into()))
        .await
        .unwrap();
    assert_eq!(found["id"], added["id"]);
    assert_eq!(found["state"], "queued");
    assert_eq!(
        found["workspace_path"],
        json!(host.download_root.join(OWNER))
    );
    let (status, _) = api_ownership::lookup(State(host.clone()), Path("../escape".into()))
        .await
        .unwrap_err();
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);
    host.engine.shutdown().await.unwrap();
}

#[tokio::test]
async fn conditional_cleanup_preserves_resumed_jobs_and_is_idempotent() {
    let dir = tempfile::tempdir().unwrap();
    let host = host(dir.path()).await;
    let Json(added) = add(State(host.clone()), input(OWNER, None)).await.unwrap();
    let id = added["id"].as_str().unwrap().parse::<i64>().unwrap();
    let cleanup = || {
        Query(Remove {
            delete_files: true,
            only_failed: true,
        })
    };
    for state in [Status::Queued.to_i32(), Status::Paused.to_i32(), 999] {
        host.engine
            .db
            .update_status(DownloadId(id), state)
            .await
            .unwrap();
        let _ = remove(State(host.clone()), Path(id), cleanup())
            .await
            .unwrap();
        assert!(
            host.engine
                .db
                .get_download(DownloadId(id))
                .await
                .unwrap()
                .is_some()
        );
    }
    host.engine
        .db
        .update_status(DownloadId(id), Status::Failed.to_i32())
        .await
        .unwrap();
    let _ = remove(State(host.clone()), Path(id), cleanup())
        .await
        .unwrap();
    assert!(
        host.engine
            .db
            .get_download(DownloadId(id))
            .await
            .unwrap()
            .is_none()
    );
    let _ = remove(State(host.clone()), Path(id), cleanup())
        .await
        .unwrap();
    host.engine.shutdown().await.unwrap();
}
