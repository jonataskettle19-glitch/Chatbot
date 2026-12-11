// Chatbot PWA v5.4.0 — 100% Nuvem (Gemma 4 Turbo Sem Censura + Pesquisa Web $0 + gpt-4o-mini-tts + Whisper-Large-V3)
const SVG_BOLT =
  '<svg width="15" height="15" viewBox="0 0 24 24" fill="currentColor"><path d="M13 2 4 14h6.5L9.5 22 20 10h-6.5L13 2z"/></svg>';
const SVG_BRAIN =
  '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="9"/><circle cx="12" cy="12" r="3"/></svg>';
const SVG_GLOBE =
  '<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="10"/><path d="M2 12h20"/><path d="M12 2a15.3 15.3 0 0 1 4 10 15.3 15.3 0 0 1-4 10 15.3 15.3 0 0 1-4-10 15.3 15.3 0 0 1 4-10z"/></svg>';
const SVG_ARROW_NE =
  '<svg width="11" height="11" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="M7 17 17 7"/><path d="M7 7h10v10"/></svg>';
const SVG_COPY =
  '<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/></svg>';
const SVG_CHECK =
  '<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"><polyline points="20 6 9 17 4 12"/></svg>';
const SVG_SPEAK =
  '<svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polygon points="11 5 6 9 2 9 2 15 6 15 11 19 11 5"/><path d="M15.54 8.46a5 5 0 0 1 0 7.07"/><path d="M19.07 4.93a10 10 0 0 1 0 14.14"/></svg>';
const SVG_STOP_SM =
  '<svg width="12" height="12" viewBox="0 0 24 24" fill="currentColor"><rect x="5" y="5" width="14" height="14" rx="2.5"/></svg>';

const state = {
  conversationId: `conv-${Date.now()}`,
  mode: localStorage.getItem('chatbot_mode') || 'fast',
  webSearch: localStorage.getItem('chatbot_web_search') === '1',
  voice: localStorage.getItem('chatbot_voice') || 'fem',
  systemPrompt: localStorage.getItem('chatbot_system_prompt') || '',
  messages: [],
  pendingImageB64: '',
  pendingImageMime: 'image/jpeg',
  pendingImageName: '',
  handsFreeActive: false,
  ws: null,
  activeTurnId: 0,
  minAcceptedTurnId: 0,
  abortedTurnIds: new Set(),
  turnStreamEnded: false,
  textAbort: null,
  fallbackStream: null,
  fallbackProcessor: null,
  fallbackChunks: [],
  fallbackSpeechStarted: false,
  fallbackLastVoiceMs: 0,
  isBusySendingText: false,
  speakingBtn: null,
};

const els = {
  drawer: document.getElementById('drawer'),
  drawerScrim: document.getElementById('drawer-scrim'),
  menuBtn: document.getElementById('menu-btn'),
  closeDrawer: document.getElementById('close-drawer'),
  newChatBtn: document.getElementById('new-chat-btn'),
  newChatTop: document.getElementById('new-chat-top'),
  historyList: document.getElementById('history-list'),
  voiceFem: document.getElementById('voice-fem'),
  voiceMale: document.getElementById('voice-male'),
  statusPill: document.getElementById('status-pill'),
  statusDot: document.getElementById('status-dot'),
  statusPillText: document.getElementById('status-pill-text'),
  chatStream: document.getElementById('chat-stream'),
  emptyState: document.getElementById('empty-state'),
  voiceBanner: document.getElementById('voice-banner'),
  voiceStateLabel: document.getElementById('voice-state-label'),
  waveRow: document.getElementById('wave-row'),
  waveBars: Array.from(document.querySelectorAll('#wave-row span')),
  promptInput: document.getElementById('prompt-input'),
  attachBtn: document.getElementById('attach-btn'),
  imageFileInput: document.getElementById('image-file-input'),
  attachPreview: document.getElementById('attach-preview'),
  attachThumb: document.getElementById('attach-thumb'),
  attachName: document.getElementById('attach-name'),
  attachClear: document.getElementById('attach-clear'),
  modeBtn: document.getElementById('mode-btn'),
  modeIcon: document.getElementById('mode-icon'),
  modeLabel: document.getElementById('mode-label'),
  webBtn: document.getElementById('web-btn'),
  webCloseX: document.getElementById('web-close-x'),
  micBtn: document.getElementById('mic-btn'),
  stopLoopBtn: document.getElementById('stop-loop-btn'),
  sendBtn: document.getElementById('send-btn'),
  floatingPauseBtn: document.getElementById('floating-pause-btn'),
  openSyspromptBtn: document.getElementById('open-sysprompt-btn'),
  syspromptSub: document.getElementById('sysprompt-sub'),
  syspromptModal: document.getElementById('sysprompt-modal'),
  syspromptInput: document.getElementById('sysprompt-input'),
  syspromptClear: document.getElementById('sysprompt-clear'),
  syspromptSave: document.getElementById('sysprompt-save'),
  chipWeb: document.getElementById('chip-web'),
  chipPhoto: document.getElementById('chip-photo'),
  chipLive: document.getElementById('chip-live'),
};

class VoiceQueuePlayer {
  constructor(onDrained) {
    this.ctx = null;
    this.nextStartTime = 0;
    this.activeSources = new Set();
    this.onDrained = onDrained;
  }

  ensureContext() {
    if (!this.ctx) {
      const AudioCtx = window.AudioContext || window.webkitAudioContext;
      this.ctx = new AudioCtx({ sampleRate: 24000 });
    }
    if (this.ctx.state === 'suspended') this.ctx.resume().catch(() => {});
    return this.ctx;
  }

  get isPlaying() {
    return this.activeSources.size > 0;
  }

  enqueuePcm16Bytes(bytes) {
    if (!bytes || bytes.length < 2) return;
    const ctx = this.ensureContext();
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const samples = Math.floor(bytes.length / 2);
    if (samples <= 0) return;
    const floatBuf = ctx.createBuffer(1, samples, 24000);
    const ch = floatBuf.getChannelData(0);
    for (let i = 0; i < samples; i++) ch[i] = view.getInt16(i * 2, true) / 32768.0;
    const src = ctx.createBufferSource();
    src.buffer = floatBuf;
    src.connect(ctx.destination);
    const startAt = Math.max(ctx.currentTime + 0.015, this.nextStartTime);
    this.nextStartTime = startAt + floatBuf.duration;
    this.activeSources.add(src);
    src.onended = () => {
      this.activeSources.delete(src);
      if (this.activeSources.size === 0) {
        this.nextStartTime = 0;
        this.onDrained?.();
      }
    };
    src.start(startAt);
  }

  enqueuePcm16Base64(b64) {
    if (!b64) return;
    const bin = atob(b64);
    const bytes = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
    this.enqueuePcm16Bytes(bytes);
  }

  stopImmediately() {
    for (const src of this.activeSources) {
      try { src.onended = null; src.stop(); src.disconnect(); } catch {}
    }
    this.activeSources.clear();
    this.nextStartTime = 0;
  }
}

let activeAssistantBubble = null;

function clearActiveSpeakButton() {
  if (state.speakingBtn) {
    state.speakingBtn.classList.remove('active');
    state.speakingBtn.innerHTML = `${SVG_SPEAK}<span>Ouvir</span>`;
    state.speakingBtn = null;
  }
}

function syncFloatingPauseUi() {
  els.floatingPauseBtn?.classList.toggle('hidden', !player.isPlaying);
}

const player = new VoiceQueuePlayer(() => {
  syncFloatingPauseUi();
  clearActiveSpeakButton();
  if (state.handsFreeActive && state.turnStreamEnded) {
    setVoiceStatus('Ouvindo você...');
  }
});

if ('serviceWorker' in navigator) {
  navigator.serviceWorker.register('/sw.js').catch(() => {});
}

// ---------------- Safe Apple Markdown Renderer ----------------

function escapeHtml(s) {
  return String(s)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function renderInlineMd(s) {
  return escapeHtml(s)
    .replace(/`([^`]+)`/g, '<code class="inline-code">$1</code>')
    .replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>')
    .replace(/~~([^~]+)~~/g, '<del>$1</del>')
    .replace(/\*([^*\n]+)\*/g, '<em>$1</em>');
}

function renderProseBlock(raw) {
  const lines = raw.replace(/\r\n/g, '\n').split('\n');
  let html = '';
  let inUl = false;
  let inOl = false;
  let para = [];

  const flushPara = () => {
    if (!para.length) return;
    html += `<p>${renderInlineMd(para.join('\n')).replace(/\n/g, '<br>')}</p>`;
    para = [];
  };
  const closeLists = () => {
    if (inUl) { html += '</ul>'; inUl = false; }
    if (inOl) { html += '</ol>'; inOl = false; }
  };

  for (const line of lines) {
    const trimmed = line.trim();
    if (!trimmed) {
      flushPara();
      closeLists();
      continue;
    }
    if (/^([-*_])\1{2,}$/.test(trimmed)) {
      flushPara();
      closeLists();
      html += '<hr>';
      continue;
    }
    const hm = trimmed.match(/^(#{1,3})\s+(.+)$/);
    if (hm) {
      flushPara();
      closeLists();
      const lvl = hm[1].length;
      html += `<h${lvl}>${renderInlineMd(hm[2].trim())}</h${lvl}>`;
      continue;
    }
    const qm = line.match(/^\s*>\s?(.*)$/);
    if (qm) {
      flushPara();
      closeLists();
      html += `<blockquote>${renderInlineMd(qm[1].trim())}</blockquote>`;
      continue;
    }
    const bm = line.match(/^\s*[-*•]\s+(.+)$/);
    if (bm) {
      flushPara();
      if (inOl) { html += '</ol>'; inOl = false; }
      if (!inUl) { html += '<ul>'; inUl = true; }
      html += `<li>${renderInlineMd(bm[1].trim())}</li>`;
      continue;
    }
    const nm = line.match(/^\s*\d+\.\s+(.+)$/);
    if (nm) {
      flushPara();
      if (inUl) { html += '</ul>'; inUl = false; }
      if (!inOl) { html += '<ol>'; inOl = true; }
      html += `<li>${renderInlineMd(nm[1].trim())}</li>`;
      continue;
    }
    closeLists();
    para.push(line);
  }
  flushPara();
  closeLists();
  return html;
}

function sanitizeStreamingProse(raw) {
  if (!raw) return '';
  let s = String(raw).replace(/\r\n/g, '\n');
  while (true) {
    const next = s.replace(/(?:^|\n)[ \t]*(?:\*{1,3}|_{1,3}|~{1,2}|`{1,2}|#{1,3})[ \t]*$/, '');
    if (next === s) break;
    s = next;
  }
  s = s.replace(/(?:^|\s)(?:\*\*|\*|~~|`)$/, '');
  return s
    .split('\n')
    .map((line) => {
      let l = line;
      if (((l.match(/\*\*/g) || []).length % 2) === 1) l += '**';
      if (((l.match(/~~/g) || []).length % 2) === 1) l += '~~';
      if (((l.match(/`/g) || []).length % 2) === 1) l += '`';
      return l;
    })
    .join('\n');
}

function renderMarkdownInto(el, rawText, isStreaming = false) {
  const parts = [];
  const fence = /```([a-zA-Z0-9_+#.-]*)\n?([\s\S]*?)```/g;
  let last = 0;
  let m;
  while ((m = fence.exec(rawText)) !== null) {
    if (m.index > last) parts.push({ code: false, text: rawText.slice(last, m.index) });
    parts.push({ code: true, lang: (m[1] || '').trim(), text: (m[2] || '').replace(/\n$/, '') });
    last = fence.lastIndex;
  }
  if (last < rawText.length) {
    const tail = rawText.slice(last);
    const open = tail.match(/```([a-zA-Z0-9_+#.-]*)\n([\s\S]*)$/);
    if (open) {
      if (open.index > 0) parts.push({ code: false, text: tail.slice(0, open.index) });
      parts.push({ code: true, lang: (open[1] || '').trim(), text: open[2] });
    } else {
      parts.push({ code: false, text: tail });
    }
  }

  let html = '';
  for (let i = 0; i < parts.length; i++) {
    const p = parts[i];
    if (p.code) {
      const lang = escapeHtml(p.lang || 'código');
      html += `<div class="code-card"><div class="code-card-head"><span>${lang}</span><button class="code-copy-btn" type="button">Copiar</button></div><pre><code>${escapeHtml(p.text)}</code></pre></div>`;
    } else if (p.text.trim()) {
      const prose = isStreaming && i === parts.length - 1 ? sanitizeStreamingProse(p.text) : p.text;
      html += renderProseBlock(prose);
    }
  }
  el.innerHTML = html || '';
  el.querySelectorAll('.code-copy-btn').forEach((btn) => {
    btn.onclick = () => {
      const code = btn.closest('.code-card')?.querySelector('code')?.textContent || '';
      navigator.clipboard?.writeText(code).catch(() => {});
      btn.textContent = 'Copiado';
      setTimeout(() => { btn.textContent = 'Copiar'; }, 1800);
    };
  });
}

// ---------------- UI Helpers ----------------

function openDrawer() {
  els.drawer?.classList.add('open');
  els.drawer?.setAttribute('aria-hidden', 'false');
  els.drawerScrim?.classList.add('open');
  loadHistory();
}

function closeDrawer() {
  els.drawer?.classList.remove('open');
  els.drawer?.setAttribute('aria-hidden', 'true');
  els.drawerScrim?.classList.remove('open');
}

function openSysPromptModal() {
  closeDrawer();
  if (els.syspromptInput) els.syspromptInput.value = state.systemPrompt;
  els.syspromptModal?.classList.remove('hidden');
}

function closeSysPromptModal() {
  els.syspromptModal?.classList.add('hidden');
}

function syncSysPromptSub() {
  if (!els.syspromptSub) return;
  els.syspromptSub.textContent = state.systemPrompt.trim()
    ? 'Personalizado ativo'
    : 'Prompt padrão • toque para editar';
}

function setVoiceStatus(txt) {
  if (els.voiceStateLabel) els.voiceStateLabel.textContent = txt;
}

function updateWaveform(rms) {
  const weights = [0.35, 0.6, 0.85, 1.0, 0.72, 0.95, 0.8, 0.55, 0.75, 0.4];
  const level = Math.min(1, Math.max(0.08, rms * 10));
  els.waveBars.forEach((bar, i) => {
    bar.style.height = `${Math.round(5 + 22 * weights[i] * level)}px`;
  });
}

function autoResizeInput() {
  if (!els.promptInput) return;
  els.promptInput.style.height = 'auto';
  els.promptInput.style.height = `${Math.min(132, els.promptInput.scrollHeight)}px`;
}

function clearPendingImage() {
  state.pendingImageB64 = '';
  state.pendingImageName = '';
  if (els.imageFileInput) els.imageFileInput.value = '';
  els.attachPreview?.classList.add('hidden');
}

function float32ToPcm16Base64(floatArr) {
  const pcm = new Int16Array(floatArr.length);
  for (let i = 0; i < floatArr.length; i++) {
    const s = Math.max(-1, Math.min(1, floatArr[i]));
    pcm[i] = s < 0 ? s * 32768 : s * 32767;
  }
  const bytes = new Uint8Array(pcm.buffer);
  let bin = '';
  for (let i = 0; i < bytes.length; i += 0x8000) {
    bin += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  }
  return btoa(bin);
}

async function speakTextViaCloud(text, btn) {
  if (state.speakingBtn === btn && player.isPlaying) {
    player.stopImmediately();
    clearActiveSpeakButton();
    syncFloatingPauseUi();
    return;
  }
  player.stopImmediately();
  clearActiveSpeakButton();
  player.ensureContext();
  state.speakingBtn = btn;
  btn.classList.add('active');
  btn.innerHTML = `${SVG_STOP_SM}<span>Parar</span>`;
  try {
    const resp = await fetch('/synthesize', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ text, voice: state.voice }),
    });
    if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
    if (resp.body && resp.body.getReader) {
      const reader = resp.body.getReader();
      let carry = new Uint8Array(0);
      while (true) {
        const { value, done } = await reader.read();
        if (state.speakingBtn !== btn) {
          reader.cancel().catch(() => {});
          return;
        }
        if (done) break;
        if (!value || !value.length) continue;
        const merged = new Uint8Array(carry.length + value.length);
        merged.set(carry, 0);
        merged.set(value, carry.length);
        const evenLen = merged.length - (merged.length % 2);
        if (evenLen > 0) {
          player.enqueuePcm16Bytes(merged.subarray(0, evenLen));
          syncFloatingPauseUi();
        }
        carry = merged.subarray(evenLen);
      }
    } else {
      const buf = await resp.arrayBuffer();
      if (state.speakingBtn !== btn) return;
      player.enqueuePcm16Bytes(new Uint8Array(buf));
      syncFloatingPauseUi();
    }
  } catch {
    clearActiveSpeakButton();
    syncFloatingPauseUi();
  }
}

function isNearBottom() {
  if (!els.chatStream) return true;
  return els.chatStream.scrollHeight - els.chatStream.scrollTop - els.chatStream.clientHeight <= 96;
}

function scrollToBottomIfPinned(force = false) {
  if (!els.chatStream) return;
  if (force || isNearBottom()) {
    els.chatStream.scrollTop = els.chatStream.scrollHeight;
  }
}

function appendBubble(role, text = '', imageDataUrl = '') {
  els.emptyState?.classList.add('hidden');
  const wrap = document.createElement('div');
  wrap.className = `msg ${role}`;
  if (role === 'user') {
    const card = document.createElement('div');
    card.className = 'msg-user-card';
    if (imageDataUrl) {
      const img = document.createElement('img');
      img.className = 'msg-photo';
      img.src = imageDataUrl;
      img.alt = 'Foto enviada';
      card.appendChild(img);
    }
    const txtSpan = document.createElement('span');
    txtSpan.textContent = text;
    card.appendChild(txtSpan);
    wrap.appendChild(card);

    if (text.trim()) {
      const copyUserBtn = document.createElement('button');
      copyUserBtn.type = 'button';
      copyUserBtn.className = 'quiet-pill compact user-copy-btn';
      copyUserBtn.innerHTML = `${SVG_COPY}<span>Copiar</span>`;
      copyUserBtn.onclick = () => {
        navigator.clipboard?.writeText(text).catch(() => {});
        copyUserBtn.classList.add('active');
        copyUserBtn.innerHTML = `${SVG_CHECK}<span>Copiado</span>`;
        setTimeout(() => {
          copyUserBtn.classList.remove('active');
          copyUserBtn.innerHTML = `${SVG_COPY}<span>Copiar</span>`;
        }, 1800);
      };
      wrap.appendChild(copyUserBtn);
    }

    els.chatStream.appendChild(wrap);
    scrollToBottomIfPinned(true);
    return { wrap };
  }

  const details = document.createElement('details');
  details.className = 'thinking-box hidden';
  const summary = document.createElement('summary');
  summary.innerHTML = '<span class="think-dot" aria-hidden="true"></span><span class="think-label">Pensando</span>';
  const thinkLabel = summary.querySelector('.think-label');
  const thinkPre = document.createElement('pre');
  details.appendChild(summary);
  details.appendChild(thinkPre);

  const statusDiv = document.createElement('div');
  statusDiv.className = 'stream-status hidden';

  const replyDiv = document.createElement('div');
  replyDiv.className = 'md-body';
  if (text) renderMarkdownInto(replyDiv, text);

  const sourcesWrap = document.createElement('div');
  sourcesWrap.className = 'sources-wrap hidden';

  const actions = document.createElement('div');
  actions.className = 'msg-actions hidden';

  const copyBtn = document.createElement('button');
  copyBtn.type = 'button';
  copyBtn.className = 'quiet-pill';
  copyBtn.innerHTML = `${SVG_COPY}<span>Copiar</span>`;

  const speakBtn = document.createElement('button');
  speakBtn.type = 'button';
  speakBtn.className = 'quiet-pill';
  speakBtn.innerHTML = `${SVG_SPEAK}<span>Ouvir</span>`;

  actions.appendChild(copyBtn);
  actions.appendChild(speakBtn);

  const bubble = {
    wrap,
    details,
    thinkLabel,
    thinkPre,
    thinkStartMs: 0,
    thinkLocked: false,
    statusDiv,
    replyDiv,
    sourcesWrap,
    actions,
    rawText: text,
    rafPending: false,
    appendThinking(delta) {
      if (!delta) return;
      if (!bubble.thinkStartMs) bubble.thinkStartMs = performance.now();
      details.classList.remove('hidden');
      details.classList.add('active');
      thinkPre.textContent += delta;
      if (thinkLabel && !bubble.thinkLocked) {
        const s = ((performance.now() - bubble.thinkStartMs) / 1000).toFixed(1).replace('.', ',');
        thinkLabel.textContent = `Pensando · ${s}s`;
      }
    },
    finishThinking() {
      if (bubble.thinkLocked || !bubble.thinkStartMs) return;
      bubble.thinkLocked = true;
      details.classList.remove('active');
      if (thinkLabel) {
        const s = ((performance.now() - bubble.thinkStartMs) / 1000).toFixed(1).replace('.', ',');
        thinkLabel.textContent = `Pensou por ${s}s`;
      }
    },
    setStatus(msg) {
      if (!msg) {
        statusDiv.classList.add('hidden');
        statusDiv.innerHTML = '';
        return;
      }
      const isWeb = msg.toLowerCase().includes('web') || msg.toLowerCase().includes('fonte');
      statusDiv.className = `stream-status${isWeb ? ' web' : ''}`;
      statusDiv.innerHTML = `<span class="stream-spinner" aria-hidden="true"></span><span>${escapeHtml(msg)}</span>`;
    },
    setSources(list) {
      const valid = (Array.isArray(list) ? list : []).filter((s) => s && s.url);
      if (!valid.length) return;
      sourcesWrap.innerHTML =
        `<div class="sources-label">${SVG_GLOBE}<span>Fontes na web (${valid.length})</span></div>` +
        `<div class="sources-row">${valid
          .map(
            (s, i) =>
              `<a class="source-chip" href="${escapeHtml(s.url)}" target="_blank" rel="noopener noreferrer">` +
              `<span class="source-chip-head"><span class="source-badge">${i + 1}</span>` +
              `<span class="source-domain">${escapeHtml(s.domain || 'web')}</span>${SVG_ARROW_NE}</span>` +
              `<span class="source-title">${escapeHtml(s.title || s.url)}</span></a>`
          )
          .join('')}</div>`;
      sourcesWrap.classList.remove('hidden');
    },
    scheduleRender() {
      if (bubble.rafPending) return;
      bubble.rafPending = true;
      requestAnimationFrame(() => {
        bubble.rafPending = false;
        replyDiv.classList.remove('streaming-fade');
        renderMarkdownInto(replyDiv, bubble.rawText, true);
      });
    },
    finalize() {
      bubble.rafPending = false;
      bubble.finishThinking();
      bubble.setStatus('');
      replyDiv.classList.remove('streaming-fade');
      renderMarkdownInto(replyDiv, bubble.rawText, false);
      if (bubble.rawText.trim()) actions.classList.remove('hidden');
      copyBtn.onclick = () => {
        navigator.clipboard?.writeText(bubble.rawText).catch(() => {});
        copyBtn.classList.add('active');
        copyBtn.innerHTML = `${SVG_CHECK}<span>Copiado</span>`;
        setTimeout(() => {
          copyBtn.classList.remove('active');
          copyBtn.innerHTML = `${SVG_COPY}<span>Copiar</span>`;
        }, 1800);
      };
      speakBtn.onclick = () => speakTextViaCloud(bubble.rawText, speakBtn);
    },
  };

  if (text) bubble.finalize();

  wrap.appendChild(details);
  wrap.appendChild(statusDiv);
  wrap.appendChild(replyDiv);
  wrap.appendChild(sourcesWrap);
  wrap.appendChild(actions);
  els.chatStream.appendChild(wrap);
  scrollToBottomIfPinned(true);
  return bubble;
}

// ---------------- Live Voice WebSocket ----------------

function triggerBargeIn() {
  player.stopImmediately();
  clearActiveSpeakButton();
  syncFloatingPauseUi();
  if (state.activeTurnId > 0) {
    state.abortedTurnIds.add(state.activeTurnId);
    state.minAcceptedTurnId = Math.max(state.minAcceptedTurnId, state.activeTurnId);
  }
  if (state.ws && state.ws.readyState === WebSocket.OPEN) {
    state.ws.send(JSON.stringify({ type: 'barge_in' }));
  }
  setVoiceStatus('Ouvindo você...');
}

function ensureVoiceWebSocket() {
  return new Promise((resolve, reject) => {
    if (state.ws && state.ws.readyState === WebSocket.OPEN) return resolve(state.ws);
    const proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
    const ws = new WebSocket(`${proto}//${location.host}/ws/live?conversation_id=${encodeURIComponent(state.conversationId)}`);
    state.ws = ws;
    ws.onopen = () => {
      const payload = { type: 'start_live', mode: state.mode, voice: state.voice };
      if (state.systemPrompt.trim()) payload.system_prompt = state.systemPrompt.trim();
      ws.send(JSON.stringify(payload));
      resolve(ws);
    };
    ws.onerror = reject;
    ws.onclose = () => { state.ws = null; };
    ws.onmessage = (evt) => {
      const msg = JSON.parse(evt.data);
      const tid = Number(msg?.turn_id || 0);
      if (tid && (state.abortedTurnIds.has(tid) || tid < state.minAcceptedTurnId)) return;
      if (msg.type === 'turn_started') {
        state.activeTurnId = tid || state.activeTurnId;
        state.turnStreamEnded = false;
      } else if (msg.type === 'user_transcript') {
        state.messages.push({ role: 'user', content: msg.text });
        appendBubble('user', msg.text);
        activeAssistantBubble = appendBubble('assistant', '');
        setVoiceStatus('Respondendo...');
      } else if (msg.type === 'model_thinking' && activeAssistantBubble) {
        activeAssistantBubble.details.classList.remove('hidden');
        activeAssistantBubble.thinkPre.textContent += msg.delta || '';
      } else if (msg.type === 'model_delta' && activeAssistantBubble) {
        activeAssistantBubble.rawText += msg.delta || '';
        renderMarkdownInto(activeAssistantBubble.replyDiv, activeAssistantBubble.rawText);
        els.chatStream.scrollTop = els.chatStream.scrollHeight;
      } else if (msg.type === 'audio_chunk') {
        setVoiceStatus('Falando (fale para interromper)...');
        player.enqueuePcm16Base64(msg.data);
        syncFloatingPauseUi();
      } else if (msg.type === 'turn_complete') {
        state.turnStreamEnded = true;
        if (activeAssistantBubble) {
          activeAssistantBubble.finalize();
          if (activeAssistantBubble.rawText.trim()) {
            state.messages.push({ role: 'assistant', content: activeAssistantBubble.rawText });
          }
        }
        if (!player.isPlaying && state.handsFreeActive) setVoiceStatus('Ouvindo você...');
      } else if (msg.type === 'error') {
        appendBubble('assistant', msg.message || 'Erro no modo ao vivo.');
        if (state.handsFreeActive) stopHandsFreeLoop();
      }
    };
  });
}

async function startHandsFreeLoop() {
  if (state.handsFreeActive) return;
  player.ensureContext();
  state.handsFreeActive = true;
  els.micBtn.classList.add('active');
  els.stopLoopBtn.classList.remove('hidden');
  els.voiceBanner.classList.remove('hidden');
  els.waveRow.classList.remove('hidden');
  setVoiceStatus('Conectando modo ao vivo...');

  try {
    await ensureVoiceWebSocket();
    const stream = await navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true } });
    const ctx = new AudioContext({ sampleRate: 16000 });
    const src = ctx.createMediaStreamSource(stream);
    const proc = ctx.createScriptProcessor(2048, 1, 1);
    state.fallbackStream = stream;
    state.fallbackProcessor = { ctx, proc, src };
    state.fallbackChunks = [];
    state.fallbackSpeechStarted = false;
    state.fallbackLastVoiceMs = performance.now();

    proc.onaudioprocess = (ev) => {
      if (!state.handsFreeActive) return;
      const input = ev.inputBuffer.getChannelData(0);
      let sum = 0;
      for (let i = 0; i < input.length; i++) sum += input[i] * input[i];
      const rms = Math.sqrt(sum / input.length);
      updateWaveform(rms);
      const threshold = player.isPlaying ? 0.055 : 0.02;
      const now = performance.now();
      if (rms >= threshold) {
        if (player.isPlaying) triggerBargeIn();
        if (!state.fallbackSpeechStarted) setVoiceStatus('Ouvindo sua voz...');
        state.fallbackSpeechStarted = true;
        state.fallbackLastVoiceMs = now;
        state.fallbackChunks.push(new Float32Array(input));
      } else if (state.fallbackSpeechStarted) {
        state.fallbackChunks.push(new Float32Array(input));
        if (now - state.fallbackLastVoiceMs >= 380) {
          const total = state.fallbackChunks.reduce((n, a) => n + a.length, 0);
          const merged = new Float32Array(total);
          let at = 0;
          for (const p of state.fallbackChunks) { merged.set(p, at); at += p.length; }
          state.fallbackChunks = [];
          state.fallbackSpeechStarted = false;
          if (state.ws?.readyState === WebSocket.OPEN && merged.length >= 1600) {
            setVoiceStatus('Transcrevendo na nuvem...');
            state.ws.send(JSON.stringify({
              type: 'audio_utterance',
              audio_b64: float32ToPcm16Base64(merged),
              sample_rate: 16000,
              voice: state.voice,
              mode: state.mode,
            }));
          }
        }
      }
    };
    src.connect(proc);
    proc.connect(ctx.destination);
    setVoiceStatus('Ouvindo você...');
  } catch {
    setVoiceStatus('Permissão de microfone negada.');
    stopHandsFreeLoop();
  }
}

function stopHandsFreeLoop() {
  state.handsFreeActive = false;
  player.stopImmediately();
  clearActiveSpeakButton();
  syncFloatingPauseUi();
  if (state.fallbackProcessor) {
    try {
      state.fallbackProcessor.proc.disconnect();
      state.fallbackProcessor.src.disconnect();
      state.fallbackProcessor.ctx.close();
    } catch {}
    state.fallbackProcessor = null;
  }
  if (state.fallbackStream) {
    state.fallbackStream.getTracks().forEach((t) => t.stop());
    state.fallbackStream = null;
  }
  if (state.ws && state.ws.readyState === WebSocket.OPEN) {
    try { state.ws.send(JSON.stringify({ type: 'stop' })); state.ws.close(); } catch {}
  }
  state.ws = null;
  els.micBtn.classList.remove('active');
  els.stopLoopBtn.classList.add('hidden');
  els.voiceBanner.classList.add('hidden');
  els.waveRow.classList.add('hidden');
}

// ---------------- Chat Streaming (Full History + Multimodal Vision) ----------------

async function sendTextMessage(overrideText = null) {
  const rawInput = (overrideText ?? els.promptInput.value).trim();
  const hasImg = Boolean(state.pendingImageB64);
  if ((!rawInput && !hasImg) || state.isBusySendingText) return;

  const text = rawInput || 'Analise esta imagem de forma direta.';
  const imgB64 = state.pendingImageB64;
  const imgMime = state.pendingImageMime;
  const imgPreviewUrl = imgB64 ? `data:${imgMime};base64,${imgB64}` : '';

  if (!overrideText) {
    els.promptInput.value = '';
    autoResizeInput();
  }
  clearPendingImage();

  state.isBusySendingText = true;
  player.stopImmediately();
  clearActiveSpeakButton();
  syncFloatingPauseUi();
  state.textAbort?.abort();
  state.textAbort = new AbortController();

  state.messages.push({ role: 'user', content: text });
  if (state.messages.length === 1 && els.statusPillText) {
    els.statusPillText.textContent = text.length > 26 ? `${text.slice(0, 26).trim()}…` : text;
  }
  appendBubble('user', text, imgPreviewUrl);
  const assistant = appendBubble('assistant', '');
  assistant.setStatus(state.webSearch ? 'Pesquisando na web...' : 'Respondendo...');

  const runId = `r-${Date.now()}-${Math.floor(Math.random() * 9000 + 1000)}`;
  let lastSeq = 0;
  let sawDone = false;

  const payload = {
    run_id: runId,
    conversation_id: state.conversationId,
    messages: state.messages.slice(-24),
    thinking: state.mode === 'thinking',
    web_search: state.webSearch ? true : 'auto',
  };
  if (state.systemPrompt.trim()) payload.system_prompt = state.systemPrompt.trim();
  if (imgB64) {
    payload.image_b64 = imgB64;
    payload.image_mime = imgMime;
  }

  const consumeSse = async (resp) => {
    const reader = resp.body.getReader();
    const decoder = new TextDecoder();
    let buf = '';
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      buf += decoder.decode(value, { stream: true });
      const lines = buf.split('\n');
      buf = lines.pop() || '';
      for (const line of lines) {
        if (!line.startsWith('data:')) continue;
        const raw = line.slice(5).trim();
        if (!raw || raw === '[DONE]') continue;
        const ev = JSON.parse(raw);
        if (typeof ev.seq === 'number' && ev.seq > lastSeq) lastSeq = ev.seq;
        if (ev.type === 'run') continue;
        if (ev.type === 'done') {
          sawDone = true;
          return;
        }
        if (ev.type === 'status') {
          assistant.setStatus(ev.delta || 'Pesquisando na web...');
        } else if (ev.type === 'sources') {
          assistant.setSources(ev.sources || []);
          if (!assistant.rawText) {
            assistant.setStatus(`Sintetizando ${(ev.sources || []).length} fontes...`);
          }
        } else if (ev.type === 'thinking') {
          assistant.setStatus('');
          assistant.appendThinking(ev.delta || '');
        } else if (ev.type === 'content') {
          assistant.finishThinking();
          assistant.setStatus('');
          assistant.rawText += ev.delta || '';
          assistant.scheduleRender();
        } else if (ev.type === 'error') {
          throw new Error(ev.delta || 'Erro na resposta.');
        }
      }
    }
  };

  try {
    let attempt = 0;
    while (!sawDone && attempt < 6) {
      try {
        const resp = attempt === 0
          ? await fetch('/chat/stream', {
              method: 'POST',
              signal: state.textAbort.signal,
              headers: { 'Content-Type': 'application/json' },
              body: JSON.stringify(payload),
            })
          : await fetch(`/chat/runs/${encodeURIComponent(runId)}/stream?after=${lastSeq}`, {
              method: 'GET',
              signal: state.textAbort.signal,
            });
        if (!resp.ok || !resp.body) throw new Error(`HTTP ${resp.status}`);
        await consumeSse(resp);
        if (sawDone) break;
      } catch (innerErr) {
        if (innerErr?.name === 'AbortError' || String(innerErr?.message || '').startsWith('HTTP 4')) {
          throw innerErr;
        }
      }
      attempt += 1;
      if (!sawDone) {
        if (document.visibilityState === 'hidden') {
          await new Promise((resolve) => {
            const onVis = () => {
              if (document.visibilityState === 'visible') {
                document.removeEventListener('visibilitychange', onVis);
                resolve();
              }
            };
            document.addEventListener('visibilitychange', onVis);
          });
        } else {
          await new Promise((r) => setTimeout(r, 400 * attempt));
        }
        try {
          const snapResp = await fetch(`/chat/runs/${encodeURIComponent(runId)}`);
          if (snapResp.ok) {
            const snap = await snapResp.json();
            if (snap.sources?.length) assistant.setSources(snap.sources);
            if (snap.thinking) {
              assistant.details.classList.remove('hidden');
              assistant.thinkPre.textContent = snap.thinking;
            }
            if (snap.content) {
              assistant.rawText = snap.content;
              assistant.scheduleRender();
            }
            if (typeof snap.last_seq === 'number') lastSeq = Math.max(lastSeq, snap.last_seq);
            if (snap.done) {
              sawDone = true;
              break;
            }
          }
        } catch {}
      }
    }
    assistant.finalize();
    if (assistant.rawText.trim()) {
      state.messages.push({ role: 'assistant', content: assistant.rawText });
    }
  } catch (err) {
    if (err?.name !== 'AbortError') {
      assistant.rawText = `Não foi possível responder: ${err.message}`;
      assistant.finalize();
    }
  } finally {
    state.textAbort = null;
    state.isBusySendingText = false;
  }
}

async function refreshHealth() {
  try {
    const r = await fetch('/health');
    const d = await r.json();
    els.statusDot.className = `dot ${d.active ? 'on' : 'off'}`;
  } catch {}
}

async function loadHistory() {
  try {
    const r = await fetch('/history');
    const d = await r.json();
    els.historyList.innerHTML = '';
    const convs = d.conversations || [];
    if (!convs.length) {
      const empty = document.createElement('div');
      empty.className = 'hist-empty';
      empty.textContent = 'Suas conversas aparecerão aqui';
      els.historyList.appendChild(empty);
      return;
    }
    for (const c of convs) {
      const btn = document.createElement('button');
      btn.className = 'hist-item';
      btn.textContent = c.title || c.id;
      btn.onclick = async () => {
        state.conversationId = c.id;
        closeDrawer();
        const mr = await fetch(`/history?conversation_id=${encodeURIComponent(c.id)}`);
        const md = await mr.json();
        state.messages = [];
        els.chatStream.innerHTML = '';
        if (els.floatingPauseBtn) els.chatStream.appendChild(els.floatingPauseBtn);
        for (const m of md.messages || []) {
          state.messages.push({ role: m.role, content: m.content });
          const b = appendBubble(m.role, m.content);
          if (m.thinking && b.details) {
            b.details.classList.remove('hidden');
            b.thinkPre.textContent = m.thinking;
          }
        }
        if (els.statusPillText) els.statusPillText.textContent = c.title || 'Chatbot';
      };
      els.historyList.appendChild(btn);
    }
  } catch {}
}

function resetChat() {
  state.conversationId = `conv-${Date.now()}`;
  state.messages = [];
  clearPendingImage();
  player.stopImmediately();
  clearActiveSpeakButton();
  syncFloatingPauseUi();
  els.chatStream.innerHTML = '';
  if (els.floatingPauseBtn) els.chatStream.appendChild(els.floatingPauseBtn);
  els.chatStream.appendChild(els.emptyState);
  els.emptyState.classList.remove('hidden');
  if (els.statusPillText) els.statusPillText.textContent = 'Chatbot';
  closeDrawer();
}

function syncModeUi() {
  const th = state.mode === 'thinking';
  els.modeBtn.classList.toggle('thinking', th);
  els.modeIcon.innerHTML = th ? SVG_BRAIN : SVG_BOLT;
  els.modeLabel.textContent = th ? 'Pensar' : 'Rápido';
}

function syncWebUi() {
  if (!els.webBtn) return;
  els.webBtn.classList.toggle('active', state.webSearch);
  els.webBtn.setAttribute('aria-pressed', state.webSearch ? 'true' : 'false');
  els.webCloseX?.classList.toggle('hidden', !state.webSearch);
}

function syncVoiceUi() {
  els.voiceFem.classList.toggle('active', state.voice === 'fem');
  els.voiceMale.classList.toggle('active', state.voice === 'male');
}

// ---------------- Event Wiring ----------------

els.menuBtn.onclick = openDrawer;
els.closeDrawer.onclick = closeDrawer;
els.drawerScrim?.addEventListener('click', closeDrawer);
els.newChatBtn.onclick = resetChat;
els.newChatTop?.addEventListener('click', resetChat);
els.statusPill?.addEventListener('click', openSysPromptModal);
els.openSyspromptBtn?.addEventListener('click', openSysPromptModal);

els.syspromptModal?.addEventListener('click', (e) => {
  if (e.target === els.syspromptModal) closeSysPromptModal();
});
els.syspromptClear?.addEventListener('click', () => {
  state.systemPrompt = '';
  localStorage.removeItem('chatbot_system_prompt');
  if (els.syspromptInput) els.syspromptInput.value = '';
  syncSysPromptSub();
  closeSysPromptModal();
});
els.syspromptSave?.addEventListener('click', () => {
  state.systemPrompt = (els.syspromptInput?.value || '').trim();
  if (state.systemPrompt) localStorage.setItem('chatbot_system_prompt', state.systemPrompt);
  else localStorage.removeItem('chatbot_system_prompt');
  syncSysPromptSub();
  closeSysPromptModal();
});

els.voiceFem.onclick = () => { state.voice = 'fem'; localStorage.setItem('chatbot_voice', 'fem'); syncVoiceUi(); };
els.voiceMale.onclick = () => { state.voice = 'male'; localStorage.setItem('chatbot_voice', 'male'); syncVoiceUi(); };
els.modeBtn.onclick = () => {
  state.mode = state.mode === 'fast' ? 'thinking' : 'fast';
  localStorage.setItem('chatbot_mode', state.mode);
  syncModeUi();
};
els.webBtn?.addEventListener('click', () => {
  state.webSearch = !state.webSearch;
  localStorage.setItem('chatbot_web_search', state.webSearch ? '1' : '0');
  syncWebUi();
});

els.attachBtn?.addEventListener('click', () => els.imageFileInput?.click());
els.chipWeb?.addEventListener('click', () => {
  state.webSearch = true;
  localStorage.setItem('chatbot_web_search', '1');
  syncWebUi();
  els.promptInput?.focus();
});
els.chipPhoto?.addEventListener('click', () => els.imageFileInput?.click());
els.chipLive?.addEventListener('click', () => startHandsFreeLoop());
els.attachClear?.addEventListener('click', clearPendingImage);
els.imageFileInput?.addEventListener('change', (e) => {
  const file = e.target.files?.[0];
  if (!file) return;
  const reader = new FileReader();
  reader.onload = () => {
    const url = String(reader.result || '');
    const comma = url.indexOf(',');
    if (comma < 0) return;
    state.pendingImageB64 = url.slice(comma + 1);
    state.pendingImageMime = file.type || 'image/jpeg';
    state.pendingImageName = file.name;
    if (els.attachThumb) els.attachThumb.src = url;
    if (els.attachName) els.attachName.textContent = file.name;
    els.attachPreview?.classList.remove('hidden');
  };
  reader.readAsDataURL(file);
});

els.micBtn.onclick = () => (state.handsFreeActive ? stopHandsFreeLoop() : startHandsFreeLoop());
els.stopLoopBtn.onclick = stopHandsFreeLoop;
els.floatingPauseBtn?.addEventListener('click', triggerBargeIn);
els.sendBtn.onclick = () => sendTextMessage();
els.promptInput.addEventListener('input', autoResizeInput);
els.promptInput.addEventListener('keydown', (e) => {
  if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); sendTextMessage(); }
});
document.querySelectorAll('.chip-btn[data-prompt]').forEach((btn) => {
  btn.onclick = () => sendTextMessage(btn.dataset.prompt);
});

syncModeUi();
syncWebUi();
syncVoiceUi();
syncSysPromptSub();
refreshHealth();
