"""Robô de toque headless Chromium (Playwright) para validar o PWA v5.0 limpo sem bugs."""

from __future__ import annotations

import os
import sys
import threading
import time
import urllib.request
from pathlib import Path
from typing import Any, AsyncIterator, Dict

import uvicorn
from playwright.sync_api import sync_playwright

ROOT = Path(__file__).resolve().parent.parent
BACKEND_DIR = ROOT / "backend"
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

import render_proxy  # noqa: E402
from supabase_store import SupabaseStore  # noqa: E402


def _start_uvicorn(app: Any, port: int) -> uvicorn.Server:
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
    raise RuntimeError(f"Servidor não subiu na porta {port}")


def run_pwa_touch_robot() -> None:
    os.environ["LLM_PROVIDER"] = "nanogpt"
    os.environ["NANOGPT_API_KEY"] = "sk-nano-pwa-robot"

    orig_stream = render_proxy.stream_instant_pool_chat

    async def _fake_stream(cfg: Any, body: Dict[str, Any], *, voice_mode: bool = False) -> AsyncIterator[Dict[str, Any]]:
        if body.get("thinking"):
            yield {"type": "thinking", "delta": "Raciocínio validado pelo robô v5."}
        yield {"type": "content", "delta": "Resposta limpa do Chatbot v5 sem bugs!"}
        yield {"type": "done"}

    render_proxy.stream_instant_pool_chat = _fake_stream
    proxy_app = render_proxy.create_render_app(store=SupabaseStore(supabase_url="", supabase_key=""))
    proxy_srv = _start_uvicorn(proxy_app, 18915)

    errors: list[str] = []
    try:
        with sync_playwright() as p:
            browser = None
            launch_args = ["--use-fake-ui-for-media-stream", "--use-fake-device-for-media-stream"]
            for ch in (None, "chrome", "msedge"):
                try:
                    kw: Dict[str, Any] = {"headless": True, "args": launch_args}
                    if ch:
                        kw["channel"] = ch
                    browser = p.chromium.launch(**kw)
                    break
                except Exception:
                    continue
            if browser is None:
                raise RuntimeError("Nenhum navegador Chromium disponível.")
            page = browser.new_page()
            page.on("pageerror", lambda exc: errors.append(f"pageerror: {exc}"))
            page.on("console", lambda msg: errors.append(f"console.{msg.type}: {msg.text}") if msg.type == "error" else None)

            page.goto("http://127.0.0.1:18915/", wait_until="domcontentloaded")
            page.wait_for_selector("#mode-btn")

            # Confirma zero lixo legado Kaggle/FSRS na interface
            body_txt = page.inner_text("body")
            assert "KAGGLE" not in body_txt.upper()
            assert "FSRS" not in body_txt.upper()

            page.click("#mode-btn")
            assert page.inner_text("#mode-label").strip() == "Pensar"

            page.click("#menu-btn")
            page.click("#voice-male")
            assert "active" in (page.get_attribute("#voice-male", "class") or "")
            page.click("#close-drawer")

            page.fill("#prompt-input", "Teste limpo v5")
            page.click("#send-btn")
            page.wait_for_selector(".msg.assistant >> text=Resposta limpa do Chatbot v5 sem bugs!", timeout=8000)
            page.click(".thinking-box summary")
            assert "Raciocínio validado pelo robô v5." in page.inner_text(".thinking-box pre")

            page.click("#mic-btn")
            page.wait_for_selector("#stop-loop-btn:not(.hidden)", timeout=8000)
            page.click("#stop-loop-btn")
            page.wait_for_selector("#stop-loop-btn.hidden", state="hidden", timeout=4000)

            browser.close()
    finally:
        proxy_srv.should_exit = True
        render_proxy.stream_instant_pool_chat = orig_stream

    assert not errors, f"Erros no PWA v5: {errors}"
    print("[ROBOT] PWA v5 Playwright Touch Robot: 100% PASSED (zero erros).", flush=True)


if __name__ == "__main__":
    run_pwa_touch_robot()
