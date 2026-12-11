"""Agente de Pesquisa Web em Tempo Real ($0,00 por busca) para o Chatbot v5.4.0.

Arquitetura paralela sem intermediários pagos e sem contorno de CAPTCHA:
1. Destilação determinística de query (<1 ms): remove muletas de voz/texto e preserva entidades, siglas e anos.
2. Fan-out paralelo em fontes abertas ($0,00):
   - DDGS meta-search (`ddgs`, timeout rígido 4.2 s)
   - Google News RSS (PT-BR e/ou EN-US conforme idioma/termos)
   - Wikipedia REST API (PT/EN com User-Agent compatível)
   - Hacker News Algolia API (histórias técnicas/startups)
3. Leitura paralela limpa (até 3 páginas HTTPS abertas em <= 2.6 s) extraindo texto puro via HTMLParser.
4. Entrega de contexto factual datado + lista estruturada de fontes clicáveis para Flutter e PWA,
   preservando 100% intacto o `system_prompt` personalizado do usuário.
"""

from __future__ import annotations

import asyncio
import html
import re
import time
import urllib.parse
import xml.etree.ElementTree as ET
import unicodedata
from dataclasses import dataclass, field
from datetime import datetime, timezone
from html.parser import HTMLParser
from typing import Any, Dict, List, Optional, Tuple

import httpx

try:
    from ddgs import DDGS  # type: ignore[import-untyped]
except Exception:  # pragma: no cover - fallback gracioso se ddgs não estiver instalado
    DDGS = None  # type: ignore[assignment]

USER_AGENT = "ChatbotWebResearch/5.4 (+https://github.com/jonataskettle19-glitch/Chatbot)"
_HEADERS = {
    "User-Agent": USER_AGENT,
    "Accept": "text/html,application/xhtml+xml,application/xml,application/json;q=0.9,*/*;q=0.8",
    "Accept-Language": "pt-BR,pt;q=0.9,en-US;q=0.8,en;q=0.7",
}

# Gatilho explícito quando web_search="auto" (não interfere em conversas normais)
_AUTO_SEARCH_RE = re.compile(
    r"\b("
    r"pesquis[aeo]r?\s+na\s+(web|internet|world\s+wide\s+web)|"
    r"busc[aeou]r?\s+na\s+(web|internet|online)|"
    r"procur[aeo]r?\s+na\s+(web|internet)|"
    r"vai\s+na\s+(web|internet|world\s+wide\s+web)|"
    r"naveg[aeo]r?\s+na\s+(web|internet)|"
    r"olh[aeo]r?\s+na\s+internet|"
    r"search\s+(the\s+)?(web|internet|online)|"
    r"look\s+up\s+online"
    r")\b",
    re.IGNORECASE,
)

# Palavras de preenchimento removidas na destilação da query
_STOPWORDS = {
    "a", "as", "o", "os", "um", "uma", "uns", "umas", "de", "do", "da", "dos", "das",
    "em", "no", "na", "nos", "nas", "por", "para", "pra", "pro", "com", "sem", "sobre",
    "que", "qual", "quais", "como", "onde", "quando", "porque", "pq", "quem", "e", "ou",
    "mas", "se", "eu", "voce", "você", "vc", "me", "mim", "meu", "minha", "seu", "sua",
    "isso", "isto", "esse", "essa", "aqui", "ali", "la", "lá", "ser", "esta", "está",
    "estao", "estão", "foi", "sao", "são", "tem", "ter", "pode", "quero", "queria",
    "mano", "cara", "tipo", "entendeu", "entao", "então", "beleza", "blz", "favor",
    "pfv", "diga", "responda", "responde", "resposta", "respota", "cade", "cadê",
    "ai", "aí", "ei", "oi", "ola", "olá", "fala", "fale", "pesquise", "pesquisa",
    "pesquisar", "busca", "buscar", "busque", "procure", "procurar", "navega", "navegar",
    "faça", "faca", "faz", "fazer", "fez", "ver", "veja", "olhe", "olha", "mostre",
    "mostra", "traga", "traz", "dê", "ultimas", "últimas", "ultima", "última",
    "recente", "recentes", "atual", "atuais", "novidade", "novidades",
    "continua", "continue", "aprofunde", "aprofundar", "detalhe", "detalhes", "mais",
    "internet", "web", "world", "wide", "site", "sites", "agora", "hoje", "realmente",
    "muito", "melhor", "exatamente", "ajude", "ajuda", "concorda",
    "comigo", "verdade", "mentira", "saber", "entender", "explica", "explique",
    "the", "and", "for", "with", "that", "this", "from", "are", "was", "were", "what",
    "how", "why", "who", "please", "tell", "search", "online", "find", "about", "of",
    "in", "on", "to", "at", "by", "is", "it", "be", "or", "an", "as", "latest", "recent",
    "answer", "reply", "continue", "more",
}

_GENERIC_SEARCH_WORDS = {
    "noticia", "notícia", "noticias", "notícias", "news", "info", "informacao",
    "informação", "informacoes", "informações", "artigo", "artigos", "dado", "dados",
    "resumo", "detalhes", "historia", "história", "mundo", "hoje", "agora",
}

_PT_HINT_WORDS = {
    "como", "quais", "qual", "para", "sobre", "visto", "hoje", "brasil", "reais",
    "requisitos", "criterios", "critérios", "melhor", "preco", "preço", "cotacao",
    "cotação", "dolar", "dólar", "noticias", "notícias", "lei", "governo", "funciona",
    "passo", "guia", "estudo", "faculdade", "enem", "concurso", "empresa", "estados",
    "unidos", "pesquisa", "busca", "quero", "mano", "cara", "entendeu",
}

_EN_GLOBAL_TERMS = re.compile(
    r"\b(uscis|eb-?2|niw|dhanasar|aao|rfe|green\s+card|h-?1b|o-?1|rtx|nvidia|jensen|huang|"
    r"amd|intel|tsmc|apple|google|microsoft|meta|amazon|tesla|spacex|openai|anthropic|"
    r"deepseek|gemma|nanogpt|grok|xai|claude|gemini|sglang|vllm|cuda|pytorch|flutter|"
    r"hig|stanford|mit|arxiv|github|hugging\s*face|llm|gpu|api|sdk|startup|saas|"
    r"bitcoin|ethereum|nasdaq|fed|trump|pentagon|uap|ufo|y\s+combinator)\b",
    re.IGNORECASE,
)

_ANTIBOT_MARKERS = (
    "just a moment...",
    "cf-browser-verification",
    "checking your browser before accessing",
    "please verify you are a human",
    "enable javascript and cookies to continue",
    "attention required! | cloudflare",
    "access denied",
    "pardon our interruption",
)


@dataclass
class WebSource:
    title: str
    url: str
    domain: str
    snippet: str
    origin: str = "web"
    excerpt: str = ""

    def to_public_dict(self) -> Dict[str, str]:
        return {
            "title": self.title,
            "url": self.url,
            "domain": self.domain,
            "snippet": self.snippet[:260],
        }


@dataclass
class WebResearchResult:
    query: str
    lang: str
    sources: List[WebSource] = field(default_factory=list)
    extra_snippets: List[Dict[str, str]] = field(default_factory=list)
    elapsed_ms: int = 0

    def public_sources(self) -> List[Dict[str, str]]:
        return [s.to_public_dict() for s in self.sources]

    def format_context_block(self, *, max_chars: int = 7000) -> str:
        if not self.sources and not self.extra_snippets:
            return ""
        today = datetime.now(timezone.utc).strftime("%Y-%m-%d")
        lines: List[str] = [
            f"[PESQUISA WEB AO VIVO — DATA UTC: {today} — CONSULTA: \"{self.query}\" — {len(self.sources)} FONTES]",
            "Sintetize os fatos abaixo com objetividade máxima e cite as fontes como [1], [2], etc. Não invente URLs nem fatos fora das fontes.",
            "",
        ]
        total = sum(len(x) for x in lines)
        per_src_cap = 950 if len(self.sources) > 6 else 1300
        for idx, src in enumerate(self.sources, start=1):
            body = src.excerpt.strip() if src.excerpt.strip() else src.snippet.strip()
            block = (
                f"[{idx}] {src.title} ({src.domain})\n"
                f"URL: {src.url}\n"
                f"Conteúdo: {body[:per_src_cap]}\n"
            )
            if total + len(block) > max_chars:
                rem = max(220, max_chars - total)
                if rem >= 240:
                    lines.append(block[:rem].rstrip() + "…")
                break
            lines.append(block)
            total += len(block)

        if len(self.sources) < 3 and self.extra_snippets:
            for item in self.extra_snippets[:2]:
                snip_block = f"[-] {item.get('title', '')}: {item.get('snippet', '')[:450]}\n"
                if total + len(snip_block) <= max_chars:
                    lines.append(snip_block)
                    total += len(snip_block)

        lines.append("[FIM DAS FONTES WEB]")
        return "\n".join(lines).strip()


def resolve_contextual_query(
    raw_prompt: str,
    history: Optional[List[Dict[str, Any]]] = None,
) -> Tuple[str, str]:
    """Resolve perguntas de continuação ('e aí cadê a resposta?', 'aprofunde') usando o histórico recente."""
    query, lang = distill_search_query(raw_prompt)
    meaningful = [
        t for t in re.findall(r"[A-Za-zÀ-ÿ0-9][A-Za-zÀ-ÿ0-9._+-]*", query)
        if _ascii_fold(t) not in _STOPWORDS and _ascii_fold(t) not in _GENERIC_SEARCH_WORDS and len(t) >= 3
    ]
    if meaningful:
        return query, lang
    if history:
        for msg in reversed(history[-8:]):
            if not isinstance(msg, dict) or msg.get("role") != "user":
                continue
            prev_txt = str(msg.get("content") or "").strip()
            if not prev_txt or prev_txt == raw_prompt:
                continue
            pq, plang = distill_search_query(prev_txt)
            p_meaningful = [
                t for t in re.findall(r"[A-Za-zÀ-ÿ0-9][A-Za-zÀ-ÿ0-9._+-]*", pq)
                if _ascii_fold(t) not in _STOPWORDS and _ascii_fold(t) not in _GENERIC_SEARCH_WORDS and len(t) >= 3
            ]
            if p_meaningful:
                return pq, plang
    return query, lang


class _CleanTextParser(HTMLParser):
    _SKIP = {"script", "style", "noscript", "svg", "nav", "footer", "header", "aside", "iframe", "form"}

    def __init__(self) -> None:
        super().__init__()
        self._skip_depth = 0
        self._chunks: List[str] = []

    def handle_starttag(self, tag: str, attrs: List[Tuple[str, Optional[str]]]) -> None:
        if tag.lower() in self._SKIP:
            self._skip_depth += 1

    def handle_endtag(self, tag: str) -> None:
        if tag.lower() in self._SKIP and self._skip_depth > 0:
            self._skip_depth -= 1

    def handle_data(self, data: str) -> None:
        if self._skip_depth == 0:
            t = data.strip()
            if t:
                self._chunks.append(t)

    def text(self) -> str:
        raw = " ".join(self._chunks)
        return re.sub(r"\s+", " ", html.unescape(raw)).strip()


def should_trigger_web_search(web_search_flag: Any, prompt: str) -> bool:
    """Decide se ativa a pesquisa web ($0,00) no turno atual."""
    if isinstance(web_search_flag, bool):
        return web_search_flag
    flag_str = str(web_search_flag or "").strip().lower()
    if flag_str in ("1", "true", "yes", "on"):
        return True
    if flag_str in ("0", "false", "no", "off"):
        return False
    # Modo "auto" (ou omitido): aciona apenas sob pedido explícito de busca na web/internet
    return bool(_AUTO_SEARCH_RE.search(prompt or ""))


def detect_query_language(raw: str) -> str:
    low = (raw or "").lower()
    if re.search(r"[áàâãéêíóôõúç]", low):
        return "pt"
    tokens = re.findall(r"[a-zA-ZÀ-ÿ0-9]+", low)
    pt_hits = sum(1 for t in tokens if t in _PT_HINT_WORDS)
    return "pt" if pt_hits >= 1 else "en"


def _ascii_fold(text: str) -> str:
    nfkd = unicodedata.normalize("NFKD", (text or "").lower())
    return "".join(ch for ch in nfkd if not unicodedata.combining(ch))


def _extract_anchor_terms(query: str) -> List[str]:
    """Extrai entidades/termos-âncora mais confiáveis (imunes a erros de digitação adjacentes)."""
    tokens = re.findall(r"[A-Za-zÀ-ÿ0-9][A-Za-zÀ-ÿ0-9._+-]*", query or "")
    anchors: List[str] = []
    seen: set[str] = set()
    for tok in tokens:
        fold = _ascii_fold(tok)
        if fold in _STOPWORDS or fold in _GENERIC_SEARCH_WORDS or len(fold) < 2:
            continue
        if _EN_GLOBAL_TERMS.fullmatch(tok) or re.search(r"[A-Z].*[A-Z0-9]|[-]", tok):
            if fold not in seen:
                seen.add(fold)
                anchors.append(tok)
    return anchors


def _is_source_relevant(src: WebSource, query_terms: List[str], anchor_terms: List[str]) -> bool:
    """Rejeita spam fora do assunto (ex: supermercados H-E-B numa busca sobre NVIDIA)."""
    if not query_terms:
        return True
    hay = _ascii_fold(f"{src.title} {src.snippet} {src.domain} {src.url}")

    def _matches(term: str) -> bool:
        f = _ascii_fold(term)
        if len(f) < 2:
            return False
        if f in hay:
            return True
        # Tolerância leve a erro de digitação no final da palavra (ex: "fundadodoe" -> prefixo "fundad")
        if len(f) >= 6 and f[:5] in hay:
            return True
        return False

    if anchor_terms:
        return any(_matches(a) for a in anchor_terms)
    meaningful = [t for t in query_terms if _ascii_fold(t) not in _GENERIC_SEARCH_WORDS and len(_ascii_fold(t)) >= 3]
    if not meaningful:
        return True
    return any(_matches(t) for t in meaningful)


def distill_search_query(raw_prompt: str, *, max_terms: int = 5) -> Tuple[str, str]:
    """Destila prompts longos/ditados em uma consulta enxuta de alta precisão (<1 ms)."""
    clean = re.sub(r"https?://\S+", " ", raw_prompt or "")
    clean = re.sub(r"\s+", " ", clean).strip()
    lang = detect_query_language(clean)
    if not clean:
        return "", lang

    # Se já for curta (<= 5 palavras) e sem comandos de busca, apenas limpa pontuação
    raw_words = re.findall(r"[A-Za-zÀ-ÿ0-9][A-Za-zÀ-ÿ0-9._+-]*", clean)
    if len(raw_words) <= 5 and not _AUTO_SEARCH_RE.search(clean):
        return " ".join(raw_words), lang

    # Remove frase de comando explícito antes de extrair termos
    stripped = _AUTO_SEARCH_RE.sub(" ", clean)
    tokens = re.findall(r"[A-Za-zÀ-ÿ0-9][A-Za-zÀ-ÿ0-9._+-]*", stripped)

    # Prioriza entidades reconhecidas, siglas (EB-2, NIW, USCIS, RTX, NVIDIA), nomes próprios e termos específicos
    candidates: List[Tuple[int, int, str]] = []
    seen_low: set[str] = set()
    for pos, tok in enumerate(tokens):
        low = tok.lower()
        if len(low) <= 1 and not low.isdigit():
            continue
        if low in _STOPWORDS:
            continue
        if low in seen_low:
            continue
        seen_low.add(low)
        score = 0
        if _EN_GLOBAL_TERMS.fullmatch(tok):
            score += 5
        elif re.search(r"[A-Z].*[A-Z0-9]|[-]", tok):  # siglas/códigos: EB-2, NIW, USCIS, RTX
            score += 4
        elif tok.isdigit() and not tok.startswith(("19", "20")):  # modelos numéricos: 5090, 4090, 31B
            score += 4
        elif tok[0].isupper() and pos > 0:  # nome próprio: Dhanasar, Matter, Brasil, Apple
            score += 3
        elif low in _GENERIC_SEARCH_WORDS:
            score += 1
        elif tok.isdigit() and len(tok) == 4:  # anos (2025/2026) úteis mas secundários
            score += 1
        elif len(tok) >= 5:
            score += 2
        else:
            score += 1
        candidates.append((score, pos, tok))

    if not candidates:
        return " ".join(raw_words[:max_terms]).strip(), lang

    top = sorted(candidates, key=lambda x: (-x[0], x[1]))[:max_terms]
    top_in_order = [tok for _, _, tok in sorted(top, key=lambda x: x[1])]
    return " ".join(top_in_order).strip(), lang


def _broaden_query(query: str) -> str:
    """Reduz uma consulta muito restrita para os termos-âncora mais fortes (fallback rápido)."""
    anchors = _extract_anchor_terms(query)
    if anchors:
        return " ".join(anchors[:3])
    tokens = [
        t for t in query.split()
        if not (t.isdigit() and len(t) == 4) and _ascii_fold(t) not in _GENERIC_SEARCH_WORDS
    ]
    if len(tokens) <= 2:
        return " ".join(tokens)
    scored = []
    for i, t in enumerate(tokens):
        w = 3 if re.search(r"[A-Z0-9-]", t) else (2 if len(t) >= 5 else 1)
        scored.append((w, i, t))
    best = sorted(scored, key=lambda x: (-x[0], x[1]))[:2]
    return " ".join(t for _, _, t in sorted(best, key=lambda x: x[1]))


def _extract_domain(url: str) -> str:
    try:
        host = (urllib.parse.urlparse(url).netloc or "").lower().strip()
        if host.startswith("www."):
            host = host[4:]
        return host or "web"
    except Exception:
        return "web"


def _is_valid_http_url(url: str) -> bool:
    if not url:
        return False
    u = url.strip()
    if not (u.startswith("https://") or u.startswith("http://")):
        return False
    try:
        parsed = urllib.parse.urlparse(u)
        return bool(parsed.netloc and "." in parsed.netloc)
    except Exception:
        return False


def _normalize_url_key(url: str) -> str:
    try:
        p = urllib.parse.urlparse(url.strip())
        host = p.netloc.lower().removeprefix("www.")
        path = p.path.rstrip("/")
        return f"{host}{path}"
    except Exception:
        return url.strip().lower()


async def _search_ddgs(query: str, lang: str, max_results: int = 6) -> Tuple[List[WebSource], List[Dict[str, str]]]:
    if DDGS is None or not query:
        return [], []

    def _blocking() -> List[Dict[str, Any]]:
        reg = "br-pt" if lang == "pt" else "us-en"
        try:
            res = DDGS(timeout=1.6).text(query, region=reg, max_results=max_results, backend="auto")
            if res:
                return list(res)
        except Exception:
            pass
        return []

    try:
        rows = await asyncio.wait_for(asyncio.to_thread(_blocking), timeout=1.9)
    except Exception:
        return [], []

    sources: List[WebSource] = []
    snippets_only: List[Dict[str, str]] = []
    for r in rows:
        title = str(r.get("title") or "").strip()
        href = str(r.get("href") or r.get("url") or "").strip()
        body = str(r.get("body") or r.get("snippet") or "").strip()
        if _is_valid_http_url(href) and title:
            sources.append(
                WebSource(
                    title=title,
                    url=href,
                    domain=_extract_domain(href),
                    snippet=body,
                    origin="ddgs",
                )
            )
        elif title and body:
            snippets_only.append({"title": title, "snippet": body})
    return sources, snippets_only


async def _search_google_news_rss(
    client: httpx.AsyncClient,
    query: str,
    *,
    lang: str,
    limit: int = 3,
) -> List[WebSource]:
    hl, gl, ceid = ("pt-BR", "BR", "BR:pt-419") if lang == "pt" else ("en-US", "US", "US:en")
    url = f"https://news.google.com/rss/search?q={urllib.parse.quote_plus(query)}&hl={hl}&gl={gl}&ceid={ceid}"
    try:
        resp = await client.get(url, timeout=3.5)
        if resp.status_code != 200 or not resp.text:
            return []
        root = ET.fromstring(resp.text)
        out: List[WebSource] = []
        for item in root.findall(".//item")[:limit]:
            title = (item.findtext("title") or "").strip()
            link = (item.findtext("link") or "").strip()
            pub = (item.findtext("pubDate") or "").strip()
            src_el = item.find("source")
            pub_name = (src_el.text or "").strip() if src_el is not None else "Google News"
            pub_domain = _extract_domain(src_el.attrib.get("url", "")) if src_el is not None else "news.google.com"
            if title and _is_valid_http_url(link):
                snippet = f"{pub_name} — {pub}" if pub else pub_name
                out.append(
                    WebSource(
                        title=title,
                        url=link,
                        domain=pub_domain if pub_domain != "web" else "news.google.com",
                        snippet=snippet,
                        origin="gnews",
                    )
                )
        return out
    except Exception:
        return []


async def _search_wikipedia(
    client: httpx.AsyncClient,
    query: str,
    *,
    lang: str,
    limit: int = 2,
) -> List[WebSource]:
    wl = "pt" if lang == "pt" else "en"
    try:
        resp = await client.get(
            f"https://{wl}.wikipedia.org/w/api.php",
            params={
                "action": "query",
                "list": "search",
                "srsearch": query,
                "srlimit": limit,
                "format": "json",
            },
            timeout=3.0,
        )
        if resp.status_code != 200:
            return []
        hits = (resp.json().get("query") or {}).get("search") or []
        out: List[WebSource] = []
        for h in hits[:limit]:
            title = str(h.get("title") or "").strip()
            if not title:
                continue
            snip = html.unescape(re.sub(r"<[^>]+>", "", str(h.get("snippet") or ""))).strip()
            url = f"https://{wl}.wikipedia.org/wiki/{urllib.parse.quote(title.replace(' ', '_'))}"
            out.append(
                WebSource(
                    title=f"{title} — Wikipedia",
                    url=url,
                    domain=f"{wl}.wikipedia.org",
                    snippet=snip,
                    origin="wiki",
                )
            )
        return out
    except Exception:
        return []


async def _search_hn(client: httpx.AsyncClient, query: str, limit: int = 2) -> List[WebSource]:
    try:
        resp = await client.get(
            "https://hn.algolia.com/api/v1/search",
            params={"query": query, "tags": "story", "hitsPerPage": limit},
            timeout=2.8,
        )
        if resp.status_code != 200:
            return []
        hits = resp.json().get("hits") or []
        out: List[WebSource] = []
        for h in hits[:limit]:
            title = str(h.get("title") or "").strip()
            oid = str(h.get("objectID") or "").strip()
            url = str(h.get("url") or (f"https://news.ycombinator.com/item?id={oid}" if oid else "")).strip()
            pts = int(h.get("points") or 0)
            if title and _is_valid_http_url(url):
                out.append(
                    WebSource(
                        title=title,
                        url=url,
                        domain=_extract_domain(url),
                        snippet=f"Discussão técnica no Hacker News ({pts} pontos).",
                        origin="hn",
                    )
                )
        return out
    except Exception:
        return []


async def _search_ddgs_news(query: str, lang: str, max_results: int = 6) -> List[WebSource]:
    """Busca notícias com URLs diretas dos portais (BBC, G1, Reuters, CNBC, TechCrunch) para leitura real."""
    if DDGS is None or not query:
        return []

    def _blocking() -> List[Dict[str, Any]]:
        reg = "br-pt" if lang == "pt" else "us-en"
        try:
            res = DDGS(timeout=1.6).news(query, region=reg, max_results=max_results)
            if res:
                return list(res)
        except Exception:
            pass
        return []

    try:
        rows = await asyncio.wait_for(asyncio.to_thread(_blocking), timeout=1.9)
    except Exception:
        return []

    out: List[WebSource] = []
    for r in rows:
        title = str(r.get("title") or "").strip()
        href = str(r.get("url") or r.get("href") or "").strip()
        body = str(r.get("body") or r.get("snippet") or "").strip()
        date_str = str(r.get("date") or "").strip()
        if _is_valid_http_url(href) and title:
            snip = f"{date_str} — {body}".strip(" —") if date_str else body
            out.append(
                WebSource(
                    title=title,
                    url=href,
                    domain=_extract_domain(href),
                    snippet=snip,
                    origin="ddgs_news",
                )
            )
    return out


async def _search_reddit(client: httpx.AsyncClient, query: str, limit: int = 4) -> List[WebSource]:
    """Discussões reais abertas no Reddit JSON público (pula silenciosamente em 403/429 sem contorno)."""
    try:
        resp = await client.get(
            "https://www.reddit.com/search.json",
            params={"q": query, "sort": "relevance", "t": "year", "limit": limit},
            timeout=2.2,
        )
        if resp.status_code != 200:
            return []
        children = ((resp.json().get("data") or {}).get("children") or [])
        out: List[WebSource] = []
        for ch in children[:limit]:
            d = ch.get("data") or {}
            title = str(d.get("title") or "").strip()
            perm = str(d.get("permalink") or "").strip()
            selftext = re.sub(r"\s+", " ", str(d.get("selftext") or "")).strip()
            sub = str(d.get("subreddit_name_prefixed") or "reddit").strip()
            score = int(d.get("score") or 0)
            url = f"https://www.reddit.com{perm}" if perm.startswith("/") else ""
            if title and _is_valid_http_url(url):
                snip = selftext[:240] if selftext else f"Discussão em {sub} ({score} upvotes)."
                out.append(
                    WebSource(
                        title=f"{title} ({sub})",
                        url=url,
                        domain="reddit.com",
                        snippet=snip,
                        origin="reddit",
                    )
                )
        return out
    except Exception:
        return []


def _condense_excerpt(raw_text: str, query_terms: List[str], *, max_chars: int = 1100) -> str:
    """Comprime páginas longas mantendo as frases de maior densidade factual (números, datas, entidades)."""
    if len(raw_text) <= max_chars:
        return raw_text
    sents = re.split(r"(?<=[.!?])\s+", raw_text)
    if len(sents) <= 4:
        return raw_text[:max_chars]
    q_fold = [_ascii_fold(t) for t in query_terms if len(_ascii_fold(t)) >= 3]
    scored: List[Tuple[int, int, str]] = []
    for idx, sent in enumerate(sents[:90]):
        st = sent.strip()
        if len(st) < 35 or len(st) > 420:
            continue
        low = _ascii_fold(st)
        score = 0
        if idx < 4:
            score += 3  # lead jornalístico / resumo inicial
        for qt in q_fold:
            if qt in low:
                score += 4
        if re.search(r"\b(202[4-9]|\d+%|\$\d+|\d+\s*(bilh|milh|billion|million))\b", low):
            score += 2
        scored.append((score, idx, st))
    if not scored:
        return raw_text[:max_chars]
    picked = sorted(scored, key=lambda x: (-x[0], x[1]))[:12]
    ordered = [s for _, _, s in sorted(picked, key=lambda x: x[1])]
    joined = " ".join(ordered)
    return joined[:max_chars]


async def _fetch_clean_page_excerpt(
    client: httpx.AsyncClient,
    url: str,
    *,
    query_terms: Optional[List[str]] = None,
    max_chars: int = 1100,
) -> str:
    """Lê páginas públicas abertas (HTTP 200 HTML/text). Pula qualquer 403/429/challenge sem contornar."""
    if not _is_valid_http_url(url) or "news.google.com/rss/" in url or "reddit.com" in url:
        return ""
    try:
        resp = await client.get(url, timeout=1.4)
        if resp.status_code != 200:
            return ""
        ct = (resp.headers.get("content-type") or "").lower()
        if "html" not in ct and "text/plain" not in ct:
            return ""
        raw = resp.text[:160000]
        head_low = raw[:3500].lower()
        if any(marker in head_low for marker in _ANTIBOT_MARKERS):
            return ""
        if "text/plain" in ct:
            clean = re.sub(r"\s+", " ", raw).strip()
            return _condense_excerpt(clean, query_terms or [], max_chars=max_chars)
        parser = _CleanTextParser()
        parser.feed(raw)
        txt = parser.text()
        if len(txt) < 120:
            return ""
        return _condense_excerpt(txt, query_terms or [], max_chars=max_chars)
    except Exception:
        return ""


async def run_web_research(
    raw_prompt: str,
    *,
    max_results: int = 12,
    read_pages: int = 6,
    history: Optional[List[Dict[str, Any]]] = None,
) -> WebResearchResult:
    """Agente de pesquisa web em tempo real ($0,00): fan-out em 6 motores + leitura paralela de até 6 páginas."""
    t0 = time.perf_counter()
    query, lang = resolve_contextual_query(raw_prompt, history=history)
    if not query:
        return WebResearchResult(query="", lang=lang, elapsed_ms=0)

    has_global_en_terms = bool(_EN_GLOBAL_TERMS.search(query))

    async with httpx.AsyncClient(
        timeout=httpx.Timeout(4.5, connect=2.2),
        follow_redirects=True,
        headers=_HEADERS,
    ) as client:
        query_terms = re.findall(r"[A-Za-zÀ-ÿ0-9][A-Za-zÀ-ÿ0-9._+-]*", query)
        anchor_terms = _extract_anchor_terms(query)
        broad_q = _broaden_query(query)

        async def _fanout(q_text: str, q_lang: str) -> Tuple[List[WebSource], List[Dict[str, str]], List[WebSource]]:
            tasks: List[Any] = [
                _search_ddgs(q_text, q_lang, max_results=max(8, max_results)),
                _search_ddgs_news(q_text, q_lang, max_results=6),
                _search_google_news_rss(client, q_text, lang=q_lang, limit=5),
                _search_wikipedia(client, q_text, lang=q_lang, limit=3),
                _search_reddit(client, q_text, limit=3),
            ]
            if q_lang == "pt" and has_global_en_terms:
                tasks.append(_search_google_news_rss(client, q_text, lang="en", limit=5))
                tasks.append(_search_wikipedia(client, q_text, lang="en", limit=2))
            if has_global_en_terms or q_lang == "en":
                tasks.append(_search_hn(client, q_text, limit=3))

            res_list = await asyncio.gather(*tasks, return_exceptions=True)
            d_src: List[WebSource] = []
            x_snip: List[Dict[str, str]] = []
            o_src: List[WebSource] = []
            first = res_list[0]
            if isinstance(first, tuple) and len(first) == 2:
                d_src, x_snip = first
            for item in res_list[1:]:
                if isinstance(item, list):
                    o_src.extend(item)
            return d_src, x_snip, o_src

        ddgs_sources, extra_snippets, other_sources = await _fanout(query, lang)
        ddgs_sources = [s for s in ddgs_sources if _is_source_relevant(s, query_terms, anchor_terms)]
        other_sources = [s for s in other_sources if _is_source_relevant(s, query_terms, anchor_terms)]

        # Recuperação rápida para erros de digitação/consultas restritas (ex: "fundadodoe da nvidia" -> "nvidia")
        if len(ddgs_sources) + len(other_sources) < 3 and broad_q and broad_q != query:
            fb_lang = "en" if has_global_en_terms else lang
            fb_tasks: List[Any] = [
                _search_ddgs_news(broad_q, fb_lang, max_results=5),
                _search_google_news_rss(client, broad_q, lang=fb_lang, limit=5),
                _search_wikipedia(client, broad_q, lang=fb_lang, limit=3),
            ]
            if fb_lang != "pt" and lang == "pt":
                fb_tasks.append(_search_google_news_rss(client, broad_q, lang="pt", limit=4))
            fb_res = await asyncio.gather(*fb_tasks, return_exceptions=True)
            broad_terms = re.findall(r"[A-Za-zÀ-ÿ0-9][A-Za-zÀ-ÿ0-9._+-]*", broad_q)
            broad_anchors = _extract_anchor_terms(broad_q)
            for item in fb_res:
                if isinstance(item, list):
                    other_sources.extend(
                        s for s in item if _is_source_relevant(s, broad_terms, broad_anchors)
                    )

        # Prioriza links diretos legíveis (ddgs_news + ddgs) + notícias frescas + Wikipedia/HN/Reddit
        merged: List[WebSource] = []
        seen_keys: set[str] = set()

        def _add(src: WebSource) -> None:
            if len(merged) >= max_results:
                return
            key = _normalize_url_key(src.url)
            if key in seen_keys:
                return
            seen_keys.add(key)
            merged.append(src)

        direct_news = [s for s in other_sources if s.origin == "ddgs_news"]
        rest_other = [s for s in other_sources if s.origin != "ddgs_news"]

        for s in direct_news[:5]:
            _add(s)
        for s in ddgs_sources[:5]:
            _add(s)
        for s in rest_other:
            _add(s)
        for s in ddgs_sources[5:]:
            _add(s)
        for s in direct_news[5:]:
            _add(s)

        # Lê até `read_pages` (6) páginas abertas em paralelo com compressão de densidade factual
        readable_targets = [
            s for s in merged if s.origin != "gnews" and "reddit.com" not in s.domain
        ][:read_pages]
        if readable_targets:
            excerpts = await asyncio.gather(
                *(_fetch_clean_page_excerpt(client, s.url, query_terms=query_terms) for s in readable_targets),
                return_exceptions=True,
            )
            for s, ex in zip(readable_targets, excerpts):
                if isinstance(ex, str) and ex:
                    s.excerpt = ex

    elapsed = int((time.perf_counter() - t0) * 1000)
    return WebResearchResult(
        query=query,
        lang=lang,
        sources=merged,
        extra_snippets=extra_snippets,
        elapsed_ms=elapsed,
    )
