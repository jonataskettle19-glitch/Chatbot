"""Controlador de GPU do Kaggle (URL dinâmica do túnel Cloudflare, /health passivo e /shutdown remoto)."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import time
from pathlib import Path
from typing import Any, Dict, Optional

try:
    import httpx
except ImportError:  # pragma: no cover
    httpx = None  # type: ignore


def normalize_kaggle_base_url(raw_url: str) -> str:
    """Normaliza qualquer URL do Kaggle/Cloudflare para a raiz (sem `/v1` ou `/v1/chat/completions`)."""
    url = (raw_url or "http://localhost:8080/v1").strip().rstrip("/")
    if not url:
        url = "http://localhost:8080"
    if "://" not in url:
        scheme = "http" if url.startswith(("localhost", "127.0.0.1")) else "https"
        url = f"{scheme}://{url}"
    for suffix in ("/v1/chat/completions", "/chat/stream", "/health", "/v1"):
        if url.endswith(suffix):
            url = url[: -len(suffix)].rstrip("/")
    return url


def normalize_llm_completions_url(raw_url: str) -> str:
    """Garante endpoint OpenAI-compatible `/v1/chat/completions` a partir de `KAGGLE_LLM_URL`."""
    raw = (raw_url or "http://localhost:8080/v1").strip().rstrip("/")
    if raw.endswith("/v1/chat/completions"):
        return raw if "://" in raw else f"https://{raw}"
    return f"{normalize_kaggle_base_url(raw)}/v1/chat/completions"


class KaggleGpuController:
    """Gerencia configuração dinâmica do túnel Kaggle, ligação remota via `kaggle kernels push` e `/shutdown`."""

    def __init__(self, project_root: Optional[Path] = None) -> None:
        self.project_root = project_root or Path(__file__).resolve().parent.parent
        self.kaggle_dir = self.project_root / "kaggle"
        self.session_started_at: Optional[float] = None
        self.last_status: Dict[str, Any] = {
            "active": False,
            "state": "off",
            "kaggle_llm_url": normalize_kaggle_base_url(os.environ.get("KAGGLE_LLM_URL", "http://localhost:8080/v1")),
            "uptime_seconds": 0,
        }

    @property
    def llm_base_url(self) -> str:
        return normalize_kaggle_base_url(os.environ.get("KAGGLE_LLM_URL", "http://localhost:8080/v1"))

    @property
    def llm_completions_url(self) -> str:
        return normalize_llm_completions_url(os.environ.get("KAGGLE_LLM_URL", "http://localhost:8080/v1"))

    @property
    def control_token(self) -> str:
        return os.environ.get("GPU_CONTROL_TOKEN", "").strip()

    @property
    def kaggle_username(self) -> str:
        return os.environ.get("KAGGLE_USERNAME", "").strip()

    @property
    def kaggle_key(self) -> str:
        return os.environ.get("KAGGLE_KEY", "").strip()

    @property
    def kernel_slug(self) -> str:
        default_slug = f"{self.kaggle_username}/chatbot-heretic-kaggle" if self.kaggle_username else ""
        return os.environ.get("KAGGLE_KERNEL_SLUG", default_slug).strip()

    def update_config(
        self,
        *,
        kaggle_llm_url: Optional[str] = None,
        control_token: Optional[str] = None,
        kaggle_username: Optional[str] = None,
        kaggle_key: Optional[str] = None,
        kernel_slug: Optional[str] = None,
    ) -> Dict[str, Any]:
        if kaggle_llm_url is not None and kaggle_llm_url.strip():
            clean = normalize_kaggle_base_url(kaggle_llm_url)
            os.environ["KAGGLE_LLM_URL"] = f"{clean}/v1"
        if control_token is not None:
            os.environ["GPU_CONTROL_TOKEN"] = control_token.strip()
        if kaggle_username is not None:
            os.environ["KAGGLE_USERNAME"] = kaggle_username.strip()
        if kaggle_key is not None:
            os.environ["KAGGLE_KEY"] = kaggle_key.strip()
        if kernel_slug is not None and kernel_slug.strip():
            os.environ["KAGGLE_KERNEL_SLUG"] = kernel_slug.strip()
        return {
            "kaggle_llm_url": self.llm_base_url,
            "completions_url": self.llm_completions_url,
            "has_control_token": bool(self.control_token),
            "has_kaggle_credentials": bool(self.kaggle_username and self.kaggle_key),
        }

    async def check_status(self) -> Dict[str, Any]:
        base = self.llm_base_url
        if httpx is None:
            return {"active": False, "state": "off", "kaggle_llm_url": base, "uptime_seconds": 0}
        try:
            async with httpx.AsyncClient(timeout=4.0) as client:
                r = await client.get(f"{base}/health", params={"passive": 1})
                if r.status_code == 200:
                    data = r.json()
                    if self.session_started_at is None:
                        self.session_started_at = time.monotonic() - int(data.get("uptime_seconds", 0))
                    uptime = int(data.get("uptime_seconds") or (time.monotonic() - self.session_started_at))
                    self.last_status = {
                        "active": True,
                        "state": "active",
                        "kaggle_llm_url": base,
                        "gpu": data.get("gpu", "2x NVIDIA T4 (32 GB VRAM)"),
                        "brain": data.get("brain", "gemma-4-31B-it-uncensored-heretic-v2"),
                        "uptime_seconds": uptime,
                        "idle_seconds": int(data.get("idle_seconds", 0)),
                        "idle_timeout_seconds": int(data.get("idle_timeout_seconds", 600)),
                    }
                    return self.last_status
        except Exception:
            pass
        self.session_started_at = None
        self.last_status = {
            "active": False,
            "state": "off",
            "kaggle_llm_url": base,
            "uptime_seconds": 0,
        }
        return self.last_status

    async def stop_gpu(self, override_token: str = "") -> Dict[str, Any]:
        base = self.llm_base_url
        token = override_token.strip() or self.control_token
        self.session_started_at = None
        if httpx is None:
            return {"ok": False, "detail": "httpx indisponível"}
        try:
            headers = {"X-GPU-Control-Token": token} if token else {}
            async with httpx.AsyncClient(timeout=8.0) as client:
                r = await client.post(
                    f"{base}/shutdown",
                    headers=headers,
                    json={"token": token},
                )
                ok = r.status_code in (200, 202)
                return {
                    "ok": ok,
                    "status_code": r.status_code,
                    "state": "off" if ok else "error",
                    "detail": r.text if not ok else "GPU Kaggle desligada remotamente.",
                }
        except Exception as exc:
            return {"ok": False, "state": "off", "detail": f"Servidor já offline ou inacessível: {exc}"}

    def start_gpu(self) -> Dict[str, Any]:
        if not (self.kaggle_username and self.kaggle_key):
            return {
                "ok": False,
                "needs_manual_start": True,
                "detail": "Configure KAGGLE_USERNAME e KAGGLE_KEY ou abra o notebook no Kaggle e cole a URL Cloudflare.",
            }
        meta_path = self.kaggle_dir / "kernel-metadata.json"
        if not meta_path.is_file():
            return {"ok": False, "detail": f"Metadata não encontrado em {meta_path}"}

        slug = self.kernel_slug or f"{self.kaggle_username}/chatbot-heretic-kaggle"
        meta = json.loads(meta_path.read_text(encoding="utf-8"))
        meta["id"] = slug
        meta_path.write_text(json.dumps(meta, indent=2), encoding="utf-8")

        kaggle_bin = shutil.which("kaggle")
        if not kaggle_bin:
            return {
                "ok": False,
                "needs_cli": True,
                "detail": "CLI `kaggle` não instalada neste ambiente (`pip install kaggle`).",
            }
        env = os.environ.copy()
        env["KAGGLE_USERNAME"] = self.kaggle_username
        env["KAGGLE_KEY"] = self.kaggle_key
        proc = subprocess.run(
            [kaggle_bin, "kernels", "push", "-p", str(self.kaggle_dir), "--accelerator", "NvidiaTeslaT4"],
            env=env,
            capture_output=True,
            text=True,
            timeout=45,
        )
        ok = proc.returncode == 0
        self.session_started_at = time.monotonic() if ok else None
        return {
            "ok": ok,
            "state": "starting" if ok else "error",
            "slug": slug,
            "detail": (proc.stdout or proc.stderr or "").strip(),
        }
