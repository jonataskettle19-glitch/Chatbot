import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/cupertino.dart' show CupertinoActivityIndicator, CupertinoPageRoute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:record/record.dart';

import '../audio/hifi_pcm_player.dart';
import '../models/chat_models.dart';
import '../services/chatbot_api.dart';
import '../theme/chatbot_motion.dart';
import '../theme/chatbot_tokens.dart';
import '../widgets/chat_message_bubble.dart';
import '../widgets/chatbot_emblem.dart';
import '../widgets/fsrs_study_sheet.dart';
import '../widgets/grok_composer.dart';
import '../widgets/spring_pressable.dart';
import 'chatbot_live_screen.dart';

class ChatbotHomeScreen extends StatefulWidget {
  const ChatbotHomeScreen({
    super.key,
    this.initialSettings,
    this.initialHistory,
    this.autoWarmOnStart = true,
  });

  final ChatbotSettings? initialSettings;
  final List<ChatConversation>? initialHistory;
  final bool autoWarmOnStart;

  @override
  State<ChatbotHomeScreen> createState() => _ChatbotHomeScreenState();
}

class _ChatbotHomeScreenState extends State<ChatbotHomeScreen> with WidgetsBindingObserver {
  static const MethodChannel _nativeSpeechChannel = MethodChannel('com.chatbot/speech_asr');

  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  final TextEditingController _controller = TextEditingController();
  final TextEditingController _drawerSearchCtrl = TextEditingController();
  final ScrollController _chatScroll = ScrollController();
  final ImagePicker _imagePicker = ImagePicker();
  final AudioRecorder _dictationRecorder = AudioRecorder();
  final HiFiStreamPlayer _ttsPlayer = HiFiStreamPlayer(sampleRate: 24000);

  late ChatbotSettings _settings;
  List<ChatConversation> _history = <ChatConversation>[];
  late ChatConversation _activeChat;

  ChatAttachment? _attachment;
  bool _isSending = false;
  bool _isDictating = false;
  bool _nativeSpeechActive = false;
  bool _dictationErrorShown = false;
  bool _asrInFlight = false;
  bool _gpuOnline = false;
  bool _wakingGpu = false;
  bool _isModalProvider = false;
  bool _isInstantPool = false;
  String _poolLabel = '';
  double _gpuSavingsPct = 0.0;
  int _gpuSessionSeconds = 0;
  String _gpuSessionState = '';
  String _gpuStatusLabel = 'GPU KAGGLE: DESLIGADA';
  String? _activeKcId;
  String? _activeKcTitle;
  ChatbotHealthInfo? _healthInfo;
  Future<bool>? _activeWakeFuture;
  String _dictationPreview = '';
  double _dictationLevel = 0.0;
  String? _speakingMessageId;
  bool _nextPromptFromVoice = false;
  bool _autoSpeakActive = false;
  bool _autoSpeakDraining = false;
  bool _autoSpeakStreamEnded = false;
  String _autoSpeakBuf = '';
  final List<String> _autoSpeakQueue = <String>[];
  String _drawerQuery = '';
  bool _showScrollToBottom = false;

  StreamSubscription<ChatStreamEvent>? _chatSub;
  StreamSubscription<Uint8List>? _ttsSub;
  StreamSubscription<Uint8List>? _dictationMicSub;
  Timer? _dictationTimer;
  Timer? _gpuClockTimer;
  Timer? _passivePollTimer;
  Timer? _queuePollTimer;
  Timer? _speakCompleteTimer;
  final BytesBuilder _dictationPcm = BytesBuilder(copy: false);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _settings = widget.initialSettings ?? ChatbotSettings.defaults;
    _history = List<ChatConversation>.from(widget.initialHistory ?? const <ChatConversation>[]);
    _activeChat = _createFreshConversation();
    _controller.addListener(() {
      if (_controller.text.trim().isEmpty && _nextPromptFromVoice) {
        _nextPromptFromVoice = false;
      }
      if (mounted) setState(() {});
    });
    _drawerSearchCtrl.addListener(() {
      final String q = _drawerSearchCtrl.text.trim();
      if (q != _drawerQuery && mounted) {
        setState(() => _drawerQuery = q);
      }
    });
    _chatScroll.addListener(_onChatScrollChanged);
    _nativeSpeechChannel.setMethodCallHandler(_handleNativeSpeechEvent);
    unawaited(_initAppStartup());
  }

  void _onChatScrollChanged() {
    if (!_chatScroll.hasClients) return;
    final double dist = _chatScroll.position.maxScrollExtent - _chatScroll.position.pixels;
    final bool shouldShow = dist > 140 && _activeChat.messages.isNotEmpty;
    if (shouldShow != _showScrollToBottom && mounted) {
      setState(() => _showScrollToBottom = shouldShow);
    }
  }

  void _stopGeneration() {
    _chatSub?.cancel();
    _chatSub = null;
    if (!mounted) return;
    setState(() {
      for (final ChatMessage m in _activeChat.messages) {
        if (m.isStreaming) {
          m.isStreaming = false;
          m.statusText = '';
          if (m.text.trim().isEmpty) {
            m.text = 'Geração interrompida.';
          }
        }
      }
      _isSending = false;
    });
    _saveActiveChatToHistory();
  }

  void _regenerateAssistantAt(int assistantIndex) {
    if (_isSending || assistantIndex <= 0 || assistantIndex >= _activeChat.messages.length) return;
    int userIdx = assistantIndex - 1;
    while (userIdx >= 0 && !_activeChat.messages[userIdx].isUser) {
      userIdx--;
    }
    if (userIdx < 0) return;
    final String prompt = _activeChat.messages[userIdx].text.trim();
    if (prompt.isEmpty) return;
    setState(() {
      _activeChat.messages.removeRange(userIdx, assistantIndex + 1);
    });
    unawaited(_sendMessage(prompt));
  }

  Future<dynamic> _handleNativeSpeechEvent(MethodCall call) async {
    if (!mounted || !_isDictating || !_nativeSpeechActive) return null;
    switch (call.method) {
      case 'onPartial':
        final String txt = '${call.arguments ?? ''}'.trim();
        if (txt.isNotEmpty) {
          setState(() => _dictationPreview = txt);
        }
        break;
      case 'onFinal':
        final String txt = '${call.arguments ?? ''}'.trim();
        if (txt.isNotEmpty) {
          setState(() => _dictationPreview = txt);
          // Android encerra o microfone em onFinal: confirma automaticamente com marcação de entrada por voz.
          unawaited(_confirmDictation());
        }
        break;
      case 'onRms':
        final double rms = (call.arguments is num) ? (call.arguments as num).toDouble() : 0.08;
        setState(() => _dictationLevel = rms.clamp(0.06, 1.0));
        break;
      case 'onError':
        final String err = '${call.arguments ?? ''}'.trim();
        if (err.isNotEmpty && _dictationPreview.trim().isEmpty && !_dictationErrorShown) {
          _dictationErrorShown = true;
          _showNotice(err);
        }
        break;
    }
    return null;
  }

  Future<void> _initAppStartup() async {
    if (widget.initialSettings == null || widget.initialHistory == null) {
      await _loadPersistedState();
    }
    if (widget.autoWarmOnStart && mounted && ChatbotApiClient.isConfiguredUrl(_settings.serverUrl)) {
      unawaited(_ensureServerAwake());
    }
  }

  void _startSessionTimers(int initialSeconds) {
    _gpuClockTimer?.cancel();
    _passivePollTimer?.cancel();
    _gpuSessionSeconds = initialSeconds;
    _gpuClockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _gpuOnline && (!_isModalProvider || _gpuSessionState == 'ACTIVE')) {
        setState(() => _gpuSessionSeconds++);
      }
    });
    // CRÍTICO ANTI-GASTO: nunca faz polling periódico quando Modal ou Instant Pool está ativo
    final bool skipPolling =
        _isModalProvider || _isInstantPool || _settings.hasInstantPoolKey || _settings.serverUrl.contains('.modal.run');
    if (widget.autoWarmOnStart && !skipPolling) {
      _passivePollTimer = Timer.periodic(const Duration(seconds: 15), (_) async {
        if (!mounted || !_gpuOnline) return;
        final ChatbotHealthInfo? info =
            await ChatbotApiClient.checkHealth(_settings.serverUrl, passive: true);
        if (!mounted) return;
        if (info == null) {
          _stopSessionTimers();
          setState(() {
            _gpuOnline = false;
            _healthInfo = null;
            _gpuStatusLabel = 'GPU KAGGLE: DESLIGADA';
          });
        } else {
          _healthInfo = info;
        }
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _passivePollTimer?.cancel();
      _passivePollTimer = null;
      _gpuClockTimer?.cancel();
      _gpuClockTimer = null;
      if (_isDictating) {
        unawaited(_cancelDictation());
      }
    }
  }

  void _stopSessionTimers() {
    _gpuClockTimer?.cancel();
    _gpuClockTimer = null;
    _passivePollTimer?.cancel();
    _passivePollTimer = null;
    _queuePollTimer?.cancel();
    _queuePollTimer = null;
    _gpuSessionSeconds = 0;
  }

  String _labelForSessionState(String sess) {
    switch (sess.trim().toUpperCase()) {
      case 'ACTIVE':
        return 'GPU KAGGLE: ATIVA';
      case 'QUEUED':
        return 'GPU KAGGLE: NA FILA (QUEUED)';
      case 'RUNNING':
        return 'GPU KAGGLE: INICIANDO...';
      case 'ERROR':
        return 'GPU KAGGLE: ERRO NO BOOT';
      default:
        return 'GPU KAGGLE: DESLIGADA';
    }
  }

  void _startQueuePolling() {
    if (!widget.autoWarmOnStart) return;
    _queuePollTimer?.cancel();
    _queuePollTimer = Timer.periodic(const Duration(seconds: 10), (_) async {
      if (!mounted || _gpuOnline) {
        _queuePollTimer?.cancel();
        _queuePollTimer = null;
        return;
      }
      final ChatbotGpuStatus? st =
          await ChatbotApiClient.checkGpuStatus(_settings.serverUrl, passive: true);
      if (!mounted || st == null) return;
      if (st.active && st.health != null) {
        _queuePollTimer?.cancel();
        _queuePollTimer = null;
        _healthInfo = st.health;
        _startSessionTimers(st.health!.uptimeSeconds);
        setState(() {
          _gpuOnline = true;
          _wakingGpu = false;
          _gpuSessionState = 'ACTIVE';
          _gpuStatusLabel = 'GPU KAGGLE: ATIVA';
        });
        _showNotice('GPU Kaggle T4 x2 conectada e pronta!');
        return;
      }
      setState(() {
        _gpuSessionState = st.sessionState;
        _gpuStatusLabel = _labelForSessionState(st.sessionState);
      });
      if (st.sessionState != 'QUEUED' && st.sessionState != 'RUNNING') {
        _queuePollTimer?.cancel();
        _queuePollTimer = null;
      }
    });
  }

  String _formatSessionClock(int totalSec) {
    final int h = totalSec ~/ 3600;
    final int m = (totalSec % 3600) ~/ 60;
    final int s = totalSec % 60;
    final String mm = m.toString().padLeft(2, '0');
    final String ss = s.toString().padLeft(2, '0');
    return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
  }

  Future<bool> _ensureServerAwake({
    bool force = false,
    bool failFastOnQueue = false,
    void Function(String status)? onStatus,
  }) {
    if (!force && _gpuOnline && _healthInfo != null) {
      return Future<bool>.value(true);
    }
    if (_activeWakeFuture != null) {
      return _activeWakeFuture!;
    }
    final Future<bool> fut = () async {
      if (mounted) {
        setState(() {
          _wakingGpu = true;
          _gpuStatusLabel = 'GPU KAGGLE: CONECTANDO...';
        });
      }
      final ChatbotGpuStatus? directCheck = ChatbotApiClient.isConfiguredUrl(_settings.serverUrl)
          ? await ChatbotApiClient.checkGpuStatus(
              _settings.serverUrl,
              passive: !force,
              apiProvider: _settings.llmProvider,
              apiKey: _settings.llmApiKey,
              apiBase: _settings.llmApiBase,
              apiModel: _settings.llmModel,
            )
          : null;
      if (directCheck != null) {
        if (directCheck.active && directCheck.health != null) {
          _healthInfo = directCheck.health;
          final bool isPool = directCheck.isInstantPool;
          final bool isModal = directCheck.isModal;
          final String pLabel = directCheck.poolShortLabel.isNotEmpty
              ? directCheck.poolShortLabel
              : (findInstantPoolPreset(_settings.llmProvider)?.shortLabel ?? 'Pool <1s');
          if (mounted) {
            setState(() {
              _gpuOnline = true;
              _wakingGpu = false;
              _isInstantPool = isPool;
              _isModalProvider = isModal;
              _poolLabel = pLabel;
              _gpuSavingsPct = directCheck.savingsPct;
              _gpuSessionState = isPool
                  ? 'ACTIVE'
                  : (isModal ? (directCheck.warm ? 'ACTIVE' : 'STANDBY') : 'ACTIVE');
              _gpuStatusLabel = isPool
                  ? '${pLabel.toUpperCase()} • <1s · \$0 parado'
                  : (isModal
                      ? (directCheck.warm
                          ? 'MODAL L40S: ATIVA'
                          : 'MODAL ECO: STANDBY (${directCheck.savingsPct.round()}% eco)')
                      : 'GPU KAGGLE: ATIVA');
            });
          }
          if (!isPool) {
            _startSessionTimers(directCheck.health!.uptimeSeconds);
          }
          return true;
        }
        if (directCheck.isCloudProxy) {
          if (mounted) {
            setState(() {
              _gpuOnline = false;
              _gpuSessionState = directCheck.sessionState;
              _gpuStatusLabel = _labelForSessionState(directCheck.sessionState);
            });
          }
          if (directCheck.sessionState == 'QUEUED' || directCheck.sessionState == 'RUNNING') {
            _startQueuePolling();
          }
          if (directCheck.reason.isNotEmpty) {
            onStatus?.call(directCheck.reason);
          }
          if (failFastOnQueue &&
              (directCheck.sessionState == 'QUEUED' ||
                  directCheck.sessionState.isEmpty ||
                  directCheck.sessionState == 'ERROR')) {
            if (mounted) {
              setState(() => _wakingGpu = false);
            }
            return false;
          }
        }
      }
      final bool hasKaggleCreds =
          _settings.kaggleUsername.trim().isNotEmpty && _settings.kaggleKey.trim().isNotEmpty;
      final bool isEphemeralTunnel = _settings.serverUrl.contains('trycloudflare.com');
      if (hasKaggleCreds && (!ChatbotApiClient.isConfiguredUrl(_settings.serverUrl) || (force && isEphemeralTunnel))) {
        final Stopwatch kWatch = Stopwatch()..start();
        while (mounted && kWatch.elapsed < const Duration(minutes: 5)) {
          final ({String tunnelUrl, String controlToken})? found =
              await ChatbotApiClient.discoverKaggleTunnel(
            kaggleUsername: _settings.kaggleUsername,
            kaggleKey: _settings.kaggleKey,
            kernelSlug: _settings.kaggleKernelSlug,
          );
          if (found != null && found.tunnelUrl.isNotEmpty && mounted) {
            final ChatbotHealthInfo? alive =
                await ChatbotApiClient.checkHealth(found.tunnelUrl, timeout: const Duration(seconds: 4));
            if (alive != null && mounted) {
              _updateSettings(
                _settings.copyWith(
                  serverUrl: found.tunnelUrl,
                  controlToken:
                      found.controlToken.isNotEmpty ? found.controlToken : _settings.controlToken,
                ),
              );
              break;
            }
          }
          final String msg = 'Aguardando túnel Kaggle T4 x2 na nuvem (${kWatch.elapsed.inSeconds}s)...';
          if (mounted) {
            setState(() => _gpuStatusLabel = 'GPU KAGGLE: INICIANDO...');
          }
          onStatus?.call(msg);
          if (!mounted) return false;
          await Future<void>.delayed(const Duration(seconds: 5));
        }
      }
      if (!ChatbotApiClient.isConfiguredUrl(_settings.serverUrl)) {
        if (mounted) {
          _stopSessionTimers();
          setState(() {
            _gpuOnline = false;
            _wakingGpu = false;
            _gpuStatusLabel = 'GPU KAGGLE: DESLIGADA';
          });
        }
        return false;
      }
      final bool ok = await ChatbotApiClient.wakeServer(
        _settings.serverUrl,
        shouldContinue: () => mounted,
        failFastOnQueue: failFastOnQueue,
        onStatus: (String s) {
          if (mounted) {
            setState(() {
              if (_gpuSessionState != 'QUEUED') {
                _gpuStatusLabel = 'GPU KAGGLE: CONECTANDO...';
              }
              for (final ChatMessage m in _activeChat.messages) {
                if (m.isStreaming && !m.isUser && m.text.isEmpty && m.thinking.isEmpty) {
                  m.statusText = s;
                }
              }
            });
          }
          onStatus?.call(s);
        },
        onHealthy: (ChatbotHealthInfo info) {
          _healthInfo = info;
          _startSessionTimers(info.uptimeSeconds);
          if (mounted) {
            setState(() {
              _gpuOnline = true;
              _wakingGpu = false;
              _gpuSessionState = 'ACTIVE';
              _gpuStatusLabel = 'GPU KAGGLE: ATIVA';
            });
          }
        },
      );
      if (!ok && mounted) {
        _gpuClockTimer?.cancel();
        _gpuClockTimer = null;
        _passivePollTimer?.cancel();
        _passivePollTimer = null;
        _gpuSessionSeconds = 0;
        setState(() {
          _gpuOnline = false;
          _wakingGpu = false;
          _gpuStatusLabel = _labelForSessionState(_gpuSessionState);
        });
      }
      return ok;
    }();
    _activeWakeFuture = fut.whenComplete(() => _activeWakeFuture = null);
    return _activeWakeFuture!;
  }

  Future<void> _handleStopGpu() async {
    _chatSub?.cancel();
    _stopSpeaking();
    final GpuControlResult res = await ChatbotApiClient.stopRemoteGpu(
      _settings.serverUrl,
      controlToken: _settings.controlToken,
    );
    if (!mounted) return;
    if (res.ok) {
      _stopSessionTimers();
      setState(() {
        _gpuOnline = false;
        _wakingGpu = false;
        _isSending = false;
        _healthInfo = null;
        _gpuSessionState = '';
        _gpuStatusLabel = 'GPU KAGGLE: DESLIGADA';
      });
    }
    _showNotice(res.message);
  }

  Future<void> _handleStartGpu() async {
    if (_wakingGpu) return;
    if (!ChatbotApiClient.isConfiguredUrl(_settings.serverUrl) &&
        (_settings.kaggleUsername.trim().isEmpty || _settings.kaggleKey.trim().isEmpty)) {
      _showNotice('Configure a URL na nuvem (Render / VPS / trycloudflare) ou KAGGLE_KEY.');
      _showServerSettingsDialog();
      return;
    }
    setState(() {
      _wakingGpu = true;
      _gpuStatusLabel = 'GPU KAGGLE: CONECTANDO...';
    });
    final ChatbotGpuStatus? quick =
        await ChatbotApiClient.checkGpuStatus(_settings.serverUrl, passive: false);
    if (!mounted) return;
    if (quick != null && quick.active && quick.health != null) {
      _healthInfo = quick.health;
      _startSessionTimers(quick.health!.uptimeSeconds);
      setState(() {
        _gpuOnline = true;
        _wakingGpu = false;
        _gpuSessionState = 'ACTIVE';
        _gpuStatusLabel = 'GPU KAGGLE: ATIVA';
      });
      _showNotice('GPU Kaggle T4 x2 já está ativa e conectada!');
      return;
    }
    if (quick != null &&
        !quick.active &&
        (quick.sessionState == 'QUEUED' || quick.sessionState == 'RUNNING')) {
      setState(() {
        _gpuOnline = false;
        _wakingGpu = false;
        _gpuSessionState = quick.sessionState;
        _gpuStatusLabel = _labelForSessionState(quick.sessionState);
      });
      _startQueuePolling();
      _showNotice(
        quick.reason.isNotEmpty
            ? quick.reason
            : 'Sessão Kaggle já está em andamento (${quick.sessionState}). Aguarde liberar.',
      );
      return;
    }

    final GpuControlResult res = await ChatbotApiClient.startRemoteGpu(
      _settings.serverUrl,
      kaggleUsername: _settings.kaggleUsername,
      kaggleKey: _settings.kaggleKey,
      kernelSlug: _settings.kaggleKernelSlug,
      controlToken: _settings.controlToken,
    );
    if (!mounted) return;
    final String nextState = res.ok
        ? (res.sessionState.isNotEmpty ? res.sessionState : 'QUEUED')
        : res.sessionState;
    setState(() {
      _wakingGpu = false;
      _gpuSessionState = nextState;
      _gpuStatusLabel = _gpuOnline ? 'GPU KAGGLE: ATIVA' : _labelForSessionState(nextState);
    });
    _showNotice(res.message);
    if (res.ok || nextState == 'QUEUED' || nextState == 'RUNNING') {
      _startQueuePolling();
    } else if (res.needsManualTunnel) {
      _showServerSettingsDialog();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _nativeSpeechChannel.setMethodCallHandler(null);
    unawaited(_stopNativeSpeech(cancel: true));
    _chatSub?.cancel();
    _ttsSub?.cancel();
    _dictationTimer?.cancel();
    _gpuClockTimer?.cancel();
    _passivePollTimer?.cancel();
    _queuePollTimer?.cancel();
    _speakCompleteTimer?.cancel();
    _dictationMicSub?.cancel();
    unawaited(_disposeAudio());
    _controller.dispose();
    _drawerSearchCtrl.dispose();
    _chatScroll.removeListener(_onChatScrollChanged);
    _chatScroll.dispose();
    super.dispose();
  }

  Future<void> _stopNativeSpeech({bool cancel = false}) async {
    if (!_nativeSpeechActive && !cancel) return;
    _nativeSpeechActive = false;
    try {
      await _nativeSpeechChannel.invokeMethod<void>(cancel ? 'cancelListening' : 'stopListening');
    } catch (_) {}
  }

  Future<void> _disposeAudio() async {
    try {
      await _dictationRecorder.stop();
    } catch (_) {}
    try {
      await _dictationRecorder.dispose();
    } catch (_) {}
    await _ttsPlayer.dispose();
  }

  ChatConversation _createFreshConversation() {
    return ChatConversation(
      id: 'chat-${DateTime.now().microsecondsSinceEpoch}',
      title: 'Nova conversa',
      updatedAt: DateTime.now(),
      messages: <ChatMessage>[],
    );
  }

  Future<void> _loadPersistedState() async {
    final ChatbotSettings loadedSettings = await ChatbotSettings.load();
    final List<ChatConversation> loadedHistory = await ChatbotSettings.loadHistory();
    if (!mounted) return;
    setState(() {
      _settings = loadedSettings;
      _history = loadedHistory;
    });
  }

  void _updateSettings(ChatbotSettings next) {
    setState(() => _settings = next);
    unawaited(next.save());
  }

  void _saveActiveChatToHistory() {
    if (_activeChat.messages.isEmpty) return;
    _activeChat.updatedAt = DateTime.now();
    if (_activeChat.title == 'Nova conversa') {
      final ChatMessage firstUser = _activeChat.messages.firstWhere(
        (ChatMessage m) => m.isUser && m.text.trim().isNotEmpty,
        orElse: () => _activeChat.messages.first,
      );
      final String clean = firstUser.text.trim().replaceAll(RegExp(r'\s+'), ' ');
      if (clean.isNotEmpty) {
        _activeChat.title = clean.length > 44 ? '${clean.substring(0, 44)}...' : clean;
      }
    }
    _history.removeWhere((ChatConversation c) => c.id == _activeChat.id);
    _history.insert(0, _activeChat);
    unawaited(ChatbotSettings.saveHistory(_history));
  }

  void _startNewConversation() {
    _chatSub?.cancel();
    _stopSpeaking();
    setState(() {
      _isSending = false;
      _attachment = null;
      _controller.clear();
      _activeChat = _createFreshConversation();
    });
    if (_scaffoldKey.currentState?.isDrawerOpen == true) {
      Navigator.of(context).pop();
    }
  }

  void _openConversation(ChatConversation conv) {
    _chatSub?.cancel();
    _stopSpeaking();
    setState(() {
      _isSending = false;
      _attachment = null;
      _activeChat = conv;
    });
    if (_scaffoldKey.currentState?.isDrawerOpen == true) {
      Navigator.of(context).pop();
    }
  }

  void _deleteConversation(String id) {
    setState(() {
      _history.removeWhere((ChatConversation c) => c.id == id);
      if (_activeChat.id == id) {
        _activeChat = _createFreshConversation();
      }
    });
    unawaited(ChatbotSettings.saveHistory(_history));
  }

  Future<void> _pickImage(ImageSource source) async {
    try {
      final XFile? file = await _imagePicker.pickImage(
        source: source,
        maxWidth: 1600,
        imageQuality: 85,
      );
      if (file == null || !mounted) return;
      final Uint8List bytes = await file.readAsBytes();
      final String lower = file.name.toLowerCase();
      setState(() {
        _attachment = ChatAttachment(
          imageBytes: bytes,
          imageMime: lower.endsWith('.png') ? 'image/png' : 'image/jpeg',
          fileName: file.name,
        );
      });
    } catch (_) {
      _showNotice('Não foi possível acessar a imagem selecionada.');
    }
  }

  Future<void> _pickFile() async {
    try {
      final FilePickerResult? picked = await FilePicker.pickFiles(
        allowMultiple: false,
        withData: true,
      );
      if (picked == null || picked.files.isEmpty || !mounted) return;
      final PlatformFile pf = picked.files.first;
      Uint8List? bytes = pf.bytes;
      if (bytes == null && pf.path != null) {
        bytes = await File(pf.path!).readAsBytes();
      }
      if (bytes == null || !mounted) return;

      final String lower = pf.name.toLowerCase();
      if (lower.endsWith('.png') ||
          lower.endsWith('.jpg') ||
          lower.endsWith('.jpeg') ||
          lower.endsWith('.webp')) {
        setState(() {
          _attachment = ChatAttachment(
            imageBytes: bytes,
            imageMime: lower.endsWith('.png') ? 'image/png' : 'image/jpeg',
            fileName: pf.name,
          );
        });
        return;
      }

      if (lower.endsWith('.pdf')) {
        // Extrai blocos textuais legíveis de PDF simples sem bibliotecas pesadas, ou avisa se for escaneado.
        final String rawLatin = latin1.decode(bytes, allowInvalid: true);
        final Iterable<RegExpMatch> matches =
            RegExp(r'\(([^()\\]{3,160})\)').allMatches(rawLatin);
        final String extracted = matches
            .map((RegExpMatch m) => m.group(1) ?? '')
            .where((String s) => s.contains(RegExp(r'[A-Za-zÀ-ÿ0-9]')))
            .join(' ');
        if (extracted.trim().length < 40) {
          _showNotice('PDF em imagem/binário: tire um print ou envie um arquivo de texto (.txt/.md/.json).');
          return;
        }
        setState(() {
          _attachment = ChatAttachment(fileName: pf.name, fileText: extracted.trim());
        });
        return;
      }

      final String decoded = utf8.decode(bytes, allowMalformed: true);
      final String clipped = decoded.length > 500000 ? decoded.substring(0, 500000) : decoded;
      setState(() {
        _attachment = ChatAttachment(fileName: pf.name, fileText: clipped);
      });
    } catch (_) {
      _showNotice('Falha ao carregar o arquivo selecionado.');
    }
  }

  Future<bool> _tryStartNativeSpeech() async {
    _nativeSpeechActive = true;
    try {
      final bool? started = await _nativeSpeechChannel.invokeMethod<bool>('startListening');
      if (started == true && mounted) {
        return true;
      }
    } catch (_) {}
    _nativeSpeechActive = false;
    return false;
  }

  Future<void> _startDictation() async {
    if (_isDictating || _isSending) return;
    bool granted = false;
    try {
      granted = await _dictationRecorder.hasPermission();
    } catch (_) {
      granted = false;
    }
    if (!mounted) return;
    if (!granted) {
      _showNotice('Permita o acesso ao microfone nas configurações do Android para usar o ditado.');
      return;
    }

    _dictationPcm.clear();
    _dictationErrorShown = false;
    _nativeSpeechActive = false;
    setState(() {
      _isDictating = true;
      _dictationPreview = '';
      _dictationLevel = 0.0;
    });

    // No Instant Pool ($0 GPU) ou quando GPU está dormindo, usa o reconhecimento nativo PT-BR do celular imediatamente.
    if ((_isInstantPool || _settings.hasInstantPoolKey || !_gpuOnline) &&
        await _tryStartNativeSpeech()) {
      return;
    }

    if (!_gpuOnline) {
      unawaited(
        ChatbotApiClient.wakeServer(
          _settings.serverUrl,
          shouldContinue: () => mounted && _isDictating,
        ),
      );
    }

    try {
      final Stream<Uint8List> stream = await _dictationRecorder.startStream(
        const RecordConfig(
          encoder: AudioEncoder.pcm16bits,
          sampleRate: 16000,
          numChannels: 1,
          autoGain: true,
          echoCancel: true,
          noiseSuppress: true,
          androidConfig: AndroidRecordConfig(
            audioSource: AndroidAudioSource.mic,
            audioManagerMode: AudioManagerMode.modeNormal,
          ),
        ),
      );
      _dictationMicSub = stream.listen((Uint8List chunk) {
        if (!_isDictating || chunk.isEmpty) return;
        _dictationPcm.add(chunk);
        final double level = (measurePcmChunk(chunk).rms * 14.0).clamp(0.06, 1.0);
        if (mounted) {
          setState(() => _dictationLevel = level);
        }
      });

      _dictationTimer?.cancel();
      _dictationTimer = Timer.periodic(
        const Duration(milliseconds: 520),
        (_) => unawaited(_pollStreamingTranscript()),
      );
    } catch (err) {
      await _cancelDictation();
      _showNotice(ChatbotApiClient.explainError(err, serverUrl: _settings.serverUrl));
    }
  }

  Future<void> _pollStreamingTranscript() async {
    if (!_isDictating || _nativeSpeechActive || _asrInFlight || _dictationPcm.length < 6400) return;
    _asrInFlight = true;
    try {
      final Uint8List all = _dictationPcm.toBytes();
      const int maxWindowBytes = 12 * 32000;
      final Uint8List slice =
          all.length > maxWindowBytes ? all.sublist(all.length - maxWindowBytes) : all;
      final ({String text, String errorReason}) res = await ChatbotApiClient.transcribePcm16WithReason(
        serverUrl: _settings.serverUrl,
        pcmBytes: slice,
        streaming: true,
        apiProvider: _settings.llmProvider,
        apiKey: _settings.llmApiKey,
        apiBase: _settings.llmApiBase,
        apiModel: _settings.llmModel,
      );
      if (!mounted || !_isDictating) return;
      if (res.text.isNotEmpty) {
        setState(() => _dictationPreview = res.text);
        return;
      }
      if (res.errorReason.isNotEmpty) {
        _dictationTimer?.cancel();
        await _dictationMicSub?.cancel();
        _dictationMicSub = null;
        try {
          await _dictationRecorder.stop();
        } catch (_) {}
        if (await _tryStartNativeSpeech()) {
          return;
        }
        if (!_dictationErrorShown && mounted) {
          _dictationErrorShown = true;
          _showNotice('Transcrição indisponível. Motivo: ${res.errorReason}');
        }
      }
    } finally {
      _asrInFlight = false;
    }
  }

  Future<void> _cancelDictation() async {
    _dictationTimer?.cancel();
    await _dictationMicSub?.cancel();
    _dictationMicSub = null;
    await _stopNativeSpeech(cancel: true);
    try {
      await _dictationRecorder.stop();
    } catch (_) {}
    _dictationPcm.clear();
    if (mounted) {
      setState(() {
        _isDictating = false;
        _dictationPreview = '';
        _dictationLevel = 0.0;
      });
    }
  }

  Future<void> _confirmDictation() async {
    if (!_isDictating) return;
    _dictationTimer?.cancel();
    await _dictationMicSub?.cancel();
    _dictationMicSub = null;
    final bool wasNative = _nativeSpeechActive;
    await _stopNativeSpeech(cancel: false);
    if (wasNative && _dictationPreview.trim().isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 220));
    }
    try {
      await _dictationRecorder.stop();
    } catch (_) {}

    final Uint8List captured = _dictationPcm.takeBytes();
    final String fallbackPreview = _dictationPreview.trim();
    if (mounted) {
      setState(() {
        _isDictating = false;
        _dictationLevel = 0.0;
      });
      if (fallbackPreview.isNotEmpty) {
        _insertDictatedText(fallbackPreview);
      }
    }

    if (!wasNative && captured.length >= 6400) {
      final ({String text, String errorReason}) refined = await ChatbotApiClient.transcribePcm16WithReason(
        serverUrl: _settings.serverUrl,
        pcmBytes: captured,
        streaming: false,
        apiProvider: _settings.llmProvider,
        apiKey: _settings.llmApiKey,
        apiBase: _settings.llmApiBase,
        apiModel: _settings.llmModel,
      );
      if (mounted && refined.text.trim().isNotEmpty && refined.text.trim() != fallbackPreview) {
        // Substitui o preview parcial pela transcrição final refinada se já estiver no campo.
        if (fallbackPreview.isNotEmpty && _controller.text.endsWith(fallbackPreview)) {
          final String prefix = _controller.text
              .substring(0, _controller.text.length - fallbackPreview.length);
          _controller.text = '$prefix${refined.text.trim()}';
          _controller.selection = TextSelection.collapsed(offset: _controller.text.length);
        } else if (fallbackPreview.isEmpty) {
          _insertDictatedText(refined.text.trim());
        }
      } else if (mounted && fallbackPreview.isEmpty && refined.errorReason.isNotEmpty) {
        _showNotice('Não foi possível transcrever. Motivo: ${refined.errorReason}');
      }
    }
    if (mounted) {
      setState(() => _dictationPreview = '');
    }
  }

  void _insertDictatedText(String text) {
    final String existing = _controller.text.trimRight();
    _controller.text = existing.isEmpty ? text : '$existing $text';
    _controller.selection = TextSelection.collapsed(offset: _controller.text.length);
    if (text.trim().isNotEmpty && _settings.autoSpeakVoiceReplies) {
      _nextPromptFromVoice = true;
    }
  }

  Future<void> _sendMessage([String? presetPrompt]) async {
    if (_isSending) return;
    final String rawText = (presetPrompt ?? _controller.text).trim();
    final ChatAttachment? currentAtt = _attachment;
    if (rawText.isEmpty && (currentAtt == null || currentAtt.isEmpty)) return;

    final String effectivePrompt =
        rawText.isNotEmpty ? rawText : 'Analise este conteúdo e explique de forma direta.';
    final bool autoSpeakTurn =
        presetPrompt == null && _nextPromptFromVoice && _settings.autoSpeakVoiceReplies;
    _nextPromptFromVoice = false;

    _stopSpeaking();
    final List<Map<String, String>> historyPayload = _activeChat.messages
        .where(
          (ChatMessage m) =>
              !m.isStreaming &&
              m.text.trim().isNotEmpty &&
              !m.text.startsWith('Não foi possível completar') &&
              !m.text.startsWith('Falha na resposta ('),
        )
        .map(
          (ChatMessage m) => <String, String>{
            'role': m.isUser ? 'user' : 'assistant',
            'content': m.text,
          },
        )
        .toList();
    historyPayload.add(<String, String>{'role': 'user', 'content': effectivePrompt});

    final ChatMessage userMsg = ChatMessage(
      id: 'u-${DateTime.now().microsecondsSinceEpoch}',
      isUser: true,
      text: effectivePrompt,
      imageBytes: currentAtt?.imageBytes,
      fileName: currentAtt?.fileName,
    );
    final ChatMessage assistantMsg = ChatMessage(
      id: 'a-${DateTime.now().microsecondsSinceEpoch}',
      isUser: false,
      text: '',
      statusText: (_isInstantPool || _settings.hasInstantPoolKey)
          ? 'Respondendo via ${_poolLabel.isNotEmpty ? _poolLabel : 'Pool <1s'}...'
          : (_gpuOnline
              ? (_isModalProvider ? 'Gerando na Modal L40S...' : 'Conectando ao Gemma 4 31B Heretic...')
              : 'Acordando Gemma 4 31B Heretic na GPU...'),
      isStreaming: true,
      kcId: _settings.studyTrack == StudyTrack.general ? null : _activeKcId,
    );

    setState(() {
      _isSending = true;
      if (presetPrompt == null) {
        _controller.clear();
      }
      _attachment = null;
      _activeChat.messages.add(userMsg);
      _activeChat.messages.add(assistantMsg);
    });
    _scrollToBottom();

    // Verifica a GPU Kaggle via /gpu/status / /health antes de abrir o streaming SSE.
    final bool serverReady = await _ensureServerAwake(
      failFastOnQueue: true,
      onStatus: (String s) {
        if (mounted) {
          setState(() => assistantMsg.statusText = s);
        }
      },
    );
    if (!mounted) return;
    if (!serverReady) {
      final bool missingUrl = !ChatbotApiClient.isConfiguredUrl(_settings.serverUrl);
      final String proxyReason =
          missingUrl ? '' : await ChatbotApiClient.fetchProxyReason(_settings.serverUrl);
      if (!mounted) return;
      setState(() {
        assistantMsg.isStreaming = false;
        assistantMsg.statusText = '';
        assistantMsg.text = missingUrl
            ? 'Nenhum servidor na nuvem configurado. Motivo: informe a URL do Render, VPS ou túnel Cloudflare em "Configurar Nuvem" (nunca localhost).'
            : (proxyReason.isNotEmpty
                ? 'Servidor na nuvem ativo (${_settings.serverUrl}), mas a GPU não respondeu.\nMotivo: $proxyReason'
                : 'O servidor na nuvem não respondeu (${_settings.serverUrl}). Motivo: Render pode estar acordando (~50s), URL incorreta ou GPU Kaggle desligada.');
        _isSending = false;
      });
      _saveActiveChatToHistory();
      if (missingUrl) _showServerSettingsDialog();
      return;
    }

    final bool thinkingEnabled =
        _settings.mode == ChatMode.thinking || currentAtt?.imageBytes != null;
    final Stopwatch watch = Stopwatch()..start();
    bool lockedThinkingTime = false;
    if (autoSpeakTurn) {
      _startAutoSpeakFor(assistantMsg.id);
    }

    final Stream<ChatStreamEvent> stream = ChatbotApiClient.streamChat(
      serverUrl: _settings.serverUrl,
      messages: historyPayload,
      thinking: thinkingEnabled,
      imageBytes: currentAtt?.imageBytes,
      imageMime: currentAtt?.imageMime ?? 'image/jpeg',
      fileName: currentAtt?.fileName,
      fileText: currentAtt?.fileText,
      track: _settings.studyTrack.apiValue,
      kcId: _activeKcId,
      useChandraOcr: _settings.useChandraOcr && currentAtt?.imageBytes != null && !_isInstantPool && !_settings.hasInstantPoolKey,
      saveToR2: _settings.saveMediaToR2 && currentAtt?.imageBytes != null,
      apiProvider: _settings.llmProvider,
      apiKey: _settings.llmApiKey,
      apiBase: _settings.llmApiBase,
      apiModel: _settings.llmModel,
      ensureWarm: false,
      onStatus: (String s) {
        if (mounted) {
          setState(() => assistantMsg.statusText = s);
        }
      },
    );

    _chatSub = stream.listen(
      (ChatStreamEvent evt) {
        if (!mounted) return;
        setState(() {
          _gpuOnline = true;
          if (evt.type == 'ocr') {
            assistantMsg.ocrText = evt.delta;
            assistantMsg.ocrEngine = evt.ocrEngine;
          } else if (evt.type == 'highlights' && evt.highlights.isNotEmpty) {
            assistantMsg.highlights = evt.highlights;
            if (userMsg.imageBytes != null) {
              userMsg.highlights = evt.highlights;
            }
          } else if (evt.type == 'thinking') {
            assistantMsg.statusText = '';
            assistantMsg.thinking += evt.delta;
            assistantMsg.thinkingMs = watch.elapsedMilliseconds;
          } else if (evt.type == 'content') {
            assistantMsg.statusText = '';
            if (!lockedThinkingTime && assistantMsg.thinking.isNotEmpty) {
              assistantMsg.thinkingMs = watch.elapsedMilliseconds;
              lockedThinkingTime = true;
            }
            assistantMsg.text += evt.delta;
            if (autoSpeakTurn && _autoSpeakActive) {
              _enqueueAutoSpeakDelta(evt.delta);
            }
          }
        });
        _scrollToBottom();
      },
      onError: (Object err) {
        if (!mounted) return;
        if (autoSpeakTurn) _stopSpeaking();
        setState(() {
          _gpuOnline = false;
          assistantMsg.isStreaming = false;
          assistantMsg.statusText = '';
          if (assistantMsg.text.trim().isEmpty) {
            assistantMsg.text = ChatbotApiClient.explainError(err, serverUrl: _settings.serverUrl);
          }
          _isSending = false;
        });
        _saveActiveChatToHistory();
      },
      onDone: () {
        if (!mounted) return;
        if (autoSpeakTurn && _autoSpeakActive) {
          _finishAutoSpeakStream();
        }
        setState(() {
          assistantMsg.isStreaming = false;
          assistantMsg.statusText = '';
          _isSending = false;
        });
        _saveActiveChatToHistory();
      },
    );
  }

  void _startAutoSpeakFor(String messageId) {
    _speakCompleteTimer?.cancel();
    _speakCompleteTimer = null;
    _autoSpeakActive = true;
    _autoSpeakDraining = false;
    _autoSpeakStreamEnded = false;
    _autoSpeakBuf = '';
    _autoSpeakQueue.clear();
    _ttsPlayer.warmUp();
    if (mounted) {
      setState(() => _speakingMessageId = messageId);
    }
  }

  void _scheduleSpeakCompletionCleanup(String messageId) {
    _speakCompleteTimer?.cancel();
    final Duration wait = _ttsPlayer.remainingPlayback;
    if (wait <= Duration.zero) {
      if (mounted && _speakingMessageId == messageId) {
        setState(() => _speakingMessageId = null);
      }
      return;
    }
    _speakCompleteTimer = Timer(wait, () {
      if (mounted && _speakingMessageId == messageId && !_autoSpeakActive) {
        setState(() => _speakingMessageId = null);
      }
    });
  }

  void _enqueueAutoSpeakDelta(String delta) {
    if (!_autoSpeakActive || delta.isEmpty) return;
    _autoSpeakBuf += delta;
    final RegExp splitter = RegExp(r'([.!?;:\n]+)\s*');
    while (true) {
      int chosenCut = -1;
      for (final RegExpMatch m in splitter.allMatches(_autoSpeakBuf)) {
        final String candidate = _autoSpeakBuf.substring(0, m.end).trim();
        if (candidate.length >= 24 || m.group(1)!.contains('\n')) {
          chosenCut = m.end;
          break;
        }
      }
      if (chosenCut < 0) break;
      final String candidate = _autoSpeakBuf.substring(0, chosenCut).trim();
      if (candidate.isNotEmpty) {
        _autoSpeakQueue.add(candidate);
      }
      _autoSpeakBuf = _autoSpeakBuf.substring(chosenCut);
    }
    if (_autoSpeakQueue.isNotEmpty && !_autoSpeakDraining) {
      unawaited(_drainAutoSpeakQueue());
    }
  }

  void _finishAutoSpeakStream() {
    _autoSpeakStreamEnded = true;
    final String tail = _autoSpeakBuf.trim();
    _autoSpeakBuf = '';
    if (tail.isNotEmpty) {
      _autoSpeakQueue.add(tail);
    }
    if (!_autoSpeakDraining) {
      unawaited(_drainAutoSpeakQueue());
    }
  }

  Future<void> _drainAutoSpeakQueue() async {
    if (_autoSpeakDraining) return;
    _autoSpeakDraining = true;
    try {
      while (_autoSpeakActive && _autoSpeakQueue.isNotEmpty && mounted) {
        final String clause = _autoSpeakQueue.removeAt(0);
        final Completer<void> done = Completer<void>();
        _ttsSub = ChatbotApiClient.streamSpeech(
          serverUrl: _settings.serverUrl,
          text: clause,
          voice: _settings.voice,
          apiProvider: _settings.llmProvider,
          apiKey: _settings.llmApiKey,
          apiBase: _settings.llmApiBase,
          apiModel: _settings.llmModel,
          preferCpuTts: _isInstantPool || _settings.hasInstantPoolKey,
        ).listen(
          (Uint8List pcm) {
            if (_autoSpeakActive) _ttsPlayer.add(pcm);
          },
          onError: (_) {
            if (!done.isCompleted) done.complete();
          },
          onDone: () {
            if (!done.isCompleted) done.complete();
          },
          cancelOnError: true,
        );
        await done.future;
        _ttsSub = null;
      }
      if (_autoSpeakActive && _autoSpeakStreamEnded && _autoSpeakQueue.isEmpty) {
        _ttsPlayer.endTurn();
        _autoSpeakActive = false;
        final String? activeId = _speakingMessageId;
        if (activeId != null) {
          _scheduleSpeakCompletionCleanup(activeId);
        }
      }
    } finally {
      _autoSpeakDraining = false;
    }
  }

  void _stopSpeaking() {
    _speakCompleteTimer?.cancel();
    _speakCompleteTimer = null;
    _autoSpeakActive = false;
    _autoSpeakStreamEnded = true;
    _autoSpeakBuf = '';
    _autoSpeakQueue.clear();
    _ttsSub?.cancel();
    _ttsSub = null;
    _ttsPlayer.flushImmediate();
    if (mounted && _speakingMessageId != null) {
      setState(() => _speakingMessageId = null);
    }
  }

  void _toggleSpeakMessage(ChatMessage msg) {
    if (_speakingMessageId == msg.id) {
      _stopSpeaking();
      return;
    }
    _stopSpeaking();
    _ttsPlayer.warmUp();
    setState(() => _speakingMessageId = msg.id);

    _ttsSub = ChatbotApiClient.streamSpeech(
      serverUrl: _settings.serverUrl,
      text: msg.text,
      voice: _settings.voice,
      apiProvider: _settings.llmProvider,
      apiKey: _settings.llmApiKey,
      apiBase: _settings.llmApiBase,
      apiModel: _settings.llmModel,
      preferCpuTts: _isInstantPool || _settings.hasInstantPoolKey,
    ).listen(
      (Uint8List pcm) => _ttsPlayer.add(pcm),
      onError: (Object err) {
        if (mounted) {
          setState(() => _speakingMessageId = null);
          _showNotice(ChatbotApiClient.explainError(err, serverUrl: _settings.serverUrl));
        }
      },
      onDone: () {
        _ttsPlayer.endTurn();
        _scheduleSpeakCompletionCleanup(msg.id);
      },
    );
  }

  Future<void> _openLiveVoice({bool startWithCamera = false}) async {
    _stopSpeaking();
    await Navigator.of(context).push<List<ChatMessage>>(
      CupertinoPageRoute<List<ChatMessage>>(
        builder: (BuildContext ctx) => ChatbotLiveScreen(
          settings: _settings,
          onSettingsChanged: _updateSettings,
          initialMessages: _activeChat.messages,
          startWithCamera: startWithCamera,
          activeKcId: _activeKcId,
          activeKcTitle: _activeKcTitle,
          onMessagesSynced: (List<ChatMessage> synced) {
            if (!mounted) return;
            setState(() {
              _activeChat.messages
                ..clear()
                ..addAll(synced);
            });
            _saveActiveChatToHistory();
          },
        ),
      ),
    );
    _saveActiveChatToHistory();
  }

  void _openFsrsSheet() {
    if (_scaffoldKey.currentState?.isDrawerOpen == true) {
      Navigator.of(context).pop();
    }
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (BuildContext ctx) => FsrsStudySheet(
        serverUrl: _settings.serverUrl,
        initialTrack: _settings.studyTrack,
        onTrackChanged: (StudyTrack next) {
          _updateSettings(_settings.copyWith(studyTrack: next));
          if (next == StudyTrack.general && mounted) {
            setState(() {
              _activeKcId = null;
              _activeKcTitle = null;
            });
          }
        },
        onStudyKc: (FsrsKcItem kc) {
          setState(() {
            _activeKcId = kc.kcId;
            _activeKcTitle = kc.title;
          });
          unawaited(
            _sendMessage(
              'Me ensine "${kc.title}" (${kc.area}) pelos primeiros princípios usando o método Feynman e faça uma pergunta rápida de recuperação ativa antes de avançar.',
            ),
          );
        },
        onOpenLiveCamera: (FsrsKcItem? kc) {
          if (kc != null) {
            setState(() {
              _activeKcId = kc.kcId;
              _activeKcTitle = kc.title;
            });
          }
          unawaited(_openLiveVoice(startWithCamera: true));
        },
      ),
    );
  }

  Future<void> _rateMessageFsrs(ChatMessage msg, int rating) async {
    final String? kid = msg.kcId;
    if (kid == null || kid.isEmpty) return;
    setState(() => msg.ratedValue = rating);
    final ({bool ok, String intervalDisplay, String? weakPrereqTitle, String message}) res =
        await ChatbotApiClient.submitFsrsReview(
      _settings.serverUrl,
      kcId: kid,
      rating: rating,
      source: 'chat',
    );
    if (!mounted) return;
    if (res.ok) {
      _showNotice(
        res.weakPrereqTitle != null
            ? 'FSRS-7: próxima em ${res.intervalDisplay} · Base fraca: ${res.weakPrereqTitle}'
            : 'FSRS-7: próxima revisão em ${res.intervalDisplay}',
      );
      _saveActiveChatToHistory();
    } else {
      _showNotice(res.message);
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_chatScroll.hasClients) {
        _chatScroll.animateTo(
          _chatScroll.position.maxScrollExtent,
          duration: ChatbotMotion.layoutDuration,
          curve: ChatbotMotion.smooth,
        );
      }
    });
  }

  void _showNotice(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          elevation: 12,
          margin: const EdgeInsets.fromLTRB(16, 0, 16, 128),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          shape: higSquircle(
            18,
            side: const BorderSide(color: ChatbotColors.specular, width: 0.6),
          ),
          duration: const Duration(seconds: 2),
          content: Text(
            text,
            style: ChatbotType.subhead.copyWith(color: ChatbotColors.label),
          ),
          backgroundColor: ChatbotColors.surfaceTertiary,
        ),
      );
  }

  void _showServerSettingsDialog() {
    showDialog<void>(
      context: context,
      builder: (BuildContext ctx) => _CloudSettingsDialog(
        settings: _settings,
        gpuOnline: _gpuOnline,
        wakingGpu: _wakingGpu,
        isModalProvider: _isModalProvider,
        isInstantPool: _isInstantPool,
        poolLabel: _poolLabel,
        gpuWarm: _gpuSessionState == 'ACTIVE',
        savingsPct: _gpuSavingsPct,
        sessionClock: _formatSessionClock(_gpuSessionSeconds),
        onConnect: (ChatbotSettings updated) {
          _stopSessionTimers();
          _gpuOnline = false;
          _healthInfo = null;
          _updateSettings(updated);
          if (updated.llmProvider.isNotEmpty) {
            unawaited(
              ChatbotApiClient.syncPoolConfig(
                serverUrl: updated.serverUrl,
                llmProvider: updated.llmProvider,
                llmApiKey: updated.llmApiKey,
                llmApiBase: updated.llmApiBase,
                llmModel: updated.llmModel,
              ),
            );
          }
          unawaited(_ensureServerAwake(force: true));
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool hasMessages = _activeChat.messages.isNotEmpty;

    return Scaffold(
      key: _scaffoldKey,
      backgroundColor: ChatbotColors.background,
      drawer: _buildDrawer(),
      body: SafeArea(
        child: Column(
          children: <Widget>[
            // Barra superior Apple HIG: [=] à esquerda, pill central sem truncamento, Voz ao Vivo à direita
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
              child: Row(
                children: <Widget>[
                  _TopCircleButton(
                    tooltip: 'Menu e histórico',
                    onTap: () => _scaffoldKey.currentState?.openDrawer(),
                    child: const _TwoBarMenuGlyph(),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Center(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: _ModelStatusPill(
                          label: hasMessages
                              ? _activeChat.title
                              : (_gpuOnline
                                  ? (_isInstantPool
                                      ? '${_poolLabel.isNotEmpty ? _poolLabel.toUpperCase() : 'POOL <1s'} • \$0 parado'
                                      : (_isModalProvider
                                          ? (_gpuSessionState == 'ACTIVE'
                                              ? 'MODAL L40S: ATIVA • ${_formatSessionClock(_gpuSessionSeconds)}'
                                              : 'MODAL ECO: STANDBY (${_gpuSavingsPct.round()}% eco)')
                                          : 'GPU KAGGLE: ATIVA • ${_formatSessionClock(_gpuSessionSeconds)}'))
                                  : _gpuStatusLabel),
                          online: _gpuOnline,
                          waking: _wakingGpu || _gpuSessionState == 'RUNNING',
                          queued: !_gpuOnline && !_wakingGpu && _gpuSessionState == 'QUEUED',
                          onTap: _showServerSettingsDialog,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (hasMessages)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: _TopCircleButton(
                        tooltip: 'Nova conversa',
                        onTap: _startNewConversation,
                        child: const Icon(Icons.edit_square, size: 18, color: ChatbotColors.label),
                      ),
                    ),
                  _TopCircleButton(
                    tooltip: 'Conversar em tempo real',
                    onTap: _openLiveVoice,
                    child: const Icon(Icons.graphic_eq_rounded, size: 21, color: ChatbotColors.label),
                  ),
                ],
              ),
            ),

            // Faixa de controle discreta e centralizada (Liquid Glass contido, 44pt de toque)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 4),
              child: Center(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  physics: ChatbotMotion.scrollPhysics,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      _KagglePowerButton(
                        online: _gpuOnline,
                        waking: _wakingGpu,
                        sessionState: _gpuSessionState,
                        sessionClock: _formatSessionClock(_gpuSessionSeconds),
                        onTap: () => unawaited(_gpuOnline ? _handleStopGpu() : _handleStartGpu()),
                      ),
                      const SizedBox(width: 8),
                      _KaggleTunnelButton(
                        hasCustomUrl: ChatbotApiClient.isConfiguredUrl(_settings.serverUrl) &&
                            !_settings.serverUrl.contains('localhost'),
                        onTap: _showServerSettingsDialog,
                      ),
                      const SizedBox(width: 8),
                      _FsrsPillButton(
                        track: _settings.studyTrack,
                        onTap: _openFsrsSheet,
                      ),
                    ],
                  ),
                ),
              ),
            ),

            // Área principal: estado vazio limpo OU conversa ativa com botão flutuante ↓ e Pause || de voz (Gemini-style)
            Expanded(
              child: Stack(
                children: <Widget>[
                  Positioned.fill(
                    child: hasMessages ? _buildMessageList() : _buildGrokEmptyState(),
                  ),
                  if (_speakingMessageId != null)
                    Positioned(
                      right: 16,
                      top: 8,
                      child: Tooltip(
                        message: 'Pausar resposta em voz',
                        child: SpringPressable(
                          key: const ValueKey<String>('floating-voice-pause-btn'),
                          onTap: _stopSpeaking,
                          semanticLabel: 'Pausar voz',
                          hapticStyle: HigHaptic.medium,
                          child: Container(
                            width: kMinTouchTarget,
                            height: kMinTouchTarget,
                            decoration: BoxDecoration(
                              color: ChatbotColors.systemBlue,
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: Colors.white.withAlpha(65),
                                width: 0.7,
                              ),
                              boxShadow: <BoxShadow>[
                                BoxShadow(
                                  color: ChatbotColors.systemBlue.withAlpha(110),
                                  blurRadius: 18,
                                  offset: const Offset(0, 6),
                                ),
                              ],
                            ),
                            child: const Icon(
                              Icons.pause_rounded,
                              size: 22,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (hasMessages)
                    Positioned(
                      right: 16,
                      bottom: 10,
                      child: IgnorePointer(
                        ignoring: !_showScrollToBottom,
                        child: AnimatedOpacity(
                          opacity: _showScrollToBottom ? 1.0 : 0.0,
                          duration: ChatbotMotion.microDuration,
                          curve: ChatbotMotion.smooth,
                          child: AnimatedScale(
                            scale: _showScrollToBottom ? 1.0 : 0.84,
                            duration: ChatbotMotion.microDuration,
                            curve: ChatbotMotion.smooth,
                            child: Tooltip(
                              message: 'Ir para o final',
                              child: SpringPressable(
                                onTap: _scrollToBottom,
                                semanticLabel: 'Ir para o final',
                                child: Container(
                                  width: 38,
                                  height: 38,
                                  decoration: BoxDecoration(
                                    color: ChatbotColors.surfaceTertiary,
                                    shape: BoxShape.circle,
                                    border: Border.all(color: ChatbotColors.specular, width: 0.6),
                                    boxShadow: <BoxShadow>[
                                      BoxShadow(
                                        color: Colors.black.withAlpha(110),
                                        blurRadius: 12,
                                        offset: const Offset(0, 4),
                                      ),
                                    ],
                                  ),
                                  child: const Icon(
                                    Icons.arrow_downward_rounded,
                                    size: 18,
                                    color: ChatbotColors.label,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),

            if (_nextPromptFromVoice && _controller.text.trim().isNotEmpty && !_isDictating)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: SpringPressable(
                    key: const ValueKey<String>('voice-modality-pill'),
                    onTap: () => setState(() => _nextPromptFromVoice = false),
                    semanticLabel: 'Desativar resposta falada neste envio',
                    hapticStyle: HigHaptic.selection,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
                      decoration: BoxDecoration(
                        color: ChatbotColors.systemBlue.withAlpha(28),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: ChatbotColors.systemBlue.withAlpha(115),
                          width: 0.6,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          const Icon(
                            Icons.volume_up_rounded,
                            size: 14,
                            color: ChatbotColors.systemBlue,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            'Resposta falada ativa',
                            style: ChatbotType.caption.copyWith(
                              color: ChatbotColors.systemBlue,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(width: 5),
                          const Icon(
                            Icons.close_rounded,
                            size: 13,
                            color: ChatbotColors.systemBlue,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),

            // Compositor inferior fluido
            GrokComposer(
              controller: _controller,
              mode: _settings.mode,
              attachment: _attachment ?? const ChatAttachment(),
              isBusy: _isSending,
              isDictating: _isDictating,
              dictationPreview: _dictationPreview,
              dictationLevel: _dictationLevel,
              onModeChanged: (ChatMode mode) {
                _updateSettings(_settings.copyWith(mode: mode));
              },
              onClearAttachment: () => setState(() => _attachment = null),
              onPickCamera: () => unawaited(_pickImage(ImageSource.camera)),
              onPickGallery: () => unawaited(_pickImage(ImageSource.gallery)),
              onPickFile: () => unawaited(_pickFile()),
              onStartDictation: () => unawaited(_startDictation()),
              onCancelDictation: () => unawaited(_cancelDictation()),
              onConfirmDictation: () => unawaited(_confirmDictation()),
              onSend: () => unawaited(_sendMessage()),
              onOpenLiveVoice: _openLiveVoice,
              onStopGeneration: _stopGeneration,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGrokEmptyState() {
    final double textScale = MediaQuery.textScalerOf(context).scale(16.0) / 16.0;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final bool useGrid = constraints.maxWidth >= 340 && textScale <= 1.35;
        final List<Widget> actions = <Widget>[
          _ActionChipPill(
            icon: Icons.auto_awesome_rounded,
            label: 'Explorar uma ideia',
            subtitle: 'Direto ao ponto',
            accentColor: ChatbotColors.systemBlue,
            stacked: useGrid,
            onTap: () => unawaited(
              _sendMessage('Apresente suas capacidades com objetividade total.'),
            ),
          ),
          _ActionChipPill(
            icon: Icons.psychology_outlined,
            label: 'Pensar passo a passo',
            subtitle: 'Raciocínio profundo',
            accentColor: ChatbotColors.thinkingAccent,
            stacked: useGrid,
            onTap: () {
              _updateSettings(_settings.copyWith(mode: ChatMode.thinking));
              _controller.text = 'Pense passo a passo e me explique: ';
              _controller.selection =
                  TextSelection.collapsed(offset: _controller.text.length);
            },
          ),
          _ActionChipPill(
            icon: Icons.image_outlined,
            label: 'Analisar uma foto',
            subtitle: 'Imagem ou arquivo',
            stacked: useGrid,
            onTap: () => unawaited(_pickImage(ImageSource.gallery)),
          ),
          _ActionChipPill(
            icon: Icons.videocam_outlined,
            label: 'Câmera no caderno',
            subtitle: 'Chandra OCR 2 + voz',
            accentColor: ChatbotColors.activeGreen,
            stacked: useGrid,
            onTap: () => unawaited(_openLiveVoice(startWithCamera: true)),
          ),
        ];

        return SingleChildScrollView(
          physics: ChatbotMotion.scrollPhysics,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Padding(
                  padding: EdgeInsets.only(
                    top: (constraints.maxHeight * 0.14).clamp(18.0, 96.0),
                    bottom: 20,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      const ChatbotEmblem(size: 76, luminous: true),
                      const SizedBox(height: 18),
                      Text(
                        'Como posso ajudar?',
                        textAlign: TextAlign.center,
                        style: ChatbotType.largeTitle,
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: useGrid
                      ? Column(
                          children: <Widget>[
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Expanded(child: actions[0]),
                                const SizedBox(width: 10),
                                Expanded(child: actions[1]),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Expanded(child: actions[2]),
                                const SizedBox(width: 10),
                                Expanded(child: actions[3]),
                              ],
                            ),
                          ],
                        )
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            for (int i = 0; i < actions.length; i++) ...<Widget>[
                              if (i > 0) const SizedBox(height: 8),
                              actions[i],
                            ],
                          ],
                        ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildMessageList() {
    return ListView.builder(
      controller: _chatScroll,
      physics: ChatbotMotion.scrollPhysics,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      itemCount: _activeChat.messages.length,
      itemBuilder: (BuildContext context, int index) {
        final ChatMessage msg = _activeChat.messages[index];
        final bool isLastAssistant = !msg.isUser && index == _activeChat.messages.length - 1;
        return ChatMessageBubble(
          message: msg,
          isSpeakingThis: _speakingMessageId == msg.id,
          onSpeakTap: msg.isUser ? null : () => _toggleSpeakMessage(msg),
          onRegenerateTap:
              (isLastAssistant && !msg.isStreaming && !_isSending)
                  ? () => _regenerateAssistantAt(index)
                  : null,
          onRateFsrs: (!msg.isUser && !msg.isStreaming && msg.kcId != null)
              ? (int r) => unawaited(_rateMessageFsrs(msg, r))
              : null,
        );
      },
    );
  }

  Widget _buildDrawer() {
    final bool isClara = _settings.voice != 'male';
    final String qLower = _drawerQuery.toLowerCase();
    final List<ChatConversation> filtered = qLower.isEmpty
        ? _history
        : _history
            .where((ChatConversation c) => c.title.toLowerCase().contains(qLower))
            .toList();

    return Drawer(
      backgroundColor: ChatbotColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.horizontal(right: Radius.circular(24)),
        side: BorderSide(color: ChatbotColors.hairline, width: 0.5),
      ),
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  const ChatbotEmblem(size: 32, luminous: true),
                  const SizedBox(width: 10),
                  const Expanded(child: Text('Chatbot', style: ChatbotType.display)),
                  Tooltip(
                    message: 'Configurações do servidor',
                    child: SpringPressable(
                      onTap: _showServerSettingsDialog,
                      semanticLabel: 'Configurações do servidor',
                      child: Container(
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(
                          color: ChatbotColors.surfaceElevated,
                          shape: BoxShape.circle,
                          border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                        ),
                        child: const Icon(
                          Icons.tune_rounded,
                          size: 19,
                          color: ChatbotColors.secondary,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              SpringPressable(
                onTap: _startNewConversation,
                expandWidth: true,
                hapticStyle: HigHaptic.light,
                child: Container(
                  height: 46,
                  decoration: BoxDecoration(
                    color: ChatbotColors.pillWhite,
                    borderRadius: BorderRadius.circular(23),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: <Widget>[
                      const Icon(Icons.add_rounded, size: 20, color: ChatbotColors.pillInk),
                      const SizedBox(width: 7),
                      Text(
                        'Nova conversa',
                        style: ChatbotType.subhead.copyWith(
                          color: ChatbotColors.pillInk,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Container(
                decoration: BoxDecoration(
                  color: ChatbotColors.surfaceElevated,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                ),
                child: TextField(
                  controller: _drawerSearchCtrl,
                  style: ChatbotType.subhead.copyWith(fontWeight: FontWeight.w400),
                  decoration: InputDecoration(
                    isDense: true,
                    border: InputBorder.none,
                    hintText: 'Buscar conversas',
                    hintStyle: ChatbotType.footnote,
                    prefixIcon: const Icon(
                      Icons.search_rounded,
                      size: 18,
                      color: ChatbotColors.secondary,
                    ),
                    prefixIconConstraints: const BoxConstraints(minWidth: 38, minHeight: 38),
                    suffixIcon: _drawerQuery.isEmpty
                        ? null
                        : IconButton(
                            tooltip: 'Limpar busca',
                            onPressed: () => _drawerSearchCtrl.clear(),
                            icon: const Icon(
                              Icons.cancel_rounded,
                              size: 17,
                              color: ChatbotColors.tertiary,
                            ),
                          ),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              const Text('TUTOR FSRS-7 (MEMÓRIA)', style: ChatbotType.sectionHeader),
              const SizedBox(height: 8),
              SpringPressable(
                onTap: _openFsrsSheet,
                expandWidth: true,
                pressedScale: 0.97,
                hapticStyle: HigHaptic.light,
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
                  decoration: ShapeDecoration(
                    color: ChatbotColors.surfaceElevated,
                    shape: higSquircle(
                      14,
                      side: BorderSide(
                        color: _settings.studyTrack == StudyTrack.general
                            ? ChatbotColors.hairline
                            : ChatbotColors.systemBlue.withAlpha(110),
                        width: 0.6,
                      ),
                    ),
                  ),
                  child: Row(
                    children: <Widget>[
                      const Icon(Icons.hub_outlined, size: 18, color: ChatbotColors.thinkingAccent),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              _settings.studyTrack == StudyTrack.general
                                  ? 'Ativar ENEM / Concurso'
                                  : 'Trilha ${_settings.studyTrack.label} ativa',
                              style: ChatbotType.subhead,
                            ),
                            Text(
                              _isModalProvider
                                  ? 'Modal Eco • ${_gpuSavingsPct.round()}% economia GPU'
                                  : 'FSRS-7 (34 params) + BKT/DAG',
                              style: ChatbotType.caption,
                            ),
                          ],
                        ),
                      ),
                      const Icon(Icons.chevron_right_rounded, size: 18, color: ChatbotColors.secondary),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              const Text('VOZ DA SESSÃO', style: ChatbotType.sectionHeader),
              const SizedBox(height: 8),
              // Controle segmentado estilo iOS
              Container(
                padding: const EdgeInsets.all(3),
                decoration: BoxDecoration(
                  color: ChatbotColors.surfaceElevated,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                ),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: _VoiceToggleCard(
                        label: 'Clara (Fem)',
                        selected: isClara,
                        onTap: () => _updateSettings(_settings.copyWith(voice: 'fem')),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: _VoiceToggleCard(
                        label: 'Lucas (Masc)',
                        selected: !isClara,
                        onTap: () => _updateSettings(_settings.copyWith(voice: 'male')),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 18),
              const Text('HISTÓRICO', style: ChatbotType.sectionHeader),
              const SizedBox(height: 8),
              Expanded(
                child: filtered.isEmpty
                    ? Align(
                        alignment: Alignment.topLeft,
                        child: Text(
                          _history.isEmpty
                              ? 'Suas conversas aparecerão aqui.'
                              : 'Nenhuma conversa encontrada.',
                          style: ChatbotType.footnote,
                        ),
                      )
                    : ListView.builder(
                        physics: ChatbotMotion.scrollPhysics,
                        itemCount: filtered.length,
                        itemBuilder: (BuildContext ctx, int idx) {
                          final ChatConversation conv = filtered[idx];
                          final bool current = conv.id == _activeChat.id;
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 4),
                            child: ListTile(
                              contentPadding: const EdgeInsets.only(left: 12, right: 4),
                              minTileHeight: kMinTouchTarget,
                              shape: higSquircle(12),
                              tileColor: current ? ChatbotColors.surfaceTertiary : null,
                              title: Text(
                                conv.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: ChatbotType.subhead.copyWith(
                                  fontWeight: current ? FontWeight.w600 : FontWeight.w400,
                                  color: current ? ChatbotColors.label : ChatbotColors.body,
                                ),
                              ),
                              trailing: IconButton(
                                tooltip: 'Apagar conversa',
                                onPressed: () => _deleteConversation(conv.id),
                                icon: const Icon(
                                  Icons.delete_outline_rounded,
                                  size: 18,
                                  color: ChatbotColors.tertiary,
                                ),
                              ),
                              onTap: () => _openConversation(conv),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TopCircleButton extends StatelessWidget {
  const _TopCircleButton({
    required this.tooltip,
    required this.onTap,
    required this.child,
  });

  final String tooltip;
  final VoidCallback onTap;
  final Widget child;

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
            color: ChatbotColors.glassFill,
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

class _ModelStatusPill extends StatelessWidget {
  const _ModelStatusPill({
    required this.label,
    required this.online,
    required this.waking,
    required this.onTap,
    this.queued = false,
  });

  final String label;
  final bool online;
  final bool waking;
  final bool queued;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bool reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    final Color dotColor = online
        ? ChatbotColors.activeGreen
        : (queued
            ? ChatbotColors.warningAmber
            : (waking ? ChatbotColors.thinkingAccent : ChatbotColors.secondary));
    return SpringPressable(
      onTap: onTap,
      hapticStyle: HigHaptic.selection,
      semanticLabel: label,
      child: AnimatedContainer(
        duration: ChatbotMotion.layoutDuration,
        curve: ChatbotMotion.smooth,
        constraints: const BoxConstraints(minHeight: 34),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: ChatbotColors.glassFill,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: online
                ? ChatbotColors.activeGreen.withAlpha(65)
                : (queued ? ChatbotColors.warningAmber.withAlpha(75) : ChatbotColors.hairline),
            width: 0.5,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (waking && !online)
              SizedBox(
                width: 12,
                height: 12,
                child: CupertinoActivityIndicator(
                  radius: 5.5,
                  color: ChatbotColors.thinkingAccent,
                  animating: !reduceMotion,
                ),
              )
            else
              AnimatedContainer(
                duration: ChatbotMotion.layoutDuration,
                curve: ChatbotMotion.smooth,
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  color: dotColor,
                  shape: BoxShape.circle,
                  boxShadow: online
                      ? <BoxShadow>[
                          BoxShadow(
                            color: ChatbotColors.activeGreen.withAlpha(110),
                            blurRadius: 6,
                          ),
                        ]
                      : null,
                ),
              ),
            const SizedBox(width: 7),
            // Sem reticências: o pill fica dentro de FittedBox(scaleDown) e o texto encolhe em vez de ser cortado.
            Text(
              label,
              maxLines: 1,
              softWrap: false,
              style: ChatbotType.caption.copyWith(
                color: ChatbotColors.label,
                fontWeight: FontWeight.w500,
                letterSpacing: -0.05,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TwoBarMenuGlyph extends StatelessWidget {
  const _TwoBarMenuGlyph();

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Container(
          width: 17,
          height: 1.8,
          decoration: BoxDecoration(
            color: ChatbotColors.label,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(height: 5),
        Container(
          width: 17,
          height: 1.8,
          decoration: BoxDecoration(
            color: ChatbotColors.label,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
      ],
    );
  }
}

class _ActionChipPill extends StatelessWidget {
  const _ActionChipPill({
    required this.icon,
    required this.label,
    required this.onTap,
    this.subtitle,
    this.accentColor,
    this.stacked = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final String? subtitle;
  final Color? accentColor;
  final bool stacked;

  @override
  Widget build(BuildContext context) {
    final Color tint = accentColor ?? ChatbotColors.body;
    final Widget iconWell = Container(
      width: 30,
      height: 30,
      decoration: BoxDecoration(
        color: accentColor != null ? tint.withAlpha(30) : ChatbotColors.surfaceTertiary,
        shape: BoxShape.circle,
      ),
      alignment: Alignment.center,
      child: Icon(icon, size: 16, color: tint),
    );

    return SpringPressable(
      onTap: onTap,
      expandWidth: true,
      pressedScale: 0.97,
      hapticStyle: HigHaptic.light,
      semanticLabel: subtitle != null ? '$label, $subtitle' : label,
      child: AnimatedContainer(
        width: double.infinity,
        duration: ChatbotMotion.layoutDuration,
        curve: ChatbotMotion.smooth,
        constraints: BoxConstraints(minHeight: stacked ? 86 : 56),
        padding: EdgeInsets.symmetric(
          horizontal: 14,
          vertical: stacked ? 13 : 11,
        ),
        decoration: ShapeDecoration(
          color: ChatbotColors.surfaceElevated,
          shape: higSquircle(
            18,
            side: const BorderSide(color: ChatbotColors.hairline, width: 0.5),
          ),
        ),
        child: stacked
            ? Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  iconWell,
                  const SizedBox(height: 10),
                  Text(
                    label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: ChatbotType.subhead.copyWith(
                      color: ChatbotColors.label,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (subtitle != null) ...<Widget>[
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ChatbotType.caption,
                    ),
                  ],
                ],
              )
            : Row(
                children: <Widget>[
                  iconWell,
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          label,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: ChatbotType.subhead.copyWith(
                            color: ChatbotColors.label,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (subtitle != null) ...<Widget>[
                          const SizedBox(height: 1),
                          Text(
                            subtitle!,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: ChatbotType.caption,
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

class _KagglePowerButton extends StatelessWidget {
  const _KagglePowerButton({
    required this.online,
    required this.waking,
    required this.sessionState,
    required this.sessionClock,
    required this.onTap,
  });

  final bool online;
  final bool waking;
  final String sessionState;
  final String sessionClock;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bool reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    final bool queued = !online && !waking && sessionState == 'QUEUED';
    final bool running = !online && !waking && sessionState == 'RUNNING';
    final bool loading = waking || running;

    final Color bg = online
        ? ChatbotColors.danger.withAlpha(28)
        : (queued
            ? ChatbotColors.warningAmber.withAlpha(28)
            : (loading ? ChatbotColors.thinkingAccent.withAlpha(26) : ChatbotColors.pillWhite));
    final Color border = online
        ? ChatbotColors.danger.withAlpha(115)
        : (queued
            ? ChatbotColors.warningAmber.withAlpha(115)
            : (loading ? ChatbotColors.thinkingAccent.withAlpha(115) : ChatbotColors.pillWhite));
    final Color ink = online
        ? ChatbotColors.danger
        : (queued
            ? ChatbotColors.warningAmber
            : (loading ? ChatbotColors.thinkingAccent : ChatbotColors.pillInk));
    final String text = online
        ? 'Desligar GPU ($sessionClock)'
        : (waking
            ? 'Conectando GPU...'
            : (queued
                ? 'Na fila Kaggle (QUEUED)'
                : (running ? 'Carregando Gemma 4...' : 'Ligar GPU')));

    final Widget leading = loading
        ? SizedBox(
            width: 13,
            height: 13,
            child: CupertinoActivityIndicator(
              radius: 5.5,
              color: ink,
              animating: !reduceMotion,
            ),
          )
        : Icon(
            online
                ? Icons.power_settings_new_rounded
                : (queued ? Icons.schedule_rounded : Icons.play_arrow_rounded),
            size: 15,
            color: ink,
          );

    return SpringPressable(
      onTap: onTap,
      hapticStyle: HigHaptic.light,
      semanticLabel: text,
      child: AnimatedContainer(
        duration: ChatbotMotion.layoutDuration,
        curve: ChatbotMotion.smooth,
        constraints: const BoxConstraints(minHeight: 34),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: border, width: online || queued || loading ? 0.6 : 0.0),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            leading,
            const SizedBox(width: 6),
            Text(
              text,
              maxLines: 1,
              softWrap: false,
              style: ChatbotType.caption.copyWith(color: ink, fontWeight: FontWeight.w600),
            ),
          ],
        ),
      ),
    );
  }
}

class _FsrsPillButton extends StatelessWidget {
  const _FsrsPillButton({
    required this.track,
    required this.onTap,
  });

  final StudyTrack track;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bool active = track != StudyTrack.general;
    final String label = active ? '${track.label} • FSRS-7' : 'FSRS-7';
    return SpringPressable(
      onTap: onTap,
      hapticStyle: HigHaptic.selection,
      semanticLabel: 'Abrir tutor FSRS-7',
      child: AnimatedContainer(
        duration: ChatbotMotion.layoutDuration,
        curve: ChatbotMotion.smooth,
        constraints: const BoxConstraints(minHeight: 34),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: active ? ChatbotColors.systemBlue.withAlpha(32) : ChatbotColors.glassFill,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: active ? ChatbotColors.systemBlue.withAlpha(130) : ChatbotColors.hairline,
            width: 0.6,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.hub_outlined,
              size: 14,
              color: active ? ChatbotColors.thinkingAccent : ChatbotColors.secondary,
            ),
            const SizedBox(width: 6),
            Text(
              label,
              maxLines: 1,
              softWrap: false,
              style: ChatbotType.caption.copyWith(
                color: active ? ChatbotColors.label : ChatbotColors.label,
                fontWeight: active ? FontWeight.w600 : FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _KaggleTunnelButton extends StatelessWidget {
  const _KaggleTunnelButton({required this.hasCustomUrl, required this.onTap});

  final bool hasCustomUrl;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final String label = hasCustomUrl ? 'Nuvem conectada' : 'Configurar Nuvem';
    return SpringPressable(
      onTap: onTap,
      hapticStyle: HigHaptic.selection,
      semanticLabel: label,
      child: AnimatedContainer(
        duration: ChatbotMotion.layoutDuration,
        curve: ChatbotMotion.smooth,
        constraints: const BoxConstraints(minHeight: 34),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: ChatbotColors.glassFill,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: ChatbotColors.hairline, width: 0.5),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.link_rounded,
              size: 14,
              color: hasCustomUrl ? ChatbotColors.activeGreen : ChatbotColors.secondary,
            ),
            const SizedBox(width: 6),
            Text(
              label,
              maxLines: 1,
              softWrap: false,
              style: ChatbotType.caption.copyWith(
                color: ChatbotColors.label,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _VoiceToggleCard extends StatelessWidget {
  const _VoiceToggleCard({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return SpringPressable(
      onTap: onTap,
      expandWidth: true,
      pressedScale: 0.97,
      hapticStyle: HigHaptic.selection,
      semanticLabel: label,
      child: AnimatedContainer(
        width: double.infinity,
        duration: ChatbotMotion.layoutDuration,
        curve: ChatbotMotion.smooth,
        constraints: const BoxConstraints(minHeight: 38),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
        decoration: BoxDecoration(
          color: selected ? ChatbotColors.pillWhite : Colors.transparent,
          borderRadius: BorderRadius.circular(11),
          boxShadow: selected
              ? <BoxShadow>[
                  BoxShadow(
                    color: Colors.black.withAlpha(65),
                    blurRadius: 6,
                    offset: const Offset(0, 1),
                  ),
                ]
              : null,
        ),
        alignment: Alignment.center,
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: ChatbotType.caption.copyWith(
            color: selected ? ChatbotColors.pillInk : ChatbotColors.secondary,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          ),
        ),
      ),
    );
  }
}

class _CloudSettingsDialog extends StatefulWidget {
  const _CloudSettingsDialog({
    required this.settings,
    required this.gpuOnline,
    required this.wakingGpu,
    required this.sessionClock,
    required this.onConnect,
    this.isModalProvider = false,
    this.isInstantPool = false,
    this.poolLabel = '',
    this.gpuWarm = false,
    this.savingsPct = 99.0,
  });

  final ChatbotSettings settings;
  final bool gpuOnline;
  final bool wakingGpu;
  final String sessionClock;
  final ValueChanged<ChatbotSettings> onConnect;
  final bool isModalProvider;
  final bool isInstantPool;
  final String poolLabel;
  final bool gpuWarm;
  final double savingsPct;

  @override
  State<_CloudSettingsDialog> createState() => _CloudSettingsDialogState();
}

class _CloudSettingsDialogState extends State<_CloudSettingsDialog> {
  late final TextEditingController _urlCtrl;
  late final TextEditingController _apiKeyCtrl;
  late final TextEditingController _modelCtrl;
  late final TextEditingController _tokCtrl;
  late final TextEditingController _userCtrl;
  late final TextEditingController _keyCtrl;
  late final TextEditingController _slugCtrl;
  late String _selectedProvider;
  late bool _autoSpeakVoice;
  late bool _showAdvanced;

  @override
  void initState() {
    super.initState();
    _urlCtrl = TextEditingController(text: widget.settings.serverUrl);
    _apiKeyCtrl = TextEditingController(text: widget.settings.llmApiKey);
    _selectedProvider = widget.settings.llmProvider.isNotEmpty
        ? widget.settings.llmProvider
        : (widget.isInstantPool ? 'chutes' : 'chutes');
    final InstantPoolPreset? preset = findInstantPoolPreset(_selectedProvider);
    _modelCtrl = TextEditingController(
      text: widget.settings.llmModel.isNotEmpty
          ? widget.settings.llmModel
          : (preset?.model ?? ''),
    );
    _tokCtrl = TextEditingController(text: widget.settings.controlToken);
    _userCtrl = TextEditingController(text: widget.settings.kaggleUsername);
    _keyCtrl = TextEditingController(text: widget.settings.kaggleKey);
    _slugCtrl = TextEditingController(text: widget.settings.kaggleKernelSlug);
    _autoSpeakVoice = widget.settings.autoSpeakVoiceReplies;
    _showAdvanced = false;
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    _apiKeyCtrl.dispose();
    _modelCtrl.dispose();
    _tokCtrl.dispose();
    _userCtrl.dispose();
    _keyCtrl.dispose();
    _slugCtrl.dispose();
    super.dispose();
  }

  void _selectPreset(InstantPoolPreset preset) {
    setState(() {
      _selectedProvider = preset.id;
      _modelCtrl.text = preset.model;
    });
  }

  InputDecoration _iosFieldDecoration({
    required String label,
    String? hint,
    Widget? suffixIcon,
  }) {
    return InputDecoration(
      labelText: label,
      hintText: hint,
      labelStyle: ChatbotType.caption,
      hintStyle: ChatbotType.caption.copyWith(color: ChatbotColors.tertiary),
      filled: true,
      fillColor: ChatbotColors.surfaceTertiary,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      suffixIcon: suffixIcon,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: ChatbotColors.hairline, width: 0.5),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: ChatbotColors.hairline, width: 0.5),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: ChatbotColors.systemBlue, width: 1.2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final InstantPoolPreset activePreset =
        findInstantPoolPreset(_selectedProvider) ?? kInstantPoolPresets.first;
    final bool needsApiKey = _selectedProvider != 'modal';

    return AlertDialog(
      backgroundColor: ChatbotColors.surfaceElevated,
      surfaceTintColor: Colors.transparent,
      shape: higSquircle(
        24,
        side: const BorderSide(color: ChatbotColors.specular, width: 0.6),
      ),
      title: Text(
        widget.isInstantPool
            ? 'Pool Instantâneo (<1s · \$0 parado)'
            : 'Motor da IA (Pool <1s ou Modal)',
        style: ChatbotType.title,
      ),
      content: SingleChildScrollView(
        physics: ChatbotMotion.scrollPhysics,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: (widget.gpuOnline
                        ? ChatbotColors.activeGreen
                        : ChatbotColors.thinkingAccent)
                    .withAlpha(24),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                widget.isInstantPool
                    ? '${widget.poolLabel.isNotEmpty ? widget.poolLabel.toUpperCase() : 'POOL <1s'} ATIVO (\$0,00 parado)'
                    : (widget.isModalProvider
                        ? (widget.gpuWarm
                            ? 'MODAL L40S: ATIVA (${widget.sessionClock})'
                            : 'MODAL ECO: STANDBY (${widget.savingsPct.round()}% eco)')
                        : (widget.gpuOnline
                            ? 'CONECTADO (${widget.sessionClock})'
                            : (widget.wakingGpu ? 'CONECTANDO...' : 'DESLIGADO'))),
                style: ChatbotType.caption.copyWith(
                  color: widget.gpuOnline ? ChatbotColors.activeGreen : ChatbotColors.thinkingAccent,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(height: 10),
            Text(
              'Escolha o motor (zero espera de 36s):',
              style: ChatbotType.caption.copyWith(color: ChatbotColors.label, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: kInstantPoolPresets.map((InstantPoolPreset p) {
                final bool sel = p.id == _selectedProvider;
                return ChoiceChip(
                  label: Text(
                    p.shortLabel,
                    style: ChatbotType.caption.copyWith(
                      color: sel ? ChatbotColors.pillInk : ChatbotColors.label,
                      fontWeight: sel ? FontWeight.w600 : FontWeight.w500,
                    ),
                  ),
                  selected: sel,
                  selectedColor: ChatbotColors.pillWhite,
                  backgroundColor: ChatbotColors.surfaceTertiary,
                  side: BorderSide(
                    color: sel ? ChatbotColors.pillWhite : ChatbotColors.hairline,
                    width: 0.6,
                  ),
                  onSelected: (_) => _selectPreset(p),
                );
              }).toList(),
            ),
            const SizedBox(height: 8),
            Text(
              '${activePreset.costHint}${activePreset.signupUrl.isNotEmpty ? ' · Chave em ${activePreset.signupUrl}' : ''}',
              style: ChatbotType.caption,
            ),
            if (needsApiKey) ...<Widget>[
              const SizedBox(height: 10),
              TextField(
                controller: _apiKeyCtrl,
                obscureText: true,
                style: ChatbotType.footnote.copyWith(color: ChatbotColors.label),
                decoration: _iosFieldDecoration(
                  label: 'API Key (${activePreset.shortLabel})',
                  hint: 'Cole sua chave de ${activePreset.signupUrl}',
                  suffixIcon: IconButton(
                    tooltip: 'Colar chave copiada',
                    icon: const Icon(Icons.content_paste_rounded, size: 18, color: ChatbotColors.secondary),
                    onPressed: () async {
                      final ClipboardData? clip = await Clipboard.getData('text/plain');
                      if (clip?.text != null && clip!.text!.trim().isNotEmpty) {
                        _apiKeyCtrl.text = clip.text!.trim();
                      }
                    },
                  ),
                ),
              ),
            ],
            const SizedBox(height: 8),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: Text(
                'Falar resposta após ditado (voz \$0 GPU)',
                style: ChatbotType.footnote.copyWith(color: ChatbotColors.label),
              ),
              subtitle: const Text(
                'Voz neural PT-BR em CPU, sem acordar GPU.',
                style: ChatbotType.caption,
              ),
              value: _autoSpeakVoice,
              onChanged: (bool v) => setState(() => _autoSpeakVoice = v),
            ),
            TextButton(
              style: TextButton.styleFrom(
                padding: EdgeInsets.zero,
                foregroundColor: ChatbotColors.secondary,
              ),
              onPressed: () => setState(() => _showAdvanced = !_showAdvanced),
              child: Text(
                _showAdvanced ? 'Ocultar ajustes avançados' : 'Mostrar ajustes avançados (URL / Modelo / Kaggle)',
                style: ChatbotType.caption,
              ),
            ),
            if (_showAdvanced) ...<Widget>[
              const SizedBox(height: 6),
              TextField(
                controller: _urlCtrl,
                style: ChatbotType.footnote.copyWith(color: ChatbotColors.label),
                decoration: _iosFieldDecoration(
                  label: 'URL do Servidor Proxy (Render / VPS)',
                  hint: 'https://chatbot-008g.onrender.com',
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _modelCtrl,
                style: ChatbotType.footnote.copyWith(color: ChatbotColors.label),
                decoration: _iosFieldDecoration(
                  label: 'Model ID',
                  hint: activePreset.model,
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _tokCtrl,
                style: ChatbotType.footnote.copyWith(color: ChatbotColors.label),
                decoration: _iosFieldDecoration(
                  label: 'GPU_CONTROL_TOKEN (opcional)',
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _userCtrl,
                style: ChatbotType.footnote.copyWith(color: ChatbotColors.label),
                decoration: _iosFieldDecoration(
                  label: 'KAGGLE_USERNAME (legado)',
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _keyCtrl,
                obscureText: true,
                style: ChatbotType.footnote.copyWith(color: ChatbotColors.label),
                decoration: _iosFieldDecoration(
                  label: 'KAGGLE_KEY (legado)',
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _slugCtrl,
                style: ChatbotType.footnote.copyWith(color: ChatbotColors.label),
                decoration: _iosFieldDecoration(
                  label: 'Notebook slug (legado)',
                ),
              ),
            ],
          ],
        ),
      ),
      actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      actions: <Widget>[
        TextButton(
          style: TextButton.styleFrom(
            foregroundColor: ChatbotColors.secondary,
            minimumSize: const Size(kMinTouchTarget, kMinTouchTarget),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          ),
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancelar'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: ChatbotColors.pillWhite,
            foregroundColor: ChatbotColors.pillInk,
            minimumSize: const Size(kMinTouchTarget, kMinTouchTarget),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          ),
          onPressed: () {
            final String nextUrl = _urlCtrl.text.trim();
            final String apiKey = _selectedProvider == 'modal' ? '' : _apiKeyCtrl.text.trim();
            final InstantPoolPreset? preset = findInstantPoolPreset(_selectedProvider);
            final ChatbotSettings updated = widget.settings.copyWith(
              serverUrl: nextUrl.isNotEmpty ? nextUrl : widget.settings.serverUrl,
              controlToken: _tokCtrl.text.trim(),
              kaggleUsername: _userCtrl.text.trim(),
              kaggleKey: _keyCtrl.text.trim(),
              kaggleKernelSlug: _slugCtrl.text.trim(),
              autoSpeakVoiceReplies: _autoSpeakVoice,
              llmProvider: _selectedProvider,
              llmApiKey: apiKey,
              llmApiBase: preset?.apiBase ?? '',
              llmModel: _modelCtrl.text.trim().isNotEmpty
                  ? _modelCtrl.text.trim()
                  : (preset?.model ?? ''),
            );
            Navigator.pop(context);
            widget.onConnect(updated);
          },
          child: const Text('Conectar'),
        ),
      ],
    );
  }
}
