"""Servidor Chatbot Multimodal Ultra-Baixa Latência (Gemma 4 31B Heretic v2 + Qwen3-ASR + Qwen3-TTS Base).

Exclusivo para o aplicativo **Chatbot** (assistente geral irrestrito sem viés de prova/ENEM):
1. Ouvido: Qwen/Qwen3-ASR-1.7B com streaming parcial antecipado (`/transcribe`) + VAD anti-alucinação.
2. Cérebro: llmfan46/gemma-4-31B-it-uncensored-heretic-v2-GGUF (Q4_K_M + mmproj-BF16 intactos,
   com suporte explícito a cadeia de pensamento `thinking` vs modo `Rápido` via SSE e WebSocket).
3. Boca: Qwen/Qwen3-TTS-12Hz-1.7B-Base com voz brasileira fixa e cristalina (Clara `fem` padrão
   ou Lucas `male` opcional) em `non_streaming_mode=True` sem chiado de ligação telefônica.
"""

from __future__ import annotations

import asyncio
import base64
import inspect
import json
import math
import os
import re
import struct
from contextlib import suppress
from dataclasses import dataclass, field
from typing import Any, AsyncIterator, Awaitable, Callable, Dict, List, Optional, Tuple, Union

try:
    import httpx
except ImportError:  # pragma: no cover
    httpx = None  # type: ignore

try:
    from fastapi import FastAPI, WebSocket, WebSocketDisconnect
    from fastapi.responses import JSONResponse, StreamingResponse
    from pydantic import BaseModel, Field

    class ChatStreamRequest(BaseModel):
        messages: List[Dict[str, Any]] = Field(default_factory=list)
        thinking: bool = False
        image_b64: Optional[str] = None
        image_mime: str = "image/jpeg"
        file_text: Optional[str] = None
        file_name: Optional[str] = None
        max_tokens: Optional[int] = None
        track: str = "general"  # 'general' | 'enem' | 'concurso'
        memory_context: Optional[str] = None
        ocr_text: Optional[str] = None
        ocr_engine: Optional[str] = None

    class TranscribeRequest(BaseModel):
        audio_b64: str
        sample_rate: int = 16_000
        streaming: bool = False

    class SynthesizeRequest(BaseModel):
        text: str
        voice: str = "fem"

    class GpuConfigRequest(BaseModel):
        kaggle_llm_url: Optional[str] = None
        control_token: Optional[str] = None
        kaggle_username: Optional[str] = None
        kaggle_key: Optional[str] = None
        kernel_slug: Optional[str] = None

    class GpuStopRequest(BaseModel):
        token: str = ""
except ImportError:  # pragma: no cover
    FastAPI = None  # type: ignore
    WebSocket = Any  # type: ignore
    WebSocketDisconnect = Exception  # type: ignore
    JSONResponse = Any  # type: ignore
    StreamingResponse = Any  # type: ignore
    ChatStreamRequest = Any  # type: ignore
    TranscribeRequest = Any  # type: ignore
    SynthesizeRequest = Any  # type: ignore
    GpuConfigRequest = Any  # type: ignore
    GpuStopRequest = Any  # type: ignore


from fsrs7_engine import build_stanford_tutor_prompt  # noqa: E402
from kaggle_controller import (  # noqa: E402
    KaggleGpuController,
    normalize_kaggle_base_url,
    normalize_llm_completions_url,
)
from silero_vad_onnx import SileroVadTurnDetector  # noqa: E402
from vision_preprocess import (  # noqa: E402
    compute_frame_signature,
    decode_image_b64,
    extract_visual_highlights,
    frame_diff_ratio,
    strip_partial_boxes_tag,
)

DEFAULT_KAGGLE_LLM_URL = os.environ.get("KAGGLE_LLM_URL", os.environ.get("TRIO_VLLM_URL", "http://localhost:8080/v1"))
DEFAULT_VLLM_URL = normalize_llm_completions_url(DEFAULT_KAGGLE_LLM_URL)
DEFAULT_LLM_MODEL = os.environ.get("TRIO_LLM_MODEL", "HauhauCS/Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-MTP")
DEFAULT_ASR_MODEL = os.environ.get("TRIO_ASR_MODEL", "alefiury/parakeet-tdt-0.6b-v3-ptBR-TAGARELA-onnx")
DEFAULT_ASR_ENGINE = os.environ.get("TRIO_ASR_ENGINE", "parakeet").strip().lower()
DEFAULT_TTS_MODEL = os.environ.get("TRIO_TTS_MODEL", "ResembleAI/Chatterbox-Multilingual-pt-br")
DEFAULT_TTS_SIDECAR_URL = os.environ.get("VOICE_SERVER_URL", os.environ.get("TRIO_TTS_SIDECAR_URL", ""))
DEFAULT_DTYPE = os.environ.get("TRIO_AUDIO_DTYPE", "float16")

MAX_AUDIO_B64_CHARS = 2_400_000
MAX_IMAGE_B64_CHARS = 5_000_000
MAX_MSG_CHARS = 32_000
INPUT_SAMPLE_RATE = 16_000
OUTPUT_SAMPLE_RATE = 24_000
LIVE_IDLE_SLEEP_SECONDS = float(os.environ.get("LIVE_IDLE_SLEEP_SECONDS", "25"))

_FIRST_SPLIT_RE = re.compile(r"([.!?;,:\n]+)\s*")
_SENTENCE_SPLIT_RE = re.compile(r"([.!?;\n]+)\s*")
_MARKDOWN_TTS_RE = re.compile(r"[*`#_~]+")
_THOUGHT_TAG_RE = re.compile(r"<\|channel>thought.*?<channel\|>", re.DOTALL)
_CJK_NOISE_RE = re.compile(r"[\u4e00-\u9fff\u3040-\u30ff\uac00-\ud7af]")
_NOISE_HALLUCINATIONS = {
    "sim",
    "sim sim",
    "sim sim sim",
    "não",
    "nao",
    "é",
    "aham",
    "uhum",
    "hm",
    "hmm",
    "hum",
    "ah",
    "ok",
    "tá",
    "ta",
    "então",
    "entao",
    "bom",
    "pois é",
    "pois e",
    "obrigado",
    "obrigada",
    "legendas",
    "legendas pela comunidade amara org",
    "amara org",
    "tchau",
}


def build_chatbot_system_prompt(
    voice_mode: bool = False,
    *,
    track: str = "general",
    memory_context: str = "",
    has_vision: bool = False,
    ocr_text: str = "",
    ocr_engine: str = "",
) -> str:
    """Prompt dinâmico: assistente aberto (general) ou Tutor Feynman × Stanford (enem / concurso)."""
    return build_stanford_tutor_prompt(
        track=track,
        voice_mode=voice_mode,
        memory_context=memory_context,
        has_vision=has_vision,
        ocr_text=ocr_text,
        ocr_engine=ocr_engine,
    )


def _clean_for_tts(text: str) -> str:
    return _MARKDOWN_TTS_RE.sub("", text).strip()


def _strip_thought_blocks(text: str) -> str:
    cleaned = _THOUGHT_TAG_RE.sub("", text)
    if "<|channel>thought" in cleaned:
        cleaned = cleaned.split("<|channel>thought", 1)[0]
    return cleaned


def pcm16_rms(pcm_bytes: bytes) -> float:
    n_samples = len(pcm_bytes) // 2
    if n_samples == 0:
        return 0.0
    samples = struct.unpack(f"<{n_samples}h", pcm_bytes[: n_samples * 2])
    sq = sum((s / 32768.0) ** 2 for s in samples)
    return math.sqrt(sq / n_samples)


def is_asr_hallucination(text: str, pcm_bytes: bytes, streaming: bool = False) -> bool:
    """Descarta ruído morto, estalos CJK e frases fantasmas mantendo fala parcial legítima."""
    raw = text.strip()
    if not raw or _CJK_NOISE_RE.search(raw):
        return True
    cleaned = re.sub(r"[^\wÀ-ÿ\s]", " ", raw.lower())
    words = [w for w in cleaned.split() if w]
    if not words:
        return True
    level = pcm16_rms(pcm_bytes)
    if level < (0.009 if streaming else 0.012):
        return True
    if len(words) >= 3 and len(set(words)) == 1 and len(words[0]) <= 4:
        return True
    if not streaming:
        joined = " ".join(words)
        duration_s = (len(pcm_bytes) // 2) / float(INPUT_SAMPLE_RATE)
        if joined in _NOISE_HALLUCINATIONS and (duration_s < 0.85 or level < 0.040):
            return True
    return False


def build_multimodal_user_content(
    user_text: str,
    image_b64: Optional[str] = None,
    image_mime: str = "image/jpeg",
) -> Union[str, List[Dict[str, Any]]]:
    clean_b64 = (image_b64 or "").strip()
    if not clean_b64:
        return user_text
    if clean_b64.startswith("data:"):
        data_url = clean_b64
    else:
        safe_mime = image_mime if image_mime.startswith("image/") else "image/jpeg"
        data_url = f"data:{safe_mime};base64,{clean_b64}"
    prompt_text = user_text.strip() or "Analise esta imagem com clareza e profundidade."
    return [
        {"type": "text", "text": prompt_text},
        {"type": "image_url", "image_url": {"url": data_url}},
    ]


def split_text_for_mapreduce(text: str, max_chunks: int = 4, target_chunk_chars: int = 240_000) -> List[str]:
    cleaned = text.strip()
    if not cleaned:
        return []
    if len(cleaned) <= target_chunk_chars or max_chunks <= 1:
        return [cleaned]
    ideal_size = max(1, math.ceil(len(cleaned) / max_chunks))
    chunk_size = max(ideal_size, min(target_chunk_chars, len(cleaned)))
    chunks: List[str] = []
    start = 0
    while start < len(cleaned):
        if len(chunks) >= max_chunks - 1:
            chunks.append(cleaned[start:].strip())
            break
        end = min(len(cleaned), start + chunk_size)
        if end < len(cleaned):
            nl = cleaned.rfind("\n", start, end)
            if nl > start + chunk_size // 2:
                end = nl
        chunks.append(cleaned[start:end].strip())
        start = end
    return [c for c in chunks if c]


class StreamingSentenceChunker:
    """Agrupa tokens em frases naturais curtas para mínima latência até a 1ª palavra no TTS."""

    def __init__(self, min_chars: int = 36, first_min_chars: int = 18, split_first_on_comma: bool = True) -> None:
        self.min_chars = min_chars
        self.first_min_chars = first_min_chars
        self.split_first_on_comma = split_first_on_comma
        self._buf = ""
        self._first_emitted = False

    def push(self, token: str) -> List[str]:
        if not token:
            return []
        self._buf += token
        emitted: List[str] = []
        while True:
            use_comma = (not self._first_emitted and self.split_first_on_comma) or len(self._buf) >= 84
            pattern = _FIRST_SPLIT_RE if use_comma else _SENTENCE_SPLIT_RE
            threshold = self.min_chars if self._first_emitted else self.first_min_chars
            chosen_cut = -1
            for match in pattern.finditer(self._buf):
                cut_idx = match.end()
                candidate = self._buf[:cut_idx].strip()
                if len(candidate) >= threshold or "\n" in match.group(1):
                    chosen_cut = cut_idx
                    break
            if chosen_cut < 0:
                break
            candidate = self._buf[:chosen_cut].strip()
            if candidate:
                emitted.append(candidate)
                self._first_emitted = True
            self._buf = self._buf[chosen_cut:]
        return emitted

    def flush(self) -> Optional[str]:
        tail = self._buf.strip()
        self._buf = ""
        return tail if tail else None


class VADTurnDetector(SileroVadTurnDetector):
    """Compatível com `crash-sv/scribe-silero-vad` (Silero VAD v6 ONNX) + fallback RMS em testes offline."""

    def __init__(
        self,
        sample_rate: int = INPUT_SAMPLE_RATE,
        speech_threshold: float = 0.025,
        silence_hangover_s: float = 0.32,
        min_utterance_s: float = 0.22,
        min_active_speech_s: float = 0.14,
        model_path: Optional[str] = None,
    ) -> None:
        super().__init__(
            model_path=model_path,
            sample_rate=sample_rate,
            silence_hangover_s=silence_hangover_s,
            min_utterance_s=min_utterance_s,
            min_active_speech_s=min_active_speech_s,
            rms_fallback_threshold=speech_threshold,
        )


class ChatbotBackend:
    """Conector unificado de ultra-baixa latência: Gemma 4 (31B MTP / 26B-A4B) + Parakeet PT-BR + Chatterbox PT-BR."""

    def __init__(
        self,
        vllm_url: str = DEFAULT_VLLM_URL,
        llm_model: str = DEFAULT_LLM_MODEL,
        asr_model: str = DEFAULT_ASR_MODEL,
        tts_model: str = DEFAULT_TTS_MODEL,
        tts_sidecar_url: str = DEFAULT_TTS_SIDECAR_URL,
        dtype: str = DEFAULT_DTYPE,
        asr_engine: str = DEFAULT_ASR_ENGINE,
    ) -> None:
        self.vllm_url = vllm_url
        self.llm_model = llm_model
        self.asr_model = asr_model
        self.tts_model = tts_model
        self.tts_sidecar_url = tts_sidecar_url
        self.dtype = dtype
        self.asr_engine = asr_engine
        self._asr_model_obj: Any = None
        self._asr_kind: str = ""
        self._loaded = False

    def ensure_audio_models_loaded(self) -> None:
        if self._loaded:
            return
        use_parakeet = self.asr_engine != "qwen" and (
            "parakeet" in self.asr_model.lower() or self.asr_engine == "parakeet" or os.path.isdir(self.asr_model)
        )
        if use_parakeet:
            import onnx_asr  # type: ignore  # pragma: no cover

            quant = os.environ.get("PARAKEET_QUANT", "int8").strip() or None
            try:
                self._asr_model_obj = onnx_asr.load_model(
                    "nemo-conformer-tdt",
                    self.asr_model,
                    quantization=quant,
                )
            except TypeError:
                self._asr_model_obj = onnx_asr.load_model("nemo-conformer-tdt", self.asr_model)
            self._asr_kind = "parakeet-onnx"
            self._loaded = True
            return

        import torch  # pragma: no cover
        from qwen_asr import Qwen3ASRModel  # pragma: no cover

        device = "cuda:0" if torch.cuda.is_available() else "cpu"
        torch_dtype = torch.bfloat16 if (self.dtype == "bfloat16" and torch.cuda.is_available()) else torch.float32
        self._asr_model_obj = Qwen3ASRModel.from_pretrained(self.asr_model, dtype=torch_dtype, device_map=device)
        self._asr_kind = "qwen-asr"
        self._loaded = True

    def warmup(self) -> None:
        self.ensure_audio_models_loaded()
        import numpy as np  # pragma: no cover

        with suppress(Exception):
            silence = np.zeros(INPUT_SAMPLE_RATE // 2, dtype=np.float32)
            if self._asr_model_obj is not None:
                if self._asr_kind == "parakeet-onnx":
                    self._recognize_parakeet_np(silence)
                else:
                    self._asr_model_obj.transcribe(audio=(silence, INPUT_SAMPLE_RATE), language="Portuguese")

    def _recognize_parakeet_np(self, audio_np: Any) -> str:
        try:
            res = self._asr_model_obj.recognize(audio_np, sample_rate=INPUT_SAMPLE_RATE, language="pt")
        except TypeError:
            res = self._asr_model_obj.recognize(audio_np, sample_rate=INPUT_SAMPLE_RATE)
        if isinstance(res, str):
            return res.strip()
        if isinstance(res, (list, tuple)):
            return " ".join(str(x).strip() for x in res if str(x).strip())
        return str(getattr(res, "text", res) or "").strip()

    async def transcribe_pcm16(self, pcm_bytes: bytes) -> str:
        if not pcm_bytes:
            return ""
        self.ensure_audio_models_loaded()
        import numpy as np  # pragma: no cover

        audio_np = np.frombuffer(pcm_bytes, dtype=np.int16).astype(np.float32) / 32768.0

        def _run() -> str:
            if self._asr_kind == "parakeet-onnx":
                return self._recognize_parakeet_np(audio_np)
            import torch  # pragma: no cover

            with torch.inference_mode():
                results = self._asr_model_obj.transcribe(audio=(audio_np, INPUT_SAMPLE_RATE), language="Portuguese")
                return " ".join(
                    str(getattr(r, "text", "")).strip()
                    for r in results
                    if str(getattr(r, "text", "")).strip()
                )

        return await asyncio.to_thread(_run)

    async def stream_llm_events(
        self,
        messages: List[Dict[str, Any]],
        thinking: bool = False,
        temperature: float = 0.6,
        max_tokens: Optional[int] = None,
    ) -> AsyncIterator[Tuple[str, str]]:
        """Emite pares `('thinking'|'content', delta)` do llama-server com sampling calibrado HauhauCS."""
        if httpx is None:
            raise RuntimeError("httpx é necessário para streaming do servidor LLM.")
        payload: Dict[str, Any] = {
            "model": self.llm_model,
            "messages": messages,
            "temperature": temperature,
            "top_p": 0.9,
            "top_k": 64,
            "min_p": 0.05,
            "repeat_penalty": 1.1,
            "cache_prompt": True,
            "stream": True,
            "chat_template_kwargs": {"enable_thinking": bool(thinking)},
        }
        if max_tokens is not None and int(max_tokens) > 0:
            payload["max_tokens"] = int(max_tokens)
        elif thinking:
            payload["max_tokens"] = 4096
        else:
            payload["max_tokens"] = 2048
        async with httpx.AsyncClient(timeout=240.0) as client:
            async with client.stream("POST", self.vllm_url, json=payload) as response:
                response.raise_for_status()
                async for line in response.aiter_lines():
                    if not line.startswith("data: "):
                        continue
                    data_str = line[6:].strip()
                    if data_str == "[DONE]":
                        break
                    chunk = json.loads(data_str)
                    delta = chunk.get("choices", [{}])[0].get("delta", {})
                    thought = delta.get("reasoning_content")
                    if thought:
                        yield ("thinking", thought)
                    content = delta.get("content")
                    if content:
                        yield ("content", content)

    async def stream_tts_pcm16_24k(self, text_clause: str, voice: str = "fem") -> AsyncIterator[bytes]:
        cleaned = _clean_for_tts(text_clause)
        if not cleaned:
            return
        if self.tts_sidecar_url and httpx is not None:
            pending = bytearray()
            async with httpx.AsyncClient(timeout=60.0) as client:
                async with client.stream(
                    "POST",
                    self.tts_sidecar_url,
                    json={"text": cleaned, "voice": "male" if voice == "male" else "fem", "chunk_size": 6},
                ) as response:
                    response.raise_for_status()
                    async for raw in response.aiter_bytes(chunk_size=4096):
                        if not raw:
                            continue
                        pending.extend(raw)
                        usable = len(pending) - (len(pending) % 2)
                        if usable >= 1920:
                            out = bytes(pending[:usable])
                            del pending[:usable]
                            yield out
            if len(pending) >= 2:
                usable = len(pending) - (len(pending) % 2)
                yield bytes(pending[:usable])
            return

        # Voz neural PT-BR separada do motor de texto (custo zero de GPU paga).
        with suppress(Exception):
            import tempfile
            import edge_tts

            v_id = "pt-BR-AntonioNeural" if voice == "male" else "pt-BR-FranciscaNeural"
            with tempfile.NamedTemporaryFile(suffix=".mp3", delete=False) as tmp:
                tmp_mp3 = tmp.name
            try:
                await edge_tts.Communicate(cleaned, voice=v_id).save(tmp_mp3)
                proc = await asyncio.create_subprocess_exec(
                    "ffmpeg",
                    "-y",
                    "-i",
                    tmp_mp3,
                    "-f",
                    "s16le",
                    "-acodec",
                    "pcm_s16le",
                    "-ac",
                    "1",
                    "-ar",
                    "24000",
                    "-",
                    stdout=asyncio.subprocess.PIPE,
                    stderr=asyncio.subprocess.DEVNULL,
                )
                assert proc.stdout is not None
                while True:
                    chunk = await proc.stdout.read(3840)
                    if not chunk:
                        break
                    yield chunk
                await proc.wait()
            finally:
                with suppress(OSError):
                    os.unlink(tmp_mp3)


async def summarize_long_file_mapreduce(
    file_text: str,
    user_question: str,
    backend: ChatbotBackend,
    max_chunks: int = 4,
) -> str:
    """Fraciona documentos grandes em blocos de ~256K e sintetiza um resumo rico para o turno."""
    chunks = split_text_for_mapreduce(file_text, max_chunks=max_chunks, target_chunk_chars=240_000)
    if len(chunks) <= 1:
        return file_text.strip()

    async def _summarize(idx: int, chunk: str) -> str:
        msgs = [
            {"role": "system", "content": build_chatbot_system_prompt(voice_mode=False)},
            {
                "role": "user",
                "content": (
                    f"Extraia os fatos, argumentos e detalhes essenciais da parte {idx+1}/{len(chunks)} "
                    f"para responder: {user_question}\n\n{chunk}"
                ),
            },
        ]
        parts: List[str] = []
        async for kind, tok in backend.stream_llm_events(msgs, thinking=False, max_tokens=512):
            if kind == "content":
                parts.append(tok)
        return f"[Parte {idx+1}] " + _strip_thought_blocks("".join(parts)).strip()

    summaries = await asyncio.gather(*(_summarize(i, ch) for i, ch in enumerate(chunks)))
    return "\n\n".join(summaries)


class ChatbotLiveSession:
    """Sessão duplex em tempo real (/ws/live) para voz natural sem telefone-chiado + pensamento opcional."""

    def __init__(
        self,
        send_json: Callable[[Dict[str, Any]], Awaitable[None]],
        backend: ChatbotBackend,
        concurrent_turns: bool = True,
    ) -> None:
        self.send_json = send_json
        self.backend = backend
        self.concurrent_turns = concurrent_turns
        self.authed = False
        self.live = False
        self.voice = "fem"
        self.thinking = False
        self.track = "general"
        self.memory_context = ""
        self.vad = VADTurnDetector()
        self.history: List[Dict[str, Any]] = []
        self._pending_image_b64: Optional[str] = None
        self._pending_image_mime: str = "image/jpeg"
        self._pending_ocr_text: str = ""
        self._pending_ocr_engine: str = ""
        self._last_frame_sig: Optional[bytes] = None
        self._turn_lock = asyncio.Lock()
        self._active_turn: Optional[asyncio.Task[None]] = None
        self._turn_seq = 0
        self._active_turn_id = 0
        self._barge_sent_for_turn = False
        self._last_activity_at = asyncio.get_event_loop().time() if False else 0.0

    def _touch_activity(self) -> None:
        import time as _t

        self._last_activity_at = _t.monotonic()

    @property
    def idle_seconds(self) -> float:
        import time as _t

        if self._last_activity_at <= 0.0:
            return 0.0
        return max(0.0, _t.monotonic() - self._last_activity_at)

    @property
    def has_active_turn(self) -> bool:
        return self._active_turn is not None and not self._active_turn.done()

    def _cancel_active_turn(self) -> None:
        if self._active_turn is not None and not self._active_turn.done():
            self._active_turn.cancel()

    def _dispatch(self, coro: Awaitable[None]) -> Optional[Awaitable[None]]:
        if self.concurrent_turns:
            self._active_turn = asyncio.create_task(coro)  # type: ignore[arg-type]
            return None
        return coro

    async def handle_message(self, raw_text: str) -> None:
        try:
            msg = json.loads(raw_text)
        except json.JSONDecodeError:
            await self.send_json({"type": "error", "code": "bad_message", "message": "JSON inválido."})
            return

        msg_type = msg.get("type")
        if msg_type == "auth":
            self.authed = True
            await self.send_json({"type": "ready"})
            return
        if msg_type == "ping":
            await self.send_json({"type": "pong"})
            return
        if not self.authed:
            await self.send_json({"type": "error", "code": "unauthorized", "message": "Autentique primeiro."})
            return

        if msg_type == "start_live":
            self._touch_activity()
            self.live = True
            self.voice = "male" if msg.get("voice") == "male" else "fem"
            self.thinking = bool(msg.get("thinking", False))
            self.track = str(msg.get("track") or "general").strip().lower()
            self.memory_context = str(msg.get("memory_context") or "").strip()
            self.history = [{
                "role": "system",
                "content": build_chatbot_system_prompt(
                    voice_mode=True,
                    track=self.track,
                    memory_context=self.memory_context,
                    has_vision=True,
                ),
            }]
            await self.send_json({"type": "status", "text": "Tutor pronto."})
            await self.send_json({"type": "live_started", "voice": self.voice, "track": self.track})
            return

        if msg_type == "stop":
            self.live = False
            self.vad.reset()
            self._pending_image_b64 = None
            self._pending_ocr_text = ""
            self._pending_ocr_engine = ""
            self._last_frame_sig = None
            self._cancel_active_turn()
            await self.send_json({"type": "live_stopped", "reason": "user"})
            return

        if not self.live:
            return

        if msg_type == "config_update":
            if "voice" in msg:
                self.voice = "male" if msg.get("voice") == "male" else "fem"
            if "thinking" in msg:
                self.thinking = bool(msg.get("thinking"))
            if "track" in msg or "memory_context" in msg:
                if "track" in msg:
                    self.track = str(msg.get("track") or "general").strip().lower()
                if "memory_context" in msg:
                    self.memory_context = str(msg.get("memory_context") or "").strip()
                if self.history and self.history[0].get("role") == "system":
                    self.history[0]["content"] = build_chatbot_system_prompt(
                        voice_mode=True,
                        track=self.track,
                        memory_context=self.memory_context,
                        has_vision=True,
                    )
            return

        if msg_type == "barge_in":
            if not self._barge_sent_for_turn and (self._active_turn is not None and not self._active_turn.done()):
                self._barge_sent_for_turn = True
                self._cancel_active_turn()
                await self.send_json({"type": "interrupted", "turn_id": self._active_turn_id})
            return

        if msg_type == "image_frame":
            img = msg.get("data", "")
            if isinstance(img, str) and 0 < len(img) <= MAX_IMAGE_B64_CHARS:
                force = bool(msg.get("force", False))
                proactive = bool(msg.get("proactive", False))
                # Frame-diff barato em CPU: ignora frames idênticos no modo tripé
                if not force:
                    with suppress(Exception):
                        sig = compute_frame_signature(decode_image_b64(img))
                        diff = frame_diff_ratio(self._last_frame_sig, sig)
                        if sig is not None and self._last_frame_sig is not None and diff < 0.025:
                            return
                        self._last_frame_sig = sig
                self._pending_image_b64 = img
                mime = str(msg.get("mime", "image/jpeg"))
                self._pending_image_mime = mime if mime.startswith("image/") else "image/jpeg"
                if msg.get("ocr_text"):
                    self._pending_ocr_text = str(msg.get("ocr_text", ""))
                    self._pending_ocr_engine = str(msg.get("ocr_engine", ""))
                if proactive and (self._active_turn is None or self._active_turn.done()):
                    pending = self._dispatch(
                        self._run_turn(
                            str(msg.get("prompt") or "Observe a atualização do meu caderno e dê um feedback curto e preciso."),
                            speak=True,
                        )
                    )
                    if pending is not None:
                        await pending
                else:
                    await self.send_json({"type": "status", "text": "Quadro atualizado."})
            return

        if msg_type == "audio_chunk":
            b64 = msg.get("data", "")
            if isinstance(b64, str) and 0 < len(b64) <= MAX_AUDIO_B64_CHARS:
                try:
                    pcm = base64.b64decode(b64, validate=True)
                except ValueError:
                    return
                utterance = self.vad.feed(pcm)
                if self.vad.is_strong_speech or utterance:
                    self._touch_activity()
                if (
                    self._active_turn is not None
                    and not self._active_turn.done()
                    and self.vad.is_strong_speech
                    and not self._barge_sent_for_turn
                ):
                    self._barge_sent_for_turn = True
                    self._cancel_active_turn()
                    await self.send_json({"type": "interrupted", "turn_id": self._active_turn_id})
                if utterance:
                    if self._active_turn is not None and not self._active_turn.done() and not self._barge_sent_for_turn:
                        self._barge_sent_for_turn = True
                        self._cancel_active_turn()
                        await self.send_json({"type": "interrupted", "turn_id": self._active_turn_id})
                    pending = self._dispatch(self._process_utterance(utterance))
                    if pending is not None:
                        await pending
            return

        if msg_type == "user_transcript":
            self._touch_activity()
            text = str(msg.get("text", "")).strip()[:MAX_MSG_CHARS]
            inline_img = msg.get("image_b64")
            inline_mime = str(msg.get("image_mime", "image/jpeg"))
            speak = bool(msg.get("speak", True))
            if "voice" in msg:
                self.voice = "male" if msg.get("voice") == "male" else "fem"
            if "thinking" in msg:
                self.thinking = bool(msg.get("thinking"))
            if isinstance(inline_img, str) and 0 < len(inline_img) <= MAX_IMAGE_B64_CHARS:
                self._pending_image_b64 = inline_img
                self._pending_image_mime = inline_mime if inline_mime.startswith("image/") else "image/jpeg"
            if text or self._pending_image_b64:
                effective_text = text or "Analise esta imagem com clareza."
                pending = self._dispatch(self._run_turn(effective_text, speak=speak))
                if pending is not None:
                    await pending

    async def _process_utterance(self, pcm_bytes: bytes) -> None:
        text = await self.backend.transcribe_pcm16(pcm_bytes)
        if text and not is_asr_hallucination(text, pcm_bytes):
            await self._run_turn(text, speak=True)

    async def _run_turn(self, user_text: str, speak: bool = True) -> None:
        full_reply = ""
        tts_task: Optional[asyncio.Task[None]] = None
        try:
            async with self._turn_lock:
                if not self.live:
                    return

                self._turn_seq += 1
                turn_id = self._turn_seq
                self._active_turn_id = turn_id
                self._barge_sent_for_turn = False
                await self.send_json({"type": "turn_started", "turn_id": turn_id})

                img_b64 = self._pending_image_b64
                img_mime = self._pending_image_mime
                ocr_text = self._pending_ocr_text
                ocr_engine = self._pending_ocr_engine
                self._pending_image_b64 = None
                self._pending_ocr_text = ""
                self._pending_ocr_engine = ""

                subtitle_user = f"[Foto] {user_text}" if img_b64 else user_text
                await self.send_json({"type": "user_subtitle", "turn_id": turn_id, "text": subtitle_user})

                request_messages = [dict(m) for m in self.history]
                if ocr_text and request_messages and request_messages[0].get("role") == "system":
                    request_messages[0]["content"] = build_chatbot_system_prompt(
                        voice_mode=True,
                        track=self.track,
                        memory_context=self.memory_context,
                        has_vision=bool(img_b64),
                        ocr_text=ocr_text,
                        ocr_engine=ocr_engine,
                    )
                request_messages.append({
                    "role": "user",
                    "content": build_multimodal_user_content(user_text, img_b64, img_mime),
                })
                self.history.append({"role": "user", "content": subtitle_user})

                tts_queue: asyncio.Queue[Optional[str]] = asyncio.Queue()

                async def _tts_consumer() -> None:
                    while True:
                        clause = await tts_queue.get()
                        if clause is None or not self.live:
                            break
                        async for pcm in self.backend.stream_tts_pcm16_24k(clause, voice=self.voice):
                            if pcm and self.live:
                                await self.send_json({
                                    "type": "audio_chunk",
                                    "turn_id": turn_id,
                                    "data": base64.b64encode(pcm).decode("ascii"),
                                })

                if speak:
                    tts_task = asyncio.create_task(_tts_consumer())

                chunker = StreamingSentenceChunker()
                thinking_acc = ""
                raw_reply = ""
                emitted_len = 0
                # No modo ao vivo, respeita `self.thinking` (não força cadeia lenta em cada frame de câmera!)
                use_thinking = bool(self.thinking)
                live_max_tokens = 1536 if use_thinking else 420

                async for kind, token in self.backend.stream_llm_events(
                    request_messages,
                    thinking=use_thinking,
                    max_tokens=live_max_tokens,
                ):
                    if not self.live:
                        break
                    if kind == "thinking":
                        thinking_acc += token
                        await self.send_json({"type": "model_thinking", "turn_id": turn_id, "text": thinking_acc})
                        continue
                    raw_reply += token
                    visible = strip_partial_boxes_tag(_strip_thought_blocks(raw_reply))
                    new_visible = visible[emitted_len:]
                    emitted_len = len(visible)
                    full_reply = visible
                    await self.send_json({"type": "model_subtitle", "turn_id": turn_id, "text": visible})
                    if speak and new_visible:
                        for clause in chunker.push(new_visible):
                            await tts_queue.put(clause)

                clean_final, highlights = extract_visual_highlights(_strip_thought_blocks(raw_reply))
                if clean_final:
                    full_reply = clean_final
                if highlights and self.live:
                    await self.send_json({"type": "visual_highlights", "turn_id": turn_id, "items": highlights})

                tail = chunker.flush()
                if speak and tail and self.live:
                    await tts_queue.put(tail)

                if tts_task is not None:
                    await tts_queue.put(None)
                    await tts_task

                if full_reply.strip():
                    self.history.append({"role": "assistant", "content": full_reply.strip()})
                if self.live:
                    done_payload: Dict[str, Any] = {
                        "type": "turn_complete",
                        "turn_id": turn_id,
                        "user_text": subtitle_user,
                        "thinking": thinking_acc.strip(),
                        "reply": full_reply.strip(),
                    }
                    if highlights:
                        done_payload["highlights"] = highlights
                    await self.send_json(done_payload)
        except asyncio.CancelledError:
            if tts_task is not None and not tts_task.done():
                tts_task.cancel()
            if full_reply.strip():
                self.history.append({"role": "assistant", "content": full_reply.strip()})


def create_app(
    backend: Optional[ChatbotBackend] = None,
    gpu_controller: Optional[KaggleGpuController] = None,
) -> Any:
    if FastAPI is None:  # pragma: no cover
        raise RuntimeError("Instale fastapi e pydantic.")

    app = FastAPI(title="Chatbot Kaggle Gemma 4 31B Heretic", version="2.0.0")
    srv = backend or ChatbotBackend()
    ctrl = gpu_controller or KaggleGpuController()

    @app.get("/health")
    async def health() -> JSONResponse:
        provider = os.environ.get("CHATBOT_PROVIDER", "kaggle-2x-t4").strip() or "kaggle-2x-t4"
        brain_repo = os.environ.get(
            "CHATBOT_BRAIN_REPO",
            "https://huggingface.co/HauhauCS/Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-MTP",
        )
        return JSONResponse({
            "status": "ok",
            "app": "Chatbot",
            "provider": provider,
            "role": os.environ.get("CHATBOT_SERVICE_ROLE", "chat-main"),
            "gpu": "NVIDIA L40S (48 GB VRAM)" if "modal" in provider else "2x NVIDIA T4 (32 GB VRAM)",
            "kaggle_llm_url": normalize_kaggle_base_url(srv.vllm_url),
            "brain": srv.llm_model,
            "ear": srv.asr_model,
            "mouth": srv.tts_model,
            "vad": "crash-sv/scribe-silero-vad",
            "repos": {
                "brain": brain_repo,
                "live_brain": "https://huggingface.co/HauhauCS/Gemma4-26B-A4B-Uncensored-HauhauCS-Balanced",
                "vad": "https://huggingface.co/crash-sv/scribe-silero-vad",
                "ear": "https://huggingface.co/alefiury/parakeet-tdt-0.6b-v3-ptBR-TAGARELA-onnx",
                "mouth": "https://huggingface.co/ResembleAI/Chatterbox-Multilingual-pt-br",
                "ocr_specialist": "https://huggingface.co/datalab-to/chandra-ocr-2",
            },
            "thinking_supported": True,
            "visual_highlights_supported": True,
            "voices": ["fem", "male"],
        })

    @app.get("/gpu/status")
    async def gpu_status() -> JSONResponse:
        return JSONResponse(await ctrl.check_status())

    @app.post("/gpu/config")
    async def gpu_config(body: GpuConfigRequest) -> JSONResponse:
        res = ctrl.update_config(
            kaggle_llm_url=body.kaggle_llm_url,
            control_token=body.control_token,
            kaggle_username=body.kaggle_username,
            kaggle_key=body.kaggle_key,
            kernel_slug=body.kernel_slug,
        )
        srv.vllm_url = normalize_llm_completions_url(res["kaggle_llm_url"])
        return JSONResponse(res)

    @app.post("/gpu/start")
    async def gpu_start() -> JSONResponse:
        return JSONResponse(ctrl.start_gpu())

    @app.post("/gpu/stop")
    async def gpu_stop(body: Optional[GpuStopRequest] = None) -> JSONResponse:
        return JSONResponse(await ctrl.stop_gpu(body.token if body else ""))

    @app.post("/transcribe")
    async def transcribe(body: TranscribeRequest) -> JSONResponse:
        b64 = body.audio_b64.strip()
        if not b64 or len(b64) > MAX_AUDIO_B64_CHARS * 4:
            return JSONResponse({"text": ""})
        try:
            pcm = base64.b64decode(b64, validate=True)
        except ValueError:
            return JSONResponse({"text": ""})
        min_rms = 0.009 if body.streaming else 0.012
        if pcm16_rms(pcm) < min_rms:
            return JSONResponse({"text": ""})
        text = await srv.transcribe_pcm16(pcm)
        if is_asr_hallucination(text, pcm, streaming=body.streaming):
            return JSONResponse({"text": ""})
        return JSONResponse({"text": text.strip()})

    @app.post("/synthesize")
    async def synthesize(body: SynthesizeRequest) -> StreamingResponse:
        async def _audio() -> AsyncIterator[bytes]:
            for clause in _split_plain_clauses(body.text):
                async for pcm in srv.stream_tts_pcm16_24k(clause, voice=body.voice):
                    yield pcm

        return StreamingResponse(_audio(), media_type="application/octet-stream")

    @app.post("/chat/stream")
    async def chat_stream(body: ChatStreamRequest) -> StreamingResponse:
        async def _sse() -> AsyncIterator[str]:
            has_img = bool((body.image_b64 or "").strip())
            sys_prompt = build_chatbot_system_prompt(
                voice_mode=False,
                track=body.track,
                memory_context=body.memory_context or "",
                has_vision=has_img,
                ocr_text=body.ocr_text or "",
                ocr_engine=body.ocr_engine or "",
            )
            msgs: List[Dict[str, Any]] = [{"role": "system", "content": sys_prompt}]
            for item in body.messages[-20:]:
                role = str(item.get("role", "user"))
                if role not in ("user", "assistant"):
                    continue
                msgs.append({"role": role, "content": str(item.get("content", ""))})

            if msgs and msgs[-1]["role"] == "user":
                user_text = str(msgs[-1]["content"])
                if body.file_text:
                    condensed = await summarize_long_file_mapreduce(body.file_text, user_text or "Resuma", srv)
                    fname = body.file_name or "documento"
                    user_text = f"[Arquivo anexado: {fname}]\n{condensed}\n\n{user_text}".strip()
                msgs[-1]["content"] = build_multimodal_user_content(user_text, body.image_b64, body.image_mime)

            try:
                raw_content = ""
                sent_len = 0
                async for kind, delta in srv.stream_llm_events(
                    msgs,
                    thinking=bool(body.thinking),
                    max_tokens=body.max_tokens,
                ):
                    if kind == "thinking":
                        yield f"data: {json.dumps({'type': 'thinking', 'delta': delta}, ensure_ascii=False)}\n\n"
                        continue
                    raw_content += delta
                    visible = strip_partial_boxes_tag(raw_content)
                    new_piece = visible[sent_len:]
                    sent_len = len(visible)
                    if new_piece:
                        yield f"data: {json.dumps({'type': 'content', 'delta': new_piece}, ensure_ascii=False)}\n\n"
                _, highlights = extract_visual_highlights(raw_content)
                if highlights:
                    yield f"data: {json.dumps({'type': 'highlights', 'items': highlights}, ensure_ascii=False)}\n\n"
                yield f"data: {json.dumps({'type': 'done'})}\n\n"
            except Exception as exc:
                yield f"data: {json.dumps({'type': 'error', 'delta': f'Falha no motor Gemma 4: {exc}'}, ensure_ascii=False)}\n\n"

        return StreamingResponse(_sse(), media_type="text/event-stream")

    @app.websocket("/ws/voice-loop")
    async def ws_voice_loop(ws: WebSocket) -> None:
        """Compatível com o PWA mãos-livres (Silero VAD + audio_utterance + barge_in + camera frame)."""
        await ws.accept()
        history: List[Dict[str, Any]] = []
        voice = "fem"
        thinking = False
        track = "general"
        memory_ctx = ""
        pending_img: Optional[str] = None
        turn_seq = 0
        active_task: Optional[asyncio.Task[None]] = None
        import time as _t
        last_activity = _t.monotonic()

        async def _pwa_idle_watchdog() -> None:
            while True:
                await asyncio.sleep(5.0)
                if LIVE_IDLE_SLEEP_SECONDS <= 0:
                    continue
                busy = active_task is not None and not active_task.done()
                if not busy and (_t.monotonic() - last_activity) >= LIVE_IDLE_SLEEP_SECONDS:
                    with suppress(Exception):
                        await _send({
                            "type": "live_stopped",
                            "reason": "idle_sleep",
                            "message": f"Voz pausada após {int(LIVE_IDLE_SLEEP_SECONDS)}s de silêncio ($0,00 GPU).",
                        })
                    with suppress(Exception):
                        await ws.close(code=1000, reason="idle_sleep")
                    return

        pwa_watchdog = asyncio.create_task(_pwa_idle_watchdog())

        async def _send(payload: Dict[str, Any]) -> None:
            await ws.send_text(json.dumps(payload, ensure_ascii=False))

        async def _run_pwa_turn(user_text: str, img_b64: Optional[str], tid: int) -> None:
            nonlocal history
            if not history:
                history.append({
                    "role": "system",
                    "content": build_chatbot_system_prompt(
                        voice_mode=True, track=track, memory_context=memory_ctx, has_vision=True
                    ),
                })
            await _send({"type": "turn_started", "turn_id": tid})
            await _send({"type": "user_transcript", "turn_id": tid, "text": user_text})
            req_msgs = [dict(m) for m in history]
            req_msgs.append({"role": "user", "content": build_multimodal_user_content(user_text, img_b64, "image/jpeg")})
            history.append({"role": "user", "content": user_text})

            chunker = StreamingSentenceChunker()
            raw_reply = ""
            think_acc = ""
            sent_len = 0
            try:
                async for kind, delta in srv.stream_llm_events(req_msgs, thinking=bool(thinking or img_b64)):
                    if kind == "thinking":
                        think_acc += delta
                        await _send({"type": "model_thinking", "turn_id": tid, "delta": delta})
                        continue
                    raw_reply += delta
                    vis = strip_partial_boxes_tag(_strip_thought_blocks(raw_reply))
                    piece = vis[sent_len:]
                    sent_len = len(vis)
                    if piece:
                        await _send({"type": "model_delta", "turn_id": tid, "delta": piece})
                        for clause in chunker.push(piece):
                            async for pcm in srv.stream_tts_pcm16_24k(clause, voice=voice):
                                if pcm:
                                    await _send({"type": "audio_chunk", "turn_id": tid, "data": base64.b64encode(pcm).decode("ascii")})
                tail = chunker.flush()
                if tail:
                    async for pcm in srv.stream_tts_pcm16_24k(tail, voice=voice):
                        if pcm:
                            await _send({"type": "audio_chunk", "turn_id": tid, "data": base64.b64encode(pcm).decode("ascii")})
                clean_reply, highlights = extract_visual_highlights(_strip_thought_blocks(raw_reply))
                if highlights:
                    await _send({"type": "visual_highlights", "turn_id": tid, "items": highlights})
                if clean_reply:
                    history.append({"role": "assistant", "content": clean_reply})
                await _send({
                    "type": "turn_complete",
                    "turn_id": tid,
                    "user_text": user_text,
                    "thinking": think_acc.strip(),
                    "reply": clean_reply,
                })
            except asyncio.CancelledError:
                pass

        try:
            while True:
                msg = json.loads(await ws.receive_text())
                mt = msg.get("type")
                if mt == "ping":
                    await _send({"type": "pong"})
                elif mt == "start":
                    voice = "male" if msg.get("voice") == "male" else "fem"
                    thinking = msg.get("mode") == "thinking" or bool(msg.get("thinking", False))
                    track = str(msg.get("track") or "general").strip().lower()
                    memory_ctx = str(msg.get("memory_context") or "").strip()
                    history = [{
                        "role": "system",
                        "content": build_chatbot_system_prompt(
                            voice_mode=True, track=track, memory_context=memory_ctx, has_vision=True
                        ),
                    }]
                    await _send({"type": "ready"})
                elif mt == "image_frame":
                    data = msg.get("data")
                    if isinstance(data, str) and 0 < len(data) <= MAX_IMAGE_B64_CHARS:
                        pending_img = data
                elif mt == "barge_in":
                    if active_task and not active_task.done():
                        active_task.cancel()
                    await _send({"type": "interrupted", "turn_id": turn_seq})
                elif mt == "stop":
                    if active_task and not active_task.done():
                        active_task.cancel()
                    await _send({"type": "live_stopped"})
                    break
                elif mt == "audio_utterance":
                    last_activity = _t.monotonic()
                    if "voice" in msg:
                        voice = "male" if msg.get("voice") == "male" else "fem"
                    if "mode" in msg:
                        thinking = msg.get("mode") == "thinking"
                    if "track" in msg:
                        track = str(msg.get("track") or "general").strip().lower()
                    b64 = str(msg.get("audio_b64") or "")
                    pcm = base64.b64decode(b64) if b64 else b""
                    text = await srv.transcribe_pcm16(pcm) if pcm else ""
                    if not text or is_asr_hallucination(text, pcm):
                        await _send({"type": "turn_empty"})
                        continue
                    if active_task and not active_task.done():
                        active_task.cancel()
                    turn_seq += 1
                    img_now = msg.get("image_b64") or pending_img
                    pending_img = None
                    active_task = asyncio.create_task(_run_pwa_turn(text.strip(), img_now, turn_seq))
        except WebSocketDisconnect:
            pass
        finally:
            pwa_watchdog.cancel()
            if active_task and not active_task.done():
                active_task.cancel()
            with suppress(Exception):
                await ws.close()

    @app.websocket("/ws/live")
    async def ws_live(ws: WebSocket) -> None:
        await ws.accept()

        async def _send(payload: Dict[str, Any]) -> None:
            await ws.send_text(json.dumps(payload, ensure_ascii=False))

        session = ChatbotLiveSession(_send, srv, concurrent_turns=True)
        session._touch_activity()

        async def _idle_watchdog() -> None:
            while True:
                await asyncio.sleep(5.0)
                if LIVE_IDLE_SLEEP_SECONDS <= 0:
                    continue
                if session.live and not session.has_active_turn and session.idle_seconds >= LIVE_IDLE_SLEEP_SECONDS:
                    session.live = False
                    session._cancel_active_turn()
                    with suppress(Exception):
                        await _send({
                            "type": "live_stopped",
                            "reason": "idle_sleep",
                            "message": f"Modo ao vivo pausado após {int(LIVE_IDLE_SLEEP_SECONDS)}s de silêncio para zerar custo de GPU ($0,00).",
                        })
                    with suppress(Exception):
                        await ws.close(code=1000, reason="idle_sleep")
                    return

        watchdog_task = asyncio.create_task(_idle_watchdog())
        try:
            while True:
                raw = await ws.receive_text()
                await session.handle_message(raw)
        except WebSocketDisconnect:
            pass
        except Exception as exc:
            with suppress(Exception):
                await _send({"type": "error", "code": "server_error", "message": str(exc)})
        finally:
            watchdog_task.cancel()
            session.live = False
            session._cancel_active_turn()
            with suppress(Exception):
                await ws.close()

    return app


def _split_plain_clauses(text: str) -> List[str]:
    chunker = StreamingSentenceChunker()
    out = chunker.push(text)
    tail = chunker.flush()
    if tail:
        out.append(tail)
    return out
