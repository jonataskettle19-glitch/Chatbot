"""Robô de toque headless Chromium (Playwright) para validar o PWA Render + Voice Loop sem bugs."""

from __future__ import annotations

import asyncio
import json
import os
import sys
import threading
import time
import urllib.request
from pathlib import Path

import uvicorn
from fastapi import FastAPI, Request, WebSocket
from fastapi.responses import JSONResponse, StreamingResponse
from playwright.sync_api import sync_playwright

ROOT = Path(__file__).resolve().parent.parent
BACKEND_DIR = ROOT / "backend"
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

from kaggle_controller import KaggleGpuController  # noqa: E402
from render_proxy import create_render_app  # noqa: E402
from supabase_store import SupabaseStore  # noqa: E402


def _create_fake_kaggle_server() -> FastAPI:
    upstream = FastAPI()

    @upstream.get("/health")
    async def health(passive: int = 0):
        return {"status": "ok", "uptime_seconds": 42, "provider": "kaggle-2x-t4"}

    @upstream.post("/chat/stream")
    async def chat_stream(request: Request):
        body = await request.json()
        thinking = bool(body.get("thinking", False))

        async def _sse():
            if thinking:
                yield 'data: {"type":"thinking","delta":"Raciocínio validado pelo robô."}\n\n'
            yield 'data: {"type":"content","delta":"Resposta completa da nuvem sem bugs!"}\n\n'
            yield 'data: {"type":"done"}\n\n'

        return StreamingResponse(_sse(), media_type="text/event-stream")

    @upstream.websocket("/ws/voice-loop")
    async def ws_voice(ws: WebSocket):
        await ws.accept()
        try:
            while True:
                raw = await ws.receive_text()
                msg = json.loads(raw)
                if msg.get("type") == "start":
                    await ws.send_text(json.dumps({"type": "ready"}))
                elif msg.get("type") == "stop":
                    await ws.send_text(json.dumps({"type": "live_stopped"}))
                    break
        except Exception:
            pass

    return upstream


def _start_uvicorn(app: FastAPI, port: int) -> uvicorn.Server:
    cfg = uvicorn.Config(app, host="127.0.0.1", port=port, log_level="error")
    srv = uvicorn.Server(cfg)
    t = threading.Thread(target=srv.run, daemon=True)
    t.start()
    deadline = time.monotonic() + 10.0
    while time.monotonic() < deadline:
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=1.0) as r:
                if r.status == 200:
                    return srv
        except Exception:
            time.sleep(0.1)
    raise RuntimeError(f"Servidor de teste não subiu na porta {port}")


def run_pwa_touch_robot() -> None:
    os.environ["KAGGLE_LLM_URL"] = "http://127.0.0.1:18911"
    upstream_srv = _start_uvicorn(_create_fake_kaggle_server(), 18911)
    ctrl = KaggleGpuController(project_root=ROOT)
    ctrl.update_config(kaggle_llm_url="http://127.0.0.1:18911")
    proxy_app = create_render_app(controller=ctrl, store=SupabaseStore(supabase_url="", supabase_key=""))
    proxy_srv = _start_uvicorn(proxy_app, 18912)

    errors: list[str] = []
    try:
        with sync_playwright() as p:
            browser = None
            launch_args = [
                "--use-fake-ui-for-media-stream",
                "--use-fake-device-for-media-stream",
            ]
            for ch in (None, "chrome", "msedge"):
                try:
                    kw = {"headless": True, "args": launch_args}
                    if ch:
                        kw["channel"] = ch
                    browser = p.chromium.launch(**kw)
                    break
                except Exception:
                    continue
            if browser is None:
                raise RuntimeError("Nenhum navegador Chromium/Chrome/Edge disponível para Playwright.")
            page = browser.new_page()
            page.on("pageerror", lambda exc: errors.append(f"pageerror: {exc}"))
            page.on("console", lambda msg: errors.append(f"console.{msg.type}: {msg.text}") if msg.type == "error" else None)

            page.goto("http://127.0.0.1:18912/", wait_until="domcontentloaded")
            page.wait_for_selector("#mode-btn")

            # 1. Alterna Rápido -> Pensar
            page.click("#mode-btn")
            assert page.inner_text("#mode-label").strip() == "Pensar"

            # 2. Abre Drawer e escolhe voz Lucas (Masc)
            page.click("#menu-btn")
            page.click("#voice-male")
            assert "active" in (page.get_attribute("#voice-male", "class") or "")
            page.click("#close-drawer")

            # 3. Envia um prompt real pelo PWA e valida resposta + cadeia de pensamento
            page.fill("#prompt-input", "Teste do robô na nuvem")
            page.click("#send-btn")
            page.wait_for_selector(".msg.assistant >> text=Resposta completa da nuvem sem bugs!", timeout=8000)
            page.click(".thinking-box summary")
            assert "Raciocínio validado pelo robô." in page.inner_text(".thinking-box pre")

            # 4. Ativa modo mãos-livres (#mic-btn) e encerra no botão quadrado (#stop-loop-btn)
            page.click("#mic-btn")
            page.wait_for_selector("#stop-loop-btn:not(.hidden)", timeout=8000)
            page.click("#stop-loop-btn")
            page.wait_for_selector("#stop-loop-btn.hidden", state="hidden", timeout=4000)

            browser.close()
    finally:
        proxy_srv.should_exit = True
        upstream_srv.should_exit = True
        os.environ.pop("KAGGLE_LLM_URL", None)

    assert not errors, f"Erros detectados no PWA pelo robô Playwright: {errors}"
    print("[ROBOT] PWA Playwright Touch Robot: 100% PASSED (zero erros).", flush=True)


if __name__ == "__main__":
    run_pwa_touch_robot()
