"""Deploy Serverless GPU Ultra-Econômico na Modal (VPS/Render + Modal Split-GPU).

Engenharia de redução de custos (95–99% menos GPU ociosa vs. GPU ligada 1h direto):
1. `min_containers=0` em TODOS os serviços -> **\$0,00 parado** enquanto o aluno lê ou escreve no caderno.
2. `scaledown_window=20` (L40S) e `scaledown_window=15` (L4 OCR) -> desliga segundos após o turno terminar.
3. `enable_memory_snapshot=True` + Volume persistente `axioma-trio-models` -> zero redownload, cold start rápido.
4. **Split-GPU por especialidade:**
   - `ChatbotService` (L40S 48 GB): Cérebro `Gemma 4 31B Heretic v2` (+ `mmproj-BF16` visão geral + boxes 1000×1000),
     Ouvido `Qwen3-ASR-1.7B` e Boca `Qwen3-TTS-12Hz-1.7B-Base` (PT-BR sem sotaque). Concorrência `@modal.concurrent(max_inputs=12)`.
   - `ChandraOcrService` (L4 24 GB — ~2,4× mais barata que L40S!): `datalab-to/chandra-ocr-2` (~4B),
     especialista open-source em **letra cursiva humana / redação ENEM C1**. Só acorda quando solicitado!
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

import modal

APP_NAME = "chatbot-heretic"
VOLUME_NAME = "axioma-trio-models"

GGUF_REPO = os.environ.get("HERETIC_HF_REPO", "llmfan46/gemma-4-31B-it-uncensored-heretic-v2-GGUF")
GGUF_QUANT = os.environ.get("HERETIC_GGUF_QUANT", "Q4_K_M")
GGUF_FILE = os.environ.get("HERETIC_GGUF_FILE", f"gemma-4-31B-it-uncensored-heretic-v2-{GGUF_QUANT}.gguf")
MMPROJ_FILE = os.environ.get("HERETIC_MMPROJ_FILE", "gemma-4-31B-it-uncensored-heretic-v2-mmproj-BF16.gguf")
LLM_ALIAS = "gemma-4-31B-it-uncensored-heretic-v2"
TTS_MODEL_ID = "Qwen/Qwen3-TTS-12Hz-1.7B-Base"
CHANDRA_MODEL_ID = os.environ.get("CHANDRA_OCR_MODEL", "datalab-to/chandra-ocr-2")

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT_DIR = os.path.dirname(HERE)
LOCAL_SERVER_PATH = os.path.join(HERE, "chatbot_server.py")
LOCAL_SIDECAR_PATH = os.path.join(HERE, "tts_sidecar_server.py")
LOCAL_KAGGLE_CTRL = os.path.join(HERE, "kaggle_controller.py")
LOCAL_FSRS7 = os.path.join(HERE, "fsrs7_engine.py")
LOCAL_VISION_PRE = os.path.join(HERE, "vision_preprocess.py")
LOCAL_VOICE_HELPERS = os.path.join(HERE, "voice_loop_helpers.py")
LOCAL_FEM_REF = os.path.join(ROOT_DIR, "assets", "ref_ptbr_fem.wav")
LOCAL_MALE_REF = os.path.join(ROOT_DIR, "assets", "ref_ptbr_male.mp3")

app = modal.App(APP_NAME)
model_volume = modal.Volume.from_name(VOLUME_NAME, create_if_missing=True)

# ---------------------------------------------------------------------------
# 1. Imagem principal — Trio Gemma 4 31B + mmproj-BF16 + Qwen3-ASR + Qwen3-TTS
# ---------------------------------------------------------------------------
image = (
    modal.Image.from_registry("ghcr.io/ggml-org/llama.cpp:server-cuda", add_python="3.11")
    .entrypoint([])
    .apt_install("ffmpeg", "libsndfile1", "sox", "libsox-fmt-all", "libgl1", "libglib2.0-0")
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
        "soundfile",
        "numpy",
        "Pillow",
        "opencv-python-headless",
    )
    .run_commands(
        "python -m venv /opt/tts_venv --system-site-packages",
        "/opt/tts_venv/bin/pip install --upgrade faster-qwen3-tts edge-tts 'transformers>=5.15.1,<6' 'huggingface-hub>=1.5.0,<2.0'",
    )
    .env(
        {
            "HF_HOME": "/models/hf",
            "CHATBOT_PROVIDER": "modal-l40s",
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
    .add_local_file(LOCAL_KAGGLE_CTRL, "/root/kaggle_controller.py")
    .add_local_file(LOCAL_FSRS7, "/root/fsrs7_engine.py")
    .add_local_file(LOCAL_VISION_PRE, "/root/vision_preprocess.py")
    .add_local_file(LOCAL_VOICE_HELPERS, "/root/voice_loop_helpers.py")
    .add_local_file(LOCAL_FEM_REF, "/root/ref_ptbr_fem.wav")
    .add_local_file(LOCAL_MALE_REF, "/root/ref_ptbr_male.mp3")
)

# ---------------------------------------------------------------------------
# 2. Imagem dedicada — Chandra OCR 2 (~4B) em NVIDIA L4 (2,4x mais barata!)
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


@app.cls(
    image=image,
    gpu="L40S",
    volumes={"/models": model_volume},
    min_containers=0,
    max_containers=1,
    scaledown_window=20,  # Economia agressiva: 20s ocioso -> scale to zero ($0,00!)
    enable_memory_snapshot=True,
    timeout=1800,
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
        import qwen_asr  # noqa: F401
        import soundfile  # noqa: F401
        import torch  # noqa: F401
        import uvicorn  # noqa: F401
        from chatbot_server import ChatbotBackend
        from huggingface_hub import hf_hub_download, snapshot_download

        os.makedirs("/models/gguf", exist_ok=True)
        os.makedirs("/models/hf", exist_ok=True)

        cached_gguf = os.path.join("/models/gguf", GGUF_FILE)
        cached_mmproj = os.path.join("/models/gguf", MMPROJ_FILE)
        cached_tts_dir = "/models/tts_base"
        downloaded = False

        if os.path.isfile(cached_gguf) and os.path.getsize(cached_gguf) > 100_000_000:
            self._gguf_path = cached_gguf
        else:
            self._gguf_path = hf_hub_download(repo_id=GGUF_REPO, filename=GGUF_FILE, local_dir="/models/gguf")
            downloaded = True

        if os.path.isfile(cached_mmproj) and os.path.getsize(cached_mmproj) > 10_000_000:
            self._mmproj_path = cached_mmproj
        else:
            self._mmproj_path = hf_hub_download(repo_id=GGUF_REPO, filename=MMPROJ_FILE, local_dir="/models/gguf")
            downloaded = True

        if os.path.isfile(os.path.join(cached_tts_dir, "model.safetensors")) and os.path.isfile(
            os.path.join(cached_tts_dir, "config.json")
        ):
            self._tts_local_dir = cached_tts_dir
        else:
            self._tts_local_dir = snapshot_download(repo_id=TTS_MODEL_ID, local_dir=cached_tts_dir)
            downloaded = True

        if downloaded:
            model_volume.commit()

        self._backend = ChatbotBackend(
            vllm_url="http://127.0.0.1:8000/v1/chat/completions",
            llm_model=LLM_ALIAS,
            asr_model="Qwen/Qwen3-ASR-1.7B",
            tts_model=TTS_MODEL_ID,
            dtype="bfloat16",
            tts_sidecar_url="http://127.0.0.1:8001/tts_stream",
        )

    @modal.enter(snap=False)
    def startup(self) -> None:
        if "/root" not in sys.path:
            sys.path.insert(0, "/root")

        asr_err: list[BaseException] = []

        def _warm_asr() -> None:
            try:
                self._backend.warmup()
            except BaseException as exc:  # pragma: no cover
                asr_err.append(exc)

        asr_thread = threading.Thread(target=_warm_asr, daemon=True)
        asr_thread.start()

        llama_bin = next(
            (p for p in (shutil.which("llama-server"), "/app/llama-server", "/llama-server") if p and os.path.exists(p)),
            "llama-server",
        )
        cmd = [
            llama_bin,
            "-m",
            self._gguf_path,
            "--mmproj",
            self._mmproj_path,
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
            "12288",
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
        sidecar_env["TRIO_TTS_MODEL"] = self._tts_local_dir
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

        asr_thread.join(timeout=180.0)
        if asr_err:
            raise asr_err[0]
        if not self._backend._loaded:
            self._backend.warmup()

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


@app.cls(
    image=ocr_image,
    gpu="L4",  # ~$0.80/h (2,4x mais barata que L40S) — só acorda para cursiva/redação!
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
        chat_text = self._processor.apply_chat_template(messages, tokenize=False, add_generation_prompt=True)
        inputs = self._processor(text=[chat_text], images=[img], return_tensors="pt").to(self._model.device)
        with torch.no_grad():
            out_ids = self._model.generate(**inputs, max_new_tokens=2048, do_sample=False)
        gen_ids = out_ids[:, inputs["input_ids"].shape[1] :]
        text = self._processor.batch_decode(gen_ids, skip_special_tokens=True)[0].strip()
        elapsed_ms = int((time.monotonic() - t0) * 1000)
        return {
            "text": text,
            "engine": self._model_id,
            "mode": mode,
            "preprocess": meta,
            "elapsed_ms": elapsed_ms,
        }

    @modal.asgi_app()
    def web(self):
        from fastapi import FastAPI
        from fastapi.responses import JSONResponse
        from pydantic import BaseModel

        ocr_app = FastAPI(title="Chandra OCR 2 Specialist", version="1.0.0")

        class OcrReq(BaseModel):
            image_b64: str
            remove_shadow: bool = True
            mode: str = "literal_handwriting"

        @ocr_app.get("/health")
        async def health():
            return JSONResponse({
                "status": "ok",
                "engine": "chandra-ocr-2",
                "model": self._model_id,
                "gpu": "NVIDIA L4 (24 GB VRAM)",
                "scaledown_window_s": 15,
            })

        @ocr_app.post("/ocr")
        async def ocr(body: OcrReq):
            raw_b64 = (body.image_b64 or "").strip()
            if raw_b64.startswith("data:") and "," in raw_b64:
                raw_b64 = raw_b64.split(",", 1)[1]
            if not raw_b64:
                return JSONResponse({"text": "", "error": "Imagem vazia."}, status_code=400)
            img_bytes = base64.b64decode(raw_b64)
            result = self._run_ocr(img_bytes, remove_shadow=body.remove_shadow, mode=body.mode)
            return JSONResponse(result)

        return ocr_app
