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

from enem_tri_engine import (  # noqa: E402
    ENEM_AREAS,
    INEP_BNI_RULES,
    INEP_COMPETENCE_BANDS,
    INEP_FIVE_AXES,
    DISTRACTOR_TAXONOMY,
    build_inep_reverse_engineer_prompt,
    build_simulado_blueprint,
    classify_difficulty_band,
    describe_skill,
    parse_generated_item_json,
    score_simulado_by_area,
    select_items_for_blueprint,
    select_next_adaptive_item,
    tri_test_information_curve,
    validate_inep_item_quality,
)
from fsrs7_engine import PedagogicalEngine  # noqa: E402
from instant_pool import (  # noqa: E402
    INSTANT_POOL_PRESETS,
    InstantPoolManager,
    PoolConfig,
    pcm16_rms,
    stream_instant_pool_chat,
    synthesize_cpu_edge_tts_pcm24k,
    synthesize_instant_pool_pcm24k,
    transcribe_instant_pool_pcm16,
)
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
    llm_provider: Optional[str] = None
    llm_api_base: Optional[str] = None
    llm_api_key: Optional[str] = None
    llm_model: Optional[str] = None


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


class EnemTriScoreRequest(BaseModel):
    answers: Dict[str, str] = Field(default_factory=dict)
    items: Optional[List[Dict[str, Any]]] = None
    d_constant: float = 1.0


class EnemSimuladoCreateRequest(BaseModel):
    title: Optional[str] = None
    mode: str = "real"  # real | hybrid | ai_predictive | adaptive_tri
    total_count: int = Field(default=180, ge=1, le=200)
    areas: List[str] = Field(default_factory=lambda: ["LC", "CH", "CN", "MT"])
    year: Optional[int] = None
    language: str = "ingles"
    user_id: str = "default"
    seed: Optional[int] = None
    include_questions: bool = False


class EnemSimuladoSubmitRequest(BaseModel):
    answers: Dict[str, str] = Field(default_factory=dict)
    d_constant: float = 1.0


class EnemItemGenerateRequest(BaseModel):
    area: str = "MT"
    co_habilidade: int = Field(default=15, ge=1, le=30)
    difficulty_band: str = "media"
    target_b: Optional[float] = None
    topic_hint: str = ""
    save_to_bank: bool = True
    thinking: bool = True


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
    app = FastAPI(title="Chatbot Cloud Proxy + Instant Pool + FSRS-7", version="4.2.0")
    ctrl = controller or KaggleGpuController(project_root=_ROOT)
    db = store or SupabaseStore()
    engine = pedagogy or PedagogicalEngine()
    storage = r2 or CloudflareR2Storage()
    eco = _GpuEconomyTracker()
    pool = InstantPoolManager()
    hydrated_users: set[str] = set()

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

    def _modal_web_url() -> str:
        return normalize_kaggle_base_url(os.environ.get("MODAL_WEB_URL", ""))

    def _modal_live_url() -> str:
        return normalize_kaggle_base_url(os.environ.get("MODAL_LIVE_URL", ""))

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

    async def _resolve_live_upstream_url() -> str:
        manual = ctrl.llm_base_url
        if manual:
            return manual
        m_live = _modal_live_url()
        if m_live:
            return m_live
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

    @app.get("/pool/presets")
    async def pool_presets() -> JSONResponse:
        return JSONResponse({
            "presets": list(INSTANT_POOL_PRESETS.values()),
            "active": pool.resolve().public_dict(),
        })

    @app.get("/health")
    async def health(request: Request) -> JSONResponse:
        pool_cfg = _resolve_pool(request)
        if pool_cfg.active:
            return JSONResponse({
                "status": "ok",
                "role": "render-lightweight-proxy",
                "cloud_only": True,
                "provider": f"instant-pool-{pool_cfg.provider}",
                "gpu_active": True,
                "gpu_warm": True,
                "instant_pool": pool_cfg.public_dict(),
                "modal_configured": bool(_modal_web_url()),
                "modal_live_configured": bool(_modal_live_url()),
                "ocr_specialist_configured": bool(_modal_ocr_url()),
                "brain": pool_cfg.model,
                "brain_live": pool_cfg.effective_live_model,
                "ear": "native-device-asr ($0)",
                "mouth": "edge-tts-pt-br-neural (CPU · $0 GPU)",
                "fsrs_version": "FSRS-7 (34 params)",
                "enem_tri_engine": "ML3/3PL-EAP (D=1.0)",
                "r2_configured": storage.configured,
                "kaggle_session_state": "ACTIVE",
                "kaggle_url": pool_cfg.api_base,
                "supabase_configured": db.configured,
            })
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
            "modal_live_configured": bool(_modal_live_url()),
            "ocr_specialist_configured": bool(_modal_ocr_url()),
            "ocr_model": "datalab-to/chandra-ocr-2",
            "brain": "HauhauCS/Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-MTP",
            "brain_live": "HauhauCS/Gemma4-26B-A4B-Uncensored-HauhauCS-Balanced",
            "vad": "crash-sv/scribe-silero-vad",
            "ear": "alefiury/parakeet-tdt-0.6b-v3-ptBR-TAGARELA-onnx",
            "mouth": "ResembleAI/Chatterbox-Multilingual-pt-br",
            "fsrs_version": "FSRS-7 (34 params)",
            "enem_tri_engine": "ML3/3PL-EAP (D=1.0)",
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
    async def gpu_status(request: Request, passive: int = 1) -> JSONResponse:
        pool_cfg = _resolve_pool(request)
        if pool_cfg.active:
            return JSONResponse({
                "active": True,
                "warm": True,
                "state": "active",
                "provider": f"instant-pool-{pool_cfg.provider}",
                "instant_pool": pool_cfg.public_dict(),
                "kaggle_session_state": "ACTIVE",
                "kaggle_llm_url": pool_cfg.api_base,
                "gpu": f"{pool_cfg.short_label} (< 1s · $0 parado)",
                "brain": pool_cfg.model,
                "brain_live": pool_cfg.effective_live_model,
                "ear": "native-device-asr ($0)",
                "mouth": "edge-tts-pt-br-neural (CPU · $0 GPU)",
                "uptime_seconds": 0,
                "idle_seconds": 0,
                "idle_timeout_seconds": 0,
                "economy": {
                    "wall_seconds": round(max(60.0, time.monotonic() - eco.started_at), 1),
                    "l40s_active_seconds": 0.0,
                    "l4_ocr_active_seconds": 0.0,
                    "turns_served": pool.turns_served,
                    "ocr_calls": 0,
                    "scaledown_window_seconds": 0,
                    "estimated_cost_usd": 0.0,
                    "always_on_baseline_usd": round(max(60.0, time.monotonic() - eco.started_at) * MODAL_L40S_USD_PER_SEC, 4),
                    "savings_pct": 100.0,
                },
                "r2_configured": storage.configured,
                "reason": f"{pool_cfg.label} ativo (< 1s · $0,00 parado · zero cold start).",
            })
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
                "modal_live_url": _modal_live_url() or m_url,
                "modal_ocr_url": _modal_ocr_url(),
                "gpu": "NVIDIA L40S (48 GB • Scale-to-Zero)",
                "ocr_gpu": "NVIDIA L4 (24 GB • Chandra OCR 2)" if _modal_ocr_url() else "Gemma 4 mmproj-BF16",
                "brain": "HauhauCS/Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-MTP",
                "brain_live": "HauhauCS/Gemma4-26B-A4B-Uncensored-HauhauCS-Balanced",
                "vad": "crash-sv/scribe-silero-vad",
                "ear": "alefiury/parakeet-tdt-0.6b-v3-ptBR-TAGARELA-onnx",
                "mouth": "ResembleAI/Chatterbox-Multilingual-pt-br",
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
        if (
            body.llm_provider is not None
            or body.llm_api_base is not None
            or body.llm_api_key is not None
            or body.llm_model is not None
        ):
            pool.update_runtime(
                provider=body.llm_provider,
                api_base=body.llm_api_base,
                api_key=body.llm_api_key,
                model=body.llm_model,
            )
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
        res["instant_pool"] = pool.resolve().public_dict()
        return JSONResponse(res)

    @app.post("/gpu/start")
    async def gpu_start(request: Request) -> JSONResponse:
        pool_cfg = _resolve_pool(request)
        if pool_cfg.active:
            return JSONResponse({
                "ok": True,
                "state": "active",
                "provider": f"instant-pool-{pool_cfg.provider}",
                "detail": f"{pool_cfg.label} já está instantâneo (< 1s · $0,00 parado).",
            })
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
        pool_cfg = _resolve_pool(request)
        if pool_cfg.active:
            return JSONResponse({
                "ok": True,
                "state": "active",
                "provider": f"instant-pool-{pool_cfg.provider}",
                "detail": f"{pool_cfg.short_label} cobra $0,00 parado — nada queimando em segundo plano.",
            })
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

    # ---------------- ENEM Banco Real + TRI 3PL (EAP) + Engenharia Reversa BNI ----------------

    @app.get("/enem/guide")
    async def enem_guide() -> JSONResponse:
        return JSONResponse({
            "areas": ENEM_AREAS,
            "five_cognitive_axes": INEP_FIVE_AXES,
            "competence_bands": {
                ar: [{"from_h": lo, "to_h": hi, "competence": c, "description": desc} for lo, hi, c, desc in rows]
                for ar, rows in INEP_COMPETENCE_BANDS.items()
            },
            "distractor_taxonomy": DISTRACTOR_TAXONOMY,
            "bni_rules": INEP_BNI_RULES,
        })

    @app.get("/enem/exams")
    async def enem_exams() -> JSONResponse:
        exams = await db.fetch_enem_exams()
        total_ingested = sum(int(e.get("ingested_question_count") or 0) for e in exams)
        total_tri = sum(int(e.get("tri_calibrated_count") or 0) for e in exams)
        return JSONResponse({
            "count": len(exams),
            "total_ingested_questions": total_ingested,
            "total_tri_calibrated": total_tri,
            "exams": exams,
        })

    @app.get("/enem/questions")
    async def enem_questions(
        year: Optional[int] = None,
        area: Optional[str] = None,
        co_habilidade: Optional[int] = None,
        difficulty_band: Optional[str] = None,
        language: Optional[str] = None,
        q: Optional[str] = None,
        include_ai: int = 1,
        only_ai: int = 0,
        only_calibrated: int = 0,
        limit: int = 20,
        offset: int = 0,
    ) -> JSONResponse:
        rows = await db.fetch_enem_questions(
            year=year,
            area=area,
            co_habilidade=co_habilidade,
            difficulty_band=difficulty_band,
            language=language,
            search_text=q,
            include_ai=bool(include_ai),
            only_ai=bool(only_ai),
            only_calibrated=bool(only_calibrated),
            limit=limit,
            offset=offset,
        )
        return JSONResponse({
            "count": len(rows),
            "limit": max(1, min(1000, limit)),
            "offset": max(0, offset),
            "questions": rows,
        })

    @app.get("/enem/questions/next")
    async def enem_question_next(
        area: str = "MT",
        theta: float = 0.0,
        last_habilidade: Optional[int] = None,
        answered: str = "",
        language: str = "ingles",
    ) -> JSONResponse:
        cands = await db.fetch_enem_questions(
            area=area.upper(),
            language=language,
            only_calibrated=True,
            limit=400,
        )
        answered_ids = [s.strip() for s in answered.split(",") if s.strip()]
        pick = select_next_adaptive_item(
            theta=theta,
            candidates=cands,
            answered_ids=answered_ids,
            last_habilidade=last_habilidade,
        )
        if not pick:
            return JSONResponse({"ok": False, "detail": "Nenhum item elegível encontrado."}, status_code=404)
        return JSONResponse({"ok": True, "target_theta": theta, "target_score_enem": round(500.0 + 100.0 * theta, 1), "question": pick})

    @app.post("/enem/tri/score")
    async def enem_tri_score(body: EnemTriScoreRequest) -> JSONResponse:
        items_map: Dict[str, Dict[str, Any]] = {}
        if body.items:
            for it in body.items:
                qid = str(it.get("id") or "")
                if qid:
                    items_map[qid] = it
        elif body.answers:
            fetched = await db.fetch_enem_questions_by_ids(list(body.answers.keys()))
            items_map = {str(it["id"]): it for it in fetched if it.get("id")}
        if not items_map:
            return JSONResponse({"ok": False, "detail": "Forneça `answers` com IDs válidos ou `items` explícitos."}, status_code=400)
        res = score_simulado_by_area(items_map, body.answers, d=body.d_constant)
        return JSONResponse({"ok": True, **res})

    @app.post("/enem/simulado/create")
    async def enem_simulado_create(body: EnemSimuladoCreateRequest) -> JSONResponse:
        mode = body.mode if body.mode in ("real", "hybrid", "ai_predictive", "adaptive_tri") else "real"
        blueprint = build_simulado_blueprint(
            total_count=body.total_count,
            areas=body.areas,
            mode=mode,
            seed=body.seed,
        )
        chosen: List[Dict[str, Any]] = []
        pending_slots: List[Dict[str, Any]] = list(blueprint["slots"])
        if mode != "ai_predictive" and db.configured:
            pool: List[Dict[str, Any]] = []
            for ar in blueprint["areas"].keys():
                ar_rows = await db.fetch_enem_questions(
                    year=body.year,
                    area=ar,
                    language=body.language,
                    include_ai=(mode == "hybrid"),
                    only_calibrated=(body.year is None),
                    limit=600,
                    columns=(
                        "id,year,question_index,area,discipline,language,title,correct_alternative,"
                        "is_canceled,co_habilidade,eixo_cognitivo,param_a,param_b,param_c,difficulty_band,is_ai_generated"
                        if not body.include_questions
                        else "*"
                    ),
                )
                pool.extend(ar_rows)
            chosen, pending_slots = select_items_for_blueprint(blueprint, pool, seed=body.seed)

        sim_id = f"sim-{int(time.time() * 1000)}-{abs(hash((body.user_id, body.total_count, mode))) % 10000:04d}"
        title = (body.title or f"Simulado ENEM ({mode.upper()} • {body.total_count} questões)").strip()[:120]
        q_ids = [str(it["id"]) for it in chosen]
        fit_curve = tri_test_information_curve(chosen) if chosen else []
        record = {
            "id": sim_id,
            "user_id": body.user_id,
            "title": title,
            "mode": mode,
            "target_count": int(body.total_count),
            "areas": list(blueprint["areas"].keys()),
            "question_ids": q_ids,
            "blueprint": {
                "areas": blueprint["areas"],
                "difficulty_distribution": blueprint["difficulty_distribution"],
                "note": blueprint["note"],
                "pending_ai_slots_count": len(pending_slots),
                "pending_ai_slots": pending_slots[:200],
            },
            "answers": {},
            "tri_results": {},
            "status": "open",
        }
        persisted = await db.upsert_enem_simulado(record)
        resp_payload: Dict[str, Any] = {
            "ok": True,
            "simulado_id": sim_id,
            "title": title,
            "mode": mode,
            "target_count": body.total_count,
            "matched_real_count": len(chosen),
            "pending_ai_slots_count": len(pending_slots),
            "areas": blueprint["areas"],
            "note": blueprint["note"],
            "persisted": persisted,
            "question_ids": q_ids,
            "test_information_curve": fit_curve,
            "next_ai_batch_hint": (
                "Use POST /enem/items/generate com os slots pendentes (em lotes de 5–10 itens) para gerar itens inéditos sob demanda sem desperdício de GPU."
                if pending_slots
                else ""
            ),
        }
        if body.include_questions:
            resp_payload["questions"] = chosen
        return JSONResponse(resp_payload)

    @app.get("/enem/simulado/{simulado_id}")
    async def enem_simulado_get(simulado_id: str, include_questions: int = 0) -> JSONResponse:
        sim = await db.fetch_enem_simulado(simulado_id)
        if not sim:
            return JSONResponse({"ok": False, "detail": "Simulado não encontrado."}, status_code=404)
        out = dict(sim)
        if include_questions and sim.get("question_ids"):
            qs = await db.fetch_enem_questions_by_ids(sim["question_ids"])
            order = {qid: i for i, qid in enumerate(sim["question_ids"])}
            qs.sort(key=lambda x: order.get(str(x.get("id")), 9999))
            out["questions"] = qs
        return JSONResponse({"ok": True, "simulado": out})

    @app.post("/enem/simulado/{simulado_id}/submit")
    async def enem_simulado_submit(simulado_id: str, body: EnemSimuladoSubmitRequest) -> JSONResponse:
        sim = await db.fetch_enem_simulado(simulado_id)
        if not sim:
            return JSONResponse({"ok": False, "detail": "Simulado não encontrado."}, status_code=404)
        q_ids = list(sim.get("question_ids") or body.answers.keys())
        qs = await db.fetch_enem_questions_by_ids(q_ids)
        items_map = {str(it["id"]): it for it in qs if it.get("id")}
        tri_res = score_simulado_by_area(items_map, body.answers, d=body.d_constant)
        merged_answers = dict(sim.get("answers") or {})
        merged_answers.update(body.answers)
        sim["answers"] = merged_answers
        sim["tri_results"] = tri_res
        sim["status"] = "completed"
        await db.upsert_enem_simulado(sim)
        return JSONResponse({"ok": True, "simulado_id": simulado_id, "tri_results": tri_res})

    @app.post("/enem/items/generate")
    async def enem_items_generate(request: Request, body: EnemItemGenerateRequest) -> JSONResponse:
        """Gera 1 item INÉDITO por engenharia reversa de questões reais do INEP via Instant Pool ou Modal Gemma 4 31B."""
        ar = body.area.strip().upper()
        if ar not in ENEM_AREAS:
            return JSONResponse({"ok": False, "detail": "Área inválida. Use LC, CH, CN ou MT."}, status_code=400)
        anchors = await db.fetch_enem_questions(
            area=ar,
            co_habilidade=body.co_habilidade,
            difficulty_band=body.difficulty_band,
            include_ai=False,
            only_calibrated=True,
            limit=3,
        )
        if not anchors:
            anchors = await db.fetch_enem_questions(
                area=ar,
                co_habilidade=body.co_habilidade,
                include_ai=False,
                limit=3,
            )
        messages = build_inep_reverse_engineer_prompt(
            area=ar,
            co_habilidade=body.co_habilidade,
            difficulty_band=body.difficulty_band,
            target_b=body.target_b,
            anchor_items=anchors,
            topic_hint=body.topic_hint,
        )
        pool_cfg = _resolve_pool(request)
        target = "" if pool_cfg.active else await _resolve_upstream_url()
        if not pool_cfg.active and not target:
            return JSONResponse(
                {
                    "ok": False,
                    "detail": "GPU indisponível. Retornando prompt de engenharia reversa pronto.",
                    "skill": describe_skill(ar, body.co_habilidade),
                    "anchor_ids": [a["id"] for a in anchors],
                    "prompt_messages": messages,
                },
                status_code=503,
            )

        t0 = time.monotonic()
        raw_reply_parts: List[str] = []
        if pool_cfg.active:
            try:
                async for ev in stream_instant_pool_chat(
                    pool_cfg,
                    {"messages": messages, "thinking": body.thinking, "track": "general"},
                    voice_mode=False,
                ):
                    if ev.get("type") == "content":
                        raw_reply_parts.append(str(ev.get("delta") or ""))
            except Exception as exc:
                return JSONResponse({"ok": False, "detail": f"Instant Pool erro: {exc}"}, status_code=502)
            finally:
                pool.turns_served += 1
        else:
            try:
                async with httpx.AsyncClient(timeout=httpx.Timeout(180.0, connect=45.0)) as client:
                    async with client.stream(
                        "POST",
                        f"{target}/chat/stream",
                        json={"messages": messages, "thinking": body.thinking, "track": "general"},
                    ) as up:
                        if up.status_code != 200:
                            txt = (await up.aread()).decode("utf-8", errors="replace")[:300]
                            return JSONResponse({"ok": False, "detail": f"Upstream HTTP {up.status_code}: {txt}"}, status_code=502)
                        async for line in up.aiter_lines():
                            if not line.startswith("data: "):
                                continue
                            with suppress(Exception):
                                ev = json.loads(line[6:])
                                if ev.get("type") == "content":
                                    raw_reply_parts.append(str(ev.get("delta") or ""))
            finally:
                eco.record_l40s(time.monotonic() - t0)

        raw_reply = "".join(raw_reply_parts).strip()
        parsed = parse_generated_item_json(raw_reply)
        if not parsed:
            return JSONResponse(
                {"ok": False, "detail": "O modelo não retornou JSON válido.", "raw_preview": raw_reply[:500]},
                status_code=422,
            )
        audit = validate_inep_item_quality(parsed)
        est_b = float(parsed.get("estimated_param_b") if parsed.get("estimated_param_b") is not None else (body.target_b or 0.15))
        item_id = f"enem-ai-{ar.lower()}-h{body.co_habilidade:02d}-{int(time.time() * 1000)}"
        corr = str(parsed.get("correct_alternative") or "").strip().upper()
        alts_norm = [
            {
                "letter": str(a.get("letter") or "").strip().upper(),
                "text": str(a.get("text") or "").strip(),
                "file": "",
                "is_correct": str(a.get("letter") or "").strip().upper() == corr,
            }
            for a in (parsed.get("alternatives") or [])[:5]
        ]
        db_row = {
            "id": item_id,
            "year": 2025,
            "question_index": 900 + (int(time.time()) % 9000),
            "area": ar,
            "discipline": ENEM_AREAS[ar]["name"],
            "language": "",
            "caderno_cor": "IA-PREDITIVO",
            "title": str(parsed.get("title") or f"Item Inédito {ar} H{body.co_habilidade}")[:180],
            "context": str(parsed.get("context") or "").strip(),
            "alternatives_intro": str(parsed.get("alternatives_intro") or "").strip(),
            "alternatives": alts_norm,
            "correct_alternative": corr if corr in ("A", "B", "C", "D", "E") else "",
            "is_canceled": False,
            "files": [],
            "image_descriptions": [],
            "co_habilidade": body.co_habilidade,
            "param_a": 1.75,
            "param_b": round(est_b, 3),
            "param_c": 0.20,
            "difficulty_band": classify_difficulty_band(est_b),
            "distractor_rationales": {
                **(parsed.get("distractor_rationales") or {}),
                "_resolution": str(parsed.get("resolution_steps") or ""),
                "_predicted_trend_reason": str(parsed.get("predicted_trend_reason") or ""),
            },
            "is_ai_generated": True,
            "anchor_question_ids": [a["id"] for a in anchors],
            "source": "ai-reverse-engineered/gemma-4-31b-heretic",
        }
        saved = False
        if body.save_to_bank and audit["passed"] and db.configured:
            saved = await db.upsert_enem_question(db_row)
        return JSONResponse({
            "ok": True,
            "saved": saved,
            "audit": audit,
            "skill": describe_skill(ar, body.co_habilidade),
            "anchor_ids": [a["id"] for a in anchors],
            "item": db_row,
        })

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
    async def proxy_models(request: Request) -> Any:
        pool_cfg = _resolve_pool(request)
        if pool_cfg.active:
            return JSONResponse({
                "object": "list",
                "data": [{"id": pool_cfg.model, "object": "model", "owned_by": pool_cfg.provider}],
            })
        target_base = await _resolve_upstream_url()
        if not target_base:
            return JSONResponse({"error": "GPU desligada ou sem URL configurada."}, status_code=503)
        async with httpx.AsyncClient(timeout=30.0) as client:
            resp = await client.get(f"{target_base}/v1/models")
            return JSONResponse(resp.json(), status_code=resp.status_code)

    @app.post("/v1/chat/completions")
    async def proxy_openai_chat(request: Request) -> Any:
        body = await request.json()
        pool_cfg = _resolve_pool(request, body)
        if pool_cfg.active:
            payload = {k: v for k, v in body.items() if k not in ("api_provider", "api_key", "api_base", "api_model")}
            payload.setdefault("model", pool_cfg.model)
            headers = {
                "Authorization": f"Bearer {pool_cfg.api_key}",
                "Content-Type": "application/json",
            }
            if payload.get("stream", False):
                async def _relay_pool() -> AsyncIterator[bytes]:
                    try:
                        async with httpx.AsyncClient(timeout=120.0) as client:
                            async with client.stream(
                                "POST", f"{pool_cfg.api_base}/chat/completions", headers=headers, json=payload
                            ) as resp:
                                resp.raise_for_status()
                                async for chunk in resp.aiter_bytes():
                                    if chunk:
                                        yield chunk
                    finally:
                        pool.turns_served += 1

                return StreamingResponse(_relay_pool(), media_type="text/event-stream")
            async with httpx.AsyncClient(timeout=120.0) as client:
                resp = await client.post(f"{pool_cfg.api_base}/chat/completions", headers=headers, json=payload)
                pool.turns_served += 1
                return JSONResponse(resp.json(), status_code=resp.status_code)

        target_base = await _resolve_upstream_url()
        if not target_base:
            return JSONResponse({"error": "GPU desligada ou sem URL configurada."}, status_code=503)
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
        body = await request.json()
        pool_cfg = _resolve_pool(request, body)
        if pool_cfg.active:
            try:
                raw_b64 = str(body.get("audio_b64") or "").strip()
                pcm = base64.b64decode(raw_b64) if raw_b64 else b""
                sr = int(body.get("sample_rate") or 16_000)
                txt = await transcribe_instant_pool_pcm16(
                    pool_cfg, pcm, sample_rate=sr, raise_on_error=True
                )
                return JSONResponse({"text": txt, "engine": f"{pool_cfg.provider}-whisper"})
            except Exception as exc:
                return JSONResponse({"text": "", "detail": f"Falha STT Instant Pool: {exc}"}, status_code=502)
        target_base = await _resolve_upstream_url()
        if not target_base:
            return JSONResponse({"text": "", "detail": "GPU desligada."}, status_code=503)
        t0 = time.monotonic()
        async with httpx.AsyncClient(timeout=120.0) as client:
            resp = await client.post(f"{target_base}/transcribe", json=body)
            eco.record_l40s(time.monotonic() - t0)
            return JSONResponse(resp.json(), status_code=resp.status_code)

    @app.post("/synthesize")
    async def proxy_synthesize(request: Request) -> Any:
        body = await request.json()
        pool_cfg = _resolve_pool(request, body)
        force_cpu_tts = (
            pool_cfg.active
            or str(body.get("tts_mode") or "").strip().lower() == "cpu"
            or (request.headers.get("x-tts-mode") or "").strip().lower() == "cpu"
        )
        if force_cpu_tts:
            try:
                if pool_cfg.active:
                    pcm = await synthesize_instant_pool_pcm24k(
                        pool_cfg,
                        str(body.get("text") or ""),
                        voice=str(body.get("voice") or "fem"),
                        instructions=str(body.get("instructions") or ""),
                    )
                else:
                    pcm = await synthesize_cpu_edge_tts_pcm24k(
                        str(body.get("text") or ""),
                        voice=str(body.get("voice") or "fem"),
                    )
                return StreamingResponse(iter([pcm]), media_type="application/octet-stream")
            except Exception as exc:
                return JSONResponse({"detail": f"Falha na síntese de voz na nuvem: {exc}"}, status_code=502)

        target_base = await _resolve_upstream_url()
        if not target_base:
            return JSONResponse({"detail": "GPU desligada."}, status_code=503)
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
        body = await request.json()
        pool_cfg = _resolve_pool(request, body)
        target_base = "" if pool_cfg.active else await _resolve_upstream_url()
        if not pool_cfg.active and not target_base:
            status_info = await ctrl.check_status()
            return JSONResponse(
                {"detail": status_info.get("reason") or "GPU desligada ou aguardando URL na nuvem. Toque em 'Ligar GPU'."},
                status_code=503,
            )
        conv_id = str(body.get("conversation_id") or "default")
        user_id = str(body.get("user_id") or "default")
        track = str(body.get("track") or "general").strip().lower()
        kc_id = body.get("kc_id")
        use_chandra = bool(body.get("use_chandra_ocr", False)) and not pool_cfg.active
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
            if pool_cfg.active:
                try:
                    async for ev in stream_instant_pool_chat(pool_cfg, body, voice_mode=False):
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
                return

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

    async def _run_instant_pool_live_ws(ws_client: WebSocket, pool_cfg: PoolConfig, conv_id: str, user_id: str) -> None:
        """Sessão Live completa (voz + câmera + barge-in 0ms + TTS streaming) 100% no Instant Pool ($0 Modal)."""
        import re as _re

        clause_re = _re.compile(r"([.!?;:\n]+)\s*")
        voice = "fem"
        thinking = False
        track = "general"
        memory_context = ""
        latest_image_b64 = ""
        history: List[Dict[str, str]] = []
        turn_seq = 0
        active_turn_id = 0
        active_task: Optional[asyncio.Task[Any]] = None
        last_real_activity = time.monotonic()
        idle_limit_s = float(os.environ.get("LIVE_IDLE_SLEEP_SECONDS", "25"))

        # VAD leve em CPU (RMS 16 kHz PCM16) para detectar fim de fala sem acordar GPU
        speech_buf = bytearray()
        in_speech = False
        silence_samples = 0
        speech_samples = 0
        ws_lock = asyncio.Lock()

        async def _send(payload: Dict[str, Any]) -> None:
            async with ws_lock:
                await ws_client.send_text(json.dumps(payload, ensure_ascii=False))

        async def _cancel_active_turn(*, notify_interrupted: bool) -> None:
            nonlocal active_task, active_turn_id
            prev_tid = active_turn_id
            if active_task is not None and not active_task.done():
                active_task.cancel()
                with suppress(asyncio.CancelledError, Exception):
                    await active_task
            active_task = None
            if notify_interrupted and prev_tid > 0:
                with suppress(Exception):
                    await _send({"type": "interrupted", "turn_id": prev_tid})

        async def _speak_clause(tid: int, clause: str, v: str) -> None:
            pcm = await synthesize_instant_pool_pcm24k(pool_cfg, clause, voice=v)
            if not pcm:
                return
            # Envia em fatias de ~0,4s (19200 bytes @ 24kHz PCM16) para barge-in imediato
            step = 19_200
            for off in range(0, len(pcm), step):
                chunk_b64 = base64.b64encode(pcm[off : off + step]).decode("ascii")
                await _send({"type": "audio_chunk", "turn_id": tid, "data": chunk_b64})

        async def _execute_turn(
            tid: int,
            user_text: str,
            *,
            image_b64: str,
            speak: bool,
            v: str,
            use_thinking: bool,
        ) -> None:
            nonlocal last_real_activity
            last_real_activity = time.monotonic()
            await _send({"type": "turn_started", "turn_id": tid})
            await _send({"type": "user_subtitle", "turn_id": tid, "text": user_text})
            await _send({"type": "user_transcript", "turn_id": tid, "text": user_text})
            history.append({"role": "user", "content": user_text})
            req_body: Dict[str, Any] = {
                "messages": list(history[-12:]),
                "thinking": use_thinking,
                "track": track,
                "memory_context": memory_context,
                "image_b64": image_b64,
            }
            think_acc = ""
            reply_acc = ""
            tts_buf = ""
            tts_queue: asyncio.Queue[Optional[str]] = asyncio.Queue()

            async def _tts_worker() -> None:
                while True:
                    item = await tts_queue.get()
                    if item is None:
                        break
                    with suppress(Exception):
                        await _speak_clause(tid, item, v)

            tts_task = asyncio.create_task(_tts_worker()) if speak else None
            try:
                async for ev in stream_instant_pool_chat(pool_cfg, req_body, voice_mode=True):
                    et = ev.get("type")
                    if et == "thinking":
                        t_delta = str(ev.get("delta") or "")
                        think_acc += t_delta
                        await _send({"type": "model_thinking", "turn_id": tid, "text": think_acc, "delta": t_delta})
                    elif et == "content":
                        delta = str(ev.get("delta") or "")
                        reply_acc += delta
                        await _send({"type": "model_subtitle", "turn_id": tid, "text": reply_acc})
                        await _send({"type": "model_delta", "turn_id": tid, "delta": delta})
                        if speak:
                            tts_buf += delta
                            while True:
                                cut = -1
                                for m in clause_re.finditer(tts_buf):
                                    cand = tts_buf[: m.end()].strip()
                                    if len(cand) >= 20 or "\n" in m.group(1):
                                        cut = m.end()
                                        break
                                if cut < 0:
                                    break
                                seg = tts_buf[:cut].strip()
                                if seg:
                                    await tts_queue.put(seg)
                                tts_buf = tts_buf[cut:]
                    elif et == "highlights":
                        await _send({"type": "visual_highlights", "turn_id": tid, "items": ev.get("items") or []})

                if speak:
                    tail = tts_buf.strip()
                    if tail:
                        await tts_queue.put(tail)
                    await tts_queue.put(None)
                    if tts_task is not None:
                        await tts_task
                        tts_task = None

                full_reply = reply_acc.strip()
                history.append({"role": "assistant", "content": full_reply})
                pool.turns_served += 1
                last_real_activity = time.monotonic()
                await _send({
                    "type": "turn_complete",
                    "turn_id": tid,
                    "user_text": user_text,
                    "reply": full_reply,
                    "thinking": think_acc.strip(),
                })
                if db.configured:
                    with suppress(Exception):
                        await db.persist_turn(
                            conversation_id=conv_id,
                            user_text=user_text,
                            assistant_reply=full_reply,
                            thinking_text=think_acc.strip(),
                            source="voice",
                        )
            except asyncio.CancelledError:
                if tts_task is not None and not tts_task.done():
                    tts_task.cancel()
                    with suppress(asyncio.CancelledError, Exception):
                        await tts_task
                raise
            except Exception as exc:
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
                remaining = idle_limit_s - (time.monotonic() - last_real_activity)
                if remaining <= 0 and (active_task is None or active_task.done()):
                    await _send({
                        "type": "live_stopped",
                        "reason": "idle_timeout_25s",
                        "message": "Modo ao vivo pausado por silêncio ($0,00) — toque em Reconectar.",
                    })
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
                    last_real_activity = time.monotonic()
                    await _send({
                        "type": "ready",
                        "mode": "instant-pool",
                        "provider": f"instant-pool-{pool_cfg.provider}",
                        "brain": pool_cfg.model,
                        "mouth": "gpt-4o-mini-tts-expressive" if pool_cfg.provider == "nanogpt" else "edge-tts-pt-br-neural",
                    })
                elif mt == "ping":
                    await _send({"type": "pong"})
                elif mt in ("start", "start_live"):
                    last_real_activity = time.monotonic()
                    voice = str(msg.get("voice") or voice)
                    thinking = bool(msg.get("thinking", thinking))
                    track = str(msg.get("track") or track)
                    if track in ("enem", "concurso"):
                        await _ensure_hydrated(user_id)
                        memory_context = engine.build_jit_memory_context(
                            track=track,
                            user_id=user_id,
                            active_kc_id=msg.get("kc_id"),
                        )
                    await _send({"type": "live_started"})
                elif mt == "config_update":
                    voice = str(msg.get("voice") or voice)
                    if "thinking" in msg:
                        thinking = bool(msg.get("thinking"))
                    if msg.get("track"):
                        track = str(msg["track"])
                elif mt == "barge_in":
                    last_real_activity = time.monotonic()
                    await _cancel_active_turn(notify_interrupted=True)
                elif mt == "stop":
                    await _cancel_active_turn(notify_interrupted=False)
                    await _send({"type": "live_stopped", "reason": "stopped_by_client"})
                    break
                elif mt == "image_frame" and msg.get("data"):
                    latest_image_b64 = str(msg["data"])
                    if msg.get("proactive"):
                        last_real_activity = time.monotonic()
                        await _cancel_active_turn(notify_interrupted=False)
                        prompt = str(msg.get("prompt") or "O que você vê aqui?").strip()
                        _launch_turn(prompt, image_b64=latest_image_b64, speak=True)
                elif mt in ("user_transcript", "text_turn", "user_text", "chat"):
                    user_text = str(msg.get("text") or "").strip()
                    if not user_text:
                        continue
                    last_real_activity = time.monotonic()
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
                        last_real_activity = time.monotonic()
                        await _send({"type": "status", "text": "Transcrevendo..."})
                        heard = await transcribe_instant_pool_pcm16(pool_cfg, captured, sample_rate=sr)
                        if heard:
                            await _cancel_active_turn(notify_interrupted=False)
                            _launch_turn(
                                heard,
                                image_b64=latest_image_b64,
                                speak=True,
                                v=str(msg.get("voice") or voice),
                                use_thinking=(str(msg.get("mode") or "") == "thinking") if "mode" in msg else thinking,
                            )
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
                        last_real_activity = time.monotonic()
                        in_speech = True
                        silence_samples = 0
                        speech_samples += n_samp
                        if len(speech_buf) < 16_000 * 2 * 18:
                            speech_buf.extend(chunk)
                    elif in_speech:
                        speech_buf.extend(chunk)
                        silence_samples += n_samp
                        # ~650 ms de silêncio após fala válida (>= 320 ms) -> dispara transcrição e resposta!
                        if silence_samples >= 10_400:
                            captured = bytes(speech_buf)
                            was_valid = speech_samples >= 5_120
                            speech_buf.clear()
                            in_speech = False
                            silence_samples = 0
                            speech_samples = 0
                            if was_valid:
                                await _send({"type": "status", "text": "Transcrevendo..."})
                                heard = await transcribe_instant_pool_pcm16(pool_cfg, captured, sample_rate=16_000)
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

    async def _relay_voice_ws(ws_client: WebSocket, upstream_path: str) -> None:
        await ws_client.accept()
        conv_id = ws_client.query_params.get("conversation_id") or "voice-default"
        user_id = ws_client.query_params.get("user_id") or "default"
        ws_pool_cfg = pool.resolve(
            req_provider=(ws_client.headers.get("x-llm-provider") or ws_client.query_params.get("provider") or None),
            req_base=(ws_client.headers.get("x-llm-api-base") or None),
            req_key=(ws_client.headers.get("x-llm-api-key") or None),
            req_model=(ws_client.headers.get("x-llm-model") or ws_client.query_params.get("model") or None),
        )
        if ws_pool_cfg.active and upstream_ws_factory is None:
            await _run_instant_pool_live_ws(ws_client, ws_pool_cfg.for_live(), conv_id, user_id)
            return
        target_base = await _resolve_live_upstream_url()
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
