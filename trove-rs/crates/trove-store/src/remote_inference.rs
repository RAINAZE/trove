//! Phase 3 Tasks #7 & #9 — Client ↔ Remote GPU Worker async inference protocol &
//! two-stage Chinese semantic search (external multilingual Embedding recall + Rerank).
//!
//! Keeps macOS client thin and memory-flat (8 GB / older Macs): client submits asset locators
//! (or pre-extracted keyframes) + target Schema JSON and consumes structured results or ranked IDs.

use crate::remote_providers::{RemoteHttpRequest, RemoteHttpTransport};
use crate::{StoreError, StoreResult};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;
use std::sync::Arc;

/// Client-side inference mode selectable in Settings (1-click switch).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkerMode {
    /// Dispatch to dedicated LAN GPU Worker (Windows/Linux Docker host).
    LanWorker,
    /// Dispatch directly to configured Cloud API endpoint.
    CloudApi,
    /// Automatic remote inference disabled (manual/local browse only).
    Disabled,
}

/// Persisted client configuration for remote inference offloading.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteInferenceConfig {
    pub mode: WorkerMode,
    pub lan_worker_url: String,
    pub lan_worker_token: String,
    pub cloud_api_url: Option<String>,
    pub cloud_api_token: Option<String>,
    pub cloud_fallback_enabled: bool,
    pub timeout_ms: u64,
}

impl Default for RemoteInferenceConfig {
    fn default() -> Self {
        Self {
            mode: WorkerMode::Disabled,
            lan_worker_url: "http://127.0.0.1:8790".to_string(),
            lan_worker_token: String::new(),
            cloud_api_url: None,
            cloud_api_token: None,
            cloud_fallback_enabled: true,
            timeout_ms: 30_000,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum InferenceJobType {
    VlmSchemaTag,
    TaxonomyClassify,
    EmbedBatch,
    VideoKeyframeTag,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FallbackPolicy {
    LocalOnly,
    CloudFallback,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct JobSourceRef {
    pub kind: String,
    pub uri: String,
    #[serde(default)]
    pub keyframes: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct JobItemInput {
    pub asset_id: String,
    pub media_type: String,
    pub source_ref: JobSourceRef,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InferenceJobRequest {
    pub job_type: InferenceJobType,
    pub library_id: String,
    pub fallback_policy: FallbackPolicy,
    pub items: Vec<JobItemInput>,
    #[serde(default)]
    pub schema: Option<Value>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct JobItemResult {
    pub asset_id: String,
    pub ok: bool,
    #[serde(default)]
    pub structured_meta: Option<Value>,
    #[serde(default)]
    pub confidence: Option<f64>,
    #[serde(default)]
    pub needs_review: bool,
    #[serde(default)]
    pub embedding: Option<Vec<f32>>,
    #[serde(default)]
    pub error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InferenceJobResponse {
    pub job_id: String,
    pub status: String,
    #[serde(default)]
    pub provider_used: Option<String>,
    #[serde(default)]
    pub results: Vec<JobItemResult>,
}

/// Request for two-stage semantic search (Embedding recall + Rerank).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SemanticSearchRequest {
    pub library_id: String,
    pub query: String,
    pub recall_top_k: usize,
    pub rerank_top_n: usize,
    #[serde(default)]
    pub filters: HashMap<String, Value>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SemanticHit {
    pub asset_id: String,
    pub recall_score: f64,
    pub rerank_score: f64,
    pub final_score: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SemanticSearchResponse {
    pub provider_used: String,
    pub elapsed_ms: u64,
    pub hits: Vec<SemanticHit>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkerHealthResponse {
    pub ok: bool,
    pub version: String,
    pub models: Vec<String>,
    pub queue_depth: usize,
    pub cloud_fallback_ready: bool,
}

/// Client for dispatching async inference jobs and semantic search queries to an external
/// LAN GPU Worker, with optional automatic fallback to a Cloud API endpoint.
pub struct RemoteInferenceClient {
    config: RemoteInferenceConfig,
    transport: Arc<dyn RemoteHttpTransport>,
}

impl RemoteInferenceClient {
    pub fn new(config: RemoteInferenceConfig, transport: Arc<dyn RemoteHttpTransport>) -> Self {
        Self { config, transport }
    }

    pub fn config(&self) -> &RemoteInferenceConfig {
        &self.config
    }

    fn resolve_endpoints(&self) -> StoreResult<Vec<(String, String)>> {
        match self.config.mode {
            WorkerMode::Disabled => Err(StoreError::Conflict(
                "remote inference is disabled in settings".to_string(),
            )),
            WorkerMode::LanWorker => {
                let mut eps = vec![(
                    self.config.lan_worker_url.trim_end_matches('/').to_string(),
                    self.config.lan_worker_token.clone(),
                )];
                if self.config.cloud_fallback_enabled {
                    if let Some(ref curl) = self.config.cloud_api_url {
                        if !curl.trim().is_empty() {
                            eps.push((
                                curl.trim_end_matches('/').to_string(),
                                self.config.cloud_api_token.clone().unwrap_or_default(),
                            ));
                        }
                    }
                }
                Ok(eps)
            }
            WorkerMode::CloudApi => {
                let Some(ref curl) = self.config.cloud_api_url else {
                    return Err(StoreError::InvalidArgument(
                        "cloud_api_url is not configured".to_string(),
                    ));
                };
                Ok(vec![(
                    curl.trim_end_matches('/').to_string(),
                    self.config.cloud_api_token.clone().unwrap_or_default(),
                )])
            }
        }
    }

    fn post_json_with_fallback<Req: Serialize, Resp: for<'de> Deserialize<'de>>(
        &self,
        path: &str,
        payload: &Req,
    ) -> StoreResult<Resp> {
        let body = serde_json::to_vec(payload)?;
        let endpoints = self.resolve_endpoints()?;
        let mut last_err = None;
        for (base, token) in endpoints {
            let mut headers = vec![("Content-Type".to_string(), "application/json".to_string())];
            if !token.is_empty() {
                headers.push(("Authorization".to_string(), format!("Bearer {token}")));
            }
            let req = RemoteHttpRequest {
                method: "POST".to_string(),
                url: format!("{base}{path}"),
                headers,
                body: Some(body.clone()),
            };
            match self.transport.execute(req) {
                Ok(resp) if (200..300).contains(&resp.status) => {
                    return Ok(serde_json::from_slice(&resp.body)?);
                }
                Ok(resp) => {
                    last_err = Some(StoreError::Conflict(format!(
                        "remote worker {base}{path} returned HTTP {}",
                        resp.status
                    )));
                }
                Err(e) => {
                    last_err = Some(e);
                }
            }
        }
        Err(last_err.unwrap_or_else(|| StoreError::Conflict("no inference endpoint available".into())))
    }

    pub fn health(&self) -> StoreResult<WorkerHealthResponse> {
        let endpoints = self.resolve_endpoints()?;
        let (base, token) = &endpoints[0];
        let mut headers = Vec::new();
        if !token.is_empty() {
            headers.push(("Authorization".to_string(), format!("Bearer {token}")));
        }
        let resp = self.transport.execute(RemoteHttpRequest {
            method: "GET".to_string(),
            url: format!("{base}/v1/health"),
            headers,
            body: None,
        })?;
        if !(200..300).contains(&resp.status) {
            return Err(StoreError::Conflict(format!(
                "worker health failed with HTTP {}",
                resp.status
            )));
        }
        Ok(serde_json::from_slice(&resp.body)?)
    }

    pub fn submit_job(&self, req: &InferenceJobRequest) -> StoreResult<InferenceJobResponse> {
        self.post_json_with_fallback("/v1/jobs", req)
    }

    pub fn poll_job(&self, job_id: &str) -> StoreResult<InferenceJobResponse> {
        let endpoints = self.resolve_endpoints()?;
        let mut last_err = None;
        for (base, token) in endpoints {
            let mut headers = Vec::new();
            if !token.is_empty() {
                headers.push(("Authorization".to_string(), format!("Bearer {token}")));
            }
            let req = RemoteHttpRequest {
                method: "GET".to_string(),
                url: format!("{base}/v1/jobs/{job_id}"),
                headers,
                body: None,
            };
            match self.transport.execute(req) {
                Ok(resp) if (200..300).contains(&resp.status) => {
                    return Ok(serde_json::from_slice(&resp.body)?);
                }
                Ok(resp) => {
                    last_err = Some(StoreError::Conflict(format!(
                        "poll job {job_id} returned HTTP {}",
                        resp.status
                    )));
                }
                Err(e) => last_err = Some(e),
            }
        }
        Err(last_err.unwrap_or_else(|| StoreError::NotFound(format!("job not found: {job_id}"))))
    }

    /// Execute two-stage Chinese semantic search (Embedding recall + Rerank) and return sorted hits.
    pub fn semantic_search(&self, req: &SemanticSearchRequest) -> StoreResult<SemanticSearchResponse> {
        let mut resp: SemanticSearchResponse =
            self.post_json_with_fallback("/v1/search/semantic", req)?;
        resp.hits.sort_by(|a, b| {
            b.final_score
                .partial_cmp(&a.final_score)
                .unwrap_or(std::cmp::Ordering::Equal)
        });
        Ok(resp)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::remote_providers::RemoteHttpResponse;

    struct FallbackMockTransport;
    impl RemoteHttpTransport for FallbackMockTransport {
        fn execute(&self, req: RemoteHttpRequest) -> StoreResult<RemoteHttpResponse> {
            // Simulate LAN worker offline (503) -> cloud fallback succeeds (200)
            if req.url.starts_with("http://198.51.100.99:8790") {
                return Ok(RemoteHttpResponse {
                    status: 503,
                    headers: HashMap::new(),
                    body: b"gpu busy".to_vec(),
                });
            }
            if req.url.ends_with("/v1/jobs") {
                return Ok(RemoteHttpResponse {
                    status: 200,
                    headers: HashMap::new(),
                    body: br#"{"jobId":"j1","status":"completed","providerUsed":"cloud_fallback","results":[{"assetId":"A1","ok":true,"structuredMeta":{"category":"Colar/18K"},"confidence":0.94,"needsReview":false}]}"#.to_vec(),
                });
            }
            if req.url.ends_with("/v1/search/semantic") {
                return Ok(RemoteHttpResponse {
                    status: 200,
                    headers: HashMap::new(),
                    body: br#"{"providerUsed":"cloud_fallback","elapsedMs":142,"hits":[{"assetId":"A2","recallScore":0.71,"rerankScore":0.62,"finalScore":0.65},{"assetId":"A1","recallScore":0.80,"rerankScore":0.95,"finalScore":0.91}]}"#.to_vec(),
                });
            }
            Ok(RemoteHttpResponse {
                status: 404,
                headers: HashMap::new(),
                body: Vec::new(),
            })
        }
    }

    #[test]
    fn lan_worker_falls_back_to_cloud_and_sorts_semantic_hits() {
        let cfg = RemoteInferenceConfig {
            mode: WorkerMode::LanWorker,
            lan_worker_url: "http://198.51.100.99:8790".to_string(),
            lan_worker_token: "lan-tok".to_string(),
            cloud_api_url: Some("https://cloud.example.com".to_string()),
            cloud_api_token: Some("cloud-tok".to_string()),
            cloud_fallback_enabled: true,
            timeout_ms: 10_000,
        };
        let client = RemoteInferenceClient::new(cfg, Arc::new(FallbackMockTransport));

        let job = client
            .submit_job(&InferenceJobRequest {
                job_type: InferenceJobType::TaxonomyClassify,
                library_id: "lib1".to_string(),
                fallback_policy: FallbackPolicy::CloudFallback,
                items: vec![JobItemInput {
                    asset_id: "A1".to_string(),
                    media_type: "image".to_string(),
                    source_ref: JobSourceRef {
                        kind: "nas_path".to_string(),
                        uri: "smb://TRIM-012B/U盘/Colar/1.jpg".to_string(),
                        keyframes: vec![],
                    },
                }],
                schema: None,
            })
            .unwrap();
        assert_eq!(job.provider_used.as_deref(), Some("cloud_fallback"));
        assert_eq!(job.results.len(), 1);
        assert!(!job.results[0].needs_review);

        let search = client
            .semantic_search(&SemanticSearchRequest {
                library_id: "lib1".to_string(),
                query: "复古金色锁骨链特写".to_string(),
                recall_top_k: 50,
                rerank_top_n: 10,
                filters: HashMap::new(),
            })
            .unwrap();
        assert_eq!(search.hits[0].asset_id, "A1");
        assert_eq!(search.hits[1].asset_id, "A2");
    }

    #[test]
    fn disabled_mode_refuses_dispatch() {
        let client = RemoteInferenceClient::new(
            RemoteInferenceConfig::default(),
            Arc::new(FallbackMockTransport),
        );
        assert!(client.health().is_err());
    }
}
