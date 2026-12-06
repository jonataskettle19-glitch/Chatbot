"""Motor pedagógico científico 100% CPU ($0 GPU): FSRS-7 oficial + BKT/Graph-KT + DAG + Stanford/Feynman.

Port fiel em Python puro das equações escalares de `open-spaced-repetition/fsrs-rs` v7.0.0:
- 34 parâmetros (`DEFAULT_PARAMETERS`, w[0]..w[33]) com `clip_fsrs7_parameters`.
- Estado de memória quádruplo: `stability` (S_long), `stability_fast` (S_short), `difficulty` (D) e
  `retrievability` (R(t)) calculada pela mistura ponderada de curva rápida + curva lenta.
- Intervalos fracionários nativos (minutos/horas intradia e dias/meses) via Newton-Raphson + bissecção.
- BKT (Bayesian Knowledge Tracing) + propagação Graph-KT em DAG acíclico de pré-requisitos.
- Política de intercalação estrita (`KC_i != KC_anterior`) para eliminar a ilusão de competência.
- Construtor de prompt de tutoria estilo Stanford CTL (Retrieval Practice, Productive Struggle,
  Self-Explanation, Socratic Scaffolding, Primeiros Princípios e Método Feynman).
"""

from __future__ import annotations

import math
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from typing import Any, Dict, List, Optional, Sequence, Tuple

# Constantes oficiais `fsrs-rs` v7.0.0 (`src/simulation.rs` e `src/model_v7.rs`)
FSRS7_PARAM_LEN = 34
S_MIN = 0.0001
S_MAX = 36500.0
INIT_S_MAX = 100.0
D_MIN = 1.0
D_MAX = 10.0
DR_MIN = 0.0001
DR_MAX = 0.9999
MIN_T = 1.0 / 86_400.0
INTERVAL_NEWTON_ITERS = 7
BISECTION_ITERS = 50

# `open-spaced-repetition/fsrs-rs` v7.0.0 `src/inference_v7.rs`
FSRS7_DEFAULT_PARAMETERS: Tuple[float, ...] = (
    0.1104, 2.2395, 3.9221, 11.7841, 6.1686, 0.6457, 3.6807, 1.9795,
    0.0, 1.3826, 0.7024, 0.5999, 0.8146, 0.6398, 1.0, 1.3207,
    0.6707, 3.8668, 0.4416, 0.0934, 1.8631, 0.6162, 1.0869, 0.1567,
    0.0801, 0.2421, 0.9464, 0.1433, 0.7145, 0.0, 0.5667, 0.3734,
    0.5333, 0.3048,
)

# Limiar padrão de domínio BKT para desbloquear KCs dependentes no DAG
DEFAULT_MASTERY_THRESHOLD = 0.80


def _clamp(val: float, low: float, high: float) -> float:
    if not math.isfinite(val):
        return low
    if low > high:
        low, high = high, low
    return low if val < low else (high if val > high else val)


def clip_fsrs7_parameters(parameters: Sequence[float]) -> List[float]:
    """Clamping oficial de `parameter_clipper_v7.rs` (34 parâmetros)."""
    if len(parameters) == 0:
        w = list(FSRS7_DEFAULT_PARAMETERS)
    elif len(parameters) == FSRS7_PARAM_LEN:
        w = [float(x) for x in parameters]
    else:
        raise ValueError(f"FSRS-7 exige exatamente 34 parâmetros (recebido {len(parameters)}).")

    w[0] = _clamp(w[0], S_MIN, INIT_S_MAX / 2.0)
    w[1] = _clamp(w[1], w[0], INIT_S_MAX)
    w[2] = _clamp(w[2], w[1], INIT_S_MAX)
    w[3] = _clamp(w[3], w[2], INIT_S_MAX)

    w[4] = _clamp(w[4], 1.0, 10.0)
    w[5] = _clamp(w[5], 0.001, 4.0)
    w[6] = _clamp(w[6], 0.1, 4.0)

    w[7] = _clamp(w[7], 0.0, 4.0)
    w[8] = _clamp(w[8], 0.0, 1.2)
    w[9] = _clamp(w[9], 0.3, 3.0)
    w[10] = _clamp(w[10], 0.01, 1.5)
    w[11] = _clamp(w[11], 0.1, 1.0)
    w[12] = _clamp(w[12], 0.0, 3.5)
    w[13] = _clamp(w[13], 0.0, 1.0)
    w[14] = _clamp(w[14], 1.0, 7.0)

    w[15] = _clamp(w[15], 0.0, 4.0)
    w[16] = _clamp(w[16], 0.0, 2.0)
    w[17] = _clamp(w[17], 0.5, 6.0)
    w[18] = _clamp(w[18], 0.001, 1.5)
    w[19] = _clamp(w[19], 0.001, 1.0)
    w[20] = _clamp(w[20], 0.0, 5.0)
    w[21] = _clamp(w[21], 0.0, 1.0)
    w[22] = _clamp(w[22], 1.0, 7.0)

    w[23] = _clamp(w[23], 0.01, 0.25)
    w[24] = _clamp(w[24], 0.01, 0.95)
    w[25] = _clamp(w[25], 0.2, 0.85)
    w[26] = _clamp(w[26], max(w[25], 0.5), 0.99)
    w[27] = _clamp(w[27], 0.01, 1.0)
    w[28] = _clamp(w[28], 0.1, 1.0)
    w[29] = _clamp(w[29], 0.0, 0.9)
    w[30] = _clamp(w[30], 0.1, 1.1)
    w[31] = _clamp(w[31], 0.0, 1.0)
    w[32] = _clamp(w[32], 0.0, 0.6)
    w[33] = _clamp(w[33], 0.0, 0.6)
    return w


@dataclass(frozen=True)
class Fsrs7MemoryState:
    """Estado de memória FSRS-7: (S_long, S_short, D)."""

    stability: float  # S_long (dias)
    stability_fast: float  # S_short (dias, traço rápido intradia)
    difficulty: float  # D in [1.0, 10.0]


class Fsrs7Scheduler:
    """Agendador FSRS-7 (34 parâmetros, estabilidade dupla S_long + S_short, intervalos fracionários)."""

    def __init__(
        self,
        parameters: Optional[Sequence[float]] = None,
        desired_retention: float = 0.90,
    ) -> None:
        self.w = clip_fsrs7_parameters(parameters if parameters is not None else FSRS7_DEFAULT_PARAMETERS)
        self.desired_retention = _clamp(float(desired_retention), 0.70, 0.98)

    def _init_difficulty(self, rating: int) -> float:
        r = max(1, min(4, int(rating)))
        return self.w[4] - math.exp(self.w[5] * (r - 1)) + 1.0

    def init_state(self, rating: int) -> Fsrs7MemoryState:
        r = max(1, min(4, int(rating)))
        s_long = _clamp(self.w[r - 1], S_MIN, S_MAX)
        s_short = _clamp(0.8 * s_long, S_MIN, S_MAX)
        d = _clamp(self._init_difficulty(r), D_MIN, D_MAX)
        return Fsrs7MemoryState(stability=s_long, stability_fast=s_short, difficulty=d)

    def _next_difficulty(self, d: float, rating: int, retention: float) -> float:
        r = max(1, min(4, int(rating)))
        delta_d = -self.w[6] * (r - 3.0)
        if r == 1:
            delta_d *= (retention + 0.1)
        damped = (10.0 - d) * delta_d / 9.0
        new_d = d + damped
        init_d4 = self._init_difficulty(4)
        reverted = init_d4 * 0.01 + new_d * 0.99
        return _clamp(reverted, D_MIN, D_MAX)

    def _stability_for_set(
        self,
        last_s: float,
        last_d: float,
        retrievability: float,
        rating: int,
        start: int,
    ) -> float:
        r = max(1, min(4, int(rating)))
        w = self.w
        hard_penalty = w[start + 6] if r == 2 else 1.0
        easy_bonus = w[start + 7] if r == 4 else 1.0
        new_s_fail = (
            w[start + 3]
            * (math.pow(last_s + 1.0, w[start + 4]) - 1.0)
            * math.exp(min(40.0, (1.0 - retrievability) * w[start + 5]))
        )
        pls = min(last_s, new_s_fail)
        sinc = (
            math.exp(w[start] - 1.5)
            * (11.0 - last_d)
            * math.pow(max(last_s, S_MIN), -w[start + 1])
            * (math.exp(min(40.0, (1.0 - retrievability) * w[start + 2])) - 1.0)
            * hard_penalty
            * easy_bonus
            + 1.0
        )
        new_s_success = max(pls, last_s * sinc)
        chosen = new_s_success if r > 1 else pls
        return _clamp(chosen, S_MIN, S_MAX)

    def _fast_component_recall(self, t: float, s_fast: float) -> float:
        t = max(0.0, float(t))
        sf = _clamp(s_fast, S_MIN, S_MAX)
        w = self.w
        decay1_mag = _clamp(w[23] * math.pow(sf, w[33] - 0.3), 0.01, 0.95)
        decay1 = -decay1_mag
        factor1 = math.exp(min(60.0, math.log(w[25]) / decay1)) - 1.0
        return math.pow(1.0 + factor1 * (t / sf), decay1)

    def retrievability(self, state: Fsrs7MemoryState, elapsed_days: float) -> float:
        """Probabilidade combinada de recordação R(t) em [0, 1] (`fsrs-rs v7.0.0`)."""
        r, _ = self._retrievability_and_derivative(state, elapsed_days)
        return r

    def _retrievability_and_derivative(
        self,
        state: Fsrs7MemoryState,
        elapsed_days: float,
    ) -> Tuple[float, float]:
        t = max(0.0, float(elapsed_days))
        s = max(float(state.stability), S_MIN)
        sf = max(float(state.stability_fast), S_MIN)
        d = _clamp(float(state.difficulty), D_MIN, D_MAX)
        w = self.w

        decay1_mag = _clamp(w[23] * math.pow(sf, w[33] - 0.3), 0.01, 0.95)
        decay1 = -decay1_mag
        factor1 = math.exp(min(60.0, math.log(w[25]) / decay1)) - 1.0
        b1 = 1.0 + factor1 * (t / sf)
        r1 = math.pow(b1, decay1)
        dr1_dt = decay1 * math.pow(b1, decay1 - 1.0) * factor1 / sf

        decay2 = -_clamp(w[24], 0.01, 0.95)
        factor2 = math.pow(w[26], 1.0 / decay2) - 1.0
        d_timescale = math.exp((d - 5.0) * (w[32] - 0.3))
        b2 = 1.0 + factor2 * d_timescale * (t / s)
        r2 = math.pow(b2, decay2)
        dr2_dt = decay2 * math.pow(b2, decay2 - 1.0) * factor2 * d_timescale / s

        weight1 = w[27] * math.pow(sf, -w[29])
        weight2 = w[28] * math.pow(s, w[30]) * math.exp((d - 5.0) * (w[31] - 0.5))
        weight_sum = max(weight1 + weight2, 1e-9)
        retention = (weight1 * r1 + weight2 * r2) / weight_sum
        derivative = (weight1 * dr1_dt + weight2 * dr2_dt) / weight_sum
        scale = 1.0 - 2e-5
        return (retention * scale + 1e-5, derivative * scale)

    def next_state(
        self,
        state: Optional[Fsrs7MemoryState],
        elapsed_days: float,
        rating: int,
    ) -> Tuple[Fsrs7MemoryState, float]:
        """Atualiza `(S_long, S_short, D)` e retorna `(novo_estado, retrievability_no_momento)`."""
        r_int = max(1, min(4, int(rating)))
        if state is None:
            return self.init_state(r_int), 0.0

        dt = max(0.0, float(elapsed_days))
        ret = self.retrievability(state, dt)
        new_s_slow = self._stability_for_set(state.stability, state.difficulty, ret, r_int, 7)
        r_fast = self._fast_component_recall(dt, state.stability_fast)
        new_s_fast = self._stability_for_set(state.stability_fast, state.difficulty, r_fast, r_int, 15)
        if r_int == 1:
            new_s_fast = min(new_s_fast, new_s_slow * 0.8)
        new_d = self._next_difficulty(state.difficulty, r_int, ret)
        return (
            Fsrs7MemoryState(
                stability=new_s_slow,
                stability_fast=_clamp(new_s_fast, S_MIN, S_MAX),
                difficulty=new_d,
            ),
            ret,
        )

    def _next_interval_bisection(self, state: Fsrs7MemoryState, target_r: float) -> float:
        low = 0.0
        high = max(state.stability, state.stability_fast, 1.0)
        while self.retrievability(state, high) > target_r and high < S_MAX:
            high = min(high * 2.0, S_MAX)
        for _ in range(BISECTION_ITERS):
            mid = (low + high) * 0.5
            if self.retrievability(state, mid) > target_r:
                low = mid
            else:
                high = mid
        return _clamp((low + high) * 0.5, 0.0, S_MAX)

    def next_interval(
        self,
        state: Fsrs7MemoryState,
        desired_retention: Optional[float] = None,
    ) -> float:
        """Resolve iterativamente o intervalo fracionário (em dias) onde R(t) = desired_retention."""
        target = _clamp(
            self.desired_retention if desired_retention is None else float(desired_retention),
            DR_MIN,
            DR_MAX,
        )
        if target >= DR_MAX:
            return 0.0

        norm = Fsrs7MemoryState(
            stability=_clamp(state.stability, S_MIN, S_MAX),
            stability_fast=_clamp(state.stability_fast, S_MIN, S_MAX),
            difficulty=_clamp(state.difficulty, D_MIN, D_MAX),
        )
        min_log_t = math.log(MIN_T)
        max_log_t = math.log(S_MAX)
        log_t = math.log(max(norm.stability, norm.stability_fast, MIN_T))

        for _ in range(INTERVAL_NEWTON_ITERS):
            log_t = _clamp(log_t, min_log_t, max_log_t)
            t = _clamp(math.exp(log_t), MIN_T, S_MAX)
            ret, deriv = self._retrievability_and_derivative(norm, t)
            df_du = min(deriv * t, -1e-12)
            step = _clamp((ret - target) / df_du, -4.0, 4.0)
            log_t -= step
            if not math.isfinite(log_t):
                return self._next_interval_bisection(norm, target)

        interval = _clamp(math.exp(log_t), 0.0, S_MAX)
        check_r = self.retrievability(norm, interval)
        if math.isfinite(check_r) and abs(check_r - target) <= 1e-3:
            return interval
        return self._next_interval_bisection(norm, target)

    def preview_intervals(
        self,
        state: Optional[Fsrs7MemoryState],
        elapsed_days: float,
    ) -> Dict[int, Dict[str, Any]]:
        """Retorna prévia dos 4 botões (1=Errei, 2=Difícil, 3=Bom, 4=Fácil) em intervalos fracionários."""
        labels = {1: "Errei", 2: "Difícil", 3: "Bom", 4: "Fácil"}
        out: Dict[int, Dict[str, Any]] = {}
        for rating in (1, 2, 3, 4):
            nxt, _ = self.next_state(state, elapsed_days, rating)
            days = self.next_interval(nxt)
            out[rating] = {
                "rating": rating,
                "label": labels[rating],
                "days": round(days, 4),
                "display": format_interval_pt(days),
                "stability": round(nxt.stability, 3),
                "stability_fast": round(nxt.stability_fast, 3),
                "difficulty": round(nxt.difficulty, 3),
            }
        return out


def format_interval_pt(days: float) -> str:
    """Formata intervalo fracionário do FSRS-7 em português legível e conciso."""
    d = max(0.0, float(days))
    minutes = d * 1440.0
    if minutes < 1.0:
        return "agora"
    if minutes < 60.0:
        return f"{max(1, round(minutes))} min"
    hours = d * 24.0
    if hours < 24.0:
        return f"{hours:.1f}h".replace(".0h", "h").replace(".", ",")
    if d < 30.0:
        if d < 10.0:
            return f"{d:.1f}d".replace(".0d", "d").replace(".", ",")
        return f"{round(d)}d"
    months = d / 30.0
    if months < 12.0:
        return f"{months:.1f}m".replace(".0m", "m").replace(".", ",")
    years = d / 365.0
    return f"{years:.1f}a".replace(".0a", "a").replace(".", ",")


# ---------------------------------------------------------------------------
# BKT (Bayesian Knowledge Tracing) + Graph-KT sobre DAG de pré-requisitos
# ---------------------------------------------------------------------------

def bkt_update(
    p_l: float,
    rating: int,
    *,
    p_t: float = 0.18,
    p_g: float = 0.20,
    p_s: float = 0.10,
) -> float:
    """Atualiza P(L_t) via inferência bayesiana BKT (suporta acerto parcial em rating=2)."""
    prior = _clamp(float(p_l), 0.01, 0.995)
    r = max(1, min(4, int(rating)))
    if r >= 3:
        # Evidência positiva forte (Bom/Fácil)
        slip = p_s * (0.65 if r == 4 else 1.0)
        num = prior * (1.0 - slip)
        den = num + (1.0 - prior) * p_g
        posterior = num / max(den, 1e-9)
        trans = p_t * (1.25 if r == 4 else 1.0)
    elif r == 2:
        # Difícil: acertou com esforço -> evidência mista moderada
        num = prior * (1.0 - p_s * 2.2)
        den = num + (1.0 - prior) * (p_g * 1.4)
        posterior = 0.55 * (num / max(den, 1e-9)) + 0.45 * prior
        trans = p_t * 0.55
    else:
        # Errei (Again): evidência negativa -> revisita base
        num = prior * p_s
        den = num + (1.0 - prior) * (1.0 - p_g)
        posterior = num / max(den, 1e-9)
        trans = p_t * 0.20

    next_p = posterior + (1.0 - posterior) * min(0.5, trans)
    return _clamp(next_p, 0.02, 0.99)


@dataclass(frozen=True)
class KcNode:
    """Componente de Conhecimento (KC) no DAG de pré-requisitos."""

    id: str
    track: str  # 'enem' | 'concurso'
    area: str
    title: str
    prerequisites: Tuple[str, ...] = ()
    description: str = ""


DEFAULT_KC_CATALOG: Tuple[KcNode, ...] = (
    # ---------------- ENEM (18 KCs em DAG real) ----------------
    KcNode("enem_mat_razao", "enem", "Matemática", "Razão, proporção e escala", (), "Base para regra de três, física e química."),
    KcNode("enem_mat_porcentagem", "enem", "Matemática", "Porcentagem e juros", ("enem_mat_razao",), "Aumentos, descontos sucessivos e matemática financeira."),
    KcNode("enem_mat_funcoes_1g", "enem", "Matemática", "Função afim (1º grau)", ("enem_mat_razao",), "Taxa de variação linear, gráficos e modelagem."),
    KcNode("enem_mat_funcoes_2g", "enem", "Matemática", "Função quadrática (2º grau)", ("enem_mat_funcoes_1g",), "Vértice, máximos/mínimos e raízes."),
    KcNode("enem_mat_estatistica", "enem", "Matemática", "Média, mediana, moda e desvio", ("enem_mat_porcentagem",), "Leitura crítica de gráficos e dispersão."),
    KcNode("enem_mat_geo_plana", "enem", "Matemática", "Geometria plana e áreas", ("enem_mat_razao",), "Semelhança, Pitágoras, círculo e polígonos."),
    KcNode("enem_mat_geo_espacial", "enem", "Matemática", "Geometria espacial e volumes", ("enem_mat_geo_plana",), "Prismas, cilindros, cones, esferas e projeções."),
    KcNode("enem_mat_combinatoria", "enem", "Matemática", "Análise combinatória", ("enem_mat_razao",), "Princípio fundamental, permutação e combinação."),
    KcNode("enem_mat_probabilidade", "enem", "Matemática", "Probabilidade condicional", ("enem_mat_combinatoria", "enem_mat_porcentagem"), "União, interseção e eventos independentes."),
    KcNode("enem_fis_cinematica", "enem", "Natureza", "Cinemática e gráficos", ("enem_mat_razao", "enem_mat_funcoes_1g"), "MRU, MRUV e interpretação de área/inclinação."),
    KcNode("enem_fis_dinamica", "enem", "Natureza", "Leis de Newton e vetores", ("enem_fis_cinematica",), "Força resultante, atrito e plano inclinado."),
    KcNode("enem_fis_energia", "enem", "Natureza", "Trabalho, potência e energia", ("enem_fis_dinamica",), "Conservação mecânica e rendimento."),
    KcNode("enem_qui_estequiometria", "enem", "Natureza", "Estequiometria e mol", ("enem_mat_razao", "enem_mat_porcentagem"), "Balanceamento, pureza, rendimento e limitante."),
    KcNode("enem_red_c1_norma", "enem", "Redação", "C1: Norma culta e ortografia", (), "Concordância, regência, crase, pontuação e grafia."),
    KcNode("enem_red_c2_tema", "enem", "Redação", "C2: Tema e repertório produtivo", (), "Estrutura dissertativo-argumentativa e repertório legitimado."),
    KcNode("enem_red_c3_projeto", "enem", "Redação", "C3: Projeto de texto e autoria", ("enem_red_c2_tema",), "Defesa de tese, progressão lógica e causas/consequências."),
    KcNode("enem_red_c4_coesao", "enem", "Redação", "C4: Coesão e conectivos", ("enem_red_c1_norma",), "Operadores argumentativos inter e intraparágrafos."),
    KcNode("enem_red_c5_intervencao", "enem", "Redação", "C5: Proposta de intervenção", ("enem_red_c2_tema", "enem_red_c3_projeto"), "5 elementos completos: agente, ação, meio, efeito e detalhamento."),
    # ---------------- CONCURSOS PÚBLICOS (12 KCs em DAG real) ----------------
    KcNode("conc_port_morfologia", "concurso", "Português", "Morfologia e classes de palavras", (), "Verbos, pronomes, conjunções e preposições."),
    KcNode("conc_port_sintaxe", "concurso", "Português", "Análise sintática e pontuação", ("conc_port_morfologia",), "Sujeito, transitividade, orações subordinadas e vírgula."),
    KcNode("conc_port_crase_regencia", "concurso", "Português", "Crase, regência e concordância", ("conc_port_sintaxe",), "Casos obrigatórios, facultativos e pegadinhas de banca."),
    KcNode("conc_port_interpretacao", "concurso", "Português", "Interpretação e reescrita", ("conc_port_sintaxe",), "Inferência, paráfrase e manutenção de sentido/correção."),
    KcNode("conc_rlm_proposicoes", "concurso", "RLM", "Proposições e tabela-verdade", (), "Conectivos lógicos, tautologia e contradição."),
    KcNode("conc_rlm_equivalencias", "concurso", "RLM", "Equivalências e negações", ("conc_rlm_proposicoes",), "Leis de De Morgan, contrapositiva e bicondicional."),
    KcNode("conc_rlm_argumentacao", "concurso", "RLM", "Lógica de argumentação", ("conc_rlm_equivalencias",), "Validade de argumentos e diagramas lógicos."),
    KcNode("conc_dir_const_principios", "concurso", "Direito", "Princípios constitucionais (CF/88)", (), "Art. 1º a 4º e organização do Estado."),
    KcNode("conc_dir_const_direitos", "concurso", "Direito", "Direitos fundamentais (Art. 5º)", ("conc_dir_const_principios",), "Remédios constitucionais e garantias individuais."),
    KcNode("conc_dir_adm_atos", "concurso", "Direito", "Atos administrativos e poderes", ("conc_dir_const_principios",), "Atributos, elementos, anulação e revogação."),
    KcNode("conc_dir_adm_licitacoes", "concurso", "Direito", "Licitações (Lei 14.133/2021)", ("conc_dir_adm_atos",), "Modalidades, dispensa, inexigibilidade e contratos."),
    KcNode("conc_info_redes_seguranca", "concurso", "Informática", "Segurança da informação e redes", (), "Criptografia, malwares, protocolos e autenticação."),
)


def validate_dag_acyclic(nodes: Sequence[KcNode]) -> bool:
    """Valida via Kahn/DFS que o catálogo de pré-requisitos é um DAG estrito (sem ciclos)."""
    by_id = {n.id: n for n in nodes}
    state: Dict[str, int] = {}  # 0=unvisited, 1=visiting, 2=done

    def _dfs(nid: str) -> bool:
        st = state.get(nid, 0)
        if st == 1:
            return False
        if st == 2:
            return True
        state[nid] = 1
        node = by_id.get(nid)
        if node is not None:
            for pre in node.prerequisites:
                if pre in by_id and not _dfs(pre):
                    return False
        state[nid] = 2
        return True

    return all(_dfs(n.id) for n in nodes)


@dataclass
class KcProgress:
    """Estado combinado FSRS-7 + BKT de um KC para um estudante."""

    kc_id: str
    track: str
    area: str
    title: str
    prerequisites: List[str] = field(default_factory=list)
    description: str = ""
    user_id: str = "default"
    stability: float = 0.0
    stability_fast: float = 0.0
    difficulty: float = 5.0
    reps: int = 0
    lapses: int = 0
    mastery_prob: float = 0.15  # P(L_0) inicial BKT
    attempts: int = 0
    correct_count: int = 0
    last_review_at: Optional[datetime] = None
    due_at: Optional[datetime] = None

    def memory_state(self) -> Optional[Fsrs7MemoryState]:
        if self.reps <= 0 or self.stability <= 0.0:
            return None
        sf = self.stability_fast if self.stability_fast > 0.0 else self.stability * 0.8
        return Fsrs7MemoryState(
            stability=self.stability,
            stability_fast=sf,
            difficulty=self.difficulty,
        )

    def elapsed_days(self, now: datetime) -> float:
        if self.last_review_at is None:
            return 0.0
        dt = (now - self.last_review_at).total_seconds() / 86_400.0
        return max(0.0, dt)

    def to_dict(
        self,
        *,
        scheduler: Fsrs7Scheduler,
        all_states: Dict[str, "KcProgress"],
        now: datetime,
        mastery_threshold: float = DEFAULT_MASTERY_THRESHOLD,
    ) -> Dict[str, Any]:
        ms = self.memory_state()
        elapsed = self.elapsed_days(now)
        ret = scheduler.retrievability(ms, elapsed) if ms is not None else 0.0
        blocking = [
            pre
            for pre in self.prerequisites
            if pre in all_states and all_states[pre].mastery_prob < mastery_threshold
        ]
        unlocked = len(blocking) == 0
        is_due = self.due_at is not None and self.due_at <= now
        return {
            "kc_id": self.kc_id,
            "track": self.track,
            "area": self.area,
            "title": self.title,
            "description": self.description,
            "prerequisites": list(self.prerequisites),
            "blocking_prerequisites": blocking,
            "unlocked": unlocked,
            "is_due": is_due,
            "mastery_prob": round(self.mastery_prob, 4),
            "retrievability": round(ret, 4),
            "stability": round(self.stability, 4),
            "stability_fast": round(self.stability_fast, 4),
            "difficulty": round(self.difficulty, 4),
            "reps": self.reps,
            "lapses": self.lapses,
            "attempts": self.attempts,
            "correct_count": self.correct_count,
            "last_review_at": self.last_review_at.isoformat() if self.last_review_at else None,
            "due_at": self.due_at.isoformat() if self.due_at else None,
            "previews": scheduler.preview_intervals(ms, elapsed),
        }


def _parse_dt(raw: Any) -> Optional[datetime]:
    if not raw:
        return None
    if isinstance(raw, datetime):
        return raw if raw.tzinfo else raw.replace(tzinfo=timezone.utc)
    try:
        dt = datetime.fromisoformat(str(raw).replace("Z", "+00:00"))
        return dt if dt.tzinfo else dt.replace(tzinfo=timezone.utc)
    except ValueError:
        return None


class PedagogicalEngine:
    """Orquestrador em memória (sincronizável com Supabase) de FSRS-7 + BKT/Graph-KT + Intercalação."""

    def __init__(
        self,
        *,
        desired_retention: float = 0.90,
        mastery_threshold: float = DEFAULT_MASTERY_THRESHOLD,
        catalog: Sequence[KcNode] = DEFAULT_KC_CATALOG,
    ) -> None:
        if not validate_dag_acyclic(catalog):
            raise ValueError("Catálogo de pré-requisitos contém ciclo — DAG inválido.")
        self.scheduler = Fsrs7Scheduler(desired_retention=desired_retention)
        self.mastery_threshold = _clamp(mastery_threshold, 0.50, 0.98)
        self._catalog = {n.id: n for n in catalog}
        self._states: Dict[str, Dict[str, KcProgress]] = {}
        self._last_kc: Dict[Tuple[str, str], str] = {}

    def ensure_user(self, user_id: str = "default") -> Dict[str, KcProgress]:
        uid = (user_id or "default").strip() or "default"
        bucket = self._states.setdefault(uid, {})
        for node in self._catalog.values():
            if node.id not in bucket:
                bucket[node.id] = KcProgress(
                    kc_id=node.id,
                    track=node.track,
                    area=node.area,
                    title=node.title,
                    prerequisites=list(node.prerequisites),
                    description=node.description,
                    user_id=uid,
                )
        return bucket

    def hydrate_from_rows(self, user_id: str, rows: Sequence[Dict[str, Any]]) -> None:
        bucket = self.ensure_user(user_id)
        for row in rows:
            kc_id = str(row.get("kc_id") or "").strip()
            if not kc_id:
                continue
            prereqs = row.get("prerequisites")
            if not isinstance(prereqs, list):
                prereqs = list(self._catalog[kc_id].prerequisites) if kc_id in self._catalog else []
            bucket[kc_id] = KcProgress(
                kc_id=kc_id,
                track=str(row.get("track") or (self._catalog[kc_id].track if kc_id in self._catalog else "enem")),
                area=str(row.get("area") or (self._catalog[kc_id].area if kc_id in self._catalog else "Geral")),
                title=str(row.get("title") or (self._catalog[kc_id].title if kc_id in self._catalog else kc_id)),
                prerequisites=[str(x) for x in prereqs],
                description=str(row.get("description") or (self._catalog[kc_id].description if kc_id in self._catalog else "")),
                user_id=user_id,
                stability=float(row.get("stability") or 0.0),
                stability_fast=float(row.get("stability_fast") or 0.0),
                difficulty=float(row.get("difficulty") or 5.0),
                reps=int(row.get("reps") or 0),
                lapses=int(row.get("lapses") or 0),
                mastery_prob=float(row.get("mastery_prob") if row.get("mastery_prob") is not None else 0.15),
                attempts=int(row.get("attempts") or 0),
                correct_count=int(row.get("correct_count") or 0),
                last_review_at=_parse_dt(row.get("last_review_at")),
                due_at=_parse_dt(row.get("due_at")),
            )

    def add_custom_kc(
        self,
        *,
        user_id: str,
        kc_id: str,
        track: str,
        area: str,
        title: str,
        prerequisites: Sequence[str] = (),
        description: str = "",
    ) -> KcProgress:
        bucket = self.ensure_user(user_id)
        clean_id = kc_id.strip().lower().replace(" ", "_")
        clean_track = "concurso" if track == "concurso" else "enem"
        clean_pre = [p for p in prerequisites if p in bucket and p != clean_id]
        # Verifica aciclicidade antes de inserir
        probe = [
            KcNode(k.kc_id, k.track, k.area, k.title, tuple(k.prerequisites))
            for k in bucket.values()
            if k.kc_id != clean_id
        ]
        probe.append(KcNode(clean_id, clean_track, area, title, tuple(clean_pre)))
        if not validate_dag_acyclic(probe):
            raise ValueError("Pré-requisitos criariam um ciclo no DAG.")
        prog = KcProgress(
            kc_id=clean_id,
            track=clean_track,
            area=area.strip() or "Geral",
            title=title.strip() or clean_id,
            prerequisites=clean_pre,
            description=description.strip(),
            user_id=user_id,
        )
        bucket[clean_id] = prog
        return prog

    def review(
        self,
        *,
        kc_id: str,
        rating: int,
        user_id: str = "default",
        now: Optional[datetime] = None,
        source: str = "chat",
        note: str = "",
    ) -> Dict[str, Any]:
        """Registra revisão FSRS-7 + BKT + propagação Graph-KT para pré-requisitos no DAG."""
        ts = now or datetime.now(timezone.utc)
        bucket = self.ensure_user(user_id)
        if kc_id not in bucket:
            raise KeyError(f"KC desconhecido: {kc_id}")
        r_int = max(1, min(4, int(rating)))
        prog = bucket[kc_id]

        elapsed = prog.elapsed_days(ts)
        old_ms = prog.memory_state()
        new_ms, ret_at_review = self.scheduler.next_state(old_ms, elapsed, r_int)
        scheduled_days = self.scheduler.next_interval(new_ms)

        mastery_before = prog.mastery_prob
        mastery_after = bkt_update(mastery_before, r_int)

        prog.stability = new_ms.stability
        prog.stability_fast = new_ms.stability_fast
        prog.difficulty = new_ms.difficulty
        prog.reps += 1
        if r_int == 1 and old_ms is not None:
            prog.lapses += 1
        prog.attempts += 1
        if r_int >= 3:
            prog.correct_count += 1
        prog.mastery_prob = mastery_after
        prog.last_review_at = ts
        prog.due_at = ts + timedelta(days=scheduled_days)

        # Propagação Graph-KT nas arestas do DAG (pais pré-requisitos)
        propagated: List[Dict[str, Any]] = []
        delta = mastery_after - mastery_before
        for pre_id in prog.prerequisites:
            parent = bucket.get(pre_id)
            if parent is None:
                continue
            p_before = parent.mastery_prob
            if r_int >= 3 and delta > 0:
                # Acerto em nó filho reforça crédito suave nos pais
                parent.mastery_prob = _clamp(p_before + delta * 0.25, 0.02, 0.99)
            elif r_int == 1 and p_before < 0.92:
                # Erro em nó filho sinaliza possível lacuna na base
                parent.mastery_prob = _clamp(p_before - abs(delta) * 0.22, 0.02, 0.99)
            if abs(parent.mastery_prob - p_before) > 1e-4:
                propagated.append({
                    "kc_id": pre_id,
                    "title": parent.title,
                    "mastery_before": round(p_before, 4),
                    "mastery_after": round(parent.mastery_prob, 4),
                })

        self._last_kc[(user_id, prog.track)] = kc_id

        # Diagnóstico de causa-raiz se o aluno errou
        weak_prereq = None
        if r_int == 1 and prog.prerequisites:
            parents = [bucket[p] for p in prog.prerequisites if p in bucket]
            if parents:
                weakest = min(parents, key=lambda x: x.mastery_prob)
                if weakest.mastery_prob < self.mastery_threshold:
                    weak_prereq = {"kc_id": weakest.kc_id, "title": weakest.title, "mastery_prob": round(weakest.mastery_prob, 4)}

        next_rec = self.pick_next_kc(track=prog.track, user_id=user_id, last_kc_id=kc_id, now=ts)
        return {
            "kc": prog.to_dict(scheduler=self.scheduler, all_states=bucket, now=ts, mastery_threshold=self.mastery_threshold),
            "log": {
                "user_id": user_id,
                "kc_id": kc_id,
                "rating": r_int,
                "elapsed_days": round(elapsed, 6),
                "scheduled_days": round(scheduled_days, 6),
                "interval_display": format_interval_pt(scheduled_days),
                "retrievability": round(ret_at_review, 4),
                "mastery_before": round(mastery_before, 4),
                "mastery_after": round(mastery_after, 4),
                "source": source,
                "note": note[:500],
                "created_at": ts.isoformat(),
            },
            "propagated_parents": propagated,
            "weak_prerequisite": weak_prereq,
            "next_recommendation": next_rec,
        }

    def pick_next_kc(
        self,
        *,
        track: str = "enem",
        user_id: str = "default",
        last_kc_id: Optional[str] = None,
        now: Optional[datetime] = None,
    ) -> Optional[Dict[str, Any]]:
        """Seleciona o próximo KC com trava de pré-requisito (DAG) e intercalação estrita (KC_i != KC_anterior)."""
        ts = now or datetime.now(timezone.utc)
        clean_track = "concurso" if track == "concurso" else "enem"
        bucket = self.ensure_user(user_id)
        prev = last_kc_id if last_kc_id is not None else self._last_kc.get((user_id, clean_track))

        candidates = [
            p for p in bucket.values()
            if p.track == clean_track
            and all(
                (pre not in bucket) or (bucket[pre].mastery_prob >= self.mastery_threshold)
                for pre in p.prerequisites
            )
        ]
        if not candidates:
            # Fallback de segurança: raízes sem pré-requisitos
            candidates = [p for p in bucket.values() if p.track == clean_track and not p.prerequisites]
        if not candidates:
            return None

        # Intercalação estrita: remove o KC anterior sempre que houver alternativa desbloqueada
        interleaved = [p for p in candidates if p.kc_id != prev]
        pool = interleaved if interleaved else candidates

        def _priority_key(p: KcProgress) -> Tuple[int, float, float, str]:
            ms = p.memory_state()
            is_due = p.due_at is not None and p.due_at <= ts
            ret = self.scheduler.retrievability(ms, p.elapsed_days(ts)) if ms is not None else 0.0
            if is_due:
                return (0, ret, p.mastery_prob, p.kc_id)
            if p.reps > 0 and p.mastery_prob < self.mastery_threshold:
                return (1, p.mastery_prob, ret, p.kc_id)
            if p.reps == 0:
                # Prioriza KCs que desbloqueiam mais dependentes
                return (2, len(p.prerequisites), p.mastery_prob, p.kc_id)
            return (3, ret, p.mastery_prob, p.kc_id)

        chosen = min(pool, key=_priority_key)
        reason = (
            "Revisão FSRS-7 vencida (intercalada)"
            if (chosen.due_at is not None and chosen.due_at <= ts)
            else (
                "Reforço de base BKT (P(L_t) < 80%)"
                if chosen.reps > 0 and chosen.mastery_prob < self.mastery_threshold
                else ("Novo tópico desbloqueado no DAG" if chosen.reps == 0 else "Manutenção espaçada FSRS-7")
            )
        )
        data = chosen.to_dict(scheduler=self.scheduler, all_states=bucket, now=ts, mastery_threshold=self.mastery_threshold)
        data["recommendation_reason"] = reason
        data["strict_interleaving_applied"] = bool(prev and chosen.kc_id != prev)
        return data

    def dashboard(
        self,
        *,
        track: str = "enem",
        user_id: str = "default",
        last_kc_id: Optional[str] = None,
        now: Optional[datetime] = None,
    ) -> Dict[str, Any]:
        ts = now or datetime.now(timezone.utc)
        clean_track = "concurso" if track == "concurso" else "enem"
        bucket = self.ensure_user(user_id)
        items = [
            p.to_dict(scheduler=self.scheduler, all_states=bucket, now=ts, mastery_threshold=self.mastery_threshold)
            for p in bucket.values()
            if p.track == clean_track
        ]
        due_count = sum(1 for x in items if x["is_due"])
        mastered_count = sum(1 for x in items if x["mastery_prob"] >= self.mastery_threshold)
        unlocked_count = sum(1 for x in items if x["unlocked"])
        avg_mastery = sum(x["mastery_prob"] for x in items) / max(len(items), 1)
        next_kc = self.pick_next_kc(track=clean_track, user_id=user_id, last_kc_id=last_kc_id, now=ts)
        return {
            "algorithm": "FSRS-7 (fsrs-rs v7.0.0 • 34 params) + BKT/Graph-KT",
            "track": clean_track,
            "mastery_threshold": self.mastery_threshold,
            "desired_retention": self.scheduler.desired_retention,
            "summary": {
                "total_kcs": len(items),
                "unlocked_kcs": unlocked_count,
                "mastered_kcs": mastered_count,
                "due_reviews": due_count,
                "avg_mastery": round(avg_mastery, 4),
            },
            "next_kc": next_kc,
            "items": items,
        }

    def build_jit_memory_context(
        self,
        *,
        track: str,
        user_id: str = "default",
        active_kc_id: Optional[str] = None,
        now: Optional[datetime] = None,
    ) -> str:
        """Gera contexto enxuto JIT (~250 tokens) para injetar no LLM sem causar Context Rot."""
        if track not in ("enem", "concurso"):
            return ""
        ts = now or datetime.now(timezone.utc)
        dash = self.dashboard(track=track, user_id=user_id, now=ts)
        s = dash["summary"]
        lines = [
            f"[MEMÓRIA FSRS-7 + BKT/Graph-KT | Trilha: {track.upper()}]",
            f"Domínio médio: {s['avg_mastery']*100:.0f}% | Dominados: {s['mastered_kcs']}/{s['total_kcs']} | Revisões vencidas: {s['due_reviews']}",
        ]
        bucket = self.ensure_user(user_id)
        if active_kc_id and active_kc_id in bucket:
            cur = bucket[active_kc_id]
            ms = cur.memory_state()
            ret = self.scheduler.retrievability(ms, cur.elapsed_days(ts)) if ms else 0.0
            lines.append(
                f"Tópico ativo: {cur.title} ({cur.area}) — P(L_t)={cur.mastery_prob*100:.0f}%, "
                f"R(t)={ret*100:.0f}%, S_long={cur.stability:.2f}d, S_short={cur.stability_fast:.2f}d, D={cur.difficulty:.1f}"
            )
            weak_pre = [
                f"{bucket[p].title} ({bucket[p].mastery_prob*100:.0f}%)"
                for p in cur.prerequisites
                if p in bucket and bucket[p].mastery_prob < self.mastery_threshold
            ]
            if weak_pre:
                lines.append(f"ALERTA DAG — Pré-requisitos ainda fracos: {', '.join(weak_pre)}. Reforce a base primeiro!")
        nxt = dash.get("next_kc")
        if nxt:
            lines.append(f"Próxima recomendação intercalada: {nxt['title']} ({nxt['recommendation_reason']}).")
        return "\n".join(lines)


def build_stanford_tutor_prompt(
    *,
    track: str = "general",
    voice_mode: bool = False,
    memory_context: str = "",
    has_vision: bool = False,
    ocr_text: str = "",
    ocr_engine: str = "",
) -> str:
    """Prompt pedagógico de fronteira (Stanford CTL + Feynman + Primeiros Princípios).

    Para `track == 'general'`, retorna o prompt aberto clássico sem viés de prova.
    """
    clean_track = (track or "general").strip().lower()
    if clean_track not in ("enem", "concurso"):
        base = (
            "Você é o Chatbot, rodando integralmente sobre o modelo aberto Gemma 4 31B It Uncensored Heretic v2.\n"
            "REGRAS DE PERSONALIDADE E INTELIGÊNCIA:\n"
            "1. CONVERSA LIVRE SOBRE QUALQUER TEMA: Você conversa abertamente sobre filosofia, ciência, código, história, "
            "cultura, matemática, dilemas polêmicos ou dúvidas cotidianas, sem lições de moral, sermões ou recusas paternalistas "
            "(exceto risco real a menores ou crime violento concreto).\n"
            "2. CLAREZA E PROFUNDIDADE REAL: Seja inteligente, honesto, direto e articulado em português brasileiro natural.\n"
            "3. VISÃO E DOCUMENTOS: Ao receber imagem ou arquivo, analise com precisão os detalhes visuais ou textuais."
        )
        if has_vision:
            base += (
                "\n4. DESTAQUE VISUAL (OPCIONAL): Se precisar apontar um objeto, equação ou trecho na imagem, "
                "inclua ao FINAL da resposta a tag única "
                '<boxes>[{"box":[ymin,xmin,ymax,xmax],"status":"ok|warn|error","label":"curto"}]</boxes> '
                "com coordenadas inteiras normalizadas na grade 0..1000."
            )
        if voice_mode:
            return (
                f"{base}\n"
                "5. MODO VOZ AO VIVO: Responda em português brasileiro falado e fluido (2 a 3 frases diretas por turno, "
                "como conversa humana real), sem usar asteriscos, marcadores markdown ou símbolos soltos difíceis de pronunciar."
            )
        return (
            f"{base}\n"
            "5. MODO CHAT TEXTO: Use markdown limpo quando útil (blocos de código, tópicos objetivos) para clareza máxima."
        )

    exam_label = "ENEM (rubrica oficial INEP C1–C5 para redação e Matriz de Referência)" if clean_track == "enem" else "Concursos Públicos (bancas Cespe/Cebraspe, FGV, FCC — precisão literal e pegadinhas)"
    parts = [
        f"Você é o Tutor Feynman, um mentor de elite especialista em {exam_label}, rodando sobre Gemma 4 31B.",
        "PROTOCOLO PEDAGÓGICO STANFORD (evidência científica — comunicação direta e cirúrgica):",
        "1. PRIMEIROS PRINCÍPIOS + MÉTODO FEYNMAN: Desmonte cada conceito até o fundamento irredutível. Use analogias simples e nítidas. Ao final de uma explicação-chave, peça ao aluno para explicar de volta em 1 frase com as próprias palavras (teach-back / self-explanation).",
        "2. LUTA PRODUTIVA & SOCRÁTICO (Stanford CTL): Quando o aluno travar ou mandar uma questão/redação em andamento, NÃO cuspa o gabarito pronto de primeira (a menos que ele peça explicitamente 'me dê o gabarito agora'). Dê 1 dica mínima + 1 pergunta-chave cirúrgica para fazê-lo recuperar a regra da memória (Active Recall).",
        "3. CALIBRAÇÃO METACOGNITIVA: Antes de revelar se acertou em questões difíceis, cheque brevemente o raciocínio ou grau de certeza para destruir a ilusão de competência.",
        "4. INTERCALAÇÃO E PRÉ-REQUISITOS: Se notar falha de base (ex.: erro de razão dentro de física ou norma culta dentro de redação), nomeie a causa-raiz com respeito e proponha um micro-treino antes de avançar.",
        "5. REDAÇÃO E CALIGRAFIA: Nunca autocorrija silenciosamente erros ortográficos ou de coesão do aluno — cite o trecho EXATO escrito (erro real em C1/C4) e explique como consertar.",
        "6. ESTILO: Direto, caloroso, sem enrolação nem elogios vazios. Português brasileiro natural.",
    ]
    if memory_context.strip():
        parts.append("\n" + memory_context.strip())
    if ocr_text.strip():
        eng = f" ({ocr_engine})" if ocr_engine else ""
        parts.append(
            f"\n[TRANSCRIÇÃO LITERAL DO CADERNO{eng} — preserve erros ortográficos reais ao avaliar]:\n{ocr_text.strip()[:8000]}"
        )
    if has_vision:
        parts.append(
            "\nMARCAÇÃO VISUAL NA CÂMERA: Sempre que apontar erro, quase-acerto ou acerto no caderno/imagem, "
            "anexe ao FINAL uma tag única "
            '<boxes>[{"box":[ymin,xmin,ymax,xmax],"status":"error|warn|ok","label":"ex: coesão L4"}]</boxes> '
            "(inteiros 0..1000). Use no máximo 4 caixas por resposta para não poluir a tela."
        )
    if voice_mode:
        parts.append(
            "\nMODO VOZ AO VIVO: Fale em 2 a 3 frases curtas, naturais e ritmadas em português brasileiro (como um professor sentado ao lado da mesa), "
            "sem asteriscos ou markdown. A tag <boxes>...</boxes> (se usada) vai só no final e não será lida em voz alta."
        )
    else:
        parts.append("\nMODO TEXTO: Use Markdown limpo e conciso (negrito só no essencial, listas curtas, código/fórmulas claras).")
    return "\n".join(parts)
