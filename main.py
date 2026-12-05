import asyncio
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
from fastapi.responses import StreamingResponse
from google.auth.transport.requests import Request as GoogleAuthRequest

logging.basicConfig(level=os.environ.get("LOG_LEVEL", "INFO").upper())
logger = logging.getLogger("vertex-openai-proxy")

PROJECT_ID = os.environ["GCP_PROJECT_ID"]
LOCATION = os.environ.get("GCP_LOCATION", "global").strip() or "global"
PROXY_API_KEY = os.environ["PROXY_API_KEY"]
READ_TIMEOUT = float(os.environ.get("UPSTREAM_READ_TIMEOUT", "600"))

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

# 預設短名稱對應表（可透過環境變數 MODEL_ALIASES 新增/覆寫，或設 DISABLE_DEFAULT_ALIASES=true 停用預設）
DEFAULT_MODEL_ALIASES: dict[str, str] = {
    "deepseek-v4.1-flash": "deepseek-ai/deepseek-v4.1-flash-1017-maas",
    "gemini-3.8-flash": "google/gemini-3.8-flash",
    "gemini-2.5-flash": "google/gemini-2.5-flash",
    "gemini-3.1-pro": "google/gemini-3.1-pro-preview",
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
    return merged


MODEL_ALIASES = load_model_aliases()

credentials, _ = google.auth.default(
    scopes=["https://www.googleapis.com/auth/cloud-platform"]
)
token_lock = asyncio.Lock()


async def get_access_token() -> str:
    # google-auth 會在過期前自動標記為 invalid，只需在失效時向本機 Metadata Server 換新
    if credentials.valid and credentials.token:
        return credentials.token
    async with token_lock:
        if not credentials.valid or not credentials.token:
            await asyncio.to_thread(credentials.refresh, GoogleAuthRequest())
    return credentials.token


@asynccontextmanager
async def lifespan(app: FastAPI):
    logger.info(
        "Starting proxy for project=%s location=%s aliases=%d",
        PROJECT_ID,
        LOCATION,
        len(MODEL_ALIASES),
    )
    # 思考模型首字延遲較長，read timeout 預設拉長至 600 秒避免中途斷線重試導致重複扣款
    app.state.client = httpx.AsyncClient(
        timeout=httpx.Timeout(connect=15.0, read=READ_TIMEOUT, write=60.0, pool=15.0),
        limits=httpx.Limits(max_keepalive_connections=20, max_connections=50),
    )
    yield
    await app.state.client.aclose()


app = FastAPI(title="Milk That Vertex $10 Proxy", lifespan=lifespan)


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
async def chat_completions(request: Request):
    verify_api_key(request)
    try:
        payload = await request.json()
    except Exception as exc:
        raise HTTPException(status_code=400, detail="Invalid JSON payload") from exc

    raw_model = payload.get("model", "")
    if raw_model in MODEL_ALIASES:
        payload["model"] = MODEL_ALIASES[raw_model]

    access_token = await get_access_token()
    headers = {
        "Authorization": f"Bearer {access_token}",
        "Content-Type": "application/json",
    }
    client: httpx.AsyncClient = request.app.state.client

    if payload.get("stream"):
        req = client.build_request("POST", UPSTREAM_URL, json=payload, headers=headers)
        upstream = await client.send(req, stream=True)

        # 上游若回 400/429，必須直接還原狀態碼與錯誤內容，不可包成 SSE 200
        if upstream.status_code != 200:
            error_body = await upstream.aread()
            await upstream.aclose()
            return Response(
                content=error_body,
                status_code=upstream.status_code,
                media_type=upstream.headers.get("content-type", "application/json"),
            )

        async def stream_generator():
            try:
                async for chunk in upstream.aiter_bytes():
                    yield chunk
            finally:
                await upstream.aclose()

        return StreamingResponse(
            stream_generator(),
            media_type="text/event-stream",
            headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"},
        )

    upstream = await client.post(UPSTREAM_URL, json=payload, headers=headers)
    return Response(
        content=upstream.content,
        status_code=upstream.status_code,
        media_type=upstream.headers.get("content-type", "application/json"),
    )
