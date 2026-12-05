#!/usr/bin/env python3
"""Servidor de inferência 100% gratuito no Kaggle (GPU T4 x2 = 32 GB VRAM) para Gemma 4 31B Heretic.

Como usar em 1 clique no Kaggle:
1. Abra um Notebook no Kaggle -> Settings -> Accelerator: **GPU T4 x2** + Internet: **ON**.
2. Cole e execute este script (`!python kaggle_heretic_server.py`).
3. Copie a URL `https://xxxx.trycloudflare.com` e o `GPU_CONTROL_TOKEN` exibidos no log e cole no app Chatbot.

Recursos incluídos:
- Gemma 4 31B Heretic v2 completo (`Q4_K_M` ou `Q5_K_M` + visão `mmproj-BF16.gguf`) distribuído nas 2x T4 (`--tensor-split 1,1`, `-fa on`, `--ctx-size 16384`, `--cache-ram`, `--cont-batching`).
- API OpenAI-compatible (`/v1/chat/completions`) + SSE nativo com Cadeia de Pensamento (`/chat/stream`).
- Voz separada sem custo de GPU paga (`edge-tts` PT-BR ou `VOICE_SERVER_URL` opcional) em `/synthesize` e `/ws/live`.
- Monitor anti-ociosidade (desliga sozinho após `KAGGLE_IDLE_MINUTES`, padrão 10 min) e `/shutdown` autenticado por `GPU_CONTROL_TOKEN`.
"""

from __future__ import annotations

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
from typing import Any, AsyncIterator, Dict, List, Optional

HF_REPO = os.environ.get("HERETIC_HF_REPO", "llmfan46/gemma-4-31B-it-uncensored-heretic-v2-GGUF")
GGUF_QUANT = os.environ.get("GGUF_QUANT", "Q4_K_M").strip()
GGUF_FILE = os.environ.get("HERETIC_GGUF_FILE", f"gemma-4-31B-it-uncensored-heretic-v2-{GGUF_QUANT}.gguf")
MMPROJ_FILE = os.environ.get("HERETIC_MMPROJ_FILE", "gemma-4-31B-it-uncensored-heretic-v2-mmproj-BF16.gguf")
LLM_ALIAS = "gemma-4-31B-it-uncensored-heretic-v2"

WORK_DIR = None  # resolvido dinamicamente via _select_work_dir()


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

INTERNAL_LLM_PORT = int(os.environ.get("INTERNAL_LLM_PORT", "8000"))
PUBLIC_PORT = int(os.environ.get("PORT", "8080"))
N_CTX = int(os.environ.get("KAGGLE_N_CTX", "16384"))
CACHE_RAM_MB = int(os.environ.get("KAGGLE_CACHE_RAM_MB", "4096"))
IDLE_TIMEOUT_SECONDS = max(60, int(float(os.environ.get("KAGGLE_IDLE_MINUTES", "10")) * 60))
ENGINE_MODE = os.environ.get("KAGGLE_ENGINE", "auto").strip().lower()  # auto | llama-server | llama-cpp-python
GPU_CONTROL_TOKEN = os.environ.get("GPU_CONTROL_TOKEN", "").strip() or secrets.token_urlsafe(18)

_SYSTEM_PROMPT = (
    "Você é o Chatbot, rodando integralmente sobre o modelo aberto Gemma 4 31B It Uncensored Heretic v2.\n"
    "1. CONVERSA LIVRE SOBRE QUALQUER TEMA: Seja inteligente, honesto, direto e articulado em português brasileiro natural, "
    "sem lições de moral ou censura paternalista (exceto risco real a menores ou crime violento concreto).\n"
    "2. PROFUNDIDADE MÁXIMA: Preserve todo o raciocínio necessário para responder com excelência.\n"
    "3. VISÃO E DOCUMENTOS: Ao receber imagem ou arquivo, analise com precisão os detalhes enviados."
)


def _ensure_python_packages() -> None:
    os.environ.setdefault("HF_HUB_DISABLE_PROGRESS_BARS", "1")
    required = [
        ("fastapi", "fastapi"),
        ("uvicorn", "uvicorn[standard]"),
        ("httpx", "httpx"),
        ("pydantic", "pydantic"),
        ("huggingface_hub", "huggingface_hub"),
        ("websockets", "websockets"),
        ("edge_tts", "edge-tts"),
        ("numpy", "numpy"),
    ]
    missing = [pip_pkg for mod, pip_pkg in required if importlib.util.find_spec(mod) is None]
    if missing:
        print(f"[SETUP] Instalando dependências Python: {', '.join(missing)}", flush=True)
        subprocess.check_call([sys.executable, "-m", "pip", "install", "--no-cache-dir", "-q", *missing])


def _install_llama_cpp_python_cuda() -> str:
    """Compila/instala `llama-cpp-python[server]` com CUDA (`-DGGML_CUDA=on`) caso binário oficial não seja usado."""
    if importlib.util.find_spec("llama_cpp.server") is None:
        print("[SETUP] Compilando/instalando llama-cpp-python[server] com -DGGML_CUDA=on...")
        env = os.environ.copy()
        env["CMAKE_ARGS"] = "-DGGML_CUDA=on"
        env["FORCE_CMAKE"] = "1"
        subprocess.check_call(
            [sys.executable, "-m", "pip", "install", "--upgrade", "--no-cache-dir", "llama-cpp-python[server]"],
            env=env,
        )
    return "llama-cpp-python"


def _download_prebuilt_llama_server() -> Optional[Path]:
    """Baixa o binário oficial Ubuntu CUDA do `ggml-org/llama.cpp` (~12s) com suporte nativo a Gemma 4 + mmproj."""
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
            url = asset["browser_download_url"]
            print(f"[SETUP] Baixando {asset['name']}...", flush=True)
            with tempfile.NamedTemporaryFile(dir=str(BIN_DIR), suffix=".tar.gz", delete=False) as tmp:
                with urllib.request.urlopen(url, timeout=180) as src:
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
        print(f"[WARN] Falha ao baixar binário pré-compilado do llama.cpp ({exc}); usando fallback llama-cpp-python.")
    return None


def _ensure_cloudflared() -> str:
    existing = shutil.which("cloudflared") or str(BIN_DIR / "cloudflared")
    if existing and os.path.isfile(existing):
        return existing
    BIN_DIR.mkdir(parents=True, exist_ok=True)
    target = BIN_DIR / "cloudflared"
    url = "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64"
    print("[SETUP] Baixando cloudflared...")
    with urllib.request.urlopen(url, timeout=90) as src, open(target, "wb") as dst:
        shutil.copyfileobj(src, dst)
    target.chmod(target.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP)
    return str(target)


def _download_heretic_models() -> tuple[str, str]:
    os.environ["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
    os.environ["HF_XET_HIGH_PERFORMANCE"] = "1"
    os.environ["HF_HOME"] = str(MODELS_DIR / ".hf_home")
    from huggingface_hub import hf_hub_download

    MODELS_DIR.mkdir(parents=True, exist_ok=True)
    gguf_local = MODELS_DIR / GGUF_FILE
    mmproj_local = MODELS_DIR / MMPROJ_FILE
    print(f"[HF] Baixando/validando {HF_REPO} ({GGUF_FILE} + {MMPROJ_FILE}) em {MODELS_DIR}...", flush=True)
    gguf_path = (
        str(gguf_local)
        if gguf_local.is_file() and gguf_local.stat().st_size > 1_000_000_000
        else hf_hub_download(repo_id=HF_REPO, filename=GGUF_FILE, local_dir=str(MODELS_DIR))
    )
    mmproj_path = (
        str(mmproj_local)
        if mmproj_local.is_file() and mmproj_local.stat().st_size > 100_000_000
        else hf_hub_download(repo_id=HF_REPO, filename=MMPROJ_FILE, local_dir=str(MODELS_DIR))
    )
    print(f"[HF] Pesos prontos: GGUF={Path(gguf_path).stat().st_size / (1024**3):.2f} GiB", flush=True)
    return gguf_path, mmproj_path


def _start_inference_engine(gguf_path: str, mmproj_path: str) -> tuple[subprocess.Popen[Any], str]:
    llama_bin: Optional[Path] = None
    if ENGINE_MODE in ("auto", "llama-server"):
        llama_bin = _download_prebuilt_llama_server()

    if llama_bin is not None:
        lib_dir = str(llama_bin.parent)
        env = os.environ.copy()
        env["LD_LIBRARY_PATH"] = f"{lib_dir}:{env.get('LD_LIBRARY_PATH', '')}".rstrip(":")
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
            "99",
            "--tensor-split",
            "1,1",
            "-fa",
            "on",
            "-b",
            "2048",
            "-ub",
            "2048",
            "--ctx-size",
            str(N_CTX),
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
        print(f"[LLM] Subindo llama-server nas 2x T4 ({'--tensor-split 1,1'}, ctx={N_CTX}, Q8_0 KV, FlashAttention)...")
        proc = subprocess.Popen(cmd, env=env)
        return proc, "llama-server"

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
        "--tensor_split",
        "1",
        "1",
        "--n_ctx",
        str(N_CTX),
        "--flash_attn",
        "true",
        "--cache",
        "true",
        "--cache_size",
        str(CACHE_RAM_MB * 1024 * 1024),
        "--n_batch",
        "2048",
    ]
    print(f"[LLM] Subindo llama-cpp-python[server] nas 2x T4 (ctx={N_CTX}, tensor_split=1,1)...")
    proc = subprocess.Popen(cmd)
    return proc, "llama-cpp-python"


def _wait_engine_ready(proc: subprocess.Popen[Any], timeout_s: float = 240.0) -> None:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"Servidor llama.cpp encerrou inesperadamente (código {proc.returncode}).")
        for path in ("/health", "/v1/models"):
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{INTERNAL_LLM_PORT}{path}", timeout=2.0) as r:
                    if r.status == 200:
                        print("[LLM] Gemma 4 31B Heretic carregado na VRAM das 2x T4!")
                        return
            except Exception:
                pass
        time.sleep(1.5)
    raise TimeoutError("Timeout aguardando inicialização do Gemma 4 31B nas GPUs T4.")


def _create_gateway_app(
    llm_proc_getter: Any,
    cloudflared_proc_getter: Any,
    engine_name: str,
) -> Any:
    import httpx
    from fastapi import FastAPI, Header, HTTPException, Request, WebSocket, WebSocketDisconnect
    from fastapi.responses import JSONResponse, StreamingResponse

    started_at = time.monotonic()
    last_activity = [time.monotonic()]
    shutting_down = [False]

    def touch_activity() -> None:
        last_activity[0] = time.monotonic()

    def trigger_shutdown(reason: str) -> None:
        if shutting_down[0]:
            return
        shutting_down[0] = True
        print(f"\n[SHUTDOWN] Encerrando sessão GPU Kaggle ({reason}) para preservar cota...")
        for getter in (cloudflared_proc_getter, llm_proc_getter):
            proc = getter()
            if proc is not None and proc.poll() is None:
                with suppress(Exception):
                    proc.terminate()
        time.sleep(0.6)
        for getter in (cloudflared_proc_getter, llm_proc_getter):
            proc = getter()
            if proc is not None and proc.poll() is None:
                with suppress(Exception):
                    proc.kill()
        with suppress(Exception):
            ppid = os.getppid()
            if os.environ.get("KAGGLE_KERNEL_RUN_TYPE") == "Interactive" and ppid > 1:
                os.kill(ppid, signal.SIGTERM)
        os._exit(0)

    def _idle_watchdog() -> None:
        while not shutting_down[0]:
            idle = time.monotonic() - last_activity[0]
            if idle >= IDLE_TIMEOUT_SECONDS:
                trigger_shutdown(f"inatividade de {int(idle // 60)} min")
                return
            time.sleep(10)

    threading.Thread(target=_idle_watchdog, daemon=True).start()

    app = FastAPI(title="Chatbot Kaggle Gemma 4 31B Heretic", version="2.0.0")
    vllm_completions_url = f"http://127.0.0.1:{INTERNAL_LLM_PORT}/v1/chat/completions"

    async def _stream_llm(
        messages: List[Dict[str, Any]],
        thinking: bool = False,
        max_tokens: Optional[int] = 4096,
        temperature: float = 0.85,
    ) -> AsyncIterator[tuple[str, str]]:
        touch_activity()
        payload: Dict[str, Any] = {
            "model": LLM_ALIAS,
            "messages": messages,
            "temperature": temperature if not thinking else 0.78,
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
                    if delta.get("content"):
                        yield ("content", delta["content"])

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
            "ear": "kaggle-asr",
            "mouth": "pt-br-neural-voice",
            "repos": {
                "brain": f"https://huggingface.co/{HF_REPO}",
                "ear": "separado-da-modal",
                "mouth": "pt-BR-FranciscaNeural / AntonioNeural",
            },
            "thinking_supported": True,
            "voices": ["fem", "male"],
            "uptime_seconds": int(now - started_at),
            "idle_seconds": int(now - last_activity[0]),
            "idle_timeout_seconds": IDLE_TIMEOUT_SECONDS,
        })

    @app.post("/v1/chat/completions")
    async def openai_chat_completions(request: Request) -> Any:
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

    @app.post("/chat/stream")
    async def chat_stream(request: Request) -> StreamingResponse:
        body = await request.json()
        touch_activity()

        async def _sse() -> AsyncIterator[str]:
            msgs: List[Dict[str, Any]] = [{"role": "system", "content": _SYSTEM_PROMPT}]
            for item in (body.get("messages") or [])[-20:]:
                role = str(item.get("role", "user"))
                if role in ("user", "assistant"):
                    msgs.append({"role": role, "content": str(item.get("content", ""))})
            if msgs and msgs[-1]["role"] == "user":
                text = str(msgs[-1]["content"])
                if body.get("file_text"):
                    fname = body.get("file_name") or "documento"
                    text = f"[Arquivo anexado: {fname}]\n{str(body['file_text'])[:12000]}\n\n{text}".strip()
                img_b64 = body.get("image_b64")
                if isinstance(img_b64, str) and img_b64:
                    mime = str(body.get("image_mime") or "image/jpeg")
                    msgs[-1]["content"] = [
                        {"type": "text", "text": text or "Analise esta imagem."},
                        {"type": "image_url", "image_url": {"url": f"data:{mime};base64,{img_b64}"}},
                    ]
                else:
                    msgs[-1]["content"] = text

            try:
                req_max = body.get("max_tokens")
                async for kind, delta in _stream_llm(
                    msgs,
                    thinking=bool(body.get("thinking", False)),
                    max_tokens=int(req_max) if req_max is not None else 4096,
                ):
                    yield f"data: {json.dumps({'type': kind, 'delta': delta}, ensure_ascii=False)}\n\n"
                yield f"data: {json.dumps({'type': 'done'})}\n\n"
            except Exception as exc:
                yield f"data: {json.dumps({'type': 'error', 'delta': f'Falha no motor Kaggle 31B: {exc}'}, ensure_ascii=False)}\n\n"

        return StreamingResponse(_sse(), media_type="text/event-stream")

    async def _synthesize_clause_pcm24k(clause: str, voice: str) -> AsyncIterator[bytes]:
        cleaned = clause.replace("*", "").replace("#", "").strip()
        if not cleaned:
            return
        import edge_tts

        voice_name = "pt-BR-AntonioNeural" if voice == "male" else "pt-BR-FranciscaNeural"
        with tempfile.NamedTemporaryFile(suffix=".mp3", delete=False) as tmp:
            tmp_mp3 = tmp.name
        try:
            await edge_tts.Communicate(cleaned, voice=voice_name).save(tmp_mp3)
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

    @app.post("/synthesize")
    async def synthesize(request: Request) -> StreamingResponse:
        body = await request.json()
        text = str(body.get("text", "")).strip()
        voice = "male" if body.get("voice") == "male" else "fem"
        touch_activity()
        return StreamingResponse(_synthesize_clause_pcm24k(text, voice), media_type="application/octet-stream")

    @app.post("/transcribe")
    async def transcribe(request: Request) -> JSONResponse:
        _ = await request.json()
        touch_activity()
        # Opcional no Kaggle: mantém 100% da VRAM dedicada para o Gemma 4 31B Heretic.
        return JSONResponse({"text": ""})

    @app.websocket("/ws/live")
    async def ws_live(ws: WebSocket) -> None:
        await ws.accept()
        history: List[Dict[str, Any]] = [{"role": "system", "content": _SYSTEM_PROMPT}]
        voice = "fem"
        thinking = False
        turn_seq = 0
        try:
            while True:
                msg = json.loads(await ws.receive_text())
                mtype = msg.get("type")
                if mtype == "auth":
                    await ws.send_text(json.dumps({"type": "ready"}))
                elif mtype == "start_live":
                    voice = "male" if msg.get("voice") == "male" else "fem"
                    thinking = bool(msg.get("thinking", False))
                    await ws.send_text(json.dumps({"type": "live_started"}))
                elif mtype == "config_update":
                    if "voice" in msg:
                        voice = "male" if msg.get("voice") == "male" else "fem"
                    if "thinking" in msg:
                        thinking = bool(msg.get("thinking"))
                elif mtype == "user_transcript":
                    turn_seq += 1
                    tid = turn_seq
                    u_text = str(msg.get("text", "")).strip()
                    await ws.send_text(json.dumps({"type": "turn_started", "turn_id": tid}))
                    await ws.send_text(json.dumps({"type": "user_subtitle", "turn_id": tid, "text": u_text}))
                    history.append({"role": "user", "content": u_text})
                    reply_acc: List[str] = []
                    async for kind, delta in _stream_llm(history, thinking=thinking, max_tokens=2048):
                        if kind == "thinking":
                            await ws.send_text(json.dumps({"type": "model_thinking", "turn_id": tid, "text": delta}))
                        else:
                            reply_acc.append(delta)
                            await ws.send_text(json.dumps({"type": "model_subtitle", "turn_id": tid, "text": "".join(reply_acc)}))
                    full = "".join(reply_acc).strip()
                    if full:
                        history.append({"role": "assistant", "content": full})
                        if msg.get("speak", True):
                            async for pcm in _synthesize_clause_pcm24k(full, voice):
                                await ws.send_text(
                                    json.dumps({
                                        "type": "audio_chunk",
                                        "turn_id": tid,
                                        "data": base64.b64encode(pcm).decode("ascii"),
                                    })
                                )
                    await ws.send_text(json.dumps({"type": "turn_complete", "turn_id": tid}))
                elif mtype == "stop":
                    await ws.send_text(json.dumps({"type": "live_stopped", "reason": "user"}))
                    break
        except WebSocketDisconnect:
            pass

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
                body = await request.json()
                token = str(body.get("token", "")).strip()
        if not GPU_CONTROL_TOKEN or not secrets.compare_digest(token, GPU_CONTROL_TOKEN):
            raise HTTPException(status_code=403, detail="Token GPU_CONTROL_TOKEN inválido.")

        threading.Thread(target=lambda: (time.sleep(0.3), trigger_shutdown("comando remoto do app")), daemon=True).start()
        return JSONResponse({"status": "stopping", "message": "GPU Kaggle sendo desligada imediatamente."})

    return app


def _launch_cloudflared(cf_bin: str) -> tuple[subprocess.Popen[str], str]:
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
    lines_seen: List[str] = []

    def _drain() -> None:
        assert proc.stdout is not None
        for _ in proc.stdout:
            pass

    assert proc.stdout is not None
    while time.monotonic() < deadline:
        line = proc.stdout.readline()
        if not line:
            if proc.poll() is not None:
                break
            time.sleep(0.1)
            continue
        lines_seen.append(line.strip())
        m = url_re.search(line)
        if m:
            tunnel_url = m.group(1)
            break
    threading.Thread(target=_drain, daemon=True).start()
    if not tunnel_url:
        tail = "\n".join(lines_seen[-8:])
        raise RuntimeError(f"Não foi possível obter a URL do Cloudflare Tunnel:\n{tail}")
    return proc, tunnel_url


def main() -> None:
    _ensure_python_packages()
    cf_bin = _ensure_cloudflared()
    gguf_path, mmproj_path = _download_heretic_models()

    llm_proc, engine_name = _start_inference_engine(gguf_path, mmproj_path)
    _wait_engine_ready(llm_proc)

    cf_proc, tunnel_url = _launch_cloudflared(cf_bin)
    info_payload = {
        "tunnel_url": tunnel_url,
        "control_token": GPU_CONTROL_TOKEN,
        "brain": LLM_ALIAS,
        "provider": "kaggle-2x-t4",
    }
    if Path("/kaggle/working").exists():
        with suppress(OSError):
            (Path("/kaggle/working") / "tunnel_info.json").write_text(
                json.dumps(info_payload, indent=2),
                encoding="utf-8",
            )

    import uvicorn

    app = _create_gateway_app(lambda: llm_proc, lambda: cf_proc, engine_name)
    banner = (
        "\n" + "=" * 72 + "\n"
        "  GEMMA 4 31B HERETIC V2 ONLINE NO KAGGLE (GPU T4 x2 • R$ 0,00)\n"
        f"  TUNNEL_READY_URL={tunnel_url}\n"
        f"  TUNNEL_READY_TOKEN={GPU_CONTROL_TOKEN}\n"
        f"  URL DO TÚNEL (cole no app):  {tunnel_url}\n"
        f"  TOKEN DE DESLIGAMENTO:       {GPU_CONTROL_TOKEN}\n"
        f"  ENDPOINT OPENAI /v1:         {tunnel_url}/v1\n"
        f"  AUTO-DESLIGAMENTO OCIOSO:    {IDLE_TIMEOUT_SECONDS // 60} min sem mensagens\n"
        + "=" * 72 + "\n"
    )
    print(banner, flush=True)

    uvicorn.run(app, host="0.0.0.0", port=PUBLIC_PORT, log_level="info")


if __name__ == "__main__":
    main()
