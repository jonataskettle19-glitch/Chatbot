"""Deploy Serverless GPU na Modal — Chatbot (Gemma 4 31B Heretic v2 + Qwen3-ASR + Qwen3-TTS Base)."""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import threading
import time
import urllib.request

import modal

APP_NAME = "chatbot-heretic"
VOLUME_NAME = "axioma-trio-models"

GGUF_REPO = "llmfan46/gemma-4-31B-it-uncensored-heretic-v2-GGUF"
GGUF_FILE = "gemma-4-31B-it-uncensored-heretic-v2-Q4_K_M.gguf"
MMPROJ_FILE = "gemma-4-31B-it-uncensored-heretic-v2-mmproj-BF16.gguf"
LLM_ALIAS = "gemma-4-31B-it-uncensored-heretic-v2"
TTS_MODEL_ID = "Qwen/Qwen3-TTS-12Hz-1.7B-Base"

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT_DIR = os.path.dirname(HERE)
LOCAL_SERVER_PATH = os.path.join(HERE, "chatbot_server.py")
LOCAL_SIDECAR_PATH = os.path.join(HERE, "tts_sidecar_server.py")
LOCAL_FEM_REF = os.path.join(ROOT_DIR, "assets", "ref_ptbr_fem.wav")
LOCAL_MALE_REF = os.path.join(ROOT_DIR, "assets", "ref_ptbr_male.mp3")

app = modal.App(APP_NAME)
model_volume = modal.Volume.from_name(VOLUME_NAME, create_if_missing=True)

image = (
    modal.Image.from_registry("ghcr.io/ggml-org/llama.cpp:server-cuda", add_python="3.11")
    .entrypoint([])
    .apt_install("ffmpeg", "libsndfile1", "sox", "libsox-fmt-all")
    .pip_install(
        "torch",
        "torchaudio",
        "qwen-asr",
        "onnxruntime",
        "einops",
        "fastapi[standard]",
        "websockets",
        "httpx",
        "huggingface_hub",
        "hf_transfer",
        "soundfile",
        "numpy",
    )
    .run_commands(
        "python -m venv /opt/tts_venv --system-site-packages",
        "/opt/tts_venv/bin/pip install --upgrade faster-qwen3-tts edge-tts 'transformers==5.15.1' 'huggingface-hub>=1.5.0,<2.0'",
    )
    .env(
        {
            "HF_HOME": "/models/hf",
            "HF_HUB_ENABLE_HF_TRANSFER": "1",
            "TRIO_LLM_MODEL": LLM_ALIAS,
            "TRIO_ASR_MODEL": "Qwen/Qwen3-ASR-1.7B",
            "TRIO_TTS_MODEL": TTS_MODEL_ID,
            "CHATBOT_REF_FEM": "/root/ref_ptbr_fem.wav",
            "CHATBOT_REF_MALE": "/root/ref_ptbr_male.mp3",
            "TRIO_TTS_SIDECAR_URL": "http://127.0.0.1:8001/tts_stream",
            "TRIO_AUDIO_DTYPE": "bfloat16",
        }
    )
    .add_local_file(LOCAL_SERVER_PATH, "/root/chatbot_server.py")
    .add_local_file(LOCAL_SIDECAR_PATH, "/root/tts_sidecar_server.py")
    .add_local_file(LOCAL_FEM_REF, "/root/ref_ptbr_fem.wav")
    .add_local_file(LOCAL_MALE_REF, "/root/ref_ptbr_male.mp3")
)


@app.cls(
    image=image,
    gpu=["L40S", "A100-80GB", "H100"],
    volumes={"/models": model_volume},
    scaledown_window=90,
    timeout=3600,
    startup_timeout=900,
    max_containers=1,
)
@modal.concurrent(max_inputs=10)
class ChatbotService:
    @modal.enter()
    def startup(self) -> None:
        if "/root" not in sys.path:
            sys.path.insert(0, "/root")

        from chatbot_server import ChatbotBackend
        from huggingface_hub import hf_hub_download, snapshot_download

        os.makedirs("/models/gguf", exist_ok=True)
        os.makedirs("/models/hf", exist_ok=True)

        gguf_path = hf_hub_download(repo_id=GGUF_REPO, filename=GGUF_FILE, local_dir="/models/gguf")
        mmproj_path = hf_hub_download(repo_id=GGUF_REPO, filename=MMPROJ_FILE, local_dir="/models/gguf")
        tts_local_dir = snapshot_download(repo_id=TTS_MODEL_ID, local_dir="/models/tts_base")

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
            "1",
            "--ctx-size",
            "16384",
            "--cache-type-k",
            "q8_0",
            "--cache-type-v",
            "q8_0",
            "--reasoning",
            "auto",
            "--jinja",
            "--alias",
            LLM_ALIAS,
        ]
        self._llm_proc = subprocess.Popen(cmd)

        sidecar_env = os.environ.copy()
        sidecar_env["HF_HUB_ENABLE_HF_TRANSFER"] = "0"
        sidecar_env["HF_HUB_DISABLE_XET"] = "1"
        sidecar_env["TRIO_TTS_MODEL"] = tts_local_dir
        sidecar_env["TTS_SIDECAR_PORT"] = "8001"
        self._tts_proc = subprocess.Popen(["/opt/tts_venv/bin/python", "/root/tts_sidecar_server.py"], env=sidecar_env)

        deadline = time.monotonic() + 360.0
        llm_ok = False
        tts_ok = False
        while time.monotonic() < deadline:
            if self._llm_proc.poll() is not None:
                raise RuntimeError(f"llama-server saiu com código {self._llm_proc.returncode}.")
            if self._tts_proc.poll() is not None:
                raise RuntimeError(f"tts_sidecar saiu com código {self._tts_proc.returncode}.")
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
                break
            time.sleep(1.0)
        else:
            raise TimeoutError(f"Timeout aguardando serviços (llm={llm_ok}, tts={tts_ok}).")

        self._backend = ChatbotBackend(
            vllm_url="http://127.0.0.1:8000/v1/chat/completions",
            llm_model=LLM_ALIAS,
            asr_model="Qwen/Qwen3-ASR-1.7B",
            tts_model=TTS_MODEL_ID,
            dtype="bfloat16",
            tts_sidecar_url="http://127.0.0.1:8001/tts_stream",
        )
        self._backend.warmup()
        model_volume.commit()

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
