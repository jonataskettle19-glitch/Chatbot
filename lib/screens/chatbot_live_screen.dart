import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:flutter/cupertino.dart' show CupertinoActivityIndicator, CupertinoSwitch;
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:record/record.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../audio/hifi_pcm_player.dart';
import '../models/chat_models.dart';
import '../services/chatbot_api.dart';
import '../theme/chatbot_motion.dart';
import '../theme/chatbot_tokens.dart';
import '../widgets/chatbot_emblem.dart';
import '../widgets/spring_pressable.dart';
import '../widgets/visual_highlight_overlay.dart';

/// Tela de conversa por voz + câmera ao vivo em tempo real (padrão Grok Live × Apple HIG):
/// - câmera fullscreen com modo Tripé (disparo inteligente só quando a folha muda);
/// - overlay limpo de caixas verde/âmbar/vermelho (`1000×1000`) direto sobre o caderno;
/// - OCR especialista `Chandra OCR 2` sob demanda para letra cursiva difícil;
/// - faixa de 4 cápsulas (Câmera · Som · Microfone com 5 pontinhos · Ajustes) + input `[+] Fazer uma pergunta` + pílula coral Encerrar;
/// - áudio Hi-Fi 24kHz full-duplex com barge-in instantâneo (<60ms).
class ChatbotLiveScreen extends StatefulWidget {
  const ChatbotLiveScreen({
    super.key,
    required this.settings,
    required this.onSettingsChanged,
    this.initialMessages = const <ChatMessage>[],
    this.onMessagesSynced,
    this.startWithCamera = false,
    this.activeKcId,
    this.activeKcTitle,
  });

  final ChatbotSettings settings;
  final ValueChanged<ChatbotSettings> onSettingsChanged;
  final List<ChatMessage> initialMessages;
  final ValueChanged<List<ChatMessage>>? onMessagesSynced;
  final bool startWithCamera;
  final String? activeKcId;
  final String? activeKcTitle;

  @override
  State<ChatbotLiveScreen> createState() => _ChatbotLiveScreenState();
}

class _ChatbotLiveScreenState extends State<ChatbotLiveScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final AudioRecorder _recorder = AudioRecorder();
  final ImagePicker _picker = ImagePicker();
  final TextEditingController _textController = TextEditingController();
  final ScrollController _transcriptScroll = ScrollController();
  final HiFiStreamPlayer _player = HiFiStreamPlayer(sampleRate: 24000);

  late ChatbotSettings _settings;
  late final AnimationController _pulseCtrl;
  late final List<ChatMessage> _messages;

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _wsSub;
  StreamSubscription<Uint8List>? _micSub;
  Timer? _clockTimer;
  Timer? _pingTimer;
  Timer? _tripodTimer;

  CameraController? _cameraCtrl;
  List<CameraDescription> _cameras = const <CameraDescription>[];
  int _cameraIndex = 0;
  bool _cameraEnabled = false;
  bool _cameraInitializing = false;
  bool _capturingFrame = false;
  String? _cameraError;
  Uint8List? _lastFrameSample;

  bool _disposed = false;
  bool _connected = false;
  bool _connecting = true;
  bool _paused = false;
  bool _speakerMuted = false;
  bool _aiTurnActive = false;
  bool _hasError = false;
  bool _showTranscriptDrawer = false;
  bool _showTipBanner = true;

  int _elapsedSeconds = 0;
  int _activeTurnId = -1;
  int _lastTurnId = 0;
  double _voiceLevel = 0.0;
  String _statusText = 'Acordando Tutor na Modal...';
  String _liveThinking = '';
  String _latestSubtitle = '';
  List<VisualHighlightBox> _highlights = const <VisualHighlightBox>[];

  Uint8List? _pendingImageBytes;
  String _pendingImageMime = 'image/jpeg';

  // Pré-rolagem circular ~180ms para barge-in instantâneo sem captar eco
  final List<Uint8List> _bargePreRoll = <Uint8List>[];
  int _bargePreRollBytes = 0;
  int _consecutiveBargeSamples = 0;
  DateTime _lastBargeAt = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _settings = widget.settings;
    _messages = List<ChatMessage>.from(widget.initialMessages);
    _pulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    )..repeat(reverse: true);
    _textController.addListener(() {
      if (mounted) setState(() {});
    });
    if (widget.startWithCamera) {
      unawaited(_enableCamera());
    }
    unawaited(_bootSession());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Proteção anti-gasto no Galaxy A36: bloqueou a tela ou trocou de app -> fecha WS em 0 ms ($0,00 GPU!)
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      unawaited(_pauseForBackgroundEco());
    }
  }

  Future<void> _pauseForBackgroundEco() async {
    if (_disposed) return;
    _clockTimer?.cancel();
    _pingTimer?.cancel();
    _tripodTimer?.cancel();
    _wsSub?.cancel();
    _wsSub = null;
    _micSub?.cancel();
    _micSub = null;
    _player.flushImmediate();
    try {
      _channel?.sink.add(jsonEncode(<String, Object?>{'type': 'stop'}));
      await _channel?.sink.close();
    } catch (_) {}
    _channel = null;
    try {
      if (await _recorder.isRecording()) {
        await _recorder.stop();
      }
    } catch (_) {}
    await _disposeCamera();
    if (mounted && !_disposed) {
      setState(() {
        _connected = false;
        _connecting = false;
        _aiTurnActive = false;
        _hasError = true;
        _cameraEnabled = false;
        _statusText = 'Pausado em segundo plano (\$0,00 GPU) — toque em Reconectar';
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _disposed = true;
    _clockTimer?.cancel();
    _pingTimer?.cancel();
    _tripodTimer?.cancel();
    _wsSub?.cancel();
    _micSub?.cancel();
    unawaited(_disposeCamera());
    unawaited(_shutdownAudioAndSocket());
    _pulseCtrl.dispose();
    _textController.dispose();
    _transcriptScroll.dispose();
    super.dispose();
  }

  Future<void> _disposeCamera() async {
    _tripodTimer?.cancel();
    final CameraController? ctrl = _cameraCtrl;
    _cameraCtrl = null;
    if (ctrl != null) {
      try {
        await ctrl.dispose();
      } catch (_) {}
    }
  }

  Future<void> _toggleCamera() async {
    if (_cameraInitializing) return;
    if (_cameraEnabled) {
      await _disposeCamera();
      if (mounted) {
        setState(() {
          _cameraEnabled = false;
          _cameraError = null;
          _highlights = const <VisualHighlightBox>[];
        });
      }
      return;
    }
    await _enableCamera();
  }

  Future<void> _enableCamera() async {
    if (_cameraInitializing || _disposed) return;
    setState(() {
      _cameraInitializing = true;
      _cameraError = null;
    });
    try {
      if (_cameras.isEmpty) {
        _cameras = await availableCameras();
      }
      if (_cameras.isEmpty) {
        if (mounted) {
          setState(() {
            _cameraInitializing = false;
            _cameraEnabled = false;
            _cameraError = 'Nenhuma câmera disponível neste dispositivo.';
          });
        }
        return;
      }
      final int backIdx = _cameras.indexWhere((c) => c.lensDirection == CameraLensDirection.back);
      _cameraIndex = backIdx >= 0 ? backIdx : 0;
      await _initCameraAt(_cameraIndex);
    } catch (_) {
      if (mounted) {
        setState(() {
          _cameraInitializing = false;
          _cameraEnabled = false;
          _cameraError = 'Permita acesso à câmera para usar o modo caderno ao vivo.';
        });
      }
    }
  }

  Future<void> _initCameraAt(int index) async {
    await _disposeCamera();
    final CameraController ctrl = CameraController(
      _cameras[index],
      ResolutionPreset.medium,
      enableAudio: false,
      imageFormatGroup: ImageFormatGroup.jpeg,
    );
    await ctrl.initialize();
    if (_disposed || !mounted) {
      await ctrl.dispose();
      return;
    }
    _cameraCtrl = ctrl;
    setState(() {
      _cameraEnabled = true;
      _cameraInitializing = false;
      _cameraError = null;
      _lastFrameSample = null;
    });
    _syncTripodTimer();
  }

  Future<void> _switchCamera() async {
    if (_cameras.length < 2 || !_cameraEnabled || _cameraInitializing) return;
    setState(() => _cameraInitializing = true);
    _cameraIndex = (_cameraIndex + 1) % _cameras.length;
    try {
      await _initCameraAt(_cameraIndex);
    } catch (_) {
      if (mounted) setState(() => _cameraInitializing = false);
    }
  }

  void _syncTripodTimer() {
    _tripodTimer?.cancel();
    if (!_cameraEnabled || !_settings.tripodAutoCapture) return;
    // Modo Tripé econômico: verifica a cada 2.5s e só envia quando a folha mudou de fato!
    _tripodTimer = Timer.periodic(const Duration(milliseconds: 2500), (_) {
      if (_connected && _cameraEnabled && !_capturingFrame && !_aiTurnActive && !_disposed) {
        unawaited(_captureAndSendFrame(force: false, proactive: false));
      }
    });
  }

  bool _hasSignificantByteChange(Uint8List bytes) {
    // Amostragem barata de 256 bytes espalhados no payload JPEG (evita acordar GPU com quadros idênticos)
    const int n = 256;
    if (bytes.length < n * 2) return true;
    final Uint8List sample = Uint8List(n);
    final int step = bytes.length ~/ n;
    for (int i = 0; i < n; i++) {
      sample[i] = bytes[i * step];
    }
    final Uint8List? prev = _lastFrameSample;
    _lastFrameSample = sample;
    if (prev == null || prev.length != n) return true;
    int diff = 0;
    for (int i = 0; i < n; i++) {
      diff += (sample[i] - prev[i]).abs();
    }
    return (diff / (n * 255.0)) > 0.045;
  }

  Future<Uint8List?> _captureCameraSnapshot() async {
    final CameraController? ctrl = _cameraCtrl;
    if (ctrl == null || !ctrl.value.isInitialized || _capturingFrame) return null;
    _capturingFrame = true;
    try {
      final XFile xf = await ctrl.takePicture();
      return await xf.readAsBytes();
    } catch (_) {
      return null;
    } finally {
      _capturingFrame = false;
    }
  }

  Future<void> _captureAndSendFrame({
    required bool force,
    required bool proactive,
    String? prompt,
    bool? useChandraOverride,
  }) async {
    final Uint8List? bytes = await _captureCameraSnapshot();
    if (bytes == null || _disposed || !mounted) return;
    if (!force && !_hasSignificantByteChange(bytes)) return;
    final bool useChandra = useChandraOverride ?? _settings.useChandraOcr;
    if (proactive && mounted) {
      setState(() {
        _statusText = useChandra ? 'Lendo cursiva (Chandra OCR 2)...' : 'Analisando quadro...';
      });
    }
    _sendJson(<String, Object?>{
      'type': 'image_frame',
      'data': base64Encode(bytes),
      'mime': 'image/jpeg',
      'force': force,
      'proactive': proactive,
      'use_chandra_ocr': useChandra,
      if (prompt != null) 'prompt': prompt,
    });
  }

  Future<void> _askAboutCurrentView({bool literalCursive = false}) async {
    if (!_connected) {
      setState(() => _statusText = 'Conecte o tutor antes de analisar a câmera.');
      return;
    }
    if (_cameraEnabled) {
      await _captureAndSendFrame(
        force: true,
        proactive: true,
        useChandraOverride: literalCursive ? true : _settings.useChandraOcr,
        prompt: literalCursive
            ? 'Leia minha letra cursiva literalmente (sem autocorrigir erros), aponte erros em vermelho, quase-acertos em âmbar e acertos em verde com caixas <boxes>.'
            : 'O que você vê aqui? Se for um exercício ou redação no caderno, me guie pelo método Feynman e marque o ponto principal.',
      );
      return;
    }
    // Se câmera não está ligada, ativa automaticamente ou usa foto pendente
    if (_pendingImageBytes != null) {
      _textController.text = 'O que você vê aqui?';
      _sendInlineMessage();
    } else {
      await _enableCamera();
    }
  }

  Future<void> _shutdownAudioAndSocket() async {
    try {
      await _recorder.stop();
    } catch (_) {}
    try {
      await _recorder.dispose();
    } catch (_) {}
    try {
      _channel?.sink.add(jsonEncode(<String, Object?>{'type': 'stop'}));
      await _channel?.sink.close();
    } catch (_) {}
    await _player.dispose();
  }

  Future<void> _bootSession() async {
    _clockTimer?.cancel();
    _pingTimer?.cancel();
    await _wsSub?.cancel();
    try {
      await _channel?.sink.close();
    } catch (_) {}
    _channel = null;
    _player.warmUp();
    bool hasMic = false;
    try {
      hasMic = await _recorder.hasPermission();
    } catch (_) {
      hasMic = false;
    }
    if (_disposed || !mounted) return;
    if (!hasMic) {
      setState(() {
        _connecting = false;
        _hasError = true;
        _statusText = 'Permita o microfone nas configurações do Android.';
      });
      return;
    }

    if (!ChatbotApiClient.isConfiguredUrl(_settings.serverUrl)) {
      setState(() {
        _connecting = false;
        _hasError = true;
        _statusText = 'Configure a URL na nuvem antes da voz ao vivo.';
      });
      return;
    }

    setState(() {
      _connecting = true;
      _hasError = false;
      _statusText = 'Conectando ao modo ao vivo (26B-A4B)...';
    });

    // Checagem 100% passiva: no Instant Pool ou Modal NÃO chama wakeServer()!
    final ChatbotGpuStatus? passiveSt = await ChatbotApiClient.checkGpuStatus(
      _settings.serverUrl,
      passive: true,
      apiProvider: _settings.llmProvider,
      apiKey: _settings.llmApiKey,
      apiBase: _settings.llmApiBase,
      apiModel: _settings.llmModel,
    );
    if (_disposed || !mounted) return;
    final bool isInstantPool = (passiveSt?.isInstantPool ?? false) || _settings.hasInstantPoolKey;
    final bool isModalServer =
        (passiveSt?.isModal ?? false) || _settings.serverUrl.contains('.modal.run');
    if (!isInstantPool && !isModalServer) {
      final bool awake = await ChatbotApiClient.wakeServer(
        _settings.serverUrl,
        shouldContinue: () => !_disposed && mounted,
        onStatus: (String s) {
          if (mounted) setState(() => _statusText = s);
        },
      );
      if (_disposed || !mounted) return;
      if (!awake) {
        final String reason = await ChatbotApiClient.fetchProxyReason(_settings.serverUrl);
        if (_disposed || !mounted) return;
        setState(() {
          _connecting = false;
          _hasError = true;
          _statusText = reason.isNotEmpty
              ? 'Indisponível: $reason'
              : 'GPU indisponível agora. Toque em Reconectar.';
        });
        return;
      }
    }

    final Uri wsUri = ChatbotApiClient.buildEndpointUri(_settings.serverUrl, websocket: true);
    final Map<String, String> poolHeaders = ChatbotApiClient.buildPoolHeaders(
      apiProvider: _settings.llmProvider,
      apiKey: _settings.llmApiKey,
      apiBase: _settings.llmApiBase,
      apiModel: _settings.llmModel,
    );
    try {
      final WebSocketChannel ch = poolHeaders.isNotEmpty
          ? IOWebSocketChannel.connect(wsUri, headers: poolHeaders)
          : WebSocketChannel.connect(wsUri);
      _channel = ch;
      _wsSub = ch.stream.listen(
        _onServerMessage,
        onError: (Object err) => _handleDisconnect(
          ChatbotApiClient.explainError(err, serverUrl: _settings.serverUrl),
        ),
        onDone: () => _handleDisconnect('Sessão encerrada pelo servidor.'),
      );
      ch.sink.add(jsonEncode(<String, Object?>{'type': 'auth'}));
      _pingTimer?.cancel();
      _pingTimer = Timer.periodic(const Duration(seconds: 20), (_) {
        if (_connected) {
          _sendJson(<String, Object?>{'type': 'ping'});
        }
      });
    } catch (err) {
      _handleDisconnect(ChatbotApiClient.explainError(err, serverUrl: _settings.serverUrl));
    }
  }

  void _sendJson(Map<String, Object?> payload) {
    try {
      _channel?.sink.add(jsonEncode(payload));
    } catch (_) {}
  }

  void _handleDisconnect(String reason) {
    if (_disposed || !mounted) return;
    _clockTimer?.cancel();
    _pingTimer?.cancel();
    setState(() {
      _connected = false;
      _connecting = false;
      _aiTurnActive = false;
      _hasError = true;
      _statusText = reason;
    });
  }

  Future<void> _startMicCapture() async {
    await _micSub?.cancel();
    try {
      if (await _recorder.isRecording()) {
        await _recorder.stop();
      }
      final Stream<Uint8List> micStream = await _recorder.startStream(
        const RecordConfig(
          encoder: AudioEncoder.pcm16bits,
          sampleRate: 16000,
          numChannels: 1,
          autoGain: true,
          echoCancel: true,
          noiseSuppress: true,
          androidConfig: AndroidRecordConfig(
            audioSource: AndroidAudioSource.voiceRecognition,
            audioManagerMode: AudioManagerMode.modeNormal,
          ),
        ),
      );
      _micSub = micStream.listen(_onMicChunk);
    } catch (_) {
      if (mounted) {
        setState(() => _statusText = 'Não foi possível iniciar o microfone.');
      }
    }
  }

  void _pushPreRoll(Uint8List chunk) {
    _bargePreRoll.add(chunk);
    _bargePreRollBytes += chunk.length;
    while (_bargePreRollBytes > 6400 && _bargePreRoll.isNotEmpty) {
      _bargePreRollBytes -= _bargePreRoll.removeAt(0).length;
    }
  }

  void _onMicChunk(Uint8List chunk) {
    if (_disposed || !_connected || _paused || chunk.isEmpty) return;

    final PcmChunkStats stats = measurePcmChunk(chunk);
    final double uiLevel = (stats.rms * 4.8).clamp(0.0, 1.0);
    if (mounted && (uiLevel - _voiceLevel).abs() > 0.05) {
      setState(() => _voiceLevel = uiLevel);
    }

    final bool aiBusy = _player.isSpeaking || _aiTurnActive;
    if (!aiBusy) {
      _consecutiveBargeSamples = 0;
      _bargePreRoll.clear();
      _bargePreRollBytes = 0;
      _sendJson(<String, Object?>{
        'type': 'audio_chunk',
        'data': base64Encode(chunk),
      });
      return;
    }

    _pushPreRoll(chunk);
    if (isVoiceBargeInChunk(stats)) {
      _consecutiveBargeSamples += stats.samples;
    } else {
      _consecutiveBargeSamples = 0;
    }

    final DateTime now = DateTime.now();
    final bool postBargeWindow = now.difference(_lastBargeAt) < const Duration(milliseconds: 350);
    if (_consecutiveBargeSamples >= 960 && !postBargeWindow) {
      _lastBargeAt = now;
      _consecutiveBargeSamples = 0;
      _activeTurnId = -1;
      _aiTurnActive = false;
      _player.flushImmediate();
      _sendJson(<String, Object?>{'type': 'barge_in', 'turn_id': _lastTurnId});
      for (final Uint8List pre in _bargePreRoll) {
        _sendJson(<String, Object?>{'type': 'audio_chunk', 'data': base64Encode(pre)});
      }
      _bargePreRoll.clear();
      _bargePreRollBytes = 0;
      if (mounted) {
        setState(() => _statusText = 'Ouvindo você...');
      }
      return;
    }

    if (postBargeWindow) {
      _sendJson(<String, Object?>{'type': 'audio_chunk', 'data': base64Encode(chunk)});
    }
  }

  void _onServerMessage(dynamic raw) {
    if (_disposed || !mounted || raw is! String) return;
    Map<String, dynamic> msg;
    try {
      msg = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return;
    }

    final String type = '${msg['type'] ?? ''}';
    final int turnId = (msg['turn_id'] as num?)?.toInt() ?? 0;

    switch (type) {
      case 'ready':
        _sendJson(<String, Object?>{
          'type': 'start_live',
          'voice': _settings.voice,
          'thinking': _settings.mode == ChatMode.thinking,
          'track': _settings.studyTrack.apiValue,
          if (widget.activeKcId != null) 'kc_id': widget.activeKcId,
        });
        break;

      case 'live_started':
        setState(() {
          _connected = true;
          _connecting = false;
          _hasError = false;
          _statusText = _paused ? 'Microfone pausado' : 'Ouvindo você';
        });
        _clockTimer?.cancel();
        _clockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
          if (mounted && _connected && !_paused) {
            setState(() => _elapsedSeconds++);
          }
        });
        _syncTripodTimer();
        unawaited(_startMicCapture());
        break;

      case 'status':
        final String s = '${msg['text'] ?? ''}';
        if (s.isNotEmpty) setState(() => _statusText = s);
        break;

      case 'turn_started':
        _lastTurnId = turnId;
        _activeTurnId = turnId;
        setState(() {
          _aiTurnActive = true;
          _liveThinking = '';
          _statusText = _settings.mode == ChatMode.thinking ? 'Pensando...' : 'Processando...';
        });
        break;

      case 'user_subtitle':
        final String uText = '${msg['text'] ?? ''}'.trim();
        if (uText.isNotEmpty) {
          setState(() {
            _messages.add(
              ChatMessage(
                id: 'live-u-$turnId-${DateTime.now().microsecondsSinceEpoch}',
                isUser: true,
                text: uText,
              ),
            );
            _messages.add(
              ChatMessage(
                id: 'live-a-$turnId',
                isUser: false,
                text: '',
                isStreaming: true,
                kcId: widget.activeKcId,
              ),
            );
          });
          widget.onMessagesSynced?.call(List<ChatMessage>.from(_messages));
          _scrollToBottom();
        }
        break;

      case 'model_thinking':
        if (turnId != _activeTurnId) return;
        final String tDelta = '${msg['text'] ?? ''}';
        if (tDelta.isNotEmpty) {
          setState(() {
            _liveThinking = tDelta;
            final ChatMessage? target = _findAssistantTurn(turnId);
            if (target != null) target.thinking = _liveThinking;
          });
        }
        break;

      case 'model_subtitle':
        if (turnId != _activeTurnId) return;
        final String sub = '${msg['text'] ?? ''}';
        setState(() {
          _latestSubtitle = sub;
          final ChatMessage? target = _findAssistantTurn(turnId);
          if (target != null) target.text = sub;
          _statusText = 'Respondendo...';
        });
        _scrollToBottom();
        break;

      case 'visual_highlights':
        final List<VisualHighlightBox> parsed = ((msg['items'] as List?) ?? const <dynamic>[])
            .map(VisualHighlightBox.fromJson)
            .whereType<VisualHighlightBox>()
            .toList();
        if (parsed.isNotEmpty) {
          setState(() {
            _highlights = parsed;
            final ChatMessage? target = _findAssistantTurn(turnId);
            if (target != null) target.highlights = parsed;
          });
        }
        break;

      case 'audio_chunk':
        if (turnId != _activeTurnId || _speakerMuted) return;
        final String b64 = '${msg['data'] ?? ''}';
        if (b64.isEmpty) return;
        _player.add(base64Decode(b64));
        if (mounted && _statusText != 'Falando...') {
          setState(() => _statusText = 'Falando...');
        }
        break;

      case 'interrupted':
        _activeTurnId = -1;
        _aiTurnActive = false;
        _player.flushImmediate();
        setState(() {
          final ChatMessage? target = _findAssistantTurn(turnId);
          if (target != null) target.isStreaming = false;
          _statusText = 'Ouvindo você';
        });
        widget.onMessagesSynced?.call(List<ChatMessage>.from(_messages));
        break;

      case 'turn_complete':
        if (turnId == _activeTurnId) _player.endTurn();
        setState(() {
          _aiTurnActive = false;
          final ChatMessage? target = _findAssistantTurn(turnId);
          if (target != null) target.isStreaming = false;
          _statusText = _paused ? 'Microfone pausado' : 'Ouvindo você';
        });
        widget.onMessagesSynced?.call(List<ChatMessage>.from(_messages));
        break;

      case 'live_stopped':
        _clockTimer?.cancel();
        _pingTimer?.cancel();
        _tripodTimer?.cancel();
        unawaited(_micSub?.cancel());
        _micSub = null;
        _player.flushImmediate();
        setState(() {
          _connected = false;
          _connecting = false;
          _aiTurnActive = false;
          _hasError = true;
          _statusText = '${msg['message'] ?? 'Modo ao vivo pausado por silêncio (\$0,00 GPU) — toque em Reconectar.'}';
        });
        break;

      case 'error':
        setState(() {
          _aiTurnActive = false;
          _statusText = '${msg['message'] ?? 'Erro no servidor.'}';
        });
        break;
    }
  }

  ChatMessage? _findAssistantTurn(int turnId) {
    final String expectedId = 'live-a-$turnId';
    for (int i = _messages.length - 1; i >= 0; i--) {
      if (_messages[i].id == expectedId) return _messages[i];
    }
    return null;
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_transcriptScroll.hasClients) {
        _transcriptScroll.animateTo(
          _transcriptScroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 180),
          curve: ChatbotMotion.smooth,
        );
      }
    });
  }

  void _applySettings(ChatbotSettings updated, {bool notifySocket = false}) {
    setState(() => _settings = updated);
    widget.onSettingsChanged(updated);
    unawaited(updated.save());
    _syncTripodTimer();
    if (notifySocket && _connected) {
      _sendJson(<String, Object?>{
        'type': 'config_update',
        'voice': updated.voice,
        'thinking': updated.mode == ChatMode.thinking,
        'track': updated.studyTrack.apiValue,
        if (widget.activeKcId != null) 'kc_id': widget.activeKcId,
      });
    }
  }

  Future<void> _pickImage(ImageSource source) async {
    try {
      final XFile? file = await _picker.pickImage(
        source: source,
        maxWidth: 1600,
        imageQuality: 86,
      );
      if (file == null || !mounted) return;
      final Uint8List bytes = await file.readAsBytes();
      final String lower = file.name.toLowerCase();
      setState(() {
        _pendingImageBytes = bytes;
        _pendingImageMime = lower.endsWith('.png') ? 'image/png' : 'image/jpeg';
      });
    } catch (_) {}
  }

  Future<void> _sendInlineMessage() async {
    final String text = _textController.text.trim();
    if (!_connected || (text.isEmpty && _pendingImageBytes == null && !_cameraEnabled)) return;
    Uint8List? attachBytes = _pendingImageBytes;
    if (attachBytes == null && _cameraEnabled) {
      attachBytes = await _captureCameraSnapshot();
    }
    if (text.isEmpty && attachBytes == null) return;
    _activeTurnId = -1;
    _player.flushImmediate();
    _sendJson(<String, Object?>{'type': 'barge_in', 'turn_id': _lastTurnId});
    _sendJson(<String, Object?>{
      'type': 'user_transcript',
      'text': text.isNotEmpty ? text : 'O que você vê aqui?',
      if (attachBytes != null) 'image_b64': base64Encode(attachBytes),
      if (attachBytes != null) 'image_mime': _pendingImageMime,
      'speak': !_speakerMuted,
      'voice': _settings.voice,
      'thinking': _settings.mode == ChatMode.thinking,
    });
    if (mounted) {
      setState(() {
        _textController.clear();
        _pendingImageBytes = null;
      });
    }
  }

  void _openAttachmentSheet() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: ChatbotColors.surfaceElevated,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(26)),
        side: BorderSide(color: ChatbotColors.specular, width: 0.5),
      ),
      builder: (BuildContext ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              const HigSheetGrabber(),
              ListTile(
                minTileHeight: 50,
                leading: const Icon(Icons.photo_camera_outlined, color: ChatbotColors.label),
                title: const Text('Foto do caderno / redação', style: ChatbotType.subhead),
                onTap: () {
                  Navigator.pop(ctx);
                  unawaited(_pickImage(ImageSource.camera));
                },
              ),
              ListTile(
                minTileHeight: 50,
                leading: const Icon(Icons.photo_outlined, color: ChatbotColors.label),
                title: const Text('Galeria', style: ChatbotType.subhead),
                onTap: () {
                  Navigator.pop(ctx);
                  unawaited(_pickImage(ImageSource.gallery));
                },
              ),
              if (_cameraEnabled)
                ListTile(
                  minTileHeight: 50,
                  leading: const Icon(Icons.document_scanner_outlined, color: ChatbotColors.thinkingAccent),
                  title: const Text('Ler cursiva agora (Chandra OCR 2)', style: ChatbotType.subhead),
                  onTap: () {
                    Navigator.pop(ctx);
                    unawaited(_askAboutCurrentView(literalCursive: true));
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  void _openLiveSettingsSheet() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: ChatbotColors.surfaceElevated,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
        side: BorderSide(color: ChatbotColors.specular, width: 0.6),
      ),
      builder: (BuildContext ctx) => StatefulBuilder(
        builder: (BuildContext ctx, StateSetter setSheetState) {
          final bool isClara = _settings.voice != 'male';
          final bool isThinking = _settings.mode == ChatMode.thinking;
          void update(ChatbotSettings next, {bool socket = true}) {
            _applySettings(next, notifySocket: socket);
            setSheetState(() {});
          }

          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 2, 18, 18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  const HigSheetGrabber(),
                  const Text('Ajustes do Modo Ao Vivo', style: ChatbotType.title),
                  const SizedBox(height: 14),
                  const Text('TRILHA PEDAGÓGICA (FSRS-7)', style: ChatbotType.sectionHeader),
                  const SizedBox(height: 8),
                  Row(
                    children: StudyTrack.values.map((StudyTrack t) {
                      final bool sel = _settings.studyTrack == t;
                      return Expanded(
                        child: Padding(
                          padding: EdgeInsets.only(right: t == StudyTrack.concurso ? 0 : 6),
                          child: _VoiceChip(
                            label: t.label,
                            selected: sel,
                            expand: true,
                            accentColor: ChatbotColors.systemBlue,
                            onTap: () => update(_settings.copyWith(studyTrack: t)),
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 14),
                  const Text('VOZ FIXA (QWEN3-TTS PT-BR)', style: ChatbotType.sectionHeader),
                  const SizedBox(height: 8),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: _VoiceChip(
                          label: 'Voz Clara (Fixa)',
                          selected: isClara,
                          expand: true,
                          onTap: () => update(_settings.copyWith(voice: 'fem')),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _VoiceChip(
                          label: 'Voz Lucas (Fixa)',
                          selected: !isClara,
                          expand: true,
                          onTap: () => update(_settings.copyWith(voice: 'male')),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  _SettingToggleRow(
                    title: 'Modo Pensar profundo',
                    subtitle: 'Cadeia de raciocínio antes de responder',
                    value: isThinking,
                    onChanged: (bool v) =>
                        update(_settings.copyWith(mode: v ? ChatMode.thinking : ChatMode.fast)),
                  ),
                  _SettingToggleRow(
                    title: 'Chandra OCR 2 (cursiva)',
                    subtitle: 'Transcrição literal de caderno/redação na GPU L4',
                    value: _settings.useChandraOcr,
                    onChanged: (bool v) => update(_settings.copyWith(useChandraOcr: v), socket: false),
                  ),
                  _SettingToggleRow(
                    title: 'Modo Tripé econômico',
                    subtitle: 'Só envia quadro quando a folha muda (economiza GPU)',
                    value: _settings.tripodAutoCapture,
                    onChanged: (bool v) =>
                        update(_settings.copyWith(tripodAutoCapture: v), socket: false),
                  ),
                  _SettingToggleRow(
                    title: 'Salvar redações no R2',
                    subtitle: 'Frames ao vivo ficam só em RAM (zero desperdício)',
                    value: _settings.saveMediaToR2,
                    onChanged: (bool v) =>
                        update(_settings.copyWith(saveMediaToR2: v), socket: false),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  String _formatClock(int sec) {
    final String m = (sec ~/ 60).toString().padLeft(2, '0');
    final String s = (sec % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final bool reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    final bool hasDraft = _textController.text.trim().isNotEmpty || _pendingImageBytes != null;
    final bool cameraReady = _cameraEnabled && _cameraCtrl != null && _cameraCtrl!.value.isInitialized;

    return Scaffold(
      backgroundColor: ChatbotColors.background,
      body: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          // 1. FUNDO: Câmera fullscreen (estilo print Grok Live) OU orbe OLED luminoso
          if (cameraReady)
            Positioned.fill(
              child: FittedBox(
                fit: BoxFit.cover,
                child: SizedBox(
                  width: _cameraCtrl!.value.previewSize?.height ?? 720,
                  height: _cameraCtrl!.value.previewSize?.width ?? 1280,
                  child: CameraPreview(_cameraCtrl!),
                ),
              ),
            )
          else
            Positioned.fill(
              child: _buildAmbientOrbStage(reduceMotion),
            ),

          // 2. OVERLAY DE CAXINHAS VERDE / ÂMBAR / VERMELHO (`1000×1000`) sobre o caderno
          if (_highlights.isNotEmpty)
            Positioned.fill(
              child: VisualHighlightOverlay(
                highlights: _highlights,
                dimOutside: cameraReady,
              ),
            ),

          // 3. Gradientes sutis superior/inferior para leitura confortável dos controles Apple HIG
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: 112,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: <Color>[
                      Colors.black.withAlpha(cameraReady ? 150 : 90),
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            height: 220,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.bottomCenter,
                    end: Alignment.topCenter,
                    colors: <Color>[
                      Colors.black.withAlpha(cameraReady ? 215 : 170),
                      Colors.black.withAlpha(cameraReady ? 120 : 60),
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
            ),
          ),

          // 4. CAMADA DE CONTROLES (SafeArea)
          SafeArea(
            child: Column(
              children: <Widget>[
                // Topo flutuante (vidro translúcido escuro, 44×44 pt)
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 8, 14, 6),
                  child: Row(
                    children: <Widget>[
                      _LiveGlassCircle(
                        tooltip: 'Voltar ao chat',
                        onTap: () => Navigator.of(context).pop(_messages),
                        child: const Icon(
                          Icons.arrow_back_ios_new_rounded,
                          size: 17,
                          color: ChatbotColors.label,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Center(
                          child: Container(
                            constraints: const BoxConstraints(minHeight: 36),
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                            decoration: BoxDecoration(
                              color: Colors.black.withAlpha(150),
                              borderRadius: BorderRadius.circular(18),
                              border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                if (_connecting || _cameraInitializing) ...<Widget>[
                                  CupertinoActivityIndicator(
                                    radius: 5.5,
                                    color: ChatbotColors.thinkingAccent,
                                    animating: !reduceMotion,
                                  ),
                                  const SizedBox(width: 6),
                                ] else ...<Widget>[
                                  Container(
                                    width: 7,
                                    height: 7,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: _hasError
                                          ? ChatbotColors.danger
                                          : (_connected
                                              ? ChatbotColors.activeGreen
                                              : ChatbotColors.secondary),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                ],
                                Flexible(
                                  child: Text(
                                    _settings.studyTrack == StudyTrack.general
                                        ? _statusText
                                        : '${_settings.studyTrack.label} · $_statusText',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: ChatbotType.caption.copyWith(
                                      color: _hasError ? ChatbotColors.danger : ChatbotColors.label,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  _formatClock(_elapsedSeconds),
                                  style: ChatbotType.caption.copyWith(
                                    color: ChatbotColors.secondary,
                                    fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      if (cameraReady && _cameras.length > 1)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: _LiveGlassCircle(
                            tooltip: 'Trocar câmera',
                            onTap: () => unawaited(_switchCamera()),
                            child: const Icon(
                              Icons.cameraswitch_outlined,
                              size: 19,
                              color: ChatbotColors.label,
                            ),
                          ),
                        ),
                      _LiveGlassCircle(
                        tooltip: _showTranscriptDrawer ? 'Ocultar transcrição' : 'Ver transcrição',
                        onTap: () => setState(() => _showTranscriptDrawer = !_showTranscriptDrawer),
                        active: _showTranscriptDrawer,
                        child: Icon(
                          _showTranscriptDrawer ? Icons.subtitles_rounded : Icons.subtitles_outlined,
                          size: 19,
                          color: _showTranscriptDrawer ? ChatbotColors.pillInk : ChatbotColors.label,
                        ),
                      ),
                    ],
                  ),
                ),

                if (widget.activeKcTitle != null && widget.activeKcTitle!.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      decoration: BoxDecoration(
                        color: ChatbotColors.systemBlue.withAlpha(42),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: ChatbotColors.systemBlue.withAlpha(110), width: 0.5),
                      ),
                      child: Text(
                        'FSRS-7 · ${widget.activeKcTitle}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ChatbotType.caption.copyWith(
                          color: ChatbotColors.thinkingAccent,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),

                if (_cameraError != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                    child: Text(
                      _cameraError!,
                      textAlign: TextAlign.center,
                      style: ChatbotType.caption.copyWith(color: ChatbotColors.warningAmber),
                    ),
                  ),

                // Centro livre para o caderno (ou transcrição expansível se o aluno tocar no ícone CC)
                Expanded(
                  child: _showTranscriptDrawer
                      ? _buildTranscriptCard()
                      : const SizedBox.expand(),
                ),

                // Limpar marcações se houver highlights ativos
                if (_highlights.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: SpringPressable(
                      onTap: () => setState(() => _highlights = const <VisualHighlightBox>[]),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                        decoration: BoxDecoration(
                          color: Colors.black.withAlpha(185),
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(color: ChatbotColors.specular, width: 0.5),
                        ),
                        child: Text(
                          'Limpar ${_highlights.length} marcação(ões)',
                          style: ChatbotType.caption.copyWith(color: ChatbotColors.label),
                        ),
                      ),
                    ),
                  ),

                // Banner compacto recolhível (idêntico à proporção limpa do print)
                if (_latestSubtitle.isNotEmpty && !_showTranscriptDrawer)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      decoration: ShapeDecoration(
                        color: const Color(0xD9161618),
                        shape: higSquircle(
                          18,
                          side: const BorderSide(color: ChatbotColors.hairline, width: 0.5),
                        ),
                      ),
                      child: Text(
                        _latestSubtitle,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: ChatbotType.footnote.copyWith(
                          color: ChatbotColors.label,
                          fontStyle: FontStyle.italic,
                          height: 1.38,
                        ),
                      ),
                    ),
                  )
                else if (_showTipBanner && !_showTranscriptDrawer && !cameraReady && _hasError)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Container(
                      padding: const EdgeInsets.fromLTRB(14, 8, 6, 8),
                      decoration: ShapeDecoration(
                        color: const Color(0xD91C1C1E),
                        shape: higSquircle(
                          18,
                          side: const BorderSide(color: ChatbotColors.hairline, width: 0.5),
                        ),
                      ),
                      child: Row(
                        children: <Widget>[
                          const Icon(Icons.info_outline_rounded, size: 18, color: ChatbotColors.secondary),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              _statusText,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: ChatbotType.caption.copyWith(color: ChatbotColors.body),
                            ),
                          ),
                          SpringPressable(
                            onTap: () => setState(() => _showTipBanner = false),
                            semanticLabel: 'Fechar aviso',
                            child: const Icon(Icons.close_rounded, size: 17, color: ChatbotColors.secondary),
                          ),
                        ],
                      ),
                    ),
                  ),

                // Pill rápido estilo print ("O que você vê aqui?") + botão Reconectar quando offline
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    physics: ChatbotMotion.scrollPhysics,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: <Widget>[
                        if (_hasError)
                          SpringPressable(
                            onTap: () => unawaited(_bootSession()),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                              decoration: BoxDecoration(
                                color: const Color(0xE0262629),
                                borderRadius: BorderRadius.circular(18),
                                border: Border.all(color: ChatbotColors.specular, width: 0.5),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: <Widget>[
                                  const Icon(Icons.refresh_rounded, size: 15, color: ChatbotColors.label),
                                  const SizedBox(width: 6),
                                  Text(
                                    'Reconectar',
                                    style: ChatbotType.caption.copyWith(
                                      color: ChatbotColors.label,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          )
                        else ...<Widget>[
                          SpringPressable(
                            onTap: () => unawaited(_askAboutCurrentView(literalCursive: false)),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                              decoration: BoxDecoration(
                                color: const Color(0xCC1C1C1E),
                                borderRadius: BorderRadius.circular(18),
                                border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                              ),
                              child: Text(
                                'O que você vê aqui?',
                                style: ChatbotType.caption.copyWith(
                                  color: ChatbotColors.label,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ),
                          if (cameraReady) ...<Widget>[
                            const SizedBox(width: 8),
                            SpringPressable(
                              onTap: () => unawaited(_askAboutCurrentView(literalCursive: true)),
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
                                decoration: BoxDecoration(
                                  color: ChatbotColors.systemBlue.withAlpha(48),
                                  borderRadius: BorderRadius.circular(18),
                                  border: Border.all(
                                    color: ChatbotColors.thinkingAccent.withAlpha(120),
                                    width: 0.5,
                                  ),
                                ),
                                child: Text(
                                  'Ler cursiva (Chandra 2)',
                                  style: ChatbotType.caption.copyWith(
                                    color: ChatbotColors.label,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ],
                    ),
                  ),
                ),

                if (_pendingImageBytes != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
                    child: Container(
                      padding: const EdgeInsets.fromLTRB(8, 6, 4, 6),
                      decoration: ShapeDecoration(
                        color: const Color(0xE01C1C1E),
                        shape: higSquircle(
                          16,
                          side: const BorderSide(color: ChatbotColors.hairline, width: 0.5),
                        ),
                      ),
                      child: Row(
                        children: <Widget>[
                          ClipRRect(
                            borderRadius: BorderRadius.circular(10),
                            child: Image.memory(
                              _pendingImageBytes!,
                              width: 42,
                              height: 42,
                              fit: BoxFit.cover,
                            ),
                          ),
                          const SizedBox(width: 10),
                          const Expanded(
                            child: Text('Foto pronta para enviar', style: ChatbotType.caption),
                          ),
                          SpringPressable(
                            onTap: () => setState(() => _pendingImageBytes = null),
                            semanticLabel: 'Remover foto',
                            child: const Icon(Icons.close_rounded, size: 18, color: ChatbotColors.secondary),
                          ),
                        ],
                      ),
                    ),
                  ),

                // FAIXA DE 4 CÁPSULAS LARGAS (exatamente como no print Grok Live!)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                  child: Row(
                    children: <Widget>[
                      // 1. Câmera (branco sólido quando ligada)
                      Expanded(
                        child: _LiveControlCapsule(
                          tooltip: _cameraEnabled ? 'Desligar câmera' : 'Ligar câmera no caderno',
                          active: _cameraEnabled,
                          onTap: () => unawaited(_toggleCamera()),
                          child: Icon(
                            _cameraEnabled ? Icons.videocam_rounded : Icons.videocam_off_outlined,
                            size: 22,
                            color: _cameraEnabled ? ChatbotColors.pillInk : ChatbotColors.label,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      // 2. Alto-falante (som da IA)
                      Expanded(
                        child: _LiveControlCapsule(
                          tooltip: _speakerMuted ? 'Ativar som do tutor' : 'Silenciar som do tutor',
                          onTap: () {
                            setState(() => _speakerMuted = !_speakerMuted);
                            if (_speakerMuted) _player.flushImmediate();
                          },
                          child: Icon(
                            _speakerMuted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                            size: 22,
                            color: _speakerMuted ? ChatbotColors.secondary : ChatbotColors.label,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      // 3. Microfone + 5 pontinhos reativos ao nível de voz
                      Expanded(
                        child: _LiveControlCapsule(
                          tooltip: _paused ? 'Retomar microfone' : 'Pausar microfone',
                          onTap: () {
                            if (_hasError) {
                              unawaited(_bootSession());
                              return;
                            }
                            setState(() {
                              _paused = !_paused;
                              _statusText = _paused ? 'Microfone pausado' : 'Ouvindo você';
                            });
                          },
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Icon(
                                _paused ? Icons.mic_off_rounded : Icons.mic_none_rounded,
                                size: 20,
                                color: _paused ? ChatbotColors.danger : ChatbotColors.label,
                              ),
                              const SizedBox(height: 3),
                              _FiveMicDots(
                                level: (_paused || !_connected || reduceMotion) ? 0.0 : _voiceLevel,
                                active: _connected && !_paused,
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      // 4. Engrenagem (Ajustes: Voz, Trilha FSRS-7, Chandra OCR 2, Tripé, R2)
                      Expanded(
                        child: _LiveControlCapsule(
                          tooltip: 'Ajustes de voz, OCR e FSRS-7',
                          onTap: _openLiveSettingsSheet,
                          child: const Icon(
                            Icons.settings_outlined,
                            size: 21,
                            color: ChatbotColors.label,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

                // LINHA INFERIOR: `[+] Fazer uma pergunta` + pílula coral-vermelha Encerrar
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Container(
                          constraints: const BoxConstraints(minHeight: 50),
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          decoration: BoxDecoration(
                            color: const Color(0xE0222225),
                            borderRadius: BorderRadius.circular(25),
                            border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                          ),
                          child: Row(
                            children: <Widget>[
                              Tooltip(
                                message: 'Anexar foto',
                                child: SpringPressable(
                                  onTap: _openAttachmentSheet,
                                  semanticLabel: 'Anexar foto',
                                  child: const Icon(Icons.add_rounded, size: 24, color: ChatbotColors.label),
                                ),
                              ),
                              Expanded(
                                child: TextField(
                                  controller: _textController,
                                  style: ChatbotType.subhead.copyWith(fontWeight: FontWeight.w400),
                                  textInputAction: TextInputAction.send,
                                  onSubmitted: (_) => unawaited(_sendInlineMessage()),
                                  decoration: InputDecoration(
                                    hintText: 'Fazer uma pergunta',
                                    hintStyle: ChatbotType.subhead.copyWith(
                                      color: ChatbotColors.secondary,
                                      fontWeight: FontWeight.w400,
                                    ),
                                    isDense: true,
                                    border: InputBorder.none,
                                    contentPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 12),
                                  ),
                                ),
                              ),
                              if (hasDraft)
                                Tooltip(
                                  message: 'Enviar mensagem',
                                  child: SpringPressable(
                                    onTap: _connected ? () => unawaited(_sendInlineMessage()) : null,
                                    enabled: _connected,
                                    semanticLabel: 'Enviar mensagem',
                                    child: Container(
                                      width: 36,
                                      height: 36,
                                      decoration: const BoxDecoration(
                                        color: ChatbotColors.pillWhite,
                                        shape: BoxShape.circle,
                                      ),
                                      child: const Icon(
                                        Icons.arrow_upward_rounded,
                                        size: 19,
                                        color: ChatbotColors.pillInk,
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Tooltip(
                        message: 'Encerrar',
                        child: SpringPressable(
                          onTap: () => Navigator.of(context).pop(_messages),
                          hapticStyle: HigHaptic.medium,
                          semanticLabel: 'Encerrar',
                          child: Container(
                            width: 86,
                            height: 50,
                            decoration: BoxDecoration(
                              color: const Color(0xFFFF5C52),
                              borderRadius: BorderRadius.circular(25),
                            ),
                            alignment: Alignment.center,
                            child: const Icon(
                              Icons.call_end_rounded,
                              size: 24,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAmbientOrbStage(bool reduceMotion) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          AnimatedBuilder(
            animation: _pulseCtrl,
            builder: (BuildContext context, _) {
              final double pulse = reduceMotion ? 0.0 : _pulseCtrl.value;
              final double level = reduceMotion ? 0.0 : _voiceLevel;
              final double scale = 1.0 + (pulse * 0.035) + (level * 0.14) + (_aiTurnActive && !reduceMotion ? 0.04 : 0.0);
              final Color aura = _hasError
                  ? ChatbotColors.danger
                  : (_aiTurnActive
                      ? ChatbotColors.label
                      : (_connected ? ChatbotColors.thinkingAccent : ChatbotColors.systemBlue));
              return SizedBox(
                width: 176,
                height: 176,
                child: Stack(
                  alignment: Alignment.center,
                  children: <Widget>[
                    Transform.scale(
                      scale: 1.0 + (pulse * 0.08) + (level * 0.2),
                      child: Container(
                        width: 164,
                        height: 164,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: RadialGradient(
                            colors: <Color>[
                              aura.withAlpha(_connected || _aiTurnActive ? 48 : 24),
                              aura.withAlpha(10),
                              Colors.transparent,
                            ],
                          ),
                        ),
                      ),
                    ),
                    Transform.scale(
                      scale: scale,
                      child: Container(
                        width: 124,
                        height: 124,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: ChatbotColors.surface,
                          border: Border.all(color: aura.withAlpha(_connected ? 105 : 52), width: 0.8),
                        ),
                        alignment: Alignment.center,
                        child: ChatbotEmblem(size: 82, color: aura, luminous: true),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
          const SizedBox(height: 14),
          const Text('Modo Voz e Câmera', style: ChatbotType.title),
          const SizedBox(height: 4),
          Text(
            'Toque no botão da câmera para apontar ao caderno',
            style: ChatbotType.footnote.copyWith(color: ChatbotColors.secondary),
          ),
        ],
      ),
    );
  }

  Widget _buildTranscriptCard() {
    return Container(
      margin: const EdgeInsets.fromLTRB(14, 6, 14, 10),
      padding: const EdgeInsets.all(14),
      decoration: ShapeDecoration(
        color: const Color(0xDC141416),
        shape: higSquircle(22, side: const BorderSide(color: ChatbotColors.hairline, width: 0.5)),
      ),
      child: _messages.isEmpty
          ? const Center(
              child: Text(
                'Fale naturalmente. Se interromper no meio, eu paro na hora.',
                textAlign: TextAlign.center,
                style: ChatbotType.footnote,
              ),
            )
          : ListView.builder(
              controller: _transcriptScroll,
              physics: ChatbotMotion.scrollPhysics,
              itemCount: _messages.length,
              itemBuilder: (BuildContext ctx, int idx) {
                final ChatMessage m = _messages[idx];
                return Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        m.isUser ? 'Você' : 'Tutor',
                        style: ChatbotType.caption.copyWith(
                          color: m.isUser ? ChatbotColors.thinkingAccent : ChatbotColors.label,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        m.text.isEmpty ? '...' : m.text,
                        style: ChatbotType.subhead.copyWith(
                          color: ChatbotColors.body,
                          fontWeight: FontWeight.w400,
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
    );
  }
}

class _LiveGlassCircle extends StatelessWidget {
  const _LiveGlassCircle({
    required this.tooltip,
    required this.onTap,
    required this.child,
    this.active = false,
  });

  final String tooltip;
  final VoidCallback onTap;
  final Widget child;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: SpringPressable(
        onTap: onTap,
        hapticStyle: HigHaptic.light,
        semanticLabel: tooltip,
        child: Container(
          width: kMinTouchTarget,
          height: kMinTouchTarget,
          decoration: BoxDecoration(
            color: active ? ChatbotColors.pillWhite : const Color(0xA61C1C1E),
            shape: BoxShape.circle,
            border: Border.all(color: ChatbotColors.hairline, width: 0.5),
          ),
          alignment: Alignment.center,
          child: child,
        ),
      ),
    );
  }
}

class _LiveControlCapsule extends StatelessWidget {
  const _LiveControlCapsule({
    required this.tooltip,
    required this.onTap,
    required this.child,
    this.active = false,
  });

  final String tooltip;
  final VoidCallback onTap;
  final Widget child;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: SpringPressable(
        onTap: onTap,
        expandWidth: true,
        pressedScale: 0.95,
        hapticStyle: HigHaptic.light,
        semanticLabel: tooltip,
        child: AnimatedContainer(
          width: double.infinity,
          height: 50,
          duration: ChatbotMotion.microDuration,
          curve: ChatbotMotion.smooth,
          decoration: BoxDecoration(
            color: active ? ChatbotColors.pillWhite : const Color(0xCC222226),
            borderRadius: BorderRadius.circular(25),
            border: Border.all(
              color: active ? ChatbotColors.pillWhite : ChatbotColors.hairline,
              width: 0.5,
            ),
          ),
          alignment: Alignment.center,
          child: child,
        ),
      ),
    );
  }
}

class _FiveMicDots extends StatelessWidget {
  const _FiveMicDots({required this.level, required this.active});

  final double level;
  final bool active;

  @override
  Widget build(BuildContext context) {
    const List<double> weights = <double>[0.45, 0.78, 1.0, 0.78, 0.45];
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: List<Widget>.generate(5, (int i) {
        final double lit = active ? (0.35 + level * weights[i] * 0.65).clamp(0.28, 1.0) : 0.22;
        return Container(
          width: 3.0,
          height: 3.0 + (active ? level * weights[i] * 2.5 : 0.0),
          margin: const EdgeInsets.symmetric(horizontal: 1.5),
          decoration: BoxDecoration(
            color: Colors.white.withAlpha((lit * 255).round()),
            borderRadius: BorderRadius.circular(1.5),
          ),
        );
      }),
    );
  }
}

class _SettingToggleRow extends StatelessWidget {
  const _SettingToggleRow({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(title, style: ChatbotType.subhead),
                const SizedBox(height: 1),
                Text(subtitle, style: ChatbotType.caption),
              ],
            ),
          ),
          const SizedBox(width: 10),
          CupertinoSwitch(
            value: value,
            activeTrackColor: ChatbotColors.activeGreen,
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }
}

class _VoiceChip extends StatelessWidget {
  const _VoiceChip({
    required this.label,
    required this.selected,
    required this.onTap,
    this.accentColor = ChatbotColors.label,
    this.expand = false,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Color accentColor;
  final bool expand;

  @override
  Widget build(BuildContext context) {
    return SpringPressable(
      onTap: onTap,
      expandWidth: expand,
      hapticStyle: HigHaptic.selection,
      semanticLabel: label,
      child: AnimatedContainer(
        width: expand ? double.infinity : null,
        duration: ChatbotMotion.layoutDuration,
        curve: ChatbotMotion.smooth,
        constraints: const BoxConstraints(minHeight: 38),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: selected ? accentColor.withAlpha(32) : ChatbotColors.surfaceTertiary,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected ? accentColor.withAlpha(160) : ChatbotColors.hairline,
            width: 0.6,
          ),
        ),
        alignment: Alignment.center,
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: ChatbotType.caption.copyWith(
            color: selected ? ChatbotColors.label : ChatbotColors.secondary,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          ),
        ),
      ),
    );
  }
}
