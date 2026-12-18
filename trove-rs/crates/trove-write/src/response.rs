//! Shared write status for the native bridge and both HTTP adapters.
use serde_json::{json, Value};

pub const COMMITTED_REFRESH_FAILED: &str = "committed_refresh_failed";

/// A committed mutation must not be replayed if refreshing the in-memory view failed.
pub fn error_payload(code: &str, message: &str) -> Value {
    let mut body = json!({"status": "error", "code": code, "message": message});
    if code == COMMITTED_REFRESH_FAILED {
        body["committed"] = json!(true);
        body["refreshFailed"] = json!(true);
    }
    body
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_committed_refresh_failures_suppress_write_retries() {
        let committed = error_payload(COMMITTED_REFRESH_FAILED, "saved");
        assert_eq!(committed["status"], "error");
        assert_eq!(committed["committed"], true);
        assert_eq!(committed["refreshFailed"], true);
        let denied = error_payload("denied", "denied");
        assert!(denied.get("committed").is_none() && denied.get("refreshFailed").is_none());
    }
}
