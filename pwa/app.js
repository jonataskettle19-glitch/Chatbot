// PWA Mãos-Livres (Silero VAD + Web Audio API + /ws/voice-loop + Barge-In + Auto-Reabertura)
const state = {
  conversationId: `conv-${Date.now()}`,
  mode: localStorage.getItem('chatbot_mode') || 'fast',
  voice: localStorage.getItem('chatbot_voice') || 'fem',
  track: localStorage.getItem('chatbot_track') || 'general',
  activeKcId: null,
  nextKc: null,
  handsFreeActive: false,
  gpuOnline: false,
  gpuWarm: false,
  gpuProvider: '',
  gpuSavingsPct: 100,
  gpuUptimeSec: 0,
  ws: null,
  activeTurnId: 0,
  minAcceptedTurnId: 0,
  abortedTurnIds: new Set(),
  turnStreamEnded: false,
  turnAbort: null,
  textAbort: null,
  vadInstance: null,
  vadSpeechActive: false,
  vadFrames: [],
  suppressNextVadEnd: false,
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
  historyList: document.getElementById('history-list'),
  voiceFem: document.getElementById('voice-fem'),
  voiceMale: document.getElementById('voice-male'),
  trackBtns: Array.from(document.querySelectorAll('.track-grid [data-track]')),
  fsrsNextCard: document.getElementById('fsrs-next-card'),
  fsrsTitle: document.getElementById('fsrs-title'),
  fsrsMeta: document.getElementById('fsrs-meta'),
  fsrsStudyBtn: document.getElementById('fsrs-study-btn'),
  gpuPill: document.getElementById('gpu-pill'),
  gpuDot: document.getElementById('gpu-dot'),
  gpuPillText: document.getElementById('gpu-pill-text'),
  powerBtn: document.getElementById('power-btn'),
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
  gpuModal: document.getElementById('gpu-modal'),
  cfgUrl: document.getElementById('cfg-url'),
  cfgToken: document.getElementById('cfg-token'),
  cfgCancel: document.getElementById('cfg-cancel'),
  cfgSave: document.getElementById('cfg-save'),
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
    if (this.ctx.state === 'suspended') {
      this.ctx.resume().catch(() => {});
    }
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
    for (let i = 0; i < samples; i++) {
      ch[i] = view.getInt16(i * 2, true) / 32768.0;
    }

    const src = ctx.createBufferSource();
    src.buffer = floatBuf;
    src.connect(ctx.destination);
    const now = ctx.currentTime;
    const startAt = Math.max(now + 0.015, this.nextStartTime);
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
      try {
        src.onended = null;
        src.stop();
        src.disconnect();
      } catch {}
    }
    this.activeSources.clear();
    this.nextStartTime = 0;
  }
}

let activeAssistantBubble = null;
function syncFloatingPauseUi() {
  if (!els.floatingPauseBtn) return;
  els.floatingPauseBtn.classList.toggle('hidden', !player.isPlaying);
}

const player = new VoiceQueuePlayer(() => {
  syncFloatingPauseUi();
  if (state.handsFreeActive && state.turnStreamEnded) {
    setVoiceStatus('Ouvindo novamente (mãos-livres • fale quando quiser)...');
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
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    bin += String.fromCharCode(...bytes.subarray(i, i + chunk));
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
  summary.textContent = 'Cadeia de pensamento (Gemma 4 Heretic)';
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

function isStaleTurn(msg) {
  const tid = Number(msg?.turn_id || 0);
  if (!tid) return false;
  if (state.abortedTurnIds.has(tid) || tid <= state.minAcceptedTurnId) return true;
  return state.activeTurnId > 0 && tid !== state.activeTurnId;
}

function triggerBargeIn() {
  if (!player.isPlaying && !state.turnAbort && !state.textAbort) return;
  player.stopImmediately();
  syncFloatingPauseUi();
  if (state.activeTurnId > 0) {
    state.abortedTurnIds.add(state.activeTurnId);
    state.minAcceptedTurnId = Math.max(state.minAcceptedTurnId, state.activeTurnId);
  }
  if (state.turnAbort) {
    state.turnAbort.abort();
    state.turnAbort = null;
  }
  if (state.textAbort) {
    state.textAbort.abort();
    state.textAbort = null;
  }
  state.turnStreamEnded = false;
  if (state.ws && state.ws.readyState === WebSocket.OPEN) {
    state.ws.send(JSON.stringify({ type: 'barge_in', aborted_turn_id: state.activeTurnId }));
  }
  setVoiceStatus('Interrupção detectada — ouvindo você...');
}

function ensureVoiceWebSocket() {
  return new Promise((resolve, reject) => {
    if (state.ws && state.ws.readyState === WebSocket.OPEN) {
      resolve(state.ws);
      return;
    }
    const proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
    const ws = new WebSocket(`${proto}//${location.host}/ws/voice-loop?conversation_id=${encodeURIComponent(state.conversationId)}`);
    state.ws = ws;
    ws.onopen = () => {
      ws.send(JSON.stringify({ type: 'start', mode: state.mode, voice: state.voice, track: state.track }));
      resolve(ws);
    };
    ws.onerror = (err) => reject(err);
    ws.onclose = () => {
      state.ws = null;
    };
    ws.onmessage = (evt) => {
      const msg = JSON.parse(evt.data);
      if (msg.type === 'turn_started') {
        const tid = Number(msg.turn_id || 0);
        if (tid && (state.abortedTurnIds.has(tid) || tid <= state.minAcceptedTurnId)) return;
        state.activeTurnId = tid || state.activeTurnId;
        state.turnStreamEnded = false;
      } else if (msg.type === 'user_transcript') {
        if (isStaleTurn(msg)) return;
        appendBubble('user', msg.text);
        activeAssistantBubble = appendBubble('assistant', '');
        setVoiceStatus('Gemma 4 pensando / respondendo...');
      } else if (msg.type === 'model_thinking' && activeAssistantBubble) {
        if (isStaleTurn(msg)) return;
        activeAssistantBubble.details.classList.remove('hidden');
        activeAssistantBubble.thinkPre.textContent += msg.delta || '';
      } else if (msg.type === 'model_delta' && activeAssistantBubble) {
        if (isStaleTurn(msg)) return;
        activeAssistantBubble.replyDiv.textContent += msg.delta || '';
        els.chatStream.scrollTop = els.chatStream.scrollHeight;
      } else if (msg.type === 'audio_chunk') {
        if (isStaleTurn(msg)) return;
        setVoiceStatus('Falando em tempo real (fale para interromper)...');
        player.enqueuePcm16Base64(msg.data);
        syncFloatingPauseUi();
      } else if (msg.type === 'turn_empty') {
        if (state.handsFreeActive) setVoiceStatus('Ouvindo (Silero VAD ativo)...');
      } else if (msg.type === 'turn_complete') {
        if (isStaleTurn(msg)) return;
        state.turnStreamEnded = true;
        if (state.turnAbort) state.turnAbort = null;
        if (!player.isPlaying && state.handsFreeActive) {
          setVoiceStatus('Ouvindo novamente (mãos-livres • fale quando quiser)...');
        }
      } else if (msg.type === 'error') {
        appendBubble('assistant', msg.message || 'Erro no loop de voz.');
        if (state.handsFreeActive) stopHandsFreeLoop();
      }
    };
  });
}

function sendAudioChunkToLoop(float32Audio) {
  if (!state.handsFreeActive || !float32Audio || float32Audio.length < 1600) return;
  if (!state.ws || state.ws.readyState !== WebSocket.OPEN) return;
  if (state.turnAbort) state.turnAbort.abort();
  state.turnAbort = new AbortController();
  state.turnStreamEnded = false;
  const b64 = float32ToPcm16Base64(float32Audio);
  setVoiceStatus('Transcrevendo (Qwen3-ASR 1.7B)...');
  state.ws.send(JSON.stringify({
    type: 'audio_utterance',
    audio_b64: b64,
    sample_rate: 16000,
    mode: state.mode,
    voice: state.voice,
  }));
}

async function startHandsFreeLoop() {
  if (state.handsFreeActive) return;
  player.ensureContext();
  state.handsFreeActive = true;
  els.micBtn.classList.add('active');
  els.stopLoopBtn.classList.remove('hidden');
  els.voiceBanner.classList.remove('hidden');
  els.waveRow.classList.remove('hidden');
  setVoiceStatus('Conectando loop mãos-livres (Silero VAD 750ms)...');

  try {
    await ensureVoiceWebSocket();
  } catch {
    setVoiceStatus('Erro ao abrir /ws/voice-loop.');
    stopHandsFreeLoop();
    return;
  }

  // Usa @ricky0123/vad-web (Silero VAD) com 750ms silence_duration quando disponível
  if (window.vad && typeof window.vad.MicVAD?.new === 'function') {
    try {
      state.vadInstance = await window.vad.MicVAD.new({
        redemptionMs: 750,
        positiveSpeechThreshold: 0.65,
        negativeSpeechThreshold: 0.45,
        minSpeechFrames: 3,
        preSpeechPadFrames: 6,
        ortConfig: (ort) => {
          ort.env.wasm.wasmPaths = 'https://cdn.jsdelivr.net/npm/onnxruntime-web@1.19.2/dist/';
        },
        workletURL: 'https://cdn.jsdelivr.net/npm/@ricky0123/vad-web@0.0.19/dist/vad.worklet.bundle.min.js',
        modelURL: 'https://cdn.jsdelivr.net/npm/@ricky0123/vad-web@0.0.19/dist/silero_vad.onnx',
        onFrameProcessed: (probs, frame) => {
          updateWaveform(probs?.isSpeech || 0.08);
          if (state.vadSpeechActive && frame?.length) {
            state.vadFrames.push(new Float32Array(frame));
          }
          if (player.isPlaying && (probs?.isSpeech || 0) > 0.82) {
            triggerBargeIn();
          }
        },
        onSpeechStart: () => {
          state.vadSpeechActive = true;
          state.vadFrames = [];
          if (player.isPlaying || state.turnAbort || state.textAbort) {
            triggerBargeIn();
          } else {
            setVoiceStatus('Ouvindo sua voz...');
          }
        },
        onSpeechEnd: (audio) => {
          state.vadSpeechActive = false;
          state.vadFrames = [];
          if (state.suppressNextVadEnd) {
            state.suppressNextVadEnd = false;
            return;
          }
          sendAudioChunkToLoop(audio);
        },
      });
      await state.vadInstance.start();
      setVoiceStatus('Ouvindo mãos-livres (Silero VAD • silêncio 750ms)...');
      return;
    } catch (e) {
      console.warn('Silero VAD fallback para Web Audio RMS:', e);
    }
  }

  // Fallback nativo Web Audio API (750ms silence_duration) se CDN indisponível
  try {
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

      const threshold = player.isPlaying ? 0.055 : 0.018;
      const now = performance.now();
      if (rms >= threshold) {
        if (player.isPlaying || state.turnAbort) triggerBargeIn();
        if (!state.fallbackSpeechStarted) setVoiceStatus('Ouvindo sua voz...');
        state.fallbackSpeechStarted = true;
        state.fallbackLastVoiceMs = now;
        state.fallbackChunks.push(new Float32Array(input));
      } else if (state.fallbackSpeechStarted) {
        state.fallbackChunks.push(new Float32Array(input));
        if (now - state.fallbackLastVoiceMs >= 750) {
          flushFallbackAudio();
        }
      }
    };
    src.connect(proc);
    proc.connect(ctx.destination);
    setVoiceStatus('Ouvindo mãos-livres (Web Audio • silêncio 750ms)...');
  } catch {
    setVoiceStatus('Permissão de microfone negada.');
    stopHandsFreeLoop();
  }
}

function flushFallbackAudio() {
  if (!state.fallbackChunks.length) return false;
  const total = state.fallbackChunks.reduce((n, a) => n + a.length, 0);
  const merged = new Float32Array(total);
  let at = 0;
  for (const part of state.fallbackChunks) {
    merged.set(part, at);
    at += part.length;
  }
  state.fallbackChunks = [];
  state.fallbackSpeechStarted = false;
  sendAudioChunkToLoop(merged);
  return true;
}

function flushActiveVadAudio() {
  if (!state.vadSpeechActive || !state.vadFrames.length) return false;
  const total = state.vadFrames.reduce((n, a) => n + a.length, 0);
  const merged = new Float32Array(total);
  let at = 0;
  for (const part of state.vadFrames) {
    merged.set(part, at);
    at += part.length;
  }
  state.vadFrames = [];
  state.vadSpeechActive = false;
  state.suppressNextVadEnd = true;
  sendAudioChunkToLoop(merged);
  return true;
}

function stopHandsFreeLoop() {
  state.handsFreeActive = false;
  state.vadSpeechActive = false;
  state.vadFrames = [];
  state.suppressNextVadEnd = false;
  player.stopImmediately();
  syncFloatingPauseUi();
  state.turnAbort?.abort();
  state.turnAbort = null;
  state.textAbort?.abort();
  state.textAbort = null;
  if (state.vadInstance) {
    try { state.vadInstance.pause(); state.vadInstance.destroy?.(); } catch {}
    state.vadInstance = null;
  }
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
  state.activeTurnId = 0;
  state.minAcceptedTurnId = 0;
  state.abortedTurnIds.clear();
  state.turnStreamEnded = false;
  els.micBtn.classList.remove('active');
  els.stopLoopBtn.classList.add('hidden');
  els.voiceBanner.classList.add('hidden');
  els.waveRow.classList.add('hidden');
}

async function sendTextMessage(overrideText = null) {
  if (state.handsFreeActive && (flushActiveVadAudio() || (state.fallbackSpeechStarted && flushFallbackAudio()))) {
    return;
  }
  const text = (overrideText ?? els.promptInput.value).trim();
  if (!text || state.isBusySendingText) return;
  if (!overrideText) els.promptInput.value = '';
  state.isBusySendingText = true;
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
        track: state.track,
        ...(state.activeKcId ? { kc_id: state.activeKcId } : {}),
      }),
    });
    if (!resp.ok || !resp.body) {
      let detail = '';
      try {
        const errJson = await resp.json();
        detail = errJson.detail || errJson.reason || errJson.error || '';
      } catch {}
      throw new Error(detail || `HTTP ${resp.status} no servidor proxy`);
    }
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
          throw new Error(ev.delta || 'Erro retornado pelo servidor Kaggle.');
        }
      }
    }
  } catch (err) {
    if (err?.name !== 'AbortError') {
      assistant.replyDiv.textContent = `Não foi possível responder. Motivo: ${err.message}`;
    }
  } finally {
    state.textAbort = null;
    state.isBusySendingText = false;
  }
}

function fmtClock(sec) {
  const m = String(Math.floor(sec / 60)).padStart(2, '0');
  const s = String(sec % 60).padStart(2, '0');
  return `${m}:${s}`;
}

async function refreshGpuStatus() {
  try {
    const r = await fetch('/gpu/status?passive=1');
    const d = await r.json();
    state.gpuOnline = Boolean(d.active);
    state.gpuProvider = String(d.provider || '');
    state.gpuUptimeSec = d.uptime_seconds || 0;
    const isInstantPool = state.gpuProvider.startsWith('instant-pool');
    const isModal = state.gpuProvider.startsWith('modal');
    if (typeof d.economy?.savings_pct === 'number') {
      state.gpuSavingsPct = Math.round(d.economy.savings_pct);
    } else if (typeof d.savings_pct === 'number') {
      state.gpuSavingsPct = Math.round(d.savings_pct);
    }
    if (isInstantPool) {
      state.gpuWarm = true;
      const shortLbl = String(d.instant_pool?.short_label || 'Instant Pool').toUpperCase();
      els.gpuDot.className = 'dot on';
      els.gpuPillText.textContent = `${shortLbl} • <1s ($0 parado)`;
      els.powerBtn.className = 'power-btn on';
      els.powerBtn.textContent = 'Pronto';
    } else if (isModal) {
      const warm = Boolean(d.warm || d.state === 'warm');
      state.gpuWarm = warm;
      els.gpuDot.className = `dot ${warm ? 'on' : 'standby'}`;
      els.gpuPillText.textContent = warm
        ? `MODAL L40S: ATIVA • ${fmtClock(state.gpuUptimeSec)}`
        : `MODAL ECO: STANDBY (${state.gpuSavingsPct}% eco)`;
      els.powerBtn.className = `power-btn ${warm ? 'on' : 'off'}`;
      els.powerBtn.textContent = warm ? 'Desligar GPU' : 'Aquecer GPU';
    } else {
      state.gpuWarm = state.gpuOnline;
      els.gpuDot.className = `dot ${state.gpuOnline ? 'on' : 'off'}`;
      els.gpuPillText.textContent = state.gpuOnline
        ? `GPU KAGGLE: ATIVA • ${fmtClock(state.gpuUptimeSec)}`
        : (d.kaggle_session_state === 'QUEUED'
            ? 'GPU KAGGLE: NA FILA (QUEUED)'
            : (d.kaggle_session_state === 'RUNNING' ? 'GPU KAGGLE: INICIANDO...' : 'GPU KAGGLE: DESLIGADA'));
      els.powerBtn.className = `power-btn ${state.gpuOnline ? 'on' : 'off'}`;
      els.powerBtn.textContent = state.gpuOnline ? 'Desligar GPU' : 'Ligar GPU';
    }
    els.gpuPill.title = d.reason || '';
    if (d.kaggle_llm_url && !els.cfgUrl.value) els.cfgUrl.value = d.kaggle_llm_url;
  } catch {}
}

function syncTrackUi() {
  for (const btn of els.trackBtns || []) {
    btn.classList.toggle('active', btn.dataset.track === state.track);
  }
  if (state.track === 'general' && els.fsrsNextCard) {
    els.fsrsNextCard.classList.add('hidden');
  }
}

async function loadFsrsNext() {
  if (!els.fsrsNextCard) return;
  if (state.track === 'general') {
    els.fsrsNextCard.classList.add('hidden');
    return;
  }
  try {
    const r = await fetch(`/fsrs/dashboard?track=${encodeURIComponent(state.track)}`);
    if (!r.ok) return;
    const d = await r.json();
    const next = d.next_kc;
    state.nextKc = next || null;
    if (!next) {
      els.fsrsNextCard.classList.add('hidden');
      return;
    }
    els.fsrsTitle.textContent = next.title || next.kc_id;
    const masteryPct = Math.round(Number(next.mastery_prob ?? next.p_mastery ?? 0.15) * 100);
    const dueCount = Number(d.summary?.due_reviews ?? d.summary?.due_count ?? 0);
    els.fsrsMeta.textContent = `P(L) ${masteryPct}% • ${dueCount} vencido(s) • ${next.area || state.track.toUpperCase()}`;
    els.fsrsNextCard.classList.remove('hidden');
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

els.menuBtn.onclick = () => { els.drawer.classList.remove('hidden'); loadHistory(); loadFsrsNext(); };
els.closeDrawer.onclick = () => els.drawer.classList.add('hidden');
for (const btn of els.trackBtns || []) {
  btn.onclick = () => {
    state.track = btn.dataset.track || 'general';
    if (state.track === 'general') state.activeKcId = null;
    localStorage.setItem('chatbot_track', state.track);
    syncTrackUi();
    loadFsrsNext();
    if (state.ws?.readyState === WebSocket.OPEN) {
      state.ws.send(JSON.stringify({ type: 'config_update', track: state.track }));
    }
  };
}
if (els.fsrsStudyBtn) {
  els.fsrsStudyBtn.onclick = () => {
    if (!state.nextKc) return;
    state.activeKcId = state.nextKc.kc_id;
    els.drawer.classList.add('hidden');
    sendTextMessage(`Me ensine "${state.nextKc.title}" pelo método Feynman em 3 passos e faça 1 pergunta diagnóstica.`);
  };
}
els.newChatBtn.onclick = () => {
  state.conversationId = `conv-${Date.now()}`;
  els.chatStream.innerHTML = '';
  els.chatStream.appendChild(els.emptyState);
  els.emptyState.classList.remove('hidden');
  els.drawer.classList.add('hidden');
};

els.voiceFem.onclick = () => {
  state.voice = 'fem'; localStorage.setItem('chatbot_voice', 'fem'); syncVoiceUi();
  if (state.ws?.readyState === WebSocket.OPEN) state.ws.send(JSON.stringify({ type: 'config_update', voice: 'fem' }));
};
els.voiceMale.onclick = () => {
  state.voice = 'male'; localStorage.setItem('chatbot_voice', 'male'); syncVoiceUi();
  if (state.ws?.readyState === WebSocket.OPEN) state.ws.send(JSON.stringify({ type: 'config_update', voice: 'male' }));
};

els.modeBtn.onclick = () => {
  state.mode = state.mode === 'fast' ? 'thinking' : 'fast';
  localStorage.setItem('chatbot_mode', state.mode);
  syncModeUi();
  if (state.ws?.readyState === WebSocket.OPEN) {
    state.ws.send(JSON.stringify({ type: 'config_update', mode: state.mode }));
  }
};

els.micBtn.onclick = () => (state.handsFreeActive ? stopHandsFreeLoop() : startHandsFreeLoop());
els.stopLoopBtn.onclick = stopHandsFreeLoop;
if (els.floatingPauseBtn) {
  els.floatingPauseBtn.onclick = () => {
    player.stopImmediately();
    triggerBargeIn();
    syncFloatingPauseUi();
  };
}
els.sendBtn.onclick = () => sendTextMessage();
els.promptInput.addEventListener('keydown', (e) => {
  if (e.key === 'Enter' && !e.shiftKey) {
    e.preventDefault();
    sendTextMessage();
  }
});

document.querySelectorAll('.chip-btn').forEach((btn) => {
  btn.onclick = () => sendTextMessage(btn.dataset.prompt);
});

els.gpuPill.onclick = () => els.gpuModal.classList.remove('hidden');
els.cfgCancel.onclick = () => els.gpuModal.classList.add('hidden');
els.cfgSave.onclick = async () => {
  await fetch('/gpu/config', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      kaggle_llm_url: els.cfgUrl.value.trim(),
      control_token: els.cfgToken.value.trim(),
    }),
  });
  els.gpuModal.classList.add('hidden');
  refreshGpuStatus();
};

els.powerBtn.onclick = async () => {
  const isRunning = state.gpuProvider.startsWith('modal') ? state.gpuWarm : state.gpuOnline;
  if (isRunning) {
    await fetch('/gpu/stop', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ token: els.cfgToken.value.trim() }),
    });
    stopHandsFreeLoop();
    await refreshGpuStatus();
  } else {
    try {
      const r = await fetch('/gpu/start', { method: 'POST' });
      const d = await r.json();
      if (!d.ok) {
        const msg = d.detail || 'verifique KAGGLE_KEY ou URL do túnel.';
        appendBubble('assistant', msg);
        if (d.needs_manual_start) {
          els.gpuModal.classList.remove('hidden');
        } else {
          await refreshGpuStatus();
        }
      } else {
        els.gpuPillText.textContent = state.gpuProvider.startsWith('modal')
          ? 'MODAL L40S: AQUECENDO...'
          : 'GPU KAGGLE: NA FILA (QUEUED)';
        setTimeout(refreshGpuStatus, 2500);
      }
    } catch (err) {
      appendBubble('assistant', `Falha ao chamar /gpu/start no Render. Motivo: ${err.message}`);
    }
  }
};

syncModeUi();
syncVoiceUi();
syncTrackUi();
refreshGpuStatus();
setInterval(() => {
  if (state.gpuProvider.startsWith('instant-pool')) return;
  const tickActive = state.gpuProvider.startsWith('modal') ? state.gpuWarm : state.gpuOnline;
  if (tickActive) {
    state.gpuUptimeSec += 1;
    const prefix = state.gpuProvider.startsWith('modal') ? 'MODAL L40S' : 'GPU KAGGLE';
    els.gpuPillText.textContent = `${prefix}: ATIVA • ${fmtClock(state.gpuUptimeSec)}`;
  }
}, 1000);
setInterval(refreshGpuStatus, 15000);

// Proteção anti-gasto: ao bloquear a tela ou trocar de aba, encerra o loop de voz na hora ($0,00 GPU)
document.addEventListener('visibilitychange', () => {
  if (document.hidden && state.handsFreeActive) {
    stopHandsFreeLoop();
  }
});
