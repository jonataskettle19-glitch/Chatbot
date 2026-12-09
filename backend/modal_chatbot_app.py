"""Deploy Serverless GPU Split-Service na Modal (v4.0 — 5 Repos Hugging Face + Chandra OCR 2).

Arquitetura de ultra-baixa latência + 95–99% menos custo ocioso (`min_containers=0` -> $0,00 parado):
1. `ChatbotService` (L40S 48 GB · Chat Principal):
   - Cérebro: `HauhauCS/Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-MTP`
     (`Q4_K_M` + `mmproj-BF16` visão + `mtp-gemma-4-31B-it.gguf` ~53% mais rápido com speculative MTP!)
   - Ouvido: `alefiury/parakeet-tdt-0.6b-v3-ptBR-TAGARELA-onnx` (`onnx-asr` int8 em CPU, ~35 ms, 0 MB VRAM!)
   - VAD: `crash-sv/scribe-silero-vad` (`silero_vad.onnx` v6.2, ~0,25 ms/frame, barge-in ~64 ms!)
   - Boca: `ResembleAI/Chatterbox-Multilingual-pt-br` (`t3_pt_br.safetensors` + `s3gen_v3.pt`, PT-BR natural!)
2. `LiveRealtimeService` (L40S 48 GB · Modo Ao Vivo Câmera + Voz):
   - Cérebro MoE ultra-veloz (apenas 4B ativos/token!): `HauhauCS/Gemma4-26B-A4B-Uncensored-HauhauCS-Balanced`
     (`Q4_K_M` + `mmproj-f16` visão em tempo real)
   - Mesmo trio de áudio ultra-rápido dentro do MESMO container (zero saltos de rede!):
     Silero VAD ONNX + Parakeet TDT 0.6B PT-BR ONNX + Chatterbox Multilingual PT-BR.
3. `ChandraOcrService` (L4 24 GB · ~2,4x mais barata):
   - `datalab-to/chandra-ocr-2` especialista em letra cursiva / redação ENEM C1.
"""

from __future__ import annotations

import base64
import io
import os
import shutil
import subprocess
import sys
import threading
import time
import urllib.request
from typing import Optional

import modal

APP_NAME = "chatbot-heretic"
VOLUME_NAME = "axioma-trio-models"

# 1) Chat principal (31B QAT Uncensored Balanced + mmproj BF16 + MTP speculative head)
CHAT_HF_REPO = "HauhauCS/Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-MTP"
CHAT_GGUF_FILE = "Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-Q4_K_M.gguf"
CHAT_MMPROJ_FILE = "mmproj-Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-BF16.gguf"
CHAT_MTP_FILE = "mtp-gemma-4-31B-it.gguf"
CHAT_ALIAS = "gemma4-31b-qat-balanced-mtp"

# 2) Live em tempo real (26B-A4B MoE = 4B ativos + mmproj f16)
LIVE_HF_REPO = "HauhauCS/Gemma4-26B-A4B-Uncensored-HauhauCS-Balanced"
LIVE_GGUF_FILE = "Gemma4-26B-A4B-Uncensored-HauhauCS-Balanced-Q4_K_M.gguf"
LIVE_MMPROJ_FILE = "mmproj-Gemma4-26B-A4B-Uncensored-HauhauCS-Balanced-f16.gguf"
LIVE_ALIAS = "gemma4-26b-a4b-balanced-live"

# 3) VAD (Silero v6.2 ONNX) + 4) ASR (Parakeet TDT 0.6B v3 PT-BR TAGARELA ONNX) + 5) TTS (Chatterbox PT-BR)
SILERO_HF_REPO = "crash-sv/scribe-silero-vad"
PARAKEET_HF_REPO = "alefiury/parakeet-tdt-0.6b-v3-ptBR-TAGARELA-onnx"
CHATTERBOX_PTBR_REPO = "ResembleAI/Chatterbox-Multilingual-pt-br"
CHATTERBOX_BASE_REPO = "ResembleAI/chatterbox"
CHANDRA_MODEL_ID = os.environ.get("CHANDRA_OCR_MODEL", "datalab-to/chandra-ocr-2")

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT_DIR = os.path.dirname(HERE)
LOCAL_SERVER_PATH = os.path.join(HERE, "chatbot_server.py")
LOCAL_SIDECAR_PATH = os.path.join(HERE, "tts_sidecar_server.py")
LOCAL_SILERO_PATH = os.path.join(HERE, "silero_vad_onnx.py")
LOCAL_KAGGLE_CTRL = os.path.join(HERE, "kaggle_controller.py")
LOCAL_FSRS7 = os.path.join(HERE, "fsrs7_engine.py")
LOCAL_VISION_PRE = os.path.join(HERE, "vision_preprocess.py")
LOCAL_VOICE_HELPERS = os.path.join(HERE, "voice_loop_helpers.py")
LOCAL_FEM_REF = os.path.join(ROOT_DIR, "assets", "ref_ptbr_fem.wav")
LOCAL_MALE_REF = os.path.join(ROOT_DIR, "assets", "ref_ptbr_male.mp3")

app = modal.App(APP_NAME)
model_volume = modal.Volume.from_name(VOLUME_NAME, create_if_missing=True)

# ---------------------------------------------------------------------------
# Imagem compartilhada — llama.cpp server-cuda + Parakeet ONNX + Silero VAD + Chatterbox PT-BR (venv isolado)
# ---------------------------------------------------------------------------
image = (
    modal.Image.from_registry("ghcr.io/ggml-org/llama.cpp:server-cuda", add_python="3.11")
    .entrypoint([])
    .apt_install("git", "ffmpeg", "libsndfile1", "sox", "libsox-fmt-all", "libgl1", "libglib2.0-0")
    .pip_install(
        "onnx-asr[cpu,hub]",
        "onnxruntime",
        "fastapi[standard]",
        "websockets",
        "httpx",
        "huggingface_hub",
        "soundfile",
        "numpy",
        "Pillow",
        "opencv-python-headless",
        "edge-tts",
    )
    .run_commands(
        # Clona apenas o código leve de inferência do Space oficial Chatterbox PT-BR (sem pesos LFS)
        "GIT_LFS_SKIP_SMUDGE=1 git clone --depth 1 https://huggingface.co/spaces/ResembleAI/Chatterbox-Multilingual-TTS-pt-br /opt/chatterbox_src",
        # Venv 100% isolado para Chatterbox V3 PT-BR (zero conflito com onnx-asr/fastapi no Python principal)
        "python -m venv /opt/tts_venv",
        "/opt/tts_venv/bin/pip install --upgrade pip",
        "/opt/tts_venv/bin/pip install --extra-index-url https://download.pytorch.org/whl/cu128 "
        "torch==2.8.0 torchaudio==2.8.0 numpy==1.26.0 resampy==0.4.3 librosa==0.10.0 s3tokenizer "
        "transformers==4.46.3 diffusers==0.29.0 omegaconf==2.3.0 resemble-perth==1.0.1 "
        "silero-vad==5.1.2 conformer==0.3.2 safetensors huggingface_hub fastapi uvicorn pydantic edge-tts",
    )
    .env(
        {
            "HF_HOME": "/models/hf",
            "CHATBOT_PROVIDER": "modal-l40s",
            "TRIO_ASR_ENGINE": "parakeet",
            "PARAKEET_QUANT": "int8",
            "TTS_ENGINE": "chatterbox",
            "TRIO_TTS_MODEL": CHATTERBOX_PTBR_REPO,
            "CHATTERBOX_CKPT_DIR": "/models/chatterbox_ptbr",
            "CHATTERBOX_CODE_DIR": "/opt/chatterbox_src/chatterbox/src",
            "SILERO_VAD_ONNX_PATH": "/models/silero_vad/silero_vad.onnx",
            "CHATBOT_REF_FEM": "/root/ref_ptbr_fem.wav",
            "CHATBOT_REF_MALE": "/root/ref_ptbr_male.mp3",
            "TRIO_TTS_SIDECAR_URL": "http://127.0.0.1:8001/tts_stream",
        }
    )
    .add_local_file(LOCAL_SERVER_PATH, "/root/chatbot_server.py")
    .add_local_file(LOCAL_SIDECAR_PATH, "/root/tts_sidecar_server.py")
    .add_local_file(LOCAL_SILERO_PATH, "/root/silero_vad_onnx.py")
    .add_local_file(LOCAL_KAGGLE_CTRL, "/root/kaggle_controller.py")
    .add_local_file(LOCAL_FSRS7, "/root/fsrs7_engine.py")
    .add_local_file(LOCAL_VISION_PRE, "/root/vision_preprocess.py")
    .add_local_file(LOCAL_VOICE_HELPERS, "/root/voice_loop_helpers.py")
    .add_local_file(LOCAL_FEM_REF, "/root/ref_ptbr_fem.wav")
    .add_local_file(LOCAL_MALE_REF, "/root/ref_ptbr_male.mp3")
)

# ---------------------------------------------------------------------------
# Imagem dedicada — Chandra OCR 2 (~4B) em NVIDIA L4 (2,4x mais barata!)
# ---------------------------------------------------------------------------
ocr_image = (
    modal.Image.debian_slim(python_version="3.11")
    .apt_install("libgl1", "libglib2.0-0")
    .pip_install(
        "torch",
        "torchvision",
        "transformers>=4.52.0",
        "accelerate",
        "qwen-vl-utils",
        "huggingface_hub",
        "fastapi[standard]",
        "pydantic",
        "Pillow",
        "numpy",
        "opencv-python-headless",
    )
    .env(
        {
            "HF_HOME": "/models/hf",
            "CHANDRA_OCR_MODEL": CHANDRA_MODEL_ID,
        }
    )
    .add_local_file(LOCAL_VISION_PRE, "/root/vision_preprocess.py")
)


def _ensure_shared_audio_assets() -> tuple[str, str, str, bool]:
    """Garante Silero VAD ONNX, Parakeet PT-BR int8 ONNX e Chatterbox PT-BR cacheados no Volume."""
    from huggingface_hub import hf_hub_download

    downloaded = False

    # 1. Silero VAD v6.2 ONNX (~2.2 MB)
    vad_dir = "/models/silero_vad"
    os.makedirs(vad_dir, exist_ok=True)
    vad_path = os.path.join(vad_dir, "silero_vad.onnx")
    if not (os.path.isfile(vad_path) and os.path.getsize(vad_path) > 500_000):
        hf_hub_download(repo_id=SILERO_HF_REPO, filename="silero_vad.onnx", local_dir=vad_dir)
        hf_hub_download(repo_id=SILERO_HF_REPO, filename="config.json", local_dir=vad_dir)
        downloaded = True

    # 2. Parakeet TDT 0.6B v3 PT-BR TAGARELA ONNX int8 (~642 MB)
    parakeet_dir = "/models/parakeet_ptbr"
    os.makedirs(parakeet_dir, exist_ok=True)
    parakeet_files = (
        "config.json",
        "vocab.txt",
        "nemo128.onnx",
        "encoder-model.int8.onnx",
        "decoder_joint-model.int8.onnx",
    )
    for fn in parakeet_files:
        fp = os.path.join(parakeet_dir, fn)
        if not (os.path.isfile(fp) and os.path.getsize(fp) > 100):
            hf_hub_download(repo_id=PARAKEET_HF_REPO, filename=fn, local_dir=parakeet_dir)
            downloaded = True

    # 3. Chatterbox Multilingual PT-BR V3 (~3.05 GB total)
    cb_dir = "/models/chatterbox_ptbr"
    os.makedirs(cb_dir, exist_ok=True)
    for fn in ("t3_pt_br.safetensors", "s3gen_v3.pt", "grapheme_mtl_merged_expanded_v1.json"):
        fp = os.path.join(cb_dir, fn)
        if not (os.path.isfile(fp) and os.path.getsize(fp) > 1_000):
            hf_hub_download(repo_id=CHATTERBOX_PTBR_REPO, filename=fn, local_dir=cb_dir)
            downloaded = True
    for fn in ("ve.pt", "conds.pt"):
        fp = os.path.join(cb_dir, fn)
        if not (os.path.isfile(fp) and os.path.getsize(fp) > 1_000):
            hf_hub_download(repo_id=CHATTERBOX_BASE_REPO, filename=fn, local_dir=cb_dir)
            downloaded = True

    return vad_path, parakeet_dir, cb_dir, downloaded


def _llama_supports_flag(llama_bin: str, flag: str) -> bool:
    try:
        out = subprocess.check_output([llama_bin, "--help"], stderr=subprocess.STDOUT, text=True, timeout=15)
        return flag in out
    except Exception:
        return False


def _start_llama_and_sidecar(
    *,
    gguf_path: str,
    mmproj_path: str,
    alias: str,
    ctx_size: int,
    mtp_path: Optional[str] = None,
    chatterbox_dir: str = "/models/chatterbox_ptbr",
) -> tuple[subprocess.Popen, subprocess.Popen]:
    llama_bin = next(
        (p for p in (shutil.which("llama-server"), "/app/llama-server", "/llama-server") if p and os.path.exists(p)),
        "llama-server",
    )
    cmd = [
        llama_bin,
        "-m",
        gguf_path,
        "--mmproj",
        mmproj_path,
        "--host",
        "127.0.0.1",
        "--port",
        "8000",
        "-ngl",
        "99",
        "-fa",
        "on",
        "-b",
        "2048",
        "-ub",
        "2048",
        "--parallel",
        "2",
        "--ctx-size",
        str(ctx_size),
        "--cache-type-k",
        "q8_0",
        "--cache-type-v",
        "q8_0",
        "--reasoning",
        "auto",
        "--jinja",
        "--alias",
        alias,
    ]
    if mtp_path and os.path.isfile(mtp_path) and _llama_supports_flag(llama_bin, "--spec-type"):
        cmd.extend(["-md", mtp_path, "--spec-type", "draft-mtp"])
        print(f"[modal] MTP speculative decoding ATIVO: {os.path.basename(mtp_path)}", flush=True)
    elif mtp_path and os.path.isfile(mtp_path):
        print("[modal] Aviso: build atual do llama-server sem --spec-type; iniciando 31B QAT sem MTP.", flush=True)

    llm_proc = subprocess.Popen(cmd)

    sidecar_env = os.environ.copy()
    sidecar_env["TTS_ENGINE"] = "chatterbox"
    sidecar_env["TRIO_TTS_MODEL"] = CHATTERBOX_PTBR_REPO
    sidecar_env["CHATTERBOX_CKPT_DIR"] = chatterbox_dir
    sidecar_env["CHATTERBOX_CODE_DIR"] = "/opt/chatterbox_src/chatterbox/src"
    sidecar_env["TTS_SIDECAR_PORT"] = "8001"
    tts_proc = subprocess.Popen(["/opt/tts_venv/bin/python", "/root/tts_sidecar_server.py"], env=sidecar_env)

    deadline = time.monotonic() + 360.0
    llm_ok = False
    tts_ok = False
    while time.monotonic() < deadline:
        if llm_proc.poll() is not None:
            raise RuntimeError(f"llama-server saiu com código {llm_proc.returncode}.")
        if tts_proc.poll() is not None:
            raise RuntimeError(f"tts_sidecar (Chatterbox PT-BR) saiu com código {tts_proc.returncode}.")
        if not llm_ok:
            try:
                with urllib.request.urlopen("http://127.0.0.1:8000/health", timeout=2.0) as r:
                    llm_ok = r.status == 200
            except Exception:
                pass
        if not tts_ok:
            try:
                with urllib.request.urlopen("http://127.0.0.1:8001/health", timeout=2.0) as r:
                    tts_ok = r.status == 200
            except Exception:
                pass
        if llm_ok and tts_ok:
            # 1-token dry-run para congelar kernels CUDA e cache KV do llama-server dentro do GPU Memory Snapshot!
            try:
                import json as _json

                w_req = urllib.request.Request(
                    "http://127.0.0.1:8000/v1/chat/completions",
                    data=_json.dumps(
                        {
                            "model": alias,
                            "messages": [{"role": "user", "content": "Oi"}],
                            "max_tokens": 2,
                            "temperature": 0.0,
                            "chat_template_kwargs": {"enable_thinking": False},
                        }
                    ).encode("utf-8"),
                    headers={"Content-Type": "application/json"},
                    method="POST",
                )
                with urllib.request.urlopen(w_req, timeout=30) as wr:
                    wr.read()
                print(f"[modal] llama-server warmup 1-token congelado no GPU Snapshot ({alias})!", flush=True)
            except Exception as wexc:
                print(f"[modal] aviso warmup llama-server: {wexc}", flush=True)
            return llm_proc, tts_proc
        time.sleep(1.0)
    raise TimeoutError(f"Timeout aguardando serviços (llm={llm_ok}, tts={tts_ok}).")


# ---------------------------------------------------------------------------
# 1. Chat Principal — Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-MTP + mmproj BF16
# ---------------------------------------------------------------------------
@app.cls(
    image=image,
    gpu="L40S",
    volumes={"/models": model_volume},
    min_containers=0,
    max_containers=1,
    scaledown_window=8,  # 8s após a última palavra do output -> DESLIGA PARA $0,00!
    enable_memory_snapshot=True,
    experimental_options={"enable_gpu_snapshot": True},  # NVIDIA CUDA Checkpoint VRAM snapshot!
    timeout=900,
    startup_timeout=900,
)
@modal.concurrent(max_inputs=12)
class ChatbotService:
    @modal.enter(snap=True)
    def prepare_snapshot(self) -> None:
        if "/root" not in sys.path:
            sys.path.insert(0, "/root")

        import fastapi  # noqa: F401
        import httpx  # noqa: F401
        import numpy  # noqa: F401
        import onnx_asr  # noqa: F401
        import onnxruntime  # noqa: F401
        import soundfile  # noqa: F401
        import uvicorn  # noqa: F401
        from chatbot_server import ChatbotBackend
        from huggingface_hub import hf_hub_download

        os.makedirs("/models/gguf/gemma4_31b_mtp", exist_ok=True)
        os.makedirs("/models/hf", exist_ok=True)

        vad_path, parakeet_dir, cb_dir, downloaded = _ensure_shared_audio_assets()
        self._vad_path = vad_path
        self._parakeet_dir = parakeet_dir
        self._chatterbox_dir = cb_dir
        os.environ["SILERO_VAD_ONNX_PATH"] = vad_path
        os.environ["CHATBOT_SERVICE_ROLE"] = "chat-main-31b-mtp"
        os.environ["CHATBOT_BRAIN_REPO"] = f"https://huggingface.co/{CHAT_HF_REPO}"

        gguf_dir = "/models/gguf/gemma4_31b_mtp"
        for attr, fname, min_sz in (
            ("_gguf_path", CHAT_GGUF_FILE, 100_000_000),
            ("_mmproj_path", CHAT_MMPROJ_FILE, 10_000_000),
            ("_mtp_path", CHAT_MTP_FILE, 10_000_000),
        ):
            fp = os.path.join(gguf_dir, fname)
            if os.path.isfile(fp) and os.path.getsize(fp) > min_sz:
                setattr(self, attr, fp)
            else:
                setattr(self, attr, hf_hub_download(repo_id=CHAT_HF_REPO, filename=fname, local_dir=gguf_dir))
                downloaded = True

        if downloaded:
            model_volume.commit()

        self._backend = ChatbotBackend(
            vllm_url="http://127.0.0.1:8000/v1/chat/completions",
            llm_model=CHAT_ALIAS,
            asr_model=parakeet_dir,
            asr_engine="parakeet",
            tts_model=CHATTERBOX_PTBR_REPO,
            tts_sidecar_url="http://127.0.0.1:8001/tts_stream",
        )
        self._backend.warmup()
        # GPU Memory Snapshot: carrega llama-server (31B QAT + mmproj + MTP) + Chatterbox PT-BR
        # direto na VRAM ANTES de congelar o snapshot CUDA!
        self._llm_proc, self._tts_proc = _start_llama_and_sidecar(
            gguf_path=self._gguf_path,
            mmproj_path=self._mmproj_path,
            mtp_path=self._mtp_path,
            alias=CHAT_ALIAS,
            ctx_size=12288,
            chatterbox_dir=self._chatterbox_dir,
        )

    @modal.enter(snap=False)
    def startup(self) -> None:
        if "/root" not in sys.path:
            sys.path.insert(0, "/root")
        # Garante fallback seguro caso o snapshot tenha sido invalidado/reiniciado
        if getattr(self, "_llm_proc", None) is None or self._llm_proc.poll() is not None:
            self._llm_proc, self._tts_proc = _start_llama_and_sidecar(
                gguf_path=self._gguf_path,
                mmproj_path=self._mmproj_path,
                mtp_path=self._mtp_path,
                alias=CHAT_ALIAS,
                ctx_size=12288,
                chatterbox_dir=self._chatterbox_dir,
            )

    @modal.exit()
    def shutdown(self) -> None:
        server = getattr(self, "_uvicorn_server", None)
        if server is not None:
            server.should_exit = True
        for attr in ("_tts_proc", "_llm_proc"):
            proc = getattr(self, attr, None)
            if proc is not None and proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    proc.kill()

    @modal.web_server(8080, startup_timeout=180.0)
    def web(self) -> None:
        if getattr(self, "_uvicorn_server", None) is not None:
            return
        if "/root" not in sys.path:
            sys.path.insert(0, "/root")
        import uvicorn
        from chatbot_server import create_app

        config = uvicorn.Config(
            create_app(self._backend),
            host="0.0.0.0",
            port=8080,
            ws="websockets-sansio",
            ws_per_message_deflate=False,
            log_level="info",
        )
        server = uvicorn.Server(config)
        self._uvicorn_server = server
        threading.Thread(target=server.run, daemon=True).start()


# ---------------------------------------------------------------------------
# 2. Live Tempo Real — Gemma4-26B-A4B MoE (4B ativos!) + mmproj f16 + Silero + Parakeet + Chatterbox
# ---------------------------------------------------------------------------
@app.cls(
    image=image,
    gpu="L40S",
    volumes={"/models": model_volume},
    min_containers=0,
    max_containers=1,
    scaledown_window=10,  # 10s após encerrar/silêncio -> DESLIGA PARA $0,00!
    enable_memory_snapshot=True,
    experimental_options={"enable_gpu_snapshot": True},  # NVIDIA CUDA Checkpoint VRAM snapshot!
    timeout=900,
    startup_timeout=900,
)
@modal.concurrent(max_inputs=12)
class LiveRealtimeService:
    @modal.enter(snap=True)
    def prepare_live_snapshot(self) -> None:
        if "/root" not in sys.path:
            sys.path.insert(0, "/root")

        import fastapi  # noqa: F401
        import httpx  # noqa: F401
        import numpy  # noqa: F401
        import onnx_asr  # noqa: F401
        import onnxruntime  # noqa: F401
        import soundfile  # noqa: F401
        import uvicorn  # noqa: F401
        from chatbot_server import ChatbotBackend
        from huggingface_hub import hf_hub_download

        os.makedirs("/models/gguf/gemma4_26b_a4b", exist_ok=True)
        os.makedirs("/models/hf", exist_ok=True)

        vad_path, parakeet_dir, cb_dir, downloaded = _ensure_shared_audio_assets()
        self._vad_path = vad_path
        self._parakeet_dir = parakeet_dir
        self._chatterbox_dir = cb_dir
        os.environ["SILERO_VAD_ONNX_PATH"] = vad_path
        os.environ["CHATBOT_SERVICE_ROLE"] = "live-realtime-26b-a4b"
        os.environ["CHATBOT_BRAIN_REPO"] = f"https://huggingface.co/{LIVE_HF_REPO}"

        gguf_dir = "/models/gguf/gemma4_26b_a4b"
        for attr, fname, min_sz in (
            ("_gguf_path", LIVE_GGUF_FILE, 100_000_000),
            ("_mmproj_path", LIVE_MMPROJ_FILE, 10_000_000),
        ):
            fp = os.path.join(gguf_dir, fname)
            if os.path.isfile(fp) and os.path.getsize(fp) > min_sz:
                setattr(self, attr, fp)
            else:
                setattr(self, attr, hf_hub_download(repo_id=LIVE_HF_REPO, filename=fname, local_dir=gguf_dir))
                downloaded = True

        if downloaded:
            model_volume.commit()

        self._backend = ChatbotBackend(
            vllm_url="http://127.0.0.1:8000/v1/chat/completions",
            llm_model=LIVE_ALIAS,
            asr_model=parakeet_dir,
            asr_engine="parakeet",
            tts_model=CHATTERBOX_PTBR_REPO,
            tts_sidecar_url="http://127.0.0.1:8001/tts_stream",
        )
        self._backend.warmup()
        self._llm_proc, self._tts_proc = _start_llama_and_sidecar(
            gguf_path=self._gguf_path,
            mmproj_path=self._mmproj_path,
            mtp_path=None,
            alias=LIVE_ALIAS,
            ctx_size=8192,
            chatterbox_dir=self._chatterbox_dir,
        )

    @modal.enter(snap=False)
    def startup_live(self) -> None:
        if "/root" not in sys.path:
            sys.path.insert(0, "/root")
        if getattr(self, "_llm_proc", None) is None or self._llm_proc.poll() is not None:
            self._llm_proc, self._tts_proc = _start_llama_and_sidecar(
                gguf_path=self._gguf_path,
                mmproj_path=self._mmproj_path,
                mtp_path=None,
                alias=LIVE_ALIAS,
                ctx_size=8192,
                chatterbox_dir=self._chatterbox_dir,
            )

    @modal.exit()
    def shutdown_live(self) -> None:
        server = getattr(self, "_uvicorn_server", None)
        if server is not None:
            server.should_exit = True
        for attr in ("_tts_proc", "_llm_proc"):
            proc = getattr(self, attr, None)
            if proc is not None and proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    proc.kill()

    @modal.web_server(8080, startup_timeout=180.0)
    def web(self) -> None:
        if getattr(self, "_uvicorn_server", None) is not None:
            return
        if "/root" not in sys.path:
            sys.path.insert(0, "/root")
        import uvicorn
        from chatbot_server import create_app

        config = uvicorn.Config(
            create_app(self._backend),
            host="0.0.0.0",
            port=8080,
            ws="websockets-sansio",
            ws_per_message_deflate=False,
            log_level="info",
        )
        server = uvicorn.Server(config)
        self._uvicorn_server = server
        threading.Thread(target=server.run, daemon=True).start()


# ---------------------------------------------------------------------------
# 3. Chandra OCR 2 (~4B) em NVIDIA L4 (24 GB · ~2,4x mais barata)
# ---------------------------------------------------------------------------
@app.cls(
    image=ocr_image,
    gpu="L4",
    volumes={"/models": model_volume},
    min_containers=0,
    max_containers=1,
    scaledown_window=15,
    enable_memory_snapshot=True,
    timeout=600,
    startup_timeout=600,
)
@modal.concurrent(max_inputs=8)
class ChandraOcrService:
    """Olho especialista em caligrafia cursiva e redações (`datalab-to/chandra-ocr-2`)."""

    @modal.enter(snap=True)
    def prepare_ocr_snapshot(self) -> None:
        if "/root" not in sys.path:
            sys.path.insert(0, "/root")
        import cv2  # noqa: F401
        import torch  # noqa: F401
        from PIL import Image  # noqa: F401
        from transformers import AutoModelForImageTextToText, AutoProcessor  # noqa: F401

        self._model = None
        self._processor = None
        self._model_id = os.environ.get("CHANDRA_OCR_MODEL", CHANDRA_MODEL_ID)

    @modal.enter(snap=False)
    def load_ocr_model(self) -> None:
        import torch
        from transformers import AutoModelForImageTextToText, AutoProcessor

        os.makedirs("/models/hf", exist_ok=True)
        local_dir = "/models/chandra_ocr_2"
        has_local = os.path.isfile(os.path.join(local_dir, "config.json"))
        src = local_dir if has_local else self._model_id
        self._processor = AutoProcessor.from_pretrained(src, trust_remote_code=True)
        self._model = AutoModelForImageTextToText.from_pretrained(
            src,
            torch_dtype=torch.bfloat16,
            device_map="auto",
            trust_remote_code=True,
        )
        self._model.eval()
        if not has_local:
            try:
                self._processor.save_pretrained(local_dir)
                self._model.save_pretrained(local_dir)
                model_volume.commit()
            except Exception:
                model_volume.commit()

    def _run_ocr(self, image_bytes: bytes, *, remove_shadow: bool = True, mode: str = "literal_handwriting") -> dict:
        import torch
        from PIL import Image
        from vision_preprocess import enhance_notebook_image

        t0 = time.monotonic()
        proc_bytes, meta = enhance_notebook_image(image_bytes, remove_shadow=remove_shadow, max_side=1800)
        img = Image.open(io.BytesIO(proc_bytes)).convert("RGB")

        prompts = {
            "literal_handwriting": (
                "Transcribe ALL handwritten cursive and printed text from this image LITERALLY in Portuguese, "
                "line by line, preserving exact spelling mistakes, abbreviations, crossed-out fragments as ~~word~~, "
                "and diagram labels. Do NOT autocorrect grammar or spelling."
            ),
            "math": (
                "Transcribe all handwritten math equations, formulas, arrows, and text in Markdown + LaTeX, "
                "preserving every step literally including any sign or calculation mistakes."
            ),
            "layout": "Convert this document to structured markdown layout preserving handwriting, tables, and diagrams.",
        }
        prompt = prompts.get(mode, prompts["literal_handwriting"])
        messages = [
            {
                "role": "user",
                "content": [
                    {"type": "image", "image": img},
                    {"type": "text", "text": prompt},
                ],
            }
        ]
        text_prompt = self._processor.apply_chat_template(messages, tokenize=False, add_generation_prompt=True)
        inputs = self._processor(text=[text_prompt], images=[img], return_tensors="pt").to(self._model.device)
        with torch.inference_mode():
            out_ids = self._model.generate(**inputs, max_new_tokens=1536, do_sample=False)
        gen_ids = out_ids[:, inputs["input_ids"].shape[1] :]
        text = self._processor.batch_decode(gen_ids, skip_special_tokens=True)[0].strip()
        elapsed_ms = int((time.monotonic() - t0) * 1000)
        return {
            "ok": True,
            "engine": self._model_id,
            "gpu": "NVIDIA L4 (24 GB)",
            "text": text,
            "elapsed_ms": elapsed_ms,
            "preprocess": meta,
        }

    @modal.asgi_app()
    def web(self):
        from fastapi import FastAPI
        from fastapi.responses import JSONResponse
        from pydantic import BaseModel

        ocr_app = FastAPI(title="Chandra OCR 2 Specialist (Modal L4)", version="1.0.0")

        class OcrPayload(BaseModel):
            image_b64: str
            remove_shadow: bool = True
            mode: str = "literal_handwriting"

        @ocr_app.get("/health")
        def health():
            return JSONResponse({"status": "ok", "engine": self._model_id, "gpu": "NVIDIA L4 (24 GB)"})

        @ocr_app.post("/ocr")
        def ocr_endpoint(body: OcrPayload):
            raw = (body.image_b64 or "").strip()
            if raw.startswith("data:") and "," in raw:
                raw = raw.split(",", 1)[1]
            if not raw:
                return JSONResponse({"ok": False, "detail": "image_b64 vazio"}, status_code=400)
            try:
                img_bytes = base64.b64decode(raw)
            except Exception:
                return JSONResponse({"ok": False, "detail": "image_b64 inválido"}, status_code=400)
            return JSONResponse(self._run_ocr(img_bytes, remove_shadow=body.remove_shadow, mode=body.mode))

        return ocr_app
