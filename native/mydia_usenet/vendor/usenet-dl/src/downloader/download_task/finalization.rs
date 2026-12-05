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
        failed_count: _,
        first_error: _,
        total_articles,
        individually_failed: _,
        operational_failure,
        content_aborted,
    } = results;

    // Never blacklist content because storage, auth, TLS, or a provider failed.
    if operational_failure {
        hold(&ctx, "Download interrupted by a provider or storage error; check connectivity and storage, then resume").await;
        return;
    }
    if content_aborted {
        ctx.mark_failed("Articles are missing or corrupt and no recovery data is available")
            .await;
        ctx.remove_from_active().await;
        return;
    }

    match ctx.db.has_active_pending_articles(id).await {
        Ok(true) => {
            hold(
                &ctx,
                "Client could not finish pending articles after retries; resume to retry",
            )
            .await;
            return;
        }
        Err(_) => {
            hold(
                &ctx,
                "Client could not read article state; check storage and resume",
            )
            .await;
            return;
        }
        Ok(false) => {}
    }
    match ctx.db.has_any_pending_articles(id).await {
        Ok(true) => {
            hold(&ctx, "Waiting for explicitly paused files").await;
            return;
        }
        Err(_) => {
            hold(
                &ctx,
                "Client could not read article state; check storage and resume",
            )
            .await;
            return;
        }
        Ok(false) => {}
    }

    // Persisted status is authoritative across retries/resumes and avoids
    // double-counting failures from both a batch result and its article counter.
    let total_failed = match ctx
        .db
        .count_articles_by_status(id, crate::db::article_status::FAILED)
        .await
    {
        Ok(count) => count as u64,
        Err(_) => {
            hold(
                &ctx,
                "Client could not read failed article state; check storage and resume",
            )
            .await;
            return;
        }
    };
    if total_failed > 0 {
        let root = match ctx.db.payload_path(id, &ctx.config.download.temp_dir).await {
            Ok(path) => path,
            Err(_) => {
                hold(
                    &ctx,
                    "Client could not read download ownership; check storage and resume",
                )
                .await;
                return;
            }
        };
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

async fn hold(ctx: &DownloadTaskContext, reason: &str) {
    let _ = ctx
        .db
        .update_status_with_error(ctx.id, Status::Paused.to_i32(), Some(reason))
        .await;
    ctx.remove_from_active().await;
}
