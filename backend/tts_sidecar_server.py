"""Sidecar de síntese vocal PT-BR em baixa latência (`ResembleAI/Chatterbox-Multilingual-pt-br` V3).

Características de produção:
- Usa o fine-tune dedicado brasileiro `ResembleAI/Chatterbox-Multilingual-pt-br`
  (`t3_pt_br.safetensors` + `s3gen_v3.pt` + `grapheme_mtl_merged_expanded_v1.json` +
  `ve.pt` / `conds.pt` de `ResembleAI/chatterbox`).
- Pré-computa os condicionadores (`Conditionals`) das duas vozes brasileiras fixas
  (`fem` Clara padrão e `male` Lucas opcional) UMA única vez no boot, eliminando o
  custo repetido de librosa/VoiceEncoder/S3Gen a cada frase!
- Entrega PCM16 mono em 24 kHz pronto para reprodução instantânea com crossfade de 8 ms
  sem estalos e fallback automático para `faster-qwen3-tts` (se `TTS_ENGINE=qwen`).
"""

from __future__ import annotations

import copy
import os
import shutil
import subprocess
import sys
import threading
from pathlib import Path
from typing import Any, Dict, Iterator, Optional, Tuple

import numpy as np
from fastapi import FastAPI
from fastapi.responses import JSONResponse, StreamingResponse
from pydantic import BaseModel

TTS_ENGINE = os.environ.get("TTS_ENGINE", "chatterbox").strip().lower()
TTS_MODEL_ID = os.environ.get("TRIO_TTS_MODEL", "ResembleAI/Chatterbox-Multilingual-pt-br")
CHATTERBOX_DIR = os.environ.get("CHATTERBOX_CKPT_DIR", "/models/chatterbox_ptbr")
CHATTERBOX_CODE_DIR = os.environ.get("CHATTERBOX_CODE_DIR", "/opt/chatterbox_src/chatterbox/src")
REF_FEM_PATH = os.environ.get("CHATBOT_REF_FEM", "/root/ref_ptbr_fem.wav")
REF_MALE_PATH = os.environ.get("CHATBOT_REF_MALE", "/root/ref_ptbr_male.mp3")
CROSSFADE_SAMPLES = 192  # 8 ms em 24 kHz para costura livre de estalos
TARGET_SR = 24_000

VOICE_REFS: Dict[str, Tuple[str, str]] = {
    "fem": (
        REF_FEM_PATH,
        "E aí eles têm muito, desde noventa e nove, a Funasa fez um.",
    ),
    "male": (
        REF_MALE_PATH,
        "A propriedade privada dos meios de produção não possui justificativa ética.",
    ),
}

_tts_model: Any = None
_active_engine: str = ""
_voice_conds: Dict[str, Any] = {}
_prepared_wavs: Dict[str, str] = {}
_gpu_lock = threading.Lock()


class TtsRequest(BaseModel):
    text: str
    voice: str = "fem"
    chunk_size: int = 6
    exaggeration: float = 0.48
    cfg_weight: float = 0.35
    temperature: float = 0.72


def _prepare_clean_wav(raw_path: str, tag: str) -> str:
    """Garante clipe limpo em 24 kHz mono PCM16 para condicionamento vocal estável."""
    out_wav = f"/tmp/chatbot_ref_{tag}.wav"
    if os.path.exists(out_wav) and os.path.getsize(out_wav) > 16_000:
        return out_wav
    if os.path.exists(raw_path):
        ffmpeg_bin = shutil.which("ffmpeg") or "ffmpeg"
        subprocess.run(
            [
                ffmpeg_bin,
                "-y",
                "-i",
                raw_path,
                "-af",
                "highpass=f=75,loudnorm=I=-16:TP=-1.5:LRA=9",
                "-ar",
                "24000",
                "-ac",
                "1",
                "-c:a",
                "pcm_s16le",
                out_wav,
            ],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        return out_wav

    tmp_mp3 = f"/tmp/chatbot_ref_{tag}.mp3"
    edge_bin = os.path.join(os.path.dirname(sys.executable), "edge-tts")
    edge_voice = "pt-BR-FranciscaNeural" if tag == "fem" else "pt-BR-AntonioNeural"
    subprocess.run(
        [
            edge_bin if os.path.exists(edge_bin) else "edge-tts",
            "--voice",
            edge_voice,
            "--text",
            VOICE_REFS[tag][1],
            "--write-media",
            tmp_mp3,
        ],
        check=True,
    )
    ffmpeg_bin = shutil.which("ffmpeg") or "ffmpeg"
    subprocess.run(
        [ffmpeg_bin, "-y", "-i", tmp_mp3, "-ar", "24000", "-ac", "1", "-c:a", "pcm_s16le", out_wav],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    return out_wav


def _to_mono_24k_float(audio: np.ndarray, src_sr: int) -> np.ndarray:
    arr = np.asarray(audio, dtype=np.float32).squeeze()
    if arr.size == 0:
        return np.zeros(0, dtype=np.float32)
    if arr.ndim > 1:
        arr = arr.mean(axis=0)
    if src_sr != TARGET_SR and src_sr > 0 and arr.size > 1:
        target_len = max(1, int(round(arr.shape[0] * TARGET_SR / float(src_sr))))
        x_old = np.linspace(0.0, 1.0, num=arr.shape[0], endpoint=False)
        x_new = np.linspace(0.0, 1.0, num=target_len, endpoint=False)
        arr = np.interp(x_new, x_old, arr).astype(np.float32)
    return np.clip(arr, -0.96, 0.96)


def _float_to_pcm16(arr: np.ndarray) -> bytes:
    if arr.size == 0:
        return b""
    return (np.clip(arr, -0.98, 0.98) * 32767.0).astype("<i2").tobytes()


def _warmup_chatterbox() -> None:
    global _tts_model, _active_engine
    import torch

    if os.path.isdir(CHATTERBOX_CODE_DIR) and CHATTERBOX_CODE_DIR not in sys.path:
        sys.path.insert(0, CHATTERBOX_CODE_DIR)

    from chatterbox.tts import ChatterboxTTS  # type: ignore

    device = "cuda" if torch.cuda.is_available() else "cpu"
    ckpt = Path(CHATTERBOX_DIR)
    if (ckpt / "t3_pt_br.safetensors").is_file() and (ckpt / "s3gen_v3.pt").is_file() and (ckpt / "ve.pt").is_file():
        _tts_model = ChatterboxTTS.from_local(
            ckpt,
            device=device,
            t3_filename="t3_pt_br.safetensors",
            s3gen_filename="s3gen_v3.pt",
        )
    else:
        _tts_model = ChatterboxTTS.from_pretrained(device=device)

    _active_engine = "chatterbox-pt-br"
    default_conds = _tts_model.conds

    for tag, (raw_path, _) in VOICE_REFS.items():
        try:
            clean_wav = _prepare_clean_wav(raw_path, tag)
            _prepared_wavs[tag] = clean_wav
            _tts_model.prepare_conditionals(clean_wav, exaggeration=0.48)
            _voice_conds[tag] = copy.copy(_tts_model.conds)
        except Exception as exc:
            print(f"[tts_sidecar] prepare_conditionals({tag}) aviso: {exc}", file=sys.stderr, flush=True)
            if default_conds is not None:
                _voice_conds[tag] = default_conds

    # Otimização Ada/L40S: converte o backbone T3 (originalmente float32) para bfloat16 (~2x mais rápido!)
    if device == "cuda":
        try:
            _tts_model.t3.to(dtype=torch.bfloat16)
            for tag, cond in _voice_conds.items():
                if cond is not None and getattr(cond, "t3", None) is not None:
                    cond.t3 = cond.t3.to(device=device, dtype=torch.bfloat16)
            if hasattr(_tts_model.t3, "_step_compilation_target"):
                _tts_model.t3._step_compilation_target = torch.compile(
                    _tts_model.t3._step_compilation_target,
                    fullgraph=True,
                    backend="cudagraphs",
                )
            print("[tts_sidecar] Chatterbox PT-BR acelerado em bfloat16 + cudagraphs!", flush=True)
        except Exception as exc:
            print(f"[tts_sidecar] aviso ao ativar bf16/cudagraphs (seguindo com autocast): {exc}", file=sys.stderr, flush=True)

    # Warmup de 2 frases curtas em PT-BR ANTES do GPU Memory Snapshot
    if "fem" in _voice_conds:
        _tts_model.conds = _voice_conds["fem"]
    with torch.inference_mode(), torch.amp.autocast("cuda", dtype=torch.bfloat16, enabled=(device == "cuda")):
        for phrase in ("Pronto para conversar.", "Tudo certo por aqui."):
            _ = _tts_model.generate(
                phrase,
                exaggeration=0.48,
                cfg_weight=0.35,
                temperature=0.72,
                language_id="pt",
            )


def _warmup_qwen_fallback() -> None:
    global _tts_model, _active_engine
    import torch
    from faster_qwen3_tts import FasterQwen3TTS  # type: ignore

    use_cuda = torch.cuda.is_available()
    torch_dtype = torch.bfloat16 if use_cuda else torch.float32
    _tts_model = FasterQwen3TTS.from_pretrained(
        TTS_MODEL_ID,
        device="cuda" if use_cuda else "cpu",
        dtype=torch_dtype,
        attn_implementation="sdpa",
        local_files_only=os.path.isdir(TTS_MODEL_ID),
    )
    _active_engine = "faster-qwen3-tts"
    for tag, (raw_path, ref_text) in VOICE_REFS.items():
        clean_wav = _prepare_clean_wav(raw_path, tag)
        _prepared_wavs[tag] = clean_wav
        try:
            _voice_conds[tag] = _tts_model.model.create_voice_clone_prompt(
                ref_audio=clean_wav,
                ref_text=ref_text,
                x_vector_only_mode=False,
            )
        except Exception as exc:
            print(f"[tts_sidecar] create_voice_clone_prompt ({tag}) aviso: {exc}", file=sys.stderr, flush=True)


def warmup_sidecar() -> None:
    if _tts_model is not None:
        return
    if TTS_ENGINE == "qwen":
        _warmup_qwen_fallback()
        return
    _warmup_chatterbox()


def _iter_pcm_chunks_from_array(arr: np.ndarray, chunk_samples: int = 2400) -> Iterator[bytes]:
    """Fatia áudio 24 kHz em pacotes de 100 ms com fade-in/fade-out suave contra estalos."""
    n = arr.shape[0]
    if n == 0:
        return
    fade = min(CROSSFADE_SAMPLES, n // 4)
    if fade > 0:
        ramp = np.linspace(0.0, 1.0, num=fade, dtype=np.float32)
        arr = arr.copy()
        arr[:fade] *= ramp
        arr[-fade:] *= (1.0 - ramp)
    for start in range(0, n, chunk_samples):
        piece = _float_to_pcm16(arr[start : start + chunk_samples])
        if piece:
            yield piece


def _stream_chatterbox(req: TtsRequest, tag: str) -> Iterator[bytes]:
    import torch

    text = req.text.strip()[:420]
    if not text:
        return
    use_cuda = torch.cuda.is_available()
    with _gpu_lock:
        if tag in _voice_conds:
            _tts_model.conds = _voice_conds[tag]
        elif "fem" in _voice_conds:
            _tts_model.conds = _voice_conds["fem"]
        with torch.inference_mode(), torch.amp.autocast("cuda", dtype=torch.bfloat16, enabled=use_cuda):
            wav_tensor = _tts_model.generate(
                text,
                exaggeration=max(0.25, min(1.5, float(req.exaggeration))),
                cfg_weight=max(0.1, min(1.0, float(req.cfg_weight))),
                temperature=max(0.2, min(1.2, float(req.temperature))),
                language_id="pt",
            )
        wav_np = wav_tensor.squeeze(0).detach().cpu().numpy()
        arr_24k = _to_mono_24k_float(wav_np, int(getattr(_tts_model, "sr", TARGET_SR)))
    yield from _iter_pcm_chunks_from_array(arr_24k, chunk_samples=2400)


def _stream_qwen(req: TtsRequest, tag: str) -> Iterator[bytes]:
    text = req.text.strip()
    if not text:
        return
    tail_overlap: Optional[np.ndarray] = None
    with _gpu_lock:
        for chunk, sr, _ in _tts_model.generate_voice_clone_streaming(
            text=text,
            language="Portuguese",
            ref_audio=None if tag in _voice_conds else _prepared_wavs.get(tag),
            ref_text=VOICE_REFS[tag][1],
            voice_clone_prompt=_voice_conds.get(tag),
            instruct=None,
            chunk_size=max(4, min(12, int(req.chunk_size))),
            xvec_only=False,
            non_streaming_mode=True,
            max_new_tokens=900,
            temperature=0.65,
            top_k=50,
            top_p=0.92,
            repetition_penalty=1.08,
        ):
            arr = _to_mono_24k_float(chunk, int(sr))
            if arr.size == 0:
                continue
            if tail_overlap is not None and arr.size > CROSSFADE_SAMPLES:
                fade_in = np.linspace(0.0, 1.0, num=CROSSFADE_SAMPLES, dtype=np.float32)
                arr[:CROSSFADE_SAMPLES] = tail_overlap * (1.0 - fade_in) + arr[:CROSSFADE_SAMPLES] * fade_in
            if arr.size > CROSSFADE_SAMPLES:
                tail_overlap = arr[-CROSSFADE_SAMPLES:].copy()
                emit = arr[:-CROSSFADE_SAMPLES]
            else:
                tail_overlap = None
                emit = arr
            pcm = _float_to_pcm16(emit)
            if pcm:
                yield pcm
    if tail_overlap is not None and tail_overlap.size > 0:
        pcm = _float_to_pcm16(tail_overlap)
        if pcm:
            yield pcm


def _stream_pcm(req: TtsRequest) -> Iterator[bytes]:
    warmup_sidecar()
    tag = "male" if req.voice == "male" else "fem"
    if _active_engine == "faster-qwen3-tts":
        yield from _stream_qwen(req, tag)
    else:
        yield from _stream_chatterbox(req, tag)


def create_sidecar_app() -> FastAPI:
    app = FastAPI(title="Chatbot Chatterbox PT-BR TTS Sidecar", version="4.0.0")

    @app.get("/health")
    def health() -> JSONResponse:
        return JSONResponse({
            "status": "ok",
            "ready": _tts_model is not None,
            "engine": _active_engine or TTS_ENGINE,
            "model": TTS_MODEL_ID,
            "sample_rate": TARGET_SR,
            "voices": sorted(_voice_conds.keys()) or ["fem", "male"],
        })

    @app.post("/tts_stream")
    def tts_stream(body: TtsRequest) -> StreamingResponse:
        return StreamingResponse(_stream_pcm(body), media_type="application/octet-stream")

    return app


if __name__ == "__main__":
    import uvicorn

    warmup_sidecar()
    port = int(os.environ.get("TTS_SIDECAR_PORT", "8001"))
    uvicorn.run(create_sidecar_app(), host="127.0.0.1", port=port, log_level="warning")
