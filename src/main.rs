use std::collections::{HashMap, HashSet};
use std::env;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicU8, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use axum::body::{to_bytes, Body};
use axum::extract::{Path, State};
use axum::http::{header, HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use bytes::Bytes;
use serde::Deserialize;
use serde_json::{json, Value};
use subtle::ConstantTimeEq;
use tokio::net::TcpListener;
use tokio::sync::Mutex;

const TOKEN_REFRESH_BUFFER: Duration = Duration::from_secs(300);
const METADATA_TOKEN_URL: &str = "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token?scopes=https://www.googleapis.com/auth/cloud-platform";

const DEFAULT_MODEL_ALIASES: &[(&str, &str)] = &[
    ("deepseek-v4.1-flash", "deepseek-ai/deepseek-v4.1-flash-1017-maas"),
    ("gemini-4-hydrogen", "google/gemini-4-hydrogen"),
    ("gemini-4-neon", "google/gemini-4-neon"),
    ("gemini-3.8-flash", "google/gemini-3.8-flash"),
];

// Minimal zero-dependency log level filter (matches Python LOG_LEVEL behavior)
const LEVEL_DEBUG: u8 = 1;
const LEVEL_INFO: u8 = 2;
const LEVEL_WARN: u8 = 3;
const LEVEL_ERROR: u8 = 4;

static MAX_LOG_LEVEL: AtomicU8 = AtomicU8::new(LEVEL_INFO);

fn init_log_level(raw: &str) {
    let lvl = match raw.trim().to_ascii_uppercase().as_str() {
        "DEBUG" | "TRACE" => LEVEL_DEBUG,
        "WARN" | "WARNING" => LEVEL_WARN,
        "ERROR" | "CRITICAL" => LEVEL_ERROR,
        _ => LEVEL_INFO,
    };
    MAX_LOG_LEVEL.store(lvl, Ordering::Relaxed);
}

macro_rules! log_info {
    ($($arg:tt)*) => {
        if MAX_LOG_LEVEL.load(Ordering::Relaxed) <= LEVEL_INFO {
            eprintln!("INFO:vertex-openai-proxy:{}", format_args!($($arg)*));
        }
    };
}

macro_rules! log_warn {
    ($($arg:tt)*) => {
        if MAX_LOG_LEVEL.load(Ordering::Relaxed) <= LEVEL_WARN {
            eprintln!("WARN:vertex-openai-proxy:{}", format_args!($($arg)*));
        }
    };
}

macro_rules! log_error {
    ($($arg:tt)*) => {
        if MAX_LOG_LEVEL.load(Ordering::Relaxed) <= LEVEL_ERROR {
            eprintln!("ERROR:vertex-openai-proxy:{}", format_args!($($arg)*));
        }
    };
}

#[derive(Clone)]
struct CachedToken {
    token: String,
    expires_at: Instant,
}

#[derive(Deserialize)]
struct MetadataTokenResponse {
    access_token: String,
    #[serde(default = "default_expires_in")]
    expires_in: u64,
}

fn default_expires_in() -> u64 {
    3600
}

struct AppState {
    project_id: String,
    location: String,
    upstream_url: String,
    proxy_api_key_bytes: Vec<u8>,
    strict_models: bool,
    max_request_bytes: usize,
    max_completion_n: i64,
    read_timeout_secs: f64,
    ordered_aliases: Vec<(String, String)>,
    alias_map: HashMap<String, String>,
    allowed_models: HashSet<String>,
    upstream_client: reqwest::Client,
    metadata_client: reqwest::Client,
    static_access_token: Option<String>,
    token_cache: Mutex<Option<CachedToken>>,
}

struct AppError {
    status: StatusCode,
    message: String,
    err_type: &'static str,
    err_code: Value,
}

impl AppError {
    fn new(
        status: StatusCode,
        message: impl Into<String>,
        err_type: &'static str,
        err_code: impl Into<Value>,
    ) -> Self {
        Self {
            status,
            message: message.into(),
            err_type,
            err_code: err_code.into(),
        }
    }

    fn status_code(status: StatusCode, message: impl Into<String>, err_type: &'static str) -> Self {
        Self::new(status, message, err_type, status.as_u16())
    }
}

impl IntoResponse for AppError {
    fn into_response(self) -> Response {
        let body = json!({
            "error": {
                "message": self.message,
                "type": self.err_type,
                "param": Value::Null,
                "code": self.err_code,
            }
        });
        (self.status, Json(body)).into_response()
    }
}

fn is_truthy(val: &str) -> bool {
    matches!(val.trim().to_ascii_lowercase().as_str(), "1" | "true" | "yes")
}

/// Validates `GCP_LOCATION` against `^(?:global|[a-z]{2,20}-[a-z]{2,20}[0-9]{1,2})$`.
fn validate_location(loc: &str) -> Result<String, String> {
    let cleaned = loc.trim().to_ascii_lowercase();
    if cleaned == "global" {
        return Ok(cleaned);
    }

    let valid = (|| {
        let (left, right) = cleaned.split_once('-')?;
        if right.contains('-') {
            return None;
        }
        if !(2..=20).contains(&left.len()) || !left.bytes().all(|b| b.is_ascii_lowercase()) {
            return None;
        }
        let digit_start = right.bytes().position(|b| b.is_ascii_digit())?;
        let (letters, digits) = right.split_at(digit_start);
        if !(2..=20).contains(&letters.len()) || !letters.bytes().all(|b| b.is_ascii_lowercase()) {
            return None;
        }
        if !(1..=2).contains(&digits.len()) || !digits.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        Some(())
    })()
    .is_some();

    if valid {
        Ok(cleaned)
    } else {
        Err(format!(
            "Invalid Vertex AI location '{}'. Keep default 'global' or specify a valid GCP region like 'us-central1'.",
            loc
        ))
    }
}

fn build_upstream_url(project_id: &str, location: &str) -> String {
    if location == "global" {
        format!(
            "https://aiplatform.googleapis.com/v1/projects/{}/locations/global/endpoints/openapi/chat/completions",
            project_id
        )
    } else {
        format!(
            "https://{}-aiplatform.googleapis.com/v1/projects/{}/locations/{}/endpoints/openapi/chat/completions",
            location, project_id, location
        )
    }
}

/// Parses custom model aliases from either a JSON object or `;`/`,`/`\n`-delimited `alias=publisher/model` pairs.
fn parse_alias_env(raw: &str) -> Result<Vec<(String, String)>, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(Vec::new());
    }

    if trimmed.starts_with('{') {
        let parsed: Value = serde_json::from_str(trimmed)
            .map_err(|e| format!("Invalid MODEL_ALIASES JSON: {}", e))?;
        let obj = parsed
            .as_object()
            .ok_or_else(|| "MODEL_ALIASES JSON must be an object".to_string())?;
        let mut out = Vec::with_capacity(obj.len());
        for (k, v) in obj {
            let ks = k.trim();
            let vs = match v {
                Value::String(s) => s.trim().to_string(),
                other => other.to_string().trim().to_string(),
            };
            if !ks.is_empty() && !vs.is_empty() {
                out.push((ks.to_string(), vs));
            }
        }
        return Ok(out);
    }

    let mut out = Vec::new();
    for item in trimmed.split(|c| c == ';' || c == ',' || c == '\n') {
        let item = item.trim();
        if item.is_empty() {
            continue;
        }
        let Some((k, v)) = item.split_once('=') else {
            log_warn!("Skipping malformed model alias entry (missing '='): {}", item);
            continue;
        };
        let (k, v) = (k.trim(), v.trim());
        if !k.is_empty() && !v.is_empty() {
            out.push((k.to_string(), v.to_string()));
        }
    }
    Ok(out)
}

fn merge_aliases(
    disable_defaults: bool,
    extra_sources: &[&str],
) -> Result<(Vec<(String, String)>, HashMap<String, String>, HashSet<String>), String> {
    let mut ordered: Vec<(String, String)> = Vec::new();
    let mut index_by_key: HashMap<String, usize> = HashMap::new();

    let mut upsert = |k: String, v: String| {
        if let Some(&idx) = index_by_key.get(&k) {
            ordered[idx].1 = v;
        } else {
            let idx = ordered.len();
            index_by_key.insert(k.clone(), idx);
            ordered.push((k, v));
        }
    };

    if !disable_defaults {
        for &(k, v) in DEFAULT_MODEL_ALIASES {
            upsert(k.to_string(), v.to_string());
        }
    }

    for src in extra_sources {
        if !src.trim().is_empty() {
            for (k, v) in parse_alias_env(src)? {
                upsert(k, v);
            }
        }
    }

    let mut alias_map = HashMap::with_capacity(ordered.len());
    let mut allowed = HashSet::with_capacity(ordered.len() * 2);
    for (k, v) in &ordered {
        alias_map.insert(k.clone(), v.clone());
        allowed.insert(k.clone());
        allowed.insert(v.clone());
    }

    Ok((ordered, alias_map, allowed))
}

impl AppState {
    fn from_env() -> Result<Self, String> {
        let project_id = env::var("GCP_PROJECT_ID")
            .map_err(|_| "Missing required environment variable: GCP_PROJECT_ID".to_string())?
            .trim()
            .to_string();
        if project_id.is_empty() {
            return Err("GCP_PROJECT_ID must not be empty".to_string());
        }

        let proxy_api_key = env::var("PROXY_API_KEY")
            .map_err(|_| "Missing required environment variable: PROXY_API_KEY".to_string())?;
        if proxy_api_key.is_empty() {
            return Err("PROXY_API_KEY must not be empty".to_string());
        }

        let raw_location = env::var("GCP_LOCATION").unwrap_or_else(|_| "global".to_string());
        let location = if raw_location.trim().is_empty() {
            "global".to_string()
        } else {
            validate_location(&raw_location)?
        };
        let upstream_url = build_upstream_url(&project_id, &location);

        let read_timeout_secs: f64 = env::var("UPSTREAM_READ_TIMEOUT")
            .unwrap_or_else(|_| "600".to_string())
            .trim()
            .parse()
            .map_err(|_| "UPSTREAM_READ_TIMEOUT must be a valid positive number".to_string())?;
        if !read_timeout_secs.is_finite() || read_timeout_secs <= 0.0 {
            return Err("UPSTREAM_READ_TIMEOUT must be positive".to_string());
        }

        let strict_models = env::var("STRICT_MODELS")
            .map(|v| is_truthy(&v))
            .unwrap_or(true);

        let disable_defaults = env::var("DISABLE_DEFAULT_ALIASES")
            .map(|v| is_truthy(&v))
            .unwrap_or(false);

        let max_request_bytes: usize = env::var("MAX_REQUEST_BYTES")
            .unwrap_or_else(|_| (8 * 1024 * 1024).to_string())
            .trim()
            .parse()
            .map_err(|_| "MAX_REQUEST_BYTES must be a valid positive integer".to_string())?;

        let max_completion_n: i64 = env::var("MAX_COMPLETION_N")
            .unwrap_or_else(|_| "1".to_string())
            .trim()
            .parse()
            .map_err(|_| "MAX_COMPLETION_N must be a valid positive integer".to_string())?;

        let model_aliases_env = env::var("MODEL_ALIASES").unwrap_or_default();
        let extra_aliases_env = env::var("EXTRA_MODEL_ALIASES").unwrap_or_default();
        let (ordered_aliases, alias_map, allowed_models) =
            merge_aliases(disable_defaults, &[&model_aliases_env, &extra_aliases_env])?;

        let static_access_token = env::var("GCP_ACCESS_TOKEN")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());

        let upstream_client = reqwest::Client::builder()
            .connect_timeout(Duration::from_secs(15))
            .read_timeout(Duration::from_secs_f64(read_timeout_secs))
            .pool_max_idle_per_host(20)
            .tcp_keepalive(Some(Duration::from_secs(60)))
            .build()
            .map_err(|e| format!("Failed to build upstream HTTP client: {}", e))?;

        let metadata_client = reqwest::Client::builder()
            .connect_timeout(Duration::from_secs(5))
            .timeout(Duration::from_secs(10))
            .build()
            .map_err(|e| format!("Failed to build metadata HTTP client: {}", e))?;

        Ok(Self {
            project_id,
            location,
            upstream_url,
            proxy_api_key_bytes: proxy_api_key.into_bytes(),
            strict_models,
            max_request_bytes,
            max_completion_n,
            read_timeout_secs,
            ordered_aliases,
            alias_map,
            allowed_models,
            upstream_client,
            metadata_client,
            static_access_token,
            token_cache: Mutex::new(None),
        })
    }

    async fn get_access_token(&self, force_refresh: bool) -> Result<String, AppError> {
        if let Some(ref static_tok) = self.static_access_token {
            return Ok(static_tok.clone());
        }

        let mut guard = self.token_cache.lock().await;
        if !force_refresh {
            if let Some(ref cached) = *guard {
                if Instant::now() + TOKEN_REFRESH_BUFFER < cached.expires_at {
                    return Ok(cached.token.clone());
                }
            }
        }

        let resp = self
            .metadata_client
            .get(METADATA_TOKEN_URL)
            .header("Metadata-Flavor", "Google")
            .send()
            .await
            .map_err(|e| {
                log_error!("Failed to contact GCP metadata server for IAM token: {}", e);
                AppError::status_code(
                    StatusCode::BAD_GATEWAY,
                    "GCP IAM token refresh failed; check Cloud Run logs for details",
                    "iam_auth_error",
                )
            })?;

        if !resp.status().is_success() {
            let status = resp.status();
            let body_text = resp.text().await.unwrap_or_default();
            log_error!(
                "GCP metadata server returned HTTP {}: {}",
                status.as_u16(),
                body_text
            );
            return Err(AppError::status_code(
                StatusCode::BAD_GATEWAY,
                "GCP IAM token refresh failed; check Cloud Run logs for details",
                "iam_auth_error",
            ));
        }

        let parsed: MetadataTokenResponse = resp.json().await.map_err(|e| {
            log_error!("Failed to parse GCP metadata token response: {}", e);
            AppError::status_code(
                StatusCode::BAD_GATEWAY,
                "GCP IAM token refresh failed; check Cloud Run logs for details",
                "iam_auth_error",
            )
        })?;

        let expires_at = Instant::now() + Duration::from_secs(parsed.expires_in);
        let token = parsed.access_token;
        *guard = Some(CachedToken {
            token: token.clone(),
            expires_at,
        });
        Ok(token)
    }
}

fn verify_api_key(headers: &HeaderMap, expected_bytes: &[u8]) -> Result<(), AppError> {
    let auth = headers
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");

    let token = if auth.len() >= 7 && auth[..7].eq_ignore_ascii_case("bearer ") {
        auth[7..].trim()
    } else {
        ""
    };

    let token_bytes = token.as_bytes();
    let matches = !token_bytes.is_empty()
        && token_bytes.len() == expected_bytes.len()
        && bool::from(token_bytes.ct_eq(expected_bytes));

    if !matches {
        return Err(AppError::new(
            StatusCode::UNAUTHORIZED,
            "Invalid API key",
            "authentication_error",
            "invalid_api_key",
        ));
    }
    Ok(())
}

fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

async fn health() -> Json<Value> {
    Json(json!({ "status": "ok" }))
}

async fn list_models(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
) -> Result<Json<Value>, AppError> {
    verify_api_key(&headers, &state.proxy_api_key_bytes)?;
    let now = unix_now();

    let mut seen = HashSet::with_capacity(state.ordered_aliases.len() * 2);
    let mut data = Vec::with_capacity(state.ordered_aliases.len() * 2);

    for (k, _) in &state.ordered_aliases {
        if seen.insert(k.as_str()) {
            data.push(json!({
                "id": k,
                "object": "model",
                "created": now,
                "owned_by": "vertex-ai",
            }));
        }
    }
    for (_, v) in &state.ordered_aliases {
        if seen.insert(v.as_str()) {
            data.push(json!({
                "id": v,
                "object": "model",
                "created": now,
                "owned_by": "vertex-ai",
            }));
        }
    }

    Ok(Json(json!({
        "object": "list",
        "data": data,
    })))
}

async fn retrieve_model(
    State(state): State<Arc<AppState>>,
    Path(raw_model_id): Path<String>,
    headers: HeaderMap,
) -> Result<Json<Value>, AppError> {
    verify_api_key(&headers, &state.proxy_api_key_bytes)?;
    let model_id = raw_model_id.trim_start_matches('/');
    if state.strict_models && !state.allowed_models.contains(model_id) {
        return Err(AppError::new(
            StatusCode::NOT_FOUND,
            format!("Model '{}' is not in allowed list", model_id),
            "invalid_request_error",
            "not_found",
        ));
    }
    Ok(Json(json!({
        "id": model_id,
        "object": "model",
        "created": unix_now(),
        "owned_by": "vertex-ai",
    })))
}

async fn read_json_object_body(
    headers: &HeaderMap,
    body: Body,
    max_bytes: usize,
) -> Result<serde_json::Map<String, Value>, AppError> {
    if let Some(cl_val) = headers.get(header::CONTENT_LENGTH) {
        if let Ok(cl_str) = cl_val.to_str() {
            if let Ok(cl) = cl_str.trim().parse::<usize>() {
                if cl > max_bytes {
                    return Err(AppError::new(
                        StatusCode::PAYLOAD_TOO_LARGE,
                        format!(
                            "Request body exceeds maximum allowed size ({} bytes)",
                            max_bytes
                        ),
                        "invalid_request_error",
                        "request_too_large",
                    ));
                }
            }
        }
    }

    let bytes = to_bytes(body, max_bytes).await.map_err(|_| {
        AppError::new(
            StatusCode::PAYLOAD_TOO_LARGE,
            format!(
                "Request body exceeds maximum allowed size ({} bytes)",
                max_bytes
            ),
            "invalid_request_error",
            "request_too_large",
        )
    })?;

    let value: Value = serde_json::from_slice(&bytes).map_err(|_| {
        AppError::status_code(
            StatusCode::BAD_REQUEST,
            "Invalid JSON payload",
            "invalid_request_error",
        )
    })?;

    match value {
        Value::Object(map) => Ok(map),
        _ => Err(AppError::status_code(
            StatusCode::BAD_REQUEST,
            "JSON payload must be an object",
            "invalid_request_error",
        )),
    }
}

fn map_reqwest_error(err: reqwest::Error, kind: &str) -> AppError {
    if err.is_timeout() {
        log_warn!("Vertex AI upstream {} timed out: {}", kind, err);
        AppError::status_code(
            StatusCode::GATEWAY_TIMEOUT,
            "Vertex AI upstream timed out",
            "upstream_timeout",
        )
    } else {
        log_warn!("Vertex AI upstream {} connection error: {}", kind, err);
        AppError::status_code(
            StatusCode::BAD_GATEWAY,
            "Vertex AI upstream connection error",
            "upstream_error",
        )
    }
}

async fn send_upstream_with_retry(
    state: &AppState,
    body_bytes: Bytes,
    kind: &str,
) -> Result<reqwest::Response, AppError> {
    let mut token = state.get_access_token(false).await?;
    let mut resp = state
        .upstream_client
        .post(&state.upstream_url)
        .header(header::AUTHORIZATION, format!("Bearer {}", token))
        .header(header::CONTENT_TYPE, "application/json")
        .body(body_bytes.clone())
        .send()
        .await
        .map_err(|e| map_reqwest_error(e, kind))?;

    if resp.status() == reqwest::StatusCode::UNAUTHORIZED {
        drop(resp);
        token = state.get_access_token(true).await?;
        resp = state
            .upstream_client
            .post(&state.upstream_url)
            .header(header::AUTHORIZATION, format!("Bearer {}", token))
            .header(header::CONTENT_TYPE, "application/json")
            .body(body_bytes)
            .send()
            .await
            .map_err(|e| map_reqwest_error(e, kind))?;
    }

    Ok(resp)
}

fn build_passthrough_response(
    status: StatusCode,
    content_type: Option<HeaderValue>,
    body: Bytes,
) -> Response {
    let ct = content_type.unwrap_or_else(|| HeaderValue::from_static("application/json"));
    Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, ct)
        .body(Body::from(body))
        .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
}

async fn chat_completions(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    body: Body,
) -> Result<Response, AppError> {
    verify_api_key(&headers, &state.proxy_api_key_bytes)?;
    let mut payload = read_json_object_body(&headers, body, state.max_request_bytes).await?;

    let raw_model = payload
        .get("model")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("")
        .to_string();

    if raw_model.is_empty() {
        return Err(AppError::status_code(
            StatusCode::BAD_REQUEST,
            "Field 'model' is required",
            "invalid_request_error",
        ));
    }

    if state.strict_models && !state.allowed_models.contains(&raw_model) {
        return Err(AppError::status_code(
            StatusCode::BAD_REQUEST,
            format!("Model '{}' is not allowed (STRICT_MODELS=true)", raw_model),
            "invalid_request_error",
        ));
    }

    if let Some(raw_n) = payload.get("n") {
        if !raw_n.is_null() {
            let valid_n = raw_n
                .as_i64()
                .map(|n| n >= 1 && n <= state.max_completion_n)
                .unwrap_or(false);
            if !valid_n {
                return Err(AppError::status_code(
                    StatusCode::BAD_REQUEST,
                    format!(
                        "Field 'n' must be an integer between 1 and {}",
                        state.max_completion_n
                    ),
                    "invalid_request_error",
                ));
            }
        }
    }

    let resolved_model = state
        .alias_map
        .get(&raw_model)
        .cloned()
        .unwrap_or(raw_model);
    payload.insert("model".to_string(), Value::String(resolved_model));

    let is_stream = payload
        .get("stream")
        .and_then(|v| v.as_bool())
        == Some(true);

    let serialized = Bytes::from(serde_json::to_vec(&payload).map_err(|_| {
        AppError::status_code(
            StatusCode::INTERNAL_SERVER_ERROR,
            "Failed to serialize upstream payload",
            "internal_error",
        )
    })?);

    let kind = if is_stream { "stream" } else { "request" };
    let upstream = send_upstream_with_retry(&state, serialized, kind).await?;
    let status = StatusCode::from_u16(upstream.status().as_u16())
        .unwrap_or(StatusCode::BAD_GATEWAY);
    let content_type = upstream.headers().get(header::CONTENT_TYPE).cloned();

    if is_stream {
        if status != StatusCode::OK {
            let err_bytes = upstream
                .bytes()
                .await
                .map_err(|e| map_reqwest_error(e, "stream"))?;
            return Ok(build_passthrough_response(status, content_type, err_bytes));
        }

        let stream_body = Body::from_stream(upstream.bytes_stream());
        return Ok(Response::builder()
            .status(StatusCode::OK)
            .header(header::CONTENT_TYPE, "text/event-stream")
            .header(header::CACHE_CONTROL, "no-cache")
            .header("x-accel-buffering", "no")
            .body(stream_body)
            .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response()));
    }

    let resp_bytes = upstream
        .bytes()
        .await
        .map_err(|e| map_reqwest_error(e, "request"))?;
    Ok(build_passthrough_response(status, content_type, resp_bytes))
}

fn build_router(state: Arc<AppState>) -> Router {
    Router::new()
        .route("/health", get(health))
        .route("/healthz", get(health))
        .route("/v1/models", get(list_models))
        .route("/models", get(list_models))
        .route("/v1/v1/models", get(list_models))
        .route("/v1/models/{*model_id}", get(retrieve_model))
        .route("/models/{*model_id}", get(retrieve_model))
        .route("/v1/v1/models/{*model_id}", get(retrieve_model))
        .route("/v1/chat/completions", post(chat_completions))
        .route("/chat/completions", post(chat_completions))
        .route("/v1/v1/chat/completions", post(chat_completions))
        .with_state(state)
}

async fn shutdown_signal() {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };

    #[cfg(unix)]
    let terminate = async {
        if let Ok(mut sig) =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        {
            sig.recv().await;
        }
    };

    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();

    tokio::select! {
        _ = ctrl_c => {},
        _ = terminate => {},
    }
    log_info!("Received shutdown signal; exiting cleanly");
}

#[tokio::main]
async fn main() {
    init_log_level(&env::var("LOG_LEVEL").unwrap_or_else(|_| "INFO".to_string()));

    let state = match AppState::from_env() {
        Ok(s) => Arc::new(s),
        Err(msg) => {
            log_error!("{}", msg);
            std::process::exit(1);
        }
    };

    let port: u16 = env::var("PORT")
        .ok()
        .and_then(|p| p.trim().parse().ok())
        .unwrap_or(8080);

    log_info!(
        "Starting proxy project={} location={} aliases={} strict_models={} read_timeout={}s max_request_bytes={} max_n={}",
        state.project_id,
        state.location,
        state.ordered_aliases.len(),
        state.strict_models,
        state.read_timeout_secs,
        state.max_request_bytes,
        state.max_completion_n,
    );

    let addr = SocketAddr::from(([0, 0, 0, 0], port));
    let listener = match TcpListener::bind(addr).await {
        Ok(l) => l,
        Err(e) => {
            log_error!("Failed to bind {}: {}", addr, e);
            std::process::exit(1);
        }
    };

    log_info!("Listening on http://{}", addr);

    if let Err(e) = axum::serve(listener, build_router(state))
        .with_graceful_shutdown(shutdown_signal())
        .await
    {
        log_error!("Server error: {}", e);
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::Request;
    use tower::ServiceExt;

    fn test_state(strict_models: bool, max_request_bytes: usize, max_n: i64) -> Arc<AppState> {
        let (ordered_aliases, alias_map, allowed_models) =
            merge_aliases(false, &[]).expect("default aliases");
        Arc::new(AppState {
            project_id: "test-proj".to_string(),
            location: "global".to_string(),
            upstream_url: "http://127.0.0.1:9/unused".to_string(),
            proxy_api_key_bytes: b"sk-test-secret-key".to_vec(),
            strict_models,
            max_request_bytes,
            max_completion_n: max_n,
            read_timeout_secs: 60.0,
            ordered_aliases,
            alias_map,
            allowed_models,
            upstream_client: reqwest::Client::new(),
            metadata_client: reqwest::Client::new(),
            static_access_token: Some("fake-token".to_string()),
            token_cache: Mutex::new(None),
        })
    }

    #[test]
    fn test_validate_location() {
        assert_eq!(validate_location("global").unwrap(), "global");
        assert_eq!(validate_location("  GLOBAL ").unwrap(), "global");
        assert_eq!(validate_location("us-central1").unwrap(), "us-central1");
        assert_eq!(validate_location("europe-west12").unwrap(), "europe-west12");
        assert!(validate_location("").is_err());
        assert!(validate_location("us-central").is_err());
        assert!(validate_location("us-central123").is_err());
        assert!(validate_location("us-central1/evil").is_err());
        assert!(validate_location("a-b1").is_err());
        assert!(validate_location("us-east-1").is_err());
    }

    #[test]
    fn test_parse_and_merge_aliases() {
        let parsed = parse_alias_env("r1=deepseek-ai/deepseek-r1; glm=zai-org/glm-5.2-maas").unwrap();
        assert_eq!(parsed.len(), 2);
        assert_eq!(parsed[0], ("r1".to_string(), "deepseek-ai/deepseek-r1".to_string()));

        let parsed_json = parse_alias_env(r#"{"ds":"deepseek-ai/custom"}"#).unwrap();
        assert_eq!(parsed_json, vec![("ds".to_string(), "deepseek-ai/custom".to_string())]);

        let (ordered, map, allowed) = merge_aliases(
            false,
            &["deepseek-v4.1-flash=deepseek-ai/override;glm=zai-org/glm-5.2-maas"],
        )
        .unwrap();
        assert_eq!(ordered.len(), 5);
        assert_eq!(ordered[0].0, "deepseek-v4.1-flash");
        assert_eq!(map.get("deepseek-v4.1-flash").unwrap(), "deepseek-ai/override");
        assert!(allowed.contains("glm"));
        assert!(allowed.contains("zai-org/glm-5.2-maas"));
    }

    #[tokio::test]
    async fn test_health_and_auth_and_models() {
        let app = build_router(test_state(true, 1024, 1));

        // /health requires no auth
        let res = app
            .clone()
            .oneshot(Request::builder().uri("/health").body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::OK);

        // /v1/models without key -> 401 OpenAI error
        let res = app
            .clone()
            .oneshot(Request::builder().uri("/v1/models").body(Body::empty()).unwrap())
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::UNAUTHORIZED);
        let body = to_bytes(res.into_body(), 4096).await.unwrap();
        let v: Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(v["error"]["code"], "invalid_api_key");

        // /v1/models with valid key -> 200 list of 8 entries (4 keys + 4 values)
        let res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/v1/models")
                    .header("Authorization", "Bearer sk-test-secret-key")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::OK);
        let body = to_bytes(res.into_body(), 8192).await.unwrap();
        let v: Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(v["object"], "list");
        assert_eq!(v["data"].as_array().unwrap().len(), 8);

        // /v1/models/{publisher}/{model} with slash
        let res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/v1/models/deepseek-ai/deepseek-v4.1-flash-1017-maas")
                    .header("Authorization", "bearer sk-test-secret-key")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::OK);

        // Disallowed model -> 404
        let res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/v1/models/openai/gpt-99")
                    .header("Authorization", "Bearer sk-test-secret-key")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn test_chat_completions_guardrails() {
        let app = build_router(test_state(true, 128, 1));

        // 413 payload too large
        let big = "a".repeat(200);
        let res = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/v1/chat/completions")
                    .header("Authorization", "Bearer sk-test-secret-key")
                    .body(Body::from(big))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::PAYLOAD_TOO_LARGE);

        // 400 non-allowlisted model
        let res = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/v1/chat/completions")
                    .header("Authorization", "Bearer sk-test-secret-key")
                    .body(Body::from(r#"{"model":"unauthorized/model"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::BAD_REQUEST);

        // 400 n > MAX_COMPLETION_N
        let res = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/v1/chat/completions")
                    .header("Authorization", "Bearer sk-test-secret-key")
                    .body(Body::from(r#"{"model":"deepseek-v4.1-flash","n":2}"#))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::BAD_REQUEST);

        // 400 n is boolean
        let res = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/v1/chat/completions")
                    .header("Authorization", "Bearer sk-test-secret-key")
                    .body(Body::from(r#"{"model":"deepseek-v4.1-flash","n":true}"#))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::BAD_REQUEST);
    }
}
