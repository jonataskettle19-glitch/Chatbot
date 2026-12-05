"""Proxy assíncrono leve para nuvem (Render/VPS): serve PWA, encaminha `/ws/*` e SSE ao Kaggle e persiste no Supabase.

Zero pesos de IA são carregados na RAM do proxy.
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


class BootProgressRequest(BaseModel):
    stage: str
    detail: str = ""
    control_token: str = ""


class ConfigGpuRequest(BaseModel):
    kaggle_llm_url: Optional[str] = None
    control_token: Optional[str] = None
    kaggle_username: Optional[str] = None
    kaggle_key: Optional[str] = None
    kernel_slug: Optional[str] = None


def _to_ws_url(base_http_url: str, ws_path: str = "/ws/voice-loop") -> str:
    clean = normalize_kaggle_base_url(base_http_url)
    if not clean:
        return ""
    if clean.startswith("https://"):
        return "wss://" + clean[len("https://") :] + ws_path
    if clean.startswith("http://"):
        return "ws://" + clean[len("http://") :] + ws_path
    return f"wss://{clean}{ws_path}"


def _derive_public_origin(request: Request) -> str:
    env_render = os.environ.get("RENDER_URL", "").strip().rstrip("/")
    if env_render:
        return env_render
    host = (request.headers.get("x-forwarded-host") or request.headers.get("host") or "").strip()
    if not host or host.startswith(("localhost", "127.0.0.1", "testserver")):
        return ""
    proto = (request.headers.get("x-forwarded-proto") or request.url.scheme or "https").split(",")[0].strip()
    if proto not in ("http", "https"):
        proto = "https"
    return f"{proto}://{host}"


def create_render_app(
    controller: Optional[KaggleGpuController] = None,
    store: Optional[SupabaseStore] = None,
    upstream_ws_factory: Any = None,
) -> FastAPI:
    app = FastAPI(title="Chatbot Cloud Proxy + PWA", version="3.1.0")
    ctrl = controller or KaggleGpuController(project_root=_ROOT)
    db = store or SupabaseStore()

    @app.get("/")
    async def pwa_index() -> Any:
        idx = PWA_DIR / "index.html"
        if idx.is_file():
            return FileResponse(idx)
        return JSONResponse({"status": "ok", "message": "Chatbot Cloud Proxy ativo"})

    @app.get("/favicon.ico")
    async def pwa_favicon() -> JSONResponse:
        return JSONResponse({}, status_code=204)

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
            "cloud_only": True,
            "gpu_active": bool(ctrl.last_status.get("active")),
            "kaggle_session_state": str(ctrl.last_status.get("kaggle_session_state") or ""),
            "kaggle_url": ctrl.llm_base_url,
            "supabase_configured": db.configured,
        })

    @app.post("/gpu/register")
    async def register_tunnel(body: RegisterTunnelRequest) -> JSONResponse:
        ctrl.set_boot_progress("", "")
        res = ctrl.update_config(
            kaggle_llm_url=body.kaggle_url,
            control_token=body.control_token or None,
        )
        return JSONResponse({"ok": True, **res})

    @app.post("/gpu/progress")
    async def report_boot_progress(body: BootProgressRequest) -> JSONResponse:
        return JSONResponse(
            ctrl.set_boot_progress(
                stage=body.stage,
                detail=body.detail,
                control_token=body.control_token,
            )
        )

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
    async def gpu_start(request: Request) -> JSONResponse:
        status_now = await ctrl.check_status()
        if status_now.get("active"):
            return JSONResponse({
                "ok": True,
                "state": "active",
                "detail": "GPU Kaggle T4 x2 já está ativa e conectada.",
            })
        sess_state = status_now.get("kaggle_session_state") or ""
        if sess_state in ("QUEUED", "RUNNING"):
            return JSONResponse({
                "ok": False,
                "state": sess_state.lower(),
                "kaggle_session_state": sess_state,
                "detail": status_now.get("reason")
                or f"Sessão Kaggle já está em andamento ({sess_state}). Aguarde liberar a fila sem reenviar.",
            })
        return JSONResponse(ctrl.start_gpu(render_url=_derive_public_origin(request)))

    @app.post("/gpu/stop")
    @app.post("/shutdown")
    async def gpu_stop(request: Request) -> JSONResponse:
        token = ""
        with suppress(Exception):
            body = await request.json()
            token = str(body.get("token", ""))
        ctrl.set_boot_progress("", "")
        return JSONResponse(await ctrl.stop_gpu(token))

    @app.get("/history")
    async def get_history(conversation_id: Optional[str] = None) -> JSONResponse:
        if conversation_id:
            return JSONResponse({"messages": await db.fetch_messages(conversation_id)})
        return JSONResponse({"conversations": await db.fetch_history()})

    @app.get("/v1/models")
    async def proxy_models() -> Any:
        target_base = await ctrl.ensure_tunnel_url()
        if not target_base:
            return JSONResponse({"error": "GPU Kaggle desligada ou sem túnel Cloudflare."}, status_code=503)
        async with httpx.AsyncClient(timeout=15.0) as client:
            resp = await client.get(f"{target_base}/v1/models")
            return JSONResponse(resp.json(), status_code=resp.status_code)

    @app.post("/v1/chat/completions")
    async def proxy_openai_chat(request: Request) -> Any:
        target_base = await ctrl.ensure_tunnel_url()
        if not target_base:
            return JSONResponse({"error": "GPU Kaggle desligada ou sem túnel Cloudflare."}, status_code=503)
        body = await request.json()
        if body.get("stream", False):
            async def _relay() -> AsyncIterator[bytes]:
                async with httpx.AsyncClient(timeout=240.0) as client:
                    async with client.stream("POST", f"{target_base}/v1/chat/completions", json=body) as resp:
                        resp.raise_for_status()
                        async for chunk in resp.aiter_bytes():
                            if chunk:
                                yield chunk

            return StreamingResponse(_relay(), media_type="text/event-stream")
        async with httpx.AsyncClient(timeout=240.0) as client:
            resp = await client.post(f"{target_base}/v1/chat/completions", json=body)
            return JSONResponse(resp.json(), status_code=resp.status_code)

    @app.post("/transcribe")
    async def proxy_transcribe(request: Request) -> JSONResponse:
        target_base = await ctrl.ensure_tunnel_url()
        if not target_base:
            return JSONResponse({"text": "", "detail": "GPU Kaggle desligada."}, status_code=503)
        body = await request.json()
        async with httpx.AsyncClient(timeout=45.0) as client:
            resp = await client.post(f"{target_base}/transcribe", json=body)
            return JSONResponse(resp.json(), status_code=resp.status_code)

    @app.post("/synthesize")
    async def proxy_synthesize(request: Request) -> Any:
        target_base = await ctrl.ensure_tunnel_url()
        if not target_base:
            return JSONResponse({"detail": "GPU Kaggle desligada."}, status_code=503)
        body = await request.json()

        async def _pcm_stream() -> AsyncIterator[bytes]:
            async with httpx.AsyncClient(timeout=120.0) as client:
                async with client.stream("POST", f"{target_base}/synthesize", json=body) as resp:
                    resp.raise_for_status()
                    async for chunk in resp.aiter_bytes():
                        if chunk:
                            yield chunk

        return StreamingResponse(_pcm_stream(), media_type="application/octet-stream")

    @app.post("/chat/stream")
    async def proxy_chat_stream(request: Request, background_tasks: BackgroundTasks) -> Any:
        target_base = await ctrl.ensure_tunnel_url()
        if not target_base:
            status_info = await ctrl.check_status()
            return JSONResponse(
                {"detail": status_info.get("reason") or "GPU Kaggle desligada ou aguardando túnel Cloudflare. Toque em 'Ligar GPU'."},
                status_code=503,
            )
        body = await request.json()
        conv_id = str(body.get("conversation_id") or "default")
        messages = body.get("messages") or []
        last_user = str(messages[-1].get("content", "")) if messages else ""
        reply_acc: list[str] = []
        think_acc: list[str] = []

        async def _relay_sse() -> AsyncIterator[bytes]:
            try:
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
            except httpx.TimeoutException:
                err = "Tempo esgotado no túnel Kaggle. Motivo: a resposta ou o carregamento da GPU demorou além do limite."
                yield f"data: {json.dumps({'type': 'error', 'delta': err}, ensure_ascii=False)}\n\n".encode("utf-8")
            except Exception as exc:
                err = f"O proxy no Render perdeu contato com o Kaggle ({target_base}). Motivo: túnel expirado ou GPU desligada ({exc})."
                yield f"data: {json.dumps({'type': 'error', 'delta': err}, ensure_ascii=False)}\n\n".encode("utf-8")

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

    async def _relay_voice_ws(ws_client: WebSocket, upstream_path: str) -> None:
        await ws_client.accept()
        conv_id = ws_client.query_params.get("conversation_id") or "voice-default"
        target_base = await ctrl.ensure_tunnel_url()
        upstream_url = _to_ws_url(target_base, upstream_path)
        if not upstream_url:
            await ws_client.send_text(
                json.dumps({
                    "type": "error",
                    "message": "GPU Kaggle desligada na nuvem. Toque em 'Ligar GPU' para abrir o túnel Cloudflare.",
                })
            )
            await ws_client.close()
            return

        def _default_ws_connect(url: str):
            import websockets

            return websockets.connect(url, max_size=16 * 1024 * 1024, ping_interval=20, ping_timeout=20)

        connector = upstream_ws_factory or _default_ws_connect
        bg_tasks: set[asyncio.Task[Any]] = set()
        try:
            async with connector(upstream_url) as ws_kaggle:
                async def _client_to_kaggle() -> None:
                    try:
                        while True:
                            raw = await ws_client.receive_text()
                            await ws_kaggle.send(raw)
                    except (WebSocketDisconnect, RuntimeError):
                        pass

                async def _kaggle_to_client() -> None:
                    try:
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
                    except (WebSocketDisconnect, RuntimeError):
                        pass

                t_in = asyncio.create_task(_client_to_kaggle())
                t_out = asyncio.create_task(_kaggle_to_client())
                done, pending = await asyncio.wait(
                    {t_in, t_out},
                    return_when=asyncio.FIRST_COMPLETED,
                )
                for task in pending:
                    task.cancel()
                    with suppress(asyncio.CancelledError, Exception):
                        await task
                for task in done:
                    with suppress(asyncio.CancelledError, Exception):
                        task.result()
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

    @app.websocket("/ws/voice-loop")
    async def ws_voice_loop(ws_client: WebSocket) -> None:
        await _relay_voice_ws(ws_client, "/ws/voice-loop")

    @app.websocket("/ws/live")
    async def ws_live(ws_client: WebSocket) -> None:
        await _relay_voice_ws(ws_client, "/ws/live")

    return app


app = create_render_app()
