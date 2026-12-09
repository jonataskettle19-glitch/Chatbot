"""Chute customizado (Bittensor Subnet 64) — Modo Ao Vivo (Gemma 4 26B-A4B Uncensored MoE).

Modelo EXATO escolhido pelo usuário:
  https://huggingface.co/HauhauCS/Gemma4-26B-A4B-Uncensored-HauhauCS-Balanced
  - GGUF:   Gemma4-26B-A4B-Uncensored-HauhauCS-Balanced-Q4_K_P.gguf (16.9 GB · recomendado pelo autor!)
  - Visão:  mmproj-Gemma4-26B-A4B-Uncensored-HauhauCS-Balanced-f16.gguf (1.19 GB)

Economia nos mineradores ociosos da Chutes (Bittensor SN64):
  - RTX 3090 (24 GB): ~US$ 0,25/hora · RTX 4090 (24 GB): ~US$ 0,40/hora (~5x a 8x mais barato que Modal!)
  - Scale-to-Zero: shutdown_after_seconds=60 -> $0,00 dormindo!

Deploy (reutiliza a mesma imagem CUDA do 31B):
  chutes deploy backend.chutes_deploy.chute_gemma4_26b_live:chute --accept-fee
"""

from __future__ import annotations

import asyncio
import json
import os
import subprocess
from typing import Any, Dict, List, Optional, Union

import aiohttp
from chutes.chute import Chute, NodeSelector
from loguru import logger
from pydantic import BaseModel, Field

from backend.chutes_deploy.chute_gemma4_31b_mtp import image

USERNAME = os.getenv("CHUTES_USERNAME", "jonataskettle19")
HF_REPO = "HauhauCS/Gemma4-26B-A4B-Uncensored-HauhauCS-Balanced"
GGUF_FILE = "Gemma4-26B-A4B-Uncensored-HauhauCS-Balanced-Q4_K_P.gguf"
MMPROJ_FILE = "mmproj-Gemma4-26B-A4B-Uncensored-HauhauCS-Balanced-f16.gguf"
MODEL_ALIAS = HF_REPO
LLAMA_PORT = 10101

chute = Chute(
    username=USERNAME,
    name="gemma4-26b-a4b-uncensored-live",
    tagline="HauhauCS Gemma 4 26B-A4B MoE Uncensored Balanced + Visão (Tempo Real · $0 parado)",
    readme=f"Serve {HF_REPO} (apenas 4B ativos/token) via llama-server CUDA + mmproj f16.",
    image=image,
    node_selector=NodeSelector(
        gpu_count=1,
        min_vram_gb_per_gpu=24,
        include=["4090", "3090", "a6000", "5090", "l40s"],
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
    max_tokens: Optional[int] = 512
    temperature: Optional[float] = 1.0
    top_p: Optional[float] = 0.95
    top_k: Optional[int] = 64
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

    cache_dir = "/tmp/hf_models/gemma4_26b_live"
    os.makedirs(cache_dir, exist_ok=True)
    logger.info("Baixando pesos HauhauCS 26B-A4B Uncensored Q4_K_P + mmproj f16...")
    model_path = hf_hub_download(repo_id=HF_REPO, filename=GGUF_FILE, local_dir=cache_dir)
    mmproj_path = hf_hub_download(repo_id=HF_REPO, filename=MMPROJ_FILE, local_dir=cache_dir)

    cmd = [
        "llama-server",
        "--host", "127.0.0.1",
        "--port", str(LLAMA_PORT),
        "--model", model_path,
        "--mmproj", mmproj_path,
        "--alias", MODEL_ALIAS,
        "-ngl", "99",
        "-fa", "on",
        "--jinja",
        "-c", "32768",
        "-np", "2",
        "--temp", "1.0",
        "--top-p", "0.95",
        "--top-k", "64",
    ]
    logger.info("Iniciando llama-server 26B-A4B MoE na porta %d...", LLAMA_PORT)
    self._llama_proc = subprocess.Popen(cmd)

    base_url = f"http://127.0.0.1:{LLAMA_PORT}"
    async with aiohttp.ClientSession() as session:
        for _ in range(180):
            if self._llama_proc.poll() is not None:
                raise RuntimeError(f"llama-server encerrou cedo (exit={self._llama_proc.returncode})")
            try:
                async with session.get(f"{base_url}/health", timeout=aiohttp.ClientTimeout(total=3)) as resp:
                    if resp.status == 200:
                        logger.success("llama-server 26B-A4B Live pronto!")
                        break
            except Exception:
                pass
            await asyncio.sleep(1)
        else:
            raise RuntimeError("Timeout aguardando llama-server 26B-A4B Live ficar pronto.")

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
