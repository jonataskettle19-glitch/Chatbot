"""Testes do motor psicométrico ENEM TRI 3PL (EAP), engenharia reversa BNI/INEP e rotas /enem/*."""

from __future__ import annotations

import sys
from pathlib import Path

from fastapi.testclient import TestClient

ROOT = Path(__file__).resolve().parent.parent
BACKEND_DIR = ROOT / "backend"
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

from enem_tri_engine import (  # noqa: E402
    TriResponse,
    build_inep_reverse_engineer_prompt,
    build_simulado_blueprint,
    estimate_theta_eap,
    parse_generated_item_json,
    select_next_adaptive_item,
    tri_item_information,
    tri_prob_3pl,
    validate_inep_item_quality,
)
from kaggle_controller import KaggleGpuController  # noqa: E402
from render_proxy import create_render_app  # noqa: E402
from supabase_store import SupabaseStore  # noqa: E402


def test_tri_3pl_math_monotonic_guessing_and_information_peak() -> None:
    # P(theta) tende a c para theta muito baixo e a 1 para theta alto (D=1.0 padrão microdados INEP)
    p_low = tri_prob_3pl(-6.0, a=2.0, b=0.5, c=0.20, d=1.0)
    p_mid = tri_prob_3pl(0.5, a=2.0, b=0.5, c=0.20, d=1.0)
    p_high = tri_prob_3pl(6.0, a=2.0, b=0.5, c=0.20, d=1.0)
    assert abs(p_low - 0.20) < 0.002
    assert abs(p_mid - 0.60) < 0.001  # c + (1 - c) * 0.5 = 0.60
    assert p_high > 0.999

    # Informação de Fisher é máxima próximo (ligeiramente acima) de b no modelo 3PL
    info_far_low = tri_item_information(-2.5, a=2.0, b=0.5, c=0.20)
    info_near = tri_item_information(0.65, a=2.0, b=0.5, c=0.20)
    info_far_high = tri_item_information(3.5, a=2.0, b=0.5, c=0.20)
    assert info_near > info_far_low * 10
    assert info_near > info_far_high * 10


def test_tri_eap_rewards_pedagogical_coherence_over_lucky_guesses() -> None:
    # 30 itens ordenados de muito fácil (b=-2.0) a muito difícil (b=+2.5)
    bs = [-2.0 + i * (4.5 / 29.0) for i in range(30)]

    # Aluno A (coerente): acerta os 15 mais fáceis, erra os 15 mais difíceis
    coherent = [
        TriResponse(item_id=f"q{i}", correct=(i < 15), param_a=2.0, param_b=bs[i], param_c=0.20)
        for i in range(30)
    ]
    # Aluno B (incoerente / chutador): erra os 15 mais fáceis, acerta os 15 mais difíceis (MESMO número de acertos = 15!)
    guesser = [
        TriResponse(item_id=f"q{i}", correct=(i >= 15), param_a=2.0, param_b=bs[i], param_c=0.20)
        for i in range(30)
    ]
    # Aluno C: zerou a prova
    zeroed = [
        TriResponse(item_id=f"q{i}", correct=False, param_a=2.0, param_b=bs[i], param_c=0.20)
        for i in range(30)
    ]

    est_a = estimate_theta_eap(coherent, d=1.0)
    est_b = estimate_theta_eap(guesser, d=1.0)
    est_c = estimate_theta_eap(zeroed, d=1.0)

    assert est_a["raw_hits"] == est_b["raw_hits"] == 15
    assert est_a["score_enem"] > est_b["score_enem"] + 80.0
    assert est_a["coherence_index"] > est_b["coherence_index"]
    assert est_b["coherence_label"] == "baixa_suspeita_chute"
    assert len(est_b["suspected_guesses"]) > 0
    assert est_c["score_enem"] == 0.0


def test_adaptive_cat_selector_and_180_190_blueprints() -> None:
    cands = [
        {"id": "q_same_h", "area": "MT", "co_habilidade": 15, "param_a": 3.0, "param_b": 0.5, "param_c": 0.2, "correct_alternative": "A", "is_canceled": False},
        {"id": "q_best_alt", "area": "MT", "co_habilidade": 21, "param_a": 2.4, "param_b": 0.55, "param_c": 0.18, "correct_alternative": "C", "is_canceled": False},
        {"id": "q_too_hard", "area": "MT", "co_habilidade": 22, "param_a": 2.4, "param_b": 2.8, "param_c": 0.2, "correct_alternative": "E", "is_canceled": False},
    ]
    pick = select_next_adaptive_item(0.5, cands, last_habilidade=15)
    assert pick is not None
    assert pick["id"] == "q_best_alt"
    assert pick["interleaving_applied"] is True

    bp180 = build_simulado_blueprint(total_count=180, mode="real", seed=7)
    assert bp180["total_count"] == 180
    assert bp180["areas"] == {"LC": 45, "CH": 45, "CN": 45, "MT": 45}
    assert len(bp180["slots"]) == 180

    bp190 = build_simulado_blueprint(total_count=190, mode="ai_predictive", seed=7)
    assert bp190["total_count"] == 190
    assert sum(bp190["areas"].values()) == 190
    assert "180" in bp190["note"]


def test_bni_reverse_engineer_prompt_and_quality_auditor() -> None:
    anchor = {
        "year": 2024,
        "question_index": 142,
        "co_habilidade": 16,
        "param_a": 2.1,
        "param_b": 0.4,
        "correct_alternative": "B",
        "context": "Um reservatório recebe água a uma taxa constante de 12 L/min durante uma chuva.",
        "alternatives_intro": "Qual o volume acumulado após 2 horas?",
        "alternatives": [
            {"letter": "A", "text": "720 L"},
            {"letter": "B", "text": "1 440 L"},
            {"letter": "C", "text": "1 800 L"},
            {"letter": "D", "text": "2 400 L"},
            {"letter": "E", "text": "3 600 L"},
        ],
    }
    msgs = build_inep_reverse_engineer_prompt(area="MT", co_habilidade=16, difficulty_band="media", anchor_items=[anchor])
    assert len(msgs) == 2
    assert "ENEM 2024 Q142" in msgs[1]["content"]
    assert "Banco Nacional de Itens" in msgs[0]["content"]

    good_item = parse_generated_item_json(
        """```json
        {
          "title": "Escala de vazão urbana",
          "context": "[Texto inédito em estilo ENEM] Uma estação elevatória bombeia 15 litros de água por segundo para abastecer um bairro planejado durante 40 minutos diários.",
          "alternatives_intro": "O volume total bombeado em um dia, em metros cúbicos, é igual a",
          "alternatives": [
            {"letter": "A", "text": "0,6 m³"},
            {"letter": "B", "text": "6,0 m³"},
            {"letter": "C", "text": "36,0 m³"},
            {"letter": "D", "text": "60,0 m³"},
            {"letter": "E", "text": "360,0 m³"}
          ],
          "correct_alternative": "C",
          "distractor_rationales": {
            "A": "Esqueceu de multiplicar por 60 segundos.",
            "B": "Erro de potência de 10 na conversão L para m³.",
            "C": "GABARITO: 15 * 40 * 60 = 36 000 L = 36 m³.",
            "D": "Multiplicou 15 * 4 erroneamente.",
            "E": "Dividiu por 100 em vez de 1 000 litros/m³."
          }
        }
        ```"""
    )
    assert good_item is not None
    audit_ok = validate_inep_item_quality(good_item)
    assert audit_ok["passed"] is True
    assert audit_ok["quality_score"] == 100

    bad_item = {
        "context": "Curto",
        "alternatives_intro": "Marque o EXCETO:",
        "alternatives": [
            {"letter": "A", "text": "Sempre errado"},
            {"letter": "B", "text": "Nunca certo"},
            {"letter": "C", "text": "Apenas um detalhe"},
            {"letter": "D", "text": "Todas as anteriores"},
            {"letter": "E", "text": "Esta alternativa correta é absurdamente longa, detalhada e cheia de explicações extras que entregam o gabarito imediatamente ao candidato."},
        ],
        "correct_alternative": "E",
        "distractor_rationales": {},
    }
    audit_bad = validate_inep_item_quality(bad_item)
    assert audit_bad["passed"] is False
    assert len(audit_bad["errors"]) >= 2
    assert len(audit_bad["warnings"]) >= 2


def test_render_proxy_enem_endpoints_cpu_only_zero_gpu_wakeup(tmp_path, monkeypatch) -> None:
    monkeypatch.delenv("KAGGLE_LLM_URL", raising=False)
    monkeypatch.setenv("MODAL_WEB_URL", "https://fake-modal-should-not-be-called.modal.run")
    app = create_render_app(
        controller=KaggleGpuController(project_root=tmp_path),
        store=SupabaseStore(supabase_url="", supabase_key=""),
    )
    client = TestClient(app)

    g = client.get("/enem/guide")
    assert g.status_code == 200
    gd = g.json()
    assert len(gd["five_cognitive_axes"]) == 5
    assert gd["bni_rules"]["tri_model"]["microdados_d_constant"] == 1.0

    sc = client.post(
        "/enem/tri/score",
        json={
            "answers": {"i1": "A", "i2": "B", "i3": "D"},
            "items": [
                {"id": "i1", "area": "MT", "correct_alternative": "A", "param_a": 2.0, "param_b": -1.2, "param_c": 0.2, "co_habilidade": 15},
                {"id": "i2", "area": "MT", "correct_alternative": "B", "param_a": 1.8, "param_b": 0.2, "param_c": 0.2, "co_habilidade": 21},
                {"id": "i3", "area": "MT", "correct_alternative": "C", "param_a": 2.2, "param_b": 1.9, "param_c": 0.2, "co_habilidade": 28},
            ],
        },
    )
    assert sc.status_code == 200
    sd = sc.json()
    assert sd["ok"] is True
    assert 400.0 <= sd["areas"]["MT"]["score_enem"] <= 750.0

    sim = client.post(
        "/enem/simulado/create",
        json={"mode": "ai_predictive", "total_count": 190, "areas": ["LC", "CH", "CN", "MT"], "seed": 42},
    )
    assert sim.status_code == 200
    simd = sim.json()
    assert simd["target_count"] == 190
    assert simd["pending_ai_slots_count"] == 190

    # Prova de ZERO wakeup de GPU Modal
    st = client.get("/gpu/status?passive=1").json()
    assert st["economy"]["l40s_active_seconds"] == 0.0
