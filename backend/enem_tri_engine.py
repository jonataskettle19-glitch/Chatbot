"""Motor psicométrico oficial ENEM (TRI 3PL / ML3 + EAP) e Engenharia Reversa do BNI/INEP.

Roda 100% em CPU ($0,00 GPU):
- Modelo Logístico de 3 Parâmetros (ML3 / 3PL de Birnbaum):
      P_i(theta) = c_i + (1 - c_i) / (1 + exp(-D * a_i * (theta - b_i)))
  ATENÇÃO CRÍTICA: Nos microdados oficiais `ITENS_PROVA_*.csv` do INEP, `NU_PARAM_A`
  já é publicado na métrica logística pura (`D = 1.0`). Para parâmetros na métrica
  ogiva normal clássica (BILOG-MG), passe `d=1.7`.
- Estimação Bayesiana **EAP** (*Expected A Posteriori*) estabilizada em log-space
  (81 pontos de quadratura em [-4.5, +4.5], priori N(0, 1)) — padrão do INEP.
- Transformação linear para escala ENEM (referência concluintes 2009):
      Nota = 500 + 100 * theta_EAP
- Função de Informação do Item (FII) e do Teste (FIT) para seleção adaptativa (CAT)
  e montagem de simulados balanceados (15, 45, 90, 180 oficial ou 190 customizado).
- Especificação estruturada do *Guia de Elaboração e Revisão de Itens* (BNI/INEP),
  5 Eixos Cognitivos, Matriz de Referência (4 áreas × 30 habilidades = 120),
  taxonomia de distratores e auditor automático de qualidade de itens gerados por IA.
"""

from __future__ import annotations

import json
import math
import random
import re
from dataclasses import dataclass
from typing import Any, Dict, Iterable, List, Optional, Sequence, Tuple

ENEM_AREAS: Dict[str, Dict[str, Any]] = {
    "LC": {
        "code": "LC",
        "name": "Linguagens, Códigos e suas Tecnologias",
        "day": 1,
        "official_count": 45,
        "competences": 9,
        "skills": 30,
        "anchor_mean": 500.0,
        "anchor_sd": 100.0,
    },
    "CH": {
        "code": "CH",
        "name": "Ciências Humanas e suas Tecnologias",
        "day": 1,
        "official_count": 45,
        "competences": 6,
        "skills": 30,
        "anchor_mean": 500.0,
        "anchor_sd": 100.0,
    },
    "CN": {
        "code": "CN",
        "name": "Ciências da Natureza e suas Tecnologias",
        "day": 2,
        "official_count": 45,
        "competences": 8,
        "skills": 30,
        "anchor_mean": 500.0,
        "anchor_sd": 100.0,
    },
    "MT": {
        "code": "MT",
        "name": "Matemática e suas Tecnologias",
        "day": 2,
        "official_count": 45,
        "competences": 7,
        "skills": 30,
        "anchor_mean": 500.0,
        "anchor_sd": 100.0,
    },
}

INEP_FIVE_AXES: List[Dict[str, str]] = [
    {
        "code": "DL",
        "name": "Dominar linguagens",
        "description": "Dominar a norma culta da Língua Portuguesa e fazer uso das linguagens matemática, artística, científica e das línguas espanhola e inglesa.",
    },
    {
        "code": "CF",
        "name": "Compreender fenômenos",
        "description": "Construir e aplicar conceitos das várias áreas do conhecimento para a compreensão de fenômenos naturais, processos histórico-geográficos, produção tecnológica e manifestações artísticas.",
    },
    {
        "code": "SP",
        "name": "Enfrentar situações-problema",
        "description": "Selecionar, organizar, relacionar, interpretar dados e informações representados de diferentes formas para tomar decisões e enfrentar situações-problema.",
    },
    {
        "code": "CA",
        "name": "Construir argumentação",
        "description": "Relacionar informações, representadas em diferentes formas, e conhecimentos disponíveis em situações concretas para construir argumentação consistente.",
    },
    {
        "code": "EP",
        "name": "Elaborar propostas",
        "description": "Recorrer aos conhecimentos desenvolvidos na escola para elaboração de propostas de intervenção solidária na realidade, respeitando os valores humanos e a diversidade sociocultural.",
    },
]

# Resumo oficial das Competências de Área (mapeando faixas de H1..H30)
INEP_COMPETENCE_BANDS: Dict[str, List[Tuple[int, int, str, str]]] = {
    "LC": [
        (1, 4, "C1", "Linguagens corporais, verbais e tecnológicas na comunicação social"),
        (5, 8, "C2", "Língua Estrangeira Moderna (Inglês/Espanhol) e acesso à informação"),
        (9, 11, "C3", "Linguagem corporal, saúde e práticas sociais"),
        (12, 14, "C4", "Arte como patrimônio cultural e diversidade estética"),
        (15, 17, "C5", "Texto literário, contexto histórico e recursos expressivos"),
        (18, 20, "C6", "Sistemas simbólicos, coesão, coerência e gêneros textuais"),
        (21, 24, "C7", "Opiniões, pontos de vista, persuasão e função social dos textos"),
        (25, 27, "C8", "Variação linguística, norma-padrão e identidade social"),
        (28, 30, "C9", "Tecnologias da comunicação e informação (TICs) e impacto social"),
    ],
    "CH": [
        (1, 5, "C1", "Cultura, memória, patrimônio e diversidade de povos"),
        (6, 10, "C2", "Transformações geográficas, geopolítica, migrações e território"),
        (11, 15, "C3", "Instituições políticas, Estado, cidadania e democracia"),
        (16, 20, "C4", "Trabalho, tecnologia, industrialização e relações produtivas"),
        (21, 25, "C5", "Conflitos sociais, direitos humanos e movimentos históricos"),
        (26, 30, "C6", "Sociedade e natureza, impactos ambientais e sustentabilidade"),
    ],
    "CN": [
        (1, 4, "C1", "Ciências naturais, ondas, mecânica e tecnologias do cotidiano"),
        (5, 7, "C2", "Eletricidade, magnetismo, energia e geração/consumo"),
        (8, 12, "C3", "Meio ambiente, ecologia, poluição e desenvolvimento sustentável"),
        (13, 16, "C4", "Evolução, genética, biotecnologia e fisiologia"),
        (17, 19, "C5", "Leis da física/química, termodinâmica e modelos explicativos"),
        (20, 23, "C6", "Transformações químicas, conservação, cinética e estequiometria"),
        (24, 27, "C7", "Materiais, reações orgânicas/inorgânicas, pH e soluções"),
        (28, 30, "C8", "Saúde pública, imunologia, microbiologia e qualidade de vida"),
    ],
    "MT": [
        (1, 5, "C1", "Números, operações, conjuntos, combinatória e contagem"),
        (6, 9, "C2", "Geometria espacial e plana, projeções, simetria e localização"),
        (10, 14, "C3", "Grandezas, medidas, escalas, áreas, volumes e unidades"),
        (15, 18, "C4", "Proporcionalidade, razão, regra de três, porcentagem e variação"),
        (19, 23, "C5", "Álgebra, funções (afim, quadrática, exponencial, log, trigonométrica)"),
        (24, 26, "C6", "Interpretação de gráficos, tabelas e infográficos"),
        (27, 30, "C7", "Estatística (média, mediana, desvio-padrão) e probabilidade"),
    ],
}

DISTRACTOR_TAXONOMY: Dict[str, List[str]] = {
    "LC": [
        "extrapolacao_textual",
        "reducao_a_detalhe_isolado",
        "contradicao_ao_texto_base",
        "senso_comum_externo",
        "confusao_entre_ironia_e_literalidade",
        "copia_superficial_de_palavra_chave",
    ],
    "CH": [
        "anacronismo_historico",
        "extrapolacao_ou_generalizacao",
        "confusao_causa_e_consequencia",
        "senso_comum_ou_determinismo",
        "reducao_a_fator_unico",
        "inversao_de_conceito_sociologico_ou_geopolitico",
    ],
    "CN": [
        "erro_de_conversao_de_unidade",
        "aplicacao_incompleta_de_formula",
        "inversao_de_relacao_direta_inversa",
        "confusao_entre_fenomenos_vizinhos",
        "esquecimento_de_estequiometria_ou_fator_2",
        "concepcao_alternativa_do_senso_comum",
    ],
    "MT": [
        "passo_intermediario_da_conta",
        "erro_de_conversao_de_unidade_ou_escala",
        "inversao_de_razao_ou_porcentagem",
        "troca_entre_media_mediana_e_moda",
        "esquecimento_de_restricao_do_enunciado",
        "confusao_entre_arranjo_combinacao_ou_soma_produto",
    ],
}

INEP_BNI_RULES: Dict[str, Any] = {
    "document": "Guia de Elaboração e Revisão de Itens — Banco Nacional de Itens (BNI / INEP)",
    "lifecycle": [
        "1. Elaboração (especialistas selecionados via chamada pública, 1 habilidade exata da Matriz)",
        "2. Revisão técnico-pedagógica e linguística (validação do gabarito único e dos 4 distratores)",
        "3. Pré-teste sigiloso em campo (amostra representativa nacional de estudantes)",
        "4. Calibração psicométrica TRI 3PL (estimação de a, b, c; descarte de itens com baixo a ou viés DIF)",
        "5. Montagem no AFIS (seleção via Função de Informação do Teste para manter comparabilidade com 2009)",
    ],
    "anatomy": {
        "texto_base": "Situação-problema autêntica e estritamente necessária (nunca decorativa), com fonte referenciada.",
        "enunciado": "Comando direto, claro, impessoal (3ª pessoa), em pergunta ou frase a completar; evita 'EXCETO/INCORRETO'.",
        "alternativas": "Exatamente 5 opções (A–E): 1 gabarito inquestionável + 4 distratores plausíveis.",
        "justificativas_internas": "Cada um dos 4 distratores deve mapear 1 erro cognitivo específico do aluno (nunca absurdo ou pegadinha vazia).",
    },
    "golden_rules": [
        "Paralelismo sintático e semântico entre todas as 5 alternativas.",
        "Extensão equilibrada: o gabarito NÃO pode ser visivelmente a opção mais longa ou mais detalhada.",
        "Exclusão mútua: duas alternativas não podem se sobrepor logicamente.",
        "Ordenação lógica: valores numéricos em ordem crescente/decrescente; expressões curtas sem padrão fixo de gabarito.",
        "Evitar termos absolutos como dica involuntária ('sempre', 'nunca', 'jamais', 'unicamente', 'todos').",
        "Proibir 'todas as anteriores', 'nenhuma das anteriores' e dupla negação.",
    ],
    "tri_model": {
        "name": "Modelo Logístico de 3 Parâmetros (ML3 / 3PL de Birnbaum)",
        "formula_latex": r"P_i(\theta) = c_i + (1 - c_i)\frac{1}{1 + e^{-D a_i (\theta - b_i)}}",
        "microdados_d_constant": 1.0,
        "microdados_note": "Nos microdados ITENS_PROVA_*.csv do INEP, NU_PARAM_A já está na métrica logística pura (D = 1.0). Em textos clássicos do BILOG-MG (ogiva normal), usa-se D = 1.7.",
        "estimator": "EAP (Expected A Posteriori) com quadratura numérica e priori normal N(0, 1).",
        "scale": "Nota = 500 + 100 * theta_EAP (referência concluintes do ENEM 2009: média 500, DP 100).",
    },
}

DEFAULT_DIFFICULTY_DISTRIBUTION: Dict[str, float] = {
    "facil": 0.25,          # b < -0.5
    "media": 0.45,          # -0.5 <= b < 0.75
    "dificil": 0.22,        # 0.75 <= b < 1.75
    "muito_dificil": 0.08,  # b >= 1.75
}

BAND_TARGET_B: Dict[str, float] = {
    "facil": -1.1,
    "media": 0.15,
    "dificil": 1.25,
    "muito_dificil": 2.15,
}

_EXTREME_WORDS_RE = re.compile(
    r"\b(sempre|nunca|jamais|unicamente|exclusivamente|absolutamente|todos\s+os|todas\s+as|nenhum|nenhuma|apenas)\b",
    re.IGNORECASE,
)


def describe_skill(area: str, co_habilidade: Optional[int]) -> str:
    ar = (area or "").upper()
    if not co_habilidade or ar not in INEP_COMPETENCE_BANDS:
        return f"{ar} — Habilidade geral"
    for lo, hi, comp, desc in INEP_COMPETENCE_BANDS[ar]:
        if lo <= co_habilidade <= hi:
            return f"{ar} {comp} • H{co_habilidade}: {desc}"
    return f"{ar} • H{co_habilidade}"


def classify_difficulty_band(param_b: Optional[float]) -> str:
    if param_b is None:
        return "media"
    if param_b < -0.5:
        return "facil"
    if param_b < 0.75:
        return "media"
    if param_b < 1.75:
        return "dificil"
    return "muito_dificil"


def _clamp(v: float, lo: float, hi: float) -> float:
    return lo if v < lo else (hi if v > hi else v)


def tri_prob_3pl(
    theta: float,
    a: float,
    b: float,
    c: float = 0.20,
    *,
    d: float = 1.0,
) -> float:
    """Probabilidade P(U_i = 1 | theta) no ML3/3PL.

    Default `d=1.0` corresponde diretamente aos microdados `ITENS_PROVA_*.csv` do INEP.
    """
    a_safe = max(0.05, float(a))
    c_safe = _clamp(float(c), 0.0, 0.50)
    z = _clamp(-float(d) * a_safe * (float(theta) - float(b)), -50.0, 50.0)
    logistic = 1.0 / (1.0 + math.exp(z))
    p = c_safe + (1.0 - c_safe) * logistic
    return _clamp(p, 1e-9, 1.0 - 1e-9)


def tri_item_information(
    theta: float,
    a: float,
    b: float,
    c: float = 0.20,
    *,
    d: float = 1.0,
) -> float:
    """Função de Informação de Fisher do Item I_i(theta) para o modelo 3PL."""
    a_safe = max(0.05, float(a))
    c_safe = _clamp(float(c), 0.0, 0.50)
    p = tri_prob_3pl(theta, a_safe, b, c_safe, d=d)
    q = 1.0 - p
    denom = max(1e-9, (1.0 - c_safe) ** 2 * p)
    return (float(d) * a_safe) ** 2 * ((p - c_safe) ** 2) * q / denom


def tri_test_information_curve(
    items: Sequence[Dict[str, Any]],
    *,
    d: float = 1.0,
    points: int = 25,
    theta_min: float = -3.0,
    theta_max: float = 3.0,
) -> List[Dict[str, float]]:
    """Amostra a Função de Informação do Teste (FIT) e o erro padrão SE(theta) = 1/sqrt(I)."""
    step = (theta_max - theta_min) / max(1, points - 1)
    curve: List[Dict[str, float]] = []
    for k in range(points):
        th = theta_min + k * step
        info = 0.0
        for it in items:
            if it.get("is_canceled"):
                continue
            a = it.get("param_a")
            b = it.get("param_b")
            c = it.get("param_c")
            if a is None or b is None:
                continue
            info += tri_item_information(th, float(a), float(b), 0.20 if c is None else float(c), d=d)
        se = (1.0 / math.sqrt(info)) if info > 1e-6 else 4.0
        curve.append(
            {
                "theta": round(th, 3),
                "score_enem": round(500.0 + 100.0 * th, 1),
                "information": round(info, 4),
                "se_points": round(min(400.0, 100.0 * se), 1),
            }
        )
    return curve


@dataclass(frozen=True)
class TriResponse:
    item_id: str
    correct: bool
    param_a: float
    param_b: float
    param_c: float = 0.20
    area: str = ""
    co_habilidade: Optional[int] = None


def estimate_theta_eap(
    responses: Sequence[TriResponse],
    *,
    d: float = 1.0,
    grid_points: int = 81,
    theta_min: float = -4.5,
    theta_max: float = 4.5,
    prior_mean: float = 0.0,
    prior_sd: float = 1.0,
    scale_mean: float = 500.0,
    scale_sd: float = 100.0,
) -> Dict[str, Any]:
    """Estima proficiência theta e nota ENEM via EAP Bayesiano em log-space.

    Retorna nota, erro padrão (SE), índice de coerência pedagógica (0..1) e
    suspeitas de acerto casual (chute em itens muito acima do theta estimado).
    """
    n = len(responses)
    if n == 0:
        return {
            "total_items": 0,
            "raw_hits": 0,
            "accuracy_pct": 0.0,
            "theta_eap": 0.0,
            "score_enem": 0.0,
            "standard_error_theta": 1.0,
            "standard_error_points": 100.0,
            "coherence_index": 0.0,
            "suspected_guesses": [],
            "unexpected_misses": [],
            "band_breakdown": {},
            "d_constant": d,
            "estimator": "EAP-3PL",
        }

    hits = sum(1 for r in responses if r.correct)
    step = (theta_max - theta_min) / max(1, grid_points - 1)
    thetas = [theta_min + k * step for k in range(grid_points)]

    log_weights: List[float] = []
    inv_var = 1.0 / (prior_sd * prior_sd)
    for th in thetas:
        # log priori normal N(prior_mean, prior_sd^2) (constante cancela na normalização)
        lp = -0.5 * ((th - prior_mean) ** 2) * inv_var
        for r in responses:
            p = tri_prob_3pl(th, r.param_a, r.param_b, r.param_c, d=d)
            lp += math.log(p) if r.correct else math.log(1.0 - p)
        log_weights.append(lp)

    max_lw = max(log_weights)
    weights = [math.exp(lw - max_lw) for lw in log_weights]
    w_sum = sum(weights) or 1.0
    probs = [w / w_sum for w in weights]

    theta_eap = sum(th * pr for th, pr in zip(thetas, probs))
    var_eap = sum(((th - theta_eap) ** 2) * pr for th, pr in zip(thetas, probs))
    se_theta = math.sqrt(max(1e-9, var_eap))

    # Se zerou todos os itens, nota oficial ENEM é 0.0 (conforme regra INEP)
    if hits == 0:
        score_enem = 0.0
    else:
        score_enem = _clamp(scale_mean + scale_sd * theta_eap, 0.0, 1000.0)

    # Coerência pedagógica (comparação da log-verossimilhança observada com a esperada no modelo 3PL)
    obs_ll = 0.0
    exp_ll = 0.0
    var_ll = 0.0
    suspected_guesses: List[Dict[str, Any]] = []
    unexpected_misses: List[Dict[str, Any]] = []
    band_stats: Dict[str, Dict[str, int]] = {
        "facil": {"hits": 0, "total": 0},
        "media": {"hits": 0, "total": 0},
        "dificil": {"hits": 0, "total": 0},
        "muito_dificil": {"hits": 0, "total": 0},
    }
    for r in responses:
        band = classify_difficulty_band(r.param_b)
        band_stats[band]["total"] += 1
        if r.correct:
            band_stats[band]["hits"] += 1
        p = tri_prob_3pl(theta_eap, r.param_a, r.param_b, r.param_c, d=d)
        lp1 = math.log(p)
        lp0 = math.log(1.0 - p)
        obs_ll += lp1 if r.correct else lp0
        exp_ll += p * lp1 + (1.0 - p) * lp0
        var_ll += p * (1.0 - p) * ((lp1 - lp0) ** 2)
        if r.correct and p < 0.30 and (r.param_b - theta_eap) >= 1.2:
            suspected_guesses.append(
                {
                    "item_id": r.item_id,
                    "param_b": round(r.param_b, 3),
                    "expected_prob": round(p, 3),
                    "co_habilidade": r.co_habilidade,
                }
            )
        elif (not r.correct) and p > 0.72 and (theta_eap - r.param_b) >= 0.8:
            unexpected_misses.append(
                {
                    "item_id": r.item_id,
                    "param_b": round(r.param_b, 3),
                    "expected_prob": round(p, 3),
                    "co_habilidade": r.co_habilidade,
                }
            )

    # Índice l_z padronizado de Drasgow (mapeado suavemente para 0..1)
    lz = (obs_ll - exp_ll) / math.sqrt(max(1e-6, var_ll)) if var_ll > 1e-6 else 0.0
    coherence_index = _clamp(1.0 / (1.0 + math.exp(-0.9 * (lz + 1.0))), 0.0, 1.0)

    return {
        "total_items": n,
        "raw_hits": hits,
        "accuracy_pct": round(100.0 * hits / n, 1),
        "theta_eap": round(theta_eap, 4),
        "score_enem": round(score_enem, 1),
        "standard_error_theta": round(se_theta, 4),
        "standard_error_points": round(scale_sd * se_theta, 1),
        "coherence_index": round(coherence_index, 3),
        "coherence_label": (
            "alta" if coherence_index >= 0.72 else ("moderada" if coherence_index >= 0.45 else "baixa_suspeita_chute")
        ),
        "suspected_guesses": suspected_guesses[:10],
        "unexpected_misses": unexpected_misses[:10],
        "band_breakdown": band_stats,
        "d_constant": d,
        "estimator": "EAP-3PL",
    }


def score_simulado_by_area(
    items_by_id: Dict[str, Dict[str, Any]],
    answers: Dict[str, str],
    *,
    d: float = 1.0,
) -> Dict[str, Any]:
    """Corrige um simulado completo por área (LC, CH, CN, MT) usando TRI 3PL (EAP)."""
    grouped: Dict[str, List[TriResponse]] = {"LC": [], "CH": [], "CN": [], "MT": []}
    skill_stats: Dict[str, Dict[str, Any]] = {}
    ignored_canceled = 0
    uncalibrated_fallback = 0

    for qid, q in items_by_id.items():
        if q.get("is_canceled"):
            ignored_canceled += 1
            continue
        area = str(q.get("area") or "MT").upper()
        if area not in grouped:
            continue
        correct_key = str(q.get("correct_alternative") or "").strip().upper()
        if correct_key not in ("A", "B", "C", "D", "E"):
            continue
        chosen = str(answers.get(qid, "")).strip().upper()
        is_hit = chosen == correct_key
        a = q.get("param_a")
        b = q.get("param_b")
        c = q.get("param_c")
        if a is None or b is None:
            uncalibrated_fallback += 1
            a = 1.45
            b = BAND_TARGET_B.get(str(q.get("difficulty_band") or "media"), 0.15)
            c = 0.20
        hab = q.get("co_habilidade")
        grouped[area].append(
            TriResponse(
                item_id=qid,
                correct=is_hit,
                param_a=float(a),
                param_b=float(b),
                param_c=0.20 if c is None else float(c),
                area=area,
                co_habilidade=int(hab) if hab is not None else None,
            )
        )
        if hab is not None:
            sk_key = f"{area}-H{int(hab)}"
            st = skill_stats.setdefault(
                sk_key,
                {
                    "area": area,
                    "co_habilidade": int(hab),
                    "label": describe_skill(area, int(hab)),
                    "hits": 0,
                    "total": 0,
                },
            )
            st["total"] += 1
            if is_hit:
                st["hits"] += 1

    per_area: Dict[str, Any] = {}
    scored_values: List[float] = []
    for area, resps in grouped.items():
        if not resps:
            continue
        est = estimate_theta_eap(resps, d=d)
        per_area[area] = est
        scored_values.append(est["score_enem"])

    weak_skills = sorted(
        (
            {**v, "accuracy_pct": round(100.0 * v["hits"] / max(1, v["total"]), 1)}
            for v in skill_stats.values()
        ),
        key=lambda x: (x["accuracy_pct"], -x["total"]),
    )[:10]

    return {
        "areas": per_area,
        "average_score_enem": round(sum(scored_values) / len(scored_values), 1) if scored_values else 0.0,
        "total_answered": sum(1 for v in answers.values() if str(v).strip()),
        "ignored_canceled_items": ignored_canceled,
        "uncalibrated_default_params_used": uncalibrated_fallback,
        "weakest_skills": weak_skills,
        "d_constant": d,
    }


def select_next_adaptive_item(
    theta: float,
    candidates: Sequence[Dict[str, Any]],
    *,
    answered_ids: Iterable[str] = (),
    last_habilidade: Optional[int] = None,
    d: float = 1.0,
) -> Optional[Dict[str, Any]]:
    """Seleciona o próximo item maximizando a Informação de Fisher I_i(theta) com intercalação de habilidade."""
    seen = set(answered_ids)
    eligible = [
        it
        for it in candidates
        if it.get("id") not in seen
        and not it.get("is_canceled")
        and str(it.get("correct_alternative") or "") in ("A", "B", "C", "D", "E")
    ]
    if not eligible:
        return None

    # Intercalação estrita de habilidade (H_i != H_anterior) quando houver alternativa
    if last_habilidade is not None:
        interleaved = [it for it in eligible if it.get("co_habilidade") != last_habilidade]
        if interleaved:
            eligible = interleaved

    def _score_item(it: Dict[str, Any]) -> float:
        a = it.get("param_a")
        b = it.get("param_b")
        c = it.get("param_c")
        if a is None or b is None:
            b_est = BAND_TARGET_B.get(str(it.get("difficulty_band") or "media"), 0.15)
            return 0.5 * tri_item_information(theta, 1.2, b_est, 0.20, d=d)
        return tri_item_information(theta, float(a), float(b), 0.20 if c is None else float(c), d=d)

    best = max(eligible, key=_score_item)
    return {
        **best,
        "fisher_information": round(_score_item(best), 4),
        "expected_prob": round(
            tri_prob_3pl(
                theta,
                float(best.get("param_a") or 1.2),
                float(best.get("param_b") if best.get("param_b") is not None else 0.15),
                float(best.get("param_c") if best.get("param_c") is not None else 0.20),
                d=d,
            ),
            3,
        ),
        "interleaving_applied": bool(last_habilidade is not None and best.get("co_habilidade") != last_habilidade),
    }


def build_simulado_blueprint(
    total_count: int = 180,
    areas: Sequence[str] = ("LC", "CH", "CN", "MT"),
    *,
    mode: str = "real",
    seed: Optional[int] = None,
) -> Dict[str, Any]:
    """Gera matriz psicométrica balanceada no padrão INEP (15, 45, 90, 180 oficial ou 190 customizado)."""
    clean_total = max(1, min(200, int(total_count)))
    valid_areas = [a.upper() for a in areas if a.upper() in ENEM_AREAS] or ["LC", "CH", "CN", "MT"]
    rng = random.Random(seed)

    base_each = clean_total // len(valid_areas)
    remainder = clean_total % len(valid_areas)
    area_slots: Dict[str, int] = {}
    for idx, ar in enumerate(valid_areas):
        area_slots[ar] = base_each + (1 if idx < remainder else 0)

    slots: List[Dict[str, Any]] = []
    pos = 1
    for ar in valid_areas:
        count_ar = area_slots[ar]
        # Distribui habilidades H1..H30 cobrindo todas as competências antes de repetir
        skills_cycle: List[int] = []
        while len(skills_cycle) < count_ar:
            batch = list(range(1, 31))
            rng.shuffle(batch)
            skills_cycle.extend(batch)
        skills_cycle = skills_cycle[:count_ar]

        # Distribui bandas de dificuldade (25% fácil, 45% média, 22% difícil, 8% muito difícil)
        bands: List[str] = []
        for band, frac in DEFAULT_DIFFICULTY_DISTRIBUTION.items():
            bands.extend([band] * int(round(count_ar * frac)))
        while len(bands) < count_ar:
            bands.append("media")
        bands = bands[:count_ar]
        rng.shuffle(bands)

        for i in range(count_ar):
            hab = skills_cycle[i]
            band = bands[i]
            slots.append(
                {
                    "position": pos,
                    "area": ar,
                    "co_habilidade": hab,
                    "skill_label": describe_skill(ar, hab),
                    "difficulty_band": band,
                    "target_b": BAND_TARGET_B[band],
                    "day": ENEM_AREAS[ar]["day"],
                }
            )
            pos += 1

    note = ""
    if clean_total == 190:
        note = (
            "O ENEM oficial tem 180 questões objetivas (+5 de língua estrangeira extra no caderno = 185) + 1 Redação. "
            "Este caderno expandido de 190 questões inclui 10 itens extras balanceados na curva TRI."
        )
    elif clean_total == 180:
        note = "Caderno oficial completo do ENEM: 180 questões (45 LC + 45 CH + 45 CN + 45 MT)."

    return {
        "mode": mode,
        "total_count": clean_total,
        "areas": area_slots,
        "difficulty_distribution": DEFAULT_DIFFICULTY_DISTRIBUTION,
        "note": note,
        "slots": slots,
    }


def select_items_for_blueprint(
    blueprint: Dict[str, Any],
    pool_items: Sequence[Dict[str, Any]],
    *,
    seed: Optional[int] = None,
) -> Tuple[List[Dict[str, Any]], List[Dict[str, Any]]]:
    """Casa cada slot do blueprint com o melhor item real disponível; devolve (casados, pendentes_ia)."""
    rng = random.Random(seed)
    available = [
        it
        for it in pool_items
        if not it.get("is_canceled") and str(it.get("correct_alternative") or "") in ("A", "B", "C", "D", "E")
    ]
    rng.shuffle(available)
    used_ids: set[str] = set()
    chosen: List[Dict[str, Any]] = []
    missing_slots: List[Dict[str, Any]] = []

    for slot in blueprint.get("slots") or []:
        ar = slot["area"]
        hab = slot["co_habilidade"]
        band = slot["difficulty_band"]
        target_b = float(slot["target_b"])

        # 1) Match exato (area + habilidade + banda)
        cands = [
            it
            for it in available
            if it["id"] not in used_ids
            and it.get("area") == ar
            and it.get("co_habilidade") == hab
            and it.get("difficulty_band") == band
        ]
        # 2) Match (area + habilidade), ordena pelo b mais próximo
        if not cands:
            cands = [
                it
                for it in available
                if it["id"] not in used_ids and it.get("area") == ar and it.get("co_habilidade") == hab
            ]
        # 3) Match (area + banda)
        if not cands:
            cands = [
                it
                for it in available
                if it["id"] not in used_ids and it.get("area") == ar and it.get("difficulty_band") == band
            ]
        # 4) Qualquer item da área ainda não usado
        if not cands:
            cands = [it for it in available if it["id"] not in used_ids and it.get("area") == ar]

        if not cands:
            missing_slots.append(slot)
            continue

        pick = min(
            cands,
            key=lambda it: abs(
                (float(it["param_b"]) if it.get("param_b") is not None else BAND_TARGET_B.get(it.get("difficulty_band", "media"), 0.15))
                - target_b
            ),
        )
        used_ids.add(pick["id"])
        chosen.append({**pick, "simulado_position": slot["position"], "target_b": target_b})

    return chosen, missing_slots


def build_inep_reverse_engineer_prompt(
    *,
    area: str,
    co_habilidade: int,
    difficulty_band: str = "media",
    target_b: Optional[float] = None,
    anchor_items: Sequence[Dict[str, Any]] = (),
    topic_hint: str = "",
) -> List[Dict[str, str]]:
    """Constrói prompt estrito de engenharia reversa do BNI/INEP com âncoras reais do ENEM."""
    ar = area.upper()
    if ar not in ENEM_AREAS:
        ar = "MT"
    hab = max(1, min(30, int(co_habilidade)))
    b_val = BAND_TARGET_B.get(difficulty_band, 0.15) if target_b is None else float(target_b)
    skill_desc = describe_skill(ar, hab)
    dist_types = ", ".join(DISTRACTOR_TAXONOMY.get(ar, DISTRACTOR_TAXONOMY["MT"]))

    anchors_block_parts: List[str] = []
    for idx, an in enumerate(anchor_items[:3], start=1):
        alts_str = "\n".join(
            f"  {a.get('letter')}) {a.get('text', '')}"
            for a in (an.get("alternatives") or [])[:5]
        )
        anchors_block_parts.append(
            f"### ÂNCORA REAL #{idx}: ENEM {an.get('year')} Q{an.get('question_index')} "
            f"(H{an.get('co_habilidade')}, b={an.get('param_b')}, a={an.get('param_a')}, gabarito={an.get('correct_alternative')})\n"
            f"Texto-base: {str(an.get('context') or '')[:900]}\n"
            f"Enunciado: {str(an.get('alternatives_intro') or '')[:350]}\n"
            f"{alts_str}"
        )
    anchors_text = "\n\n".join(anchors_block_parts) if anchors_block_parts else "(Sem âncora fornecida — siga rigorosamente o estilo oficial do INEP.)"

    system_msg = (
        "Você é um elaborador e revisor sênior do Banco Nacional de Itens (BNI/INEP) especializado no ENEM "
        "e em psicometria TRI (Modelo Logístico de 3 Parâmetros). Sua tarefa é criar 1 (um) item INÉDITO "
        "e original em português do Brasil, impossível de distinguir de uma questão real do ENEM, "
        "fazendo engenharia reversa estrutural das âncoras oficiais fornecidas — SEM copiar texto ou números das âncoras.\n\n"
        "REGRAS OBRIGATÓRIAS DO GUIA DE ELABORAÇÃO E REVISÃO DE ITENS (INEP):\n"
        "1. Texto-base: situação-problema realista, autêntica, com fonte/referência plausível marcada como "
        "'[Texto inédito em estilo ENEM]' (nunca invente citação atribuída falsamente a um autor real!). "
        "O texto-base DEVE ser estritamente necessário para resolver o item.\n"
        "2. Enunciado: comando claro, impessoal (3ª pessoa), afirmativo (NÃO use EXCETO/INCORRETO).\n"
        "3. Cinco alternativas (A, B, C, D, E): 1 gabarito inquestionável + 4 distratores plausíveis.\n"
        "4. Cada distrator deve corresponder a UM erro cognitivo real e diferente "
        f"(taxonomia da área {ar}: {dist_types}).\n"
        "5. Paralelismo sintático e extensão equilibrada: o gabarito NÃO pode ser muito mais longo que os distratores.\n"
        "6. Números/quantidades em ordem estritamente crescente ou decrescente. Sem 'sempre/nunca/jamais/todas as anteriores'.\n"
        "7. Se for Matemática ou Natureza, confira cada passo algébrico e numérico duas vezes antes de definir o gabarito.\n"
        "8. Responda APENAS com um objeto JSON válido (sem markdown extra fora do JSON)."
    )

    topic_line = f"\nTema/recorte desejado: {topic_hint.strip()}" if topic_hint.strip() else ""
    user_msg = (
        f"Crie 1 item INÉDITO do ENEM calibrado para:\n"
        f"- Área: {ENEM_AREAS[ar]['name']} ({ar})\n"
        f"- Habilidade-alvo: {skill_desc}\n"
        f"- Faixa de dificuldade TRI: {difficulty_band} (parâmetro b alvo ≈ {b_val:+.2f}, discriminação a alta ≈ 1.8){topic_line}\n\n"
        f"Estude o padrão cognitivo, tamanho de alternativas e construção de distratores destas questões REAIS do INEP:\n\n"
        f"{anchors_text}\n\n"
        "Retorne EXCLUSIVAMENTE um JSON com este formato exato:\n"
        "{\n"
        '  "title": "Item Inédito — [tema curto]",\n'
        '  "context": "Texto-base completo da situação-problema...",\n'
        '  "alternatives_intro": "Comando/enunciado direto...",\n'
        '  "alternatives": [\n'
        '    {"letter": "A", "text": "..."},\n'
        '    {"letter": "B", "text": "..."},\n'
        '    {"letter": "C", "text": "..."},\n'
        '    {"letter": "D", "text": "..."},\n'
        '    {"letter": "E", "text": "..."}\n'
        "  ],\n"
        '  "correct_alternative": "C",\n'
        '  "resolution_steps": "Resolução passo a passo concisa e verificada...",\n'
        '  "distractor_rationales": {\n'
        '    "A": "[tipo_erro]: por que um aluno com domínio parcial marca A",\n'
        '    "B": "[tipo_erro]: por que um aluno marca B",\n'
        '    "C": "[GABARITO]: justificativa exata da habilidade",\n'
        '    "D": "[tipo_erro]: por que um aluno marca D",\n'
        '    "E": "[tipo_erro]: por que um aluno marca E"\n'
        "  },\n"
        '  "estimated_param_b": ' + f"{b_val:.2f}" + ",\n"
        '  "predicted_trend_reason": "Por que esse padrão/tema tem alta probabilidade na banca do INEP"\n'
        "}"
    )

    return [
        {"role": "system", "content": system_msg},
        {"role": "user", "content": user_msg},
    ]


def parse_generated_item_json(raw_text: str) -> Optional[Dict[str, Any]]:
    """Extrai objeto JSON de uma resposta de LLM (mesmo se vier cercado por ```json)."""
    txt = (raw_text or "").strip()
    if not txt:
        return None
    fence = re.search(r"```(?:json)?\s*(\{.*\})\s*```", txt, re.DOTALL | re.IGNORECASE)
    candidate = fence.group(1) if fence else txt
    start = candidate.find("{")
    end = candidate.rfind("}")
    if start < 0 or end <= start:
        return None
    try:
        parsed = json.loads(candidate[start : end + 1])
        return parsed if isinstance(parsed, dict) else None
    except json.JSONDecodeError:
        return None


def validate_inep_item_quality(item: Dict[str, Any]) -> Dict[str, Any]:
    """Auditor automático das regras do Guia de Elaboração e Revisão de Itens (BNI/INEP)."""
    errors: List[str] = []
    warnings: List[str] = []
    score = 100

    ctx = str(item.get("context") or "").strip()
    intro = str(item.get("alternatives_intro") or "").strip()
    corr = str(item.get("correct_alternative") or "").strip().upper()
    alts = item.get("alternatives") or []
    rationales = item.get("distractor_rationales") or {}

    if len(ctx) < 40:
        errors.append("Texto-base ausente ou curto demais (< 40 caracteres).")
        score -= 25
    if len(intro) < 12:
        errors.append("Enunciado (comando) ausente ou vago.")
        score -= 20
    if corr not in ("A", "B", "C", "D", "E"):
        errors.append("Gabarito inválido (esperado A, B, C, D ou E).")
        score -= 30

    if not isinstance(alts, list) or len(alts) != 5:
        errors.append(f"Item deve ter exatamente 5 alternativas (encontradas: {len(alts) if isinstance(alts, list) else 0}).")
        score -= 30
    else:
        letters_seen: List[str] = []
        texts_norm: List[str] = []
        lengths: Dict[str, int] = {}
        for a in alts:
            lt = str(a.get("letter") or "").strip().upper()
            tx = str(a.get("text") or "").strip()
            letters_seen.append(lt)
            if not tx:
                errors.append(f"Alternativa {lt or '?'} vazia.")
                score -= 15
            texts_norm.append(re.sub(r"\s+", " ", tx.lower()))
            lengths[lt] = len(tx)
            if re.search(r"(todas|nenhuma)\s+(?:as|das)\s+(anteriores|alternativas|acima)", tx, re.IGNORECASE):
                errors.append(f"Alternativa {lt} usa expressão proibida pelo BNI ('todas/nenhuma das anteriores').")
                score -= 15

        if sorted(letters_seen) != ["A", "B", "C", "D", "E"]:
            errors.append(f"Letras das alternativas fora do padrão A–E: {letters_seen}.")
            score -= 20
        if len(set(texts_norm)) < len(texts_norm):
            errors.append("Há alternativas duplicadas ou idênticas.")
            score -= 25

        # Checagem de viés de tamanho ("gabarito mais longo")
        if corr in lengths:
            dist_lens = [v for k, v in lengths.items() if k != corr and v > 0]
            if dist_lens:
                avg_dist = sum(dist_lens) / len(dist_lens)
                ratio = lengths[corr] / max(1.0, avg_dist)
                if ratio > 1.75 and (lengths[corr] - avg_dist) > 25:
                    warnings.append(
                        f"Possível viés de tamanho: gabarito {corr} ({lengths[corr]} chars) é {ratio:.2f}× maior que a média dos distratores ({avg_dist:.0f} chars)."
                    )
                    score -= 12

        # Checagem de termos absolutos ("sempre/nunca/apenas") nos distratores
        ext_in_dist = sum(
            1 for a in alts if str(a.get("letter") or "").upper() != corr and _EXTREME_WORDS_RE.search(str(a.get("text") or ""))
        )
        if ext_in_dist >= 3:
            warnings.append("Muitos distratores contêm termos absolutos ('sempre', 'nunca', 'apenas') — pode denunciar o gabarito.")
            score -= 8

    if re.search(r"\b(exceto|incorret[ao]|fals[ao])\b", intro, re.IGNORECASE):
        warnings.append("Enunciado usa foco negativo ('exceto/incorreto'); o Guia do INEP recomenda comando afirmativo.")
        score -= 7

    if not isinstance(rationales, dict) or len([k for k in ("A", "B", "C", "D", "E") if str(rationales.get(k, "")).strip()]) < 4:
        warnings.append("Faltam justificativas de erro cognitivo para os 4 distratores.")
        score -= 10

    score = max(0, min(100, score))
    return {
        "passed": len(errors) == 0 and score >= 70,
        "quality_score": score,
        "errors": errors,
        "warnings": warnings,
    }
