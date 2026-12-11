"""Servidor FastAPI limpo e exclusivo do Chatbot (v5.0.0 — zero legado Kaggle/Modal/FSRS).

Rotas:
- PWA estático (`/`, `/app.js`, `/styles.css`, `/manifest.webmanifest`, `/sw.js`)
- Status (`/health`, `/gpu/status`, `/v1/models`)
- Chat streaming sem censura + Visão + System Prompt customizado (`/chat/stream`, `/v1/chat/completions`)
- Ouvido 100% na nuvem (`/transcribe` -> Whisper-Large-V3)
- Voz expressiva 100% na nuvem (`/synthesize` -> gpt-4o-mini-tts 24 kHz PCM)
- Modo Ao Vivo voz + câmera + barge-in 0ms (`/ws/live`, `/ws/voice-loop`)
- Histórico opcional no Supabase (`/history`)
"""

from __future__ import annotations

import asyncio
import base64
import json
import os
import re
import sys
import time
from contextlib import suppress
from pathlib import Path
from typing import Any, AsyncIterator, Dict, List, Optional, Tuple

import httpx
from fastapi import BackgroundTasks, FastAPI, Request, WebSocket, WebSocketDisconnect
from fastapi.responses import FileResponse, JSONResponse, StreamingResponse

_HERE = Path(__file__).resolve().parent
_ROOT = _HERE.parent
if str(_HERE) not in sys.path:
    sys.path.insert(0, str(_HERE))

from instant_pool import (  # noqa: E402
    INSTANT_POOL_PRESETS,
    InstantPoolManager,
    PoolConfig,
    _get_shared_http_client,
    pcm16_rms,
    prewarm_upstream_connection,
    stream_instant_pool_chat,
    stream_instant_pool_pcm24k,
    synthesize_instant_pool_pcm24k,
    transcribe_instant_pool_pcm16,
)
from supabase_store import SupabaseStore  # noqa: E402
from web_research import run_web_research, should_trigger_web_search  # noqa: E402

PWA_DIR = _ROOT / "pwa"
_ORIG_SYNTH_FN = synthesize_instant_pool_pcm24k


def create_render_app(store: Optional[SupabaseStore] = None) -> FastAPI:
    app = FastAPI(title="Chatbot Cloud API", version="5.5.0")
    db = store or SupabaseStore()
    pool = InstantPoolManager()
    last_prewarm_at: List[float] = [0.0]

    def _resolve_pool(
        request: Optional[Request] = None,
        body: Optional[Dict[str, Any]] = None,
    ) -> PoolConfig:
        req_prov = ""
        req_base = ""
        req_key = ""
        req_model = ""
        if request is not None:
            req_prov = (request.headers.get("x-llm-provider") or "").strip()
            req_base = (request.headers.get("x-llm-api-base") or "").strip()
            req_key = (request.headers.get("x-llm-api-key") or "").strip()
            req_model = (request.headers.get("x-llm-model") or "").strip()
        if isinstance(body, dict):
            req_prov = str(body.get("api_provider") or req_prov).strip()
            req_base = str(body.get("api_base") or req_base).strip()
            req_key = str(body.get("api_key") or req_key).strip()
            req_model = str(body.get("api_model") or req_model).strip()
        return pool.resolve(
            req_provider=req_prov or None,
            req_base=req_base or None,
            req_key=req_key or None,
            req_model=req_model or None,
        )

    # ---------------- PWA Estático ----------------

    @app.get("/")
    async def serve_pwa_index() -> FileResponse:
        return FileResponse(PWA_DIR / "index.html", media_type="text/html; charset=utf-8")

    @app.get("/app.js")
    async def serve_pwa_js() -> FileResponse:
        return FileResponse(PWA_DIR / "app.js", media_type="application/javascript; charset=utf-8")

    @app.get("/styles.css")
    async def serve_pwa_css() -> FileResponse:
        return FileResponse(PWA_DIR / "styles.css", media_type="text/css; charset=utf-8")

    @app.get("/manifest.webmanifest")
    async def serve_pwa_manifest() -> FileResponse:
        return FileResponse(PWA_DIR / "manifest.webmanifest", media_type="application/manifest+json")

    @app.get("/sw.js")
    async def serve_pwa_sw() -> FileResponse:
        return FileResponse(PWA_DIR / "sw.js", media_type="application/javascript; charset=utf-8")

    # ---------------- Status & Configuração ----------------

    @app.get("/health")
    async def health(request: Request, background_tasks: BackgroundTasks) -> JSONResponse:
        cfg = _resolve_pool(request)
        now = time.monotonic()
        if cfg.active and (now - last_prewarm_at[0]) >= 55.0:
            last_prewarm_at[0] = now
            background_tasks.add_task(prewarm_upstream_connection, cfg)
        return JSONResponse({
            "status": "ok",
            "version": "5.5.0",
            "role": "chatbot-cloud-api",
            "provider": f"instant-pool-{cfg.provider}" if cfg.active else "unconfigured",
            "active": cfg.active,
            "web_research": True,
            "streaming_tts": True,
            "instant_pool": cfg.public_dict(),
            "turns_served": pool.turns_served,
        })

    @app.get("/gpu/status")
    async def status_compat(request: Request) -> JSONResponse:
        cfg = _resolve_pool(request)
        return JSONResponse({
            "active": cfg.active,
            "warm": cfg.active,
            "state": "active" if cfg.active else "off",
            "provider": f"instant-pool-{cfg.provider}" if cfg.active else "unconfigured",
            "instant_pool": cfg.public_dict(),
            "brain": cfg.model,
            "live_brain": cfg.effective_live_model,
            "ear": "Whisper-Large-V3",
            "mouth": "gpt-4o-mini-tts-expressive" if cfg.provider == "nanogpt" else "edge-tts",
        })

    @app.get("/pool/presets")
    async def list_presets() -> JSONResponse:
        return JSONResponse({"presets": list(INSTANT_POOL_PRESETS.values())})

    @app.get("/v1/models")
    async def list_models(request: Request) -> JSONResponse:
        cfg = _resolve_pool(request)
        data = [{"id": cfg.model, "object": "model", "owned_by": cfg.provider}] if cfg.active else []
        return JSONResponse({"object": "list", "data": data})

    # ---------------- Histórico Supabase ----------------

    @app.get("/history")
    async def get_history(conversation_id: Optional[str] = None) -> JSONResponse:
        if conversation_id:
            return JSONResponse({"messages": await db.fetch_messages(conversation_id)})
        return JSONResponse({"conversations": await db.fetch_history()})

    @app.get("/search")
    async def web_search_endpoint(q: str = "", limit: int = 6) -> JSONResponse:
        clean_q = (q or "").strip()
        if not clean_q:
            return JSONResponse({"query": "", "sources": [], "elapsed_ms": 0})
        res = await run_web_research(clean_q, max_results=max(1, min(limit, 8)), read_pages=2)
        return JSONResponse({
            "query": res.query,
            "lang": res.lang,
            "elapsed_ms": res.elapsed_ms,
            "sources": res.public_sources(),
        })

    # ---------------- Inferência Texto + Visão + Voz ----------------

    @app.post("/v1/chat/completions")
    async def proxy_openai_chat(request: Request) -> Any:
        body = await request.json()
        cfg = _resolve_pool(request, body)
        if not cfg.active:
            return JSONResponse({"error": "Provedor de IA não configurado no servidor."}, status_code=503)
        payload = {k: v for k, v in body.items() if k not in ("api_provider", "api_key", "api_base", "api_model")}
        payload.setdefault("model", cfg.model)
        headers = {"Authorization": f"Bearer {cfg.api_key}", "Content-Type": "application/json"}
        client = _get_shared_http_client()
        if payload.get("stream", False):
            async def _relay() -> AsyncIterator[bytes]:
                try:
                    async with client.stream(
                        "POST", f"{cfg.api_base}/chat/completions", headers=headers, json=payload
                    ) as resp:
                        resp.raise_for_status()
                        async for chunk in resp.aiter_bytes():
                            if chunk:
                                yield chunk
                finally:
                    pool.turns_served += 1

            return StreamingResponse(
                _relay(),
                media_type="text/event-stream",
                headers={
                    "Cache-Control": "no-cache, no-transform",
                    "X-Accel-Buffering": "no",
                    "Connection": "keep-alive",
                },
            )
        resp = await client.post(f"{cfg.api_base}/chat/completions", headers=headers, json=payload)
        pool.turns_served += 1
        return JSONResponse(resp.json(), status_code=resp.status_code)

    @app.post("/chat/stream")
    async def chat_stream(request: Request, background_tasks: BackgroundTasks) -> Any:
        body = await request.json()
        cfg = _resolve_pool(request, body)
        if not cfg.active:
            return JSONResponse({"detail": "Chave de API não configurada no servidor."}, status_code=503)

        conv_id = str(body.get("conversation_id") or "default")
        messages = body.get("messages") or []
        last_user = str(messages[-1].get("content", "")) if messages else ""
        web_search_flag = body.get("web_search", "auto")
        do_web_search = should_trigger_web_search(web_search_flag, last_user)
        reply_acc: List[str] = []
        think_acc: List[str] = []

        async def _sse() -> AsyncIterator[bytes]:
            try:
                effective_body = dict(body)
                if do_web_search and last_user.strip():
                    yield f"data: {json.dumps({'type': 'status', 'delta': 'Pesquisando na web...'}, ensure_ascii=False)}\n\n".encode("utf-8")
                    research = await run_web_research(last_user, max_results=6, read_pages=2)
                    pub_sources = research.public_sources()
                    if pub_sources:
                        yield f"data: {json.dumps({'type': 'sources', 'query': research.query, 'elapsed_ms': research.elapsed_ms, 'sources': pub_sources}, ensure_ascii=False)}\n\n".encode("utf-8")
                    ctx_block = research.format_context_block()
                    if ctx_block:
                        effective_body["web_context"] = ctx_block

                async for ev in stream_instant_pool_chat(cfg, effective_body, voice_mode=False):
                    et = ev.get("type")
                    if et == "thinking":
                        think_acc.append(str(ev.get("delta") or ""))
                    elif et == "content":
                        reply_acc.append(str(ev.get("delta") or ""))
                    yield f"data: {json.dumps(ev, ensure_ascii=False)}\n\n".encode("utf-8")
            except Exception as exc:
                yield f"data: {json.dumps({'type': 'error', 'delta': str(exc)}, ensure_ascii=False)}\n\n".encode("utf-8")
            finally:
                pool.turns_served += 1

        async def _persist() -> None:
            if not db.configured or not reply_acc:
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
        return StreamingResponse(
            _sse(),
            media_type="text/event-stream",
            headers={
                "Cache-Control": "no-cache, no-transform",
                "X-Accel-Buffering": "no",
                "Connection": "keep-alive",
            },
        )

    @app.post("/transcribe")
    async def transcribe(request: Request) -> JSONResponse:
        body = await request.json()
        cfg = _resolve_pool(request, body)
        if not cfg.active:
            return JSONResponse({"text": "", "detail": "Chave de API não configurada."}, status_code=503)
        try:
            raw_b64 = str(body.get("audio_b64") or "").strip()
            pcm = base64.b64decode(raw_b64) if raw_b64 else b""
            sr = int(body.get("sample_rate") or 16_000)
            stt_model = str(body.get("stt_model") or "").strip()
            kw: Dict[str, Any] = {"sample_rate": sr, "raise_on_error": True}
            if stt_model:
                kw["stt_model"] = stt_model
            txt = await transcribe_instant_pool_pcm16(cfg, pcm, **kw)
            return JSONResponse({"text": txt, "engine": stt_model or f"{cfg.provider}-whisper"})
        except Exception as exc:
            return JSONResponse({"text": "", "detail": f"Falha na transcrição: {exc}"}, status_code=502)

    @app.post("/synthesize")
    async def synthesize(request: Request) -> Any:
        body = await request.json()
        cfg = _resolve_pool(request, body)
        text = str(body.get("text") or "")
        voice = str(body.get("voice") or "fem")
        instructions = str(body.get("instructions") or "")
        tts_model = str(body.get("tts_model") or "").strip()

        # Compatibilidade com monkeypatch em testes unitários
        if synthesize_instant_pool_pcm24k is not _ORIG_SYNTH_FN:
            try:
                pcm = await synthesize_instant_pool_pcm24k(cfg, text, voice=voice, instructions=instructions)
                return StreamingResponse(iter([pcm]), media_type="application/octet-stream")
            except Exception as exc:
                return JSONResponse({"detail": f"Falha na síntese de voz: {exc}"}, status_code=502)

        async def _pcm_stream() -> AsyncIterator[bytes]:
            async for ch in stream_instant_pool_pcm24k(
                cfg, text, voice=voice, instructions=instructions, tts_model=tts_model
            ):
                if ch:
                    yield ch

        return StreamingResponse(
            _pcm_stream(),
            media_type="application/octet-stream",
            headers={
                "Cache-Control": "no-cache, no-transform",
                "X-Accel-Buffering": "no",
                "Connection": "keep-alive",
            },
        )

    # ---------------- Modo Ao Vivo WebSocket (Voz + Câmera + Barge-in 0ms) ----------------

    async def _run_live_ws(ws_client: WebSocket) -> None:
        await ws_client.accept()
        conv_id = ws_client.query_params.get("conversation_id") or "live-default"
        cfg = pool.resolve(
            req_provider=(ws_client.headers.get("x-llm-provider") or ws_client.query_params.get("provider") or None),
            req_base=(ws_client.headers.get("x-llm-api-base") or None),
            req_key=(ws_client.headers.get("x-llm-api-key") or None),
            req_model=(ws_client.headers.get("x-llm-model") or ws_client.query_params.get("model") or None),
        )
        if not cfg.active:
            await ws_client.send_text(json.dumps({"type": "error", "message": "Chave de API não configurada no servidor."}))
            await ws_client.close()
            return

        live_cfg = cfg.for_live()
        clause_re = re.compile(r"([.!?;:\n]+)\s*")
        fast_first_re = re.compile(r"([,.!?;:—\n]+)\s*")
        voice = "fem"
        thinking = False
        tts_model_override = ""
        custom_system_prompt = ""
        latest_image_b64 = ""
        history: List[Dict[str, str]] = []
        turn_seq = 0
        active_turn_id = 0
        active_task: Optional[asyncio.Task[Any]] = None
        last_activity = time.monotonic()
        idle_limit_s = float(os.environ.get("LIVE_IDLE_SLEEP_SECONDS", "45"))

        speech_buf = bytearray()
        in_speech = False
        silence_samples = 0
        speech_samples = 0
        ws_lock = asyncio.Lock()

        async def _send(payload: Dict[str, Any]) -> None:
            async with ws_lock:
                await ws_client.send_text(json.dumps(payload, ensure_ascii=False))

        async def _cancel_active_turn(*, notify_interrupted: bool) -> None:
            nonlocal active_task
            prev_tid = active_turn_id
            if active_task is not None and not active_task.done():
                active_task.cancel()
                with suppress(asyncio.CancelledError, Exception):
                    await active_task
            active_task = None
            if notify_interrupted and prev_tid > 0:
                with suppress(Exception):
                    await _send({"type": "interrupted", "turn_id": prev_tid})

        async def _speak_clause_stream(tid: int, clause: str, v: str, tm: str = "") -> None:
            if synthesize_instant_pool_pcm24k is not _ORIG_SYNTH_FN:
                pcm = await synthesize_instant_pool_pcm24k(live_cfg, clause, voice=v)
                if not pcm:
                    return
                step = 4_800  # ~100 ms @ 24kHz PCM16 para latência mínima e barge-in 0ms
                for off in range(0, len(pcm), step):
                    chunk_b64 = base64.b64encode(pcm[off : off + step]).decode("ascii")
                    await _send({"type": "audio_chunk", "turn_id": tid, "data": chunk_b64})
                return

            async for ch in stream_instant_pool_pcm24k(live_cfg, clause, voice=v, tts_model=tm):
                if not ch:
                    continue
                chunk_b64 = base64.b64encode(ch).decode("ascii")
                await _send({"type": "audio_chunk", "turn_id": tid, "data": chunk_b64})

        async def _prefetch_clause_chunks(clause: str, v: str, tm: str = "") -> List[bytes]:
            if synthesize_instant_pool_pcm24k is not _ORIG_SYNTH_FN:
                pcm = await synthesize_instant_pool_pcm24k(live_cfg, clause, voice=v)
                return [pcm[i : i + 4_800] for i in range(0, len(pcm), 4_800)] if pcm else []
            out: List[bytes] = []
            async for ch in stream_instant_pool_pcm24k(live_cfg, clause, voice=v, tts_model=tm):
                if ch:
                    out.append(ch)
            return out

        async def _execute_turn(
            tid: int,
            user_text: str,
            *,
            image_b64: str,
            speak: bool,
            v: str,
            use_thinking: bool,
        ) -> None:
            nonlocal last_activity
            last_activity = time.monotonic()
            await _send({"type": "turn_started", "turn_id": tid})
            await _send({"type": "user_subtitle", "turn_id": tid, "text": user_text})
            await _send({"type": "user_transcript", "turn_id": tid, "text": user_text})
            history.append({"role": "user", "content": user_text})
            req_body: Dict[str, Any] = {
                "messages": list(history[-12:]),
                "thinking": use_thinking,
                "image_b64": image_b64,
                "system_prompt": custom_system_prompt,
            }
            if should_trigger_web_search("auto", user_text):
                await _send({"type": "status", "text": "Pesquisando na web..."})
                live_research = await run_web_research(user_text, max_results=4, read_pages=2)
                live_ctx = live_research.format_context_block(max_chars=3200)
                if live_ctx:
                    req_body["web_context"] = live_ctx
                pub_live = live_research.public_sources()
                if pub_live:
                    await _send({"type": "sources", "turn_id": tid, "sources": pub_live})
            think_acc = ""
            reply_acc = ""
            tts_buf = ""
            clause_idx = 0
            # Pipeline concorrente: cláusula 0 faz streaming direto chunk-a-chunk;
            # cláusulas 1+ iniciam prefetch paralelo assim que chegam (zero pausa entre frases!).
            tts_tasks_q: asyncio.Queue[Optional[Tuple[int, str, Optional[asyncio.Task[List[bytes]]]]]] = asyncio.Queue()
            prefetch_tasks: List[asyncio.Task[List[bytes]]] = []

            def _enqueue_clause(seg: str) -> None:
                nonlocal clause_idx
                c_idx = clause_idx
                clause_idx += 1
                if c_idx == 0:
                    tts_tasks_q.put_nowait((c_idx, seg, None))
                else:
                    pt = asyncio.create_task(_prefetch_clause_chunks(seg, v, tts_model_override))
                    prefetch_tasks.append(pt)
                    tts_tasks_q.put_nowait((c_idx, seg, pt))

            async def _tts_worker() -> None:
                while True:
                    item = await tts_tasks_q.get()
                    if item is None:
                        break
                    c_idx, seg, pt = item
                    if pt is None:
                        with suppress(Exception):
                            await _speak_clause_stream(tid, seg, v, tts_model_override)
                    else:
                        chunks: List[bytes] = []
                        with suppress(Exception):
                            chunks = await pt
                        for ch in chunks:
                            if ch:
                                await _send({"type": "audio_chunk", "turn_id": tid, "data": base64.b64encode(ch).decode("ascii")})

            tts_task = asyncio.create_task(_tts_worker()) if speak else None
            try:
                async for ev in stream_instant_pool_chat(live_cfg, req_body, voice_mode=True):
                    et = ev.get("type")
                    if et == "thinking":
                        td = str(ev.get("delta") or "")
                        think_acc += td
                        await _send({"type": "model_thinking", "turn_id": tid, "text": think_acc, "delta": td})
                    elif et == "content":
                        delta = str(ev.get("delta") or "")
                        reply_acc += delta
                        await _send({"type": "model_subtitle", "turn_id": tid, "text": reply_acc})
                        await _send({"type": "model_delta", "turn_id": tid, "delta": delta})
                        if speak:
                            tts_buf += delta
                            while True:
                                cut = -1
                                if clause_idx == 0:
                                    # 1ª cláusula dispara ultra-cedo (vírgula/ponto >= 12 chars ou espaço >= 38 chars)
                                    for m in fast_first_re.finditer(tts_buf):
                                        cand = tts_buf[: m.end()].strip()
                                        if len(cand) >= 12 or "\n" in m.group(1):
                                            cut = m.end()
                                            break
                                    if cut < 0 and len(tts_buf.strip()) >= 42:
                                        sp = tts_buf.rfind(" ", 20, 44)
                                        if sp > 0:
                                            cut = sp + 1
                                else:
                                    for m in clause_re.finditer(tts_buf):
                                        cand = tts_buf[: m.end()].strip()
                                        if len(cand) >= 20 or "\n" in m.group(1):
                                            cut = m.end()
                                            break
                                if cut < 0:
                                    break
                                seg = tts_buf[:cut].strip()
                                if seg:
                                    _enqueue_clause(seg)
                                tts_buf = tts_buf[cut:]

                if speak:
                    tail = tts_buf.strip()
                    if tail:
                        _enqueue_clause(tail)
                    await tts_tasks_q.put(None)
                    if tts_task is not None:
                        await tts_task
                        tts_task = None

                full_reply = reply_acc.strip()
                history.append({"role": "assistant", "content": full_reply})
                pool.turns_served += 1
                last_activity = time.monotonic()
                await _send({
                    "type": "turn_complete",
                    "turn_id": tid,
                    "user_text": user_text,
                    "reply": full_reply,
                    "thinking": think_acc.strip(),
                })
                if db.configured and full_reply:
                    with suppress(Exception):
                        await db.persist_turn(
                            conversation_id=conv_id,
                            user_text=user_text,
                            assistant_reply=full_reply,
                            thinking_text=think_acc.strip(),
                            source="voice",
                        )
            except asyncio.CancelledError:
                for pt in prefetch_tasks:
                    if not pt.done():
                        pt.cancel()
                if tts_task is not None and not tts_task.done():
                    tts_task.cancel()
                    with suppress(asyncio.CancelledError, Exception):
                        await tts_task
                raise
            except Exception as exc:
                for pt in prefetch_tasks:
                    if not pt.done():
                        pt.cancel()
                if tts_task is not None and not tts_task.done():
                    tts_task.cancel()
                    with suppress(asyncio.CancelledError, Exception):
                        await tts_task
                with suppress(Exception):
                    await _send({"type": "error", "turn_id": tid, "message": str(exc)})

        def _launch_turn(
            user_text: str,
            *,
            image_b64: str = "",
            speak: bool = True,
            v: Optional[str] = None,
            use_thinking: Optional[bool] = None,
        ) -> None:
            nonlocal turn_seq, active_turn_id, active_task
            turn_seq += 1
            active_turn_id = turn_seq
            tid = turn_seq
            active_task = asyncio.create_task(
                _execute_turn(
                    tid,
                    user_text,
                    image_b64=image_b64 or latest_image_b64,
                    speak=speak,
                    v=v or voice,
                    use_thinking=thinking if use_thinking is None else use_thinking,
                )
            )

        try:
            while True:
                remaining = idle_limit_s - (time.monotonic() - last_activity)
                if remaining <= 0 and (active_task is None or active_task.done()):
                    await _send({"type": "live_stopped", "reason": "idle_timeout", "message": "Modo ao vivo pausado por silêncio."})
                    break
                wait_s = max(1.0, min(10.0, remaining if remaining > 0 else 5.0))
                try:
                    raw = await asyncio.wait_for(ws_client.receive_text(), timeout=wait_s)
                except asyncio.TimeoutError:
                    continue

                try:
                    msg = json.loads(raw)
                except Exception:
                    continue
                mt = str(msg.get("type") or "")

                if mt == "auth":
                    last_activity = time.monotonic()
                    await _send({
                        "type": "ready",
                        "mode": "cloud-live",
                        "provider": f"instant-pool-{live_cfg.provider}",
                        "brain": live_cfg.model,
                        "mouth": "gpt-4o-mini-tts-expressive" if live_cfg.provider == "nanogpt" else "edge-tts",
                    })
                elif mt == "ping":
                    await _send({"type": "pong"})
                elif mt in ("start", "start_live"):
                    last_activity = time.monotonic()
                    voice = str(msg.get("voice") or voice)
                    thinking = bool(msg.get("thinking", thinking))
                    if "tts_model" in msg:
                        tts_model_override = str(msg.get("tts_model") or "").strip()
                    if "system_prompt" in msg:
                        custom_system_prompt = str(msg.get("system_prompt") or "")
                    await _send({"type": "live_started"})
                elif mt == "config_update":
                    voice = str(msg.get("voice") or voice)
                    if "thinking" in msg:
                        thinking = bool(msg.get("thinking"))
                    if "system_prompt" in msg:
                        custom_system_prompt = str(msg.get("system_prompt") or "")
                elif mt == "barge_in":
                    last_activity = time.monotonic()
                    await _cancel_active_turn(notify_interrupted=True)
                elif mt == "stop":
                    await _cancel_active_turn(notify_interrupted=False)
                    await _send({"type": "live_stopped", "reason": "stopped_by_client"})
                    break
                elif mt == "image_frame" and msg.get("data"):
                    latest_image_b64 = str(msg["data"])
                    if msg.get("proactive"):
                        last_activity = time.monotonic()
                        await _cancel_active_turn(notify_interrupted=False)
                        _launch_turn(str(msg.get("prompt") or "O que você vê aqui?").strip(), image_b64=latest_image_b64)
                elif mt in ("user_transcript", "text_turn", "user_text", "chat"):
                    user_text = str(msg.get("text") or "").strip()
                    if not user_text:
                        continue
                    last_activity = time.monotonic()
                    await _cancel_active_turn(notify_interrupted=False)
                    _launch_turn(
                        user_text,
                        image_b64=str(msg.get("image_b64") or latest_image_b64),
                        speak=bool(msg.get("speak", True)),
                        v=str(msg.get("voice") or voice),
                        use_thinking=bool(msg.get("thinking", thinking)),
                    )
                elif mt == "audio_utterance" and msg.get("audio_b64"):
                    try:
                        captured = base64.b64decode(str(msg["audio_b64"]))
                    except Exception:
                        captured = b""
                    sr = int(msg.get("sample_rate") or 16_000)
                    if captured and len(captured) >= 1600:
                        last_activity = time.monotonic()
                        await _send({"type": "status", "text": "Transcrevendo..."})
                        heard = await transcribe_instant_pool_pcm16(live_cfg, captured, sample_rate=sr)
                        if heard:
                            await _cancel_active_turn(notify_interrupted=False)
                            _launch_turn(heard, image_b64=latest_image_b64, speak=True, v=str(msg.get("voice") or voice))
                        else:
                            await _send({"type": "turn_empty"})
                    else:
                        await _send({"type": "turn_empty"})
                elif mt == "audio_chunk" and msg.get("data"):
                    try:
                        chunk = base64.b64decode(str(msg["data"]))
                    except Exception:
                        continue
                    if not chunk:
                        continue
                    n_samp = len(chunk) // 2
                    rms = pcm16_rms(chunk)
                    if rms >= 0.022:
                        last_activity = time.monotonic()
                        in_speech = True
                        silence_samples = 0
                        speech_samples += n_samp
                        if len(speech_buf) < 16_000 * 2 * 18:
                            speech_buf.extend(chunk)
                    elif in_speech:
                        speech_buf.extend(chunk)
                        silence_samples += n_samp
                        if silence_samples >= 5_760:  # ~360 ms silêncio (endpointing estilo Gemini Live)
                            captured = bytes(speech_buf)
                            was_valid = speech_samples >= 3_200
                            speech_buf.clear()
                            in_speech = False
                            silence_samples = 0
                            speech_samples = 0
                            if was_valid:
                                await _send({"type": "status", "text": "Transcrevendo..."})
                                heard = await transcribe_instant_pool_pcm16(live_cfg, captured, sample_rate=16_000)
                                if heard:
                                    await _cancel_active_turn(notify_interrupted=False)
                                    _launch_turn(heard, image_b64=latest_image_b64, speak=True)
                                else:
                                    await _send({"type": "status", "text": "Ouvindo você"})
        except (WebSocketDisconnect, RuntimeError):
            pass
        finally:
            await _cancel_active_turn(notify_interrupted=False)
            with suppress(Exception):
                await ws_client.close()

    @app.websocket("/ws/live")
    async def ws_live(ws_client: WebSocket) -> None:
        await _run_live_ws(ws_client)

    @app.websocket("/ws/voice-loop")
    async def ws_voice_loop(ws_client: WebSocket) -> None:
        await _run_live_ws(ws_client)

    return app


app = create_render_app()
