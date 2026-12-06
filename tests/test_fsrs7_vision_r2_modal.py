"""Testes unitários e de integração: FSRS-7 (fsrs-rs v7.0.0), BKT/Graph-KT, Vision, R2 e Modal Eco."""

from __future__ import annotations

import asyncio
import base64
import io
import json
import math
import os
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

import httpx
import pytest
from fastapi.testclient import TestClient

ROOT = Path(__file__).resolve().parent.parent
BACKEND_DIR = ROOT / "backend"
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

from chatbot_server import ChatbotBackend, ChatbotLiveSession, create_app  # noqa: E402
from fsrs7_engine import (  # noqa: E402
    DEFAULT_KC_CATALOG,
    FSRS7_DEFAULT_PARAMETERS,
    FSRS7_PARAM_LEN,
    Fsrs7MemoryState,
    Fsrs7Scheduler,
    PedagogicalEngine,
    bkt_update,
    build_stanford_tutor_prompt,
    clip_fsrs7_parameters,
    format_interval_pt,
    validate_dag_acyclic,
)
from kaggle_controller import KaggleGpuController  # noqa: E402
from r2_storage import CloudflareR2Storage  # noqa: E402
from render_proxy import create_render_app  # noqa: E402
from supabase_store import SupabaseStore  # noqa: E402
from vision_preprocess import (  # noqa: E402
    compute_frame_signature,
    enhance_notebook_image,
    extract_visual_highlights,
    frame_diff_ratio,
    strip_partial_boxes_tag,
)


def _tiny_jpeg(color=(240, 240, 240)) -> bytes:
    try:
        from PIL import Image

        im = Image.new("RGB", (64, 64), color)
        buf = io.BytesIO()
        im.save(buf, format="JPEG", quality=85)
        return buf.getvalue()
    except ImportError:
        return b"\xff\xd8\xff\xe0" + bytes(color) * 20 + b"\xff\xd9"


def test_fsrs7_official_v7_invariants():
    assert len(FSRS7_DEFAULT_PARAMETERS) == FSRS7_PARAM_LEN == 34

    # Paridade com `inference_v7.rs`: retrievability não depende de w[20]
    state = Fsrs7MemoryState(stability=12.0, stability_fast=9.6, difficulty=5.0)
    pa = list(FSRS7_DEFAULT_PARAMETERS)
    pb = list(FSRS7_DEFAULT_PARAMETERS)
    pa[20] = 0.001
    pb[20] = 5.0
    assert abs(Fsrs7Scheduler(pa).retrievability(state, 10.0) - Fsrs7Scheduler(pb).retrievability(state, 10.0)) < 1e-7

    # Clamping oficial (`w26 >= max(w25, 0.5)` e NaN-safe)
    bad = list(FSRS7_DEFAULT_PARAMETERS)
    bad[0] = math.nan
    bad[25] = 0.72
    bad[26] = 0.60
    clipped = clip_fsrs7_parameters(bad)
    assert all(math.isfinite(x) for x in clipped)
    assert clipped[26] == pytest.approx(0.72)

    # Intervalos fracionários batem a retenção-alvo com precisão <= 1e-3
    sched = Fsrs7Scheduler()
    s0 = sched.init_state(3)  # Good
    assert s0.stability_fast == pytest.approx(0.8 * s0.stability)
    for target in (0.80, 0.90, 0.95):
        iv = sched.next_interval(s0, desired_retention=target)
        assert iv > 0.0
        assert abs(sched.retrievability(s0, iv) - target) <= 1e-3

    # Lapso (rating=1) reduz S_fast <= 0.8 * S_long e aumenta dificuldade
    after_ok, _ = sched.next_state(s0, 3.5, 3)
    assert after_ok.stability > s0.stability
    after_fail, _ = sched.next_state(after_ok, 10.0, 1)
    assert after_fail.stability_fast <= after_fail.stability * 0.8 + 1e-6
    assert after_fail.difficulty > after_ok.difficulty

    # Formatação PT-BR fracionária
    assert "min" in format_interval_pt(15 / 1440)
    assert "h" in format_interval_pt(6 / 24)
    assert "d" in format_interval_pt(4.5)


def test_bkt_graph_kt_dag_lock_and_strict_interleaving():
    assert validate_dag_acyclic(DEFAULT_KC_CATALOG)
    eng = PedagogicalEngine(mastery_threshold=0.80)
    now = datetime(2026, 12, 6, 12, 0, tzinfo=timezone.utc)

    # `enem_mat_porcentagem` começa bloqueado por `enem_mat_razao`
    dash0 = eng.dashboard(track="enem", now=now)
    by_id = {x["kc_id"]: x for x in dash0["items"]}
    assert by_id["enem_mat_razao"]["unlocked"] is True
    assert by_id["enem_mat_porcentagem"]["unlocked"] is False
    assert "enem_mat_razao" in by_id["enem_mat_porcentagem"]["blocking_prerequisites"]

    # Domina `enem_mat_razao` com revisões positivas -> desbloqueia `enem_mat_porcentagem`
    t = now
    for _ in range(4):
        res = eng.review(kc_id="enem_mat_razao", rating=4, now=t)
        t += timedelta(hours=6)
        # Intercalação estrita: próximo recomendado NÃO pode repetir o KC recém-revisado
        assert res["next_recommendation"]["kc_id"] != "enem_mat_razao"
        assert res["next_recommendation"]["strict_interleaving_applied"] is True

    dash1 = eng.dashboard(track="enem", now=t)
    by_id1 = {x["kc_id"]: x for x in dash1["items"]}
    assert by_id1["enem_mat_razao"]["mastery_prob"] >= 0.80
    assert by_id1["enem_mat_porcentagem"]["unlocked"] is True

    # Propagação Graph-KT em erro no filho rebaixa levemente o pai
    parent_before = by_id1["enem_mat_razao"]["mastery_prob"]
    fail_res = eng.review(kc_id="enem_mat_porcentagem", rating=1, now=t)
    if parent_before < 0.92:
        assert fail_res["propagated_parents"][0]["mastery_after"] < parent_before

    # BKT monotônico básico
    assert bkt_update(0.4, 4) > bkt_update(0.4, 3) > bkt_update(0.4, 1)

    # Custom KC válido vs tentativa de ciclo
    eng.add_custom_kc(
        user_id="default",
        kc_id="enem_mat_logaritmos",
        track="enem",
        area="Matemática",
        title="Logaritmos",
        prerequisites=("enem_mat_funcoes_1g",),
    )
    assert "enem_mat_logaritmos" in eng.ensure_user("default")


def test_stanford_prompt_and_visual_highlights_parser():
    p_gen = build_stanford_tutor_prompt(track="general")
    assert "Heretic" in p_gen
    assert "ENEM" not in p_gen

    p_enem = build_stanford_tutor_prompt(
        track="enem",
        voice_mode=True,
        has_vision=True,
        ocr_text="O brasil tem esseção na regra.",
        ocr_engine="datalab-to/chandra-ocr-2",
    )
    assert "Feynman" in p_enem
    assert "INEP" in p_enem
    assert "esseção" in p_enem
    assert "<boxes>" in p_enem

    raw = 'Opa, olha a linha 4! <boxes>[{"box":[120,40,210,880],"status":"error","label":"coesão L4"},{"box":[50,50,52,52],"status":"ok","label":"muito pequeno"}]</boxes>'
    clean, boxes = extract_visual_highlights(raw)
    assert clean == "Opa, olha a linha 4!"
    assert len(boxes) == 1
    assert boxes[0] == {"box": [120, 40, 210, 880], "status": "error", "label": "coesão L4"}

    # Streaming parcial nunca vaza JSON de `<boxes>` para o TTS
    assert strip_partial_boxes_tag('Quase lá! <boxes>[{"box":[100,') == "Quase lá! "

    img_a = _tiny_jpeg((240, 240, 240))
    img_b = _tiny_jpeg((30, 30, 30))
    enh, meta = enhance_notebook_image(img_a, remove_shadow=True)
    assert len(enh) > 0
    assert "engine" in meta
    sa = compute_frame_signature(img_a)
    sb = compute_frame_signature(img_b)
    if sa and sb:
        assert frame_diff_ratio(sa, sa) == 0.0
        assert frame_diff_ratio(sa, sb) > 0.5


def test_cloudflare_r2_ephemeral_guard_and_lifecycle():
    r2_off = CloudflareR2Storage(account_id="", access_key_id="", secret_access_key="")
    st = r2_off.status_dict()
    assert st["configured"] is False
    assert "R2_ACCOUNT_ID" in st["missing_env_vars"]

    # Frames efêmeros de câmera ao vivo são bloqueados ANTES de qualquer upload
    skip = r2_off.upload_bytes(b"frame", ephemeral_live_frame=True)
    assert skip["stored"] is False
    assert skip["reason"] == "ephemeral_live_frame_skipped"

    calls = []

    class _FakeS3:
        def put_object(self, **kw):
            calls.append(("put_object", kw))

        def generate_presigned_url(self, op, Params=None, ExpiresIn=3600):
            return f"https://signed.r2.test/{Params['Key']}"

        def put_bucket_lifecycle_configuration(self, **kw):
            calls.append(("lifecycle", kw))

    r2 = CloudflareR2Storage(
        account_id="acc123",
        access_key_id="key",
        secret_access_key="sec",
        bucket="chatbot-media",
    )
    r2._client = _FakeS3()
    up = r2.upload_bytes(b"redacao-jpeg", kind="essays", content_type="image/jpeg")
    assert up["stored"] is True
    assert up["key"].startswith("essays/default/")
    assert up["url"].startswith("https://signed.r2.test/essays/")

    lc = r2.ensure_lifecycle_policy(tmp_days=1, snapshot_days=7)
    assert lc["ok"] is True
    assert lc["rules"] == 3
    assert any(c[0] == "lifecycle" for c in calls)


def test_render_proxy_modal_eco_never_wakes_gpu_on_passive_status(tmp_path, monkeypatch):
    monkeypatch.delenv("KAGGLE_LLM_URL", raising=False)
    monkeypatch.setenv("MODAL_WEB_URL", "https://demo--chatbot-heretic-chatbotservice-web.us-east.modal.run")
    monkeypatch.setenv("MODAL_OCR_URL", "https://demo--chatbot-heretic-chandraocrservice-web.us-east.modal.run")

    http_calls = []

    class _FakeStreamResp:
        status_code = 200

        async def __aenter__(self):
            return self

        async def __aexit__(self, *a):
            return False

        def raise_for_status(self):
            return None

        async def aiter_lines(self):
            yield 'data: {"type":"content","delta":"Revise a regra de coesão!"}'
            yield 'data: {"type":"highlights","items":[{"box":[100,50,200,900],"status":"error","label":"coesão"}]}'
            yield 'data: {"type":"done"}'

    class _FakeClient:
        def __init__(self, *a, **kw):
            pass

        async def __aenter__(self):
            return self

        async def __aexit__(self, *a):
            return False

        async def get(self, url, **kw):
            http_calls.append(("GET", url))
            return httpx.Response(200, json={"status": "ok"})

        async def post(self, url, **kw):
            http_calls.append(("POST", url, kw.get("json")))
            if url.endswith("/ocr"):
                return httpx.Response(200, json={"text": "O gemini live na vdd e fotos", "engine": "datalab-to/chandra-ocr-2", "elapsed_ms": 420})
            return httpx.Response(200, json={"ok": True})

        def stream(self, method, url, **kw):
            http_calls.append((method, url, kw.get("json")))
            return _FakeStreamResp()

    monkeypatch.setattr("render_proxy.httpx.AsyncClient", _FakeClient)

    ctrl = KaggleGpuController(project_root=tmp_path)
    app = create_render_app(
        controller=ctrl,
        store=SupabaseStore(supabase_url="", supabase_key=""),
        r2=CloudflareR2Storage(account_id="", access_key_id="", secret_access_key=""),
    )
    client = TestClient(app)

    # 1. Status passivo ($0 GPU!) NÃO dispara GET na Modal
    st = client.get("/gpu/status").json()
    assert st["provider"] == "modal-l40s"
    assert st["state"] == "standby"
    assert st["active"] is True
    assert st["warm"] is False
    assert st["economy"]["savings_pct"] >= 99.0
    assert http_calls == [], f"Status passivo não pode acordar GPU Modal! Chamadas: {http_calls}"

    # 2. FSRS-7 funciona 100% em CPU sem tocar na GPU
    dash = client.get("/fsrs/dashboard?track=enem").json()
    assert dash["summary"]["total_kcs"] == 18
    rev = client.post("/fsrs/review", json={"kc_id": "enem_mat_razao", "rating": 3}).json()
    assert rev["kc"]["reps"] == 1
    assert rev["next_recommendation"]["kc_id"] != "enem_mat_razao"
    assert http_calls == []

    # 3. OCR especialista Chandra OCR 2 na L4
    b64_img = base64.b64encode(_tiny_jpeg()).decode("ascii")
    ocr = client.post("/ocr/handwriting", json={"image_b64": b64_img}).json()
    assert ocr["ok"] is True
    assert "gemini live" in ocr["text"]

    # 4. Chat SSE com trilha ENEM + Chandra OCR 2 injeta memória JIT e texto literal
    with client.stream(
        "POST",
        "/chat/stream",
        json={
            "messages": [{"role": "user", "content": "Analise minha redação"}],
            "track": "enem",
            "kc_id": "enem_red_c4_coesao",
            "image_b64": b64_img,
            "use_chandra_ocr": True,
        },
    ) as resp:
        assert resp.status_code == 200
        events = [json.loads(l[6:]) for l in resp.iter_lines() if l.startswith("data: ")]
    assert any(e["type"] == "ocr" for e in events)
    assert any(e["type"] == "highlights" for e in events)
    chat_call = [c for c in http_calls if c[0] == "POST" and c[1].endswith("/chat/stream")][-1]
    assert "FSRS-7" in chat_call[2]["memory_context"]
    assert "gemini live" in chat_call[2]["ocr_text"]

    # 5. Cloudflare R2 status & bloqueio de frame efêmero
    assert client.get("/storage/status").json()["provider"] == "cloudflare-r2"
    up = client.post("/media/upload", json={"data_b64": b64_img, "ephemeral_live_frame": True}).json()
    assert up["stored"] is False
    assert up["reason"] == "ephemeral_live_frame_skipped"


@pytest.mark.asyncio
async def test_live_session_emits_visual_highlights_and_hides_boxes_from_tts():
    spoken = []

    class _BoxesBackend(ChatbotBackend):
        async def stream_llm_events(self, messages, thinking=False, temperature=0.85, max_tokens=1024):
            yield ("content", 'Olha o erro ali. <boxes>[{"box":[200,100,320,800],"status":"error","label":"sinal -"}]</boxes>')

        async def stream_tts_pcm16_24k(self, text_clause: str, voice: str = "fem"):
            spoken.append(text_clause)
            yield b"\x01\x00" * 8

    events = []
    sess = ChatbotLiveSession(lambda p: asyncio.sleep(0, result=events.append(p)), _BoxesBackend(), concurrent_turns=True)
    await sess.handle_message(json.dumps({"type": "auth"}))
    await sess.handle_message(json.dumps({"type": "start_live", "track": "enem", "voice": "fem"}))
    await sess.handle_message(json.dumps({"type": "user_transcript", "text": "O que está errado?", "speak": True}))
    await asyncio.sleep(0.08)

    assert all("<boxes" not in s and "box" not in s for s in spoken)
    hl = [e for e in events if e.get("type") == "visual_highlights"]
    assert len(hl) == 1
    assert hl[0]["items"][0]["status"] == "error"
    await sess.handle_message(json.dumps({"type": "stop"}))
