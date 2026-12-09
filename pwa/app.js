// Chatbot PWA v5.0.0 — 100% Nuvem (Gemma 4 Heretic + gpt-4o-mini-tts + Whisper-Large-V3)
const state = {
  conversationId: `conv-${Date.now()}`,
  mode: localStorage.getItem('chatbot_mode') || 'fast',
  voice: localStorage.getItem('chatbot_voice') || 'fem',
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
};

const els = {
  drawer: document.getElementById('drawer'),
  menuBtn: document.getElementById('menu-btn'),
  closeDrawer: document.getElementById('close-drawer'),
  newChatBtn: document.getElementById('new-chat-btn'),
  newChatTop: document.getElementById('new-chat-top'),
  historyList: document.getElementById('history-list'),
  voiceFem: document.getElementById('voice-fem'),
  voiceMale: document.getElementById('voice-male'),
  statusDot: document.getElementById('status-dot'),
  statusPillText: document.getElementById('status-pill-text'),
  chatStream: document.getElementById('chat-stream'),
  emptyState: document.getElementById('empty-state'),
  voiceBanner: document.getElementById('voice-banner'),
  voiceStateLabel: document.getElementById('voice-state-label'),
  waveRow: document.getElementById('wave-row'),
  waveBars: Array.from(document.querySelectorAll('#wave-row span')),
  promptInput: document.getElementById('prompt-input'),
  modeBtn: document.getElementById('mode-btn'),
  modeIcon: document.getElementById('mode-icon'),
  modeLabel: document.getElementById('mode-label'),
  micBtn: document.getElementById('mic-btn'),
  stopLoopBtn: document.getElementById('stop-loop-btn'),
  sendBtn: document.getElementById('send-btn'),
  floatingPauseBtn: document.getElementById('floating-pause-btn'),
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

  enqueuePcm16Base64(b64) {
    if (!b64) return;
    const ctx = this.ensureContext();
    const bin = atob(b64);
    const bytes = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
    const view = new DataView(bytes.buffer);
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

  stopImmediately() {
    for (const src of this.activeSources) {
      try { src.onended = null; src.stop(); src.disconnect(); } catch {}
    }
    this.activeSources.clear();
    this.nextStartTime = 0;
  }
}

let activeAssistantBubble = null;
function syncFloatingPauseUi() {
  els.floatingPauseBtn?.classList.toggle('hidden', !player.isPlaying);
}

const player = new VoiceQueuePlayer(() => {
  syncFloatingPauseUi();
  if (state.handsFreeActive && state.turnStreamEnded) {
    setVoiceStatus('Ouvindo você...');
  }
});

if ('serviceWorker' in navigator) {
  navigator.serviceWorker.register('/sw.js').catch(() => {});
}

function setVoiceStatus(txt) {
  els.voiceStateLabel.textContent = txt;
}

function updateWaveform(rms) {
  const weights = [0.35, 0.6, 0.85, 1.0, 0.72, 0.95, 0.8, 0.55, 0.75, 0.4];
  const level = Math.min(1, Math.max(0.08, rms * 10));
  els.waveBars.forEach((bar, i) => {
    bar.style.height = `${Math.round(5 + 22 * weights[i] * level)}px`;
  });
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

function appendBubble(role, text = '') {
  els.emptyState?.classList.add('hidden');
  const wrap = document.createElement('div');
  wrap.className = `msg ${role}`;
  if (role === 'user') {
    wrap.textContent = text;
    els.chatStream.appendChild(wrap);
    els.chatStream.scrollTop = els.chatStream.scrollHeight;
    return { wrap };
  }
  const details = document.createElement('details');
  details.className = 'thinking-box hidden';
  const summary = document.createElement('summary');
  summary.textContent = 'Cadeia de pensamento';
  const thinkPre = document.createElement('pre');
  details.appendChild(summary);
  details.appendChild(thinkPre);

  const replyDiv = document.createElement('div');
  replyDiv.textContent = text;
  wrap.appendChild(details);
  wrap.appendChild(replyDiv);
  els.chatStream.appendChild(wrap);
  els.chatStream.scrollTop = els.chatStream.scrollHeight;
  return { wrap, details, thinkPre, replyDiv };
}

function triggerBargeIn() {
  player.stopImmediately();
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
      ws.send(JSON.stringify({ type: 'start_live', mode: state.mode, voice: state.voice }));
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
        appendBubble('user', msg.text);
        activeAssistantBubble = appendBubble('assistant', '');
        setVoiceStatus('Respondendo...');
      } else if (msg.type === 'model_thinking' && activeAssistantBubble) {
        activeAssistantBubble.details.classList.remove('hidden');
        activeAssistantBubble.thinkPre.textContent += msg.delta || '';
      } else if (msg.type === 'model_delta' && activeAssistantBubble) {
        activeAssistantBubble.replyDiv.textContent += msg.delta || '';
        els.chatStream.scrollTop = els.chatStream.scrollHeight;
      } else if (msg.type === 'audio_chunk') {
        setVoiceStatus('Falando (fale para interromper)...');
        player.enqueuePcm16Base64(msg.data);
        syncFloatingPauseUi();
      } else if (msg.type === 'turn_complete') {
        state.turnStreamEnded = true;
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
        if (now - state.fallbackLastVoiceMs >= 750) {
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

async function sendTextMessage(overrideText = null) {
  const text = (overrideText ?? els.promptInput.value).trim();
  if (!text || state.isBusySendingText) return;
  if (!overrideText) els.promptInput.value = '';
  state.isBusySendingText = true;
  player.stopImmediately();
  syncFloatingPauseUi();
  state.textAbort?.abort();
  state.textAbort = new AbortController();
  appendBubble('user', text);
  const assistant = appendBubble('assistant', '');

  try {
    const resp = await fetch('/chat/stream', {
      method: 'POST',
      signal: state.textAbort.signal,
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        conversation_id: state.conversationId,
        messages: [{ role: 'user', content: text }],
        thinking: state.mode === 'thinking',
      }),
    });
    if (!resp.ok || !resp.body) throw new Error(`HTTP ${resp.status}`);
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
        if (!line.startsWith('data: ')) continue;
        const ev = JSON.parse(line.slice(6));
        if (ev.type === 'thinking') {
          assistant.details.classList.remove('hidden');
          assistant.thinkPre.textContent += ev.delta || '';
        } else if (ev.type === 'content') {
          assistant.replyDiv.textContent += ev.delta || '';
          els.chatStream.scrollTop = els.chatStream.scrollHeight;
        } else if (ev.type === 'error') {
          throw new Error(ev.delta || 'Erro na resposta.');
        }
      }
    }
  } catch (err) {
    if (err?.name !== 'AbortError') {
      assistant.replyDiv.textContent = `Não foi possível responder: ${err.message}`;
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
    els.statusPillText.textContent = 'Chatbot';
  } catch {}
}

async function loadHistory() {
  try {
    const r = await fetch('/history');
    const d = await r.json();
    els.historyList.innerHTML = '';
    for (const c of d.conversations || []) {
      const btn = document.createElement('button');
      btn.className = 'hist-item';
      btn.textContent = c.title || c.id;
      btn.onclick = async () => {
        state.conversationId = c.id;
        els.drawer.classList.add('hidden');
        const mr = await fetch(`/history?conversation_id=${encodeURIComponent(c.id)}`);
        const md = await mr.json();
        els.chatStream.innerHTML = '';
        for (const m of md.messages || []) {
          const b = appendBubble(m.role, m.content);
          if (m.thinking && b.details) {
            b.details.classList.remove('hidden');
            b.thinkPre.textContent = m.thinking;
          }
        }
      };
      els.historyList.appendChild(btn);
    }
  } catch {}
}

function resetChat() {
  state.conversationId = `conv-${Date.now()}`;
  els.chatStream.innerHTML = '';
  if (els.floatingPauseBtn) els.chatStream.appendChild(els.floatingPauseBtn);
  els.chatStream.appendChild(els.emptyState);
  els.emptyState.classList.remove('hidden');
  els.drawer.classList.add('hidden');
}

function syncModeUi() {
  const th = state.mode === 'thinking';
  els.modeBtn.classList.toggle('thinking', th);
  els.modeIcon.textContent = th ? '🧠' : '⚡';
  els.modeLabel.textContent = th ? 'Pensar' : 'Rápido';
}

function syncVoiceUi() {
  els.voiceFem.classList.toggle('active', state.voice === 'fem');
  els.voiceMale.classList.toggle('active', state.voice === 'male');
}

els.menuBtn.onclick = () => { els.drawer.classList.remove('hidden'); loadHistory(); };
els.closeDrawer.onclick = () => els.drawer.classList.add('hidden');
els.newChatBtn.onclick = resetChat;
if (els.newChatTop) els.newChatTop.onclick = resetChat;
els.voiceFem.onclick = () => { state.voice = 'fem'; localStorage.setItem('chatbot_voice', 'fem'); syncVoiceUi(); };
els.voiceMale.onclick = () => { state.voice = 'male'; localStorage.setItem('chatbot_voice', 'male'); syncVoiceUi(); };
els.modeBtn.onclick = () => {
  state.mode = state.mode === 'fast' ? 'thinking' : 'fast';
  localStorage.setItem('chatbot_mode', state.mode);
  syncModeUi();
};
els.micBtn.onclick = () => (state.handsFreeActive ? stopHandsFreeLoop() : startHandsFreeLoop());
els.stopLoopBtn.onclick = stopHandsFreeLoop;
if (els.floatingPauseBtn) els.floatingPauseBtn.onclick = triggerBargeIn;
els.sendBtn.onclick = () => sendTextMessage();
els.promptInput.addEventListener('keydown', (e) => {
  if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); sendTextMessage(); }
});
document.querySelectorAll('.chip-btn').forEach((btn) => {
  btn.onclick = () => sendTextMessage(btn.dataset.prompt);
});

syncModeUi();
syncVoiceUi();
refreshHealth();
