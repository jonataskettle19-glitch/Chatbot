"""Motor de inferência, voz expressiva e transcrição 100% na nuvem para o Chatbot (v5.9.0).

Arquitetura limpa e exclusiva de Chatbot (zero legado Kaggle/Modal/FSRS):
- Chat Rápido & Modo Ao Vivo: `gemma-4-26b-a4b-it-chimeraxheretic` (MoE 26B-A4B rápido sem censura + Visão)
- Chat Pensar (raciocínio profundo): `Gemma-4-31B-Gembrain-uncensored-heretic` (31B Dense sem censura + Visão)
- Voz expressiva na nuvem: `gpt-4o-mini-tts` (24 kHz PCM16 nativo em streaming, adapta tom à conversa)
- Ouvido 100% na nuvem: `gpt-4o-mini-transcribe` (`/audio/transcriptions`, fallback `Whisper-Large-V3`)
- Suporte integral a `system_prompt` personalizado do usuário (sobrescreve 100% o padrão).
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

INSTANT_POOL_PRESETS: Dict[str, Dict[str, Any]] = {
    "nanogpt": {
        "id": "nanogpt",
        "label": "NanoGPT · Gemma 4 Heretic (26B Rápido / 31B Pensar)",
        "short_label": "Gemma 4 Heretic",
        "api_base": "https://nano-gpt.com/api/v1",
        "model": "Gemma-4-31B-Gembrain-uncensored-heretic",
        "fast_model": "gemma-4-26b-a4b-it-chimeraxheretic",
        "live_model": "gemma-4-26b-a4b-it-chimeraxheretic",
        "stt_model": "gpt-4o-mini-transcribe",
        "env_key": "NANOGPT_API_KEY",
        "uncensored": True,
        "signup_url": "https://nano-gpt.com",
    },
    "chutes": {
        "id": "chutes",
        "label": "Chutes.ai · Sem Censura TEE",
        "short_label": "Chutes TEE",
        "api_base": "https://llm.chutes.ai/v1",
        "model": "dealignai/DeepSeek-V4.1-Flash-1017-UNCENSORED-TEE",
        "fast_model": "dealignai/DeepSeek-V4.1-Flash-1017-UNCENSORED-TEE",
        "live_model": "dealignai/DeepSeek-V4.1-Flash-1017-UNCENSORED-TEE",
        "stt_model": "Whisper-Large-V3",
        "env_key": "CHUTES_API_KEY",
        "uncensored": True,
        "signup_url": "https://chutes.ai",
    },
    "custom": {
        "id": "custom",
        "label": "Endpoint OpenAI Customizado",
        "short_label": "Custom /v1",
        "api_base": "",
        "model": "",
        "fast_model": "",
        "live_model": "",
        "stt_model": "whisper-1",
        "env_key": "LLM_API_KEY",
        "uncensored": True,
        "signup_url": "",
    },
}

_AUTO_DETECT_ORDER: Tuple[str, ...] = ("nanogpt", "chutes")
_MARKDOWN_CLEAN_RE = re.compile(r"[*`#_~]+")
_THOUGHT_TAG_OPEN = ("<|channel>thought", "<think>")
_THOUGHT_TAG_CLOSE = ("<channel|>", "</think>")
_NANOGPT_VISION_FALLBACK = "gemma-4-26b-a4b-it-chimeraxheretic"

# Pool HTTP persistente (keep-alive) para eliminar 300-600 ms de handshake TLS a cada turno
_SHARED_CLIENTS: Dict[int, httpx.AsyncClient] = {}


def _get_shared_http_client() -> httpx.AsyncClient:
    loop_id = id(asyncio.get_running_loop())
    client = _SHARED_CLIENTS.get(loop_id)
    if client is None or client.is_closed:
        use_h2 = False
        try:
            import h2  # type: ignore  # noqa: F401
            use_h2 = True
        except Exception:
            use_h2 = False
        client = httpx.AsyncClient(
            http2=use_h2,
            timeout=httpx.Timeout(120.0, connect=12.0, read=120.0),
            limits=httpx.Limits(max_keepalive_connections=24, max_connections=48, keepalive_expiry=110.0),
        )
        _SHARED_CLIENTS[loop_id] = client
    return client


async def prewarm_upstream_connection(cfg: PoolConfig) -> None:
    """Aquece o socket TLS/HTTP2 com o NanoGPT em segundo plano (elimina handshake frio no 1º turno)."""
    if not cfg.active:
        return
    with suppress(Exception):
        client = _get_shared_http_client()
        await client.get(f"{cfg.api_base}/models", timeout=4.0)


@dataclass(frozen=True)
class PoolConfig:
    provider: str
    api_base: str
    api_key: str
    model: str
    live_api_base: str = ""
    live_model: str = ""
    fast_model: str = ""
    stt_model: str = ""

    @property
    def active(self) -> bool:
        return bool(self.api_base.strip() and self.api_key.strip() and self.model.strip())

    @property
    def effective_live_api_base(self) -> str:
        return _normalize_api_base(self.live_api_base) or self.api_base

    @property
    def effective_live_model(self) -> str:
        return self.live_model.strip() or self.model

    @property
    def effective_fast_model(self) -> str:
        return self.fast_model.strip() or self.model

    @property
    def effective_stt_model(self) -> str:
        preset = INSTANT_POOL_PRESETS.get(self.provider) or {}
        return self.stt_model.strip() or str(preset.get("stt_model") or "gpt-4o-mini-transcribe")

    def for_live(self) -> "PoolConfig":
        return PoolConfig(
            provider=self.provider,
            api_base=self.effective_live_api_base,
            api_key=self.api_key,
            model=self.effective_live_model,
            live_api_base=self.live_api_base,
            live_model=self.live_model,
            fast_model=self.effective_live_model,
            stt_model=self.effective_stt_model,
        )

    @property
    def label(self) -> str:
        preset = INSTANT_POOL_PRESETS.get(self.provider)
        return str(preset["label"]) if preset else f"Cloud ({self.provider})"

    @property
    def short_label(self) -> str:
        preset = INSTANT_POOL_PRESETS.get(self.provider)
        return str(preset["short_label"]) if preset else self.provider

    def public_dict(self) -> Dict[str, Any]:
        """Metadados públicos sem NUNCA expor a chave de API."""
        return {
            "provider": self.provider,
            "label": self.label,
            "short_label": self.short_label,
            "api_base": self.api_base,
            "model": self.model,
            "thinking_model": self.model,
            "fast_model": self.effective_fast_model,
            "live_api_base": self.effective_live_api_base,
            "live_model": self.effective_live_model,
            "stt_model": self.effective_stt_model,
            "api_key_configured": bool(self.api_key),
        }


def _normalize_api_base(raw: str) -> str:
    clean = (raw or "").strip().rstrip("/")
    if clean.endswith("/chat/completions"):
        clean = clean[: -len("/chat/completions")].rstrip("/")
    return clean


class InstantPoolManager:
    """Resolve credenciais do provedor na nuvem (request -> runtime -> env)."""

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
            self._runtime_provider = provider.strip().lower()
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
        rp = (req_provider or "").strip().lower()
        if (req_key or "").strip():
            prov = rp if rp in INSTANT_POOL_PRESETS else ("custom" if (req_base or "").strip() else "nanogpt")
            preset = INSTANT_POOL_PRESETS.get(prov, {})
            explicit_m = (req_model or "").strip()
            return PoolConfig(
                provider=prov,
                api_base=_normalize_api_base(req_base or "") or str(preset.get("api_base") or ""),
                api_key=(req_key or "").strip(),
                model=explicit_m or str(preset.get("model") or ""),
                live_model=explicit_m or str(preset.get("live_model") or ""),
                fast_model=explicit_m or str(preset.get("fast_model") or ""),
                stt_model=str(preset.get("stt_model") or ""),
            )

        if self._runtime_key:
            prov = self._runtime_provider if self._runtime_provider in INSTANT_POOL_PRESETS else "nanogpt"
            preset = INSTANT_POOL_PRESETS.get(prov, {})
            return PoolConfig(
                provider=prov,
                api_base=self._runtime_base or str(preset.get("api_base") or ""),
                api_key=self._runtime_key,
                model=self._runtime_model or str(preset.get("model") or ""),
                live_model=str(preset.get("live_model") or ""),
                fast_model=self._runtime_model or str(preset.get("fast_model") or ""),
                stt_model=str(preset.get("stt_model") or ""),
            )

        env_prov = os.environ.get("LLM_PROVIDER", "").strip().lower()
        env_key = os.environ.get("LLM_API_KEY", "").strip()
        env_base = _normalize_api_base(os.environ.get("LLM_API_BASE", ""))
        env_model = os.environ.get("LLM_MODEL", "").strip()
        env_fast_model = os.environ.get("LLM_FAST_MODEL", "").strip()
        env_live_base = _normalize_api_base(os.environ.get("LLM_LIVE_API_BASE", ""))
        env_live_model = os.environ.get("LLM_LIVE_MODEL", "").strip()
        env_stt_model = os.environ.get("LLM_STT_MODEL", "").strip()

        if env_key:
            prov = env_prov if env_prov in INSTANT_POOL_PRESETS else ("custom" if env_base else "nanogpt")
            preset = INSTANT_POOL_PRESETS.get(prov, {})
            return PoolConfig(
                provider=prov,
                api_base=env_base or str(preset.get("api_base") or ""),
                api_key=env_key,
                model=env_model or str(preset.get("model") or ""),
                live_api_base=env_live_base,
                live_model=env_live_model or str(preset.get("live_model") or ""),
                fast_model=env_fast_model or str(preset.get("fast_model") or ""),
                stt_model=env_stt_model or str(preset.get("stt_model") or ""),
            )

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
                    fast_model=env_fast_model or str(preset.get("fast_model") or ""),
                    stt_model=env_stt_model or str(preset.get("stt_model") or ""),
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
                    fast_model=env_fast_model or str(preset.get("fast_model") or ""),
                    stt_model=env_stt_model or str(preset.get("stt_model") or ""),
                )

        return PoolConfig(provider="", api_base="", api_key="", model="")


def build_default_system_prompt(*, voice_mode: bool = False) -> str:
    """Prompt padrão enxuto e direto, usado apenas quando o usuário não define um customizado."""
    if voice_mode:
        return (
            "Você é um assistente conversacional direto, empático e sem moralismo em português brasileiro. "
            "Responda como conversa humana falada natural (2 a 3 frases objetivas por turno), "
            "sem asteriscos, markdown ou listas longas."
        )
    return (
        "Você é um assistente inteligente, honesto, direto e sem sermões ou moralismo em português brasileiro. "
        "Converse abertamente sobre qualquer tema com clareza, profundidade e naturalidade humana."
    )


def build_openai_messages(body: Dict[str, Any], *, voice_mode: bool = False) -> List[Dict[str, Any]]:
    """Monta payload OpenAI /chat/completions com suporte a System Prompt 100% customizado + Visão + Arquivos."""
    custom_sys = str(body.get("system_prompt") or "").strip()
    sys_prompt = custom_sys if custom_sys else build_default_system_prompt(voice_mode=voice_mode)

    image_b64 = str(body.get("image_b64") or "").strip()
    image_mime = str(body.get("image_mime") or "image/jpeg").strip() or "image/jpeg"
    file_text = str(body.get("file_text") or "").strip()
    file_name = str(body.get("file_name") or "documento").strip()
    web_context = str(body.get("web_context") or "").strip()

    out: List[Dict[str, Any]] = []
    if sys_prompt:
        out.append({"role": "system", "content": sys_prompt})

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
            if web_context:
                txt = f"{web_context}\n\n[Pergunta do usuário]\n{txt}".strip()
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
    """Streaming SSE ultra-rápido (105-175 tok/s em texto; Vision automático em Chimerax Heretic)."""
    thinking = bool(body.get("thinking", False))
    has_image = bool(str(body.get("image_b64") or "").strip())
    max_tokens = body.get("max_tokens")
    if not isinstance(max_tokens, int) or max_tokens <= 0:
        max_tokens = 3200 if thinking else (420 if voice_mode else 2048)

    # Roteamento estrito 100% sem censura + Visão (ZERO troca para RLHF):
    # - Chat Rápido & Modo Ao Vivo: gemma-4-26b-a4b-it-chimeraxheretic (26B-A4B MoE ultra-rápido)
    # - Chat Pensar (raciocínio profundo): Gemma-4-31B-Gembrain-uncensored-heretic (31B Dense completo)
    if voice_mode:
        chosen_model = cfg.effective_live_model
    elif thinking:
        chosen_model = cfg.model
    else:
        chosen_model = cfg.effective_fast_model
    fallback_model = ""
    if cfg.provider == "nanogpt" and has_image and chosen_model.startswith("TEE/"):
        chosen_model = cfg.effective_live_model or _NANOGPT_VISION_FALLBACK

    oai_messages = build_openai_messages(body, voice_mode=voice_mode)

    headers: Dict[str, str] = {
        "Authorization": f"Bearer {cfg.api_key}",
        "Content-Type": "application/json",
        "Accept": "text/event-stream",
    }

    endpoint = f"{cfg.api_base}/chat/completions"
    client = _get_shared_http_client()

    async def _run_model(target_model: str) -> AsyncIterator[Dict[str, Any]]:
        payload: Dict[str, Any] = {
            "model": target_model,
            "messages": oai_messages,
            "stream": True,
            "max_tokens": max_tokens,
            "temperature": 0.72 if not thinking else 0.80,
        }
        if cfg.provider in ("nanogpt", "chutes"):
            payload["chat_template_kwargs"] = {"enable_thinking": thinking}

        in_thought_tag = False
        async with client.stream("POST", endpoint, headers=headers, json=payload) as resp:
            if resp.status_code != 200:
                err_txt = (await resp.aread()).decode("utf-8", errors="replace")[:320]
                if resp.status_code in (401, 403):
                    raise RuntimeError(f"Chave da API recusada ({cfg.short_label}, HTTP {resp.status_code}).")
                if resp.status_code == 402:
                    raise RuntimeError(f"Saldo insuficiente em {cfg.short_label} (HTTP 402). Recarregue em nano-gpt.com.")
                if resp.status_code == 429:
                    raise RuntimeError(f"Limite temporário atingido ({cfg.short_label}, HTTP 429). Tente em instantes.")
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

                reasoning = delta.get("reasoning_content") or delta.get("reasoning") or ""
                if reasoning:
                    yield {"type": "thinking", "delta": str(reasoning)}

                content = delta.get("content") or ""
                if not content:
                    continue
                piece = str(content)

                for open_tag, close_tag in zip(_THOUGHT_TAG_OPEN, _THOUGHT_TAG_CLOSE):
                    if open_tag in piece:
                        before, after = piece.split(open_tag, 1)
                        if before:
                            yield {"type": "content", "delta": before}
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
                    yield {"type": "content", "delta": piece}

    emitted_content = False
    max_attempts = 3 if not voice_mode else 2
    for attempt in range(max_attempts):
        attempt_body = body
        if attempt > 0:
            # Se o upstream retornou stream vazio (ex: prompt muito longo no ArliAI),
            # tenta novamente com o MESMO modelo 31B Heretic reduzindo apenas o excesso do contexto web.
            wc = str(body.get("web_context") or "")
            if len(wc) > 4200:
                attempt_body = dict(body)
                attempt_body["web_context"] = wc[:4200] + "\n[FIM DAS FONTES WEB]"
            oai_messages = build_openai_messages(attempt_body, voice_mode=voice_mode)
            await asyncio.sleep(0.25 * attempt)

        got_content_this_try = False
        try:
            async for ev in _run_model(chosen_model):
                if ev.get("type") == "content" and str(ev.get("delta") or ""):
                    got_content_this_try = True
                    emitted_content = True
                yield ev
        except Exception:
            if not emitted_content and attempt + 1 < max_attempts:
                continue
            if not emitted_content and fallback_model and fallback_model != chosen_model:
                async for ev in _run_model(fallback_model):
                    yield ev
                break
            raise

        if got_content_this_try:
            break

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


def trim_pcm16_silence(
    pcm_bytes: bytes,
    *,
    sample_rate: int = 16_000,
    threshold: float = 0.014,
    margin_ms: int = 70,
) -> bytes:
    """Remove silêncio morto nas pontas do PCM16 antes do STT (reduz payload e tempo no Whisper)."""
    frame_bytes = max(320, int(sample_rate * 0.02) * 2)  # janelas de 20 ms
    total = len(pcm_bytes) - (len(pcm_bytes) % 2)
    if total <= frame_bytes * 4:
        return pcm_bytes[:total]
    first_active = -1
    last_active = -1
    for off in range(0, total, frame_bytes):
        seg = pcm_bytes[off : min(total, off + frame_bytes)]
        if pcm16_rms(seg) >= threshold:
            if first_active < 0:
                first_active = off
            last_active = min(total, off + frame_bytes)
    if first_active < 0:
        return pcm_bytes[:total]
    margin = int(sample_rate * (margin_ms / 1000.0)) * 2
    start = max(0, first_active - margin)
    end = min(total, last_active + margin)
    start -= start % 2
    end -= end % 2
    return pcm_bytes[start:end] if (end - start) >= 1600 else pcm_bytes[:total]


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
    stt_model: str = "",
    raise_on_error: bool = False,
) -> str:
    """Transcreve PCM16 100% na nuvem com alta precisão e baixa latência (`gpt-4o-mini-transcribe` -> fallback `Whisper-Large-V3`)."""
    if not pcm_bytes or len(pcm_bytes) < 1600 or not cfg.active:
        return ""
    trimmed = trim_pcm16_silence(pcm_bytes, sample_rate=sample_rate)
    wav_bytes = pcm16_to_wav_bytes(trimmed, sample_rate=sample_rate)
    stt_url = f"{cfg.api_base}/audio/transcriptions"
    primary_model = (
        stt_model.strip()
        or os.environ.get("LLM_STT_MODEL", "").strip()
        or cfg.effective_stt_model
    )
    candidates = [primary_model]
    if not stt_model.strip() and primary_model != "Whisper-Large-V3":
        candidates.append("Whisper-Large-V3")

    headers = {"Authorization": f"Bearer {cfg.api_key}"}
    client = _get_shared_http_client()
    last_err = ""
    for model_name in candidates:
        files = {"file": ("audio.wav", wav_bytes, "audio/wav")}
        data: Dict[str, Any] = {"model": model_name, "language": language}
        if "gpt-4o" in model_name.lower():
            data["prompt"] = (
                "Transcreva fielmente em português brasileiro natural, mantendo siglas, termos técnicos, "
                "nomes próprios e inglês quando falados (ex: EB-2 NIW, USCIS, NVIDIA, Apple HIG, NFL, NBA)."
            )
        try:
            resp = await client.post(stt_url, headers=headers, files=files, data=data, timeout=22.0)
        except Exception as exc:
            last_err = str(exc)
            continue
        if resp.status_code == 200:
            try:
                payload = resp.json()
                txt = str(payload.get("text") or "").strip()
                if txt:
                    return txt
            except Exception:
                txt = resp.text.strip()
                if txt:
                    return txt
        else:
            last_err = f"STT {model_name} HTTP {resp.status_code}: {resp.text[:200]}"
    if raise_on_error and last_err:
        raise RuntimeError(last_err)
    return ""


async def quick_complete_json(
    cfg: PoolConfig,
    *,
    system_prompt: str,
    user_prompt: str,
    max_tokens: int = 240,
    timeout: float = 2.8,
) -> Optional[Dict[str, Any]]:
    """Executa chamada ultrarrápida (26B-A4B MoE, enable_thinking=False) para planejamento semântico JSON."""
    if not cfg.active:
        return None
    target_model = cfg.effective_fast_model
    endpoint = f"{cfg.api_base}/chat/completions"
    headers = {
        "Authorization": f"Bearer {cfg.api_key}",
        "Content-Type": "application/json",
    }
    payload: Dict[str, Any] = {
        "model": target_model,
        "messages": [
            {"role": "system", "content": system_prompt},
            {"role": "user", "content": user_prompt},
        ],
        "stream": False,
        "max_tokens": max_tokens,
        "temperature": 0.1,
    }
    if cfg.provider in ("nanogpt", "chutes"):
        payload["chat_template_kwargs"] = {"enable_thinking": False}
    try:
        client = _get_shared_http_client()
        resp = await client.post(endpoint, headers=headers, json=payload, timeout=timeout)
        if resp.status_code != 200:
            return None
        data = resp.json()
        choices = data.get("choices") or []
        if not choices:
            return None
        raw = str(((choices[0] or {}).get("message") or {}).get("content") or "").strip()
        if not raw:
            return None
        # Extrai bloco JSON mesmo se vier cercado de ```json ... ```
        m = re.search(r"\{[\s\S]*\}", raw)
        if not m:
            return None
        parsed = json.loads(m.group(0))
        return parsed if isinstance(parsed, dict) else None
    except Exception:
        return None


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


async def stream_nanogpt_expressive_pcm24k(
    cfg: PoolConfig,
    text: str,
    *,
    voice: str = "fem",
    instructions: str = "",
    tts_model: str = "",
) -> AsyncIterator[bytes]:
    """Streaming real chunk-a-chunk de PCM16 24 kHz via NanoGPT (`/audio/speech`, stream=True).

    Envia pacotes de 4.800 bytes (~100 ms) assim que chegam da nuvem (zero espera pela frase inteira).
    """
    cleaned = _MARKDOWN_CLEAN_RE.sub("", (text or "")).strip()
    if not cleaned or not cfg.api_key.strip():
        return
    chosen_model = tts_model.strip() or os.environ.get("LLM_TTS_MODEL", "gpt-4o-mini-tts").strip() or "gpt-4o-mini-tts"
    is_male = (voice or "").strip().lower() == "male"
    oai_voice = (
        os.environ.get("LLM_TTS_VOICE_MALE", "ash").strip()
        if is_male
        else os.environ.get("LLM_TTS_VOICE_FEM", "coral").strip()
    )
    tone = instructions.strip() or build_adaptive_voice_instructions(cleaned)
    url = f"{cfg.api_base.rstrip('/')}/audio/speech"
    headers = {
        "Authorization": f"Bearer {cfg.api_key}",
        "Content-Type": "application/json",
    }
    payload: Dict[str, Any] = {
        "model": chosen_model,
        "input": cleaned[:3800],
        "text": cleaned[:3800],
        "voice": oai_voice,
        "speed": 1.04,
        "response_format": "pcm",
        "stream": True,
    }
    if "gpt-4o-mini-tts" in chosen_model.lower():
        payload["instructions"] = tone

    client = _get_shared_http_client()
    async with client.stream("POST", url, headers=headers, json=payload, timeout=30.0) as resp:
        if resp.status_code != 200:
            err_body = (await resp.aread()).decode("utf-8", errors="replace")[:200]
            raise RuntimeError(f"NanoGPT TTS HTTP {resp.status_code}: {err_body}")
        ct = (resp.headers.get("content-type") or "").lower()
        ct_encoded = any(k in ct for k in ("mpeg", "mp3", "wav", "ogg", "aac", "flac"))
        encoded_buf = bytearray()
        pcm_buf = bytearray()
        inspected_header = False
        is_pcm_stream = not ct_encoded
        first_chunk_sent = False

        async for chunk in resp.aiter_bytes(chunk_size=1920):
            if not chunk:
                continue
            if not inspected_header:
                inspected_header = True
                if chunk.startswith((b"ID3", b"\xff\xf3", b"\xff\xfb", b"RIFF", b"OggS")):
                    is_pcm_stream = False
            if is_pcm_stream:
                pcm_buf.extend(chunk)
                # 1º frame em 1.920 bytes (~40 ms) para TTFA mínimo; próximos em 4.800 bytes (~100 ms)
                target_sz = 1920 if not first_chunk_sent else 4800
                while len(pcm_buf) >= target_sz:
                    yield bytes(pcm_buf[:target_sz])
                    del pcm_buf[:target_sz]
                    first_chunk_sent = True
                    target_sz = 4800
            else:
                encoded_buf.extend(chunk)

        if is_pcm_stream:
            rem = len(pcm_buf) - (len(pcm_buf) % 2)
            if rem > 0:
                yield bytes(pcm_buf[:rem])
        elif encoded_buf:
            pcm = await asyncio.to_thread(_decode_audio_to_pcm24k, bytes(encoded_buf))
            for off in range(0, len(pcm), 4800):
                yield pcm[off : off + 4800]


async def synthesize_nanogpt_expressive_pcm24k(
    cfg: PoolConfig,
    text: str,
    *,
    voice: str = "fem",
    instructions: str = "",
    tts_model: str = "",
) -> bytes:
    """Coleta síntese PCM16 24 kHz completa (usa o mesmo motor de streaming)."""
    out = bytearray()
    async for ch in stream_nanogpt_expressive_pcm24k(
        cfg, text, voice=voice, instructions=instructions, tts_model=tts_model
    ):
        out.extend(ch)
    return bytes(out)


async def synthesize_edge_fallback_pcm24k(text: str, voice: str = "fem") -> bytes:
    """Fallback de emergência caso não haja chave NanoGPT configurada."""
    cleaned = _MARKDOWN_CLEAN_RE.sub("", (text or "")).strip()
    if not cleaned:
        return b""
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


async def stream_instant_pool_pcm24k(
    cfg: PoolConfig,
    text: str,
    *,
    voice: str = "fem",
    instructions: str = "",
    tts_model: str = "",
) -> AsyncIterator[bytes]:
    """Streaming de voz expressiva na nuvem com TTFA mínimo (NanoGPT streaming -> fallback Edge-TTS)."""
    cleaned = _MARKDOWN_CLEAN_RE.sub("", (text or "")).strip()
    if not cleaned:
        return
    if cfg.active and cfg.provider == "nanogpt":
        emitted = False
        try:
            async for ch in stream_nanogpt_expressive_pcm24k(
                cfg, cleaned, voice=voice, instructions=instructions, tts_model=tts_model
            ):
                if ch:
                    emitted = True
                    yield ch
            if emitted:
                return
        except Exception:
            if emitted:
                return
    pcm = await synthesize_edge_fallback_pcm24k(cleaned, voice=voice)
    for off in range(0, len(pcm), 4800):
        yield pcm[off : off + 4800]


async def synthesize_instant_pool_pcm24k(
    cfg: PoolConfig,
    text: str,
    *,
    voice: str = "fem",
    instructions: str = "",
    tts_model: str = "",
) -> bytes:
    """Sintetiza voz humana expressiva na nuvem (gpt-4o-mini-tts no NanoGPT -> fallback Edge-TTS)."""
    out = bytearray()
    async for ch in stream_instant_pool_pcm24k(
        cfg, text, voice=voice, instructions=instructions, tts_model=tts_model
    ):
        out.extend(ch)
    return bytes(out)
