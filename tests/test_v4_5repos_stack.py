"""Testes do stack v4.0 (5 repos HF): Silero VAD ONNX barge-in, Parakeet PT-BR, Chatterbox PT-BR e rota MODAL_LIVE_URL."""

from __future__ import annotations

import math
import struct
import sys
from pathlib import Path
from typing import Any, List

from fastapi.testclient import TestClient

ROOT = Path(__file__).resolve().parent.parent
BACKEND_DIR = ROOT / "backend"
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

from chatbot_server import ChatbotBackend, StreamingSentenceChunker  # noqa: E402
from kaggle_controller import KaggleGpuController  # noqa: E402
from render_proxy import create_render_app  # noqa: E402
from silero_vad_onnx import FRAME_SAMPLES, SileroVadTurnDetector  # noqa: E402
from supabase_store import SupabaseStore  # noqa: E402


def _sine_pcm16(seconds: float, amp: float = 0.25, freq: float = 280.0, sr: int = 16000) -> bytes:
    n = int(seconds * sr)
    vals = [int(max(-1.0, min(1.0, amp * math.sin(2.0 * math.pi * freq * i / sr))) * 32767) for i in range(n)]
    return struct.pack(f"<{n}h", *vals)


def _silence_pcm16(seconds: float, sr: int = 16000) -> bytes:
    return b"\x00\x00" * int(seconds * sr)


def test_silero_vad_detector_triggers_64ms_barge_in_with_mock_onnx() -> None:
    """Garante barge-in em apenas 2 frames de 32 ms (~64 ms) com Silero VAD v6 ONNX."""
    import numpy as np

    class _FakeSileroSession:
        def get_inputs(self):
            class _I:
                def __init__(self, n):
                    self.name = n
            return [_I("input"), _I("state"), _I("sr")]

        def run(self, _out, inputs):
            x = inputs["input"]
            rms = float(np.sqrt(np.mean(x ** 2)))
            prob = 0.92 if rms > 0.05 else 0.04
            next_state = np.zeros((2, 1, 128), dtype=np.float32)
            return [np.array([[prob]], dtype=np.float32), next_state]

    det = SileroVadTurnDetector(model_path="", min_barge_frames=2, silence_hangover_s=0.16, min_active_speech_s=0.09)
    det._session = _FakeSileroSession()
    det._np = np
    det._init_onnx_state()
    assert det.using_onnx is True

    # 1 frame de silêncio -> sem barge-in
    det.feed(_silence_pcm16(FRAME_SAMPLES / 16000.0))
    assert det.is_strong_speech is False

    # 2 frames de voz (64 ms — literalmente "A!") -> barge-in imediato!
    voice_frame = _sine_pcm16(FRAME_SAMPLES / 16000.0, amp=0.30)
    det.feed(voice_frame)
    det.feed(voice_frame)
    assert det.is_strong_speech is True

    # Mais 2 frames de voz + 6 frames de silêncio (192 ms > 160 ms) -> fecha turno!
    det.feed(voice_frame)
    det.feed(voice_frame)
    utt = None
    for _ in range(7):
        res = det.feed(_silence_pcm16(FRAME_SAMPLES / 16000.0))
        if res is not None:
            utt = res
            break
    assert utt is not None
    assert len(utt) > FRAME_SAMPLES * 2 * 4


def test_parakeet_asr_backend_and_fast_sentence_chunker() -> None:
    import asyncio

    class _FakeParakeet:
        def recognize(self, audio_np: Any, sample_rate: int = 16000, language: str = "pt") -> str:
            assert sample_rate == 16000
            assert language == "pt"
            return "Oi, isso é um espelho?"

    bk = ChatbotBackend(
        llm_model="gemma4-26b-a4b-balanced-live",
        asr_model="alefiury/parakeet-tdt-0.6b-v3-ptBR-TAGARELA-onnx",
        asr_engine="parakeet",
        tts_model="ResembleAI/Chatterbox-Multilingual-pt-br",
    )
    bk._asr_model_obj = _FakeParakeet()
    bk._asr_kind = "parakeet-onnx"
    bk._loaded = True

    txt = asyncio.run(bk.transcribe_pcm16(_sine_pcm16(0.4)))
    assert txt == "Oi, isso é um espelho?"

    # Chunker dispara primeira cláusula curta (24 chars) para latência mínima de fala
    ch = StreamingSentenceChunker()
    emitted = ch.push("Sim, isso é um espelho bem nítido, e dá pra ver o reflexo atrás.")
    assert len(emitted) >= 1
    assert emitted[0].startswith("Sim, isso é um espelho")


def test_render_proxy_routes_live_ws_to_modal_live_url_26b_a4b(tmp_path, monkeypatch) -> None:
    monkeypatch.delenv("KAGGLE_LLM_URL", raising=False)
    monkeypatch.setenv("MODAL_WEB_URL", "https://demo--chatbot-heretic-chatbotservice-web.us-east.modal.run")
    monkeypatch.setenv("MODAL_LIVE_URL", "https://demo--chatbot-heretic-liverealtimeservice-web.us-east.modal.run")
    monkeypatch.setenv("MODAL_OCR_URL", "https://demo--chatbot-heretic-chandraocrservice-web.us-east.modal.run")

    ws_targets: List[str] = []

    class _FakeUpstreamWs:
        async def __aenter__(self):
            return self

        async def __aexit__(self, *a):
            return False

        async def send(self, _raw):
            pass

        def __aiter__(self):
            return self

        async def __anext__(self):
            raise StopAsyncIteration

    def _ws_factory(url: str):
        ws_targets.append(url)
        return _FakeUpstreamWs()

    app = create_render_app(
        controller=KaggleGpuController(project_root=tmp_path),
        store=SupabaseStore(supabase_url="", supabase_key=""),
        upstream_ws_factory=_ws_factory,
    )
    client = TestClient(app)

    # 1. /gpu/status?passive=1 relata todos os 5 repos sem acordar GPU
    st = client.get("/gpu/status?passive=1").json()
    assert "Gemma4-31B-QAT" in st["brain"]
    assert "Gemma4-26B-A4B" in st["brain_live"]
    assert "parakeet" in st["ear"]
    assert "Chatterbox" in st["mouth"]
    assert "silero" in st["vad"]
    assert st["modal_live_url"].endswith("liverealtimeservice-web.us-east.modal.run")
    assert st["economy"]["l40s_active_seconds"] == 0.0

    # 2. /ws/live vai para MODAL_LIVE_URL (26B-A4B MoE!) e NÃO para o 31B!
    with client.websocket_connect("/ws/live"):
        pass
    assert ws_targets
    assert "liverealtimeservice-web.us-east.modal.run/ws/live" in ws_targets[0]
