"""Sidecar de síntese vocal em streaming natural (`FasterQwen3TTS` + `Qwen/Qwen3-TTS-12Hz-1.7B-Base`).

Configuração estrita do repositório oficial:
- Sem parâmetro `instruct` (não suportado pelo modelo Base).
- `non_streaming_mode=True` com pré-preenchimento completo da cláusula antes do decode
  em streaming (`chunk_size=6`, ~170 ms até o 1º pacote), garantindo prosódia correta de
  português brasileiro (acentos, perguntas `?` e ênfase `!`) e zero sotaque estrangeiro.
- Duas vozes fixas travadas em memória via `voice_clone_prompt` (`fem` padrão e `male`
  opcional), impedindo alternância aleatória entre voz masculina e feminina.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import threading
from typing import Dict, Iterator, Optional, Tuple

import numpy as np
from fastapi import FastAPI
from fastapi.responses import JSONResponse, StreamingResponse
from pydantic import BaseModel

TTS_MODEL_ID = os.environ.get("TRIO_TTS_MODEL", "Qwen/Qwen3-TTS-12Hz-1.7B-Base")
REF_FEM_PATH = os.environ.get("CHATBOT_REF_FEM", "/root/ref_ptbr_fem.wav")
REF_MALE_PATH = os.environ.get("CHATBOT_REF_MALE", "/root/ref_ptbr_male.mp3")
CROSSFADE_SAMPLES = 192  # 8 ms em 24 kHz para costura livre de estalos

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

_tts_model = None
_voice_prompts: Dict[str, object] = {}
_prepared_wavs: Dict[str, str] = {}
_gpu_lock = threading.Lock()


class TtsRequest(BaseModel):
    text: str
    voice: str = "fem"
    chunk_size: int = 6


def _prepare_clean_wav(raw_path: str, tag: str) -> str:
    """Garante clipe limpo em 24 kHz mono PCM16 para clonagem ICL estável."""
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

    # Fallback só se os arquivos embarcados não estiverem presentes fora da Modal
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
    if src_sr != 24000 and src_sr > 0 and arr.size > 1:
        target_len = max(1, int(round(arr.shape[0] * 24000 / float(src_sr))))
        x_old = np.linspace(0.0, 1.0, num=arr.shape[0], endpoint=False)
        x_new = np.linspace(0.0, 1.0, num=target_len, endpoint=False)
        arr = np.interp(x_new, x_old, arr).astype(np.float32)
    return np.clip(arr, -0.96, 0.96)


def _float_to_pcm16(arr: np.ndarray) -> bytes:
    if arr.size == 0:
        return b""
    return (np.clip(arr, -0.98, 0.98) * 32767.0).astype("<i2").tobytes()


def warmup_sidecar() -> None:
    """Carrega Qwen3-TTS-12Hz-1.7B-Base com CUDA Graphs e fixa prompts ICL PT-BR."""
    global _tts_model
    if _tts_model is not None:
        return
    import torch
    from faster_qwen3_tts import FasterQwen3TTS

    use_cuda = torch.cuda.is_available()
    env_dtype = os.environ.get("TTS_DTYPE", "").strip().lower()
    if env_dtype == "float16":
        torch_dtype = torch.float16
    elif env_dtype == "bfloat16":
        torch_dtype = torch.bfloat16
    elif use_cuda:
        # Turing (T4 sm_75) usa float16 nativo; Ampere/Ada/Hopper (sm >= 80) usam bfloat16.
        major, _ = torch.cuda.get_device_capability(0)
        torch_dtype = torch.bfloat16 if major >= 8 else torch.float16
    else:
        torch_dtype = torch.float32

    _tts_model = FasterQwen3TTS.from_pretrained(
        TTS_MODEL_ID,
        device="cuda" if use_cuda else "cpu",
        dtype=torch_dtype,
        attn_implementation="sdpa",
        local_files_only=os.path.isdir(TTS_MODEL_ID),
    )

    for tag, (raw_path, ref_text) in VOICE_REFS.items():
        clean_wav = _prepare_clean_wav(raw_path, tag)
        _prepared_wavs[tag] = clean_wav
        try:
            _voice_prompts[tag] = _tts_model.model.create_voice_clone_prompt(
                ref_audio=clean_wav,
                ref_text=ref_text,
                x_vector_only_mode=False,
            )
        except Exception as exc:
            print(f"[tts_sidecar] create_voice_clone_prompt ({tag}) aviso: {exc}", file=sys.stderr, flush=True)

    # Captura os CUDA Graphs com a voz padrão ("fem") e `non_streaming_mode=True`
    default_tag = "fem"
    for chunk, sr, _ in _tts_model.generate_voice_clone_streaming(
        text="Pronto para conversar.",
        language="Portuguese",
        ref_audio=None if default_tag in _voice_prompts else _prepared_wavs.get(default_tag),
        ref_text=VOICE_REFS[default_tag][1],
        voice_clone_prompt=_voice_prompts.get(default_tag),
        instruct=None,
        chunk_size=6,
        xvec_only=False,
        non_streaming_mode=True,
        append_silence=True,
        temperature=0.72,
        top_p=0.88,
        top_k=30,
        repetition_penalty=1.08,
    ):
        _ = (chunk.shape, sr)


app = FastAPI(title="Chatbot FasterQwen3TTS Sidecar", version="3.0.0")


@app.get("/health")
def health() -> JSONResponse:
    return JSONResponse({
        "status": "ok",
        "model": TTS_MODEL_ID,
        "repo": "https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-Base",
        "voices": list(VOICE_REFS.keys()),
        "ready": _tts_model is not None,
    })


@app.post("/tts_stream")
def tts_stream(req: TtsRequest) -> StreamingResponse:
    warmup_sidecar()
    text = req.text.strip()
    if not text:
        return StreamingResponse(iter(()), media_type="application/octet-stream")

    voice_tag = "male" if req.voice == "male" else "fem"
    ref_text = VOICE_REFS[voice_tag][1]
    prompt = _voice_prompts.get(voice_tag)
    fallback_wav = _prepared_wavs.get(voice_tag)

    def _generate() -> Iterator[bytes]:
        assert _tts_model is not None
        import torch

        chunk_steps = max(4, min(req.chunk_size, 12))
        overlap_tail = np.zeros(0, dtype=np.float32)
        first_chunk = True

        with _gpu_lock, torch.inference_mode():
            stream = _tts_model.generate_voice_clone_streaming(
                text=text,
                language="Portuguese",
                ref_audio=None if prompt is not None else fallback_wav,
                ref_text=ref_text,
                voice_clone_prompt=prompt,
                instruct=None,
                chunk_size=chunk_steps,
                xvec_only=False,
                non_streaming_mode=True,
                append_silence=True,
                temperature=0.72,
                top_p=0.88,
                top_k=30,
                repetition_penalty=1.08,
            )
            for chunk, sr, _ in stream:
                arr = _to_mono_24k_float(chunk, sr)
                if arr.size == 0:
                    continue
                if first_chunk:
                    first_chunk = False
                    active = np.where(np.abs(arr) > 0.008)[0]
                    if active.size > 0 and active[0] > 1920:
                        arr = arr[active[0] - 480 :]
                    ramp = min(96, arr.size)
                    if ramp > 0:
                        arr[:ramp] *= np.linspace(0.0, 1.0, ramp, dtype=np.float32)

                if overlap_tail.size > 0:
                    n = min(overlap_tail.size, arr.size, CROSSFADE_SAMPLES)
                    if n > 0:
                        w = np.linspace(0.0, 1.0, n, dtype=np.float32)
                        blended = overlap_tail[-n:] * (1.0 - w) + arr[:n] * w
                        emit = (
                            np.concatenate([overlap_tail[:-n], blended, arr[n:]])
                            if overlap_tail.size > n
                            else np.concatenate([blended, arr[n:]])
                        )
                    else:
                        emit = np.concatenate([overlap_tail, arr])
                else:
                    emit = arr

                if emit.size > CROSSFADE_SAMPLES:
                    out_arr = emit[:-CROSSFADE_SAMPLES]
                    overlap_tail = emit[-CROSSFADE_SAMPLES:].copy()
                    pcm = _float_to_pcm16(out_arr)
                    if pcm:
                        yield pcm
                else:
                    overlap_tail = emit

        if overlap_tail.size > 0:
            ramp = min(96, overlap_tail.size)
            overlap_tail[-ramp:] *= np.linspace(1.0, 0.0, ramp, dtype=np.float32)
            pcm = _float_to_pcm16(overlap_tail)
            if pcm:
                yield pcm

    return StreamingResponse(_generate(), media_type="application/octet-stream")


if __name__ == "__main__":
    import uvicorn

    warmup_sidecar()
    uvicorn.run(app, host="127.0.0.1", port=int(os.environ.get("TTS_SIDECAR_PORT", "8001")), log_level="warning")
