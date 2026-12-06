"""Cliente assíncrono leve para persistir turnos, FSRS-7/BKT e metadados R2 no Supabase sem bloquear voz."""

from __future__ import annotations

import os
from contextlib import suppress
from typing import Any, Dict, List, Optional, Sequence

import httpx


class SupabaseStore:
    """Persiste conversas, mensagens, estados FSRS-7/BKT e mídias R2 no Supabase PostgREST."""

    def __init__(
        self,
        supabase_url: Optional[str] = None,
        supabase_key: Optional[str] = None,
    ) -> None:
        self.url = (supabase_url if supabase_url is not None else os.environ.get("SUPABASE_URL", "")).strip().rstrip("/")
        self.key = (
            supabase_key
            if supabase_key is not None
            else (os.environ.get("SUPABASE_SERVICE_ROLE_KEY", "") or os.environ.get("SUPABASE_KEY", ""))
        ).strip()

    @property
    def configured(self) -> bool:
        return bool(self.url and self.key)

    def _headers(self, extra: Optional[Dict[str, str]] = None) -> Dict[str, str]:
        h = {
            "apikey": self.key,
            "Authorization": f"Bearer {self.key}",
            "Content-Type": "application/json",
        }
        if extra:
            h.update(extra)
        return h

    async def persist_turn(
        self,
        *,
        conversation_id: str,
        user_text: str,
        assistant_reply: str,
        thinking_text: str = "",
        source: str = "voice",
    ) -> bool:
        """Grava turno do usuário e resposta final do assistente no Supabase."""
        if not self.configured or not conversation_id:
            return False
        safe_source = source if source in ("text", "voice", "camera") else "text"
        title = (user_text.strip()[:48] or "Conversa por voz").replace("\n", " ")
        async with httpx.AsyncClient(timeout=10.0) as client:
            with suppress(Exception):
                await client.post(
                    f"{self.url}/rest/v1/chatbot_conversations",
                    headers=self._headers({"Prefer": "resolution=merge-duplicates"}),
                    json={"id": conversation_id, "title": title},
                )
            rows: List[Dict[str, Any]] = []
            if user_text.strip():
                rows.append({
                    "conversation_id": conversation_id,
                    "role": "user",
                    "content": user_text.strip(),
                    "thinking": "",
                    "source": safe_source,
                })
            if assistant_reply.strip():
                rows.append({
                    "conversation_id": conversation_id,
                    "role": "assistant",
                    "content": assistant_reply.strip(),
                    "thinking": thinking_text.strip(),
                    "source": safe_source,
                })
            if not rows:
                return True
            resp = await client.post(
                f"{self.url}/rest/v1/chatbot_messages",
                headers=self._headers(),
                json=rows,
            )
            return resp.status_code in (200, 201, 204)

    async def fetch_history(self, limit: int = 25) -> List[Dict[str, Any]]:
        if not self.configured:
            return []
        async with httpx.AsyncClient(timeout=8.0) as client:
            resp = await client.get(
                f"{self.url}/rest/v1/chatbot_conversations",
                headers=self._headers(),
                params={"select": "id,title,updated_at", "order": "updated_at.desc", "limit": str(limit)},
            )
            if resp.status_code != 200:
                return []
            return resp.json()

    async def fetch_messages(self, conversation_id: str) -> List[Dict[str, Any]]:
        if not self.configured or not conversation_id:
            return []
        async with httpx.AsyncClient(timeout=8.0) as client:
            resp = await client.get(
                f"{self.url}/rest/v1/chatbot_messages",
                headers=self._headers(),
                params={
                    "select": "role,content,thinking,source,created_at",
                    "conversation_id": f"eq.{conversation_id}",
                    "order": "created_at.asc",
                },
            )
            if resp.status_code != 200:
                return []
            return resp.json()

    # ---------------- FSRS-7 + BKT/Graph-KT ----------------

    async def fetch_kc_states(self, user_id: str = "default") -> List[Dict[str, Any]]:
        if not self.configured:
            return []
        async with httpx.AsyncClient(timeout=8.0) as client:
            resp = await client.get(
                f"{self.url}/rest/v1/chatbot_kc_states",
                headers=self._headers(),
                params={"user_id": f"eq.{user_id}", "select": "*"},
            )
            if resp.status_code != 200:
                return []
            return resp.json()

    async def upsert_kc_states(self, rows: Sequence[Dict[str, Any]]) -> bool:
        if not self.configured or not rows:
            return False
        async with httpx.AsyncClient(timeout=10.0) as client:
            resp = await client.post(
                f"{self.url}/rest/v1/chatbot_kc_states",
                headers=self._headers({"Prefer": "resolution=merge-duplicates"}),
                json=list(rows),
            )
            return resp.status_code in (200, 201, 204)

    async def insert_review_log(self, row: Dict[str, Any]) -> bool:
        if not self.configured or not row:
            return False
        payload = {
            "user_id": row.get("user_id", "default"),
            "kc_id": row.get("kc_id", ""),
            "rating": int(row.get("rating", 3)),
            "elapsed_days": float(row.get("elapsed_days", 0.0)),
            "scheduled_days": float(row.get("scheduled_days", 0.0)),
            "retrievability": float(row.get("retrievability", 0.0)),
            "mastery_before": float(row.get("mastery_before", 0.15)),
            "mastery_after": float(row.get("mastery_after", 0.15)),
            "source": str(row.get("source", "chat")),
            "note": str(row.get("note", ""))[:500],
        }
        async with httpx.AsyncClient(timeout=10.0) as client:
            resp = await client.post(
                f"{self.url}/rest/v1/chatbot_review_logs",
                headers=self._headers(),
                json=payload,
            )
            return resp.status_code in (200, 201, 204)

    # ---------------- Cloudflare R2 media metadata ----------------

    async def insert_media_asset(self, row: Dict[str, Any]) -> bool:
        if not self.configured or not row.get("r2_key"):
            return False
        async with httpx.AsyncClient(timeout=10.0) as client:
            resp = await client.post(
                f"{self.url}/rest/v1/chatbot_media_assets",
                headers=self._headers({"Prefer": "resolution=merge-duplicates"}),
                json=row,
            )
            return resp.status_code in (200, 201, 204)

    async def fetch_media_assets(
        self,
        *,
        conversation_id: Optional[str] = None,
        limit: int = 20,
    ) -> List[Dict[str, Any]]:
        if not self.configured:
            return []
        params: Dict[str, str] = {
            "select": "id,r2_key,kind,mime_type,bytes_size,ocr_text,ocr_engine,highlights,created_at,expires_at",
            "order": "created_at.desc",
            "limit": str(limit),
        }
        if conversation_id:
            params["conversation_id"] = f"eq.{conversation_id}"
        async with httpx.AsyncClient(timeout=8.0) as client:
            resp = await client.get(
                f"{self.url}/rest/v1/chatbot_media_assets",
                headers=self._headers(),
                params=params,
            )
            if resp.status_code != 200:
                return []
            return resp.json()

    # ---------------- ENEM real bank + TRI + Simulados ----------------

    async def fetch_enem_exams(self) -> List[Dict[str, Any]]:
        if not self.configured:
            return []
        async with httpx.AsyncClient(timeout=10.0) as client:
            resp = await client.get(
                f"{self.url}/rest/v1/chatbot_enem_exams",
                headers=self._headers(),
                params={"select": "*", "order": "year.desc"},
            )
            return resp.json() if resp.status_code == 200 else []

    async def fetch_enem_questions(
        self,
        *,
        year: Optional[int] = None,
        area: Optional[str] = None,
        co_habilidade: Optional[int] = None,
        difficulty_band: Optional[str] = None,
        language: Optional[str] = None,
        search_text: Optional[str] = None,
        include_ai: bool = True,
        only_ai: bool = False,
        only_calibrated: bool = False,
        exclude_canceled: bool = True,
        limit: int = 30,
        offset: int = 0,
        columns: str = (
            "id,year,question_index,area,discipline,language,caderno_cor,title,context,"
            "alternatives_intro,alternatives,correct_alternative,is_canceled,files,"
            "image_descriptions,co_item,co_habilidade,eixo_cognitivo,param_a,param_b,"
            "param_c,difficulty_band,distractor_rationales,is_ai_generated,anchor_question_ids,source"
        ),
    ) -> List[Dict[str, Any]]:
        if not self.configured:
            return []
        params: Dict[str, str] = {
            "select": columns,
            "order": "year.desc,question_index.asc",
            "limit": str(max(1, min(1000, int(limit)))),
            "offset": str(max(0, int(offset))),
        }
        if year is not None:
            params["year"] = f"eq.{int(year)}"
        if area:
            ar = area.strip().upper()
            if ar in ("LC", "CH", "CN", "MT"):
                params["area"] = f"eq.{ar}"
        if co_habilidade is not None:
            params["co_habilidade"] = f"eq.{int(co_habilidade)}"
        if difficulty_band and difficulty_band in ("facil", "media", "dificil", "muito_dificil"):
            params["difficulty_band"] = f"eq.{difficulty_band}"
        if language and language.lower() in ("ingles", "espanhol"):
            params["or"] = f"(language.eq.,language.eq.{language.lower()})"
        if only_ai:
            params["is_ai_generated"] = "eq.true"
        elif not include_ai:
            params["is_ai_generated"] = "eq.false"
        if only_calibrated:
            params["param_a"] = "not.is.null"
            params["param_b"] = "not.is.null"
        if exclude_canceled:
            params["is_canceled"] = "eq.false"
        if search_text and search_text.strip():
            safe = search_text.strip().replace(",", " ").replace("(", " ").replace(")", " ")[:80]
            params["context"] = f"ilike.*{safe}*"
        async with httpx.AsyncClient(timeout=15.0) as client:
            resp = await client.get(
                f"{self.url}/rest/v1/chatbot_enem_questions",
                headers=self._headers(),
                params=params,
            )
            return resp.json() if resp.status_code == 200 else []

    async def fetch_enem_questions_by_ids(self, ids: List[str]) -> List[Dict[str, Any]]:
        clean = [str(i).strip() for i in ids if str(i).strip()]
        if not self.configured or not clean:
            return []
        out: List[Dict[str, Any]] = []
        async with httpx.AsyncClient(timeout=15.0) as client:
            for start in range(0, len(clean), 100):
                chunk = clean[start : start + 100]
                in_clause = ",".join(chunk)
                resp = await client.get(
                    f"{self.url}/rest/v1/chatbot_enem_questions",
                    headers=self._headers(),
                    params={"select": "*", "id": f"in.({in_clause})"},
                )
                if resp.status_code == 200:
                    out.extend(resp.json())
        return out

    async def upsert_enem_question(self, row: Dict[str, Any]) -> bool:
        if not self.configured or not row.get("id"):
            return False
        async with httpx.AsyncClient(timeout=12.0) as client:
            resp = await client.post(
                f"{self.url}/rest/v1/chatbot_enem_questions?on_conflict=id",
                headers=self._headers({"Prefer": "resolution=merge-duplicates,return=minimal"}),
                json=row,
            )
            return resp.status_code in (200, 201, 204)

    async def upsert_enem_simulado(self, row: Dict[str, Any]) -> bool:
        if not self.configured or not row.get("id"):
            return False
        async with httpx.AsyncClient(timeout=12.0) as client:
            resp = await client.post(
                f"{self.url}/rest/v1/chatbot_enem_simulados?on_conflict=id",
                headers=self._headers({"Prefer": "resolution=merge-duplicates,return=minimal"}),
                json=row,
            )
            return resp.status_code in (200, 201, 204)

    async def fetch_enem_simulado(self, simulado_id: str) -> Optional[Dict[str, Any]]:
        if not self.configured or not simulado_id:
            return None
        async with httpx.AsyncClient(timeout=10.0) as client:
            resp = await client.get(
                f"{self.url}/rest/v1/chatbot_enem_simulados",
                headers=self._headers(),
                params={"select": "*", "id": f"eq.{simulado_id}", "limit": "1"},
            )
            if resp.status_code != 200:
                return None
            rows = resp.json()
            return rows[0] if rows else None

    async def list_enem_simulados(self, user_id: str = "default", limit: int = 20) -> List[Dict[str, Any]]:
        if not self.configured:
            return []
        async with httpx.AsyncClient(timeout=10.0) as client:
            resp = await client.get(
                f"{self.url}/rest/v1/chatbot_enem_simulados",
                headers=self._headers(),
                params={
                    "select": "id,user_id,title,mode,target_count,areas,status,tri_results,created_at,updated_at",
                    "user_id": f"eq.{user_id}",
                    "order": "updated_at.desc",
                    "limit": str(max(1, min(100, limit))),
                },
            )
            return resp.json() if resp.status_code == 200 else []
