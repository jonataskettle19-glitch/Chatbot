"""Ingestão reprodutível das questões reais do ENEM (2009–2025) + parâmetros TRI oficiais do INEP no Supabase.

Fontes públicas utilizadas:
1. 2009–2023 (questões + URLs de imagens): `https://api.enem.dev/v1/exams/{year}/questions` (provas públicas INEP).
2. 2022–2024 (questões 2024 + descrições acessíveis de imagens do caderno ledor): `maritaca-ai/enem` (HuggingFace, Apache-2.0).
3. 2025 (181 questões reais Dia 1 + Dia 2): `rlimazzz/enem-2025-d1-multimodal` e `rlimazzz/enem-2025-d2-multimodal` (HuggingFace).
4. Parâmetros TRI oficiais (`NU_PARAM_A`, `NU_PARAM_B`, `NU_PARAM_C`, `CO_ITEM`, `CO_HABILIDADE`, `IN_ITEM_ABAN`):
   microdados oficiais `ITENS_PROVA_2009.csv` .. `ITENS_PROVA_2025.csv` (espelhados de dados abertos INEP).
5. Catálogo histórico completo `1998–2025` (28 edições) com links oficiais dos PDFs no portal INEP.

Uso:
    SUPABASE_URL=... SUPABASE_SERVICE_ROLE_KEY=... python scripts/ingest_enem_supabase.py
"""

from __future__ import annotations

import csv
import io
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor, as_completed
from typing import Any, Dict, List, Optional, Tuple

PORTAL_INEP_URL = (
    "https://www.gov.br/inep/pt-br/areas-de-atuacao/avaliacao-e-exames-educacionais/enem/provas-e-gabaritos"
)
ITENS_CSV_BASE = (
    "https://raw.githubusercontent.com/alexsantossp71-lgtm/desafio_enem/main/tri/fontes"
)
MARITACA_BASE = "https://huggingface.co/datasets/maritaca-ai/enem/resolve/main"
ENEM_DEV_BASE = "https://api.enem.dev/v1"
HF_ROWS_BASE = "https://datasets-server.huggingface.co/rows"

# Mapeamento oficial aproximado dos 5 eixos cognitivos predominantes por habilidade (H1..H30)
def infer_eixo(area: str, hab: Optional[int]) -> str:
    if not hab or hab < 1 or hab > 30:
        return ""
    if area == "LC":
        if hab in (1, 2, 3, 4, 5, 6, 7, 8, 12, 13, 14, 18, 19, 20, 25, 26, 27, 28, 29, 30):
            return "DL"
        if hab in (9, 10, 11, 15, 16, 17, 21, 22):
            return "CF"
        return "CA" if hab in (23, 24) else "DL"
    if area == "MT":
        if hab in (1, 6, 10, 15, 19, 24, 27):
            return "DL"
        if hab in (2, 7, 11, 16, 20, 25, 28):
            return "CF"
        if hab in (3, 8, 12, 17, 21, 26, 29):
            return "SP"
        if hab in (4, 9, 13, 18, 22, 30):
            return "CA"
        return "EP"
    if area == "CH":
        mod = (hab - 1) % 5
        return ("CF", "DL", "CA", "SP", "EP")[mod]
    if area == "CN":
        if hab in (1, 5, 8, 13, 17, 20, 24, 28):
            return "CF"
        if hab in (2, 6, 9, 14, 18, 21, 25, 29):
            return "DL"
        if hab in (3, 7, 11, 15, 19, 22, 26):
            return "SP"
        if hab in (4, 10, 12, 16, 23, 27, 30):
            return "EP"
    return "SP"


def difficulty_band_from_b(param_b: Optional[float]) -> str:
    if param_b is None:
        return "media"
    if param_b < -0.5:
        return "facil"
    if param_b < 0.75:
        return "media"
    if param_b < 1.75:
        return "dificil"
    return "muito_dificil"


def _http_get(url: str, *, timeout: int = 35, retries: int = 4) -> bytes:
    last_err: Optional[Exception] = None
    for attempt in range(retries):
        try:
            req = urllib.request.Request(
                url,
                headers={"User-Agent": "TutorFeynman-ENEM-Ingest/1.0 (educational)"},
            )
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return resp.read()
        except urllib.error.HTTPError as e:
            last_err = e
            if e.code in (429, 500, 502, 503, 504):
                wait = min(12.0, 1.5 * (2**attempt))
                time.sleep(wait)
                continue
            raise
        except Exception as e:
            last_err = e
            time.sleep(1.2 * (attempt + 1))
    raise RuntimeError(f"GET failed for {url}: {last_err}")


def _parse_float(raw: Any) -> Optional[float]:
    if raw is None:
        return None
    s = str(raw).strip().replace(",", ".")
    if not s or s.lower() in ("nan", "none", "null", "na"):
        return None
    try:
        v = float(s)
        return v if (v == v and abs(v) < 1e6) else None
    except ValueError:
        return None


def _parse_int(raw: Any) -> Optional[int]:
    f = _parse_float(raw)
    if f is None:
        return None
    return int(round(f))


def discipline_to_area(discipline: str, q_index: int, year: int) -> str:
    d = (discipline or "").strip().lower()
    if "linguag" in d or "portug" in d or "ingl" in d or "espanh" in d or "literat" in d or "arte" in d:
        return "LC"
    if "human" in d or "hist" in d or "geogr" in d or "filos" in d or "sociol" in d:
        return "CH"
    if "naturez" in d or "fís" in d or "fisic" in d or "quím" in d or "quimic" in d or "biolog" in d:
        return "CN"
    if "matem" in d:
        return "MT"
    # Fallback oficial pela numeração do ENEM (2009–2016: D1=CH+CN, D2=LC+MT; 2017+: D1=LC+CH, D2=CN+MT)
    if year <= 2016:
        if 1 <= q_index <= 45:
            return "CH"
        if 46 <= q_index <= 90:
            return "CN"
        if 91 <= q_index <= 135:
            return "LC"
        return "MT"
    if 1 <= q_index <= 45:
        return "LC"
    if 46 <= q_index <= 90:
        return "CH"
    if 91 <= q_index <= 135:
        return "CN"
    return "MT"


def normalize_language(raw_lang: Any, title_or_subj: str = "") -> str:
    s = f"{raw_lang or ''} {title_or_subj or ''}".lower()
    if "ingl" in s or "english" in s:
        return "ingles"
    if "espanh" in s or "spanish" in s:
        return "espanhol"
    return ""


def make_question_id(year: int, q_index: int, language: str = "") -> str:
    if language in ("ingles", "espanhol"):
        return f"enem-{year}-{q_index:03d}-{language[:2]}"
    return f"enem-{year}-{q_index:03d}"


def build_official_exam_catalog() -> List[Dict[str, Any]]:
    """Retorna todas as 28 edições históricas do ENEM (1998–2025) com links oficiais INEP."""
    rows: List[Dict[str, Any]] = []
    for year in range(1998, 2026):
        is_modern = year >= 2009
        if year >= 2020:
            d1_pdf = f"https://download.inep.gov.br/enem/provas_e_gabaritos/{year}_PV_impresso_D1_CD1.pdf"
            d2_pdf = f"https://download.inep.gov.br/enem/provas_e_gabaritos/{year}_PV_impresso_D2_CD7.pdf"
            d1_key = f"https://download.inep.gov.br/enem/provas_e_gabaritos/{year}_GB_impresso_D1_CD1.pdf"
            d2_key = f"https://download.inep.gov.br/enem/provas_e_gabaritos/{year}_GB_impresso_D2_CD7.pdf"
            note = "Novo ENEM (TRI 3PL • 180 questões + 5 língua estrangeira extra + Redação). Dia 1: LC+CH (Azul CD1); Dia 2: CN+MT (Azul CD7)."
        elif year >= 2017:
            d1_pdf = f"https://download.inep.gov.br/educacao_basica/enem/provas/{year}/cad_1_prova_azul_{year}.pdf"
            d2_pdf = f"https://download.inep.gov.br/educacao_basica/enem/provas/{year}/cad_7_prova_azul_{year}.pdf"
            d1_key = f"https://download.inep.gov.br/educacao_basica/enem/gabaritos/{year}/cad_1_gabarito_azul_{year}.pdf"
            d2_key = f"https://download.inep.gov.br/educacao_basica/enem/gabaritos/{year}/cad_7_gabarito_azul_{year}.pdf"
            note = "Novo ENEM (TRI 3PL • 180 questões + Redação). Dia 1: LC+CH; Dia 2: CN+MT."
        elif year >= 2009:
            d1_pdf = f"https://download.inep.gov.br/educacao_basica/enem/provas/{year}/dia1_caderno1_azul.pdf"
            d2_pdf = f"https://download.inep.gov.br/educacao_basica/enem/provas/{year}/dia2_caderno7_azul.pdf"
            d1_key = f"https://download.inep.gov.br/educacao_basica/enem/gabaritos/{year}/dia1_caderno1_azul.pdf"
            d2_key = f"https://download.inep.gov.br/educacao_basica/enem/gabaritos/{year}/dia2_caderno7_azul.pdf"
            note = "Novo ENEM (TRI 3PL • 180 questões + Redação). Dia 1: CH+CN; Dia 2: LC+MT."
        else:
            d1_pdf = ""
            d2_pdf = ""
            d1_key = ""
            d2_key = ""
            note = "ENEM Antigo (TCT • 63 questões objetivas + Redação, sem TRI). PDFs oficiais disponíveis no portal do INEP."
        rows.append(
            {
                "year": year,
                "title": f"ENEM {year}",
                "format_era": "novo_tri" if is_modern else "antigo_tct",
                "has_tri": is_modern,
                "official_question_count": 180 if is_modern else 63,
                "ingested_question_count": 0,
                "tri_calibrated_count": 0,
                "portal_url": PORTAL_INEP_URL,
                "day1_pdf_url": d1_pdf,
                "day2_pdf_url": d2_pdf,
                "day1_key_url": d1_key,
                "day2_key_url": d2_key,
                "notes": note,
            }
        )
    return rows


def fetch_enem_dev_year(year: int) -> List[Dict[str, Any]]:
    """Baixa todas as questões de um ano (2009–2023) via api.enem.dev."""
    out: List[Dict[str, Any]] = []
    offset = 0
    limit = 50
    while True:
        url = f"{ENEM_DEV_BASE}/exams/{year}/questions?limit={limit}&offset={offset}"
        data = json.loads(_http_get(url, timeout=30).decode("utf-8"))
        qs = data.get("questions") or []
        for q in qs:
            idx = int(q.get("index") or 0)
            if idx <= 0:
                continue
            disc = str(q.get("discipline") or "")
            lang = normalize_language(q.get("language"), str(q.get("title") or ""))
            area = discipline_to_area(disc, idx, year)
            alts_clean: List[Dict[str, Any]] = []
            for a in q.get("alternatives") or []:
                letter = str(a.get("letter") or "").strip().upper()
                if letter not in ("A", "B", "C", "D", "E"):
                    continue
                alts_clean.append(
                    {
                        "letter": letter,
                        "text": str(a.get("text") or "").strip(),
                        "file": a.get("file") or "",
                        "is_correct": bool(a.get("isCorrect", False)),
                    }
                )
            corr = str(q.get("correctAlternative") or "").strip().upper()
            if corr not in ("A", "B", "C", "D", "E"):
                corr = ""
            files = [str(f) for f in (q.get("files") or []) if f]
            qid = make_question_id(year, idx, lang)
            out.append(
                {
                    "id": qid,
                    "year": year,
                    "question_index": idx,
                    "area": area,
                    "discipline": disc,
                    "language": lang,
                    "caderno_cor": "AZUL",
                    "title": str(q.get("title") or f"Questão {idx} - ENEM {year}").strip(),
                    "context": str(q.get("context") or "").strip(),
                    "alternatives_intro": str(q.get("alternativesIntroduction") or "").strip(),
                    "alternatives": alts_clean,
                    "correct_alternative": corr,
                    "is_canceled": corr == "",
                    "files": files,
                    "image_descriptions": [],
                    "co_item": None,
                    "co_habilidade": None,
                    "eixo_cognitivo": "",
                    "param_a": None,
                    "param_b": None,
                    "param_c": None,
                    "difficulty_band": "media",
                    "distractor_rationales": {},
                    "is_ai_generated": False,
                    "anchor_question_ids": [],
                    "source": "inep-public/enem.dev",
                }
            )
        meta = data.get("metadata") or {}
        if not meta.get("hasMore") or not qs:
            break
        offset += len(qs)
        time.sleep(0.15)
    return out


def _split_context_and_intro(full_text: str) -> Tuple[str, str]:
    txt = (full_text or "").strip()
    if not txt:
        return "", ""
    parts = [p.strip() for p in re.split(r"\n\s*\n", txt) if p.strip()]
    if len(parts) >= 2:
        return "\n\n".join(parts[:-1]), parts[-1]
    return "", txt


def fetch_maritaca_year(year: int) -> List[Dict[str, Any]]:
    """Baixa JSONL Apache-2.0 de maritaca-ai/enem (2022, 2023, 2024)."""
    url = f"{MARITACA_BASE}/{year}.jsonl"
    raw = _http_get(url, timeout=45).decode("utf-8")
    rows: List[Dict[str, Any]] = []
    seen_ids: set[str] = set()
    for line in raw.splitlines():
        line = line.strip()
        if not line:
            continue
        obj = json.loads(line)
        raw_id = str(obj.get("id") or "")
        m = re.search(r"(\d+)", raw_id)
        if not m:
            continue
        idx = int(m.group(1))
        if idx <= 0:
            continue
        lang = ""
        if idx <= 5:
            if "esp" in raw_id.lower():
                lang = "espanhol"
            elif "ing" in raw_id.lower():
                lang = "ingles"
            else:
                q_low = str(obj.get("question") or "").lower()
                # Heurística simples para distinguir 1..5 inglês vs espanhol
                es_hits = sum(w in q_low for w in (" los ", " las ", " para ", " con ", " que ", " una ", " del ", "ñ", "¿", "¡"))
                en_hits = sum(w in q_low for w in (" the ", " and ", " with ", " that ", " for ", " have ", " from ", " this "))
                if es_hits > en_hits:
                    lang = "espanhol"
                elif en_hits > 0:
                    lang = "ingles"
                else:
                    lang = "espanhol" if make_question_id(year, idx, "ingles") in seen_ids else "ingles"
        qid = make_question_id(year, idx, lang)
        if qid in seen_ids and idx <= 5:
            alt_lang = "espanhol" if lang == "ingles" else "ingles"
            lang = alt_lang
            qid = make_question_id(year, idx, lang)
        seen_ids.add(qid)

        area = discipline_to_area("", idx, year)
        disc_map = {
            "LC": "linguagens",
            "CH": "ciencias-humanas",
            "CN": "ciencias-natureza",
            "MT": "matematica",
        }
        ctx, intro = _split_context_and_intro(str(obj.get("question") or ""))
        label = str(obj.get("label") or "").strip().upper()
        if label not in ("A", "B", "C", "D", "E"):
            label = ""
        letters = ("A", "B", "C", "D", "E")
        alts_clean: List[Dict[str, Any]] = []
        for i, atxt in enumerate(obj.get("alternatives") or []):
            if i >= 5:
                break
            lt = letters[i]
            alts_clean.append(
                {
                    "letter": lt,
                    "text": str(atxt or "").strip(),
                    "file": "",
                    "is_correct": lt == label,
                }
            )
        descs = [str(d).strip() for d in (obj.get("description") or []) if str(d).strip()]
        title_suffix = f" ({lang.capitalize()})" if lang else ""
        rows.append(
            {
                "id": qid,
                "year": year,
                "question_index": idx,
                "area": area,
                "discipline": disc_map[area],
                "language": lang,
                "caderno_cor": "AZUL",
                "title": f"Questão {idx}{title_suffix} - ENEM {year}",
                "context": ctx,
                "alternatives_intro": intro,
                "alternatives": alts_clean,
                "correct_alternative": label,
                "is_canceled": label == "",
                "files": [],
                "image_descriptions": descs,
                "co_item": None,
                "co_habilidade": None,
                "eixo_cognitivo": "",
                "param_a": None,
                "param_b": None,
                "param_c": None,
                "difficulty_band": "media",
                "distractor_rationales": {},
                "is_ai_generated": False,
                "anchor_question_ids": [],
                "source": "inep-public/maritaca-ai-apache2",
            }
        )
    return rows


def fetch_enem_2025() -> List[Dict[str, Any]]:
    """Baixa as 181 questões reais do ENEM 2025 via HuggingFace datasets-server."""
    out: List[Dict[str, Any]] = []
    seen_ids: set[str] = set()
    for ds in ("rlimazzz/enem-2025-d1-multimodal", "rlimazzz/enem-2025-d2-multimodal"):
        url = (
            f"{HF_ROWS_BASE}?dataset={urllib.parse.quote(ds, safe='')}"
            "&config=default&split=train&offset=0&length=100"
        )
        data = json.loads(_http_get(url, timeout=45).decode("utf-8"))
        for wrapper in data.get("rows") or []:
            r = wrapper.get("row") or {}
            m = re.search(r"(\d+)", str(r.get("num") or ""))
            if not m:
                continue
            idx = int(m.group(1))
            if idx <= 0:
                continue
            subj = str(r.get("subject") or "").strip()
            lang = normalize_language("", subj) if idx <= 5 else ""
            if idx <= 5 and not lang:
                lang = "espanhol" if make_question_id(2025, idx, "ingles") in seen_ids else "ingles"
            qid = make_question_id(2025, idx, lang)
            if qid in seen_ids:
                continue
            seen_ids.add(qid)
            area = discipline_to_area(subj, idx, 2025)
            ctx, intro = _split_context_and_intro(str(r.get("statement") or ""))
            ans = str(r.get("answer") or "").strip().upper()
            if ans not in ("A", "B", "C", "D", "E"):
                ans = ""
            labels = r.get("alternatives_label") or ["A", "B", "C", "D", "E"]
            texts = r.get("alternatives_text") or []
            alt_imgs = r.get("alternatives_images") or []
            alts_clean: List[Dict[str, Any]] = []
            for i in range(min(5, len(labels))):
                lt = str(labels[i] or "").strip().upper()
                if lt not in ("A", "B", "C", "D", "E"):
                    continue
                atxt = str(texts[i] or "").strip() if i < len(texts) else ""
                aimg = ""
                if i < len(alt_imgs) and isinstance(alt_imgs[i], dict):
                    aimg = str(alt_imgs[i].get("src") or "")
                alts_clean.append(
                    {
                        "letter": lt,
                        "text": atxt,
                        "file": aimg,
                        "is_correct": lt == ans,
                    }
                )
            files: List[str] = []
            s_img = r.get("statement_image")
            if isinstance(s_img, dict) and s_img.get("src"):
                files.append(str(s_img["src"]))
            elif isinstance(s_img, list):
                for si in s_img:
                    if isinstance(si, dict) and si.get("src"):
                        files.append(str(si["src"]))
            title_suffix = f" ({lang.capitalize()})" if lang else ""
            out.append(
                {
                    "id": qid,
                    "year": 2025,
                    "question_index": idx,
                    "area": area,
                    "discipline": subj or area,
                    "language": lang,
                    "caderno_cor": "AZUL",
                    "title": f"Questão {idx}{title_suffix} - ENEM 2025",
                    "context": ctx,
                    "alternatives_intro": intro,
                    "alternatives": alts_clean,
                    "correct_alternative": ans,
                    "is_canceled": ans == "",
                    "files": files,
                    "image_descriptions": [],
                    "co_item": None,
                    "co_habilidade": None,
                    "eixo_cognitivo": "",
                    "param_a": None,
                    "param_b": None,
                    "param_c": None,
                    "difficulty_band": "media",
                    "distractor_rationales": {},
                    "is_ai_generated": False,
                    "anchor_question_ids": [],
                    "source": "inep-public/hf-enem-2025",
                }
            )
    return out


def fetch_itens_prova_csv(year: int) -> List[Dict[str, Any]]:
    """Baixa ITENS_PROVA_{year}.csv oficial do INEP com parâmetros TRI (a, b, c) e CO_HABILIDADE."""
    url = f"{ITENS_CSV_BASE}/ITENS_PROVA_{year}.csv"
    raw_bytes = _http_get(url, timeout=35)
    try:
        text = raw_bytes.decode("utf-8-sig")
    except UnicodeDecodeError:
        text = raw_bytes.decode("latin-1", errors="replace")
    first_line = text.splitlines()[0] if text else ""
    delim = ";" if first_line.count(";") >= first_line.count(",") else ","
    reader = csv.DictReader(io.StringIO(text), delimiter=delim)
    rows: List[Dict[str, Any]] = []
    for rec in reader:
        norm = {(k or "").strip().upper(): (v or "").strip() for k, v in rec.items() if k}
        pos = _parse_int(norm.get("CO_POSICAO"))
        area = norm.get("SG_AREA", "").upper()
        if not pos or area not in ("LC", "CH", "CN", "MT"):
            continue
        tp_raw = _parse_int(norm.get("TP_LINGUA"))
        lang = "ingles" if tp_raw == 0 else ("espanhol" if tp_raw == 1 else "")
        rows.append(
            {
                "co_posicao": pos,
                "sg_area": area,
                "co_prova": norm.get("CO_PROVA", ""),
                "tx_cor": norm.get("TX_COR", "").upper() or "AZUL",
                "tp_lingua": lang,
                "co_item": _parse_int(norm.get("CO_ITEM")),
                "tx_gabarito": norm.get("TX_GABARITO", "").upper(),
                "co_habilidade": _parse_int(norm.get("CO_HABILIDADE")),
                "in_item_aban": _parse_int(norm.get("IN_ITEM_ABAN")) == 1,
                "param_a": _parse_float(norm.get("NU_PARAM_A")),
                "param_b": _parse_float(norm.get("NU_PARAM_B")),
                "param_c": _parse_float(norm.get("NU_PARAM_C")),
            }
        )
    return rows


def merge_tri_for_year(
    year: int,
    questions: List[Dict[str, Any]],
    itens_rows: List[Dict[str, Any]],
) -> Tuple[int, Dict[str, str]]:
    """Auto-detecta o CO_PROVA/cor exato de cada área por concordância máxima de TX_GABARITO e mescla TRI."""
    by_area_q: Dict[str, List[Dict[str, Any]]] = defaultdict(list)
    for q in questions:
        by_area_q[q["area"]].append(q)

    # Agrupa linhas do CSV por (area, co_prova)
    by_area_prova: Dict[Tuple[str, str], Dict[Tuple[int, str], Dict[str, Any]]] = defaultdict(dict)
    prova_color: Dict[Tuple[str, str], str] = {}
    for it in itens_rows:
        key_ap = (it["sg_area"], it["co_prova"])
        prova_color[key_ap] = it["tx_cor"]
        by_area_prova[key_ap][(it["co_posicao"], it["tp_lingua"])] = it
        if it["tp_lingua"] == "":
            by_area_prova[key_ap][(it["co_posicao"], "")] = it

    matched_total = 0
    chosen_colors: Dict[str, str] = {}

    for area, qlist in by_area_q.items():
        candidates = [(cp, mapping) for (ar, cp), mapping in by_area_prova.items() if ar == area]
        if not candidates:
            continue
        best_score = -1.0
        best_cp = ""
        best_map: Dict[Tuple[int, str], Dict[str, Any]] = {}
        best_hits = 0
        best_compared = 0
        best_offset = 0

        for cp, mapping in candidates:
            cor = prova_color.get((area, cp), "")
            for off in (0, -45, 45, -90, 90, -135, 135):
                hits = 0
                compared = 0
                has_params = 0
                for q in qlist:
                    corr = q["correct_alternative"]
                    pos_try = q["question_index"] + off
                    it = mapping.get((pos_try, q["language"])) or mapping.get((pos_try, ""))
                    if not it:
                        continue
                    if it["param_a"] is not None and it["param_b"] is not None:
                        has_params += 1
                    if corr and it["tx_gabarito"] in ("A", "B", "C", "D", "E"):
                        compared += 1
                        if it["tx_gabarito"] == corr:
                            hits += 1
                if compared < 10:
                    continue
                ratio = hits / compared
                tie_bonus = (0.002 if "AZUL" in cor else 0.0) + (0.001 if off == 0 else 0.0) + (has_params * 1e-5)
                score = ratio + tie_bonus
                if score > best_score:
                    best_score = score
                    best_cp = cp
                    best_map = mapping
                    best_hits = hits
                    best_compared = compared
                    best_offset = off

        if not best_cp or (best_compared > 0 and best_hits / best_compared < 0.75):
            chosen_colors[area] = f"NO_MATCH({best_hits}/{best_compared})"
            continue

        cor = prova_color.get((area, best_cp), "AZUL")
        chosen_colors[area] = f"{cor}#{best_cp}(off={best_offset},{best_hits}/{best_compared})"
        for q in qlist:
            pos_try = q["question_index"] + best_offset
            it = best_map.get((pos_try, q["language"])) or best_map.get((pos_try, ""))
            if not it:
                continue
            q["caderno_cor"] = cor
            q["co_item"] = it["co_item"]
            hab = it["co_habilidade"]
            if hab and 1 <= hab <= 30:
                q["co_habilidade"] = hab
                q["eixo_cognitivo"] = infer_eixo(area, hab)
            if it["in_item_aban"]:
                q["is_canceled"] = True
            if it["param_a"] is not None and it["param_b"] is not None:
                q["param_a"] = round(it["param_a"], 5)
                q["param_b"] = round(it["param_b"], 5)
                q["param_c"] = round(it["param_c"], 5) if it["param_c"] is not None else 0.2
                q["difficulty_band"] = difficulty_band_from_b(q["param_b"])
                matched_total += 1
    return matched_total, chosen_colors


def supabase_upsert(
    supabase_url: str,
    service_key: str,
    table: str,
    rows: List[Dict[str, Any]],
    *,
    on_conflict: str,
    batch_size: int = 120,
) -> int:
    base = supabase_url.rstrip("/")
    total = 0
    for i in range(0, len(rows), batch_size):
        chunk = rows[i : i + batch_size]
        payload = json.dumps(chunk, ensure_ascii=False).encode("utf-8")
        req = urllib.request.Request(
            f"{base}/rest/v1/{table}?on_conflict={urllib.parse.quote(on_conflict)}",
            data=payload,
            method="POST",
            headers={
                "apikey": service_key,
                "Authorization": f"Bearer {service_key}",
                "Content-Type": "application/json",
                "Prefer": "resolution=merge-duplicates,return=minimal",
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                if resp.status not in (200, 201, 204):
                    raise RuntimeError(f"Unexpected status {resp.status}")
        except urllib.error.HTTPError as e:
            err_body = e.read().decode("utf-8", errors="replace")[:500]
            raise RuntimeError(f"Supabase upsert {table} batch {i}: HTTP {e.code} -> {err_body}") from None
        total += len(chunk)
    return total


def main() -> int:
    sb_url = os.environ.get("SUPABASE_URL", "").strip()
    sb_key = os.environ.get("SUPABASE_SERVICE_ROLE_KEY", "").strip()
    if not sb_url or not sb_key:
        print("ERRO: defina SUPABASE_URL e SUPABASE_SERVICE_ROLE_KEY.", file=sys.stderr)
        return 1

    print("[1/5] Baixando questões reais ENEM 2009–2023 (api.enem.dev)...", flush=True)
    questions_by_year: Dict[int, List[Dict[str, Any]]] = {}
    with ThreadPoolExecutor(max_workers=3) as pool:
        futs = {pool.submit(fetch_enem_dev_year, yr): yr for yr in range(2009, 2024)}
        for fut in as_completed(futs):
            yr = futs[fut]
            qs = fut.result()
            questions_by_year[yr] = qs
            print(f"  - ENEM {yr}: {len(qs)} questões", flush=True)

    print("[2/5] Baixando maritaca-ai/enem (Apache-2.0: 2024 + audiodescrições 2022–2023)...", flush=True)
    for yr in (2022, 2023):
        try:
            mqs = fetch_maritaca_year(yr)
            desc_map = {q["id"]: q["image_descriptions"] for q in mqs if q["image_descriptions"]}
            enriched = 0
            for q in questions_by_year.get(yr, []):
                if q["id"] in desc_map:
                    q["image_descriptions"] = desc_map[q["id"]]
                    enriched += 1
            print(f"  - ENEM {yr}: {enriched} questões enriquecidas com descrição acessível", flush=True)
        except Exception as e:
            print(f"  - AVISO maritaca {yr}: {e}", flush=True)

    q2024 = fetch_maritaca_year(2024)
    questions_by_year[2024] = q2024
    print(f"  - ENEM 2024: {len(q2024)} questões", flush=True)

    print("[3/5] Baixando ENEM 2025 (Dia 1 + Dia 2)...", flush=True)
    q2025 = fetch_enem_2025()
    questions_by_year[2025] = q2025
    print(f"  - ENEM 2025: {len(q2025)} questões", flush=True)

    print("[4/5] Baixando microdados oficiais INEP ITENS_PROVA (2009–2025) e mesclando TRI (a, b, c)...", flush=True)
    tri_counts: Dict[int, int] = {}
    with ThreadPoolExecutor(max_workers=4) as pool:
        futs = {pool.submit(fetch_itens_prova_csv, yr): yr for yr in range(2009, 2026)}
        for fut in as_completed(futs):
            yr = futs[fut]
            try:
                itens = fut.result()
                matched, colors = merge_tri_for_year(yr, questions_by_year.get(yr, []), itens)
                tri_counts[yr] = matched
                print(f"  - TRI {yr}: {matched}/{len(questions_by_year.get(yr, []))} calibradas | {colors}", flush=True)
            except Exception as e:
                tri_counts[yr] = 0
                print(f"  - AVISO TRI {yr}: {e}", flush=True)

    print("[5/5] Gravando catálogo (1998–2025) e questões no Supabase...", flush=True)
    exams = build_official_exam_catalog()
    for ex in exams:
        yr = ex["year"]
        ex["ingested_question_count"] = len(questions_by_year.get(yr, []))
        ex["tri_calibrated_count"] = tri_counts.get(yr, 0)

    up_exams = supabase_upsert(sb_url, sb_key, "chatbot_enem_exams", exams, on_conflict="year", batch_size=50)
    all_questions: List[Dict[str, Any]] = []
    seen_global: set[str] = set()
    for yr in sorted(questions_by_year.keys()):
        for q in questions_by_year[yr]:
            if q["id"] in seen_global:
                continue
            seen_global.add(q["id"])
            all_questions.append(q)

    up_q = supabase_upsert(sb_url, sb_key, "chatbot_enem_questions", all_questions, on_conflict="id", batch_size=120)
    total_tri = sum(1 for q in all_questions if q["param_a"] is not None and q["param_b"] is not None)
    total_hab = sum(1 for q in all_questions if q["co_habilidade"] is not None)
    print(
        f"INGEST_DONE: exams={up_exams} (1998-2025), questions={up_q} (2009-2025), "
        f"tri_calibrated={total_tri}, with_habilidade={total_hab}",
        flush=True,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
