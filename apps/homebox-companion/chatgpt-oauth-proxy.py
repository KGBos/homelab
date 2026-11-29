#!/usr/bin/env python3
"""Loopback OpenAI-compatible helper for Homebox Companion.

Binds immediately. ChatGPT device-code OAuth runs in the background so
healthchecks do not wait on a browser login. Completions go to the Codex
Responses API (subscription quota), not the Platform API.
"""
from __future__ import annotations

import json
import os
import threading
from typing import Any

import httpx
import uvicorn
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse

HOST = os.getenv("HBC_CHATGPT_BIND", "127.0.0.1")
PORT = int(os.getenv("HBC_CHATGPT_PORT", "4010"))
# Codex wants gpt-5.6-luna; chatgpt/ is only a LiteLLM provider prefix.
CODEX_MODEL = os.getenv("HBC_CHATGPT_MODEL", "chatgpt/gpt-5.6-luna").removeprefix("chatgpt/")

app = FastAPI()
_ready = threading.Event()
_login_error: str | None = None


def _login() -> None:
    global _login_error
    try:
        from litellm.llms.chatgpt.authenticator import Authenticator

        Authenticator().get_access_token()
        _ready.set()
        print("ChatGPT OAuth ready", flush=True)
    except Exception as exc:  # noqa: BLE001
        _login_error = str(exc)
        print(f"ChatGPT OAuth failed: {exc}", flush=True)


@app.on_event("startup")
def _startup() -> None:
    threading.Thread(target=_login, name="chatgpt-oauth", daemon=True).start()


@app.get("/health/liveliness")
@app.get("/health/readiness")
def health() -> dict[str, str]:
    if _ready.is_set():
        return {"status": "ok", "oauth": "ready"}
    if _login_error:
        return {"status": "ok", "oauth": "error"}
    return {"status": "ok", "oauth": "pending"}


@app.get("/v1/models")
def models() -> dict[str, Any]:
    return {
        "object": "list",
        "data": [{"id": CODEX_MODEL, "object": "model", "owned_by": "chatgpt"}],
    }


def _pending_response() -> JSONResponse:
    # The login error itself is printed by _login(); callers get a fixed hint.
    if _login_error:
        msg = "ChatGPT login failed. See homebox-companion-chatgpt logs."
    else:
        msg = (
            "ChatGPT login pending. Open https://auth.openai.com/codex/device "
            "and enter the device code from homebox-companion-chatgpt logs."
        )
    return JSONResponse({"error": {"message": msg, "type": "oauth_pending"}}, status_code=503)


def _to_codex_input(messages: list[dict[str, Any]]) -> list[dict[str, Any]]:
    items: list[dict[str, Any]] = []
    for message in messages:
        role = message.get("role") or "user"
        if role not in ("user", "assistant"):
            role = "user"
        content = message.get("content")
        parts: list[dict[str, Any]] = []
        if isinstance(content, str):
            parts.append({"type": "input_text", "text": content})
        elif isinstance(content, list):
            for part in content:
                ptype = part.get("type")
                if ptype in ("text", "input_text"):
                    parts.append({"type": "input_text", "text": part.get("text") or ""})
                elif ptype in ("image_url", "input_image"):
                    url = part.get("image_url")
                    if isinstance(url, dict):
                        url = url.get("url")
                    if url:
                        parts.append({"type": "input_image", "image_url": url})
        if parts:
            items.append({"role": role, "content": parts})
    return items


@app.post("/v1/chat/completions", response_model=None)
async def chat_completions(request: Request):
    if not _ready.is_set():
        return _pending_response()

    body = await request.json()
    from litellm.llms.chatgpt.authenticator import Authenticator

    auth = Authenticator()
    token = auth.get_access_token()
    account_id = auth.get_account_id()
    base = auth.get_api_base().rstrip("/")
    headers = {
        "Authorization": f"Bearer {token}",
        "Content-Type": "application/json",
        "originator": "codex_cli_rs",
        "Accept": "text/event-stream",
    }
    if account_id:
        headers["ChatGPT-Account-Id"] = account_id

    payload = {
        "model": CODEX_MODEL,
        "store": False,
        "stream": True,
        "input": _to_codex_input(body.get("messages") or []),
    }

    parts: list[str] = []
    try:
        async with httpx.AsyncClient(timeout=300.0) as client:
            async with client.stream("POST", f"{base}/responses", headers=headers, json=payload) as resp:
                if resp.status_code != 200:
                    err = (await resp.aread()).decode("utf-8", "replace")[:400]
                    return JSONResponse(
                        {"error": {"message": err, "type": "upstream_error"}},
                        status_code=502,
                    )
                async for line in resp.aiter_lines():
                    if not line.startswith("data: "):
                        continue
                    data = json.loads(line[6:])
                    typ = data.get("type")
                    if typ == "response.output_text.delta":
                        parts.append(data.get("delta") or "")
                    elif typ == "response.output_text.done" and not parts:
                        parts.append(data.get("text") or "")
    except Exception as exc:  # noqa: BLE001
        print(f"Codex request failed: {exc!r}", flush=True)
        return JSONResponse(
            {"error": {"message": "Codex request failed. See homebox-companion-chatgpt logs.", "type": "upstream_error"}},
            status_code=502,
        )

    return JSONResponse(
        {
            "id": "chatcmpl-hbc",
            "object": "chat.completion",
            "model": CODEX_MODEL,
            "choices": [
                {
                    "index": 0,
                    "message": {"role": "assistant", "content": "".join(parts)},
                    "finish_reason": "stop",
                }
            ],
        }
    )


if __name__ == "__main__":
    uvicorn.run(app, host=HOST, port=PORT, log_level="info")
