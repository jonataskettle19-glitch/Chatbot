"""Testes do backend limpo Chatbot v5.0 (NanoGPT 31B + 26B-A4B + gpt-4o-mini-tts + Whisper + Custom System Prompt)."""

from __future__ import annotations

import base64
import json
import struct
import sys
from pathlib import Path
from typing import Any, AsyncIterator, Dict

import pytest
from fastapi.testclient import TestClient

ROOT = Path(__file__).resolve().parent.parent
BACKEND_DIR = ROOT / "backend"
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

import instant_pool  # noqa: E402
import render_proxy  # noqa: E402
from supabase_store import SupabaseStore  # noqa: E402


def test_custom_system_prompt_overrides_default_100_percent() -> None:
    msgs = instant_pool.build_openai_messages({
        "system_prompt": "MEU PROMPT PURO 100%",
        "messages": [{"role": "user", "content": "oi"}],
    })
    assert msgs[0] == {"role": "system", "content": "MEU PROMPT PURO 100%"}
    assert "Gemma" not in msgs[0]["content"]
    assert "FSRS" not in msgs[0]["content"]


def test_adaptive_voice_instructions_emotions() -> None:
    assert "empático" in instant_pool.build_adaptive_voice_instructions("Calma, eu entendo você, foi difícil.")
    assert "entusiasmado" in instant_pool.build_adaptive_voice_instructions("Ficou incrível, parabéns!")
    assert "perguntas" in instant_pool.build_adaptive_voice_instructions("O que você achou?")


def test_chat_transcribe_synthesize_routes(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("LLM_PROVIDER", "nanogpt")
    monkeypatch.setenv("NANOGPT_API_KEY", "sk-nano-test")

    captured_body: Dict[str, Any] = {}

    async def _fake_stream(
        cfg: instant_pool.PoolConfig, body: Dict[str, Any], *, voice_mode: bool = False
    ) -> AsyncIterator[Dict[str, Any]]:
        captured_body.update(body)
        assert cfg.model == "Gemma-4-31B-Gembrain-uncensored-heretic"
        yield {"type": "thinking", "delta": "Analisando..."}
        yield {"type": "content", "delta": "Resposta limpa e sem censura."}
        yield {"type": "done"}

    async def _fake_tts(
        cfg: instant_pool.PoolConfig, text: str, *, voice: str = "fem", instructions: str = ""
    ) -> bytes:
        assert cfg.provider == "nanogpt"
        return b"\x01\x00" * 240

    async def _fake_stt(
        cfg: instant_pool.PoolConfig, pcm: bytes, *, sample_rate: int = 16_000, language: str = "pt", raise_on_error: bool = False
    ) -> str:
        assert len(pcm) >= 1600
        return "pergunta ditada na nuvem"

    monkeypatch.setattr(render_proxy, "stream_instant_pool_chat", _fake_stream)
    monkeypatch.setattr(render_proxy, "synthesize_instant_pool_pcm24k", _fake_tts)
    monkeypatch.setattr(render_proxy, "transcribe_instant_pool_pcm16", _fake_stt)

    app = render_proxy.create_render_app(store=SupabaseStore(supabase_url="", supabase_key=""))
    client = TestClient(app)

    h = client.get("/health")
    assert h.status_code == 200
    assert h.json()["version"] == "5.9.0"
    assert h.json()["web_research"] is True
    assert h.json()["streaming_tts"] is True
    assert h.json()["background_runs"] is True
    assert h.json()["active"] is True
    pool_pub = h.json()["instant_pool"]
    assert pool_pub["fast_model"] == "gemma-4-26b-a4b-it-chimeraxheretic"
    assert pool_pub["thinking_model"] == "Gemma-4-31B-Gembrain-uncensored-heretic"
    assert pool_pub["live_model"] == "gemma-4-26b-a4b-it-chimeraxheretic"
    assert pool_pub["stt_model"] == "gpt-4o-mini-transcribe"
    assert "sk-nano-test" not in h.text

    chat = client.post(
        "/chat/stream",
        json={
            "messages": [{"role": "user", "content": "oi"}],
            "thinking": True,
            "system_prompt": "Responda como Feynman.",
        },
    )
    assert chat.status_code == 200
    assert "Resposta limpa e sem censura." in chat.text
    assert captured_body.get("system_prompt") == "Responda como Feynman."

    stt = client.post(
        "/transcribe",
        json={"audio_b64": base64.b64encode(b"\x02\x00" * 1600).decode(), "sample_rate": 16000},
    )
    assert stt.status_code == 200
    assert stt.json()["text"] == "pergunta ditada na nuvem"

    tts = client.post("/synthesize", json={"text": "Olá!", "voice": "fem"})
    assert tts.status_code == 200
    assert len(tts.content) == 480


def test_ws_live_and_voice_loop_full_protocol(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("LLM_PROVIDER", "nanogpt")
    monkeypatch.setenv("NANOGPT_API_KEY", "sk-nano-test")

    async def _fake_stream(
        cfg: instant_pool.PoolConfig, body: Dict[str, Any], *, voice_mode: bool = False
    ) -> AsyncIterator[Dict[str, Any]]:
        assert cfg.model == "gemma-4-26b-a4b-it-chimeraxheretic"
        yield {"type": "content", "delta": "Modo ao vivo operando com voz expressiva!"}
        yield {"type": "done"}

    async def _fake_tts(
        cfg: instant_pool.PoolConfig, text: str, *, voice: str = "fem", instructions: str = ""
    ) -> bytes:
        return b"\x02\x00" * 240

    async def _fake_stt(
        cfg: instant_pool.PoolConfig, pcm: bytes, *, sample_rate: int = 16_000, language: str = "pt", raise_on_error: bool = False
    ) -> str:
        return "o que você vê aqui?"

    monkeypatch.setattr(render_proxy, "stream_instant_pool_chat", _fake_stream)
    monkeypatch.setattr(render_proxy, "synthesize_instant_pool_pcm24k", _fake_tts)
    monkeypatch.setattr(render_proxy, "transcribe_instant_pool_pcm16", _fake_stt)

    app = render_proxy.create_render_app(store=SupabaseStore(supabase_url="", supabase_key=""))
    client = TestClient(app)

    with client.websocket_connect("/ws/live") as ws:
        ws.send_text(json.dumps({"type": "auth"}))
        ready = json.loads(ws.receive_text())
        assert ready["type"] == "ready"
        assert ready["brain"] == "gemma-4-26b-a4b-it-chimeraxheretic"
        assert ready["mouth"] == "gpt-4o-mini-tts-expressive"

        ws.send_text(json.dumps({"type": "start_live", "voice": "fem"}))
        assert json.loads(ws.receive_text())["type"] == "live_started"

        pcm = struct.pack("<3200h", *([2500] * 3200))
        ws.send_text(json.dumps({"type": "audio_utterance", "audio_b64": base64.b64encode(pcm).decode(), "sample_rate": 16000}))

        seen = []
        for _ in range(15):
            ev = json.loads(ws.receive_text())
            seen.append(ev["type"])
            if ev["type"] == "turn_complete":
                assert ev["user_text"] == "o que você vê aqui?"
                break

        assert "user_subtitle" in seen
        assert "model_subtitle" in seen
        assert "audio_chunk" in seen
        assert "turn_complete" in seen

        ws.send_text(json.dumps({"type": "stop"}))
        assert json.loads(ws.receive_text())["type"] == "live_stopped"


def test_web_research_distillation_and_sse_integration(monkeypatch: pytest.MonkeyPatch) -> None:
    import web_research

    # 1. Destilação remove muletas de voz e preserva termos-chave
    q, lang = web_research.distill_search_query(
        "Mano, pesquisa na internet pra mim quais são os critérios do Matter of Dhanasar EB-2 NIW 2026, entendeu?"
    )
    assert lang == "pt"
    assert "Matter" in q and "Dhanasar" in q and "EB-2" in q and "NIW" in q
    assert "mano" not in q.lower() and "entendeu" not in q.lower()

    # 2. Gatilho auto só dispara quando pedido explicitamente
    assert web_research.should_trigger_web_search(True, "oi") is True
    assert web_research.should_trigger_web_search(False, "pesquisa na internet dolar") is False
    assert web_research.should_trigger_web_search("auto", "oi tudo bem") is False
    assert web_research.should_trigger_web_search("auto", "pesquisa na internet criterios EB-2 NIW") is True

    # 3. Contexto web nunca altera ou polui o system_prompt customizado do usuário
    msgs = instant_pool.build_openai_messages({
        "system_prompt": "MEU PROMPT PURO 100%",
        "web_context": "[PESQUISA WEB AO VIVO]\n[1] Guia EB-2 NIW",
        "messages": [{"role": "user", "content": "Quais os 3 prongs?"}],
    })
    assert msgs[0] == {"role": "system", "content": "MEU PROMPT PURO 100%"}
    assert "[PESQUISA WEB AO VIVO]" in msgs[-1]["content"]
    assert "Quais os 3 prongs?" in msgs[-1]["content"]

    # 4. SSE /chat/stream emite status + sources e injeta web_context mantendo system_prompt puro
    monkeypatch.setenv("LLM_PROVIDER", "nanogpt")
    monkeypatch.setenv("NANOGPT_API_KEY", "sk-nano-test")
    captured: Dict[str, Any] = {}

    async def _fake_research(
        raw_prompt: str,
        *,
        max_results: int = 12,
        read_pages: int = 7,
        history: Any = None,
        planner_fn: Any = None,
        on_progress: Any = None,
    ) -> web_research.WebResearchResult:
        return web_research.WebResearchResult(
            query="EB-2 NIW Matter Dhanasar",
            lang="pt",
            elapsed_ms=420,
            intent="Requisitos oficiais do visto EB-2 NIW",
            sources=[
                web_research.WebSource(
                    title="Matter of Dhanasar — USCIS Policy Manual",
                    url="https://www.uscis.gov/policy-manual",
                    domain="uscis.gov",
                    snippet="Three prongs: substantial merit, well positioned, balance of factors.",
                    excerpt="Under Matter of Dhanasar, petitioners must satisfy three prongs.",
                    status="read",
                    official=True,
                )
            ],
        )

    async def _fake_stream(
        cfg: instant_pool.PoolConfig, body: Dict[str, Any], *, voice_mode: bool = False
    ) -> AsyncIterator[Dict[str, Any]]:
        captured.update(body)
        yield {"type": "content", "delta": "Os 3 prongs segundo [1] são mérito substancial, bem posicionado e interesse nacional."}
        yield {"type": "done"}

    monkeypatch.setattr(render_proxy, "run_web_research", _fake_research)
    monkeypatch.setattr(render_proxy, "stream_instant_pool_chat", _fake_stream)

    app = render_proxy.create_render_app(store=SupabaseStore(supabase_url="", supabase_key=""))
    client = TestClient(app)

    sres = client.get("/search", params={"q": "Matter of Dhanasar EB-2 NIW"})
    assert sres.status_code == 200
    assert len(sres.json()["sources"]) == 1
    assert sres.json()["sources"][0]["domain"] == "uscis.gov"

    resp = client.post(
        "/chat/stream",
        json={
            "messages": [{"role": "user", "content": "Explique Matter of Dhanasar"}],
            "web_search": True,
            "system_prompt": "PROMPT PURO",
        },
    )
    assert resp.status_code == 200
    assert '"type": "status"' in resp.text
    assert '"type": "sources"' in resp.text
    assert "uscis.gov" in resp.text
    assert captured.get("system_prompt") == "PROMPT PURO"
    assert "Matter of Dhanasar" in str(captured.get("web_context") or "")


def test_detached_background_run_resume_and_web_spam_filter(monkeypatch: pytest.MonkeyPatch) -> None:
    import asyncio
    import web_research

    # 1. Filtro de relevância descarta lixo tipo H-E-B numa busca sobre NVIDIA (mesmo com erro de digitação)
    q, lang = web_research.distill_search_query(
        "faça uma busca na web sobre as notícias do fundadodoe da nvidia"
    )
    assert lang == "pt"
    assert "faça" not in q.lower()
    assert "nvidia" in q.lower()
    assert web_research._broaden_query(q).lower() == "nvidia"

    q_terms = q.split()
    anchors = web_research._extract_anchor_terms(q)
    spam = web_research.WebSource(
        title="Tower Point Market H-E-B | College Station",
        url="https://www.heb.com/heb-store/US/tx/college-station",
        domain="heb.com",
        snippet="Grocery store hours in Texas.",
    )
    good = web_research.WebSource(
        title="Jensen Huang, fundador da NVIDIA, anuncia novos chips Rubin",
        url="https://techcrunch.com/nvidia-jensen-huang-rubin",
        domain="techcrunch.com",
        snippet="CEO da NVIDIA falou sobre IA.",
    )
    assert web_research._is_source_relevant(spam, q_terms, anchors) is False
    assert web_research._is_source_relevant(good, q_terms, anchors) is True

    # 2. Execução desacoplada continua após saída do cliente e retoma exatamente do seq perdido
    monkeypatch.setenv("LLM_PROVIDER", "nanogpt")
    monkeypatch.setenv("NANOGPT_API_KEY", "sk-nano-test")

    async def _slow_stream(
        cfg: instant_pool.PoolConfig, body: Dict[str, Any], *, voice_mode: bool = False
    ) -> AsyncIterator[Dict[str, Any]]:
        assert cfg.model == "Gemma-4-31B-Gembrain-uncensored-heretic"
        yield {"type": "thinking", "delta": "Pensamento interno 31B."}
        await asyncio.sleep(0.02)
        yield {"type": "content", "delta": "Parte 1 "}
        await asyncio.sleep(0.02)
        yield {"type": "content", "delta": "Parte 2 completa em segundo plano."}
        yield {"type": "done"}

    monkeypatch.setattr(render_proxy, "stream_instant_pool_chat", _slow_stream)
    app = render_proxy.create_render_app(store=SupabaseStore(supabase_url="", supabase_key=""))
    client = TestClient(app)

    rid = "r-test-bg-001"
    r1 = client.post(
        "/chat/stream",
        json={"run_id": rid, "messages": [{"role": "user", "content": "teste bg"}], "thinking": True},
    )
    assert r1.status_code == 200
    assert r1.headers.get("x-chat-run-id") == rid
    assert '"type": "run"' in r1.text
    assert "Parte 2 completa em segundo plano." in r1.text

    # Reconexão com after=2 entrega apenas os eventos perdidos (Parte 2 + done), sem duplicar!
    r_resume = client.get(f"/chat/runs/{rid}/stream", params={"after": 2})
    assert r_resume.status_code == 200
    assert "Parte 1 " not in r_resume.text
    assert "Parte 2 completa em segundo plano." in r_resume.text
    assert '"type": "done"' in r_resume.text

    # Snapshot JSON devolve o estado consolidado para recuperação instantânea
    snap = client.get(f"/chat/runs/{rid}")
    assert snap.status_code == 200
    data = snap.json()
    assert data["done"] is True
    assert data["thinking"] == "Pensamento interno 31B."
    assert data["content"] == "Parte 1 Parte 2 completa em segundo plano."

    # Cancelamento responde ok mesmo em run já finalizado
    canc = client.post(f"/chat/runs/{rid}/cancel")
    assert canc.status_code == 200
    assert canc.json()["ok"] is True

    # 3. Follow-up curto ("e ai cade a respota") herda o assunto real do histórico (nunca busca "respota")
    q_ctx, _ = web_research.resolve_contextual_query(
        "e ai cade a respota",
        history=[{"role": "user", "content": "últimas notícias de jansen huang"}],
    )
    assert "huang" in q_ctx.lower()
    assert "respota" not in q_ctx.lower()


def test_dual_model_routing_and_semantic_antispam(monkeypatch: pytest.MonkeyPatch) -> None:
    import asyncio
    import web_research

    # 1. Roteamento estrito: Rápido -> 26B-A4B Heretic | Pensar -> 31B Heretic | Ao Vivo -> 26B-A4B Heretic
    monkeypatch.setenv("LLM_PROVIDER", "nanogpt")
    monkeypatch.setenv("NANOGPT_API_KEY", "sk-nano-test")
    cfg = instant_pool.InstantPoolManager().resolve()
    assert cfg.effective_fast_model == "gemma-4-26b-a4b-it-chimeraxheretic"
    assert cfg.model == "Gemma-4-31B-Gembrain-uncensored-heretic"
    assert cfg.effective_live_model == "gemma-4-26b-a4b-it-chimeraxheretic"
    assert cfg.effective_stt_model == "gpt-4o-mini-transcribe"

    seen_models: list[str] = []

    class _FakeResp:
        status_code = 200

        async def __aenter__(self) -> "_FakeResp":
            return self

        async def __aexit__(self, *args: Any) -> None:
            return None

        async def aiter_lines(self) -> AsyncIterator[str]:
            yield 'data: {"choices":[{"delta":{"content":"ok"}}]}'
            yield "data: [DONE]"

    class _FakeClient:
        def stream(self, method: str, url: str, headers: Any = None, json: Any = None) -> _FakeResp:
            seen_models.append(str((json or {}).get("model") or ""))
            return _FakeResp()

    monkeypatch.setattr(instant_pool, "_get_shared_http_client", lambda: _FakeClient())

    async def _check_routing() -> None:
        async for _ in instant_pool.stream_instant_pool_chat(
            cfg, {"messages": [{"role": "user", "content": "oi"}], "thinking": False}, voice_mode=False
        ):
            pass
        async for _ in instant_pool.stream_instant_pool_chat(
            cfg, {"messages": [{"role": "user", "content": "oi"}], "thinking": True}, voice_mode=False
        ):
            pass
        async for _ in instant_pool.stream_instant_pool_chat(
            cfg, {"messages": [{"role": "user", "content": "oi"}], "thinking": False}, voice_mode=True
        ):
            pass

    asyncio.run(_check_routing())
    assert seen_models == [
        "gemma-4-26b-a4b-it-chimeraxheretic",
        "Gemma-4-31B-Gembrain-uncensored-heretic",
        "gemma-4-26b-a4b-it-chimeraxheretic",
    ]

    # 2. Vistv2NW / habilidades W's corrige para EB-2 NIW e rejeita 100% lixo tipo Copa do Mundo!
    norm = web_research.normalize_prompt_typos("pesquise sobre o Vistv2NW habilidades W's")
    assert "EB-2 NIW" in norm
    soccer_noise = web_research.WebSource(
        title="Copa do Mundo 2026: tabela de jogos de futebol",
        url="https://esporte.exemplo.com/copa-do-mundo",
        domain="esporte.exemplo.com",
        snippet="Seleção brasileira na Copa do Mundo da FIFA.",
    )
    uscis_official = web_research.WebSource(
        title="Chapter 5 - Advanced Degree or Exceptional Ability (EB-2 NIW)",
        url="https://www.uscis.gov/policy-manual/volume-6-part-f-chapter-5",
        domain="uscis.gov",
        snippet="National Interest Waiver Matter of Dhanasar criteria.",
    )
    sc_noise = web_research._score_source_relevance(
        soccer_noise,
        query_terms=["EB-2", "NIW", "USCIS"],
        anchor_terms=["EB-2", "NIW"],
        must_match=["eb-2", "niw", "uscis", "dhanasar"],
        official_domains=["uscis.gov"],
    )
    sc_uscis = web_research._score_source_relevance(
        uscis_official,
        query_terms=["EB-2", "NIW", "USCIS"],
        anchor_terms=["EB-2", "NIW"],
        must_match=["eb-2", "niw", "uscis", "dhanasar"],
        official_domains=["uscis.gov"],
    )
    assert sc_noise == 0
    assert sc_uscis >= 20
    assert uscis_official.official is True
