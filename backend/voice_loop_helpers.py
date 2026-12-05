"""Utilitários compartilhados do loop mãos-livres: filtro de `<thought>` e buffer por frases para TTS."""

from __future__ import annotations

import re
from typing import List, Tuple

_SENTENCE_BREAK_RE = re.compile(r"([.!?\n]+)(?:\s+|$)")


class ThoughtStreamFilter:
    """Separa tokens visíveis de blocos `<thought>...</thought>` e `<|channel>thought...<channel|>` em streaming."""

    OPEN_TAGS = ("<thought>", "<|channel>thought")
    CLOSE_TAGS = ("</thought>", "<channel|>")

    def __init__(self) -> None:
        self._buf = ""
        self._in_thought = False
        self._max_tag = max(len(t) for t in (*self.OPEN_TAGS, *self.CLOSE_TAGS))

    def feed(self, token: str) -> Tuple[str, str]:
        """Retorna `(thinking_delta, visible_delta)` garantindo que pensamentos nunca vazem para o TTS."""
        if not token:
            return ("", "")
        self._buf += token
        thoughts: List[str] = []
        visibles: List[str] = []

        while self._buf:
            if self._in_thought:
                close_hit = self._find_earliest(self._buf, self.CLOSE_TAGS)
                if close_hit is not None:
                    idx, tag = close_hit
                    if idx > 0:
                        thoughts.append(self._buf[:idx])
                    self._buf = self._buf[idx + len(tag) :]
                    self._in_thought = False
                    continue
                keep = max(len(t) for t in self.CLOSE_TAGS) - 1
                if len(self._buf) > keep:
                    thoughts.append(self._buf[:-keep])
                    self._buf = self._buf[-keep:]
                break

            open_hit = self._find_earliest(self._buf, self.OPEN_TAGS)
            if open_hit is not None:
                idx, tag = open_hit
                if idx > 0:
                    visibles.append(self._buf[:idx])
                self._buf = self._buf[idx + len(tag) :]
                self._in_thought = True
                continue
            keep = max(len(t) for t in self.OPEN_TAGS) - 1
            if len(self._buf) > keep:
                visibles.append(self._buf[:-keep])
                self._buf = self._buf[-keep:]
            break

        return ("".join(thoughts), "".join(visibles))

    def flush(self) -> Tuple[str, str]:
        rem = self._buf
        self._buf = ""
        if not rem:
            return ("", "")
        if self._in_thought:
            self._in_thought = False
            return (rem, "")
        return ("", rem)

    @staticmethod
    def _find_earliest(text: str, tags: Tuple[str, ...]) -> Tuple[int, str] | None:
        best: Tuple[int, str] | None = None
        for tag in tags:
            pos = text.find(tag)
            if pos >= 0 and (best is None or pos < best[0]):
                best = (pos, tag)
        return best


class SentenceBuffer:
    """Acumula tokens visíveis e dispara frases completas imediatamente ao detectar `.`, `!`, `?` ou `\\n`."""

    def __init__(self, min_chars: int = 8) -> None:
        self._buf = ""
        self._min_chars = min_chars

    def push(self, text: str) -> List[str]:
        if not text:
            return []
        self._buf += text
        out: List[str] = []
        while True:
            match = _SENTENCE_BREAK_RE.search(self._buf)
            if not match:
                break
            candidate = self._buf[: match.end()].strip()
            # Evita quebrar abreviações ou números decimais muito curtos se ainda houver apenas `.`
            if len(candidate) < self._min_chars and match.group(1) == ".":
                # Procura próximo separador após este ponto
                nxt = _SENTENCE_BREAK_RE.search(self._buf, match.end())
                if not nxt:
                    break
                candidate = self._buf[: nxt.end()].strip()
                self._buf = self._buf[nxt.end() :].lstrip()
            else:
                self._buf = self._buf[match.end() :].lstrip()
            clean = clean_for_speech(candidate)
            if clean:
                out.append(clean)
        return out

    def flush(self) -> str:
        clean = clean_for_speech(self._buf)
        self._buf = ""
        return clean


def clean_for_speech(text: str) -> str:
    cleaned = re.sub(r"\[([^\]]+)\]\([^\)]+\)", r"\1", text)
    cleaned = re.sub(r"[*`#_~>|]+", " ", cleaned)
    cleaned = re.sub(r"\s+", " ", cleaned).strip()
    return cleaned
