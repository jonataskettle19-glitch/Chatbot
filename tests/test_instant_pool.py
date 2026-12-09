"""Testes do backend limpo Chatbot v5.0 (NanoGPT 31B + 26B-A4B + gpt-4o-mini-tts + Whisper + Custom System Prompt)."""

from __future__ import annotations

import base64
import json
import struct
import sys
from pathlib import Path
from typing import Any, AsyncIterator, Dict

import pytest
from fastapi.testclient import TestClient

ROOT = Path(__file__).resolve().parent.parent
BACKEND_DIR = ROOT / "backend"
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

import instant_pool  # noqa: E402
import render_proxy  # noqa: E402
from supabase_store import SupabaseStore  # noqa: E402


def test_custom_system_prompt_overrides_default_100_percent() -> None:
    msgs = instant_pool.build_openai_messages({
        "system_prompt": "MEU PROMPT PURO 100%",
        "messages": [{"role": "user", "content": "oi"}],
    })
    assert msgs[0] == {"role": "system", "content": "MEU PROMPT PURO 100%"}
    assert "Gemma" not in msgs[0]["content"]
    assert "FSRS" not in msgs[0]["content"]


def test_adaptive_voice_instructions_emotions() -> None:
    assert "empático" in instant_pool.build_adaptive_voice_instructions("Calma, eu entendo você, foi difícil.")
    assert "entusiasmado" in instant_pool.build_adaptive_voice_instructions("Ficou incrível, parabéns!")
    assert "perguntas" in instant_pool.build_adaptive_voice_instructions("O que você achou?")


def test_chat_transcribe_synthesize_routes(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("LLM_PROVIDER", "nanogpt")
    monkeypatch.setenv("NANOGPT_API_KEY", "sk-nano-test")

    captured_body: Dict[str, Any] = {}

    async def _fake_stream(
        cfg: instant_pool.PoolConfig, body: Dict[str, Any], *, voice_mode: bool = False
    ) -> AsyncIterator[Dict[str, Any]]:
        captured_body.update(body)
        assert cfg.model == "Gemma-4-31B-Gembrain-uncensored-heretic"
        yield {"type": "thinking", "delta": "Analisando..."}
        yield {"type": "content", "delta": "Resposta limpa e sem censura."}
        yield {"type": "done"}

    async def _fake_tts(
        cfg: instant_pool.PoolConfig, text: str, *, voice: str = "fem", instructions: str = ""
    ) -> bytes:
        assert cfg.provider == "nanogpt"
        return b"\x01\x00" * 240

    async def _fake_stt(
        cfg: instant_pool.PoolConfig, pcm: bytes, *, sample_rate: int = 16_000, language: str = "pt", raise_on_error: bool = False
    ) -> str:
        assert len(pcm) >= 1600
        return "pergunta ditada na nuvem"

    monkeypatch.setattr(render_proxy, "stream_instant_pool_chat", _fake_stream)
    monkeypatch.setattr(render_proxy, "synthesize_instant_pool_pcm24k", _fake_tts)
    monkeypatch.setattr(render_proxy, "transcribe_instant_pool_pcm16", _fake_stt)

    app = render_proxy.create_render_app(store=SupabaseStore(supabase_url="", supabase_key=""))
    client = TestClient(app)

    h = client.get("/health")
    assert h.status_code == 200
    assert h.json()["version"] == "5.0.0"
    assert h.json()["active"] is True
    assert "sk-nano-test" not in h.text

    chat = client.post(
        "/chat/stream",
        json={
            "messages": [{"role": "user", "content": "oi"}],
            "thinking": True,
            "system_prompt": "Responda como Feynman.",
        },
    )
    assert chat.status_code == 200
    assert "Resposta limpa e sem censura." in chat.text
    assert captured_body.get("system_prompt") == "Responda como Feynman."

    stt = client.post(
        "/transcribe",
        json={"audio_b64": base64.b64encode(b"\x02\x00" * 1600).decode(), "sample_rate": 16000},
    )
    assert stt.status_code == 200
    assert stt.json()["text"] == "pergunta ditada na nuvem"

    tts = client.post("/synthesize", json={"text": "Olá!", "voice": "fem"})
    assert tts.status_code == 200
    assert len(tts.content) == 480


def test_ws_live_and_voice_loop_full_protocol(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("LLM_PROVIDER", "nanogpt")
    monkeypatch.setenv("NANOGPT_API_KEY", "sk-nano-test")

    async def _fake_stream(
        cfg: instant_pool.PoolConfig, body: Dict[str, Any], *, voice_mode: bool = False
    ) -> AsyncIterator[Dict[str, Any]]:
        assert cfg.model == "gemma-4-26b-a4b-it-chimeraxheretic"
        yield {"type": "content", "delta": "Modo ao vivo operando com voz expressiva!"}
        yield {"type": "done"}

    async def _fake_tts(
        cfg: instant_pool.PoolConfig, text: str, *, voice: str = "fem", instructions: str = ""
    ) -> bytes:
        return b"\x02\x00" * 240

    async def _fake_stt(
        cfg: instant_pool.PoolConfig, pcm: bytes, *, sample_rate: int = 16_000, language: str = "pt", raise_on_error: bool = False
    ) -> str:
        return "o que você vê aqui?"

    monkeypatch.setattr(render_proxy, "stream_instant_pool_chat", _fake_stream)
    monkeypatch.setattr(render_proxy, "synthesize_instant_pool_pcm24k", _fake_tts)
    monkeypatch.setattr(render_proxy, "transcribe_instant_pool_pcm16", _fake_stt)

    app = render_proxy.create_render_app(store=SupabaseStore(supabase_url="", supabase_key=""))
    client = TestClient(app)

    with client.websocket_connect("/ws/live") as ws:
        ws.send_text(json.dumps({"type": "auth"}))
        ready = json.loads(ws.receive_text())
        assert ready["type"] == "ready"
        assert ready["brain"] == "gemma-4-26b-a4b-it-chimeraxheretic"
        assert ready["mouth"] == "gpt-4o-mini-tts-expressive"

        ws.send_text(json.dumps({"type": "start_live", "voice": "fem"}))
        assert json.loads(ws.receive_text())["type"] == "live_started"

        pcm = struct.pack("<3200h", *([2500] * 3200))
        ws.send_text(json.dumps({"type": "audio_utterance", "audio_b64": base64.b64encode(pcm).decode(), "sample_rate": 16000}))

        seen = []
        for _ in range(15):
            ev = json.loads(ws.receive_text())
            seen.append(ev["type"])
            if ev["type"] == "turn_complete":
                assert ev["user_text"] == "o que você vê aqui?"
                break

        assert "user_subtitle" in seen
        assert "model_subtitle" in seen
        assert "audio_chunk" in seen
        assert "turn_complete" in seen

        ws.send_text(json.dumps({"type": "stop"}))
        assert json.loads(ws.receive_text())["type"] == "live_stopped"
