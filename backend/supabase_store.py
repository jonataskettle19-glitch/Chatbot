"""Cliente assíncrono leve para persistir turnos (transcrição + resposta) no Supabase sem bloquear voz."""

from __future__ import annotations

import os
from contextlib import suppress
from typing import Any, Dict, List, Optional

import httpx


class SupabaseStore:
    """Persiste conversas e mensagens no Supabase PostgREST em background."""

    def __init__(
        self,
        supabase_url: Optional[str] = None,
        supabase_key: Optional[str] = None,
    ) -> None:
        self.url = (supabase_url or os.environ.get("SUPABASE_URL", "")).strip().rstrip("/")
        self.key = (
            supabase_key
            or os.environ.get("SUPABASE_SERVICE_ROLE_KEY", "")
            or os.environ.get("SUPABASE_KEY", "")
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
                    "source": source,
                })
            if assistant_reply.strip():
                rows.append({
                    "conversation_id": conversation_id,
                    "role": "assistant",
                    "content": assistant_reply.strip(),
                    "thinking": thinking_text.strip(),
                    "source": source,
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
