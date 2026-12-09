import asyncio
import base64
import json
import os
import struct
import sys

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "backend"))
from chatbot_server import (  # noqa: E402
    ChatbotBackend,
    ChatbotLiveSession,
    StreamingSentenceChunker,
    build_chatbot_system_prompt,
    create_app,
    is_asr_hallucination,
    pcm16_rms,
)
from kaggle_controller import normalize_kaggle_base_url, normalize_llm_completions_url  # noqa: E402


class _FakeChatbotBackend(ChatbotBackend):
    def __init__(self):
        super().__init__()
        self.seen_voices = []
        self.seen_thinking = []
        self.seen_max_tokens = []
        self.asr_reply = "testando fala ao vivo"

    async def transcribe_pcm16(self, pcm_bytes: bytes) -> str:
        return self.asr_reply

    async def stream_llm_events(self, messages, thinking=False, temperature=0.85, max_tokens=1024):
        self.seen_thinking.append(bool(thinking))
        self.seen_max_tokens.append(max_tokens)
        if thinking:
            yield ("thinking", "Passo 1: analisando os princípios. ")
            yield ("thinking", "Passo 2: validando a resposta.")
        yield ("content", "Olha só, ")
        yield ("content", "essa resposta vai direta ao ponto e sem censura.")

    async def stream_tts_pcm16_24k(self, text_clause: str, voice: str = "fem"):
        self.seen_voices.append(voice)
        yield b"\x01\x00" * 16


def _pcm(val: int, n: int = 4000) -> bytes:
    return struct.pack(f"<{n}h", *([val] * n))


def test_uncensored_chatbot_prompt_and_anti_hallucination():
    p_chat = build_chatbot_system_prompt(voice_mode=False)
    p_voice = build_chatbot_system_prompt(voice_mode=True)
    assert "Heretic" in p_chat
    assert "ENEM" not in p_chat
    assert "Medicina" not in p_chat
    assert "2 a 3 frases" in p_voice

    sil = _pcm(20, 8000)
    assert is_asr_hallucination("então", sil, streaming=False)
    assert is_asr_hallucination("meu texto", _pcm(10, 4000), streaming=True)
    assert not is_asr_hallucination("meu texto parcial", _pcm(2500, 4000), streaming=True)


def test_http_sse_chat_with_thinking_and_transcribe():
    from fastapi.testclient import TestClient

    fake = _FakeChatbotBackend()
    client = TestClient(create_app(fake))

    h = client.get("/health").json()
    assert h["app"] == "Chatbot"
    assert h["provider"] == "kaggle-2x-t4"
    assert h["repos"]["brain"] == "https://huggingface.co/HauhauCS/Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-MTP"

    # Roteamento dinâmico da URL do túnel Cloudflare no Kaggle sem reiniciar
    assert normalize_kaggle_base_url("https://demo-123.trycloudflare.com/v1") == "https://demo-123.trycloudflare.com"
    assert normalize_llm_completions_url("https://demo-123.trycloudflare.com") == "https://demo-123.trycloudflare.com/v1/chat/completions"
    cfg = client.post("/gpu/config", json={"kaggle_llm_url": "https://demo-123.trycloudflare.com/v1"}).json()
    assert cfg["completions_url"] == "https://demo-123.trycloudflare.com/v1/chat/completions"
    assert fake.vllm_url == "https://demo-123.trycloudflare.com/v1/chat/completions"

    # SSE com thinking=True deve separar eventos `thinking` e `content` sem capar tokens de raciocínio
    with client.stream(
        "POST",
        "/chat/stream",
        json={"messages": [{"role": "user", "content": "Explique livre arbítrio"}], "thinking": True, "max_tokens": 8192},
    ) as resp:
        assert resp.status_code == 200
        lines = [l for l in resp.iter_lines() if l.startswith("data: ")]
    events = [json.loads(l[6:]) for l in lines]
    assert fake.seen_max_tokens[-1] == 8192
    assert any(e["type"] == "thinking" and "Passo 1" in e["delta"] for e in events)
    assert any(e["type"] == "content" and "direta ao ponto" in e["delta"] for e in events)
    assert events[-1]["type"] == "done"

    # Transcribe streaming com voz real vs silêncio
    loud_b64 = base64.b64encode(_pcm(3000, 8000)).decode("ascii")
    sil_b64 = base64.b64encode(_pcm(15, 8000)).decode("ascii")
    assert client.post("/transcribe", json={"audio_b64": loud_b64, "streaming": True}).json()["text"] == "testando fala ao vivo"
    assert client.post("/transcribe", json={"audio_b64": sil_b64, "streaming": True}).json()["text"] == ""


@pytest.mark.asyncio
async def test_ws_live_locks_voice_and_supports_instant_barge_in():
    events = []

    async def _send(payload):
        events.append(payload)

    fake = _FakeChatbotBackend()
    sess = ChatbotLiveSession(_send, fake, concurrent_turns=True)
    await sess.handle_message(json.dumps({"type": "auth"}))
    await sess.handle_message(json.dumps({"type": "start_live", "voice": "fem", "thinking": True}))
    await sess.handle_message(json.dumps({"type": "user_transcript", "text": "Fala comigo", "speak": True}))
    await asyncio.sleep(0.08)

    assert fake.seen_voices and all(v == "fem" for v in fake.seen_voices)
    assert any(e.get("type") == "model_thinking" for e in events)
    assert any(e.get("type") == "audio_chunk" for e in events)

    # Barge-in imediato
    events.clear()
    await sess.handle_message(json.dumps({"type": "user_transcript", "text": "Fala longo", "speak": True}))
    await sess.handle_message(json.dumps({"type": "barge_in"}))
    await asyncio.sleep(0.05)
    assert any(e.get("type") == "interrupted" for e in events)
    await sess.handle_message(json.dumps({"type": "stop"}))
