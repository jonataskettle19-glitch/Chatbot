#!/usr/bin/env python3
"""Cluster GPU Trio 100% gratuito no Kaggle (GPU T4 x2 = 32 GB VRAM):
- OUVIDO:  Qwen/Qwen3-ASR-1.7B (cuda:1, float16)
- CÉREBRO: llmfan46/gemma-4-31B-it-uncensored-heretic-v2-GGUF (--tensor-split 7,3)
- BOCA:    Qwen/Qwen3-TTS-12Hz-1.7B-Base (cuda:1, float16, streaming frase a frase)

Expõe HTTP/WS na porta 8080 + túnel Cloudflare (`https://xxxx.trycloudflare.com`):
- `/ws/voice-loop` (loop mãos-livres com VAD + barge-in + streaming ASR -> Gemma 4 -> Qwen3-TTS)
- `/chat/stream` e `/v1/chat/completions`
- `/transcribe` e `/synthesize`
- `/health` (`?passive=1` não reinicia o auto-desligamento) e `/shutdown` (`GPU_CONTROL_TOKEN`)
"""

import asyncio
import base64
import importlib.util
import json
import os
import re
import secrets
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import urllib.request
from contextlib import suppress
from pathlib import Path
from typing import Any, AsyncIterator, Dict, List, Optional, Tuple

HF_REPO = os.environ.get("HERETIC_HF_REPO", "llmfan46/gemma-4-31B-it-uncensored-heretic-v2-GGUF")
GGUF_QUANT = os.environ.get("GGUF_QUANT", "Q4_K_M").strip()
GGUF_FILE = os.environ.get("HERETIC_GGUF_FILE", f"gemma-4-31B-it-uncensored-heretic-v2-{GGUF_QUANT}.gguf")
MMPROJ_FILE = os.environ.get("HERETIC_MMPROJ_FILE", "gemma-4-31B-it-uncensored-heretic-v2-mmproj-BF16.gguf")
ASR_MODEL_ID = os.environ.get("TRIO_ASR_MODEL", "Qwen/Qwen3-ASR-1.7B")
TTS_MODEL_ID = os.environ.get("TRIO_TTS_MODEL", "Qwen/Qwen3-TTS-12Hz-1.7B-Base")
LLM_ALIAS = "gemma-4-31B-it-uncensored-heretic-v2"

GITHUB_RAW_BASE = os.environ.get(
    "CHATBOT_GITHUB_RAW",
    "https://raw.githubusercontent.com/jonataskettle19-glitch/Chatbot/main",
)


def _select_work_dir() -> Path:
    explicit = os.environ.get("KAGGLE_WORK_DIR", "").strip()
    if explicit:
        p = Path(explicit)
        p.mkdir(parents=True, exist_ok=True)
        return p
    candidates = [Path("/kaggle/temp"), Path("/tmp"), Path("/kaggle/working"), Path("./.kaggle_runtime")]
    usable: List[Path] = [c for c in candidates if c.exists()]
    if not usable:
        usable = [Path(".")]
    best = max(usable, key=lambda c: shutil.disk_usage(c).free)
    root = best / "chatbot_heretic"
    root.mkdir(parents=True, exist_ok=True)
    free_gb = shutil.disk_usage(root).free / (1024**3)
    print(f"[DISK] Diretório escolhido: {root} ({free_gb:.1f} GB livres)", flush=True)
    return root


WORK_DIR = _select_work_dir()
MODELS_DIR = WORK_DIR / "models"
BIN_DIR = WORK_DIR / "bin"
SUPPORT_DIR = WORK_DIR / "support"

INTERNAL_LLM_PORT = int(os.environ.get("INTERNAL_LLM_PORT", "8000"))
INTERNAL_TTS_PORT = int(os.environ.get("INTERNAL_TTS_PORT", "8001"))
PUBLIC_PORT = int(os.environ.get("PORT", "8080"))
N_CTX = int(os.environ.get("KAGGLE_N_CTX", "8192"))
CACHE_RAM_MB = int(os.environ.get("KAGGLE_CACHE_RAM_MB", "4096"))
IDLE_TIMEOUT_SECONDS = max(60, int(float(os.environ.get("KAGGLE_IDLE_MINUTES", "10")) * 60))
ENGINE_MODE = os.environ.get("KAGGLE_ENGINE", "auto").strip().lower()
GPU_CONTROL_TOKEN = os.environ.get("GPU_CONTROL_TOKEN", "").strip() or secrets.token_urlsafe(18)
_RAW_RENDER_URL = os.environ.get("RENDER_URL", "https://chatbot-008g.onrender.com").strip()
RENDER_URL = "" if _RAW_RENDER_URL.lower() in ("", "none", "off", "false") else _RAW_RENDER_URL.rstrip("/")
ENABLE_QWEN_AUDIO = os.environ.get("ENABLE_QWEN_AUDIO", "1").strip() != "0"

_SYSTEM_PROMPT = (
    "Você é o Chatbot, rodando integralmente sobre o modelo aberto Gemma 4 31B It Uncensored Heretic v2.\n"
    "1. CONVERSA LIVRE SOBRE QUALQUER TEMA: Seja inteligente, honesto, direto e articulado em português brasileiro natural, "
    "sem lições de moral ou censura paternalista (exceto risco real a menores ou crime violento concreto).\n"
    "2. PROFUNDIDADE E NATURALIDADE: Em modo voz, fale de forma fluida, clara e objetiva sem markdown pesado; "
    "em modo Pensar, raciocine livremente antes de responder."
)


def _ensure_dependencies() -> None:
    os.environ.setdefault("HF_HUB_DISABLE_PROGRESS_BARS", "1")
    if shutil.which("sox") is None or shutil.which("ffmpeg") is None:
        if shutil.which("apt-get"):
            print("[SETUP] Instalando ffmpeg e sox...", flush=True)
            with suppress(Exception):
                subprocess.run(["apt-get", "update", "-qq"], check=False)
                subprocess.run(
                    ["apt-get", "install", "-y", "-qq", "ffmpeg", "sox", "libsox-fmt-all"],
                    check=False,
                )

    required = [
        ("fastapi", "fastapi"),
        ("uvicorn", "uvicorn[standard]"),
        ("httpx", "httpx"),
        ("pydantic", "pydantic"),
        ("huggingface_hub", "huggingface_hub"),
        ("websockets", "websockets"),
        ("numpy", "numpy"),
        ("soundfile", "soundfile"),
        ("edge_tts", "edge-tts"),
    ]
    missing = [pip_pkg for mod, pip_pkg in required if importlib.util.find_spec(mod) is None]
    if missing:
        print(f"[SETUP] Instalando dependências base: {', '.join(missing)}", flush=True)
        subprocess.check_call([sys.executable, "-m", "pip", "install", "--no-cache-dir", "-q", *missing])

    if ENABLE_QWEN_AUDIO:
        if importlib.util.find_spec("faster_qwen3_tts") is None:
            print("[SETUP] Instalando faster-qwen3-tts...", flush=True)
            res = subprocess.run(
                [sys.executable, "-m", "pip", "install", "--no-cache-dir", "-q", "faster-qwen3-tts"],
                check=False,
            )
            if res.returncode != 0:
                print(f"[WARN] faster-qwen3-tts falhou (código {res.returncode}); usando edge-tts.", flush=True)
        if importlib.util.find_spec("qwen_asr") is None:
            print("[SETUP] Instalando qwen-asr...", flush=True)
            # Evita conflito do resolver entre transformers>=5.15 (faster-qwen3-tts) e transformers==4.57.6 (qwen-asr).
            res = subprocess.run(
                [sys.executable, "-m", "pip", "install", "--no-cache-dir", "-q", "--no-deps", "qwen-asr"],
                check=False,
            )
            subprocess.run(
                [sys.executable, "-m", "pip", "install", "--no-cache-dir", "-q", "qwen-omni-utils"],
                check=False,
            )
            if res.returncode != 0:
                print(f"[WARN] qwen-asr falhou (código {res.returncode}); mantendo fallback.", flush=True)


def _ensure_support_files() -> Tuple[Path, Path, Path, Path]:
    """Garante os scripts auxiliares e áudios de referência PT-BR (clonagem fixa no Qwen3-TTS Base)."""
    SUPPORT_DIR.mkdir(parents=True, exist_ok=True)
    this_file = globals().get("__file__")
    local_root = Path(this_file).resolve().parent if this_file else Path.cwd()
    targets = {
        "voice_loop_helpers.py": (
            local_root / "backend" / "voice_loop_helpers.py",
            f"{GITHUB_RAW_BASE}/backend/voice_loop_helpers.py",
        ),
        "tts_sidecar_server.py": (
            local_root / "backend" / "tts_sidecar_server.py",
            f"{GITHUB_RAW_BASE}/backend/tts_sidecar_server.py",
        ),
        "ref_ptbr_fem.wav": (
            local_root / "assets" / "ref_ptbr_fem.wav",
            f"{GITHUB_RAW_BASE}/assets/ref_ptbr_fem.wav",
        ),
        "ref_ptbr_male.mp3": (
            local_root / "assets" / "ref_ptbr_male.mp3",
            f"{GITHUB_RAW_BASE}/assets/ref_ptbr_male.mp3",
        ),
    }
    resolved: Dict[str, Path] = {}
    stamp = int(time.time())
    for fname, (local_path, remote_url) in targets.items():
        dst = SUPPORT_DIR / fname
        if local_path.is_file() and local_path.stat().st_size > 100:
            shutil.copy2(local_path, dst)
        elif not dst.is_file() or dst.stat().st_size < 100:
            print(f"[SETUP] Baixando apoio {fname}...", flush=True)
            with urllib.request.urlopen(f"{remote_url}?t={stamp}", timeout=30) as src, open(dst, "wb") as out:
                shutil.copyfileobj(src, out)
        resolved[fname] = dst
    if str(SUPPORT_DIR) not in sys.path:
        sys.path.insert(0, str(SUPPORT_DIR))
    return (
        resolved["voice_loop_helpers.py"],
        resolved["tts_sidecar_server.py"],
        resolved["ref_ptbr_fem.wav"],
        resolved["ref_ptbr_male.mp3"],
    )


def _download_prebuilt_llama_server() -> Optional[Path]:
    existing = next((p for p in (BIN_DIR / "llama-server", shutil.which("llama-server")) if p and os.path.isfile(p)), None)
    if existing:
        return Path(existing)
    BIN_DIR.mkdir(parents=True, exist_ok=True)
    req = urllib.request.Request(
        "https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=8",
        headers={"Accept": "application/vnd.github+json", "User-Agent": "chatbot-kaggle-launcher"},
    )
    try:
        with urllib.request.urlopen(req, timeout=25) as r:
            releases = json.loads(r.read().decode("utf-8"))
        release = next((rel for rel in releases if len(rel.get("assets", [])) > 5), None)
        if not release:
            return None
        assets = release.get("assets", [])
        llama_asset = next(
            (a for a in assets if re.match(r"llama-.*-bin-ubuntu-cuda-12\.\d+-x64\.tar\.gz$", a.get("name", ""))),
            None,
        ) or next((a for a in assets if re.match(r"llama-.*-bin-ubuntu-cuda-.*-x64\.tar\.gz$", a.get("name", ""))), None)
        cudart_asset = next(
            (a for a in assets if re.match(r"cudart-llama-.*-bin-ubuntu-cuda-12\.\d+-x64\.tar\.gz$", a.get("name", ""))),
            None,
        )
        if not llama_asset:
            return None

        for asset in (a for a in (cudart_asset, llama_asset) if a):
            print(f"[SETUP] Baixando {asset['name']}...", flush=True)
            with tempfile.NamedTemporaryFile(dir=str(BIN_DIR), suffix=".tar.gz", delete=False) as tmp:
                with urllib.request.urlopen(asset["browser_download_url"], timeout=180) as src:
                    shutil.copyfileobj(src, tmp)
                tmp_path = tmp.name
            try:
                with tarfile.open(tmp_path, "r:gz") as tf:
                    tf.extractall(BIN_DIR)
            finally:
                with suppress(OSError):
                    os.unlink(tmp_path)

        found = next(BIN_DIR.rglob("llama-server"), None)
        if found and found.is_file():
            found.chmod(found.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP)
            return found
    except Exception as exc:
        print(f"[WARN] Falha ao baixar binário CUDA do llama.cpp ({exc}); usando fallback llama-cpp-python.", flush=True)
    return None


def _ensure_cloudflared() -> str:
    existing = shutil.which("cloudflared") or str(BIN_DIR / "cloudflared")
    if existing and os.path.isfile(existing):
        return existing
    BIN_DIR.mkdir(parents=True, exist_ok=True)
    target = BIN_DIR / "cloudflared"
    url = "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64"
    print("[SETUP] Baixando cloudflared...", flush=True)
    with urllib.request.urlopen(url, timeout=90) as src, open(target, "wb") as dst:
        shutil.copyfileobj(src, dst)
    target.chmod(target.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP)
    return str(target)


def _download_heretic_models(gguf_quant: str = "") -> Tuple[str, str]:
    os.environ["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
    os.environ["HF_XET_HIGH_PERFORMANCE"] = "1"
    os.environ["HF_HOME"] = str(MODELS_DIR / ".hf_home")
    from huggingface_hub import hf_hub_download

    q_name = (gguf_quant or GGUF_QUANT).strip()
    gguf_file = os.environ.get("HERETIC_GGUF_FILE", f"gemma-4-31B-it-uncensored-heretic-v2-{q_name}.gguf")
    MODELS_DIR.mkdir(parents=True, exist_ok=True)
    gguf_local = MODELS_DIR / gguf_file
    mmproj_local = MODELS_DIR / MMPROJ_FILE
    print(f"[HF] Baixando {HF_REPO} ({gguf_file}) em {MODELS_DIR}...", flush=True)
    gguf_path = (
        str(gguf_local)
        if gguf_local.is_file() and gguf_local.stat().st_size > 1_000_000_000
        else hf_hub_download(repo_id=HF_REPO, filename=gguf_file, local_dir=str(MODELS_DIR))
    )
    mmproj_path = (
        str(mmproj_local)
        if mmproj_local.is_file() and mmproj_local.stat().st_size > 100_000_000
        else hf_hub_download(repo_id=HF_REPO, filename=MMPROJ_FILE, local_dir=str(MODELS_DIR))
    )
    print(f"[HF] GGUF pronto ({Path(gguf_path).stat().st_size / (1024**3):.2f} GiB).", flush=True)
    return gguf_path, mmproj_path


def _install_llama_cpp_python_cuda() -> None:
    if importlib.util.find_spec("llama_cpp.server") is None:
        print("[SETUP] Compilando llama-cpp-python[server] com -DGGML_CUDA=on...", flush=True)
        env = os.environ.copy()
        env["CMAKE_ARGS"] = "-DGGML_CUDA=on"
        env["FORCE_CMAKE"] = "1"
        subprocess.check_call(
            [sys.executable, "-m", "pip", "install", "--no-cache-dir", "--upgrade", "llama-cpp-python[server]"],
            env=env,
        )


def _start_llm_server(gguf_path: str, mmproj_path: str, has_two_gpus: bool) -> Tuple[Any, str]:
    split_ratio = "7,3" if (has_two_gpus and ENABLE_QWEN_AUDIO) else ("1,1" if has_two_gpus else "1")
    llama_bin: Optional[Path] = _download_prebuilt_llama_server() if ENGINE_MODE in ("auto", "llama-server") else None

    if llama_bin is not None:
        env = os.environ.copy()
        env["LD_LIBRARY_PATH"] = f"{llama_bin.parent}:{env.get('LD_LIBRARY_PATH', '')}".rstrip(":")
        cmd = [
            str(llama_bin),
            "-m",
            gguf_path,
            "--mmproj",
            mmproj_path,
            "--host",
            "127.0.0.1",
            "--port",
            str(INTERNAL_LLM_PORT),
            "-ngl",
            "99" if has_two_gpus else "26",
            "-fa",
            "on",
            "-b",
            "2048",
            "-ub",
            "2048",
            "--ctx-size",
            str(N_CTX if has_two_gpus else min(N_CTX, 4096)),
            "--cache-type-k",
            "q8_0",
            "--cache-type-v",
            "q8_0",
            "--cache-ram",
            str(CACHE_RAM_MB),
            "--cont-batching",
            "--parallel",
            "2",
            "--reasoning",
            "auto",
            "--jinja",
            "--alias",
            LLM_ALIAS,
        ]
        if has_two_gpus:
            cmd.extend(["--tensor-split", split_ratio])
        print(f"[CÉREBRO] Iniciando Gemma 4 31B Heretic (llama-server, split={split_ratio}, ctx={N_CTX})...", flush=True)
        return subprocess.Popen(cmd, env=env), "llama-server"

    _install_llama_cpp_python_cuda()
    cmd = [
        sys.executable,
        "-m",
        "llama_cpp.server",
        "--model",
        gguf_path,
        "--model_alias",
        LLM_ALIAS,
        "--host",
        "127.0.0.1",
        "--port",
        str(INTERNAL_LLM_PORT),
        "--n_gpu_layers",
        "-1",
        "--n_ctx",
        str(N_CTX),
        "--flash_attn",
        "true",
        "--cache",
        "true",
        "--cache_size",
        str(CACHE_RAM_MB * 1024 * 1024),
    ]
    if has_two_gpus:
        parts = split_ratio.split(",")
        cmd.extend(["--tensor_split", parts[0], parts[1]])
    print(f"[CÉREBRO] Iniciando llama-cpp-python[server] (split={split_ratio}, ctx={N_CTX})...", flush=True)
    return subprocess.Popen(cmd), "llama-cpp-python"


def _start_qwen_tts_sidecar(
    sidecar_script: Path,
    ref_fem: Path,
    ref_male: Path,
    has_two_gpus: bool,
) -> Optional[Any]:
    if not ENABLE_QWEN_AUDIO or importlib.util.find_spec("faster_qwen3_tts") is None:
        return None
    env = os.environ.copy()
    env["HF_HOME"] = str(MODELS_DIR / ".hf_home")
    env["TTS_SIDECAR_PORT"] = str(INTERNAL_TTS_PORT)
    env["TRIO_TTS_MODEL"] = TTS_MODEL_ID
    env["TTS_DTYPE"] = "float16"
    env["CHATBOT_REF_FEM"] = str(ref_fem)
    env["CHATBOT_REF_MALE"] = str(ref_male)
    if has_two_gpus:
        env["CUDA_VISIBLE_DEVICES"] = "1"
    print(f"[BOCA] Subindo Qwen3-TTS-12Hz-1.7B-Base (cuda:{'1' if has_two_gpus else '0'}, fp16)...", flush=True)
    return subprocess.Popen([sys.executable, str(sidecar_script)], env=env)


def _wait_http(url: str, proc: Any, timeout_s: float = 240.0, label: str = "LLM") -> bool:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            print(f"[WARN] Processo {label} saiu com código {proc.returncode}.", flush=True)
            return False
        try:
            with urllib.request.urlopen(url, timeout=2.0) as r:
                if r.status == 200:
                    print(f"[{label}] Pronto!", flush=True)
                    return True
        except Exception:
            pass
        time.sleep(1.5)
    return False


class _AsrEngine:
    """Wrapper dedicado ao Qwen/Qwen3-ASR-1.7B em float16 na T4 #1."""

    def __init__(self, has_two_gpus: bool) -> None:
        self.model = None
        self.device = "cuda:1" if has_two_gpus else ("cuda:0" if self._cuda_ok() else "cpu")

    @staticmethod
    def _cuda_ok() -> bool:
        try:
            import torch
            return torch.cuda.is_available()
        except Exception:
            return False

    def load(self) -> None:
        if not ENABLE_QWEN_AUDIO or self.model is not None or importlib.util.find_spec("qwen_asr") is None:
            return
        try:
            os.environ.setdefault("HF_HOME", str(MODELS_DIR / ".hf_home"))
            import numpy as np
            import torch
            from qwen_asr import Qwen3ASRModel

            dtype = torch.float16 if self.device.startswith("cuda") else torch.float32
            print(f"[OUVIDO] Carregando {ASR_MODEL_ID} em {self.device} ({dtype})...", flush=True)
            self.model = Qwen3ASRModel.from_pretrained(ASR_MODEL_ID, dtype=dtype, device_map=self.device)
            with suppress(Exception):
                silence = np.zeros(8000, dtype=np.float32)
                self.model.transcribe(audio=(silence, 16000), language="Portuguese")
            print("[OUVIDO] Qwen3-ASR-1.7B pronto!", flush=True)
        except Exception as exc:
            print(f"[WARN] Falha ao carregar Qwen3-ASR-1.7B ({exc}); mantendo modo texto.", flush=True)
            self.model = None

    async def transcribe_pcm16(self, pcm_bytes: bytes, sample_rate: int = 16000) -> str:
        if not pcm_bytes or self.model is None:
            return ""
        import numpy as np
        import torch

        arr = np.frombuffer(pcm_bytes, dtype=np.int16).astype(np.float32) / 32768.0
        if sample_rate != 16000 and arr.size > 1:
            n = max(1, int(round(arr.size * 16000 / float(sample_rate))))
            arr = np.interp(np.linspace(0.0, 1.0, n, endpoint=False), np.linspace(0.0, 1.0, arr.size, endpoint=False), arr).astype(np.float32)
        if float(np.sqrt(np.mean(arr * arr))) < 0.008:
            return ""

        def _run() -> str:
            with torch.inference_mode():
                res = self.model.transcribe(audio=(arr, 16000), language="Portuguese")
                return " ".join(str(getattr(r, "text", "")).strip() for r in res if str(getattr(r, "text", "")).strip())

        return await asyncio.to_thread(_run)


def _create_gateway_app(
    llm_proc_getter: Any,
    tts_proc_getter: Any,
    cf_proc_getter: Any,
    asr_engine: _AsrEngine,
    tts_ready_flag: List[bool],
    engine_name: str,
) -> Any:
    import httpx
    from fastapi import FastAPI, Header, HTTPException, Request, WebSocket, WebSocketDisconnect
    from fastapi.responses import JSONResponse, StreamingResponse
    from voice_loop_helpers import SentenceBuffer, ThoughtStreamFilter

    started_at = time.monotonic()
    last_activity = [time.monotonic()]
    shutting_down = [False]

    def touch_activity() -> None:
        last_activity[0] = time.monotonic()

    def trigger_shutdown(reason: str) -> None:
        if shutting_down[0]:
            return
        shutting_down[0] = True
        print(f"\n[SHUTDOWN] Encerrando GPU Kaggle ({reason})...", flush=True)
        for getter in (cf_proc_getter, tts_proc_getter, llm_proc_getter):
            proc = getter()
            if proc is not None and proc.poll() is None:
                with suppress(Exception):
                    proc.terminate()
        time.sleep(0.5)
        for getter in (cf_proc_getter, tts_proc_getter, llm_proc_getter):
            proc = getter()
            if proc is not None and proc.poll() is None:
                with suppress(Exception):
                    proc.kill()
        os._exit(0)

    def _idle_watchdog() -> None:
        while not shutting_down[0]:
            if time.monotonic() - last_activity[0] >= IDLE_TIMEOUT_SECONDS:
                trigger_shutdown(f"inatividade {IDLE_TIMEOUT_SECONDS // 60} min")
                return
            time.sleep(10)

    threading.Thread(target=_idle_watchdog, daemon=True).start()

    app = FastAPI(title="Chatbot Kaggle Trio (Gemma 4 31B + Qwen3-ASR + Qwen3-TTS)", version="3.0.0")
    vllm_completions_url = f"http://127.0.0.1:{INTERNAL_LLM_PORT}/v1/chat/completions"
    tts_stream_url = f"http://127.0.0.1:{INTERNAL_TTS_PORT}/tts_stream"

    async def _synthesize_sentence_pcm24k(sentence: str, voice: str) -> AsyncIterator[bytes]:
        if not sentence.strip():
            return
        if tts_ready_flag[0]:
            try:
                pending = bytearray()
                async with httpx.AsyncClient(timeout=60.0) as client:
                    async with client.stream(
                        "POST",
                        tts_stream_url,
                        json={"text": sentence, "voice": "male" if voice == "male" else "fem", "chunk_size": 6},
                    ) as resp:
                        resp.raise_for_status()
                        async for raw in resp.aiter_bytes(chunk_size=4096):
                            if not raw:
                                continue
                            pending.extend(raw)
                            usable = len(pending) - (len(pending) % 2)
                            if usable >= 1920:
                                yield bytes(pending[:usable])
                                del pending[:usable]
                if len(pending) >= 2:
                    yield bytes(pending[: len(pending) - (len(pending) % 2)])
                return
            except Exception as exc:
                print(f"[WARN] Sidecar Qwen3-TTS falhou ({exc}), usando edge-tts.", flush=True)

        # Fallback seguro caso sidecar TTS não esteja ativo
        import edge_tts

        voice_name = "pt-BR-AntonioNeural" if voice == "male" else "pt-BR-FranciscaNeural"
        with tempfile.NamedTemporaryFile(suffix=".mp3", delete=False) as tmp:
            tmp_mp3 = tmp.name
        try:
            await edge_tts.Communicate(sentence, voice=voice_name).save(tmp_mp3)
            proc = await asyncio.create_subprocess_exec(
                "ffmpeg", "-y", "-i", tmp_mp3, "-f", "s16le", "-acodec", "pcm_s16le", "-ac", "1", "-ar", "24000", "-",
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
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

    async def _stream_llm(
        messages: List[Dict[str, Any]],
        thinking: bool = False,
        max_tokens: Optional[int] = 4096,
    ) -> AsyncIterator[Tuple[str, str]]:
        touch_activity()
        thought_filter = ThoughtStreamFilter()
        payload: Dict[str, Any] = {
            "model": LLM_ALIAS,
            "messages": messages,
            "temperature": 0.78 if thinking else 0.85,
            "top_p": 0.95,
            "top_k": 64,
            "repeat_penalty": 1.0,
            "cache_prompt": True,
            "stream": True,
            "chat_template_kwargs": {"enable_thinking": bool(thinking)},
        }
        if max_tokens is not None and int(max_tokens) > 0:
            payload["max_tokens"] = int(max_tokens)
        async with httpx.AsyncClient(timeout=240.0) as client:
            async with client.stream("POST", vllm_completions_url, json=payload) as resp:
                resp.raise_for_status()
                async for line in resp.aiter_lines():
                    if not line.startswith("data: "):
                        continue
                    raw = line[6:].strip()
                    if raw == "[DONE]":
                        break
                    chunk = json.loads(raw)
                    delta = chunk.get("choices", [{}])[0].get("delta", {})
                    if delta.get("reasoning_content"):
                        yield ("thinking", delta["reasoning_content"])
                    content_tok = delta.get("content") or ""
                    if content_tok:
                        t_part, v_part = thought_filter.feed(content_tok)
                        if t_part:
                            yield ("thinking", t_part)
                        if v_part:
                            yield ("content", v_part)
        t_tail, v_tail = thought_filter.flush()
        if t_tail:
            yield ("thinking", t_tail)
        if v_tail:
            yield ("content", v_tail)

    @app.get("/health")
    async def health(passive: int = 0) -> JSONResponse:
        if not passive:
            touch_activity()
        now = time.monotonic()
        return JSONResponse({
            "status": "ok",
            "app": "Chatbot",
            "provider": "kaggle-2x-t4",
            "engine": engine_name,
            "gpu": "2x NVIDIA T4 (32 GB VRAM)",
            "brain": LLM_ALIAS,
            "ear": ASR_MODEL_ID if asr_engine.model is not None else "fallback",
            "mouth": TTS_MODEL_ID if tts_ready_flag[0] else "pt-BR-neural-fallback",
            "repos": {
                "brain": f"https://huggingface.co/{HF_REPO}",
                "ear": f"https://huggingface.co/{ASR_MODEL_ID}",
                "mouth": f"https://huggingface.co/{TTS_MODEL_ID}",
            },
            "thinking_supported": True,
            "voices": ["fem", "male"],
            "uptime_seconds": int(now - started_at),
            "idle_seconds": int(now - last_activity[0]),
            "idle_timeout_seconds": IDLE_TIMEOUT_SECONDS,
        })

    @app.post("/v1/chat/completions")
    async def openai_chat(request: Request) -> Any:
        touch_activity()
        body = await request.json()
        body.setdefault("model", LLM_ALIAS)
        if body.get("stream", False):
            async def _proxy() -> AsyncIterator[bytes]:
                async with httpx.AsyncClient(timeout=240.0) as client:
                    async with client.stream("POST", vllm_completions_url, json=body) as resp:
                        resp.raise_for_status()
                        async for chunk in resp.aiter_bytes():
                            if chunk:
                                yield chunk

            return StreamingResponse(_proxy(), media_type="text/event-stream")
        async with httpx.AsyncClient(timeout=240.0) as client:
            resp = await client.post(vllm_completions_url, json=body)
            return JSONResponse(resp.json(), status_code=resp.status_code)

    @app.post("/transcribe")
    async def transcribe(request: Request) -> JSONResponse:
        body = await request.json()
        touch_activity()
        b64 = str(body.get("audio_b64", "")).strip()
        if not b64:
            return JSONResponse({"text": ""})
        pcm = base64.b64decode(b64, validate=True)
        text = await asr_engine.transcribe_pcm16(pcm, sample_rate=int(body.get("sample_rate", 16000)))
        return JSONResponse({"text": text.strip()})

    @app.post("/synthesize")
    async def synthesize(request: Request) -> StreamingResponse:
        body = await request.json()
        touch_activity()
        text = str(body.get("text", "")).strip()
        voice = "male" if body.get("voice") == "male" else "fem"
        buf = SentenceBuffer()
        clauses = buf.push(text)
        tail = buf.flush()
        if tail:
            clauses.append(tail)

        async def _stream() -> AsyncIterator[bytes]:
            for cl in clauses:
                async for pcm in _synthesize_sentence_pcm24k(cl, voice):
                    yield pcm

        return StreamingResponse(_stream(), media_type="application/octet-stream")

    @app.post("/chat/stream")
    async def chat_stream(request: Request) -> StreamingResponse:
        body = await request.json()
        touch_activity()

        async def _sse() -> AsyncIterator[str]:
            msgs: List[Dict[str, Any]] = [{"role": "system", "content": _SYSTEM_PROMPT}]
            for item in (body.get("messages") or [])[-20:]:
                if item.get("role") in ("user", "assistant"):
                    msgs.append({"role": item["role"], "content": str(item.get("content", ""))})
            if msgs and msgs[-1]["role"] == "user" and body.get("image_b64"):
                mime = str(body.get("image_mime") or "image/jpeg")
                msgs[-1]["content"] = [
                    {"type": "text", "text": str(msgs[-1]["content"]) or "Analise esta imagem."},
                    {"type": "image_url", "image_url": {"url": f"data:{mime};base64,{body['image_b64']}"}},
                ]
            try:
                async for kind, delta in _stream_llm(
                    msgs,
                    thinking=bool(body.get("thinking", False)),
                    max_tokens=body.get("max_tokens") or 4096,
                ):
                    yield f"data: {json.dumps({'type': kind, 'delta': delta}, ensure_ascii=False)}\n\n"
                yield f"data: {json.dumps({'type': 'done'})}\n\n"
            except Exception as exc:
                yield f"data: {json.dumps({'type': 'error', 'delta': str(exc)}, ensure_ascii=False)}\n\n"

        return StreamingResponse(_sse(), media_type="text/event-stream")

    async def _handle_voice_socket(ws: WebSocket) -> None:
        await ws.accept()
        history: List[Dict[str, Any]] = [{"role": "system", "content": _SYSTEM_PROMPT}]
        voice = "fem"
        thinking = False
        turn_seq = 0
        active_task: Optional[Any] = None
        send_lock = asyncio.Lock()

        async def send_json(obj: Dict[str, Any]) -> None:
            async with send_lock:
                await ws.send_text(json.dumps(obj, ensure_ascii=False))

        async def cancel_turn() -> None:
            nonlocal active_task
            if active_task is not None and not active_task.done():
                active_task.cancel()
                with suppress(asyncio.CancelledError, Exception):
                    await active_task

        async def run_turn(user_text: str, use_thinking: bool, cur_voice: str, speak: bool, tid: int) -> None:
            history.append({"role": "user", "content": user_text})
            tts_queue: Any = asyncio.Queue()
            sent_buf = SentenceBuffer()
            thinking_parts: List[str] = []
            reply_parts: List[str] = []

            async def _tts_consumer() -> None:
                while True:
                    sentence = await tts_queue.get()
                    if sentence is None:
                        break
                    async for pcm in _synthesize_sentence_pcm24k(sentence, cur_voice):
                        await send_json({
                            "type": "audio_chunk",
                            "turn_id": tid,
                            "data": base64.b64encode(pcm).decode("ascii"),
                        })

            tts_worker = asyncio.create_task(_tts_consumer()) if speak else None
            try:
                async for kind, delta in _stream_llm(history, thinking=use_thinking):
                    if kind == "thinking":
                        thinking_parts.append(delta)
                        await send_json({"type": "model_thinking", "turn_id": tid, "delta": delta})
                        continue
                    reply_parts.append(delta)
                    await send_json({"type": "model_delta", "turn_id": tid, "delta": delta})
                    await send_json({"type": "model_subtitle", "turn_id": tid, "text": "".join(reply_parts)})
                    if speak:
                        for sentence in sent_buf.push(delta):
                            await tts_queue.put(sentence)

                if speak:
                    tail = sent_buf.flush()
                    if tail:
                        await tts_queue.put(tail)
                    await tts_queue.put(None)
                    if tts_worker is not None:
                        await tts_worker

                full_reply = "".join(reply_parts).strip()
                if full_reply:
                    history.append({"role": "assistant", "content": full_reply})
                await send_json({
                    "type": "turn_complete",
                    "turn_id": tid,
                    "user_text": user_text,
                    "thinking": "".join(thinking_parts).strip(),
                    "reply": full_reply,
                })
            except asyncio.CancelledError:
                if tts_worker is not None and not tts_worker.done():
                    tts_worker.cancel()
                raise

        try:
            while True:
                msg = json.loads(await ws.receive_text())
                touch_activity()
                mtype = msg.get("type", "")
                if mtype == "ping":
                    await send_json({"type": "pong"})
                    continue
                if mtype in ("auth", "start", "start_live"):
                    if "voice" in msg:
                        voice = "male" if msg["voice"] == "male" else "fem"
                    if "mode" in msg:
                        thinking = msg["mode"] == "thinking"
                    elif "thinking" in msg:
                        thinking = bool(msg["thinking"])
                    await send_json({
                        "type": "ready",
                        "ear": ASR_MODEL_ID,
                        "brain": LLM_ALIAS,
                        "mouth": TTS_MODEL_ID,
                    })
                    if mtype == "start_live":
                        await send_json({"type": "live_started"})
                elif mtype == "config_update":
                    if "voice" in msg:
                        voice = "male" if msg["voice"] == "male" else "fem"
                    if "mode" in msg:
                        thinking = msg["mode"] == "thinking"
                    elif "thinking" in msg:
                        thinking = bool(msg["thinking"])
                elif mtype == "barge_in":
                    await cancel_turn()
                    await send_json({"type": "interrupted", "turn_id": turn_seq})
                elif mtype in ("audio_utterance", "user_transcript", "text_turn"):
                    await cancel_turn()
                    turn_seq += 1
                    tid = turn_seq
                    use_thinking = (msg.get("mode") == "thinking") if "mode" in msg else bool(msg.get("thinking", thinking))
                    cur_voice = "male" if msg.get("voice", voice) == "male" else "fem"
                    speak = bool(msg.get("speak", True))

                    if mtype == "audio_utterance":
                        b64 = str(msg.get("audio_b64", "")).strip()
                        sr = int(msg.get("sample_rate", 16000))
                        pcm = base64.b64decode(b64, validate=True) if b64 else b""
                        u_text = await asr_engine.transcribe_pcm16(pcm, sample_rate=sr)
                    else:
                        u_text = str(msg.get("text", "")).strip()

                    if not u_text:
                        await send_json({"type": "turn_empty", "turn_id": tid})
                        continue
                    await send_json({"type": "turn_started", "turn_id": tid})
                    await send_json({"type": "user_transcript", "turn_id": tid, "text": u_text})
                    await send_json({"type": "user_subtitle", "turn_id": tid, "text": u_text})
                    active_task = asyncio.create_task(run_turn(u_text, use_thinking, cur_voice, speak, tid))
                elif mtype == "stop":
                    await cancel_turn()
                    await send_json({"type": "live_stopped", "reason": "user"})
                    break
        except WebSocketDisconnect:
            await cancel_turn()

    @app.websocket("/ws/voice-loop")
    async def ws_voice_loop(ws: WebSocket) -> None:
        await _handle_voice_socket(ws)

    @app.websocket("/ws/live")
    async def ws_live(ws: WebSocket) -> None:
        await _handle_voice_socket(ws)

    @app.post("/shutdown")
    async def shutdown(
        request: Request,
        authorization: Optional[str] = Header(default=None),
        x_gpu_control_token: Optional[str] = Header(default=None),
    ) -> JSONResponse:
        token = (x_gpu_control_token or "").strip()
        if not token and authorization and authorization.lower().startswith("bearer "):
            token = authorization[7:].strip()
        if not token:
            with suppress(Exception):
                token = str((await request.json()).get("token", "")).strip()
        if not GPU_CONTROL_TOKEN or not secrets.compare_digest(token, GPU_CONTROL_TOKEN):
            raise HTTPException(status_code=403, detail="Token GPU_CONTROL_TOKEN inválido.")
        threading.Thread(target=lambda: (time.sleep(0.3), trigger_shutdown("comando remoto")), daemon=True).start()
        return JSONResponse({"status": "stopping"})

    return app


def _launch_cloudflared(cf_bin: str) -> Tuple[Any, str]:
    proc = subprocess.Popen(
        [cf_bin, "tunnel", "--url", f"http://127.0.0.1:{PUBLIC_PORT}", "--no-autoupdate"],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        bufsize=1,
    )
    tunnel_url = ""
    deadline = time.monotonic() + 45.0
    url_re = re.compile(r"(https://[a-z0-9-]+\.trycloudflare\.com)", re.IGNORECASE)
    assert proc.stdout is not None
    while time.monotonic() < deadline:
        line = proc.stdout.readline()
        if not line:
            if proc.poll() is not None:
                break
            time.sleep(0.1)
            continue
        m = url_re.search(line)
        if m:
            tunnel_url = m.group(1)
            break
    threading.Thread(target=lambda: [None for _ in proc.stdout], daemon=True).start()
    if not tunnel_url:
        raise RuntimeError("Não foi possível obter URL Cloudflare.")
    return proc, tunnel_url


def _register_on_render(tunnel_url: str) -> None:
    if not RENDER_URL:
        return
    try:
        req = urllib.request.Request(
            f"{RENDER_URL}/gpu/register",
            data=json.dumps({"kaggle_url": tunnel_url, "control_token": GPU_CONTROL_TOKEN}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=12) as r:
            print(f"[RENDER] Túnel registrado em {RENDER_URL} (HTTP {r.status}).", flush=True)
    except Exception as exc:
        print(f"[WARN] Não foi possível registrar no Render ({exc}).", flush=True)


def _report_boot_stage(stage: str, detail: str) -> None:
    if not RENDER_URL:
        return
    with suppress(Exception):
        req = urllib.request.Request(
            f"{RENDER_URL}/gpu/progress",
            data=json.dumps(
                {"stage": stage, "detail": detail, "control_token": GPU_CONTROL_TOKEN}
            ).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=5):
            pass


def _kill_stale_processes() -> None:
    """Mata llama-server/cloudflared/TTS órfãos de execuções anteriores na mesma sessão Kaggle."""
    if not sys.platform.startswith("linux"):
        return
    for pattern in ("llama-server", "cloudflared", "tts_sidecar_server.py"):
        with suppress(Exception):
            subprocess.run(["pkill", "-f", pattern], check=False, timeout=10)
    time.sleep(1.0)


def _serve_gateway(app: Any, host: str, port: int) -> Tuple[Any, threading.Thread]:
    """Sobe o FastAPI em thread própria (funciona dentro de Jupyter/Kaggle editor, onde já existe event loop)."""
    import uvicorn

    server = uvicorn.Server(uvicorn.Config(app, host=host, port=port, log_level="info"))
    server.install_signal_handlers = lambda: None  # type: ignore[method-assign]
    thread = threading.Thread(target=server.run, name="uvicorn-gateway", daemon=True)
    thread.start()
    return server, thread


def _wait_gateway_ready(port: int, thread: threading.Thread, timeout_s: float = 60.0) -> bool:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline and thread.is_alive():
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/health?passive=1", timeout=2.0) as r:
                if r.status == 200:
                    return True
        except Exception:
            time.sleep(0.5)
    return False


def main() -> None:
    try:
        _kill_stale_processes()
        _report_boot_stage("RUNNING", "Kaggle em execução: instalando ffmpeg, sox e dependências...")
        _ensure_dependencies()
        _, sidecar_script, ref_fem, ref_male = _ensure_support_files()
        cf_bin = _ensure_cloudflared()

        import torch
        gpu_count = torch.cuda.device_count() if torch.cuda.is_available() else 0
        has_two_gpus = gpu_count >= 2
        print(f"[GPU] GPUs detectadas: {gpu_count}", flush=True)

        selected_quant = os.environ.get("GGUF_QUANT", "Q4_K_M" if has_two_gpus else "Q3_K_M").strip()
        _report_boot_stage("RUNNING", f"Kaggle ({gpu_count}x GPU) baixando Gemma 4 31B Heretic ({selected_quant})...")
        gguf_path, mmproj_path = _download_heretic_models(selected_quant)

        _report_boot_stage("RUNNING", f"Carregando Gemma 4 31B + Qwen3 ASR/TTS em {gpu_count}x GPU...")
        llm_proc, engine_name = _start_llm_server(gguf_path, mmproj_path, has_two_gpus=has_two_gpus)
        tts_proc = _start_qwen_tts_sidecar(sidecar_script, ref_fem, ref_male, has_two_gpus=has_two_gpus)

        asr_engine = _AsrEngine(has_two_gpus=has_two_gpus)
        asr_thread = threading.Thread(target=asr_engine.load, daemon=True)
        asr_thread.start()

        if not _wait_http(f"http://127.0.0.1:{INTERNAL_LLM_PORT}/health", llm_proc, timeout_s=300.0, label="CÉREBRO"):
            raise RuntimeError("Falha ao inicializar Gemma 4 31B Heretic (timeout ou crash llama-server).")

        tts_ready = [False]
        if tts_proc is not None:
            tts_ready[0] = _wait_http(f"http://127.0.0.1:{INTERNAL_TTS_PORT}/health", tts_proc, timeout_s=180.0, label="BOCA")
        asr_thread.join(timeout=180.0)

        # 1) Primeiro abre o gateway FastAPI (thread própria), 2) depois o túnel Cloudflare, 3) só então registra no Render.
        cf_holder: List[Any] = [None]
        app = _create_gateway_app(lambda: llm_proc, lambda: tts_proc, lambda: cf_holder[0], asr_engine, tts_ready, engine_name)
        _report_boot_stage("RUNNING", "Abrindo gateway HTTP/WebSocket na porta pública...")
        server, server_thread = _serve_gateway(app, "0.0.0.0", PUBLIC_PORT)
        if not _wait_gateway_ready(PUBLIC_PORT, server_thread):
            raise RuntimeError(f"Gateway FastAPI não abriu na porta {PUBLIC_PORT}.")

        cf_proc, tunnel_url = _launch_cloudflared(cf_bin)
        cf_holder[0] = cf_proc
        with suppress(Exception):
            Path("/kaggle/working/tunnel_info.json").write_text(
                json.dumps({
                    "tunnel_url": tunnel_url,
                    "control_token": GPU_CONTROL_TOKEN,
                    "brain": LLM_ALIAS,
                    "ear": ASR_MODEL_ID,
                    "mouth": TTS_MODEL_ID,
                    "provider": "kaggle-2x-t4" if has_two_gpus else "kaggle-gpu",
                }, indent=2),
                encoding="utf-8",
            )
        _register_on_render(tunnel_url)

        def _render_heartbeat() -> None:
            while RENDER_URL:
                time.sleep(45)
                _register_on_render(tunnel_url)

        if RENDER_URL:
            threading.Thread(target=_render_heartbeat, daemon=True).start()

        print(
            "\n" + "=" * 72 + "\n"
            f"  TRIO KAGGLE ONLINE ({gpu_count}x GPU T4 • R$ 0,00)\n"
            f"  TUNNEL_READY_URL={tunnel_url}\n"
            f"  TUNNEL_READY_TOKEN={GPU_CONTROL_TOKEN}\n"
            f"  CÉREBRO: Gemma 4 31B Heretic | OUVIDO: Qwen3-ASR 1.7B | BOCA: Qwen3-TTS Base\n"
            + "=" * 72 + "\n",
            flush=True,
        )
        while server_thread.is_alive():
            time.sleep(2.0)
    except Exception as exc:
        _report_boot_stage("ERROR", f"Erro durante boot no Kaggle: {exc}")
        raise


if __name__ == "__main__":
    main()
