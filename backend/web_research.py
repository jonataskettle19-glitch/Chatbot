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
from contextlib import suppress
from dataclasses import dataclass, field
from datetime import datetime, timezone
from html.parser import HTMLParser
from typing import Any, Awaitable, Callable, Dict, List, Optional, Tuple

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


_AUTHORITATIVE_DOMAINS = (
    "uscis.gov", "travel.state.gov", "justice.gov", "dol.gov", "sec.gov", "federalregister.gov",
    "gov.br", "planalto.gov.br", "stf.jus.br", "stj.jus.br", "bcb.gov.br", "ibge.gov.br",
    "developer.apple.com", "apple.com", "nvidia.com", "openai.com", "anthropic.com", "ai.google.dev",
    "nfl.com", "nba.com", "espn.com", "espn.com.br", "fifa.com", "ge.globo.com",
    "reuters.com", "apnews.com", "bloomberg.com", "bbc.com", "ft.com", "wsj.com", "cnbc.com",
    "arxiv.org", "nature.com", "science.org", "nih.gov", "ncbi.nlm.nih.gov", "who.int",
    "github.com", "huggingface.co",
)

# Correções determinísticas de erros comuns de voz/digitação (antes mesmo do planejador LLM)
_COMMON_TYPO_FIXES: Tuple[Tuple[re.Pattern[str], str], ...] = (
    (re.compile(r"\bvist[ov]?2n[iw]+w?\b", re.IGNORECASE), "visto EB-2 NIW"),
    (re.compile(r"\beb\s*-?\s*2\s*-?\s*n[iw]*w\b", re.IGNORECASE), "EB-2 NIW"),
    (re.compile(r"\bhabilidades?\s+w'?s\b", re.IGNORECASE), "EB-2 NIW habilidades extraordinárias"),
    (re.compile(r"\bjansen\s+huang\b", re.IGNORECASE), "Jensen Huang"),
    (re.compile(r"\bfundadodoe\b", re.IGNORECASE), "fundador"),
    (re.compile(r"\bpesquisq\b", re.IGNORECASE), "pesquise"),
    (re.compile(r"\brespota\b", re.IGNORECASE), "resposta"),
)


def normalize_prompt_typos(raw: str) -> str:
    txt = raw or ""
    for pat, repl in _COMMON_TYPO_FIXES:
        txt = pat.sub(repl, txt)
    return txt


@dataclass
class WebSource:
    title: str
    url: str
    domain: str
    snippet: str
    origin: str = "web"
    excerpt: str = ""
    status: str = "found"  # 'found' | 'reading' | 'read'
    official: bool = False

    def to_public_dict(self) -> Dict[str, Any]:
        return {
            "title": self.title,
            "url": self.url,
            "domain": self.domain,
            "snippet": self.snippet[:260],
            "status": self.status,
            "official": self.official,
        }


@dataclass
class WebResearchResult:
    query: str
    lang: str
    sources: List[WebSource] = field(default_factory=list)
    extra_snippets: List[Dict[str, str]] = field(default_factory=list)
    elapsed_ms: int = 0
    intent: str = ""
    planned_queries: List[str] = field(default_factory=list)

    def public_sources(self) -> List[Dict[str, Any]]:
        return [s.to_public_dict() for s in self.sources]

    def format_context_block(self, *, max_chars: int = 8500) -> str:
        if not self.sources and not self.extra_snippets:
            return ""
        today = datetime.now(timezone.utc).strftime("%Y-%m-%d")
        header_intent = f" — INTENÇÃO: {self.intent}" if self.intent else ""
        lines: List[str] = [
            f"[PESQUISA WEB AO VIVO — DATA UTC: {today} — CONSULTA: \"{self.query}\"{header_intent} — {len(self.sources)} FONTES]",
            "Sintetize os fatos abaixo com precisão máxima, priorizando fontes oficiais e citando como [1], [2], etc. Nunca invente URLs nem misture assuntos fora das fontes.",
            "",
        ]
        total = sum(len(x) for x in lines)
        per_src_cap = 1050 if len(self.sources) > 6 else 1400
        for idx, src in enumerate(self.sources, start=1):
            body = src.excerpt.strip() if src.excerpt.strip() else src.snippet.strip()
            off_tag = " [OFICIAL]" if src.official else ""
            block = (
                f"[{idx}] {src.title} ({src.domain}){off_tag}\n"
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
    normalized = normalize_prompt_typos(raw_prompt)
    query, lang = distill_search_query(normalized)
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
            prev_txt = normalize_prompt_typos(str(msg.get("content") or "").strip())
            if not prev_txt or prev_txt == normalized:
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


def _is_official_domain(domain: str, planned_official: List[str]) -> bool:
    d = (domain or "").lower().strip().removeprefix("www.")
    if not d:
        return False
    for pd in planned_official:
        p = (pd or "").lower().strip().removeprefix("www.")
        if p and (d == p or d.endswith(f".{p}")):
            return True
    if d.endswith(".gov") or d.endswith(".gov.br") or d.endswith(".jus.br") or d.endswith(".edu"):
        return True
    return any(d == a or d.endswith(f".{a}") for a in _AUTHORITATIVE_DOMAINS)


def _score_source_relevance(
    src: WebSource,
    *,
    query_terms: List[str],
    anchor_terms: List[str],
    must_match: List[str],
    official_domains: List[str],
) -> int:
    """Pontua relevância semântica estrita (0 = rejeita ruído fora do tema, ex: Copa do Mundo em busca EB-2 NIW)."""
    hay = _ascii_fold(f"{src.title} {src.snippet} {src.domain} {src.url}")

    def _matches(term: str) -> bool:
        f = _ascii_fold(term).strip()
        if len(f) < 2:
            return False
        if f in hay:
            return True
        if " " in f:
            parts = [p for p in f.split() if len(p) >= 2]
            if parts and all(p in hay for p in parts):
                return True
        if len(f) >= 6 and f[:5] in hay:
            return True
        return False

    # 1. Filtro rígido semântico: se o planejador definiu must_match, a fonte PRECISA casar com o tema!
    clean_must = [m for m in must_match if len(_ascii_fold(m).strip()) >= 2]
    semantic_hits = 0
    if clean_must:
        semantic_hits = sum(1 for m in clean_must if _matches(m))
        if semantic_hits == 0:
            return 0
    elif anchor_terms:
        semantic_hits = sum(1 for a in anchor_terms if _matches(a))
        if semantic_hits == 0:
            return 0
    else:
        meaningful = [
            t for t in query_terms
            if _ascii_fold(t) not in _GENERIC_SEARCH_WORDS and len(_ascii_fold(t)) >= 3
        ]
        if meaningful:
            semantic_hits = sum(1 for t in meaningful if _matches(t))
            if semantic_hits == 0:
                return 0
        else:
            semantic_hits = 1

    # 2. Score de prioridade: relevância semântica + bônus forte para domínios oficiais/primários
    score = semantic_hits * 4
    d = src.domain.lower().removeprefix("www.")
    if any(d == pd or d.endswith(f".{pd}") for pd in official_domains if pd):
        score += 16
        src.official = True
    elif _is_official_domain(d, official_domains):
        score += 9
        src.official = True
    if src.origin == "ddgs_official":
        score += 8
    elif src.origin in ("ddgs_news", "ddgs"):
        score += 5
    elif src.origin == "gnews":
        score += 4
    elif src.origin == "wiki":
        score += 0
    return score


async def _plan_semantic_search(
    raw_prompt: str,
    *,
    history: Optional[List[Dict[str, Any]]],
    planner_fn: Optional[Callable[[str, str], Awaitable[Optional[Dict[str, Any]]]]],
) -> Dict[str, Any]:
    """Planejador semântico de busca via LLM rápido (26B-A4B MoE): corrige siglas/erros e define fontes oficiais."""
    normalized = normalize_prompt_typos(raw_prompt)
    fallback_q, fallback_lang = resolve_contextual_query(normalized, history=history)
    if planner_fn is None or not normalized.strip():
        return {
            "intent": fallback_q,
            "queries": [fallback_q] if fallback_q else [],
            "official_domains": [],
            "must_match": _extract_anchor_terms(fallback_q),
            "lang": fallback_lang,
        }

    today = datetime.now(timezone.utc).strftime("%Y-%m-%d")
    hist_lines: List[str] = []
    if history:
        for m in history[-4:]:
            if not isinstance(m, dict):
                continue
            r = str(m.get("role") or "user")
            c = str(m.get("content") or "").strip()[:240]
            if c:
                hist_lines.append(f"{r}: {c}")
    hist_ctx = "\n".join(hist_lines)

    sys_p = (
        "Você é um planejador de buscas web de precisão cirúrgica. Responda APENAS um objeto JSON válido, sem texto extra.\n"
        f"Data atual UTC: {today}.\n"
        "Regras:\n"
        "1. Entenda a intenção semântica REAL do usuário (corrija erros de transcrição/digitação usando o contexto, ex: 'Vistv2NW' -> 'visto EB-2 NIW', 'jansen huang' -> 'Jensen Huang').\n"
        "2. Gere 2 a 3 consultas curtas e precisas em `queries` (use inglês na 1ª se as fontes oficiais primárias forem em inglês, e português na 2ª se útil).\n"
        "3. Liste 1 a 3 domínios oficiais/autoritativos pertinentes ao tema em `official_domains` (ex: uscis.gov, travel.state.gov, nfl.com, nba.com, espn.com, sec.gov, developer.apple.com, gov.br, arxiv.org) ou [] se não houver.\n"
        "4. Liste 3 a 6 termos-âncora obrigatórios em `must_match` (palavras ou siglas que uma fonte PRECISA conter para ser do mesmo assunto e bloquear resultados irrelevantes).\n"
        'Formato exato: {"intent":"...","queries":["...","..."],"official_domains":["..."],"must_match":["..."],"lang":"pt"}'
    )
    user_p = f"Histórico recente:\n{hist_ctx}\n\nPergunta atual:\n{normalized}" if hist_ctx else f"Pergunta atual:\n{normalized}"
    plan = await planner_fn(sys_p, user_p)
    if not isinstance(plan, dict):
        return {
            "intent": fallback_q,
            "queries": [fallback_q] if fallback_q else [],
            "official_domains": [],
            "must_match": _extract_anchor_terms(fallback_q),
            "lang": fallback_lang,
        }

    raw_queries = plan.get("queries") or []
    queries = [str(q).strip() for q in raw_queries if isinstance(q, str) and str(q).strip()][:3]
    if not queries and fallback_q:
        queries = [fallback_q]
    raw_domains = plan.get("official_domains") or []
    official_domains: List[str] = []
    for d in raw_domains:
        if isinstance(d, str):
            clean_d = re.sub(r"^https?://", "", d.strip().lower()).split("/")[0].removeprefix("www.")
            if "." in clean_d and len(clean_d) >= 4 and clean_d not in official_domains:
                official_domains.append(clean_d)
    raw_must = plan.get("must_match") or []
    must_match = [str(m).strip() for m in raw_must if isinstance(m, str) and len(str(m).strip()) >= 2][:8]
    intent = str(plan.get("intent") or (queries[0] if queries else fallback_q)).strip()[:120]
    p_lang = str(plan.get("lang") or fallback_lang).strip().lower()
    if p_lang not in ("pt", "en"):
        p_lang = fallback_lang
    return {
        "intent": intent,
        "queries": queries,
        "official_domains": official_domains[:3],
        "must_match": must_match,
        "lang": p_lang,
    }


async def run_web_research(
    raw_prompt: str,
    *,
    max_results: int = 12,
    read_pages: int = 7,
    history: Optional[List[Dict[str, Any]]] = None,
    planner_fn: Optional[Callable[[str, str], Awaitable[Optional[Dict[str, Any]]]]] = None,
    on_progress: Optional[Callable[[Dict[str, Any]], Awaitable[None]]] = None,
) -> WebResearchResult:
    """Agente web semântico de precisão ($0,00): planejador LLM -> fan-out oficial/multi-motor -> leitura ao vivo."""
    t0 = time.perf_counter()

    async def _emit(ev: Dict[str, Any]) -> None:
        if on_progress is not None:
            try:
                await on_progress(ev)
            except Exception:
                pass

    plan = await _plan_semantic_search(raw_prompt, history=history, planner_fn=planner_fn)
    planned_queries: List[str] = plan["queries"]
    official_domains: List[str] = plan["official_domains"]
    must_match: List[str] = plan["must_match"]
    intent: str = plan["intent"]
    lang: str = plan["lang"]

    if not planned_queries:
        return WebResearchResult(query="", lang=lang, elapsed_ms=0, intent=intent)

    primary_query = planned_queries[0]
    await _emit({"type": "status", "delta": f"Pesquisando na web: {intent[:68]}..."})

    all_query_terms: List[str] = []
    for q in planned_queries:
        all_query_terms.extend(re.findall(r"[A-Za-zÀ-ÿ0-9][A-Za-zÀ-ÿ0-9._+-]*", q))
    anchor_terms = _extract_anchor_terms(" ".join(planned_queries))
    has_global_en_terms = bool(_EN_GLOBAL_TERMS.search(" ".join(planned_queries))) or bool(official_domains)

    async with httpx.AsyncClient(
        timeout=httpx.Timeout(4.5, connect=2.2),
        follow_redirects=True,
        headers=_HEADERS,
    ) as client:
        tasks: List[Any] = []
        task_kinds: List[str] = []

        # 1. Busca direta nos domínios oficiais (ex: site:uscis.gov, site:nfl.com, site:developer.apple.com)
        for dom in official_domains[:2]:
            site_q = f"site:{dom} {primary_query}"
            tasks.append(_search_ddgs(site_q, "en" if not dom.endswith(".br") else "pt", max_results=5))
            task_kinds.append("ddgs_official")

        # 2. Fan-out paralelo em TODAS as queries planejadas (até 3)
        for idx_q, q_text in enumerate(planned_queries[:3]):
            q_lang = detect_query_language(q_text)
            tasks.append(_search_ddgs(q_text, q_lang, max_results=max(8, max_results)))
            task_kinds.append("ddgs")
            if idx_q < 2:
                tasks.append(_search_ddgs_news(q_text, q_lang, max_results=6))
                task_kinds.append("ddgs_news")
                tasks.append(_search_google_news_rss(client, q_text, lang=q_lang, limit=4))
                task_kinds.append("gnews")

        # 3. Complemento factual aberto (Wikipedia + HN + Reddit)
        tasks.append(_search_wikipedia(client, primary_query, lang=lang, limit=3))
        task_kinds.append("wiki")
        if lang == "pt" and has_global_en_terms:
            tasks.append(_search_wikipedia(client, primary_query, lang="en", limit=2))
            task_kinds.append("wiki")
        if has_global_en_terms or lang == "en":
            tasks.append(_search_hn(client, primary_query, limit=3))
            task_kinds.append("hn")
        tasks.append(_search_reddit(client, primary_query, limit=3))
        task_kinds.append("reddit")

        res_list = await asyncio.gather(*tasks, return_exceptions=True)

        candidates: List[WebSource] = []
        extra_snippets: List[Dict[str, str]] = []
        for kind, item in zip(task_kinds, res_list):
            if isinstance(item, Exception):
                continue
            if kind in ("ddgs", "ddgs_official") and isinstance(item, tuple) and len(item) == 2:
                srcs, snips = item
                for s in srcs:
                    if kind == "ddgs_official":
                        s.origin = "ddgs_official"
                    candidates.append(s)
                extra_snippets.extend(snips)
            elif isinstance(item, list):
                candidates.extend(item)

        # 4. Filtro semântico rigoroso + ranking priorizando domínios oficiais e alta aderência
        scored_list: List[Tuple[int, int, WebSource]] = []
        for idx_c, s in enumerate(candidates):
            sc = _score_source_relevance(
                s,
                query_terms=all_query_terms,
                anchor_terms=anchor_terms,
                must_match=must_match,
                official_domains=official_domains,
            )
            if sc > 0:
                scored_list.append((sc, idx_c, s))

        # Recuperação controlada se a query inicial foi estrita demais (ainda exigindo match semântico!)
        if len(scored_list) < 3:
            broad_q = _broaden_query(primary_query)
            if broad_q and broad_q != primary_query:
                fb_lang = "en" if has_global_en_terms else lang
                fb_res = await asyncio.gather(
                    _search_ddgs(broad_q, fb_lang, max_results=6),
                    _search_ddgs_news(broad_q, fb_lang, max_results=5),
                    _search_google_news_rss(client, broad_q, lang=fb_lang, limit=4),
                    _search_wikipedia(client, broad_q, lang=fb_lang, limit=3),
                    return_exceptions=True,
                )
                broad_terms = re.findall(r"[A-Za-zÀ-ÿ0-9][A-Za-zÀ-ÿ0-9._+-]*", broad_q)
                broad_anchors = _extract_anchor_terms(broad_q)
                fb_candidates: List[WebSource] = []
                for idx_fb, item in enumerate(fb_res):
                    if isinstance(item, Exception):
                        continue
                    if idx_fb == 0 and isinstance(item, tuple) and len(item) == 2:
                        fb_candidates.extend(item[0])
                    elif isinstance(item, list):
                        fb_candidates.extend(item)
                for idx_c, s in enumerate(fb_candidates):
                    sc = _score_source_relevance(
                        s,
                        query_terms=broad_terms,
                        anchor_terms=broad_anchors,
                        must_match=must_match or broad_anchors,
                        official_domains=official_domains,
                    )
                    if sc > 0:
                        scored_list.append((sc, 1000 + idx_c, s))

        # Deduplica por URL canônica e evita monopólio de 1 único domínio (>2 links ou >1 Wikipedia)
        scored_list.sort(key=lambda x: (-x[0], x[1]))
        merged: List[WebSource] = []
        seen_keys: set[str] = set()
        domain_counts: Dict[str, int] = {}
        wiki_count = 0
        for _, _, src in scored_list:
            if len(merged) >= max_results:
                break
            key = _normalize_url_key(src.url)
            if key in seen_keys:
                continue
            if src.origin == "wiki":
                if wiki_count >= 1:
                    continue
                wiki_count += 1
            d_cnt = domain_counts.get(src.domain, 0)
            max_per_domain = 3 if src.official else 2
            if d_cnt >= max_per_domain:
                continue
            seen_keys.add(key)
            domain_counts[src.domain] = d_cnt + 1
            src.status = "found"
            merged.append(src)

        # 5. Leitura paralela ao vivo (até `read_pages`=7 páginas) emitindo progresso em tempo real!
        readable_targets = [
            s for s in merged if s.origin != "gnews" and "reddit.com" not in s.domain
        ][:read_pages]
        for s in readable_targets:
            s.status = "reading"

        if merged:
            await _emit({
                "type": "sources",
                "query": primary_query,
                "intent": intent,
                "sources": [s.to_public_dict() for s in merged],
            })
            if readable_targets:
                await _emit({
                    "type": "status",
                    "delta": f"Lendo {len(readable_targets)} sites em tempo real ({len(merged)} fontes)...",
                })

        if readable_targets:
            async def _read_one(target: WebSource) -> WebSource:
                ex = await _fetch_clean_page_excerpt(
                    client,
                    target.url,
                    query_terms=all_query_terms or must_match,
                    max_chars=1250,
                )
                if ex:
                    target.excerpt = ex
                    target.status = "read"
                else:
                    target.status = "found"
                return target

            read_tasks = [asyncio.create_task(_read_one(s)) for s in readable_targets]
            completed_reads = 0
            for fut in asyncio.as_completed(read_tasks):
                with suppress(Exception):
                    await fut
                completed_reads += 1
                # Atualiza a lista viva no cliente conforme as páginas são lidas (sem flood de SSE)
                if completed_reads in (2, 4, len(read_tasks)):
                    await _emit({
                        "type": "sources",
                        "query": primary_query,
                        "intent": intent,
                        "sources": [s.to_public_dict() for s in merged],
                    })

    elapsed = int((time.perf_counter() - t0) * 1000)
    return WebResearchResult(
        query=primary_query,
        lang=lang,
        sources=merged,
        extra_snippets=extra_snippets,
        elapsed_ms=elapsed,
        intent=intent,
        planned_queries=planned_queries,
    )
