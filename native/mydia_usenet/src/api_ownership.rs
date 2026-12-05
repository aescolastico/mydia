//! Reconciles a client submission whose response was not persisted by Mydia.

use super::{
    ApiResult, DownloadId, Host, Json, Path, State, Status, StatusCode, failure, invalid_input,
    json, valid_download_id,
};

pub(super) async fn lookup(State(host): State<Host>, Path(owner): Path<String>) -> ApiResult {
    if !valid_download_id(&owner) {
        return Err(invalid_input(
            "invalid_download_id",
            "A valid Mydia download UUID is required",
        ));
    }

    // Serialize with add/remove so absence is authoritative for this observation.
    let _guard = host.mutations.lock().await;
    let mut found = None;
    for row in host.engine.db.get_all_downloads().await.map_err(failure)? {
        let workspace = host
            .engine
            .db
            .workspace(DownloadId(row.id))
            .await
            .map_err(failure)?;
        let Some(workspace) = workspace
            .filter(|path| path.file_name().and_then(|name| name.to_str()) == Some(owner.as_str()))
        else {
            continue;
        };

        if found.is_some() {
            return Err((
                StatusCode::CONFLICT,
                Json(json!({"error": "Multiple native jobs have this owner"})),
            ));
        }
        found = Some(
            json!({"id": row.id.to_string(), "state": Status::from_i32(row.status), "workspace_path": workspace}),
        );
    }

    Ok(Json(found.unwrap_or_else(
        || json!({"id": null, "state": null, "workspace_path": null}),
    )))
}
