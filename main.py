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
from fastapi.responses import JSONResponse, StreamingResponse
from google.auth.transport.requests import Request as GoogleAuthRequest
from starlette.exceptions import HTTPException as StarletteHTTPException

logging.basicConfig(level=os.environ.get("LOG_LEVEL", "INFO").upper())
logger = logging.getLogger("vertex-openai-proxy")

LOCATION_RE = re.compile(r"^(?:global|[a-z]{2,20}-[a-z]{2,20}[0-9]{1,2})$")


def _is_truthy(val: str) -> bool:
    return val.strip().lower() in {"1", "true", "yes"}


def validate_location(loc: str) -> str:
    cleaned = loc.strip().lower()
    if not LOCATION_RE.fullmatch(cleaned):
        raise ValueError(
            f"Invalid Vertex AI location '{loc}'. Keep default 'global' or specify a valid GCP region like 'us-central1'."
        )
    return cleaned


PROJECT_ID = os.environ["GCP_PROJECT_ID"].strip()
LOCATION = validate_location(os.environ.get("GCP_LOCATION", "global") or "global")
PROXY_API_KEY_BYTES = os.environ["PROXY_API_KEY"].encode("utf-8")
READ_TIMEOUT = float(os.environ.get("UPSTREAM_READ_TIMEOUT", "600"))
STRICT_MODELS = _is_truthy(os.environ.get("STRICT_MODELS", "true"))
MAX_REQUEST_BYTES = int(os.environ.get("MAX_REQUEST_BYTES", str(8 * 1024 * 1024)))
MAX_COMPLETION_N = int(os.environ.get("MAX_COMPLETION_N", "1"))
TOKEN_REFRESH_BUFFER = datetime.timedelta(minutes=5)

if LOCATION == "global":
    UPSTREAM_URL = (
        f"https://aiplatform.googleapis.com/v1/projects/{PROJECT_ID}"
        f"/locations/global/endpoints/openapi/chat/completions"
    )
else:
    UPSTREAM_URL = (
        f"https://{LOCATION}-aiplatform.googleapis.com/v1/projects/{PROJECT_ID}"
        f"/locations/{LOCATION}/endpoints/openapi/chat/completions"
    )

# 預設短名稱對應表（可透過 MODEL_ALIASES 新增/覆寫，或設 DISABLE_DEFAULT_ALIASES=true 停用預設）
DEFAULT_MODEL_ALIASES: dict[str, str] = {
    "deepseek-v4.1-flash": "deepseek-ai/deepseek-v4.1-flash-1017-maas",
    "gemini-4-hydrogen": "google/gemini-4-hydrogen",
    "gemini-4-neon": "google/gemini-4-neon",
    "gemini-3.8-flash": "google/gemini-3.8-flash",
}


def parse_alias_env(raw: str) -> dict[str, str]:
    """解析自訂模型別名環境變數，同時支援 JSON 物件與分號/逗號/換行分隔的 alias=publisher/model 格式。"""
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


def load_model_aliases() -> dict[str, str]:
    merged: dict[str, str] = (
        {} if _is_truthy(os.environ.get("DISABLE_DEFAULT_ALIASES", "")) else dict(DEFAULT_MODEL_ALIASES)
    )
    for env_name in ("MODEL_ALIASES", "EXTRA_MODEL_ALIASES"):
        raw = os.environ.get(env_name, "")
        if raw.strip():
            merged.update(parse_alias_env(raw))
    return merged


MODEL_ALIASES = load_model_aliases()
ALLOWED_MODELS = set(MODEL_ALIASES.keys()) | set(MODEL_ALIASES.values())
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
        "Starting proxy project=%s location=%s aliases=%d strict_models=%s read_timeout=%ss max_request_bytes=%d max_n=%d",
        PROJECT_ID,
        LOCATION,
        len(MODEL_ALIASES),
        STRICT_MODELS,
        READ_TIMEOUT,
        MAX_REQUEST_BYTES,
        MAX_COMPLETION_N,
    )
    app.state.credentials = None
    app.state.client = httpx.AsyncClient(
        timeout=httpx.Timeout(connect=15.0, read=READ_TIMEOUT, write=60.0, pool=15.0),
        limits=httpx.Limits(max_keepalive_connections=20, max_connections=50),
    )
    yield
    await app.state.client.aclose()


app = FastAPI(
    title="Vertex OpenAI Proxy",
    docs_url=None,
    redoc_url=None,
    openapi_url=None,
    lifespan=lifespan,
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


@app.exception_handler(StarletteHTTPException)
async def http_exception_handler(
    _request: Request, exc: StarletteHTTPException
) -> JSONResponse:
    if exc.status_code == 401:
        return openai_error_response(
            401, str(exc.detail), "authentication_error", "invalid_api_key"
        )
    if exc.status_code == 404:
        return openai_error_response(
            404, str(exc.detail), "invalid_request_error", "not_found"
        )
    if exc.status_code == 413:
        return openai_error_response(
            413, str(exc.detail), "invalid_request_error", "request_too_large"
        )
    return openai_error_response(
        exc.status_code, str(exc.detail), "invalid_request_error", exc.status_code
    )


def verify_api_key(request: Request) -> None:
    auth = request.headers.get("authorization", "")
    token = auth[7:].strip() if auth.lower().startswith("bearer ") else ""
    if not token or not secrets.compare_digest(token.encode("utf-8"), PROXY_API_KEY_BYTES):
        raise HTTPException(status_code=401, detail="Invalid API key")


# Note: Cloud Run's Google Front End intercepts external requests to '*z' paths like '/healthz',
# so '/health' is used for external checks while '/healthz' is kept for internal container probes.
@app.get("/health")
@app.get("/healthz")
async def health():
    return {"status": "ok"}


@app.get("/v1/models")
@app.get("/models")
@app.get("/v1/v1/models")
async def list_models(request: Request):
    verify_api_key(request)
    now = int(time.time())
    model_ids = list(
        dict.fromkeys(list(MODEL_ALIASES.keys()) + list(MODEL_ALIASES.values()))
    )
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
    if STRICT_MODELS and model_id not in ALLOWED_MODELS:
        raise HTTPException(status_code=404, detail=f"Model '{model_id}' is not in allowed list")
    return {
        "id": model_id,
        "object": "model",
        "created": int(time.time()),
        "owned_by": "vertex-ai",
    }


async def read_json_body(request: Request) -> dict:
    content_length = request.headers.get("content-length")
    if content_length is not None:
        try:
            if int(content_length) > MAX_REQUEST_BYTES:
                raise HTTPException(
                    status_code=413,
                    detail=f"Request body exceeds maximum allowed size ({MAX_REQUEST_BYTES} bytes)",
                )
        except ValueError:
            pass

    chunks = bytearray()
    async for chunk in request.stream():
        chunks.extend(chunk)
        if len(chunks) > MAX_REQUEST_BYTES:
            raise HTTPException(
                status_code=413,
                detail=f"Request body exceeds maximum allowed size ({MAX_REQUEST_BYTES} bytes)",
            )

    try:
        payload = json.loads(bytes(chunks))
    except Exception as exc:
        raise HTTPException(status_code=400, detail="Invalid JSON payload") from exc

    if not isinstance(payload, dict):
        raise HTTPException(status_code=400, detail="JSON payload must be an object")
    return payload


@app.post("/v1/chat/completions")
@app.post("/chat/completions")
@app.post("/v1/v1/chat/completions")
async def chat_completions(request: Request):
    verify_api_key(request)
    payload = await read_json_body(request)

    raw_model = str(payload.get("model", "")).strip()
    if not raw_model:
        raise HTTPException(status_code=400, detail="Field 'model' is required")
    if STRICT_MODELS and raw_model not in ALLOWED_MODELS:
        raise HTTPException(
            status_code=400,
            detail=f"Model '{raw_model}' is not allowed (STRICT_MODELS=true)",
        )

    raw_n = payload.get("n")
    if raw_n is not None:
        if isinstance(raw_n, bool) or not isinstance(raw_n, int) or raw_n < 1 or raw_n > MAX_COMPLETION_N:
            raise HTTPException(
                status_code=400,
                detail=f"Field 'n' must be an integer between 1 and {MAX_COMPLETION_N}",
            )

    payload["model"] = MODEL_ALIASES.get(raw_model, raw_model)
    client: httpx.AsyncClient = request.app.state.client

    try:
        access_token = await get_access_token(request.app)
    except IAMAuthError:
        return openai_error_response(
            502,
            "GCP IAM token refresh failed; check Cloud Run logs for details",
            "iam_auth_error",
        )

    headers = {
        "Authorization": f"Bearer {access_token}",
        "Content-Type": "application/json",
    }

    if payload.get("stream") is True:
        upstream: httpx.Response | None = None
        try:
            req = client.build_request("POST", UPSTREAM_URL, json=payload, headers=headers)
            upstream = await client.send(req, stream=True)

            if upstream.status_code == 401:
                await upstream.aclose()
                upstream = None
                access_token = await get_access_token(request.app, force_refresh=True)
                headers["Authorization"] = f"Bearer {access_token}"
                req = client.build_request("POST", UPSTREAM_URL, json=payload, headers=headers)
                upstream = await client.send(req, stream=True)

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
        except IAMAuthError:
            if upstream is not None:
                await upstream.aclose()
            return openai_error_response(
                502,
                "GCP IAM token refresh failed; check Cloud Run logs for details",
                "iam_auth_error",
            )
        except httpx.TimeoutException as exc:
            if upstream is not None:
                await upstream.aclose()
            logger.warning("Vertex AI upstream stream timed out: %s", exc)
            return openai_error_response(
                504, "Vertex AI upstream timed out", "upstream_timeout"
            )
        except httpx.RequestError as exc:
            if upstream is not None:
                await upstream.aclose()
            logger.warning("Vertex AI upstream stream connection error: %s", exc)
            return openai_error_response(
                502, "Vertex AI upstream connection error", "upstream_error"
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
        upstream = await client.post(UPSTREAM_URL, json=payload, headers=headers)
        if upstream.status_code == 401:
            access_token = await get_access_token(request.app, force_refresh=True)
            headers["Authorization"] = f"Bearer {access_token}"
            upstream = await client.post(UPSTREAM_URL, json=payload, headers=headers)
    except IAMAuthError:
        return openai_error_response(
            502,
            "GCP IAM token refresh failed; check Cloud Run logs for details",
            "iam_auth_error",
        )
    except httpx.TimeoutException as exc:
        logger.warning("Vertex AI upstream request timed out: %s", exc)
        return openai_error_response(
            504, "Vertex AI upstream timed out", "upstream_timeout"
        )
    except httpx.RequestError as exc:
        logger.warning("Vertex AI upstream request connection error: %s", exc)
        return openai_error_response(
            502, "Vertex AI upstream connection error", "upstream_error"
        )

    return Response(
        content=upstream.content,
        status_code=upstream.status_code,
        media_type=upstream.headers.get("content-type", "application/json"),
    )
