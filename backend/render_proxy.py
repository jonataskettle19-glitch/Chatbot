"""Plano de controle 100% CPU ($0 GPU ociosa) para Render/VPS + Modal Serverless Split-GPU.

Funções:
- Serve o PWA Apple HIG (`/`).
- Roteia inferência sob demanda para **Modal Serverless Eco** (`MODAL_WEB_URL` L40S + `MODAL_OCR_URL` L4 Chandra OCR 2)
  com `passive=1` **sem acordar GPU em checks de status** (reduz 95–99% dos custos ociosos!).
- Mantém compatibilidade retroativa com túneis customizados/Kaggle quando `MODAL_WEB_URL` não está definida.
- Executa **FSRS-7 oficial (34 parâmetros)** + **BKT/Graph-KT** + **DAG de pré-requisitos** +
  **intercalação estrita** inteiramente em CPU ($0 GPU) com persistência assíncrona no Supabase.
- Aplica pré-processamento de caderno (remoção de sombra / autocontraste) em CPU e integra **Cloudflare R2**
  (taxa zero de egress; frames efêmeros ao vivo nunca são gravados no bucket).
"""

from __future__ import annotations

import asyncio
import base64
import json
import os
import sys
import time
from contextlib import suppress
from pathlib import Path
from typing import Any, AsyncIterator, Dict, List, Optional

import httpx
from fastapi import BackgroundTasks, FastAPI, Request, WebSocket, WebSocketDisconnect
from fastapi.responses import FileResponse, JSONResponse, StreamingResponse
from pydantic import BaseModel, Field

_HERE = Path(__file__).resolve().parent
_ROOT = _HERE.parent
if str(_HERE) not in sys.path:
    sys.path.insert(0, str(_HERE))

from fsrs7_engine import PedagogicalEngine  # noqa: E402
from kaggle_controller import KaggleGpuController, normalize_kaggle_base_url  # noqa: E402
from r2_storage import CloudflareR2Storage  # noqa: E402
from supabase_store import SupabaseStore  # noqa: E402
from vision_preprocess import (  # noqa: E402
    decode_image_b64,
    enhance_notebook_image,
)

PWA_DIR = _ROOT / "pwa"
MODAL_SCALEDOWN_SECONDS = int(os.environ.get("MODAL_SCALEDOWN_SECONDS", "20"))
MODAL_L40S_USD_PER_SEC = 1.95 / 3600.0
MODAL_L4_USD_PER_SEC = 0.80 / 3600.0


class RegisterTunnelRequest(BaseModel):
    kaggle_url: str
    control_token: str = ""


class BootProgressRequest(BaseModel):
    stage: str
    detail: str = ""
    control_token: str = ""


class ConfigGpuRequest(BaseModel):
    kaggle_llm_url: Optional[str] = None
    modal_web_url: Optional[str] = None
    modal_ocr_url: Optional[str] = None
    control_token: Optional[str] = None
    kaggle_username: Optional[str] = None
    kaggle_key: Optional[str] = None
    kernel_slug: Optional[str] = None


class FsrsReviewRequest(BaseModel):
    kc_id: str
    rating: int = Field(..., ge=1, le=4)
    user_id: str = "default"
    source: str = "chat"
    note: str = ""


class FsrsCustomKcRequest(BaseModel):
    kc_id: str
    track: str = "enem"
    area: str = "Geral"
    title: str
    prerequisites: List[str] = Field(default_factory=list)
    description: str = ""
    user_id: str = "default"


class OcrHandwritingRequest(BaseModel):
    image_b64: str
    remove_shadow: bool = True
    mode: str = "literal_handwriting"
    save_to_r2: bool = False
    conversation_id: Optional[str] = None
    user_id: str = "default"


class MediaUploadRequest(BaseModel):
    data_b64: str
    kind: str = "snapshots"
    content_type: str = "image/jpeg"
    extension: str = "jpg"
    user_id: str = "default"
    conversation_id: Optional[str] = None
    ephemeral_live_frame: bool = False
    ocr_text: str = ""
    ocr_engine: str = ""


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


class _GpuEconomyTracker:
    """Mede segundos reais de inferência GPU vs tempo total de relógio para transparência de custo."""

    def __init__(self) -> None:
        self.started_at = time.monotonic()
        self.last_l40s_activity = 0.0
        self.l40s_active_seconds = 0.0
        self.l4_ocr_active_seconds = 0.0
        self.turns_served = 0
        self.ocr_calls = 0
        self.forced_standby = False

    def record_l40s(self, seconds: float) -> None:
        self.l40s_active_seconds += max(0.0, float(seconds))
        self.last_l40s_activity = time.monotonic()
        self.turns_served += 1
        self.forced_standby = False

    def record_l4_ocr(self, seconds: float) -> None:
        self.l4_ocr_active_seconds += max(0.0, float(seconds))
        self.ocr_calls += 1

    def mark_warm(self) -> None:
        self.last_l40s_activity = time.monotonic()
        self.forced_standby = False

    def mark_standby(self) -> None:
        self.forced_standby = True
        self.last_l40s_activity = 0.0

    def is_probably_warm(self) -> bool:
        if self.forced_standby or self.last_l40s_activity <= 0.0:
            return False
        return (time.monotonic() - self.last_l40s_activity) < MODAL_SCALEDOWN_SECONDS

    def summary(self) -> Dict[str, Any]:
        wall = max(60.0, time.monotonic() - self.started_at)
        # Billed inclui o burst + pequeno cooldown efetivo, sem exceder o tempo de relógio
        billed_l40s = min(wall, self.l40s_active_seconds)
        savings_pct = max(0.0, min(99.9, (1.0 - (billed_l40s / wall)) * 100.0))
        cost_usd = billed_l40s * MODAL_L40S_USD_PER_SEC + self.l4_ocr_active_seconds * MODAL_L4_USD_PER_SEC
        baseline_usd = wall * MODAL_L40S_USD_PER_SEC
        return {
            "wall_seconds": round(wall, 1),
            "l40s_active_seconds": round(self.l40s_active_seconds, 2),
            "l4_ocr_active_seconds": round(self.l4_ocr_active_seconds, 2),
            "turns_served": self.turns_served,
            "ocr_calls": self.ocr_calls,
            "scaledown_window_seconds": MODAL_SCALEDOWN_SECONDS,
            "estimated_cost_usd": round(cost_usd, 5),
            "always_on_baseline_usd": round(baseline_usd, 4),
            "savings_pct": round(savings_pct, 1),
        }


def create_render_app(
    controller: Optional[KaggleGpuController] = None,
    store: Optional[SupabaseStore] = None,
    upstream_ws_factory: Any = None,
    pedagogy: Optional[PedagogicalEngine] = None,
    r2: Optional[CloudflareR2Storage] = None,
) -> FastAPI:
    app = FastAPI(title="Chatbot Cloud Proxy + FSRS-7 + Modal Eco", version="4.0.0")
    ctrl = controller or KaggleGpuController(project_root=_ROOT)
    db = store or SupabaseStore()
    engine = pedagogy or PedagogicalEngine()
    storage = r2 or CloudflareR2Storage()
    eco = _GpuEconomyTracker()
    hydrated_users: set[str] = set()

    def _modal_web_url() -> str:
        return normalize_kaggle_base_url(os.environ.get("MODAL_WEB_URL", ""))

    def _modal_ocr_url() -> str:
        return normalize_kaggle_base_url(os.environ.get("MODAL_OCR_URL", ""))

    def _is_modal_mode() -> bool:
        # Modal é o provedor principal sempre que MODAL_WEB_URL estiver configurada e nenhum túnel manual sobrescrever
        return bool(_modal_web_url()) and not bool(ctrl.llm_base_url)

    async def _resolve_upstream_url() -> str:
        manual = ctrl.llm_base_url
        if manual:
            return manual
        m_url = _modal_web_url()
        if m_url:
            return m_url
        return await ctrl.ensure_tunnel_url()

    async def _ensure_hydrated(user_id: str) -> None:
        uid = (user_id or "default").strip() or "default"
        if uid in hydrated_users or not db.configured:
            return
        with suppress(Exception):
            rows = await db.fetch_kc_states(uid)
            if rows:
                engine.hydrate_from_rows(uid, rows)
            hydrated_users.add(uid)

    async def _call_chandra_ocr(image_b64: str, *, remove_shadow: bool = True, mode: str = "literal_handwriting") -> Dict[str, Any]:
        ocr_url = _modal_ocr_url()
        if not ocr_url:
            return {"ok": False, "text": "", "engine": "", "reason": "MODAL_OCR_URL não configurada."}
        t0 = time.monotonic()
        try:
            async with httpx.AsyncClient(timeout=180.0) as client:
                resp = await client.post(
                    f"{ocr_url}/ocr",
                    json={"image_b64": image_b64, "remove_shadow": remove_shadow, "mode": mode},
                )
                eco.record_l4_ocr(time.monotonic() - t0)
                if resp.status_code == 200:
                    data = resp.json()
                    return {"ok": True, **data}
                return {"ok": False, "text": "", "engine": "chandra-ocr-2", "reason": f"HTTP {resp.status_code}: {resp.text[:200]}"}
        except Exception as exc:
            eco.record_l4_ocr(time.monotonic() - t0)
            return {"ok": False, "text": "", "engine": "chandra-ocr-2", "reason": str(exc)}

    # ---------------- PWA estático ----------------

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

    # ---------------- Saúde & Controle GPU (ZERO wake-up passivo!) ----------------

    @app.get("/health")
    async def health() -> JSONResponse:
        modal_mode = _is_modal_mode()
        warm = eco.is_probably_warm() if modal_mode else bool(ctrl.last_status.get("active"))
        return JSONResponse({
            "status": "ok",
            "role": "render-lightweight-proxy",
            "cloud_only": True,
            "provider": "modal-l40s" if modal_mode else "kaggle-2x-t4",
            "gpu_active": warm or modal_mode,
            "gpu_warm": warm,
            "modal_configured": bool(_modal_web_url()),
            "ocr_specialist_configured": bool(_modal_ocr_url()),
            "ocr_model": "datalab-to/chandra-ocr-2",
            "fsrs_version": "FSRS-7 (34 params)",
            "r2_configured": storage.configured,
            "kaggle_session_state": ("ACTIVE" if warm else "STANDBY") if modal_mode else str(ctrl.last_status.get("kaggle_session_state") or ""),
            "kaggle_url": ctrl.llm_base_url or _modal_web_url(),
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
    async def gpu_status(passive: int = 1) -> JSONResponse:
        if _is_modal_mode():
            m_url = _modal_web_url()
            warm = eco.is_probably_warm()
            # CRÍTICO PARA ECONOMIA: passive=1 NUNCA chama m_url/health (não acorda GPU!)
            if passive == 0:
                t0 = time.monotonic()
                try:
                    async with httpx.AsyncClient(timeout=180.0) as client:
                        r = await client.get(f"{m_url}/health")
                        if r.status_code == 200:
                            eco.mark_warm()
                            warm = True
                            eco.l40s_active_seconds += max(0.1, time.monotonic() - t0)
                except Exception as exc:
                    return JSONResponse({
                        "active": False,
                        "ready": True,
                        "state": "error",
                        "provider": "modal-l40s",
                        "kaggle_session_state": "ERROR",
                        "kaggle_llm_url": m_url,
                        "reason": f"Modal L40S não respondeu ao warm-up: {exc}",
                        "economy": eco.summary(),
                    })
            summary = eco.summary()
            return JSONResponse({
                "active": True,  # Pronto sob demanda — mensagens acordam automaticamente!
                "warm": warm,
                "state": "active" if warm else "standby",
                "provider": "modal-l40s",
                "kaggle_session_state": "ACTIVE" if warm else "STANDBY",
                "kaggle_llm_url": m_url,
                "modal_web_url": m_url,
                "modal_ocr_url": _modal_ocr_url(),
                "gpu": "NVIDIA L40S (48 GB • Scale-to-Zero)",
                "ocr_gpu": "NVIDIA L4 (24 GB • Chandra OCR 2)" if _modal_ocr_url() else "Gemma 4 mmproj-BF16",
                "brain": "gemma-4-31B-it-uncensored-heretic-v2",
                "ear": "Qwen/Qwen3-ASR-1.7B",
                "mouth": "Qwen/Qwen3-TTS-12Hz-1.7B-Base",
                "uptime_seconds": int(summary["l40s_active_seconds"]),
                "idle_seconds": 0 if warm else MODAL_SCALEDOWN_SECONDS,
                "idle_timeout_seconds": MODAL_SCALEDOWN_SECONDS,
                "economy": summary,
                "r2_configured": storage.configured,
                "reason": (
                    f"Modal L40S aquecida (desliga em {MODAL_SCALEDOWN_SECONDS}s de silêncio · economia {summary['savings_pct']}%)."
                    if warm
                    else f"Modal Eco em standby ($0,00 parado · economia {summary['savings_pct']}%). Acorda automaticamente ao enviar."
                ),
            })
        return JSONResponse(await ctrl.check_status())

    @app.post("/gpu/config")
    async def gpu_config(body: ConfigGpuRequest) -> JSONResponse:
        if body.modal_web_url is not None:
            clean_m = normalize_kaggle_base_url(body.modal_web_url)
            if clean_m:
                os.environ["MODAL_WEB_URL"] = clean_m
        if body.modal_ocr_url is not None:
            clean_o = normalize_kaggle_base_url(body.modal_ocr_url)
            if clean_o:
                os.environ["MODAL_OCR_URL"] = clean_o
        res = ctrl.update_config(
            kaggle_llm_url=body.kaggle_llm_url,
            control_token=body.control_token,
            kaggle_username=body.kaggle_username,
            kaggle_key=body.kaggle_key,
            kernel_slug=body.kernel_slug,
        )
        res["modal_web_url"] = _modal_web_url()
        res["modal_ocr_url"] = _modal_ocr_url()
        return JSONResponse(res)

    @app.post("/gpu/start")
    async def gpu_start(request: Request) -> JSONResponse:
        if _is_modal_mode():
            m_url = _modal_web_url()
            t0 = time.monotonic()
            try:
                async with httpx.AsyncClient(timeout=20.0) as client:
                    r = await client.get(f"{m_url}/health")
                    if r.status_code == 200:
                        eco.mark_warm()
                        eco.l40s_active_seconds += time.monotonic() - t0
                        return JSONResponse({
                            "ok": True,
                            "state": "active",
                            "provider": "modal-l40s",
                            "detail": f"Modal L40S aquecida e pronta (auto-desliga após {MODAL_SCALEDOWN_SECONDS}s parada).",
                        })
            except httpx.TimeoutException:
                # Cold start está em andamento no container Modal; retorna sem bloquear Render
                return JSONResponse({
                    "ok": True,
                    "state": "starting",
                    "provider": "modal-l40s",
                    "detail": "Modal L40S acordando a partir do memory snapshot (~15–35s). Já pode enviar sua pergunta!",
                })
            except Exception as exc:
                return JSONResponse({"ok": False, "state": "error", "detail": f"Falha ao acordar Modal: {exc}"})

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
        if _is_modal_mode():
            eco.mark_standby()
            return JSONResponse({
                "ok": True,
                "state": "standby",
                "provider": "modal-l40s",
                "detail": f"Modo econômico ativo: Modal L40S zera sozinha em {MODAL_SCALEDOWN_SECONDS}s ($0,00 parada).",
            })
        token = ""
        with suppress(Exception):
            body = await request.json()
            token = str(body.get("token", ""))
        ctrl.set_boot_progress("", "")
        return JSONResponse(await ctrl.stop_gpu(token))

    # ---------------- FSRS-7 + BKT/Graph-KT (100% CPU · $0 GPU!) ----------------

    @app.get("/fsrs/dashboard")
    async def fsrs_dashboard(
        track: str = "enem",
        user_id: str = "default",
        last_kc_id: Optional[str] = None,
    ) -> JSONResponse:
        await _ensure_hydrated(user_id)
        return JSONResponse(engine.dashboard(track=track, user_id=user_id, last_kc_id=last_kc_id))

    @app.get("/fsrs/next")
    async def fsrs_next(
        track: str = "enem",
        user_id: str = "default",
        last_kc_id: Optional[str] = None,
    ) -> JSONResponse:
        await _ensure_hydrated(user_id)
        nxt = engine.pick_next_kc(track=track, user_id=user_id, last_kc_id=last_kc_id)
        return JSONResponse({"next_kc": nxt})

    @app.post("/fsrs/review")
    async def fsrs_review(body: FsrsReviewRequest, background_tasks: BackgroundTasks) -> JSONResponse:
        await _ensure_hydrated(body.user_id)
        try:
            result = engine.review(
                kc_id=body.kc_id,
                rating=body.rating,
                user_id=body.user_id,
                source=body.source,
                note=body.note,
            )
        except KeyError as exc:
            return JSONResponse({"detail": str(exc)}, status_code=404)

        async def _sync_supabase() -> None:
            if not db.configured:
                return
            bucket = engine.ensure_user(body.user_id)
            ids_to_save = {body.kc_id} | {p["kc_id"] for p in result.get("propagated_parents", [])}
            rows = []
            for kid in ids_to_save:
                p = bucket.get(kid)
                if p is None:
                    continue
                rows.append({
                    "user_id": body.user_id,
                    "kc_id": p.kc_id,
                    "track": p.track,
                    "area": p.area,
                    "title": p.title,
                    "description": p.description,
                    "prerequisites": p.prerequisites,
                    "stability": p.stability,
                    "stability_fast": p.stability_fast,
                    "difficulty": p.difficulty,
                    "reps": p.reps,
                    "lapses": p.lapses,
                    "mastery_prob": p.mastery_prob,
                    "attempts": p.attempts,
                    "correct_count": p.correct_count,
                    "last_review_at": p.last_review_at.isoformat() if p.last_review_at else None,
                    "due_at": p.due_at.isoformat() if p.due_at else None,
                })
            with suppress(Exception):
                await db.upsert_kc_states(rows)
                await db.insert_review_log(result["log"])

        background_tasks.add_task(_sync_supabase)
        return JSONResponse(result)

    @app.post("/fsrs/kc")
    async def fsrs_add_kc(body: FsrsCustomKcRequest, background_tasks: BackgroundTasks) -> JSONResponse:
        await _ensure_hydrated(body.user_id)
        try:
            prog = engine.add_custom_kc(
                user_id=body.user_id,
                kc_id=body.kc_id,
                track=body.track,
                area=body.area,
                title=body.title,
                prerequisites=body.prerequisites,
                description=body.description,
            )
        except ValueError as exc:
            return JSONResponse({"detail": str(exc)}, status_code=400)

        async def _save() -> None:
            if db.configured:
                with suppress(Exception):
                    await db.upsert_kc_states([{
                        "user_id": body.user_id,
                        "kc_id": prog.kc_id,
                        "track": prog.track,
                        "area": prog.area,
                        "title": prog.title,
                        "description": prog.description,
                        "prerequisites": prog.prerequisites,
                    }])

        background_tasks.add_task(_save)
        return JSONResponse({"ok": True, "kc_id": prog.kc_id, "track": prog.track, "title": prog.title})

    # ---------------- OCR Cursiva Especialista (Chandra OCR 2 · Modal L4) ----------------

    @app.post("/ocr/handwriting")
    async def ocr_handwriting(body: OcrHandwritingRequest, background_tasks: BackgroundTasks) -> JSONResponse:
        try:
            raw_bytes = decode_image_b64(body.image_b64)
        except Exception:
            return JSONResponse({"detail": "image_b64 inválido."}, status_code=400)

        proc_bytes, meta = enhance_notebook_image(raw_bytes, remove_shadow=body.remove_shadow)
        proc_b64 = base64.b64encode(proc_bytes).decode("ascii")
        res = await _call_chandra_ocr(proc_b64, remove_shadow=False, mode=body.mode)
        r2_info: Dict[str, Any] = {"stored": False}

        if body.save_to_r2 and storage.configured:
            with suppress(Exception):
                r2_info = await asyncio.to_thread(
                    storage.upload_bytes,
                    raw_bytes,
                    kind="essays",
                    content_type="image/jpeg",
                    extension="jpg",
                    user_id=body.user_id,
                )
                if r2_info.get("stored") and db.configured:
                    background_tasks.add_task(
                        db.insert_media_asset,
                        {
                            "user_id": body.user_id,
                            "conversation_id": body.conversation_id,
                            "r2_key": r2_info["key"],
                            "kind": "essays",
                            "mime_type": "image/jpeg",
                            "bytes_size": r2_info["bytes"],
                            "ocr_text": str(res.get("text", "")),
                            "ocr_engine": str(res.get("engine", "")),
                        },
                    )

        return JSONResponse({
            **res,
            "cpu_preprocess": meta,
            "r2": r2_info,
        }, status_code=200 if res.get("ok") else 503)

    # ---------------- Cloudflare R2 Storage (zero egress) ----------------

    @app.get("/storage/status")
    async def storage_status() -> JSONResponse:
        return JSONResponse(storage.status_dict())

    @app.post("/media/upload")
    async def media_upload(body: MediaUploadRequest, background_tasks: BackgroundTasks) -> JSONResponse:
        try:
            data = decode_image_b64(body.data_b64)
        except Exception:
            return JSONResponse({"detail": "data_b64 inválido."}, status_code=400)
        info = await asyncio.to_thread(
            storage.upload_bytes,
            data,
            kind=body.kind,
            content_type=body.content_type,
            extension=body.extension,
            user_id=body.user_id,
            ephemeral_live_frame=body.ephemeral_live_frame,
        )
        if info.get("stored") and db.configured:
            background_tasks.add_task(
                db.insert_media_asset,
                {
                    "user_id": body.user_id,
                    "conversation_id": body.conversation_id,
                    "r2_key": info["key"],
                    "kind": body.kind if body.kind in ("snapshots", "essays", "attachments", "audio", "tmp") else "attachments",
                    "mime_type": body.content_type,
                    "bytes_size": info["bytes"],
                    "ocr_text": body.ocr_text,
                    "ocr_engine": body.ocr_engine,
                },
            )
        return JSONResponse(info)

    @app.post("/storage/lifecycle")
    async def storage_lifecycle() -> JSONResponse:
        res = await asyncio.to_thread(storage.ensure_lifecycle_policy)
        return JSONResponse(res, status_code=200 if res.get("ok") else 400)

    # ---------------- Histórico ----------------

    @app.get("/history")
    async def get_history(conversation_id: Optional[str] = None) -> JSONResponse:
        if conversation_id:
            return JSONResponse({"messages": await db.fetch_messages(conversation_id)})
        return JSONResponse({"conversations": await db.fetch_history()})

    # ---------------- Proxy de inferência (Modal L40S / túnel manual) ----------------

    @app.get("/v1/models")
    async def proxy_models() -> Any:
        target_base = await _resolve_upstream_url()
        if not target_base:
            return JSONResponse({"error": "GPU desligada ou sem URL configurada."}, status_code=503)
        async with httpx.AsyncClient(timeout=30.0) as client:
            resp = await client.get(f"{target_base}/v1/models")
            return JSONResponse(resp.json(), status_code=resp.status_code)

    @app.post("/v1/chat/completions")
    async def proxy_openai_chat(request: Request) -> Any:
        target_base = await _resolve_upstream_url()
        if not target_base:
            return JSONResponse({"error": "GPU desligada ou sem URL configurada."}, status_code=503)
        body = await request.json()
        t0 = time.monotonic()
        if body.get("stream", False):
            async def _relay() -> AsyncIterator[bytes]:
                try:
                    async with httpx.AsyncClient(timeout=240.0) as client:
                        async with client.stream("POST", f"{target_base}/v1/chat/completions", json=body) as resp:
                            resp.raise_for_status()
                            async for chunk in resp.aiter_bytes():
                                if chunk:
                                    yield chunk
                finally:
                    eco.record_l40s(time.monotonic() - t0)

            return StreamingResponse(_relay(), media_type="text/event-stream")
        async with httpx.AsyncClient(timeout=240.0) as client:
            resp = await client.post(f"{target_base}/v1/chat/completions", json=body)
            eco.record_l40s(time.monotonic() - t0)
            return JSONResponse(resp.json(), status_code=resp.status_code)

    @app.post("/transcribe")
    async def proxy_transcribe(request: Request) -> JSONResponse:
        target_base = await _resolve_upstream_url()
        if not target_base:
            return JSONResponse({"text": "", "detail": "GPU desligada."}, status_code=503)
        body = await request.json()
        t0 = time.monotonic()
        async with httpx.AsyncClient(timeout=120.0) as client:
            resp = await client.post(f"{target_base}/transcribe", json=body)
            eco.record_l40s(time.monotonic() - t0)
            return JSONResponse(resp.json(), status_code=resp.status_code)

    @app.post("/synthesize")
    async def proxy_synthesize(request: Request) -> Any:
        target_base = await _resolve_upstream_url()
        if not target_base:
            return JSONResponse({"detail": "GPU desligada."}, status_code=503)
        body = await request.json()
        t0 = time.monotonic()

        async def _pcm_stream() -> AsyncIterator[bytes]:
            try:
                async with httpx.AsyncClient(timeout=180.0) as client:
                    async with client.stream("POST", f"{target_base}/synthesize", json=body) as resp:
                        resp.raise_for_status()
                        async for chunk in resp.aiter_bytes():
                            if chunk:
                                yield chunk
            finally:
                eco.record_l40s(time.monotonic() - t0)

        return StreamingResponse(_pcm_stream(), media_type="application/octet-stream")

    @app.post("/chat/stream")
    async def proxy_chat_stream(request: Request, background_tasks: BackgroundTasks) -> Any:
        target_base = await _resolve_upstream_url()
        if not target_base:
            status_info = await ctrl.check_status()
            return JSONResponse(
                {"detail": status_info.get("reason") or "GPU desligada ou aguardando URL na nuvem. Toque em 'Ligar GPU'."},
                status_code=503,
            )
        body = await request.json()
        conv_id = str(body.get("conversation_id") or "default")
        user_id = str(body.get("user_id") or "default")
        track = str(body.get("track") or "general").strip().lower()
        kc_id = body.get("kc_id")
        use_chandra = bool(body.get("use_chandra_ocr", False))
        remove_shadow = bool(body.get("remove_shadow", True))
        save_to_r2 = bool(body.get("save_to_r2", False))

        # 1. Memória pedagógica JIT em CPU (~250 tokens, zero Context Rot!)
        if track in ("enem", "concurso") and not body.get("memory_context"):
            await _ensure_hydrated(user_id)
            body["memory_context"] = engine.build_jit_memory_context(
                track=track,
                user_id=user_id,
                active_kc_id=str(kc_id) if kc_id else None,
            )

        # 2. Pré-processamento CPU + OCR especialista Chandra OCR 2 (somente quando imagem + flag)
        ocr_text = ""
        ocr_engine = ""
        raw_img_b64 = str(body.get("image_b64") or "").strip()
        if raw_img_b64:
            with suppress(Exception):
                raw_bytes = decode_image_b64(raw_img_b64)
                proc_bytes, _ = enhance_notebook_image(raw_bytes, remove_shadow=remove_shadow)
                if proc_bytes and proc_bytes != raw_bytes:
                    body["image_b64"] = base64.b64encode(proc_bytes).decode("ascii")
                if use_chandra and _modal_ocr_url():
                    ocr_res = await _call_chandra_ocr(body["image_b64"], remove_shadow=False)
                    if ocr_res.get("ok") and ocr_res.get("text"):
                        ocr_text = str(ocr_res["text"])
                        ocr_engine = str(ocr_res.get("engine") or "datalab-to/chandra-ocr-2")
                        body["ocr_text"] = ocr_text
                        body["ocr_engine"] = ocr_engine
                if save_to_r2 and storage.configured:
                    async def _upload_r2(img_data: bytes, txt: str, eng: str) -> None:
                        with suppress(Exception):
                            info = await asyncio.to_thread(
                                storage.upload_bytes,
                                img_data,
                                kind="essays" if use_chandra else "attachments",
                                content_type=str(body.get("image_mime") or "image/jpeg"),
                                user_id=user_id,
                            )
                            if info.get("stored") and db.configured:
                                await db.insert_media_asset({
                                    "user_id": user_id,
                                    "conversation_id": conv_id,
                                    "r2_key": info["key"],
                                    "kind": "essays" if use_chandra else "attachments",
                                    "mime_type": str(body.get("image_mime") or "image/jpeg"),
                                    "bytes_size": info["bytes"],
                                    "ocr_text": txt,
                                    "ocr_engine": eng,
                                })

                    background_tasks.add_task(_upload_r2, raw_bytes, ocr_text, ocr_engine)

        messages = body.get("messages") or []
        last_user = str(messages[-1].get("content", "")) if messages else ""
        reply_acc: list[str] = []
        think_acc: list[str] = []
        t0 = time.monotonic()

        async def _relay_sse() -> AsyncIterator[bytes]:
            try:
                if ocr_text:
                    yield f"data: {json.dumps({'type': 'ocr', 'engine': ocr_engine, 'text': ocr_text}, ensure_ascii=False)}\n\n".encode("utf-8")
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
                err = "Tempo esgotado aguardando a GPU. Se o container Modal estava em standby ($0), tente novamente em segundos."
                yield f"data: {json.dumps({'type': 'error', 'delta': err}, ensure_ascii=False)}\n\n".encode("utf-8")
            except Exception as exc:
                err = f"O proxy no Render perdeu contato com a GPU ({target_base}). Motivo: {exc}"
                yield f"data: {json.dumps({'type': 'error', 'delta': err}, ensure_ascii=False)}\n\n".encode("utf-8")
            finally:
                eco.record_l40s(time.monotonic() - t0)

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
        user_id = ws_client.query_params.get("user_id") or "default"
        target_base = await _resolve_upstream_url()
        upstream_url = _to_ws_url(target_base, upstream_path)
        if not upstream_url:
            await ws_client.send_text(
                json.dumps({
                    "type": "error",
                    "message": "GPU desligada na nuvem. Toque em 'Ligar GPU' ou configure a URL da Modal.",
                })
            )
            await ws_client.close()
            return

        def _default_ws_connect(url: str):
            import websockets

            return websockets.connect(url, max_size=16 * 1024 * 1024, ping_interval=20, ping_timeout=20, open_timeout=120)

        connector = upstream_ws_factory or _default_ws_connect
        bg_tasks: set[asyncio.Task[Any]] = set()
        t_open = time.monotonic()
        try:
            async with connector(upstream_url) as ws_upstream:
                async def _client_to_upstream() -> None:
                    try:
                        while True:
                            raw = await ws_client.receive_text()
                            # Injeta contexto FSRS-7 JIT em start / start_live / config_update e OCR opcional em image_frame
                            out_raw = raw
                            with suppress(Exception):
                                msg = json.loads(raw)
                                mt = msg.get("type")
                                if mt in ("start", "start_live", "config_update") and msg.get("track") in ("enem", "concurso"):
                                    await _ensure_hydrated(user_id)
                                    msg["memory_context"] = engine.build_jit_memory_context(
                                        track=str(msg["track"]),
                                        user_id=user_id,
                                        active_kc_id=msg.get("kc_id"),
                                    )
                                    out_raw = json.dumps(msg, ensure_ascii=False)
                                elif mt == "image_frame" and msg.get("use_chandra_ocr") and msg.get("data") and _modal_ocr_url():
                                    ocr_res = await _call_chandra_ocr(str(msg["data"]), remove_shadow=True)
                                    if ocr_res.get("ok") and ocr_res.get("text"):
                                        msg["ocr_text"] = ocr_res["text"]
                                        msg["ocr_engine"] = ocr_res.get("engine", "datalab-to/chandra-ocr-2")
                                        out_raw = json.dumps(msg, ensure_ascii=False)
                            await ws_upstream.send(out_raw)
                    except (WebSocketDisconnect, RuntimeError):
                        pass

                async def _upstream_to_client() -> None:
                    try:
                        async for raw in ws_upstream:
                            if isinstance(raw, bytes):
                                await ws_client.send_bytes(raw)
                                continue
                            await ws_client.send_text(raw)
                            with suppress(Exception):
                                ev = json.loads(raw)
                                if ev.get("type") == "turn_complete" and db.configured:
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

                t_in = asyncio.create_task(_client_to_upstream())
                t_out = asyncio.create_task(_upstream_to_client())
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
                        "message": f"GPU indisponível ({upstream_url}): {exc}",
                    })
                )
        finally:
            eco.record_l40s(time.monotonic() - t_open)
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
