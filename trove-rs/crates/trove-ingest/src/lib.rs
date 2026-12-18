//! Embedded zero-Python ingestion runtime for Trove:
//! - `rules`: Pinterest & Xiaohongshu original-image enlargement + mtime-cached `collect-rules.json`
//! - `ssrf`: strict public-IP SSRF guard + `ureq 3.x + native-tls` IP-pinned fetcher
//! - `collect`: 6-way concurrent streaming download + 403/404 fallback + dedup
//! - `http_loopback`: 8-worker `127.0.0.1` loopback HTTP server (zero CORS, `Connection: close`)
//! - `watch`: macOS `CoreServices` `FSEventStream` + `StabilityGate` + persistent dedup ledger
//! - `batch_import`: 3-stage streaming Chunk=64 mixed/tree import with APFS `clonefile`

pub mod batch_import;
pub mod collect;
pub mod http_loopback;
pub mod rules;
pub mod ssrf;
pub mod uds_bus;
pub mod watch;

pub use batch_import::{
    BatchImportHost, BatchImportJob, BatchImportRequest, ImportJobSnapshot, LibraryImportPreflight,
};
pub use collect::{
    collect_with_importer, download_batch, CollectFallback, CollectItemInput, CollectRequest,
    CollectResult, MAX_BYTES, MAX_ITEMS,
};
pub use http_loopback::{
    decode_validated_cover_image, detect_valid_upload_magic, normalize_hex_palette_colors,
    read_runtime_discovery, remove_runtime_discovery, runtime_discovery_path, sanitize_svg,
    sanitize_web_archive_html, write_runtime_discovery, CollectAssetRequest, CollectCheckRequest,
    CollectUploadRequest, IngestHttpBackend, IngestRuntimeDiscovery, LoopbackHttpInfo,
    LoopbackHttpServer, PairingPinInfo, PairingPinStatus, SemanticSearchRequest,
    SimilarSearchRequest, HTTP_WORKER_THREADS, INGEST_RUNTIME_FILENAME, MAX_COLLECT_COVER_BYTES,
    MAX_COLLECT_SNIPPET_BYTES, MAX_CONCURRENT_COLLECT, MAX_CONCURRENT_SEMANTIC,
    MAX_PIN_PAIRING_ATTEMPTS, MAX_UPLOAD_RAW_BYTES, PIN_PAIRING_TTL_SECS,
};
pub use rules::{effective_rules, enlarge_url, rule_for, safe_name, SiteRule};
pub use ssrf::{allow_private_fetch, fetch_checked, is_public_ip, validate_url_target, FetchError};
#[cfg(unix)]
pub use uds_bus::{uds_request_json, verify_peer_same_uid, UdsBusServer};
pub use uds_bus::{
    bus_socket_path, BusEvent, PeerCred, UdsBusInfo, UdsEventBus, UdsPairingControl,
    MAX_BUS_EVENT_HISTORY, MAX_UDS_SUBSCRIBERS, TROVE_BUS_SOCKET_FILENAME,
};
pub use watch::{
    is_excluded_temp_or_junk, is_supported_watch_file, validate_watch_dir, watch_status_value,
    WatchBatchHandler, WatchConfig, WatchEngine, WatchImportBatch, WatchMode, WatchRule,
    WatchRuntimeStatus,
};
