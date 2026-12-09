"""Testes unitários do motor Instant Pool (< 1s · $0 parado) + Edge-TTS CPU."""

from __future__ import annotations

import os
import sys
from pathlib import Path
from typing import Any, AsyncIterator, Dict

import pytest
from fastapi.testclient import TestClient

ROOT = Path(__file__).resolve().parents[1]
BACKEND = ROOT / "backend"
for p in (str(ROOT), str(BACKEND)):
    if p not in sys.path:
        sys.path.insert(0, p)

import instant_pool  # noqa: E402
import render_proxy  # noqa: E402


def test_presets_and_secret_redaction(monkeypatch: pytest.MonkeyPatch) -> None:
    for k in ("LLM_PROVIDER", "LLM_API_KEY", "LLM_API_BASE", "LLM_MODEL", "CHUTES_API_KEY", "NVIDIA_API_KEY", "GEMINI_API_KEY", "OPENROUTER_API_KEY", "NANOGPT_API_KEY"):
        monkeypatch.delenv(k, raising=False)

    mgr = instant_pool.InstantPoolManager()
    assert not mgr.resolve().active

    monkeypatch.setenv("CHUTES_API_KEY", "sk-chutes-secret-123")
    cfg = mgr.resolve()
    assert cfg.active
    assert cfg.provider == "chutes"
    assert cfg.api_base == "https://llm.chutes.ai/v1"
    assert cfg.model == "dealignai/DeepSeek-V4.1-Flash-1017-UNCENSORED-TEE"
    pub = cfg.public_dict()
    assert pub["api_key_configured"] is True
    assert "sk-chutes-secret-123" not in str(pub)

    # Override per-request para NVIDIA NIM grátis ($0)
    cfg_nv = mgr.resolve(req_provider="nvidia", req_key="nvapi-free-xyz")
    assert cfg_nv.active
    assert cfg_nv.provider == "nvidia"
    assert cfg_nv.api_base == "https://integrate.api.nvidia.com/v1"
    assert cfg_nv.model == "google/gemma-4-31b"

    # Override explícito para Modal desliga o pool naquela requisição
    cfg_modal = mgr.resolve(req_provider="modal")
    assert not cfg_modal.active

    # Split Chat 31B MTP + Live 26B-A4B (2 chutes customizados HauhauCS)
    monkeypatch.setenv("LLM_API_BASE", "https://jonataskettle19-gemma4-31b-uncensored-mtp.chutes.ai/v1")
    monkeypatch.setenv("LLM_MODEL", "HauhauCS/Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-MTP")
    monkeypatch.setenv("LLM_LIVE_API_BASE", "https://jonataskettle19-gemma4-26b-a4b-uncensored-live.chutes.ai/v1")
    monkeypatch.setenv("LLM_LIVE_MODEL", "HauhauCS/Gemma4-26B-A4B-Uncensored-HauhauCS-Balanced")
    cfg_split = mgr.resolve()
    assert cfg_split.model == "HauhauCS/Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-MTP"
    live_cfg = cfg_split.for_live()
    assert live_cfg.api_base == "https://jonataskettle19-gemma4-26b-a4b-uncensored-live.chutes.ai/v1"
    assert live_cfg.model == "HauhauCS/Gemma4-26B-A4B-Uncensored-HauhauCS-Balanced"


def test_render_proxy_instant_pool_routes(monkeypatch: pytest.MonkeyPatch) -> None:
    for k in ("LLM_PROVIDER", "LLM_API_KEY", "CHUTES_API_KEY", "NVIDIA_API_KEY", "GEMINI_API_KEY", "OPENROUTER_API_KEY", "NANOGPT_API_KEY"):
        monkeypatch.delenv(k, raising=False)
    monkeypatch.setenv("MODAL_WEB_URL", "https://fake-modal.modal.run")

    async def _fake_stream(cfg: instant_pool.PoolConfig, body: Dict[str, Any], *, voice_mode: bool = False) -> AsyncIterator[Dict[str, Any]]:
        yield {"type": "thinking", "delta": "Verificando..."}
        yield {"type": "content", "delta": f"Oi instantâneo via {cfg.provider}!"}
        yield {"type": "done"}

    async def _fake_tts(cfg: instant_pool.PoolConfig, text: str, *, voice: str = "fem", instructions: str = "") -> bytes:
        assert text.strip()
        return b"\x01\x00" * 480

    monkeypatch.setattr(render_proxy, "stream_instant_pool_chat", _fake_stream)
    monkeypatch.setattr(render_proxy, "synthesize_instant_pool_pcm24k", _fake_tts)

    app = render_proxy.create_render_app()
    client = TestClient(app)

    # 1. Presets públicos disponíveis
    rp = client.get("/pool/presets")
    assert rp.status_code == 200
    ids = {p["id"] for p in rp.json()["presets"]}
    assert {"chutes", "nvidia", "gemini", "openrouter", "nanogpt"}.issubset(ids)

    # 2. Configura via headers per-request (sobrevive a restart do Render!)
    hdrs = {"X-LLM-Provider": "chutes", "X-LLM-Api-Key": "sk-test-secret"}
    st = client.get("/gpu/status?passive=1", headers=hdrs)
    assert st.status_code == 200
    data = st.json()
    assert data["provider"] == "instant-pool-chutes"
    assert data["active"] is True
    assert data["warm"] is True
    assert data["economy"]["savings_pct"] == 100.0
    assert data["economy"]["estimated_cost_usd"] == 0.0
    assert "sk-test-secret" not in st.text

    # 3. Chat SSE direto pelo Instant Pool sem tocar na Modal
    resp = client.post(
        "/chat/stream",
        headers=hdrs,
        json={"messages": [{"role": "user", "content": "oi"}], "thinking": True},
    )
    assert resp.status_code == 200
    assert "Oi instantâneo via chutes!" in resp.text
    assert "Verificando..." in resp.text

    # 4. Síntese de voz 100% CPU ($0 GPU)
    syn = client.post("/synthesize", headers=hdrs, json={"text": "Olá Brasil!", "voice": "fem"})
    assert syn.status_code == 200
    assert len(syn.content) == 960


def test_instant_pool_live_websocket_full_protocol(monkeypatch: pytest.MonkeyPatch) -> None:
    import base64
    import json
    import struct

    for k in ("LLM_PROVIDER", "LLM_API_KEY", "CHUTES_API_KEY", "NVIDIA_API_KEY", "GEMINI_API_KEY", "OPENROUTER_API_KEY", "NANOGPT_API_KEY"):
        monkeypatch.delenv(k, raising=False)
    monkeypatch.setenv("NANOGPT_API_KEY", "sk-nano-unit-test")
    monkeypatch.setenv("LLM_PROVIDER", "nanogpt")

    async def _fake_stream(cfg: instant_pool.PoolConfig, body: Dict[str, Any], *, voice_mode: bool = False) -> AsyncIterator[Dict[str, Any]]:
        assert cfg.model == "gemma-4-26b-a4b-it-chimeraxheretic"
        yield {"type": "content", "delta": "Olá! Estou vendo seu caderno agora."}
        yield {"type": "done"}

    async def _fake_tts(cfg: instant_pool.PoolConfig, text: str, *, voice: str = "fem", instructions: str = "") -> bytes:
        return b"\x02\x00" * 240

    async def _fake_stt(cfg: instant_pool.PoolConfig, pcm_bytes: bytes, *, sample_rate: int = 16_000, language: str = "pt") -> str:
        assert len(pcm_bytes) > 0
        return "o que você vê na folha?"

    monkeypatch.setattr(render_proxy, "stream_instant_pool_chat", _fake_stream)
    monkeypatch.setattr(render_proxy, "synthesize_instant_pool_pcm24k", _fake_tts)
    monkeypatch.setattr(render_proxy, "transcribe_instant_pool_pcm16", _fake_stt)

    app = render_proxy.create_render_app()
    client = TestClient(app)

    with client.websocket_connect("/ws/live") as ws:
        ws.send_text(json.dumps({"type": "auth"}))
        ev_ready = json.loads(ws.receive_text())
        assert ev_ready["type"] == "ready"
        assert ev_ready["brain"] == "gemma-4-26b-a4b-it-chimeraxheretic"

        ws.send_text(json.dumps({"type": "start_live", "voice": "fem", "thinking": False}))
        assert json.loads(ws.receive_text())["type"] == "live_started"

        # Envia quadro de câmera + fala via microfone (RMS alto + 650ms silêncio)
        ws.send_text(json.dumps({"type": "image_frame", "data": base64.b64encode(b"fakejpeg").decode()}))
        voiced = struct.pack("<6000h", *([4000] * 6000))
        silence = b"\x00\x00" * 11000
        ws.send_text(json.dumps({"type": "audio_chunk", "data": base64.b64encode(voiced).decode()}))
        ws.send_text(json.dumps({"type": "audio_chunk", "data": base64.b64encode(silence).decode()}))

        seen_types = []
        audio_chunks = 0
        for _ in range(15):
            ev = json.loads(ws.receive_text())
            seen_types.append(ev["type"])
            if ev["type"] == "audio_chunk":
                assert len(base64.b64decode(ev["data"])) == 480
                audio_chunks += 1
            if ev["type"] == "turn_complete":
                assert ev["user_text"] == "o que você vê na folha?"
                assert "caderno" in ev["reply"]
                break

        assert "turn_started" in seen_types
        assert "user_subtitle" in seen_types
        assert "model_subtitle" in seen_types
        assert "turn_complete" in seen_types
        assert audio_chunks >= 1

        ws.send_text(json.dumps({"type": "stop"}))
        assert json.loads(ws.receive_text())["type"] == "live_stopped"


def test_ws_voice_loop_audio_utterance_pwa(monkeypatch):
    """Garante compatibilidade total do PWA (/ws/voice-loop + audio_utterance) no modo Instant Pool."""
    import base64
    import json
    import struct

    monkeypatch.setenv("LLM_PROVIDER", "nanogpt")
    monkeypatch.setenv("NANOGPT_API_KEY", "sk-nano-test")

    async def _fake_stream(cfg, body, voice_mode=False):
        yield {"type": "content", "delta": "Resposta falada no PWA em tempo real."}
        yield {"type": "done"}

    async def _fake_tts(cfg, text, voice="fem", instructions=""):
        return b"\x02\x00" * 240

    async def _fake_stt(cfg, pcm, sample_rate=16000, language="pt"):
        return "oi pelo microfone do PWA"

    monkeypatch.setattr(render_proxy, "stream_instant_pool_chat", _fake_stream)
    monkeypatch.setattr(render_proxy, "synthesize_instant_pool_pcm24k", _fake_tts)
    monkeypatch.setattr(render_proxy, "transcribe_instant_pool_pcm16", _fake_stt)

    app = render_proxy.create_render_app()
    client = TestClient(app)

    with client.websocket_connect("/ws/voice-loop") as ws:
        ws.send_text(json.dumps({"type": "start", "voice": "fem", "mode": "fast"}))
        assert json.loads(ws.receive_text())["type"] == "live_started"

        pcm = struct.pack("<3200h", *([2500] * 3200))
        ws.send_text(json.dumps({"type": "audio_utterance", "audio_b64": base64.b64encode(pcm).decode(), "sample_rate": 16000}))

        seen = []
        for _ in range(15):
            ev = json.loads(ws.receive_text())
            seen.append(ev["type"])
            if ev["type"] == "turn_complete":
                assert ev["user_text"] == "oi pelo microfone do PWA"
                break

        assert "user_transcript" in seen
        assert "model_delta" in seen
        assert "audio_chunk" in seen
        assert "turn_complete" in seen


def test_adaptive_voice_instructions_and_nanogpt_tts_routing(monkeypatch):
    """Valida adaptação emocional do tom (empatia/entusiasmo/pergunta) + roteamento gpt-4o-mini-tts no NanoGPT."""
    from instant_pool import build_adaptive_voice_instructions

    assert "empático" in build_adaptive_voice_instructions("Calma, eu entendo você, foi difícil mesmo.")
    assert "entusiasmado" in build_adaptive_voice_instructions("Isso ficou incrível, parabéns!")
    assert "perguntas" in build_adaptive_voice_instructions("Como você prefere continuar?")

    monkeypatch.setenv("LLM_PROVIDER", "nanogpt")
    monkeypatch.setenv("NANOGPT_API_KEY", "sk-nano-test")

    called = {}

    async def _fake_nanogpt_tts(cfg, text, voice="fem", instructions=""):
        called["provider"] = cfg.provider
        called["text"] = text
        called["voice"] = voice
        return b"\x01\x00" * 120

    monkeypatch.setattr(render_proxy, "synthesize_instant_pool_pcm24k", _fake_nanogpt_tts)
    app = render_proxy.create_render_app()
    client = TestClient(app)
    resp = client.post("/synthesize", json={"text": "Oi! Tudo ótimo?", "voice": "fem"})
    assert resp.status_code == 200
    assert len(resp.content) == 240
    assert called["provider"] == "nanogpt"
    assert called["voice"] == "fem"



