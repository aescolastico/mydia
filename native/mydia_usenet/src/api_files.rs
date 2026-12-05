//! Original filename hints for already-downloaded, owned payloads.

use super::{ApiResult, DownloadId, Host, Json, Path, State, StatusCode, failure, json};
use serde::Serialize;
use std::path::{Component, Path as FilePath, PathBuf};

#[derive(Serialize)]
struct FileHint {
    path: PathBuf,
    name_hint: String,
}

#[derive(Serialize)]
struct FileHints {
    workspace_path: Option<PathBuf>,
    files: Vec<FileHint>,
}

pub(super) async fn list(State(host): State<Host>, Path(id): Path<i64>) -> ApiResult {
    let id = DownloadId(id);
    if host
        .engine
        .db
        .get_download(id)
        .await
        .map_err(failure)?
        .is_none()
    {
        return Err((
            StatusCode::NOT_FOUND,
            Json(json!({"error": "Download not found"})),
        ));
    }

    let workspace = host.engine.db.workspace(id).await.map_err(failure)?;
    let mut files = Vec::new();
    if let Some(root) = &workspace {
        for file in host
            .engine
            .db
            .get_download_files(id)
            .await
            .map_err(failure)?
        {
            if let Some(hint) = hint(&file, root) {
                files.push(hint);
            }
        }
    }

    Ok(Json(json!(FileHints {
        workspace_path: workspace,
        files
    })))
}

fn hint(file: &usenet_dl::db::DownloadFile, root: &FilePath) -> Option<FileHint> {
    let name_hint = usenet_dl::nzb_filename::filename_hint(file.subject.as_deref()?)?;
    if !basename(&file.filename) || !basename(&name_hint) || name_hint == file.filename {
        return None;
    }

    Some(FileHint {
        path: root.join("payload").join(&file.filename),
        name_hint,
    })
}

fn basename(name: &str) -> bool {
    !name.contains(['/', '\\', '\0'])
        && matches!(
            FilePath::new(name)
                .components()
                .collect::<Vec<_>>()
                .as_slice(),
            [Component::Normal(_)]
        )
}
