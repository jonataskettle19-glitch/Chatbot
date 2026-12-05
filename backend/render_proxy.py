"""Proxy assíncrono leve para o Render: serve o PWA, encaminha `/ws/voice-loop` ao Kaggle e persiste no Supabase.

Zero pesos de IA são carregados na RAM do Render.
"""

from __future__ import annotations

import asyncio
import json
import os
import sys
from contextlib import suppress
from pathlib import Path
from typing import Any, AsyncIterator, Dict, Optional

import httpx
from fastapi import BackgroundTasks, FastAPI, Request, WebSocket, WebSocketDisconnect
from fastapi.responses import FileResponse, JSONResponse, StreamingResponse
from pydantic import BaseModel

_HERE = Path(__file__).resolve().parent
_ROOT = _HERE.parent
if str(_HERE) not in sys.path:
    sys.path.insert(0, str(_HERE))

from kaggle_controller import KaggleGpuController, normalize_kaggle_base_url  # noqa: E402
from supabase_store import SupabaseStore  # noqa: E402

PWA_DIR = _ROOT / "pwa"


class RegisterTunnelRequest(BaseModel):
    kaggle_url: str
    control_token: str = ""


class ConfigGpuRequest(BaseModel):
    kaggle_llm_url: Optional[str] = None
    control_token: Optional[str] = None
    kaggle_username: Optional[str] = None
    kaggle_key: Optional[str] = None
    kernel_slug: Optional[str] = None


def _to_ws_url(base_http_url: str, ws_path: str = "/ws/voice-loop") -> str:
    clean = normalize_kaggle_base_url(base_http_url)
    if clean.startswith("https://"):
        return "wss://" + clean[len("https://") :] + ws_path
    if clean.startswith("http://"):
        return "ws://" + clean[len("http://") :] + ws_path
    return f"wss://{clean}{ws_path}"


def create_render_app(
    controller: Optional[KaggleGpuController] = None,
    store: Optional[SupabaseStore] = None,
    upstream_ws_factory: Any = None,
) -> FastAPI:
    app = FastAPI(title="Chatbot Render Proxy + PWA", version="3.0.0")
    ctrl = controller or KaggleGpuController(project_root=_ROOT)
    db = store or SupabaseStore()

    @app.get("/")
    async def pwa_index() -> Any:
        idx = PWA_DIR / "index.html"
        if idx.is_file():
            return FileResponse(idx)
        return JSONResponse({"status": "ok", "message": "Chatbot Render Proxy ativo"})

    @app.get("/manifest.webmanifest")
    async def pwa_manifest() -> FileResponse:
        return FileResponse(PWA_DIR / "manifest.webmanifest", media_type="application/manifest+json")

    @app.get("/sw.js")
    async def pwa_sw() -> FileResponse:
        return FileResponse(PWA_DIR / "sw.js", media_type="application/javascript")

    @app.get("/styles.css")
    async def pwa_css() -> FileResponse:
        return FileResponse(PWA_DIR / "styles.css", media_type="text/css")

    @app.get("/app.js")
    async def pwa_js() -> FileResponse:
        return FileResponse(PWA_DIR / "app.js", media_type="application/javascript")

    @app.get("/health")
    async def health() -> JSONResponse:
        return JSONResponse({
            "status": "ok",
            "role": "render-lightweight-proxy",
            "kaggle_url": ctrl.llm_base_url,
            "supabase_configured": db.configured,
        })

    @app.post("/gpu/register")
    async def register_tunnel(body: RegisterTunnelRequest) -> JSONResponse:
        res = ctrl.update_config(
            kaggle_llm_url=body.kaggle_url,
            control_token=body.control_token or None,
        )
        return JSONResponse({"ok": True, **res})

    @app.get("/gpu/status")
    async def gpu_status() -> JSONResponse:
        return JSONResponse(await ctrl.check_status())

    @app.post("/gpu/config")
    async def gpu_config(body: ConfigGpuRequest) -> JSONResponse:
        return JSONResponse(
            ctrl.update_config(
                kaggle_llm_url=body.kaggle_llm_url,
                control_token=body.control_token,
                kaggle_username=body.kaggle_username,
                kaggle_key=body.kaggle_key,
                kernel_slug=body.kernel_slug,
            )
        )

    @app.post("/gpu/start")
    async def gpu_start() -> JSONResponse:
        return JSONResponse(ctrl.start_gpu())

    @app.post("/gpu/stop")
    async def gpu_stop(request: Request) -> JSONResponse:
        token = ""
        with suppress(Exception):
            body = await request.json()
            token = str(body.get("token", ""))
        return JSONResponse(await ctrl.stop_gpu(token))

    @app.get("/history")
    async def get_history(conversation_id: Optional[str] = None) -> JSONResponse:
        if conversation_id:
            return JSONResponse({"messages": await db.fetch_messages(conversation_id)})
        return JSONResponse({"conversations": await db.fetch_history()})

    @app.post("/chat/stream")
    async def proxy_chat_stream(request: Request, background_tasks: BackgroundTasks) -> StreamingResponse:
        body = await request.json()
        target_base = ctrl.llm_base_url
        conv_id = str(body.get("conversation_id") or "default")
        messages = body.get("messages") or []
        last_user = str(messages[-1].get("content", "")) if messages else ""
        reply_acc: list[str] = []
        think_acc: list[str] = []

        async def _relay_sse() -> AsyncIterator[bytes]:
            async with httpx.AsyncClient(timeout=240.0) as client:
                async with client.stream("POST", f"{target_base}/chat/stream", json=body) as resp:
                    resp.raise_for_status()
                    async for line in resp.aiter_lines():
                        if not line:
                            continue
                        if line.startswith("data: "):
                            with suppress(Exception):
                                ev = json.loads(line[6:])
                                if ev.get("type") == "thinking":
                                    think_acc.append(ev.get("delta", ""))
                                elif ev.get("type") == "content":
                                    reply_acc.append(ev.get("delta", ""))
                        yield (line + "\n\n").encode("utf-8")

        async def _persist() -> None:
            if not db.configured:
                return
            with suppress(Exception):
                await db.persist_turn(
                    conversation_id=conv_id,
                    user_text=last_user,
                    assistant_reply="".join(reply_acc),
                    thinking_text="".join(think_acc),
                    source="text",
                )

        background_tasks.add_task(_persist)
        return StreamingResponse(_relay_sse(), media_type="text/event-stream")

    @app.websocket("/ws/voice-loop")
    async def ws_voice_loop(ws_client: WebSocket) -> None:
        await ws_client.accept()
        conv_id = ws_client.query_params.get("conversation_id") or "voice-default"
        upstream_url = _to_ws_url(ctrl.llm_base_url, "/ws/voice-loop")

        def _default_ws_connect(url: str):
            import websockets

            return websockets.connect(url, max_size=16 * 1024 * 1024, ping_interval=20, ping_timeout=20)

        connector = upstream_ws_factory or _default_ws_connect
        bg_tasks: set[asyncio.Task[Any]] = set()
        try:
            async with connector(upstream_url) as ws_kaggle:
                async def _client_to_kaggle() -> None:
                    while True:
                        raw = await ws_client.receive_text()
                        await ws_kaggle.send(raw)

                async def _kaggle_to_client() -> None:
                    async for raw in ws_kaggle:
                        if isinstance(raw, bytes):
                            await ws_client.send_bytes(raw)
                            continue
                        await ws_client.send_text(raw)
                        with suppress(Exception):
                            ev = json.loads(raw)
                            if ev.get("type") == "turn_complete" and db.configured:
                                # Persistência assíncrona fora da rota crítica de áudio (zero latência no próximo turno).
                                task = asyncio.create_task(
                                    db.persist_turn(
                                        conversation_id=conv_id,
                                        user_text=str(ev.get("user_text", "")),
                                        assistant_reply=str(ev.get("reply", "")),
                                        thinking_text=str(ev.get("thinking", "")),
                                        source="voice",
                                    )
                                )
                                bg_tasks.add(task)
                                task.add_done_callback(bg_tasks.discard)

                t_in = asyncio.create_task(_client_to_kaggle())
                t_out = asyncio.create_task(_kaggle_to_client())
                _, pending = await asyncio.wait(
                    {t_in, t_out},
                    return_when=asyncio.FIRST_COMPLETED,
                )
                for task in pending:
                    task.cancel()
                    with suppress(asyncio.CancelledError, Exception):
                        await task
        except WebSocketDisconnect:
            pass
        except Exception as exc:
            with suppress(Exception):
                await ws_client.send_text(
                    json.dumps({
                        "type": "error",
                        "message": f"Túnel Kaggle indisponível ({upstream_url}): {exc}",
                    })
                )
        finally:
            with suppress(Exception):
                await ws_client.close()
            if bg_tasks:
                await asyncio.gather(*list(bg_tasks), return_exceptions=True)

    return app


app = create_render_app()
