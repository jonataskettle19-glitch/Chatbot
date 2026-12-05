import asyncio
import base64
import json
import os
import struct
import sys
from pathlib import Path

import httpx
import pytest
from fastapi.testclient import TestClient

ROOT = Path(__file__).resolve().parent.parent
BACKEND_DIR = ROOT / "backend"
for p in (str(BACKEND_DIR), str(ROOT)):
    if p not in sys.path:
        sys.path.insert(0, p)

from kaggle_controller import KaggleGpuController  # noqa: E402
from render_proxy import create_render_app  # noqa: E402
from supabase_store import SupabaseStore  # noqa: E402
from voice_loop_helpers import SentenceBuffer, ThoughtStreamFilter, clean_for_speech  # noqa: E402


def _pcm(val: int = 1800, n: int = 3200) -> bytes:
    return struct.pack(f"<{n}h", *([val] * n))


def test_thought_stream_filter_and_sentence_buffer():
    filt = ThoughtStreamFilter()
    tokens = ["<tho", "ught>pensamento ", "secreto</thou", "ght>Primeira frase! Seg", "unda ", "frase?\nTer", "ceira"]
    thinking_out = []
    visible_out = []
    sentences = []
    buf = SentenceBuffer()

    for tok in tokens:
        t, v = filt.feed(tok)
        if t:
            thinking_out.append(t)
        if v:
            visible_out.append(v)
            sentences.extend(buf.push(v))
    t_tail, v_tail = filt.flush()
    if t_tail:
        thinking_out.append(t_tail)
    if v_tail:
        visible_out.append(v_tail)
        sentences.extend(buf.push(v_tail))
    tail = buf.flush()
    if tail:
        sentences.append(tail)

    assert "".join(thinking_out) == "pensamento secreto"
    assert "secreto" not in "".join(visible_out)
    assert sentences == ["Primeira frase!", "Segunda frase?", "Terceira"]

    # Canal alternativo <|channel>thought ... <channel|>
    cfilt = ThoughtStreamFilter()
    ct, cv = cfilt.feed("<|channel>thought\nanalisando...\n<channel|>Resposta limpa.")
    ft, fv = cfilt.flush()
    assert "analisando..." in (ct + ft)
    assert (cv + fv) == "Resposta limpa."

    # Abreviações curtas não quebram prematuramente e markdown é limpo para fala
    sbuf = SentenceBuffer()
    assert sbuf.push("Dr. João") == []
    out = sbuf.push(" chegou cedo. Vamos conversar!")
    assert out == ["Dr. João chegou cedo.", "Vamos conversar!"]
    assert clean_for_speech("**Olá** [link](https://x.com) `ok`") == "Olá link ok"


def test_render_proxy_serves_pwa_and_persists_voice_loop_in_supabase(tmp_path, monkeypatch):
    recorded_posts = []

    def handler(request: httpx.Request) -> httpx.Response:
        recorded_posts.append({
            "method": request.method,
            "path": request.url.path,
            "body": json.loads(request.content.decode("utf-8")) if request.content else None,
        })
        if request.method == "GET" and request.url.path.endswith("/chatbot_conversations"):
            return httpx.Response(200, json=[{"id": "conv-1", "title": "Oi voz"}])
        if request.method == "GET" and request.url.path.endswith("/chatbot_messages"):
            return httpx.Response(200, json=[{"role": "user", "content": "Oi", "thinking": "", "source": "voice"}])
        return httpx.Response(201, json=[])

    transport = httpx.MockTransport(handler)
    real_async_client = httpx.AsyncClient

    def fake_async_client(*args, **kwargs):
        kwargs["transport"] = transport
        return real_async_client(*args, **kwargs)

    monkeypatch.setattr("supabase_store.httpx.AsyncClient", fake_async_client)

    class _MockUpstreamWs:
        def __init__(self, url: str):
            self.url = url
            self.received = []
            self._queue: asyncio.Queue = asyncio.Queue()

        async def __aenter__(self):
            return self

        async def __aexit__(self, exc_type, exc, tb):
            return False

        async def send(self, data: str):
            msg = json.loads(data)
            self.received.append(msg)
            if msg.get("type") == "audio_utterance":
                await self._queue.put(json.dumps({"type": "turn_started", "turn_id": 1}))
                await self._queue.put(json.dumps({"type": "user_transcript", "turn_id": 1, "text": "Fale sobre Marte."}))
                await self._queue.put(json.dumps({"type": "model_thinking", "turn_id": 1, "delta": "Verificando dados."}))
                await self._queue.put(json.dumps({"type": "model_delta", "turn_id": 1, "delta": "Marte é o quarto planeta."}))
                await self._queue.put(json.dumps({
                    "type": "audio_chunk",
                    "turn_id": 1,
                    "data": base64.b64encode(_pcm(900, 120)).decode("ascii"),
                }))
                await self._queue.put(json.dumps({
                    "type": "turn_complete",
                    "turn_id": 1,
                    "user_text": "Fale sobre Marte.",
                    "thinking": "Verificando dados.",
                    "reply": "Marte é o quarto planeta.",
                }))
            elif msg.get("type") == "barge_in":
                await self._queue.put(json.dumps({"type": "interrupted", "turn_id": 1}))

        def __aiter__(self):
            return self

        async def __anext__(self):
            item = await self._queue.get()
            if item is None:
                raise StopAsyncIteration
            return item

    upstream_instances = []

    def ws_factory(url: str):
        inst = _MockUpstreamWs(url)
        upstream_instances.append(inst)
        return inst

    ctrl = KaggleGpuController(project_root=tmp_path)
    store = SupabaseStore(supabase_url="https://demo.supabase.co", supabase_key="service-role-secret")
    app = create_render_app(controller=ctrl, store=store, upstream_ws_factory=ws_factory)
    client = TestClient(app)

    # 1. PWA + Health + Registro dinâmico de túnel
    h = client.get("/health").json()
    assert h["role"] == "render-lightweight-proxy"
    assert h["supabase_configured"] is True

    idx_html = client.get("/").text
    assert "@ricky0123/vad-web" in idx_html
    assert "stop-loop-btn" in idx_html

    app_js = client.get("/app.js").text
    assert "redemptionMs: 750" in app_js
    assert "AudioContext" in app_js
    assert "AbortController" in app_js
    assert "/ws/voice-loop" in app_js
    assert "triggerBargeIn" in app_js

    assert client.get("/styles.css").status_code == 200
    assert client.get("/sw.js").status_code == 200
    assert client.get("/manifest.webmanifest").status_code == 200

    reg = client.post("/gpu/register", json={"kaggle_url": "https://t4-x2.trycloudflare.com/v1"}).json()
    assert reg["ok"] is True
    assert ctrl.llm_base_url == "https://t4-x2.trycloudflare.com"

    # 2. Loop de voz completo via WebSocket + barge-in + persistência assíncrona no Supabase
    with client.websocket_connect("/ws/voice-loop?conversation_id=conv-voz-99") as ws:
        ws.send_text(json.dumps({"type": "start", "mode": "thinking", "voice": "fem"}))
        ws.send_text(json.dumps({
            "type": "audio_utterance",
            "audio_b64": base64.b64encode(_pcm(2500, 3200)).decode("ascii"),
            "sample_rate": 16000,
            "mode": "thinking",
            "voice": "fem",
        }))
        seen = []
        for _ in range(6):
            seen.append(json.loads(ws.receive_text()))
        assert [m["type"] for m in seen] == [
            "turn_started",
            "user_transcript",
            "model_thinking",
            "model_delta",
            "audio_chunk",
            "turn_complete",
        ]
        ws.send_text(json.dumps({"type": "barge_in"}))
        assert json.loads(ws.receive_text())["type"] == "interrupted"

    assert upstream_instances[0].url == "wss://t4-x2.trycloudflare.com/ws/voice-loop"
    msg_posts = [p for p in recorded_posts if p["method"] == "POST" and p["path"].endswith("/chatbot_messages")]
    assert len(msg_posts) == 1
    assert msg_posts[0]["body"][0] == {
        "conversation_id": "conv-voz-99",
        "role": "user",
        "content": "Fale sobre Marte.",
        "thinking": "",
        "source": "voice",
    }
    assert msg_posts[0]["body"][1] == {
        "conversation_id": "conv-voz-99",
        "role": "assistant",
        "content": "Marte é o quarto planeta.",
        "thinking": "Verificando dados.",
        "source": "voice",
    }

    hist = client.get("/history").json()
    assert hist["conversations"][0]["id"] == "conv-1"


def test_render_proxy_chat_stream_persists_via_background_tasks(tmp_path, monkeypatch):
    saved_turns = []

    class _FakeStreamResponse:
        status_code = 200

        async def __aenter__(self):
            return self

        async def __aexit__(self, exc_type, exc, tb):
            return False

        def raise_for_status(self):
            return None

        async def aiter_lines(self):
            yield 'data: {"type": "thinking", "delta": "Analisando..."}'
            yield 'data: {"type": "content", "delta": "Olá direto do Kaggle!"}'
            yield 'data: {"type": "done"}'

    class _FakeHttpxClient:
        def __init__(self, *args, **kwargs):
            pass

        async def __aenter__(self):
            return self

        async def __aexit__(self, exc_type, exc, tb):
            return False

        def stream(self, method, url, **kwargs):
            return _FakeStreamResponse()

    monkeypatch.setattr("render_proxy.httpx.AsyncClient", _FakeHttpxClient)

    ctrl = KaggleGpuController(project_root=tmp_path)
    ctrl.update_config(kaggle_llm_url="https://live-kaggle.trycloudflare.com")
    store = SupabaseStore(supabase_url="https://demo.supabase.co", supabase_key="secret")

    async def fake_persist_turn(**kwargs):
        saved_turns.append(kwargs)
        return True

    monkeypatch.setattr(store, "persist_turn", fake_persist_turn)

    client = TestClient(create_render_app(controller=ctrl, store=store))
    with client.stream(
        "POST",
        "/chat/stream",
        json={"conversation_id": "conv-txt-1", "messages": [{"role": "user", "content": "E aí?"}], "thinking": True},
    ) as resp:
        assert resp.status_code == 200
        lines = [ln for ln in resp.iter_lines() if ln.startswith("data: ")]

    assert len(lines) == 3
    assert len(saved_turns) == 1
    assert saved_turns[0]["conversation_id"] == "conv-txt-1"
    assert saved_turns[0]["user_text"] == "E aí?"
    assert saved_turns[0]["thinking_text"] == "Analisando..."
    assert saved_turns[0]["assistant_reply"] == "Olá direto do Kaggle!"
    assert saved_turns[0]["source"] == "text"


def test_kaggle_trio_gateway_filters_thoughts_and_streams_tts_by_sentence(tmp_path, monkeypatch):
    monkeypatch.setenv("KAGGLE_WORK_DIR", str(tmp_path))
    monkeypatch.setenv("ENABLE_QWEN_AUDIO", "0")
    import kaggle_heretic_server as ksrv

    tts_sentences_requested = []

    class _FakeStreamResp:
        def __init__(self, lines=None, chunks=None):
            self._lines = lines or []
            self._chunks = chunks or []

        async def __aenter__(self):
            return self

        async def __aexit__(self, exc_type, exc, tb):
            return False

        def raise_for_status(self):
            return None

        async def aiter_lines(self):
            for line in self._lines:
                yield line

        async def aiter_bytes(self, chunk_size=4096):
            for ch in self._chunks:
                yield ch

    class _FakeKaggleHttpxClient:
        def __init__(self, *args, **kwargs):
            pass

        async def __aenter__(self):
            return self

        async def __aexit__(self, exc_type, exc, tb):
            return False

        def stream(self, method, url, **kwargs):
            payload = kwargs.get("json") or {}
            if url.endswith("/v1/chat/completions"):
                sse_lines = [
                    'data: {"choices":[{"delta":{"content":"<tho"}}]}',
                    'data: {"choices":[{"delta":{"content":"ught>Segredo interno."}}]}',
                    'data: {"choices":[{"delta":{"content":"</thought>Primeira frase!"}}]}',
                    'data: {"choices":[{"delta":{"content":" Segunda frase."}}]}',
                    "data: [DONE]",
                ]
                return _FakeStreamResp(lines=sse_lines)
            if url.endswith("/tts_stream"):
                tts_sentences_requested.append((payload.get("text"), payload.get("voice")))
                pcm = _pcm(1100, 1000)  # 2000 bytes (>1920 threshold)
                return _FakeStreamResp(chunks=[pcm])
            raise AssertionError(f"URL inesperada: {url}")

    monkeypatch.setattr("httpx.AsyncClient", _FakeKaggleHttpxClient)

    asr = ksrv._AsrEngine(has_two_gpus=False)

    async def fake_transcribe(pcm_bytes: bytes, sample_rate: int = 16000) -> str:
        return "Qual o sentido da vida?"

    monkeypatch.setattr(asr, "transcribe_pcm16", fake_transcribe)

    app = ksrv._create_gateway_app(
        llm_proc_getter=lambda: None,
        tts_proc_getter=lambda: None,
        cf_proc_getter=lambda: None,
        asr_engine=asr,
        tts_ready_flag=[True],
        engine_name="llama-server-test",
    )
    client = TestClient(app)

    h = client.get("/health?passive=1").json()
    assert h["repos"]["ear"] == "https://huggingface.co/Qwen/Qwen3-ASR-1.7B"
    assert h["repos"]["mouth"] == "https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-Base"

    events = []
    with client.websocket_connect("/ws/voice-loop") as ws:
        ws.send_text(json.dumps({"type": "start", "mode": "thinking", "voice": "male"}))
        ready = json.loads(ws.receive_text())
        assert ready["type"] == "ready"

        ws.send_text(json.dumps({
            "type": "audio_utterance",
            "audio_b64": base64.b64encode(_pcm(2500, 1600)).decode("ascii"),
            "sample_rate": 16000,
        }))
        while True:
            ev = json.loads(ws.receive_text())
            events.append(ev)
            if ev["type"] == "turn_complete":
                break

    transcripts = [e for e in events if e["type"] == "user_transcript"]
    thinking_ev = [e for e in events if e["type"] == "model_thinking"]
    deltas = [e for e in events if e["type"] == "model_delta"]
    audio_chunks = [e for e in events if e["type"] == "audio_chunk"]
    complete = events[-1]

    assert transcripts[0]["text"] == "Qual o sentido da vida?"
    assert "Segredo interno." in "".join(e["delta"] for e in thinking_ev)
    assert "Segredo" not in "".join(e["delta"] for e in deltas)
    assert tts_sentences_requested == [
        ("Primeira frase!", "male"),
        ("Segunda frase.", "male"),
    ]
    assert len(audio_chunks) >= 2
    assert complete["thinking"] == "Segredo interno."
    assert complete["reply"] == "Primeira frase! Segunda frase."
