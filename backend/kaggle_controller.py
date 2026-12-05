"""Controlador 100% cloud-first de GPU do Kaggle (sem localhost e sem depender da CLI `kaggle`)."""

from __future__ import annotations

import os
import re
import secrets
import time
from contextlib import suppress
from pathlib import Path
from typing import Any, Dict, Optional, Tuple

try:
    import httpx
except ImportError:  # pragma: no cover
    httpx = None  # type: ignore

_TUNNEL_URL_RE = re.compile(r"(https://[a-z0-9-]+\.trycloudflare\.com)", re.IGNORECASE)
_TUNNEL_TOK_RE = re.compile(r"TUNNEL_READY_TOKEN=([A-Za-z0-9_-]+)")


def normalize_kaggle_base_url(raw_url: str) -> str:
    """Normaliza qualquer URL do Kaggle/Cloudflare/Render/VPS para a raiz sem barra final."""
    url = (raw_url or "").strip().rstrip("/")
    if not url:
        return ""
    if "://" not in url:
        scheme = "http" if url.startswith(("localhost", "127.0.0.1")) else "https"
        url = f"{scheme}://{url}"
    for suffix in ("/v1/chat/completions", "/chat/stream", "/health", "/v1"):
        if url.endswith(suffix):
            url = url[: -len(suffix)].rstrip("/")
    return url


def normalize_llm_completions_url(raw_url: str) -> str:
    """Garante endpoint OpenAI-compatible `/v1/chat/completions` a partir de `KAGGLE_LLM_URL`."""
    raw = (raw_url or "").strip().rstrip("/")
    if not raw:
        return ""
    if raw.endswith("/v1/chat/completions"):
        return raw if "://" in raw else f"https://{raw}"
    base = normalize_kaggle_base_url(raw)
    return f"{base}/v1/chat/completions" if base else ""


class KaggleGpuController:
    """Gerencia configuração dinâmica do túnel Kaggle, boot remoto HTTP e `/shutdown`."""

    def __init__(self, project_root: Optional[Path] = None) -> None:
        self.project_root = project_root or Path(__file__).resolve().parent.parent
        self.kaggle_dir = self.project_root / "kaggle"
        self.session_started_at: Optional[float] = None
        self.boot_stage: str = ""
        self.boot_detail: str = ""
        self.boot_updated_at: float = 0.0
        self.last_status: Dict[str, Any] = {
            "active": False,
            "state": "off",
            "kaggle_llm_url": normalize_kaggle_base_url(os.environ.get("KAGGLE_LLM_URL", "")),
            "uptime_seconds": 0,
        }

    def set_boot_progress(self, stage: str, detail: str = "", control_token: str = "") -> Dict[str, Any]:
        """Registra etapa em andamento do boot interativo/batch no Kaggle."""
        st = (stage or "").strip().upper()
        self.boot_stage = st
        self.boot_detail = (detail or "").strip()
        self.boot_updated_at = time.monotonic() if st else 0.0
        if control_token.strip():
            os.environ["GPU_CONTROL_TOKEN"] = control_token.strip()
        return {"ok": True, "stage": self.boot_stage, "detail": self.boot_detail}

    @property
    def llm_base_url(self) -> str:
        return normalize_kaggle_base_url(os.environ.get("KAGGLE_LLM_URL", ""))

    @property
    def llm_completions_url(self) -> str:
        return normalize_llm_completions_url(os.environ.get("KAGGLE_LLM_URL", ""))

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

    def _split_slug(self) -> Tuple[str, str]:
        slug = self.kernel_slug or f"{self.kaggle_username}/chatbot-heretic-kaggle"
        if "/" in slug:
            owner, name = slug.split("/", 1)
            return owner.strip(), name.strip()
        return self.kaggle_username, slug.strip()

    def update_config(
        self,
        *,
        kaggle_llm_url: Optional[str] = None,
        control_token: Optional[str] = None,
        kaggle_username: Optional[str] = None,
        kaggle_key: Optional[str] = None,
        kernel_slug: Optional[str] = None,
    ) -> Dict[str, Any]:
        if kaggle_llm_url is not None:
            clean = normalize_kaggle_base_url(kaggle_llm_url)
            if clean:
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

    async def discover_tunnel_from_kaggle(self) -> Optional[str]:
        """Consulta a API HTTP do Kaggle e recupera automaticamente `tunnel_info.json` ou URL Cloudflare do log."""
        if httpx is None or not (self.kaggle_username and self.kaggle_key):
            return None
        owner, kslug = self._split_slug()
        if not (owner and kslug):
            return None
        auth = (self.kaggle_username, self.kaggle_key)
        try:
            async with httpx.AsyncClient(timeout=8.0, auth=auth) as client:
                out_resp = await client.post(
                    "https://api.kaggle.com/v1/kernels.KernelsApiService/ListKernelSessionOutput",
                    json={"userName": owner, "kernelSlug": kslug, "pageSize": 20},
                )
                if out_resp.status_code != 200:
                    return None
                payload = out_resp.json()
                for item in payload.get("files") or []:
                    if item.get("fileName") == "tunnel_info.json" and item.get("url"):
                        info_resp = await client.get(str(item["url"]))
                        if info_resp.status_code == 200:
                            info = info_resp.json()
                            t_url = str(info.get("tunnel_url", "")).strip()
                            t_tok = str(info.get("control_token", "")).strip()
                            if t_url.startswith("https://"):
                                self.update_config(kaggle_llm_url=t_url, control_token=t_tok or None)
                                return self.llm_base_url
                log_txt = str(payload.get("log") or "")
                urls = _TUNNEL_URL_RE.findall(log_txt)
                if urls:
                    tok_m = _TUNNEL_TOK_RE.search(log_txt)
                    self.update_config(
                        kaggle_llm_url=urls[-1],
                        control_token=tok_m.group(1) if tok_m else None,
                    )
                    return self.llm_base_url
        except Exception:
            pass
        return None

    async def ensure_tunnel_url(self) -> str:
        base = self.llm_base_url
        if base:
            return base
        discovered = await self.discover_tunnel_from_kaggle()
        return discovered or ""

    async def get_kaggle_session_state(self) -> Optional[str]:
        """Consulta o estado atual do notebook no Kaggle (`QUEUED`, `RUNNING`, `COMPLETE`, `ERROR`)."""
        if httpx is None or not (self.kaggle_username and self.kaggle_key):
            return None
        owner, kslug = self._split_slug()
        if not (owner and kslug):
            return None
        try:
            async with httpx.AsyncClient(timeout=6.0, auth=(self.kaggle_username, self.kaggle_key)) as client:
                resp = await client.post(
                    "https://api.kaggle.com/v1/kernels.KernelsApiService/GetKernelSessionStatus",
                    json={"userName": owner, "kernelSlug": kslug},
                )
                if resp.status_code != 200:
                    return None
                data = resp.json()
                raw_status = str(data.get("status") or "").strip().upper()
                if not raw_status:
                    return "QUEUED"
                return raw_status.replace("KERNELWORKERSTATUS.", "")
        except Exception:
            return None

    async def check_status(self) -> Dict[str, Any]:
        base = self.llm_base_url
        if not base and self.kaggle_username and self.kaggle_key:
            base = (await self.discover_tunnel_from_kaggle()) or ""
        if base and httpx is not None:
            try:
                async with httpx.AsyncClient(timeout=4.0) as client:
                    r = await client.get(f"{base}/health", params={"passive": 1})
                    if r.status_code == 200:
                        data = r.json()
                        if self.session_started_at is None:
                            self.session_started_at = time.monotonic() - int(data.get("uptime_seconds", 0))
                        self.boot_stage = ""
                        self.boot_detail = ""
                        uptime = int(data.get("uptime_seconds") or (time.monotonic() - self.session_started_at))
                        self.last_status = {
                            "active": True,
                            "state": "active",
                            "kaggle_session_state": "ACTIVE",
                            "kaggle_llm_url": base,
                            "gpu": data.get("gpu", "2x NVIDIA T4 (32 GB VRAM)"),
                            "brain": data.get("brain", "gemma-4-31B-it-uncensored-heretic-v2"),
                            "ear": data.get("ear", "Qwen/Qwen3-ASR-1.7B"),
                            "mouth": data.get("mouth", "Qwen/Qwen3-TTS-12Hz-1.7B-Base"),
                            "uptime_seconds": uptime,
                            "idle_seconds": int(data.get("idle_seconds", 0)),
                            "idle_timeout_seconds": int(data.get("idle_timeout_seconds", 600)),
                            "reason": "GPU Kaggle T4 x2 ativa e respondendo normalmente.",
                        }
                        return self.last_status
            except Exception:
                pass
        session_state = await self.get_kaggle_session_state()
        fresh_boot = self.boot_stage and (time.monotonic() - self.boot_updated_at) < 720.0
        if fresh_boot and self.boot_stage == "RUNNING":
            session_state = "RUNNING"
            reason = self.boot_detail or (
                "Notebook Kaggle em execução carregando Gemma 4 + Qwen3 e abrindo túnel Cloudflare (status: RUNNING)."
            )
        elif fresh_boot and self.boot_stage == "ERROR" and session_state != "QUEUED":
            session_state = "ERROR"
            reason = self.boot_detail or "Sessão Kaggle terminou com erro no último boot (status: ERROR)."
        elif fresh_boot and self.boot_stage == "ERROR":
            reason = f"Boot interativo no Kaggle falhou: {self.boot_detail} (há também uma execução em fila: QUEUED)."
        elif session_state == "QUEUED":
            reason = "GPU Kaggle na fila aguardando 2x T4 disponíveis (status: QUEUED)."
        elif session_state == "RUNNING":
            reason = "Notebook Kaggle em execução carregando Gemma 4 + Qwen3 e abrindo túnel Cloudflare (status: RUNNING)."
        elif session_state == "ERROR":
            reason = "Sessão Kaggle terminou com erro no último boot (status: ERROR). Toque em 'Ligar GPU' novamente."
        elif not (self.kaggle_username and self.kaggle_key) and not base:
            reason = "Credenciais KAGGLE_USERNAME/KAGGLE_KEY e URL do túnel ainda não configuradas neste proxy."
        else:
            reason = "GPU Kaggle desligada ou o túnel trycloudflare anterior expirou. Toque em 'Ligar GPU'."
        self.session_started_at = None
        self.last_status = {
            "active": False,
            "state": "off",
            "kaggle_llm_url": base,
            "kaggle_session_state": session_state or "",
            "boot_stage": self.boot_stage,
            "boot_detail": self.boot_detail,
            "reason": reason,
            "uptime_seconds": 0,
        }
        return self.last_status

    async def stop_gpu(self, override_token: str = "") -> Dict[str, Any]:
        base = self.llm_base_url
        token = override_token.strip() or self.control_token
        self.session_started_at = None
        if not base or httpx is None:
            return {"ok": True, "state": "off", "detail": "GPU já estava desligada."}
        try:
            headers = {"X-GPU-Control-Token": token} if token else {}
            async with httpx.AsyncClient(timeout=8.0) as client:
                r = await client.post(
                    f"{base}/shutdown",
                    headers=headers,
                    json={"token": token},
                )
                ok = r.status_code in (200, 202)
                if ok:
                    os.environ.pop("KAGGLE_LLM_URL", None)
                return {
                    "ok": ok,
                    "status_code": r.status_code,
                    "state": "off" if ok else "error",
                    "detail": r.text if not ok else "GPU Kaggle desligada remotamente.",
                }
        except Exception as exc:
            return {"ok": False, "state": "off", "detail": f"Servidor já offline ou inacessível: {exc}"}

    def start_gpu(self, render_url: str = "") -> Dict[str, Any]:
        """Dispara notebook Kaggle 2x T4 diretamente via API HTTPS (zero dependência de CLI local)."""
        if not (self.kaggle_username and self.kaggle_key):
            return {
                "ok": False,
                "needs_manual_start": True,
                "detail": "Configure KAGGLE_USERNAME e KAGGLE_KEY ou cole a URL Cloudflare.",
            }
        if httpx is None:
            return {"ok": False, "detail": "httpx indisponível"}

        slug = self.kernel_slug or f"{self.kaggle_username}/chatbot-heretic-kaggle"
        owner, kslug = self._split_slug()
        token = self.control_token or secrets.token_urlsafe(18)
        os.environ["GPU_CONTROL_TOKEN"] = token
        effective_render = (render_url or os.environ.get("RENDER_URL", "")).strip().rstrip("/")
        if effective_render.startswith(("http://localhost", "http://127.0.0.1", "http://testserver")):
            effective_render = ""

        script_lines = [
            "import os, time, urllib.request",
            f"os.environ['GPU_CONTROL_TOKEN'] = {token!r}",
            "os.environ['KAGGLE_IDLE_MINUTES'] = '10'",
        ]
        if effective_render:
            script_lines.append(f"os.environ['RENDER_URL'] = {effective_render!r}")
        script_lines.extend([
            "urllib.request.urlretrieve("
            "f'https://raw.githubusercontent.com/jonataskettle19-glitch/Chatbot/main/kaggle_heretic_server.py?t={int(time.time())}', "
            "'kaggle_heretic_server.py')",
            "exec(open('kaggle_heretic_server.py').read(), {'__name__': '__main__', '__file__': 'kaggle_heretic_server.py'})",
        ])
        script_text = "\n".join(script_lines) + "\n"

        payload = {
            "slug": slug,
            "newTitle": kslug or "chatbot-heretic-kaggle",
            "text": script_text,
            "language": "python",
            "kernelType": "script",
            "isPrivate": True,
            "enableGpu": True,
            "enableInternet": True,
            "machineShape": "NvidiaTeslaT4",
        }
        try:
            resp = httpx.post(
                "https://www.kaggle.com/api/v1/kernels/push",
                auth=(self.kaggle_username, self.kaggle_key),
                json=payload,
                timeout=30.0,
            )
            data: Dict[str, Any] = {}
            with suppress(Exception):
                data = resp.json() if resp.content else {}
            kaggle_err = str(data.get("error") or data.get("errorNullable") or "").strip()
            has_err = bool(data.get("hasError")) or bool(kaggle_err)
            ok = (200 <= resp.status_code < 300) and not has_err
            self.session_started_at = time.monotonic() if ok else None
            if not ok:
                if "Maximum batch GPU session count" in kaggle_err:
                    detail = (
                        "Kaggle bloqueou novo início: limite de 2 sessões GPU na fila/ativas atingido "
                        "(Maximum batch GPU session count of 2 reached). Motivo: abra "
                        f"https://www.kaggle.com/code/{owner}/{kslug} -> 'Active Events' (canto inferior esquerdo) "
                        "e cancele as sessões antigas presas na fila."
                    )
                elif kaggle_err:
                    detail = f"Kaggle recusou a sessão: {kaggle_err}"
                else:
                    detail = f"Kaggle HTTP {resp.status_code}: {resp.text[:300]}"
            else:
                detail = f"Sessão GPU T4 x2 iniciada no Kaggle ({owner}/{kslug})."
            return {
                "ok": ok,
                "state": "starting" if ok else "error",
                "slug": f"{owner}/{kslug}",
                "render_url": effective_render,
                "detail": detail,
            }
        except Exception as exc:
            return {"ok": False, "state": "error", "slug": slug, "detail": f"Erro ao chamar API Kaggle: {exc}"}
