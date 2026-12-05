import asyncio
import datetime
import json
import logging
import os
import re
import secrets
import time
from contextlib import asynccontextmanager

import google.auth
import httpx
from fastapi import FastAPI, HTTPException, Request, Response
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse, StreamingResponse
from google.auth.transport.requests import Request as GoogleAuthRequest

logging.basicConfig(level=os.environ.get("LOG_LEVEL", "INFO").upper())
logger = logging.getLogger("vertex-openai-proxy")

# Strict allowlist for Vertex AI locations (prevents SSRF / token exfiltration via hostname injection)
LOCATION_RE = re.compile(r"^(?:global|us|eu|[a-z]{2,20}-[a-z]{2,20}[0-9]{1,2})$")


def validate_location(loc: str) -> str:
    cleaned = loc.strip().lower()
    if not LOCATION_RE.fullmatch(cleaned):
        raise ValueError(
            f"Invalid Vertex AI location '{loc}'. Expected 'global', 'us', 'eu', or a GCP region like 'us-central1'."
        )
    return cleaned


PROJECT_ID = os.environ["GCP_PROJECT_ID"].strip()
DEFAULT_LOCATION = validate_location(os.environ.get("GCP_LOCATION", "global") or "global")
PROXY_API_KEY = os.environ["PROXY_API_KEY"]
READ_TIMEOUT = float(os.environ.get("UPSTREAM_READ_TIMEOUT", "600"))
TOKEN_REFRESH_BUFFER = datetime.timedelta(minutes=5)


def build_upstream_url(location: str) -> str:
    loc = validate_location(location)
    if loc == "global":
        return (
            f"https://aiplatform.googleapis.com/v1/projects/{PROJECT_ID}"
            f"/locations/global/endpoints/openapi/chat/completions"
        )
    return (
        f"https://{loc}-aiplatform.googleapis.com/v1/projects/{PROJECT_ID}"
        f"/locations/{loc}/endpoints/openapi/chat/completions"
    )


# 預設短名稱對應表（可透過 MODEL_ALIASES 新增/覆寫；支援在環境變數內用 publisher/model@location 指定特定區域）
DEFAULT_MODEL_ALIASES: dict[str, str] = {
    "deepseek-v4.1-flash": "deepseek-ai/deepseek-v4.1-flash-1017-maas",
    "gemini-3.8-flash": "google/gemini-3.8-flash",
    "gemini-2.5-flash": "google/gemini-2.5-flash",
    "gemini-3.1-pro": "google/gemini-3.1-pro-preview",
}


def parse_alias_env(raw: str) -> dict[str, str]:
    """解析自訂模型別名環境變數，同時支援 JSON 物件與分號/逗號/換行分隔的 alias=publisher/model[@location] 格式。"""
    raw = raw.strip()
    if not raw:
        return {}
    if raw.startswith("{"):
        parsed = json.loads(raw)
        if not isinstance(parsed, dict):
            raise ValueError("MODEL_ALIASES JSON must be an object")
        return {
            str(k).strip(): str(v).strip()
            for k, v in parsed.items()
            if str(k).strip() and str(v).strip()
        }

    aliases: dict[str, str] = {}
    for item in re.split(r"[;,\n]+", raw):
        item = item.strip()
        if not item:
            continue
        if "=" not in item:
            logger.warning("Skipping malformed model alias entry (missing '='): %s", item)
            continue
        alias, target = item.split("=", 1)
        alias, target = alias.strip(), target.strip()
        if alias and target:
            aliases[alias] = target
    return aliases


def build_model_routes() -> dict[str, tuple[str, str]]:
    """在啟動時解析並驗證所有別名的目標模型與區域；客戶端請求不可動態指定 @location。"""
    disable_defaults = os.environ.get("DISABLE_DEFAULT_ALIASES", "").strip().lower() in {
        "1",
        "true",
        "yes",
    }
    merged: dict[str, str] = {} if disable_defaults else dict(DEFAULT_MODEL_ALIASES)
    for env_name in ("MODEL_ALIASES", "EXTRA_MODEL_ALIASES"):
        raw = os.environ.get(env_name, "")
        if raw.strip():
            merged.update(parse_alias_env(raw))

    routes: dict[str, tuple[str, str]] = {}
    for alias, target in merged.items():
        if "@" in target:
            model_id, loc = target.rsplit("@", 1)
            model_id = model_id.strip()
            if not model_id:
                raise ValueError(f"Empty model ID in alias '{alias}={target}'")
            routes[alias] = (model_id, validate_location(loc))
        else:
            routes[alias] = (target.strip(), DEFAULT_LOCATION)
    return routes


def resolve_model_and_location(raw_model: str) -> tuple[str, str]:
    """僅在命中伺服器端別名表時套用模型與區域轉換；未命中則一律走預設區域，封死客戶端 SSRF。"""
    if raw_model in MODEL_ROUTES:
        return MODEL_ROUTES[raw_model]
    return raw_model, DEFAULT_LOCATION


MODEL_ROUTES = build_model_routes()
token_lock = asyncio.Lock()


class IAMAuthError(Exception):
    """Raised when acquiring or refreshing the GCP OAuth access token fails."""


def _needs_refresh(creds) -> bool:
    if not creds or not creds.token or not creds.valid:
        return True
    expiry = getattr(creds, "expiry", None)
    if expiry is not None:
        now = datetime.datetime.now(datetime.timezone.utc)
        if expiry.tzinfo is None:
            expiry = expiry.replace(tzinfo=datetime.timezone.utc)
        if expiry - now < TOKEN_REFRESH_BUFFER:
            return True
    return False


async def get_access_token(app: FastAPI, force_refresh: bool = False) -> str:
    creds = getattr(app.state, "credentials", None)
    if not force_refresh and not _needs_refresh(creds):
        return creds.token
    try:
        async with token_lock:
            creds = getattr(app.state, "credentials", None)
            if creds is None:
                creds, _ = await asyncio.to_thread(
                    google.auth.default,
                    scopes=["https://www.googleapis.com/auth/cloud-platform"],
                )
                app.state.credentials = creds
            if force_refresh or _needs_refresh(creds):
                await asyncio.to_thread(creds.refresh, GoogleAuthRequest())
        return creds.token
    except Exception as exc:
        logger.exception("Failed to acquire/refresh GCP access token")
        raise IAMAuthError(str(exc)) from exc


@asynccontextmanager
async def lifespan(app: FastAPI):
    logger.info(
        "Starting proxy for project=%s default_location=%s aliases=%d read_timeout=%ss",
        PROJECT_ID,
        DEFAULT_LOCATION,
        len(MODEL_ROUTES),
        READ_TIMEOUT,
    )
    app.state.credentials = None
    # read timeout 控制思考等待與兩個 SSE chunk 之間的最大閒置秒數（預設 600 秒）
    app.state.client = httpx.AsyncClient(
        timeout=httpx.Timeout(connect=15.0, read=READ_TIMEOUT, write=60.0, pool=15.0),
        limits=httpx.Limits(max_keepalive_connections=20, max_connections=50),
    )
    yield
    await app.state.client.aclose()


app = FastAPI(title="Milk That Vertex $10 Proxy", lifespan=lifespan)
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["GET", "POST", "OPTIONS"],
    allow_headers=["*"],
)


def openai_error_response(
    status_code: int, message: str, err_type: str, err_code: str | int | None = None
) -> JSONResponse:
    return JSONResponse(
        status_code=status_code,
        content={
            "error": {
                "message": message,
                "type": err_type,
                "param": None,
                "code": err_code if err_code is not None else status_code,
            }
        },
    )


@app.exception_handler(HTTPException)
async def http_exception_handler(_request: Request, exc: HTTPException) -> JSONResponse:
    if exc.status_code == 401:
        return openai_error_response(
            401, str(exc.detail), "authentication_error", "invalid_api_key"
        )
    return openai_error_response(
        exc.status_code, str(exc.detail), "invalid_request_error", exc.status_code
    )


def verify_api_key(request: Request) -> None:
    auth = request.headers.get("authorization", "")
    token = auth[7:].strip() if auth.lower().startswith("bearer ") else ""
    if not token or not secrets.compare_digest(token, PROXY_API_KEY):
        raise HTTPException(status_code=401, detail="Invalid API key")


@app.get("/healthz")
async def healthz():
    return {"status": "ok"}


@app.get("/v1/models")
@app.get("/models")
@app.get("/v1/v1/models")
async def list_models(request: Request):
    verify_api_key(request)
    now = int(time.time())
    target_models = [model_id for model_id, _ in MODEL_ROUTES.values()]
    model_ids = list(dict.fromkeys(list(MODEL_ROUTES.keys()) + target_models))
    return {
        "object": "list",
        "data": [
            {"id": m, "object": "model", "created": now, "owned_by": "vertex-ai"}
            for m in model_ids
        ],
    }


@app.get("/v1/models/{model_id:path}")
@app.get("/models/{model_id:path}")
@app.get("/v1/v1/models/{model_id:path}")
async def retrieve_model(model_id: str, request: Request):
    verify_api_key(request)
    return {
        "id": model_id,
        "object": "model",
        "created": int(time.time()),
        "owned_by": "vertex-ai",
    }


@app.post("/v1/chat/completions")
@app.post("/chat/completions")
@app.post("/v1/v1/chat/completions")
async def chat_completions(request: Request):
    verify_api_key(request)
    try:
        payload = await request.json()
    except Exception as exc:
        raise HTTPException(status_code=400, detail="Invalid JSON payload") from exc

    if not isinstance(payload, dict):
        raise HTTPException(status_code=400, detail="JSON payload must be an object")

    raw_model = str(payload.get("model", "")).strip()
    if not raw_model:
        raise HTTPException(status_code=400, detail="Field 'model' is required")

    resolved_model, target_location = resolve_model_and_location(raw_model)
    payload["model"] = resolved_model
    upstream_url = build_upstream_url(target_location)

    client: httpx.AsyncClient = request.app.state.client

    try:
        access_token = await get_access_token(request.app)
    except IAMAuthError as exc:
        return openai_error_response(
            502, f"GCP IAM token refresh failed: {exc}", "iam_auth_error"
        )

    headers = {
        "Authorization": f"Bearer {access_token}",
        "Content-Type": "application/json",
    }

    if payload.get("stream"):
        upstream: httpx.Response | None = None
        try:
            req = client.build_request("POST", upstream_url, json=payload, headers=headers)
            upstream = await client.send(req, stream=True)

            # 若恰逢權杖在網路傳輸瞬間過期收到 401，強制重刷一次權杖重試
            if upstream.status_code == 401:
                await upstream.aclose()
                upstream = None
                access_token = await get_access_token(request.app, force_refresh=True)
                headers["Authorization"] = f"Bearer {access_token}"
                req = client.build_request("POST", upstream_url, json=payload, headers=headers)
                upstream = await client.send(req, stream=True)

            # 上游若回 400/403/404/429，必須直接還原狀態碼與錯誤內容，不可包成 SSE 200
            if upstream.status_code != 200:
                error_body = await upstream.aread()
                status_code = upstream.status_code
                media_type = upstream.headers.get("content-type", "application/json")
                await upstream.aclose()
                upstream = None
                return Response(
                    content=error_body,
                    status_code=status_code,
                    media_type=media_type,
                )
        except IAMAuthError as exc:
            if upstream is not None:
                await upstream.aclose()
            return openai_error_response(
                502, f"GCP IAM token refresh failed: {exc}", "iam_auth_error"
            )
        except httpx.TimeoutException as exc:
            if upstream is not None:
                await upstream.aclose()
            return openai_error_response(
                504, f"Vertex AI upstream timed out: {exc}", "upstream_timeout"
            )
        except httpx.RequestError as exc:
            if upstream is not None:
                await upstream.aclose()
            return openai_error_response(
                502, f"Vertex AI upstream connection error: {exc}", "upstream_error"
            )
        except BaseException:
            if upstream is not None:
                await upstream.aclose()
            raise

        async def stream_generator(resp: httpx.Response):
            try:
                async for chunk in resp.aiter_bytes():
                    yield chunk
            finally:
                await resp.aclose()

        return StreamingResponse(
            stream_generator(upstream),
            media_type="text/event-stream",
            headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"},
        )

    try:
        upstream = await client.post(upstream_url, json=payload, headers=headers)
        if upstream.status_code == 401:
            access_token = await get_access_token(request.app, force_refresh=True)
            headers["Authorization"] = f"Bearer {access_token}"
            upstream = await client.post(upstream_url, json=payload, headers=headers)
    except IAMAuthError as exc:
        return openai_error_response(
            502, f"GCP IAM token refresh failed: {exc}", "iam_auth_error"
        )
    except httpx.TimeoutException as exc:
        return openai_error_response(
            504, f"Vertex AI upstream timed out: {exc}", "upstream_timeout"
        )
    except httpx.RequestError as exc:
        return openai_error_response(
            502, f"Vertex AI upstream connection error: {exc}", "upstream_error"
        )

    return Response(
        content=upstream.content,
        status_code=upstream.status_code,
        media_type=upstream.headers.get("content-type", "application/json"),
    )
