"""Chute customizado (Bittensor Subnet 64) — Chat Principal (Gemma 4 31B QAT Uncensored MTP).

Modelo EXATO escolhido pelo usuário:
  https://huggingface.co/HauhauCS/Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-MTP
  - GGUF:   Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-Q4_K_M.gguf (18.7 GB)
  - Visão:  mmproj-Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-BF16.gguf (1.2 GB)
  - MTP:    mtp-gemma-4-31B-it.gguf (280 MB · +45% a +53% mais rápido!)

Economia nos mineradores ociosos da Chutes (Bittensor SN64):
  - RTX A6000 (48 GB): ~US$ 0,50/hora (~4x mais barata que Modal L40S!)
  - Scale-to-Zero: shutdown_after_seconds=60 -> $0,00 dormindo!

Deploy (Linux / WSL / Codespaces):
  chutes build backend.chutes_deploy.chute_gemma4_31b_mtp:chute --wait
  chutes deploy backend.chutes_deploy.chute_gemma4_31b_mtp:chute --accept-fee
"""

from __future__ import annotations

import asyncio
import json
import os
import subprocess
from typing import Any, Dict, List, Optional, Union

import aiohttp
from chutes.chute import Chute, NodeSelector
from chutes.image import Image
from loguru import logger
from pydantic import BaseModel, Field

USERNAME = os.getenv("CHUTES_USERNAME", "jonataskettle19")
HF_REPO = "HauhauCS/Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-MTP"
GGUF_FILE = "Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-Q4_K_M.gguf"
MMPROJ_FILE = "mmproj-Gemma4-31B-QAT-Uncensored-HauhauCS-Balanced-BF16.gguf"
MTP_FILE = "mtp-gemma-4-31B-it.gguf"
MODEL_ALIAS = HF_REPO
LLAMA_PORT = 10101

image = (
    Image(
        username=USERNAME,
        name="gemma4-llamacpp-cuda",
        tag="v1",
        readme="llama.cpp CUDA server (SM 86/89/90/120) com suporte a Gemma 4 QAT + mmproj visão + MTP.",
    )
    .from_base("parachutes/python:3.12")
    .set_user("root")
    .apt_install(["git", "cmake", "ninja-build", "build-essential", "libcurl4-openssl-dev"])
    .run_command(
        "git clone --depth 1 https://github.com/ggml-org/llama.cpp /opt/llama.cpp && "
        "cmake -S /opt/llama.cpp -B /opt/llama.cpp/build -G Ninja "
        "-DGGML_CUDA=ON -DLLAMA_CURL=OFF -DBUILD_SHARED_LIBS=OFF "
        "-DCMAKE_CUDA_ARCHITECTURES='86;89;90;120' && "
        "cmake --build /opt/llama.cpp/build --target llama-server -j$(nproc) && "
        "cp /opt/llama.cpp/build/bin/llama-server /usr/local/bin/llama-server && "
        "rm -rf /opt/llama.cpp"
    )
    .run_command("pip install --no-cache-dir 'huggingface_hub[hf_transfer]' aiohttp")
    .with_env("HF_HUB_ENABLE_HF_TRANSFER", "1")
    .set_user("chutes")
)

chute = Chute(
    username=USERNAME,
    name="gemma4-31b-uncensored-mtp",
    tagline="HauhauCS Gemma 4 31B QAT Uncensored Balanced + MTP + Visão (Scale-to-Zero $0 parado)",
    readme=f"Serve {HF_REPO} via llama-server CUDA + MTP draft + mmproj BF16.",
    image=image,
    node_selector=NodeSelector(
        gpu_count=1,
        min_vram_gb_per_gpu=32,
        include=["a6000", "5090", "l40s", "a40", "a6000_ada", "a100_40gb", "a100"],
    ),
    concurrency=4,
    max_instances=1,
    shutdown_after_seconds=60,
    allow_external_egress=True,
)


class ChatCompletionRequest(BaseModel):
    model: Optional[str] = MODEL_ALIAS
    messages: List[Dict[str, Any]]
    stream: Optional[bool] = False
    max_tokens: Optional[int] = 1536
    temperature: Optional[float] = 0.6
    top_p: Optional[float] = 0.9
    top_k: Optional[int] = 64
    min_p: Optional[float] = 0.05
    repeat_penalty: Optional[float] = 1.1
    chat_template_kwargs: Optional[Dict[str, Any]] = None
    cache_prompt: Optional[bool] = True


class MinimalStreamChat(BaseModel):
    model: str = MODEL_ALIAS
    messages: List[Dict[str, Any]] = Field(default_factory=lambda: [{"role": "user", "content": "oi"}])
    stream: bool = True
    max_tokens: int = 8


@chute.on_startup()
async def start_llama_server(self: Chute) -> None:
    from huggingface_hub import hf_hub_download

    cache_dir = "/tmp/hf_models/gemma4_31b_mtp"
    os.makedirs(cache_dir, exist_ok=True)
    logger.info("Baixando pesos HauhauCS 31B QAT Uncensored + mmproj + MTP...")
    model_path = hf_hub_download(repo_id=HF_REPO, filename=GGUF_FILE, local_dir=cache_dir)
    mmproj_path = hf_hub_download(repo_id=HF_REPO, filename=MMPROJ_FILE, local_dir=cache_dir)
    mtp_path = hf_hub_download(repo_id=HF_REPO, filename=MTP_FILE, local_dir=cache_dir)

    cmd = [
        "llama-server",
        "--host", "127.0.0.1",
        "--port", str(LLAMA_PORT),
        "--model", model_path,
        "--mmproj", mmproj_path,
        "-md", mtp_path,
        "--spec-type", "draft-mtp",
        "--alias", MODEL_ALIAS,
        "-ngl", "99",
        "-fa", "on",
        "--jinja",
        "-c", "32768",
        "-np", "2",
        "--temp", "0.6",
        "--top-k", "64",
        "--top-p", "0.9",
        "--min-p", "0.05",
        "--repeat-penalty", "1.1",
    ]
    logger.info("Iniciando llama-server 31B MTP na porta %d...", LLAMA_PORT)
    self._llama_proc = subprocess.Popen(cmd)

    base_url = f"http://127.0.0.1:{LLAMA_PORT}"
    async with aiohttp.ClientSession() as session:
        for _ in range(180):
            if self._llama_proc.poll() is not None:
                raise RuntimeError(f"llama-server encerrou cedo (exit={self._llama_proc.returncode})")
            try:
                async with session.get(f"{base_url}/health", timeout=aiohttp.ClientTimeout(total=3)) as resp:
                    if resp.status == 200:
                        logger.success("llama-server 31B MTP pronto!")
                        break
            except Exception:
                pass
            await asyncio.sleep(1)
        else:
            raise RuntimeError("Timeout aguardando llama-server 31B MTP ficar pronto.")

        # Warmup de 1 token para aquecer kernels CUDA + MTP antes da 1ª mensagem real
        try:
            async with session.post(
                f"{base_url}/v1/chat/completions",
                json={"model": MODEL_ALIAS, "messages": [{"role": "user", "content": "oi"}], "max_tokens": 1, "stream": False},
                timeout=aiohttp.ClientTimeout(total=30),
            ) as wresp:
                await wresp.read()
        except Exception as exc:
            logger.warning("Warmup 1-token ignorado: %s", exc)


def _parse_sse(raw: Union[str, bytes]) -> Optional[Dict[str, Any]]:
    text = raw if isinstance(raw, str) else raw.decode("utf-8", errors="ignore")
    if "data: {" in text:
        try:
            return json.loads(text.split("data: ", 1)[1])
        except Exception:
            return None
    return None


@chute.cord(
    passthrough_path="/v1/chat/completions",
    passthrough_port=LLAMA_PORT,
    public_api_path="/v1/chat/completions",
    method="POST",
    passthrough=True,
    stream=True,
    input_schema=ChatCompletionRequest,
    minimal_input_schema=MinimalStreamChat,
)
async def chat_stream(encoded_chunk: Any) -> Any:
    return _parse_sse(encoded_chunk)


@chute.cord(
    passthrough_path="/v1/chat/completions",
    passthrough_port=LLAMA_PORT,
    public_api_path="/v1/chat/completions",
    method="POST",
    passthrough=True,
    input_schema=ChatCompletionRequest,
)
async def chat(data: Any) -> Any:
    return data


@chute.cord(
    passthrough_path="/v1/models",
    passthrough_port=LLAMA_PORT,
    public_api_path="/v1/models",
    public_api_method="GET",
    method="GET",
    passthrough=True,
)
async def get_models(data: Any) -> Any:
    return data
