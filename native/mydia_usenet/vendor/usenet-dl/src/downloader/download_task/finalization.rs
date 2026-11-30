//! Download finalization — evaluate results and set final download status.

use crate::types::{Event, Status};

use super::context::DownloadTaskContext;
use super::orchestration::DownloadResults;

/// Evaluate download results and finalize the download status.
///
/// Marks the download as complete or failed based on the success/failure ratio,
/// removes from active tracking, and triggers post-processing on success.
pub(super) async fn finalize_download(
    ctx: DownloadTaskContext,
    results: DownloadResults,
    _total_size_bytes: u64,
) {
    let id = ctx.id;
    if ctx.cancel_token.is_cancelled() {
        let _ = ctx.db.update_status(id, Status::Paused.to_i32()).await;
        ctx.remove_from_active().await;
        return;
    }
    let DownloadResults {
        success_count,
        failed_count,
        first_error,
        total_articles,
        individually_failed,
    } = results;

    // Provider outages/authentication are operational holds, not bad releases.
    if first_error.as_ref().is_some_and(|error| {
        let error = error.to_lowercase();
        [
            "connection",
            "timed out",
            "timeout",
            "authentication",
            "tls",
            "certificate",
            "pool",
        ]
        .iter()
        .any(|word| error.contains(word))
    }) {
        let _ = ctx.db.update_status(id, Status::Paused.to_i32()).await;
        let _ = ctx
            .db
            .set_error(id, "Provider connection failed; check settings and resume")
            .await;
        ctx.remove_from_active().await;
        return;
    }

    // Combine batch-level failures with individual article failures
    let total_failed = failed_count as u64 + individually_failed;
    if total_failed > 0 {
        let root = ctx
            .config
            .download
            .temp_dir
            .join(format!("download_{}", id.0));
        let has_parity = std::fs::read_dir(root).ok().is_some_and(|entries| {
            entries.flatten().any(|entry| {
                entry
                    .path()
                    .extension()
                    .is_some_and(|ext| ext.eq_ignore_ascii_case("par2"))
                    && entry.metadata().is_ok_and(|meta| meta.len() > 0)
            })
        });
        if !has_parity {
            ctx.mark_failed_with_stats(
                "Articles are missing or corrupt and no recovery data is available",
                Some(success_count as u64),
                Some(total_failed),
                Some(total_articles as u64),
            )
            .await;
            ctx.remove_from_active().await;
            return;
        }
    }

    match ctx.db.has_any_pending_articles(id).await {
        Ok(true) => {
            if let Err(e) = ctx.db.update_status(id, Status::Paused.to_i32()).await {
                tracing::error!(
                    download_id = id.0,
                    error = %e,
                    "Failed to keep partially paused download paused"
                );
            }
            ctx.remove_from_active().await;
            return;
        }
        Ok(false) => {}
        Err(e) => {
            tracing::error!(
                download_id = id.0,
                error = %e,
                "Failed to check for remaining paused work"
            );
            ctx.remove_from_active().await;
            return;
        }
    }

    // Mark download as complete
    if let Err(e) = ctx.db.update_status(id, Status::Processing.to_i32()).await {
        tracing::error!(download_id = id.0, error = %e, "Failed to mark download complete");
        ctx.remove_from_active().await;
        return;
    }
    ctx.event_tx
        .send(Event::DownloadComplete {
            id,
            articles_failed: if total_failed > 0 {
                Some(total_failed)
            } else {
                None
            },
            articles_total: Some(total_articles as u64),
        })
        .ok();
    if let Err(error) = ctx.downloader.start_post_processing(id).await {
        ctx.mark_failed(&error.to_string()).await;
    }
    ctx.remove_from_active().await;
}
