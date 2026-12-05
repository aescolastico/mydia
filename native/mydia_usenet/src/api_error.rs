use axum::{Json, http::StatusCode};
use serde_json::{Value, json};
use usenet_dl::Error;

pub type ApiResult = Result<Json<Value>, (StatusCode, Json<Value>)>;

pub fn invalid_input(code: &str, message: &str) -> (StatusCode, Json<Value>) {
    response(StatusCode::UNPROCESSABLE_ENTITY, code, message)
}

// Engine Display strings may contain provider credentials, NZB passwords, or
// filenames. Report the failure category without copying that raw diagnostic.
pub fn failure(error: Error) -> (StatusCode, Json<Value>) {
    match error {
        Error::InvalidNzb(_) => {
            invalid_input("invalid_nzb", "The NZB is invalid or has missing segments")
        }
        Error::InsufficientSpace {
            required,
            available,
        } => response(
            StatusCode::INSUFFICIENT_STORAGE,
            "insufficient_space",
            &format!("Not enough download space: {required} bytes required, {available} available"),
        ),
        Error::Database(_) | Error::Sqlx(_) => response(
            StatusCode::INTERNAL_SERVER_ERROR,
            "database_error",
            "Native Usenet database operation failed",
        ),
        Error::Io(error) => response(
            StatusCode::INTERNAL_SERVER_ERROR,
            "storage_error",
            &format!(
                "Native Usenet storage operation failed ({:?})",
                error.kind()
            ),
        ),
        Error::DiskSpaceCheckFailed(_) => response(
            StatusCode::INTERNAL_SERVER_ERROR,
            "disk_space_check_failed",
            "Cannot determine free space on the download volume",
        ),
        Error::Duplicate(_) => response(
            StatusCode::CONFLICT,
            "duplicate_download",
            "This NZB is already in the native Usenet queue",
        ),
        Error::ShuttingDown => response(
            StatusCode::SERVICE_UNAVAILABLE,
            "shutting_down",
            "Native Usenet is shutting down; retry when it is ready",
        ),
        Error::Nntp(_) | Error::Network(_) => response(
            StatusCode::BAD_GATEWAY,
            "provider_connection_failed",
            "Native Usenet could not connect to a provider",
        ),
        Error::NotFound(_) => response(StatusCode::NOT_FOUND, "not_found", "Download not found"),
        _ => response(
            StatusCode::INTERNAL_SERVER_ERROR,
            "engine_error",
            "Native Usenet engine operation failed",
        ),
    }
}

fn response(status: StatusCode, code: &str, message: &str) -> (StatusCode, Json<Value>) {
    (status, Json(json!({"code": code, "error": message})))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn identifies_failures_without_echoing_credentials_or_payloads() {
        for (error, code) in [
            (
                Error::InvalidNzb("secret NZB password".into()),
                "invalid_nzb",
            ),
            (
                Error::Nntp("secret provider credentials".into()),
                "provider_connection_failed",
            ),
            (
                Error::Io(std::io::Error::other("secret filename")),
                "storage_error",
            ),
            (Error::Other("secret diagnostic".into()), "engine_error"),
        ] {
            let (_, Json(body)) = failure(error);
            assert_eq!(body["code"], code);
            assert!(!body.to_string().contains("secret"));
        }
    }
}
