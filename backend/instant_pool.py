"""Provedor Instant Pool (< 1s TTFT · $0,00 ocioso) + Edge-TTS Neural PT-BR em CPU.

Substitui o cold start de ~36s de GPUs dedicadas (Modal/Kaggle) por redes de
GPUs ociosas / pools quentes compartilhados compatíveis com OpenAI (`/chat/completions`):
  1. Chutes.ai (Bittensor Subnet 64 — Gemma 4 31B Heretic sem censura, direto na raiz)
  2. NVIDIA NIM Grátis ($0,00 · 40 RPM sem cartão · google/gemma-4-31b)
  3. Google AI Studio Grátis ($0,00 · 256K ctx · gemma-4-31b-it)
  4. OpenRouter Grátis ($0,00 · 262K ctx · google/gemma-4-31b-it:free)
  5. NanoGPT Heretic (Gemma 4 31B Heretic TEE sem censura)
  6. Custom OpenAI-compatible (qualquer URL /v1 + chave + modelo)

E sintetiza voz brasileira natural (24 kHz PCM16) 100% em CPU via Edge-TTS + miniaudio
($0,00 GPU, zero ffmpeg, zero despertar de GPU Modal).
"""

from __future__ import annotations

import asyncio
import io
import json
import math
import os
import re
import struct
import wave
from contextlib import suppress
from dataclasses import dataclass
from typing import Any, AsyncIterator, Dict, List, Optional, Tuple

import httpx

from fsrs7_engine import build_stanford_tutor_prompt
from vision_preprocess import extract_visual_highlights, strip_partial_boxes_tag

INSTANT_POOL_PRESETS: Dict[str, Dict[str, Any]] = {
    "chutes": {
        "id": "chutes",
        "label": "Chutes.ai · Sem Censura TEE (1M + Visão)",
        "short_label": "Chutes Sem Censura",
        "api_base": "https://llm.chutes.ai/v1",
        "model": "dealignai/DeepSeek-V4.1-Flash-1017-UNCENSORED-TEE",
        "env_key": "CHUTES_API_KEY",
        "free": False,
        "uncensored": True,
        "signup_url": "https://chutes.ai",
        "cost_hint": "US$ 0,25/1M in (cache $0,025) · 1M ctx + Visão · $0 parado",
    },
    "chutes_gemma4": {
        "id": "chutes_gemma4",
        "label": "Chutes.ai · Gemma 4 31B Turbo TEE",
        "short_label": "Chutes Gemma 4",
        "api_base": "https://llm.chutes.ai/v1",
        "model": "google/gemma-4-31B-turbo-TEE",
        "env_key": "CHUTES_API_KEY",
        "free": False,
        "uncensored": False,
        "signup_url": "https://chutes.ai",
        "cost_hint": "US$ 0,12/1M in · US$ 0,37/1M out · Visão · $0 parado",
    },
    "nvidia": {
        "id": "nvidia",
        "label": "NVIDIA NIM Grátis ($0 · 40 RPM)",
        "short_label": "NVIDIA Grátis",
        "api_base": "https://integrate.api.nvidia.com/v1",
        "model": "google/gemma-4-31b",
        "env_key": "NVIDIA_API_KEY",
        "free": True,
        "uncensored": False,
        "signup_url": "https://build.nvidia.com",
        "cost_hint": "$0,00 · 40 req/min · sem cartão de crédito",
    },
    "gemini": {
        "id": "gemini",
        "label": "Google AI Studio Grátis ($0)",
        "short_label": "Google Grátis",
        "api_base": "https://generativelanguage.googleapis.com/v1beta/openai",
        "model": "gemma-4-31b-it",
        "env_key": "GEMINI_API_KEY",
        "free": True,
        "uncensored": False,
        "signup_url": "https://aistudio.google.com/apikey",
        "cost_hint": "$0,00 · 256K contexto · sem cartão de crédito",
    },
    "openrouter": {
        "id": "openrouter",
        "label": "OpenRouter Grátis ($0 · 262K)",
        "short_label": "OpenRouter Grátis",
        "api_base": "https://openrouter.ai/api/v1",
        "model": "google/gemma-4-31b-it:free",
        "env_key": "OPENROUTER_API_KEY",
        "free": True,
        "uncensored": False,
        "signup_url": "https://openrouter.ai/keys",
        "cost_hint": "$0,00 · pool gratuito OpenRouter",
    },
    "nanogpt": {
        "id": "nanogpt",
        "label": "NanoGPT · Gemma 4 31B Heretic (<1s · $0 parado)",
        "short_label": "Gemma 4 Heretic",
        "api_base": "https://nano-gpt.com/api/v1",
        "model": "Gemma-4-31B-Gembrain-uncensored-heretic",
        "live_model": "gemma-4-26b-a4b-it-chimeraxheretic",
        "env_key": "NANOGPT_API_KEY",
        "free": False,
        "uncensored": True,
        "signup_url": "https://nano-gpt.com",
        "cost_hint": "US$ 0,306/1M (Live US$ 0,12/1M) · Visão + Heretic · $0 parado",
    },
    "custom": {
        "id": "custom",
        "label": "Pool OpenAI Customizado",
        "short_label": "Custom /v1",
        "api_base": "",
        "model": "",
        "env_key": "LLM_API_KEY",
        "free": False,
        "uncensored": False,
        "signup_url": "",
        "cost_hint": "Qualquer endpoint /v1 compatível com OpenAI",
    },
}

_AUTO_DETECT_ORDER: Tuple[str, ...] = ("chutes", "nvidia", "gemini", "openrouter", "nanogpt")
_MARKDOWN_CLEAN_RE = re.compile(r"[*`#_~]+")
_THOUGHT_TAG_OPEN = ("<|channel>thought", "<think>")
_THOUGHT_TAG_CLOSE = ("<channel|>", "</think>")


@dataclass(frozen=True)
class PoolConfig:
    provider: str
    api_base: str
    api_key: str
    model: str
    live_api_base: str = ""
    live_model: str = ""

    @property
    def active(self) -> bool:
        return bool(self.api_base.strip() and self.api_key.strip() and self.model.strip())

    @property
    def effective_live_api_base(self) -> str:
        return _normalize_api_base(self.live_api_base) or self.api_base

    @property
    def effective_live_model(self) -> str:
        return self.live_model.strip() or self.model

    def for_live(self) -> "PoolConfig":
        return PoolConfig(
            provider=self.provider,
            api_base=self.effective_live_api_base,
            api_key=self.api_key,
            model=self.effective_live_model,
            live_api_base=self.live_api_base,
            live_model=self.live_model,
        )

    @property
    def label(self) -> str:
        preset = INSTANT_POOL_PRESETS.get(self.provider)
        return str(preset["label"]) if preset else f"Instant Pool ({self.provider})"

    @property
    def short_label(self) -> str:
        preset = INSTANT_POOL_PRESETS.get(self.provider)
        return str(preset["short_label"]) if preset else self.provider

    def public_dict(self) -> Dict[str, Any]:
        """Retorna metadados públicos sem NUNCA expor a API key."""
        preset = INSTANT_POOL_PRESETS.get(self.provider, {})
        return {
            "provider": self.provider,
            "label": self.label,
            "short_label": self.short_label,
            "api_base": self.api_base,
            "model": self.model,
            "live_api_base": self.effective_live_api_base,
            "live_model": self.effective_live_model,
            "api_key_configured": bool(self.api_key),
            "free": bool(preset.get("free", False)),
            "uncensored": bool(preset.get("uncensored", False)),
        }


def _normalize_api_base(raw: str) -> str:
    clean = (raw or "").strip().rstrip("/")
    if not clean:
        return ""
    if clean.endswith("/chat/completions"):
        clean = clean[: -len("/chat/completions")].rstrip("/")
    return clean


class InstantPoolManager:
    """Resolve configuração de Pool Instantâneo (env vars -> runtime -> per-request)."""

    def __init__(self) -> None:
        self._runtime_provider: str = ""
        self._runtime_base: str = ""
        self._runtime_key: str = ""
        self._runtime_model: str = ""
        self.turns_served: int = 0

    def update_runtime(
        self,
        *,
        provider: Optional[str] = None,
        api_base: Optional[str] = None,
        api_key: Optional[str] = None,
        model: Optional[str] = None,
    ) -> PoolConfig:
        if provider is not None:
            p = provider.strip().lower()
            if p in ("", "modal", "kaggle", "off", "none"):
                self._runtime_provider = p
                if p in ("modal", "kaggle", "off", "none"):
                    self._runtime_base = ""
                    self._runtime_key = ""
                    self._runtime_model = ""
            else:
                self._runtime_provider = p
        if api_base is not None:
            self._runtime_base = _normalize_api_base(api_base)
        if api_key is not None:
            self._runtime_key = api_key.strip()
        if model is not None:
            self._runtime_model = model.strip()
        return self.resolve()

    def resolve(
        self,
        *,
        req_provider: Optional[str] = None,
        req_base: Optional[str] = None,
        req_key: Optional[str] = None,
        req_model: Optional[str] = None,
    ) -> PoolConfig:
        # 1. Se a requisição explicitamente pediu Modal/Kaggle, respeita
        rp = (req_provider or "").strip().lower()
        if rp in ("modal", "kaggle"):
            return PoolConfig(provider=rp, api_base="", api_key="", model="")

        # 2. Override per-request (sobrevive a restarts do Render free tier!)
        if (req_key or "").strip():
            prov = rp if rp in INSTANT_POOL_PRESETS else ("custom" if (req_base or "").strip() else "chutes")
            preset = INSTANT_POOL_PRESETS.get(prov, {})
            base = _normalize_api_base(req_base or "") or str(preset.get("api_base") or "")
            model = (req_model or "").strip() or str(preset.get("model") or "")
            return PoolConfig(
                provider=prov,
                api_base=base,
                api_key=(req_key or "").strip(),
                model=model,
                live_model=str(preset.get("live_model") or ""),
            )

        # 3. Runtime (configurado via POST /gpu/config)
        if self._runtime_provider in ("modal", "kaggle"):
            return PoolConfig(provider=self._runtime_provider, api_base="", api_key="", model="")
        if self._runtime_key:
            prov = self._runtime_provider if self._runtime_provider in INSTANT_POOL_PRESETS else "custom"
            preset = INSTANT_POOL_PRESETS.get(prov, {})
            base = self._runtime_base or str(preset.get("api_base") or "")
            model = self._runtime_model or str(preset.get("model") or "")
            return PoolConfig(
                provider=prov,
                api_base=base,
                api_key=self._runtime_key,
                model=model,
                live_model=str(preset.get("live_model") or ""),
            )

        # 4. Variáveis de ambiente explícitas (LLM_PROVIDER + LLM_API_KEY)
        env_prov = os.environ.get("LLM_PROVIDER", "").strip().lower()
        if env_prov in ("modal", "kaggle"):
            return PoolConfig(provider=env_prov, api_base="", api_key="", model="")

        env_key = os.environ.get("LLM_API_KEY", "").strip()
        env_base = _normalize_api_base(os.environ.get("LLM_API_BASE", ""))
        env_model = os.environ.get("LLM_MODEL", "").strip()
        env_live_base = _normalize_api_base(os.environ.get("LLM_LIVE_API_BASE", ""))
        env_live_model = os.environ.get("LLM_LIVE_MODEL", "").strip()
        if env_key:
            prov = env_prov if env_prov in INSTANT_POOL_PRESETS else ("custom" if env_base else "chutes")
            preset = INSTANT_POOL_PRESETS.get(prov, {})
            return PoolConfig(
                provider=prov,
                api_base=env_base or str(preset.get("api_base") or ""),
                api_key=env_key,
                model=env_model or str(preset.get("model") or ""),
                live_api_base=env_live_base,
                live_model=env_live_model or str(preset.get("live_model") or ""),
            )

        # 5. Auto-detecção por chave dedicada no ambiente (CHUTES_API_KEY -> NVIDIA_API_KEY -> ...)
        if env_prov in INSTANT_POOL_PRESETS:
            preset = INSTANT_POOL_PRESETS[env_prov]
            k = os.environ.get(str(preset["env_key"]), "").strip()
            if k:
                return PoolConfig(
                    provider=env_prov,
                    api_base=env_base or str(preset["api_base"]),
                    api_key=k,
                    model=env_model or str(preset["model"]),
                    live_api_base=env_live_base,
                    live_model=env_live_model or str(preset.get("live_model") or ""),
                )

        for pid in _AUTO_DETECT_ORDER:
            preset = INSTANT_POOL_PRESETS[pid]
            k = os.environ.get(str(preset["env_key"]), "").strip()
            if k:
                return PoolConfig(
                    provider=pid,
                    api_base=env_base or str(preset["api_base"]),
                    api_key=k,
                    model=env_model or str(preset["model"]),
                    live_api_base=env_live_base,
                    live_model=env_live_model or str(preset.get("live_model") or ""),
                )

        return PoolConfig(provider="", api_base="", api_key="", model="")


def build_openai_messages(body: Dict[str, Any], *, voice_mode: bool = False) -> List[Dict[str, Any]]:
    """Monta payload OpenAI /chat/completions com prompt Feynman/livre + visão + arquivo."""
    track = str(body.get("track") or "general").strip().lower()
    memory_context = str(body.get("memory_context") or "").strip()
    ocr_text = str(body.get("ocr_text") or "").strip()
    ocr_engine = str(body.get("ocr_engine") or "").strip()
    image_b64 = str(body.get("image_b64") or "").strip()
    image_mime = str(body.get("image_mime") or "image/jpeg").strip() or "image/jpeg"
    file_text = str(body.get("file_text") or "").strip()
    file_name = str(body.get("file_name") or "documento").strip()

    sys_prompt = build_stanford_tutor_prompt(
        track=track,
        voice_mode=voice_mode,
        memory_context=memory_context,
        has_vision=bool(image_b64),
        ocr_text=ocr_text,
        ocr_engine=ocr_engine,
    )
    out: List[Dict[str, Any]] = [{"role": "system", "content": sys_prompt}]
    raw_msgs = body.get("messages") or []
    for idx, m in enumerate(raw_msgs):
        if not isinstance(m, dict):
            continue
        role = str(m.get("role") or "user").strip()
        if role not in ("user", "assistant", "system"):
            role = "user"
        content = m.get("content", "")
        is_last = idx == len(raw_msgs) - 1
        if is_last and role == "user":
            txt = content if isinstance(content, str) else ""
            if file_text:
                txt = f"[Arquivo anexado: {file_name}]\n{file_text[:120000]}\n\n{txt}".strip()
            if image_b64:
                data_url = image_b64 if image_b64.startswith("data:") else f"data:{image_mime};base64,{image_b64}"
                prompt_txt = txt or "Analise esta imagem com clareza e objetividade."
                out.append({
                    "role": "user",
                    "content": [
                        {"type": "text", "text": prompt_txt},
                        {"type": "image_url", "image_url": {"url": data_url}},
                    ],
                })
                continue
            out.append({"role": "user", "content": txt})
        else:
            out.append({"role": role, "content": content})
    return out


async def stream_instant_pool_chat(
    cfg: PoolConfig,
    body: Dict[str, Any],
    *,
    voice_mode: bool = False,
) -> AsyncIterator[Dict[str, Any]]:
    """Streaming SSE ultra-rápido (< 1s TTFT) de qualquer provedor OpenAI-compatível."""
    thinking = bool(body.get("thinking", False))
    max_tokens = body.get("max_tokens")
    if not isinstance(max_tokens, int) or max_tokens <= 0:
        max_tokens = 2048 if thinking else (420 if voice_mode else 1536)

    oai_messages = build_openai_messages(body, voice_mode=voice_mode)
    payload: Dict[str, Any] = {
        "model": cfg.model,
        "messages": oai_messages,
        "stream": True,
        "max_tokens": max_tokens,
        "temperature": 0.7 if not thinking else 0.8,
    }
    if cfg.provider in ("chutes", "nvidia", "nanogpt"):
        payload["chat_template_kwargs"] = {"enable_thinking": thinking}

    headers: Dict[str, str] = {
        "Authorization": f"Bearer {cfg.api_key}",
        "Content-Type": "application/json",
        "Accept": "text/event-stream",
    }
    if cfg.provider == "openrouter":
        headers["HTTP-Referer"] = "https://chatbot-008g.onrender.com"
        headers["X-Title"] = "Chatbot Gemma 4"

    endpoint = f"{cfg.api_base}/chat/completions"
    in_thought_tag = False
    raw_content_acc: List[str] = []

    async with httpx.AsyncClient(timeout=httpx.Timeout(120.0, connect=20.0)) as client:
        async with client.stream("POST", endpoint, headers=headers, json=payload) as resp:
            if resp.status_code != 200:
                err_txt = (await resp.aread()).decode("utf-8", errors="replace")[:320]
                if resp.status_code in (401, 403):
                    raise RuntimeError(
                        f"Chave da API recusada em {cfg.short_label} (HTTP {resp.status_code}). "
                        f"Verifique sua API key em Configurar Nuvem. Detalhe: {err_txt}"
                    )
                if resp.status_code == 402:
                    signup = str((INSTANT_POOL_PRESETS.get(cfg.provider) or {}).get("signup_url") or "seu provedor")
                    raise RuntimeError(
                        f"Saldo zerado em {cfg.short_label} (HTTP 402). "
                        f"Adicione saldo mínimo (ex.: US$ 1) em {signup} para liberar respostas instantâneas ($0 parado)."
                    )
                if resp.status_code == 429:
                    raise RuntimeError(
                        f"Limite temporário atingido em {cfg.short_label} (HTTP 429). "
                        f"Aguarde alguns segundos ou troque o provedor em Configurar Nuvem."
                    )
                raise RuntimeError(f"{cfg.short_label} retornou HTTP {resp.status_code}: {err_txt}")

            async for line in resp.aiter_lines():
                if not line or not line.startswith("data:"):
                    continue
                data_str = line[5:].strip()
                if not data_str or data_str == "[DONE]":
                    continue
                try:
                    chunk = json.loads(data_str)
                except Exception:
                    continue
                choices = chunk.get("choices") or []
                if not choices:
                    continue
                delta = (choices[0] or {}).get("delta") or {}

                # 1. Reasoning nativo (Chutes/NVIDIA/OpenRouter/DeepSeek/Gemma 4)
                reasoning = delta.get("reasoning_content") or delta.get("reasoning") or ""
                if reasoning:
                    yield {"type": "thinking", "delta": str(reasoning)}

                # 2. Conteúdo (com suporte a tags inline <think> ou <|channel>thought)
                content = delta.get("content") or ""
                if not content:
                    continue
                piece = str(content)

                # Separa tags de pensamento inline se o provedor não separou em reasoning_content
                for open_tag, close_tag in zip(_THOUGHT_TAG_OPEN, _THOUGHT_TAG_CLOSE):
                    if open_tag in piece:
                        before, after = piece.split(open_tag, 1)
                        if before:
                            raw_content_acc.append(before)
                            clean = strip_partial_boxes_tag(before)
                            if clean:
                                yield {"type": "content", "delta": clean}
                        in_thought_tag = True
                        piece = after
                    if in_thought_tag and close_tag in piece:
                        thought_part, rest = piece.split(close_tag, 1)
                        if thought_part:
                            yield {"type": "thinking", "delta": thought_part}
                        in_thought_tag = False
                        piece = rest

                if not piece:
                    continue
                if in_thought_tag:
                    yield {"type": "thinking", "delta": piece}
                else:
                    raw_content_acc.append(piece)
                    clean = strip_partial_boxes_tag(piece)
                    if clean:
                        yield {"type": "content", "delta": clean}

    full_raw = "".join(raw_content_acc)
    if full_raw:
        _, boxes = extract_visual_highlights(full_raw)
        if boxes:
            yield {"type": "highlights", "items": boxes}
    yield {"type": "done"}


def _decode_audio_to_pcm24k(audio_bytes: bytes) -> bytes:
    import miniaudio  # type: ignore

    decoded = miniaudio.decode(
        audio_bytes,
        output_format=miniaudio.SampleFormat.SIGNED16,
        nchannels=1,
        sample_rate=24_000,
    )
    return decoded.samples.tobytes()


def pcm16_rms(pcm_bytes: bytes) -> float:
    n = len(pcm_bytes) // 2
    if n <= 0:
        return 0.0
    samples = struct.unpack(f"<{n}h", pcm_bytes[: n * 2])
    return math.sqrt(sum((s / 32768.0) ** 2 for s in samples) / n)


def pcm16_to_wav_bytes(pcm_bytes: bytes, sample_rate: int = 16_000) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(pcm_bytes)
    return buf.getvalue()


async def transcribe_instant_pool_pcm16(
    cfg: PoolConfig,
    pcm_bytes: bytes,
    *,
    sample_rate: int = 16_000,
    language: str = "pt",
    raise_on_error: bool = False,
) -> str:
    """Transcreve PCM16 via NanoGPT Whisper-Large-V3 (100% na nuvem) sem acordar GPU Modal."""
    if not pcm_bytes or len(pcm_bytes) < 1600 or not cfg.active:
        return ""
    wav_bytes = pcm16_to_wav_bytes(pcm_bytes, sample_rate=sample_rate)
    stt_url = f"{cfg.api_base}/audio/transcriptions"
    model_name = os.environ.get("LLM_STT_MODEL", "Whisper-Large-V3" if cfg.provider == "nanogpt" else "whisper-1")
    headers = {"Authorization": f"Bearer {cfg.api_key}"}
    files = {"file": ("audio.wav", wav_bytes, "audio/wav")}
    data = {"model": model_name, "language": language}
    async with httpx.AsyncClient(timeout=45.0) as client:
        resp = await client.post(stt_url, headers=headers, files=files, data=data)
        if resp.status_code != 200:
            if raise_on_error:
                raise RuntimeError(f"STT {cfg.short_label} HTTP {resp.status_code}: {resp.text[:200]}")
            return ""
        try:
            payload = resp.json()
            return str(payload.get("text") or "").strip()
        except Exception:
            return resp.text.strip()


def build_adaptive_voice_instructions(text: str) -> str:
    """Adapta o tom, ritmo e emoção da voz humana em PT-BR conforme o contexto da fala."""
    low = (text or "").lower()
    if any(w in low for w in ("desculp", "sinto muito", "calma", "entendo você", "frustr", "difícil", "tranquilo", "lamento")):
        return (
            "Fale em português brasileiro extremamente natural, empático e acolhedor, "
            "com voz humana suave, pausas reais e ritmo calmo. Nunca soe robótico ou monótono."
        )
    if "!" in text or any(w in low for w in ("incrível", "excelente", "perfeito", "parabéns", "genial", "bora", "show", "ótimo")):
        return (
            "Fale em português brasileiro expressivo, caloroso e entusiasmado, "
            "com energia natural e entonação viva de conversa humana real, zero tom robótico."
        )
    if "?" in text:
        return (
            "Fale em português brasileiro espontâneo, próximo e curioso, com entonação natural "
            "nas perguntas e cadência humana fluida, como alguém conversando frente a frente."
        )
    return (
        "Fale em português brasileiro extremamente natural, fluente e humano, adaptando a entonação "
        "e as pausas ao sentido da frase, como uma conversa real de perto. Nunca soe monótono nem robótico."
    )


async def synthesize_nanogpt_expressive_pcm24k(
    cfg: PoolConfig,
    text: str,
    *,
    voice: str = "fem",
    instructions: str = "",
) -> bytes:
    """Voz humana expressiva na nuvem via NanoGPT `gpt-4o-mini-tts` (24 kHz PCM16 nativo, adapta tom)."""
    cleaned = _MARKDOWN_CLEAN_RE.sub("", (text or "")).strip()
    if not cleaned or not cfg.api_key.strip():
        return b""
    tts_model = os.environ.get("LLM_TTS_MODEL", "gpt-4o-mini-tts").strip() or "gpt-4o-mini-tts"
    is_male = (voice or "").strip().lower() == "male"
    oai_voice = (
        os.environ.get("LLM_TTS_VOICE_MALE", "ash").strip()
        if is_male
        else os.environ.get("LLM_TTS_VOICE_FEM", "coral").strip()
    )
    tone = instructions.strip() or build_adaptive_voice_instructions(cleaned)
    base = cfg.api_base.rstrip("/")
    url = f"{base}/audio/speech"
    headers = {
        "Authorization": f"Bearer {cfg.api_key}",
        "Content-Type": "application/json",
    }
    payload: Dict[str, Any] = {
        "model": tts_model,
        "input": cleaned[:3800],
        "text": cleaned[:3800],
        "voice": oai_voice,
        "instructions": tone,
        "speed": 1.0,
        "response_format": "pcm",
    }
    async with httpx.AsyncClient(timeout=45.0) as client:
        resp = await client.post(url, headers=headers, json=payload)
        if resp.status_code != 200:
            raise RuntimeError(f"NanoGPT TTS HTTP {resp.status_code}: {resp.text[:200]}")
        raw = resp.content
        ct = (resp.headers.get("content-type") or "").lower()
        if not raw:
            return b""
        # OpenAI / NanoGPT pcm já sai em 24 kHz 16-bit mono signed little-endian
        if "pcm" in ct or ("mpeg" not in ct and "mp3" not in ct and "wav" not in ct and "ogg" not in ct and not raw.startswith((b"ID3", b"\xff\xf3", b"\xff\xfb", b"RIFF"))):
            return raw[: len(raw) - (len(raw) % 2)]
        return await asyncio.to_thread(_decode_audio_to_pcm24k, raw)


async def synthesize_instant_pool_pcm24k(
    cfg: PoolConfig,
    text: str,
    *,
    voice: str = "fem",
    instructions: str = "",
) -> bytes:
    """Seleciona a melhor voz expressiva na nuvem: NanoGPT gpt-4o-mini-tts -> fal.ai Chatterbox -> Edge-TTS fallback."""
    cleaned = _MARKDOWN_CLEAN_RE.sub("", (text or "")).strip()
    if not cleaned:
        return b""
    tts_backend = os.environ.get("TTS_BACKEND", "auto").strip().lower()
    if cfg.active and cfg.provider == "nanogpt" and tts_backend not in ("edge", "chatterbox_fal"):
        with suppress(Exception):
            pcm = await synthesize_nanogpt_expressive_pcm24k(
                cfg,
                cleaned,
                voice=voice,
                instructions=instructions,
            )
            if pcm:
                return pcm
    return await synthesize_cpu_edge_tts_pcm24k(cleaned, voice=voice)


async def synthesize_chatterbox_fal_pcm24k(text: str, *, fal_key: str) -> bytes:
    """Chatterbox Multilingual PT-BR serverless via fal.ai ($0,025/1k chars · $0 parado)."""
    cleaned = _MARKDOWN_CLEAN_RE.sub("", (text or "")).strip()
    if not cleaned or not fal_key.strip():
        return b""
    headers = {
        "Authorization": f"Key {fal_key.strip()}",
        "Content-Type": "application/json",
    }
    payload: Dict[str, Any] = {
        "text": cleaned[:300],
        "language": "pt",
        "cfg_weight": 0.35,
        "exaggeration": 0.5,
        "temperature": 0.8,
    }
    ref_audio_url = os.environ.get("CHATTERBOX_REF_AUDIO_URL", "").strip()
    if ref_audio_url:
        payload["audio_url"] = ref_audio_url
    async with httpx.AsyncClient(timeout=45.0) as client:
        resp = await client.post(
            "https://fal.run/fal-ai/chatterbox/text-to-speech/multilingual",
            headers=headers,
            json=payload,
        )
        if resp.status_code != 200:
            raise RuntimeError(f"fal.ai Chatterbox HTTP {resp.status_code}: {resp.text[:200]}")
        info = resp.json()
        audio_url = str((info.get("audio") or {}).get("url") or info.get("audio_url") or "")
        if not audio_url:
            return b""
        ares = await client.get(audio_url)
        ares.raise_for_status()
        return await asyncio.to_thread(_decode_audio_to_pcm24k, ares.content)


async def synthesize_cpu_edge_tts_pcm24k(text: str, voice: str = "fem") -> bytes:
    """Sintetiza PT-BR neural 24 kHz PCM16: Chatterbox fal.ai (se FAL_KEY) ou Edge-TTS CPU ($0 GPU)."""
    cleaned = _MARKDOWN_CLEAN_RE.sub("", (text or "")).strip()
    if not cleaned:
        return b""
    tts_backend = os.environ.get("TTS_BACKEND", "auto").strip().lower()
    fal_key = os.environ.get("FAL_KEY", "").strip()
    if (tts_backend == "chatterbox_fal" or (tts_backend == "auto" and fal_key)) and fal_key:
        with suppress(Exception):
            pcm = await synthesize_chatterbox_fal_pcm24k(cleaned, fal_key=fal_key)
            if pcm:
                return pcm

    import edge_tts  # type: ignore

    edge_voice = "pt-BR-AntonioNeural" if (voice or "").strip().lower() == "male" else "pt-BR-FranciscaNeural"
    comm = edge_tts.Communicate(cleaned, edge_voice, rate="+6%")
    mp3_buf = bytearray()
    async for chunk in comm.stream():
        if chunk.get("type") == "audio":
            mp3_buf.extend(chunk["data"])
    if not mp3_buf:
        return b""
    return await asyncio.to_thread(_decode_audio_to_pcm24k, bytes(mp3_buf))
