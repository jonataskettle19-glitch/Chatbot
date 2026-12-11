import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:motor/motor.dart';
import 'package:record/record.dart';

import '../audio/hifi_pcm_player.dart';
import '../models/chat_models.dart';
import '../services/chatbot_api.dart';
import '../services/native_speech.dart';
import '../theme/chatbot_motion.dart';
import '../theme/chatbot_tokens.dart';
import '../widgets/chat_message_bubble.dart';
import '../widgets/chatbot_emblem.dart';
import '../widgets/grok_composer.dart';
import '../widgets/spring_pressable.dart';
import 'chatbot_live_screen.dart';

/// Tela principal limpa do Chatbot v5.0 — estrito padrão Apple HIG + 100% Nuvem:
/// - Zero código legado de Kaggle, Modal ou FSRS.
/// - Barra superior única limpa (Menu · Chatbot · Nova conversa · Voz ao Vivo).
/// - Microfone 100% na nuvem (Whisper-Large-V3), grava até o usuário tocar em ✓.
/// - Input Modality Matching estilo Gemini (digitado = silencioso; ditado = voz expressiva + botão flutuante ||).
/// - Suporte a System Prompt 100% personalizado pelo usuário no menu lateral.
class ChatbotHomeScreen extends StatefulWidget {
  const ChatbotHomeScreen({
    super.key,
    this.initialSettings,
    this.initialHistory,
    this.autoCheckCloud = true,
  });

  final ChatbotSettings? initialSettings;
  final List<ChatConversation>? initialHistory;
  final bool autoCheckCloud;

  @override
  State<ChatbotHomeScreen> createState() => _ChatbotHomeScreenState();
}

class _ChatbotHomeScreenState extends State<ChatbotHomeScreen>
    with WidgetsBindingObserver, TickerProviderStateMixin {
  final TextEditingController _controller = TextEditingController();
  final TextEditingController _drawerSearchCtrl = TextEditingController();
  final TextEditingController _searchOverlayCtrl = TextEditingController();
  final FocusNode _searchOverlayFocus = FocusNode();
  final ScrollController _chatScroll = ScrollController();
  final ImagePicker _imagePicker = ImagePicker();
  final AudioRecorder _dictationRecorder = AudioRecorder();
  final HiFiStreamPlayer _ttsPlayer = HiFiStreamPlayer(sampleRate: 24000);

  late final SingleMotionController _drawerSpring = SingleMotionController(
    motion: ChatbotMotion.appleDrawer,
    vsync: this,
    initialValue: 0.0,
  );
  late final SingleMotionController _searchSpring = SingleMotionController(
    motion: ChatbotMotion.appleTvTransition,
    vsync: this,
    initialValue: 0.0,
  );
  late final SingleMotionController _searchDragSpring = SingleMotionController(
    motion: ChatbotMotion.appleSheet,
    vsync: this,
    initialValue: 0.0,
  );

  bool _drawerOpen = false;
  bool _searchOpen = false;
  String _searchOverlayQuery = '';
  double _drawerDragRaw = 0.0;
  double _searchDragRaw = 0.0;

  late ChatbotSettings _settings;
  List<ChatConversation> _history = <ChatConversation>[];
  late ChatConversation _activeChat;

  ChatAttachment? _attachment;
  bool _cloudOnline = true;
  bool _isSending = false;
  bool _isDictating = false;
  bool _isTranscribing = false;
  bool _usingNativeSpeech = false;
  String _dictationPreview = '';
  int _dictationSeconds = 0;
  double _dictationLevel = 0.0;
  String? _speakingMessageId;
  bool _nextPromptFromVoice = false;
  bool _autoSpeakActive = false;
  bool _autoSpeakDraining = false;
  bool _autoSpeakStreamEnded = false;
  int _autoSpeakGen = 0;
  String _autoSpeakBuf = '';
  final List<_SpeechQueueItem> _autoSpeakQueue = <_SpeechQueueItem>[];
  String _drawerQuery = '';
  bool _showScrollToBottom = false;
  bool _programmaticScrollActive = false;

  // Execução desacoplada em segundo plano (resiste a troca para WhatsApp / bloqueio de tela)
  AppLifecycleState _appLifecycle = AppLifecycleState.resumed;
  String? _activeRunId;
  int _activeRunLastSeq = 0;
  bool _activeRunSawDone = false;
  bool _activeRunSawServerRun = false;
  bool _activeRunAutoSpeak = false;
  bool _activeRunLockedThink = false;
  int _reconnectAttempts = 0;
  ChatMessage? _activeRunMsg;
  Stopwatch? _activeRunWatch;

  StreamSubscription<ChatStreamEvent>? _chatSub;
  StreamSubscription<Uint8List>? _ttsSub;
  StreamSubscription<Uint8List>? _dictationMicSub;
  StreamSubscription<NativeSpeechEvent>? _nativeSpeechSub;
  Timer? _dictationClockTimer;
  Timer? _speakCompleteTimer;
  Timer? _reconnectTimer;
  Timer? _keepAliveTimer;
  Ticker? _streamTicker;
  bool _autoSpeakFirstClauseSent = false;
  final StringBuffer _pendingThinkBuf = StringBuffer();
  String _pendingTextQueue = '';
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
      if (q != _drawerQuery && mounted) setState(() => _drawerQuery = q);
    });
    _searchOverlayCtrl.addListener(() {
      final String q = _searchOverlayCtrl.text.trim();
      if (q != _searchOverlayQuery && mounted) setState(() => _searchOverlayQuery = q);
    });
    _chatScroll.addListener(_onChatScrollChanged);
    _streamTicker = createTicker(_onStreamTick);
    unawaited(_initApp());
  }

  Future<void> _initApp() async {
    if (widget.initialSettings == null || widget.initialHistory == null) {
      final ChatbotSettings loaded = await ChatbotSettings.load();
      final List<ChatConversation> hist = await ChatbotSettings.loadHistory();
      if (!mounted) return;
      setState(() {
        _settings = widget.initialSettings ?? loaded;
        _history = widget.initialHistory ?? hist;
      });
      await _recoverColdStartPendingRun();
    }
    if (widget.autoCheckCloud && mounted) {
      final ChatbotCloudStatus st = await ChatbotApiClient.checkStatus(_settings.serverUrl);
      if (mounted) setState(() => _cloudOnline = st.online);
      _keepAliveTimer?.cancel();
      _keepAliveTimer = Timer.periodic(const Duration(seconds: 25), (_) {
        if (mounted && _appLifecycle == AppLifecycleState.resumed) {
          unawaited(ChatbotApiClient.prewarmConnection(_settings.serverUrl));
        }
      });
    }
  }

  Future<void> _recoverColdStartPendingRun() async {
    final Map<String, dynamic>? pending = await ChatbotSettings.loadPendingRun();
    if (pending == null || !mounted) return;
    final String runId = '${pending['runId'] ?? ''}'.trim();
    final String convId = '${pending['conversationId'] ?? ''}'.trim();
    final String msgId = '${pending['messageId'] ?? ''}'.trim();
    if (runId.isEmpty || convId.isEmpty) {
      await ChatbotSettings.clearPendingRun();
      return;
    }
    final int cIdx = _history.indexWhere((ChatConversation c) => c.id == convId);
    if (cIdx < 0) {
      await ChatbotSettings.clearPendingRun();
      return;
    }
    final ChatConversation conv = _history[cIdx];
    final int mIdx = conv.messages.indexWhere((ChatMessage m) => m.id == msgId);
    if (mIdx < 0) {
      await ChatbotSettings.clearPendingRun();
      return;
    }
    final ChatRunSnapshot? snap = await ChatbotApiClient.fetchChatRunSnapshot(
      serverUrl: _settings.serverUrl,
      runId: runId,
    );
    if (!mounted) return;
    if (snap == null) {
      await ChatbotSettings.clearPendingRun();
      return;
    }
    final ChatMessage target = conv.messages[mIdx];
    setState(() {
      _activeChat = conv;
      if (snap.thinking.isNotEmpty) target.thinking = snap.thinking;
      if (snap.sources.isNotEmpty) target.sources = snap.sources;
      if (snap.content.isNotEmpty) target.text = snap.content;
      target.statusText = snap.done ? '' : (snap.status.isNotEmpty ? snap.status : 'Continuando...');
      target.isStreaming = !snap.done;
    });
    if (snap.done) {
      await ChatbotSettings.clearPendingRun();
      _saveActiveChatToHistory();
      _syncScrollToBottomButton();
    } else {
      _activeRunId = runId;
      _activeRunLastSeq = snap.lastSeq;
      _activeRunSawDone = false;
      _activeRunSawServerRun = true;
      _activeRunAutoSpeak = false;
      _activeRunLockedThink = snap.content.isNotEmpty;
      _activeRunMsg = target;
      _activeRunWatch = Stopwatch()..start();
      _reconnectAttempts = 0;
      setState(() => _isSending = true);
      _attachRunStream(isResume: true);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appLifecycle = state;
    if (state == AppLifecycleState.resumed) {
      if (widget.autoCheckCloud) {
        unawaited(ChatbotApiClient.prewarmConnection(_settings.serverUrl));
      }
      // Ao voltar de outro app (ex: WhatsApp), SEMPRE sincroniza a execução ativa na nuvem,
      // mesmo que o socket TCP antigo tenha ficado meio-aberto (zumbi) no Android.
      if (_activeRunId != null && _activeRunMsg != null) {
        _reconnectAttempts = 0;
        _reconnectTimer?.cancel();
        _chatSub?.cancel();
        _chatSub = null;
        unawaited(_catchUpAndResumeActiveRun());
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      if (_isDictating) unawaited(_cancelDictation());
      if (_activeRunId != null && _activeRunMsg != null) {
        _flushPendingStream(immediate: true);
        _saveActiveChatToHistory();
        unawaited(ChatbotSettings.savePendingRun(
          runId: _activeRunId!,
          conversationId: _activeChat.id,
          messageId: _activeRunMsg!.id,
          lastSeq: _activeRunLastSeq,
        ));
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _chatSub?.cancel();
    _ttsSub?.cancel();
    _dictationMicSub?.cancel();
    _nativeSpeechSub?.cancel();
    unawaited(NativeSpeechClient.cancel());
    _dictationClockTimer?.cancel();
    _speakCompleteTimer?.cancel();
    _reconnectTimer?.cancel();
    _keepAliveTimer?.cancel();
    _streamTicker?.stop();
    _streamTicker?.dispose();
    unawaited(_dictationRecorder.dispose());
    unawaited(_ttsPlayer.dispose());
    _controller.dispose();
    _drawerSearchCtrl.dispose();
    _searchOverlayCtrl.dispose();
    _searchOverlayFocus.dispose();
    _drawerSpring.dispose();
    _searchSpring.dispose();
    _searchDragSpring.dispose();
    _chatScroll.removeListener(_onChatScrollChanged);
    _chatScroll.dispose();
    super.dispose();
  }

  void _openDrawer({double velocity = 0.0}) {
    FocusScope.of(context).unfocus();
    HapticFeedback.selectionClick();
    if (_searchOpen) _closeSearch();
    setState(() => _drawerOpen = true);
    _drawerSpring.motion = ChatbotMotion.appleDrawer;
    _drawerSpring.animateTo(1.0, withVelocity: velocity);
  }

  void _closeDrawer({double velocity = 0.0}) {
    FocusScope.of(context).unfocus();
    setState(() => _drawerOpen = false);
    _drawerSpring.motion = ChatbotMotion.appleSmoothQuick;
    _drawerSpring.animateTo(0.0, withVelocity: velocity);
  }

  void _openSearch() {
    HapticFeedback.selectionClick();
    if (_drawerOpen) _closeDrawer();
    _searchDragSpring.stop(canceled: true);
    _searchDragSpring.value = 0.0;
    _searchDragRaw = 0.0;
    setState(() => _searchOpen = true);
    _searchSpring.motion = ChatbotMotion.appleTvTransition;
    _searchSpring.animateTo(1.0);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _searchOpen) _searchOverlayFocus.requestFocus();
    });
  }

  void _closeSearch({double velocity = 0.0}) {
    _searchOverlayFocus.unfocus();
    setState(() => _searchOpen = false);
    _searchSpring.motion = ChatbotMotion.appleSmoothQuick;
    _searchSpring.animateTo(0.0, withVelocity: velocity);
    _searchDragSpring.animateTo(0.0);
  }

  void _onChatScrollChanged() {
    if (!_chatScroll.hasClients) return;
    final double dist = _chatScroll.position.maxScrollExtent - _chatScroll.position.pixels;
    final bool shouldShow = dist > 120 && _activeChat.messages.isNotEmpty;
    if (shouldShow != _showScrollToBottom && mounted) {
      setState(() => _showScrollToBottom = shouldShow);
    }
  }

  void _syncScrollToBottomButton() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _onChatScrollChanged();
    });
  }

  /// Interrompe imediatamente qualquer rolagem programática assim que o usuário toca na tela.
  void _cancelProgrammaticScroll() {
    if (!_programmaticScrollActive || !_chatScroll.hasClients) return;
    _programmaticScrollActive = false;
    final double cur = _chatScroll.position.pixels.clamp(
      _chatScroll.position.minScrollExtent,
      _chatScroll.position.maxScrollExtent,
    );
    _chatScroll.jumpTo(cur);
  }

  ChatConversation _createFreshConversation() => ChatConversation(
        id: 'c-${DateTime.now().microsecondsSinceEpoch}',
        title: 'Nova conversa',
        messages: <ChatMessage>[],
      );

  void _updateSettings(ChatbotSettings updated) {
    setState(() => _settings = updated);
    unawaited(updated.save());
  }

  void _saveActiveChatToHistory() {
    if (_activeChat.messages.isEmpty) return;
    final String firstUser = _activeChat.messages
        .firstWhere((ChatMessage m) => m.isUser, orElse: () => _activeChat.messages.first)
        .text
        .trim();
    if (firstUser.isNotEmpty) {
      _activeChat.title =
          firstUser.length > 34 ? '${firstUser.substring(0, 34).trim()}…' : firstUser;
    }
    _activeChat.updatedAt = DateTime.now();
    _history.removeWhere((ChatConversation c) => c.id == _activeChat.id);
    _history.insert(0, _activeChat);
    unawaited(ChatbotSettings.saveHistory(_history));
  }

  void _startNewConversation() {
    _stopGeneration();
    _stopSpeaking();
    setState(() {
      _activeChat = _createFreshConversation();
      _attachment = null;
      _nextPromptFromVoice = false;
      _controller.clear();
    });
    if (_drawerOpen) {
      _closeDrawer();
    }
    if (_searchOpen) {
      _closeSearch();
    }
  }

  void _openConversation(ChatConversation conv) {
    _stopGeneration();
    _stopSpeaking();
    setState(() {
      _activeChat = conv;
      _attachment = null;
      _nextPromptFromVoice = false;
    });
    if (_drawerOpen) {
      _closeDrawer();
    }
    if (_searchOpen) {
      _closeSearch();
    }
    _scrollToBottom(force: true, animate: false);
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

  void _scrollToBottom({bool force = false, bool animate = true}) {
    if (!force) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_chatScroll.hasClients) return;
      final double maxExt = _chatScroll.position.maxScrollExtent;
      if (animate) {
        _programmaticScrollActive = true;
        _chatScroll
            .animateTo(
              maxExt,
              duration: ChatbotMotion.microDuration,
              curve: ChatbotMotion.smooth,
            )
            .whenComplete(() => _programmaticScrollActive = false);
      } else {
        _programmaticScrollActive = false;
        _chatScroll.jumpTo(maxExt);
      }
    });
  }

  Future<void> _openSourceUrl(String url) async {
    final bool opened = await ChatbotApiClient.openExternalUrl(url);
    if (!opened && mounted) {
      await Clipboard.setData(ClipboardData(text: url));
      _showNotice('Link copiado para a área de transferência.');
    }
  }

  void _showNotice(String text) {
    if (!mounted || text.trim().isEmpty) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          elevation: 10,
          margin: const EdgeInsets.fromLTRB(16, 0, 16, 112),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: const BorderSide(color: ChatbotColors.hairline, width: 0.5),
          ),
          duration: const Duration(seconds: 3),
          backgroundColor: ChatbotColors.surfaceTertiary,
          content: Text(text, style: ChatbotType.subhead.copyWith(color: ChatbotColors.label)),
        ),
      );
  }

  // ---------------- Anexos (Câmera, Galeria, Arquivos) ----------------

  Future<void> _pickImage(ImageSource source) async {
    try {
      final XFile? picked = await _imagePicker.pickImage(
        source: source,
        maxWidth: 1600,
        maxHeight: 1600,
        imageQuality: 85,
      );
      if (picked == null || !mounted) return;
      final Uint8List bytes = await picked.readAsBytes();
      if (!mounted || bytes.isEmpty) return;
      final String lower = picked.name.toLowerCase();
      setState(() {
        _attachment = ChatAttachment(
          imageBytes: bytes,
          imageMime: lower.endsWith('.png') ? 'image/png' : 'image/jpeg',
          fileName: picked.name,
        );
      });
    } catch (_) {
      _showNotice('Não foi possível acessar a imagem.');
    }
  }

  Future<void> _pickFile() async {
    try {
      final PlatformFile? pf = await FilePicker.pickFile();
      if (pf == null || !mounted) return;
      final Uint8List bytes = await pf.readAsBytes();
      if (bytes.isEmpty || !mounted) return;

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
        final String rawLatin = latin1.decode(bytes, allowInvalid: true);
        final String extracted = RegExp(r'\(([^()\\]{3,160})\)')
            .allMatches(rawLatin)
            .map((RegExpMatch m) => m.group(1) ?? '')
            .where((String s) => s.contains(RegExp(r'[A-Za-zÀ-ÿ0-9]')))
            .join(' ');
        if (extracted.trim().length < 40) {
          _showNotice('PDF escaneado: tire uma foto ou print para analisar com Visão.');
          return;
        }
        setState(() => _attachment = ChatAttachment(fileName: pf.name, fileText: extracted.trim()));
        return;
      }

      final String decoded = utf8.decode(bytes, allowMalformed: true);
      final String clipped = decoded.length > 500000 ? decoded.substring(0, 500000) : decoded;
      setState(() => _attachment = ChatAttachment(fileName: pf.name, fileText: clipped));
    } catch (_) {
      _showNotice('Não foi possível ler o arquivo selecionado.');
    }
  }

  // ---------------- Microfone Nativo 0 ms (Android SpeechRecognizer) + Fallback Nuvem ----------------

  Future<void> _startDictation() async {
    if (_isDictating || _isTranscribing || _isSending) return;
    bool granted = false;
    try {
      granted = await _dictationRecorder.hasPermission();
    } catch (_) {
      granted = false;
    }
    if (!mounted) return;
    if (!granted) {
      _showNotice('Permita o acesso ao microfone nas configurações do celular.');
      return;
    }

    _stopSpeaking();
    _dictationPcm.clear();
    _dictationClockTimer?.cancel();

    // 1. Tenta reconhecimento nativo do Android (0 ms de upload, palavras em tempo real, $0,00)
    final bool nativeAvail = await NativeSpeechClient.isAvailable();
    if (!mounted) return;

    setState(() {
      _isDictating = true;
      _usingNativeSpeech = false;
      _dictationPreview = '';
      _dictationSeconds = 0;
      _dictationLevel = 0.14;
    });

    _dictationClockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _isDictating) setState(() => _dictationSeconds++);
    });

    if (nativeAvail) {
      await _nativeSpeechSub?.cancel();
      _nativeSpeechSub = NativeSpeechClient.events().listen(
        (NativeSpeechEvent ev) {
          if (!mounted || !_isDictating || !_usingNativeSpeech) return;
          if (ev.type == 'partial' && ev.text.trim().isNotEmpty) {
            setState(() => _dictationPreview = ev.text.trim());
          } else if (ev.type == 'rms') {
            setState(() => _dictationLevel = ev.level.clamp(0.10, 1.0));
          } else if (ev.type == 'error' && ev.fatal) {
            // Falha fatal no motor nativo -> fallback transparente para gravação PCM na nuvem
            unawaited(_fallbackDictationToCloud());
          }
        },
        onError: (_) {},
      );
      final bool started = await NativeSpeechClient.start(language: 'pt-BR');
      if (!mounted) return;
      if (started) {
        setState(() => _usingNativeSpeech = true);
        return;
      }
      await _nativeSpeechSub?.cancel();
      _nativeSpeechSub = null;
    }

    await _startCloudPcmDictation();
  }

  Future<void> _fallbackDictationToCloud() async {
    if (!_isDictating || !_usingNativeSpeech) return;
    await _nativeSpeechSub?.cancel();
    _nativeSpeechSub = null;
    await NativeSpeechClient.cancel();
    if (!mounted) return;
    setState(() => _usingNativeSpeech = false);
    await _startCloudPcmDictation();
  }

  Future<void> _startCloudPcmDictation() async {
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
      const int maxBytes = 16000 * 2 * 180; // até 3 minutos contínuos — para SOMENTE quando você tocar ✓
      _dictationMicSub = stream.listen((Uint8List chunk) {
        if (!_isDictating || chunk.isEmpty) return;
        if (_dictationPcm.length < maxBytes) _dictationPcm.add(chunk);
        final double level = (measurePcmChunk(chunk).rms * 14.0).clamp(0.10, 1.0);
        if (mounted) setState(() => _dictationLevel = level);
      });
    } catch (err) {
      await _cancelDictation();
      _showNotice(ChatbotApiClient.explainError(err));
    }
  }

  Future<void> _cancelDictation() async {
    _dictationClockTimer?.cancel();
    final StreamSubscription<NativeSpeechEvent>? spSub = _nativeSpeechSub;
    _nativeSpeechSub = null;
    if (spSub != null) unawaited(spSub.cancel().catchError((_) {}));
    if (_usingNativeSpeech) {
      await NativeSpeechClient.cancel();
    }
    await _dictationMicSub?.cancel();
    _dictationMicSub = null;
    try {
      await _dictationRecorder.stop();
    } catch (_) {}
    _dictationPcm.clear();
    if (mounted) {
      setState(() {
        _isDictating = false;
        _isTranscribing = false;
        _usingNativeSpeech = false;
        _dictationPreview = '';
        _dictationSeconds = 0;
        _dictationLevel = 0.0;
      });
    }
  }

  Future<void> _confirmDictation() async {
    if (!_isDictating) return;
    _dictationClockTimer?.cancel();

    // Caminho 0 ms (Android nativo): texto já está 100% transcrito em tempo real!
    if (_usingNativeSpeech) {
      final String previewBackup = _dictationPreview.trim();
      final String nativeTxt = (await NativeSpeechClient.stop()).trim();
      final StreamSubscription<NativeSpeechEvent>? spSub = _nativeSpeechSub;
      _nativeSpeechSub = null;
      if (spSub != null) unawaited(spSub.cancel().catchError((_) {}));
      final String clean = nativeTxt.isNotEmpty ? nativeTxt : previewBackup;
      if (!mounted) return;
      setState(() {
        _isDictating = false;
        _isTranscribing = false;
        _usingNativeSpeech = false;
        _dictationPreview = '';
        _dictationSeconds = 0;
        _dictationLevel = 0.0;
      });
      if (clean.isNotEmpty) {
        final String existing = _controller.text.trimRight();
        _controller.text = existing.isEmpty ? clean : '$existing $clean';
        _controller.selection = TextSelection.collapsed(offset: _controller.text.length);
        if (_settings.autoSpeakVoiceReplies) {
          setState(() => _nextPromptFromVoice = true);
        }
      } else {
        _showNotice('Nenhuma fala detectada — fale normalmente e toque em ✓.');
      }
      return;
    }

    await _dictationMicSub?.cancel();
    _dictationMicSub = null;
    try {
      await _dictationRecorder.stop();
    } catch (_) {}

    final Uint8List captured = _dictationPcm.takeBytes();
    if (captured.length < 3200) {
      if (mounted) {
        setState(() {
          _isDictating = false;
          _dictationPreview = '';
          _dictationSeconds = 0;
          _dictationLevel = 0.0;
        });
        _showNotice('Áudio muito curto — fale normalmente e toque em ✓ ao terminar.');
      }
      return;
    }

    if (mounted) {
      setState(() {
        _isDictating = false;
        _isTranscribing = true;
        _dictationPreview = '';
        _dictationSeconds = 0;
        _dictationLevel = 0.0;
      });
    }

    final ({String text, String errorReason}) res = await ChatbotApiClient.transcribePcm16(
      serverUrl: _settings.serverUrl,
      pcmBytes: captured,
    );
    if (!mounted) return;
    setState(() => _isTranscribing = false);

    final String clean = res.text.trim();
    if (clean.isNotEmpty) {
      final String existing = _controller.text.trimRight();
      _controller.text = existing.isEmpty ? clean : '$existing $clean';
      _controller.selection = TextSelection.collapsed(offset: _controller.text.length);
      if (_settings.autoSpeakVoiceReplies) {
        setState(() => _nextPromptFromVoice = true);
      }
    } else if (res.errorReason.isNotEmpty) {
      _showNotice('Falha na transcrição: ${res.errorReason}');
    } else {
      _showNotice('Nenhuma fala detectada — tente falar um pouco mais perto.');
    }
  }

  // ---------------- Chat Streaming + Voz Expressiva Adaptativa ----------------

  void _ensureStreamTickerRunning() {
    final Ticker? t = _streamTicker;
    if (t != null && !t.isActive) {
      t.start();
    }
  }

  void _onStreamTick(Duration _) {
    _flushPendingStream(immediate: false);
  }

  void _flushPendingStream({required bool immediate}) {
    final ChatMessage? target = _activeRunMsg;
    if (!mounted || target == null) {
      _pendingThinkBuf.clear();
      _pendingTextQueue = '';
      if (_streamTicker?.isActive ?? false) _streamTicker?.stop();
      return;
    }

    final String thChunk = _pendingThinkBuf.toString();
    _pendingThinkBuf.clear();

    String txChunk = '';
    if (_pendingTextQueue.isNotEmpty) {
      if (immediate || _pendingTextQueue.length <= 4) {
        txChunk = _pendingTextQueue;
        _pendingTextQueue = '';
      } else {
        // Ritmo fluido 120 Hz: suaviza rajadas do servidor em ~80ms sem adicionar latência perceptível
        int take = math.max(2, (_pendingTextQueue.length / 4).ceil());
        if (take > _pendingTextQueue.length) take = _pendingTextQueue.length;
        // Evita quebrar par substituto UTF-16 (emojis) no meio
        if (take < _pendingTextQueue.length &&
            (_pendingTextQueue.codeUnitAt(take - 1) & 0xFC00) == 0xD800) {
          take += 1;
        }
        txChunk = _pendingTextQueue.substring(0, take);
        _pendingTextQueue = _pendingTextQueue.substring(take);
      }
    }

    if (thChunk.isEmpty && txChunk.isEmpty) {
      if (_streamTicker?.isActive ?? false) _streamTicker?.stop();
      return;
    }

    final int elapsedMs = _activeRunWatch?.elapsedMilliseconds ?? target.thinkingMs;
    setState(() {
      _cloudOnline = true;
      if (thChunk.isNotEmpty) {
        target.statusText = '';
        target.thinking += thChunk;
        target.thinkingMs = elapsedMs;
      }
      if (txChunk.isNotEmpty) {
        target.statusText = '';
        if (!_activeRunLockedThink && target.thinking.isNotEmpty) {
          target.thinkingMs = elapsedMs;
          _activeRunLockedThink = true;
        }
        target.text += txChunk;
      }
    });
    // Atualiza o botão ↓ flutuante sem NUNCA forçar a tela para baixo!
    _syncScrollToBottomButton();

    if (_pendingThinkBuf.isEmpty && _pendingTextQueue.isEmpty && (_streamTicker?.isActive ?? false)) {
      _streamTicker?.stop();
    }
  }

  void _clearActiveRunState({bool clearStorage = true}) {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _chatSub?.cancel();
    _chatSub = null;
    _activeRunId = null;
    _activeRunLastSeq = 0;
    _activeRunSawDone = false;
    _activeRunSawServerRun = false;
    _activeRunAutoSpeak = false;
    _activeRunLockedThink = false;
    _reconnectAttempts = 0;
    _activeRunMsg = null;
    _activeRunWatch = null;
    if (clearStorage) {
      unawaited(ChatbotSettings.clearPendingRun());
    }
  }

  void _completeActiveRun({String? errorMessage}) {
    _flushPendingStream(immediate: true);
    final ChatMessage? target = _activeRunMsg;
    final bool autoSpeak = _activeRunAutoSpeak;
    _clearActiveRunState(clearStorage: true);
    if (!mounted) return;
    if (errorMessage != null && autoSpeak) {
      _stopSpeaking();
    } else if (autoSpeak && _autoSpeakActive) {
      _finishAutoSpeakStream();
    }
    setState(() {
      if (target != null) {
        target.isStreaming = false;
        target.statusText = '';
        if (target.text.trim().isEmpty) {
          target.text = errorMessage ??
              'Sem resposta do servidor. Toque em Regenerar para tentar novamente.';
        }
      }
      _isSending = false;
    });
    _saveActiveChatToHistory();
    _syncScrollToBottomButton();
  }

  void _handleRecoverableStreamDrop() {
    _chatSub?.cancel();
    _chatSub = null;
    final String? runId = _activeRunId;
    final ChatMessage? target = _activeRunMsg;
    if (!mounted || runId == null || target == null) return;

    _flushPendingStream(immediate: true);
    _saveActiveChatToHistory();
    unawaited(ChatbotSettings.savePendingRun(
      runId: runId,
      conversationId: _activeChat.id,
      messageId: target.id,
      lastSeq: _activeRunLastSeq,
    ));

    // Se o usuário saiu para o WhatsApp / bloqueou a tela, aguarda silenciosamente:
    // o servidor continua gerando tudo e retomamos instantaneamente ao voltar!
    if (_appLifecycle != AppLifecycleState.resumed) {
      return;
    }

    _scheduleForegroundReconnect();
  }

  void _scheduleForegroundReconnect() {
    final String? runId = _activeRunId;
    if (!mounted || runId == null) return;
    if (_reconnectAttempts >= 6) {
      unawaited(_catchUpAndResumeActiveRun(finalAttempt: true));
      return;
    }
    final int attempt = _reconnectAttempts;
    _reconnectAttempts += 1;
    final int delayMs = (350 + attempt * 500).clamp(350, 3000);
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(Duration(milliseconds: delayMs), () {
      if (!mounted || _activeRunId != runId) return;
      if (_appLifecycle != AppLifecycleState.resumed) {
        return;
      }
      unawaited(_catchUpAndResumeActiveRun());
    });
  }

  Future<void> _catchUpAndResumeActiveRun({bool finalAttempt = false}) async {
    final String? runId = _activeRunId;
    final ChatMessage? target = _activeRunMsg;
    if (!mounted || runId == null || target == null) return;

    final ChatRunSnapshot? snap = await ChatbotApiClient.fetchChatRunSnapshot(
      serverUrl: _settings.serverUrl,
      runId: runId,
    );
    if (!mounted || _activeRunId != runId) return;

    if (snap != null) {
      _pendingThinkBuf.clear();
      _pendingTextQueue = '';
      final String prevText = target.text;
      setState(() {
        _cloudOnline = true;
        if (snap.thinking.isNotEmpty) target.thinking = snap.thinking;
        if (snap.sources.isNotEmpty) target.sources = snap.sources;
        if (snap.content.isNotEmpty) {
          target.text = snap.content;
          if (!_activeRunLockedThink && target.thinking.isNotEmpty) {
            target.thinkingMs = _activeRunWatch?.elapsedMilliseconds ?? target.thinkingMs;
            _activeRunLockedThink = true;
          }
        }
        target.statusText = snap.done
            ? ''
            : (snap.content.isEmpty
                ? (snap.status.isNotEmpty ? snap.status : target.statusText)
                : '');
      });
      if (_activeRunAutoSpeak && _autoSpeakActive && snap.content.length > prevText.length) {
        _enqueueAutoSpeakDelta(snap.content.substring(prevText.length));
      }
      _activeRunLastSeq = math.max(_activeRunLastSeq, snap.lastSeq);
      _syncScrollToBottomButton();

      if (snap.done) {
        _completeActiveRun(errorMessage: snap.error.isNotEmpty ? snap.error : null);
        return;
      }
      _attachRunStream(isResume: true);
      return;
    }

    if (finalAttempt) {
      _completeActiveRun(
        errorMessage: 'Conexão perdida ao retomar a resposta. Toque em Regenerar para continuar.',
      );
      return;
    }
    _attachRunStream(isResume: true);
  }

  void _attachRunStream({
    required bool isResume,
    Stream<ChatStreamEvent>? initialStream,
  }) {
    final String? runId = _activeRunId;
    final ChatMessage? target = _activeRunMsg;
    if (!mounted || runId == null || target == null) return;

    _chatSub?.cancel();
    final Stream<ChatStreamEvent> stream = initialStream ??
        ChatbotApiClient.resumeChatRun(
          serverUrl: _settings.serverUrl,
          runId: runId,
          afterSeq: _activeRunLastSeq,
        );

    _chatSub = stream.listen(
      (ChatStreamEvent evt) {
        if (!mounted || _activeRunId != runId) return;
        _reconnectAttempts = 0;
        if (evt.seq > _activeRunLastSeq) {
          _activeRunLastSeq = evt.seq;
        }
        if (evt.type == 'run') {
          _activeRunSawServerRun = true;
          if (evt.runId.isNotEmpty) {
            _activeRunId = evt.runId;
            unawaited(ChatbotSettings.savePendingRun(
              runId: evt.runId,
              conversationId: _activeChat.id,
              messageId: target.id,
              lastSeq: _activeRunLastSeq,
            ));
          }
          return;
        }
        if (evt.type == 'done') {
          _activeRunSawDone = true;
          _completeActiveRun();
          return;
        }
        if (evt.type == 'status') {
          setState(() {
            _cloudOnline = true;
            target.statusText = evt.delta.isNotEmpty ? evt.delta : 'Pesquisando na web...';
          });
          return;
        }
        if (evt.type == 'sources') {
          setState(() {
            _cloudOnline = true;
            target.sources = evt.sources;
            if (target.text.isEmpty) {
              target.statusText = 'Sintetizando ${evt.sources.length} fontes...';
            }
          });
          _syncScrollToBottomButton();
          return;
        }
        if (evt.type == 'thinking') {
          _pendingThinkBuf.write(evt.delta);
          _ensureStreamTickerRunning();
        } else if (evt.type == 'content') {
          _pendingTextQueue += evt.delta;
          _ensureStreamTickerRunning();
          if (_activeRunAutoSpeak && _autoSpeakActive) {
            _enqueueAutoSpeakDelta(evt.delta);
          }
        }
      },
      onError: (Object err) {
        if (!mounted || _activeRunId != runId) return;
        final String errStr = '$err';
        if (errStr.contains('RUN_NOT_FOUND')) {
          _completeActiveRun(
            errorMessage: target.text.trim().isNotEmpty
                ? null
                : 'A execução expirou no servidor. Toque em Regenerar.',
          );
          return;
        }
        if (ChatbotApiClient.isRecoverableStreamError(err)) {
          _handleRecoverableStreamDrop();
          return;
        }
        _completeActiveRun(errorMessage: ChatbotApiClient.explainError(err));
      },
      onDone: () {
        if (!mounted || _activeRunId != runId) return;
        if (_activeRunSawDone || !_activeRunSawServerRun) {
          _completeActiveRun();
        } else {
          // Stream fechou antes de receber `done` (ex: Android suspendeu o socket em segundo plano)
          _handleRecoverableStreamDrop();
        }
      },
    );
  }

  void _stopGeneration() {
    final String? runIdToCancel = _activeRunId;
    if (_streamTicker?.isActive ?? false) _streamTicker?.stop();
    _pendingThinkBuf.clear();
    _pendingTextQueue = '';
    _clearActiveRunState(clearStorage: true);
    if (runIdToCancel != null && runIdToCancel.isNotEmpty) {
      unawaited(ChatbotApiClient.cancelChatRun(
        serverUrl: _settings.serverUrl,
        runId: runIdToCancel,
      ));
    }
    if (!mounted) return;
    setState(() {
      for (final ChatMessage m in _activeChat.messages) {
        if (m.isStreaming) {
          m.isStreaming = false;
          m.statusText = '';
          if (m.text.trim().isEmpty) m.text = 'Geração interrompida.';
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
    setState(() => _activeChat.messages.removeRange(userIdx, assistantIndex + 1));
    unawaited(_sendMessage(prompt));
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
        .where((ChatMessage m) => !m.isStreaming && m.text.trim().isNotEmpty)
        .map((ChatMessage m) => <String, String>{
              'role': m.isUser ? 'user' : 'assistant',
              'content': m.text,
            })
        .toList();
    historyPayload.add(<String, String>{'role': 'user', 'content': effectivePrompt});

    final int nowUs = DateTime.now().microsecondsSinceEpoch;
    final String runId = 'r-$nowUs-${math.Random().nextInt(9000) + 1000}';
    final ChatMessage userMsg = ChatMessage(
      id: 'u-$nowUs',
      isUser: true,
      text: effectivePrompt,
      imageBytes: currentAtt?.imageBytes,
      fileName: currentAtt?.fileName,
    );
    final bool thinkingEnabled = _settings.mode == ChatMode.thinking;
    final ChatMessage assistantMsg = ChatMessage(
      id: 'a-$nowUs',
      isUser: false,
      text: '',
      statusText: _settings.webSearchEnabled
          ? 'Pesquisando na web...'
          : (thinkingEnabled ? 'Pensando' : 'Respondendo...'),
      isStreaming: true,
    );

    setState(() {
      _isSending = true;
      if (presetPrompt == null) _controller.clear();
      _attachment = null;
      if (_activeChat.messages.isEmpty && effectivePrompt.isNotEmpty) {
        _activeChat.title = effectivePrompt.length > 34
            ? '${effectivePrompt.substring(0, 34).trim()}…'
            : effectivePrompt;
      }
      _activeChat.messages.add(userMsg);
      _activeChat.messages.add(assistantMsg);
    });
    // Rola UMA única vez ao enviar; durante o streaming a tela fica 100% livre para subir/ler!
    _scrollToBottom(force: true, animate: true);
    _saveActiveChatToHistory();

    _pendingThinkBuf.clear();
    _pendingTextQueue = '';
    _activeRunId = runId;
    _activeRunLastSeq = 0;
    _activeRunSawDone = false;
    _activeRunSawServerRun = false;
    _activeRunAutoSpeak = autoSpeakTurn;
    _activeRunLockedThink = false;
    _reconnectAttempts = 0;
    _activeRunMsg = assistantMsg;
    _activeRunWatch = Stopwatch()..start();
    unawaited(ChatbotSettings.savePendingRun(
      runId: runId,
      conversationId: _activeChat.id,
      messageId: assistantMsg.id,
      lastSeq: 0,
    ));

    if (autoSpeakTurn) {
      _startAutoSpeakFor(assistantMsg.id);
    }

    final Stream<ChatStreamEvent> stream = ChatbotApiClient.streamChat(
      serverUrl: _settings.serverUrl,
      messages: historyPayload,
      thinking: thinkingEnabled,
      webSearch: _settings.webSearchEnabled ? true : 'auto',
      imageBytes: currentAtt?.imageBytes,
      imageMime: currentAtt?.imageMime ?? 'image/jpeg',
      fileName: currentAtt?.fileName,
      fileText: currentAtt?.fileText,
      systemPrompt: _settings.customSystemPrompt,
      runId: runId,
      conversationId: _activeChat.id,
    );
    _attachRunStream(isResume: false, initialStream: stream);
  }

  void _startAutoSpeakFor(String messageId) {
    _speakCompleteTimer?.cancel();
    _speakCompleteTimer = null;
    _autoSpeakGen += 1;
    _autoSpeakActive = true;
    _autoSpeakDraining = false;
    _autoSpeakStreamEnded = false;
    _autoSpeakFirstClauseSent = false;
    _autoSpeakBuf = '';
    _autoSpeakQueue.clear();
    _ttsPlayer.warmUp();
    if (mounted) setState(() => _speakingMessageId = messageId);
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

  Future<List<Uint8List>> _prefetchSpeechChunks(String clause, int gen) async {
    final List<Uint8List> out = <Uint8List>[];
    try {
      await for (final Uint8List pcm in ChatbotApiClient.streamSpeech(
        serverUrl: _settings.serverUrl,
        text: clause,
        voice: _settings.voice,
      )) {
        if (!_autoSpeakActive || _autoSpeakGen != gen) break;
        if (pcm.isNotEmpty) out.add(pcm);
      }
    } catch (_) {}
    return out;
  }

  void _pushSpeechClause(String seg) {
    final String clean = seg.trim();
    if (clean.isEmpty) return;
    final bool isFirst = !_autoSpeakFirstClauseSent;
    _autoSpeakFirstClauseSent = true;
    // Cláusula 0 faz streaming direto 40ms no alto-falante; cláusulas 1+ já fazem prefetch em paralelo (0ms de pausa)!
    final Future<List<Uint8List>>? prefetched =
        isFirst ? null : _prefetchSpeechChunks(clean, _autoSpeakGen);
    _autoSpeakQueue.add(_SpeechQueueItem(text: clean, prefetched: prefetched));
  }

  void _enqueueAutoSpeakDelta(String delta) {
    if (!_autoSpeakActive || delta.isEmpty) return;
    _autoSpeakBuf += delta;
    final RegExp firstSplitter = RegExp(r'([,.!?;:—\n]+)\s*');
    final RegExp nextSplitter = RegExp(r'([.!?;:\n]+)\s*');
    while (true) {
      int chosenCut = -1;
      final RegExp splitter = _autoSpeakFirstClauseSent ? nextSplitter : firstSplitter;
      // 1ª cláusula dispara logo nas primeiras palavras (8+ chars com pontuação ou 20+ chars em espaço)
      final int minLen = _autoSpeakFirstClauseSent ? 18 : 8;
      for (final RegExpMatch m in splitter.allMatches(_autoSpeakBuf)) {
        final String cand = _autoSpeakBuf.substring(0, m.end).trim();
        if (cand.length >= minLen || m.group(1)!.contains('\n')) {
          chosenCut = m.end;
          break;
        }
      }
      if (chosenCut < 0 && !_autoSpeakFirstClauseSent && _autoSpeakBuf.trim().length >= 22) {
        final int sp = _autoSpeakBuf.lastIndexOf(' ', math.min(28, _autoSpeakBuf.length - 1));
        if (sp >= 10) chosenCut = sp + 1;
      } else if (chosenCut < 0 && _autoSpeakFirstClauseSent && _autoSpeakBuf.trim().length >= 96) {
        final int sp = _autoSpeakBuf.lastIndexOf(' ', math.min(96, _autoSpeakBuf.length - 1));
        if (sp >= 40) chosenCut = sp + 1;
      }
      if (chosenCut < 0) break;
      final String seg = _autoSpeakBuf.substring(0, chosenCut).trim();
      if (seg.isNotEmpty) {
        _pushSpeechClause(seg);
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
    if (tail.isNotEmpty) _pushSpeechClause(tail);
    if (!_autoSpeakDraining) unawaited(_drainAutoSpeakQueue());
  }

  Future<void> _drainAutoSpeakQueue() async {
    if (_autoSpeakDraining) return;
    _autoSpeakDraining = true;
    final int gen = _autoSpeakGen;
    try {
      while (_autoSpeakActive && _autoSpeakGen == gen && _autoSpeakQueue.isNotEmpty && mounted) {
        final _SpeechQueueItem item = _autoSpeakQueue.removeAt(0);
        if (item.prefetched != null) {
          final List<Uint8List> chunks = await item.prefetched!;
          if (!_autoSpeakActive || _autoSpeakGen != gen || !mounted) break;
          for (final Uint8List pcm in chunks) {
            if (!_autoSpeakActive || _autoSpeakGen != gen) break;
            _ttsPlayer.add(pcm);
          }
        } else {
          final Completer<void> done = Completer<void>();
          _ttsSub = ChatbotApiClient.streamSpeech(
            serverUrl: _settings.serverUrl,
            text: item.text,
            voice: _settings.voice,
          ).listen(
            (Uint8List pcm) {
              if (_autoSpeakActive && _autoSpeakGen == gen) _ttsPlayer.add(pcm);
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
      }
      if (_autoSpeakActive &&
          _autoSpeakGen == gen &&
          _autoSpeakStreamEnded &&
          _autoSpeakQueue.isEmpty) {
        _ttsPlayer.endTurn();
        _autoSpeakActive = false;
        final String? activeId = _speakingMessageId;
        if (activeId != null) _scheduleSpeakCompletionCleanup(activeId);
      }
    } finally {
      _autoSpeakDraining = false;
    }
  }

  void _stopSpeaking() {
    _speakCompleteTimer?.cancel();
    _speakCompleteTimer = null;
    _autoSpeakGen += 1;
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
    final String clean = msg.text.trim();
    if (clean.isEmpty) return;

    // Respostas curtas: 1 stream direto; respostas longas: quebra por frase com prefetch paralelo
    if (clean.length <= 160) {
      _ttsPlayer.warmUp();
      setState(() => _speakingMessageId = msg.id);
      _ttsSub = ChatbotApiClient.streamSpeech(
        serverUrl: _settings.serverUrl,
        text: clean,
        voice: _settings.voice,
      ).listen(
        (Uint8List pcm) => _ttsPlayer.add(pcm),
        onError: (Object err) {
          if (mounted) {
            setState(() => _speakingMessageId = null);
            _showNotice(ChatbotApiClient.explainError(err));
          }
        },
        onDone: () {
          _ttsPlayer.endTurn();
          _scheduleSpeakCompletionCleanup(msg.id);
        },
      );
      return;
    }

    _startAutoSpeakFor(msg.id);
    _enqueueAutoSpeakDelta(clean);
    _finishAutoSpeakStream();
  }

  Future<void> _openLiveVoice({bool startWithCamera = false}) async {
    _stopSpeaking();
    if (_searchOpen) _closeSearch();
    if (_drawerOpen) _closeDrawer();
    final List<ChatMessage>? liveTurns = await Navigator.of(context).push<List<ChatMessage>>(
      AppleSpringPageRoute<List<ChatMessage>>(
        builder: (BuildContext ctx) => ChatbotLiveScreen(
          settings: _settings,
          onSettingsChanged: _updateSettings,
          startWithCamera: startWithCamera,
        ),
      ),
    );
    if (mounted && liveTurns != null && liveTurns.isNotEmpty) {
      setState(() => _activeChat.messages.addAll(liveTurns));
      _saveActiveChatToHistory();
      _scrollToBottom(force: true, animate: true);
    }
  }

  // ---------------- Folha Apple Spring: Meu System Prompt + Servidor ----------------

  void _showSystemPromptSheet() {
    final TextEditingController promptCtrl =
        TextEditingController(text: _settings.customSystemPrompt);
    final TextEditingController urlCtrl = TextEditingController(text: _settings.serverUrl);
    showAppleSpringSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext ctx) => Padding(
        padding: EdgeInsets.fromLTRB(
          20,
          4,
          20,
          20 + MediaQuery.of(ctx).viewInsets.bottom,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              const HigSheetGrabber(),
              const SizedBox(height: 6),
              Text('System Prompt & Nuvem', style: ChatbotType.title),
              const SizedBox(height: 6),
              Text(
                'Se preenchido, substitui 100% o prompt padrão (zero texto extra injetado).',
                style: ChatbotType.footnote,
              ),
              const SizedBox(height: 14),
              Container(
                decoration: BoxDecoration(
                  color: ChatbotColors.surface,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                ),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                child: TextField(
                  key: const ValueKey<String>('custom-system-prompt-field'),
                  controller: promptCtrl,
                  minLines: 4,
                  maxLines: 8,
                  keyboardAppearance: Brightness.dark,
                  style: ChatbotType.subhead.copyWith(fontWeight: FontWeight.w400),
                  decoration: InputDecoration(
                    border: InputBorder.none,
                    isDense: true,
                    hintText: 'Cole aqui o seu System Prompt personalizado...',
                    hintStyle: ChatbotType.footnote,
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Text('URL DO SERVIDOR', style: ChatbotType.sectionHeader),
              const SizedBox(height: 6),
              Container(
                decoration: BoxDecoration(
                  color: ChatbotColors.surface,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                ),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                child: TextField(
                  controller: urlCtrl,
                  keyboardAppearance: Brightness.dark,
                  style: ChatbotType.footnote.copyWith(color: ChatbotColors.label),
                  decoration: InputDecoration(
                    border: InputBorder.none,
                    hintText: kDefaultChatbotUrl,
                    hintStyle: ChatbotType.footnote,
                  ),
                ),
              ),
              const SizedBox(height: 18),
              Row(
                children: <Widget>[
                  Expanded(
                    child: SpringPressable(
                      onTap: () {
                        promptCtrl.clear();
                        _updateSettings(_settings.copyWith(customSystemPrompt: ''));
                        Navigator.pop(ctx);
                        _showNotice('Prompt restaurado para o padrão.');
                      },
                      expandWidth: true,
                      child: Container(
                        height: 46,
                        decoration: BoxDecoration(
                          color: ChatbotColors.surfaceTertiary,
                          borderRadius: BorderRadius.circular(23),
                        ),
                        alignment: Alignment.center,
                        child: Text('Limpar', style: ChatbotType.subhead),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: SpringPressable(
                      onTap: () {
                        final String cleanUrl = urlCtrl.text.trim().isEmpty
                            ? kDefaultChatbotUrl
                            : urlCtrl.text.trim();
                        _updateSettings(
                          _settings.copyWith(
                            customSystemPrompt: promptCtrl.text.trim(),
                            serverUrl: cleanUrl,
                          ),
                        );
                        Navigator.pop(ctx);
                        _showNotice('Configurações salvas.');
                      },
                      expandWidth: true,
                      child: Container(
                        height: 46,
                        decoration: BoxDecoration(
                          color: ChatbotColors.pillWhite,
                          borderRadius: BorderRadius.circular(23),
                        ),
                        alignment: Alignment.center,
                        child: Text(
                          'Salvar',
                          style: ChatbotType.subhead.copyWith(
                            color: ChatbotColors.pillInk,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ---------------- Build (100% Apple TV / Apple HIG com molas reais springster) ----------------

  @override
  Widget build(BuildContext context) {
    final bool hasMessages = _activeChat.messages.isNotEmpty;
    final bool reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    final double screenWidth = MediaQuery.sizeOf(context).width;
    final double drawerWidth = (screenWidth * 0.82).clamp(272.0, 340.0);

    final Widget mainChatLayer = SafeArea(
      child: Column(
        children: <Widget>[
          // ÚNICA barra superior limpa (Apple UINavigationBar — título matematicamente centralizado)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 8, 14, 6),
            child: SizedBox(
              height: 44,
              child: Stack(
                alignment: Alignment.center,
                children: <Widget>[
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        _TopCircleButton(
                          tooltip: 'Menu e histórico',
                          onTap: _openDrawer,
                          child: const _TwoBarMenuGlyph(),
                        ),
                        const SizedBox(width: 8),
                        _TopCircleButton(
                          tooltip: 'Buscar conversas',
                          onTap: _openSearch,
                          child: const Icon(Icons.search_rounded, size: 19, color: ChatbotColors.label),
                        ),
                      ],
                    ),
                  ),
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: (screenWidth - 216).clamp(112.0, 232.0),
                    ),
                    child: _TitlePill(
                      label: hasMessages ? _activeChat.title : 'Chatbot',
                      online: _cloudOnline,
                      onTap: _showSystemPromptSheet,
                    ),
                  ),
                  Align(
                    alignment: Alignment.centerRight,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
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
                          child: const Icon(Icons.graphic_eq_rounded, size: 20, color: ChatbotColors.label),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),

          // Área principal de mensagens + botão flutuante || (Gemini-style) + botão ↓
          Expanded(
            child: Stack(
              children: <Widget>[
                Positioned.fill(
                  child: hasMessages ? _buildMessageList() : _buildEmptyState(),
                ),
                if (_speakingMessageId != null)
                  Positioned(
                    right: 16,
                    top: 8,
                    child: SingleMotionBuilder(
                      from: 0.0,
                      value: 1.0,
                      motion: ChatbotMotion.appleSnappy,
                      active: !reduceMotion,
                      builder: (BuildContext ctx, double v, Widget? child) {
                        return Opacity(
                          opacity: v.clamp(0.0, 1.0),
                          child: Transform.translate(
                            offset: Offset(0, -10.0 * (1.0 - v)),
                            child: Transform.scale(
                              scale: 0.78 + 0.22 * v,
                              child: child,
                            ),
                          ),
                        );
                      },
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
                              border: Border.all(color: Colors.white.withAlpha(65), width: 0.7),
                              boxShadow: <BoxShadow>[
                                BoxShadow(
                                  color: ChatbotColors.systemBlue.withAlpha(110),
                                  blurRadius: 18,
                                  offset: const Offset(0, 6),
                                ),
                              ],
                            ),
                            child: const Icon(Icons.pause_rounded, size: 22, color: Colors.white),
                          ),
                        ),
                      ),
                    ),
                  ),
                if (hasMessages)
                  Positioned(
                    right: 16,
                    bottom: 10,
                    child: SingleMotionBuilder(
                      value: _showScrollToBottom ? 1.0 : 0.0,
                      motion: ChatbotMotion.appleSnappy,
                      active: !reduceMotion,
                      builder: (BuildContext ctx, double v, Widget? child) {
                        final double opacity = v.clamp(0.0, 1.0);
                        return IgnorePointer(
                          ignoring: !_showScrollToBottom,
                          child: Opacity(
                            opacity: opacity,
                            child: Transform.translate(
                              offset: Offset(0, 10.0 * (1.0 - v)),
                              child: Transform.scale(
                                scale: 0.80 + 0.20 * v,
                                child: child,
                              ),
                            ),
                          ),
                        );
                      },
                      child: SpringPressable(
                        onTap: () => _scrollToBottom(force: true, animate: true),
                        semanticLabel: 'Ir para o final',
                        child: Container(
                          width: 38,
                          height: 38,
                          decoration: BoxDecoration(
                            color: ChatbotColors.surfaceTertiary,
                            shape: BoxShape.circle,
                            border: Border.all(color: ChatbotColors.hairline, width: 0.5),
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
              ],
            ),
          ),

          // Compositor inferior Apple HIG
          GrokComposer(
            controller: _controller,
            mode: _settings.mode,
            attachment: _attachment ?? const ChatAttachment(),
            isBusy: _isSending,
            isDictating: _isDictating,
            isTranscribing: _isTranscribing,
            dictationSeconds: _dictationSeconds,
            voiceReplyArmed: _nextPromptFromVoice,
            onToggleVoiceReplyArmed: () => setState(() => _nextPromptFromVoice = false),
            webSearchEnabled: _settings.webSearchEnabled,
            onToggleWebSearch: () => _updateSettings(
              _settings.copyWith(webSearchEnabled: !_settings.webSearchEnabled),
            ),
            dictationPreview: _dictationPreview,
            dictationLevel: _dictationLevel,
            onModeChanged: (ChatMode mode) => _updateSettings(_settings.copyWith(mode: mode)),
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
    );

    return PopScope(
      canPop: !_searchOpen && !_drawerOpen,
      onPopInvokedWithResult: (bool didPop, Object? _) {
        if (didPop) return;
        if (_searchOpen) {
          _closeSearch();
        } else if (_drawerOpen) {
          _closeDrawer();
        }
      },
      child: Scaffold(
        backgroundColor: ChatbotColors.background,
        body: Stack(
          children: <Widget>[
            // Camada base com recuo espacial estilo Apple TV quando Buscar ou Menu abre
            ListenableBuilder(
              listenable: Listenable.merge(<Listenable>[_searchSpring, _drawerSpring]),
              child: RepaintBoundary(child: mainChatLayer),
              builder: (BuildContext ctx, Widget? child) {
                final double sVal = _searchSpring.value.clamp(0.0, 1.1);
                final double dVal = _drawerSpring.value.clamp(0.0, 1.1);
                final double recess = sVal > dVal ? sVal : dVal;
                if (reduceMotion || recess < 0.002) {
                  return child!;
                }
                final double scale = 1.0 - (sVal * 0.055) - (dVal * 0.032);
                final double opacity = (1.0 - sVal * 0.55).clamp(0.35, 1.0);
                final double radius = (recess * 24.0).clamp(0.0, 24.0);
                return Transform.scale(
                  scale: scale.clamp(0.90, 1.0),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(radius),
                    child: Opacity(opacity: opacity, child: child),
                  ),
                );
              },
            ),

            // Menu lateral com mola Apple (sem a faixa esquerda conflitante com gesto Voltar do Android)
            _buildAppleSpringDrawerOverlay(drawerWidth, reduceMotion),

            // Transição "Buscar" estilo Apple TV (morph espacial contínuo + arraste elástico)
            _buildAppleTvSearchOverlay(reduceMotion),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyState() {
    final double textScale = MediaQuery.textScalerOf(context).scale(16.0) / 16.0;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final bool useGrid = constraints.maxWidth >= 340 && textScale <= 1.35;
        final List<Widget> starters = <Widget>[
          _StarterCard(
            icon: Icons.public_rounded,
            label: 'Pesquisar na web',
            subtitle: 'Fontes ao vivo na internet',
            accent: ChatbotColors.systemBlue,
            stacked: useGrid,
            onTap: () {
              _updateSettings(_settings.copyWith(webSearchEnabled: true));
              _controller.text = '';
              _showNotice('Pesquisa na web ativada — digite sua pergunta.');
            },
          ),
          _StarterCard(
            icon: Icons.psychology_outlined,
            label: 'Pensar passo a passo',
            subtitle: 'Raciocínio profundo',
            accent: ChatbotColors.thinkingAccent,
            stacked: useGrid,
            onTap: () {
              _updateSettings(_settings.copyWith(mode: ChatMode.thinking));
              _controller.text = 'Pense passo a passo sobre: ';
              _controller.selection = TextSelection.collapsed(offset: _controller.text.length);
            },
          ),
          _StarterCard(
            icon: Icons.image_outlined,
            label: 'Analisar uma foto',
            subtitle: 'Visão multimodal',
            stacked: useGrid,
            onTap: () => unawaited(_pickImage(ImageSource.gallery)),
          ),
          _StarterCard(
            icon: Icons.graphic_eq_rounded,
            label: 'Conversar ao vivo',
            subtitle: 'Voz expressiva + câmera',
            accent: ChatbotColors.activeGreen,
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
                    top: (constraints.maxHeight * 0.16).clamp(24.0, 108.0),
                    bottom: 24,
                  ),
                  child: const Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      ChatbotEmblem(size: 72, luminous: true),
                      SizedBox(height: 18),
                      Text(
                        'Como posso ajudar?',
                        textAlign: TextAlign.center,
                        style: ChatbotType.largeTitle,
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: useGrid
                      ? Column(
                          children: <Widget>[
                            Row(
                              children: <Widget>[
                                Expanded(child: starters[0]),
                                const SizedBox(width: 10),
                                Expanded(child: starters[1]),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Row(
                              children: <Widget>[
                                Expanded(child: starters[2]),
                                const SizedBox(width: 10),
                                Expanded(child: starters[3]),
                              ],
                            ),
                          ],
                        )
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            for (int i = 0; i < starters.length; i++) ...<Widget>[
                              if (i > 0) const SizedBox(height: 8),
                              starters[i],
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
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => _cancelProgrammaticScroll(),
      child: ListView.builder(
        key: const ValueKey<String>('chat-message-list'),
        controller: _chatScroll,
        scrollCacheExtent: const ScrollCacheExtent.pixels(1400),
        physics: ChatbotMotion.scrollPhysics,
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
        itemCount: _activeChat.messages.length,
        itemBuilder: (BuildContext context, int index) {
          final ChatMessage msg = _activeChat.messages[index];
          final bool isLastAssistant = !msg.isUser && index == _activeChat.messages.length - 1;
          final bool animateEntrance = index >= _activeChat.messages.length - 2;
          return ChatMessageBubble(
            key: ValueKey<String>(msg.id),
            message: msg,
            animateEntrance: animateEntrance,
            isSpeakingThis: _speakingMessageId == msg.id,
            onSpeakTap: msg.isUser ? null : () => _toggleSpeakMessage(msg),
            onOpenSourceUrl: msg.isUser ? null : (String url) => unawaited(_openSourceUrl(url)),
            onRegenerateTap:
                (isLastAssistant && !msg.isStreaming && !_isSending)
                    ? () => _regenerateAssistantAt(index)
                    : null,
          );
        },
      ),
    );
  }

  Widget _buildAppleSpringDrawerOverlay(double drawerWidth, bool reduceMotion) {
    final bool isClara = _settings.voice != 'male';
    final String qLower = _drawerQuery.toLowerCase();
    final List<ChatConversation> filtered = qLower.isEmpty
        ? _history
        : _history
            .where((ChatConversation c) => c.title.toLowerCase().contains(qLower))
            .toList();

    return ListenableBuilder(
      listenable: _drawerSpring,
      builder: (BuildContext ctx, Widget? _) {
        final double v = _drawerSpring.value;
        if (!_drawerOpen && v <= 0.015) {
          return const SizedBox.shrink();
        }
        final double scrimOpacity = (v.clamp(0.0, 1.0) * 0.62);
        final double tx = -drawerWidth * (1.0 - v);

        return Positioned.fill(
          child: Stack(
            children: <Widget>[
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _closeDrawer,
                  child: ColoredBox(color: Colors.black.withValues(alpha: scrimOpacity)),
                ),
              ),
              Positioned(
                left: 0,
                top: 0,
                bottom: 0,
                width: drawerWidth,
                child: Transform.translate(
                  offset: Offset(tx, 0),
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onHorizontalDragStart: (_) {
                      _drawerSpring.stop(canceled: true);
                      _drawerDragRaw = _drawerSpring.value * drawerWidth;
                    },
                    onHorizontalDragUpdate: (DragUpdateDetails d) {
                      _drawerDragRaw += d.delta.dx;
                      final double clamped = _drawerDragRaw <= drawerWidth
                          ? _drawerDragRaw.clamp(0.0, drawerWidth)
                          : drawerWidth + ChatbotMotion.rubberBand(_drawerDragRaw - drawerWidth, 26.0);
                      _drawerSpring.value = clamped / drawerWidth;
                    },
                    onHorizontalDragEnd: (DragEndDetails d) {
                      final double vx = d.velocity.pixelsPerSecond.dx;
                      final double projected = (_drawerSpring.value * drawerWidth) +
                          ChatbotMotion.projectVelocity(vx, decelerationRate: 0.992);
                      final double normVel = vx / drawerWidth;
                      if (projected < drawerWidth * 0.58 || vx < -550) {
                        _closeDrawer(velocity: normVel);
                      } else {
                        _openDrawer(velocity: normVel);
                      }
                    },
                    child: ClipRRect(
                      borderRadius: const BorderRadius.horizontal(right: Radius.circular(26)),
                      child: Container(
                        decoration: BoxDecoration(
                          gradient: const LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: <Color>[Color(0xFF18181B), ChatbotColors.surface],
                          ),
                          borderRadius: const BorderRadius.horizontal(right: Radius.circular(26)),
                          border: v > 0.08
                              ? const Border(
                                  right: BorderSide(color: ChatbotColors.specular, width: 0.6),
                                )
                              : null,
                        ),
                        child: Material(
                          type: MaterialType.transparency,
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
                                        _TopCircleButton(
                                          tooltip: 'System Prompt e servidor',
                                          onTap: () {
                                            _closeDrawer();
                                            _showSystemPromptSheet();
                                          },
                                          child: const Icon(
                                            Icons.tune_rounded,
                                            size: 18,
                                            color: ChatbotColors.secondary,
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
                                            const SizedBox(width: 6),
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
                                        keyboardAppearance: Brightness.dark,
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
                                          contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 16),
                                    const Text('VOZ EXPRESSIVA (NUVEM)', style: ChatbotType.sectionHeader),
                                    const SizedBox(height: 8),
                                    AppleSlidingPillToggle(
                                      leftLabel: 'Clara',
                                      rightLabel: 'Lucas',
                                      isLeftSelected: isClara,
                                      onChanged: (bool chooseClara) => _updateSettings(
                                        _settings.copyWith(voice: chooseClara ? 'fem' : 'male'),
                                      ),
                                    ),
                                    const SizedBox(height: 10),
                                    SpringPressable(
                                      onTap: () {
                                        _closeDrawer();
                                        _showSystemPromptSheet();
                                      },
                                      expandWidth: true,
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                                        decoration: BoxDecoration(
                                          color: ChatbotColors.surfaceElevated,
                                          borderRadius: BorderRadius.circular(14),
                                          border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                                        ),
                                        child: Row(
                                          children: <Widget>[
                                            const Icon(
                                              Icons.terminal_rounded,
                                              size: 18,
                                              color: ChatbotColors.systemBlue,
                                            ),
                                            const SizedBox(width: 10),
                                            Expanded(
                                              child: Column(
                                                crossAxisAlignment: CrossAxisAlignment.start,
                                                children: <Widget>[
                                                  Text('Meu System Prompt', style: ChatbotType.subhead),
                                                  Text(
                                                    _settings.customSystemPrompt.isEmpty
                                                        ? 'Prompt padrão • toque para editar'
                                                        : 'Personalizado ativo',
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: ChatbotType.caption,
                                                  ),
                                                ],
                                              ),
                                            ),
                                            const Icon(
                                              Icons.chevron_right_rounded,
                                              size: 18,
                                              color: ChatbotColors.secondary,
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 16),
                                    const Text('HISTÓRICO', style: ChatbotType.sectionHeader),
                                    const SizedBox(height: 8),
                                    Expanded(
                                      child: filtered.isEmpty
                                          ? Center(
                                              child: Column(
                                                mainAxisSize: MainAxisSize.min,
                                                children: <Widget>[
                                                  const Icon(
                                                    Icons.chat_bubble_outline_rounded,
                                                    size: 24,
                                                    color: ChatbotColors.tertiary,
                                                  ),
                                                  const SizedBox(height: 8),
                                                  Text(
                                                    'Suas conversas aparecerão aqui',
                                                    style: ChatbotType.footnote,
                                                  ),
                                                ],
                                              ),
                                            )
                                          : ListView.separated(
                                              physics: ChatbotMotion.scrollPhysics,
                                              itemCount: filtered.length,
                                              separatorBuilder: (_, __) => const SizedBox(height: 4),
                                              itemBuilder: (BuildContext ctx, int idx) {
                                                final ChatConversation c = filtered[idx];
                                                final bool active = c.id == _activeChat.id;
                                                return SpringPressable(
                                                  onTap: () => _openConversation(c),
                                                  expandWidth: true,
                                                  child: Container(
                                                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                                    decoration: BoxDecoration(
                                                      color: active ? ChatbotColors.surfaceTertiary : Colors.transparent,
                                                      borderRadius: BorderRadius.circular(12),
                                                    ),
                                                    child: Row(
                                                      children: <Widget>[
                                                        Expanded(
                                                          child: Text(
                                                            c.title,
                                                            maxLines: 1,
                                                            overflow: TextOverflow.ellipsis,
                                                            style: ChatbotType.subhead.copyWith(
                                                              color: active ? ChatbotColors.label : ChatbotColors.body,
                                                              fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                                                            ),
                                                          ),
                                                        ),
                                                        IconButton(
                                                          visualDensity: VisualDensity.compact,
                                                          padding: EdgeInsets.zero,
                                                          constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                                                          onPressed: () => _deleteConversation(c.id),
                                                          icon: const Icon(
                                                            Icons.delete_outline_rounded,
                                                            size: 17,
                                                            color: ChatbotColors.tertiary,
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                );
                                              },
                                            ),
                                    ),
                                  ],
                                ),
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
          );
        },
      );
    }

  /// Transição "Buscar" fiel às molas do Apple TV:
  /// morph espacial com `SpringSimulationController`, recuo 3D do fundo e arraste elástico para fechar.
  Widget _buildAppleTvSearchOverlay(bool reduceMotion) {
    final String qLower = _searchOverlayQuery.toLowerCase();
    final List<ChatConversation> matches = qLower.isEmpty
        ? _history
        : _history.where((ChatConversation c) {
            if (c.title.toLowerCase().contains(qLower)) return true;
            return c.messages.any((ChatMessage m) => m.text.toLowerCase().contains(qLower));
          }).toList();

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[_searchSpring, _searchDragSpring]),
      builder: (BuildContext ctx, Widget? _) {
        final double v = _searchSpring.value;
        if (!_searchOpen && v <= 0.002) {
          return const SizedBox.shrink();
        }
        final double opacity = v.clamp(0.0, 1.0);
        final double scale = reduceMotion ? 1.0 : (0.955 + 0.045 * v);
        final double entryDy = reduceMotion ? 0.0 : (22.0 * (1.0 - v));
        final double totalDy = entryDy + _searchDragSpring.value;

        return Positioned.fill(
          child: IgnorePointer(
            ignoring: !_searchOpen,
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onVerticalDragStart: (_) {
                _searchDragSpring.stop(canceled: true);
                _searchDragRaw = _searchDragSpring.value;
              },
              onVerticalDragUpdate: (DragUpdateDetails d) {
                _searchDragRaw += d.delta.dy;
                _searchDragSpring.value = _searchDragRaw < 0
                    ? ChatbotMotion.rubberBand(_searchDragRaw, 38.0)
                    : _searchDragRaw;
              },
              onVerticalDragEnd: (DragEndDetails d) {
                final double vy = d.velocity.pixelsPerSecond.dy;
                final double projected = _searchDragSpring.value +
                    ChatbotMotion.projectVelocity(vy, decelerationRate: 0.992);
                if (projected > 100.0 || vy > 650.0) {
                  _closeSearch();
                } else {
                  _searchDragRaw = 0.0;
                  _searchDragSpring.animateTo(0.0, withVelocity: vy);
                }
              },
              child: Opacity(
                opacity: opacity,
                child: ColoredBox(
                  color: ChatbotColors.background.withValues(alpha: 0.94 * opacity),
                  child: Transform.translate(
                    offset: Offset(0, totalDy),
                    child: Transform.scale(
                      scale: scale,
                      alignment: Alignment.topCenter,
                      child: SafeArea(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: <Widget>[
                              Row(
                                children: <Widget>[
                                  Expanded(
                                    child: Container(
                                      height: 46,
                                      decoration: BoxDecoration(
                                        color: ChatbotColors.surfaceElevated,
                                        borderRadius: BorderRadius.circular(23),
                                        border: Border.all(
                                          color: ChatbotColors.hairline,
                                          width: 0.6,
                                        ),
                                      ),
                                      child: TextField(
                                        key: const ValueKey<String>('apple-tv-search-field'),
                                        controller: _searchOverlayCtrl,
                                        focusNode: _searchOverlayFocus,
                                        keyboardAppearance: Brightness.dark,
                                        cursorColor: ChatbotColors.systemBlue,
                                        style: ChatbotType.body.copyWith(color: ChatbotColors.label),
                                        decoration: InputDecoration(
                                          border: InputBorder.none,
                                          hintText: 'Buscar conversas ou comandos...',
                                          hintStyle: ChatbotType.subhead.copyWith(
                                            color: ChatbotColors.secondary,
                                            fontWeight: FontWeight.w400,
                                          ),
                                          prefixIcon: const Icon(
                                            Icons.search_rounded,
                                            size: 20,
                                            color: ChatbotColors.secondary,
                                          ),
                                          suffixIcon: _searchOverlayQuery.isNotEmpty
                                              ? IconButton(
                                                  onPressed: () => _searchOverlayCtrl.clear(),
                                                  icon: const Icon(
                                                    Icons.cancel_rounded,
                                                    size: 18,
                                                    color: ChatbotColors.secondary,
                                                  ),
                                                )
                                              : null,
                                          contentPadding: const EdgeInsets.symmetric(vertical: 11),
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  SpringPressable(
                                    onTap: _closeSearch,
                                    semanticLabel: 'Cancelar busca',
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
                                      child: Text(
                                        'Cancelar',
                                        style: ChatbotType.subhead.copyWith(
                                          color: ChatbotColors.systemBlue,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 18),
                              const Text('AÇÕES RÁPIDAS', style: ChatbotType.sectionHeader),
                              const SizedBox(height: 10),
                              Row(
                                children: <Widget>[
                                  Expanded(
                                    child: _StarterCard(
                                      icon: Icons.add_circle_outline_rounded,
                                      label: 'Nova conversa',
                                      subtitle: 'Começar do zero',
                                      accent: ChatbotColors.systemBlue,
                                      stacked: true,
                                      onTap: _startNewConversation,
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: _StarterCard(
                                      icon: Icons.graphic_eq_rounded,
                                      label: 'Voz ao Vivo',
                                      subtitle: 'Tempo real + câmera',
                                      accent: ChatbotColors.activeGreen,
                                      stacked: true,
                                      onTap: () => unawaited(_openLiveVoice(startWithCamera: true)),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 10),
                              _StarterCard(
                                icon: Icons.terminal_rounded,
                                label: 'Meu System Prompt',
                                subtitle: _settings.customSystemPrompt.isEmpty
                                    ? 'Personalizar comportamento do modelo'
                                    : 'System Prompt personalizado ativo',
                                accent: ChatbotColors.thinkingAccent,
                                stacked: false,
                                onTap: () {
                                  _closeSearch();
                                  _showSystemPromptSheet();
                                },
                              ),
                              const SizedBox(height: 20),
                              Text(
                                qLower.isEmpty ? 'CONVERSAS RECENTES' : 'RESULTADOS (${matches.length})',
                                style: ChatbotType.sectionHeader,
                              ),
                              const SizedBox(height: 10),
                              Expanded(
                                child: matches.isEmpty
                                    ? Center(
                                        child: Text(
                                          qLower.isEmpty
                                              ? 'Nenhuma conversa salva ainda'
                                              : 'Nenhuma conversa encontrada para "$_searchOverlayQuery"',
                                          textAlign: TextAlign.center,
                                          style: ChatbotType.footnote,
                                        ),
                                      )
                                    : ListView.separated(
                                        physics: ChatbotMotion.scrollPhysics,
                                        itemCount: matches.length,
                                        separatorBuilder: (_, __) => const SizedBox(height: 8),
                                        itemBuilder: (BuildContext ctx, int idx) {
                                          final ChatConversation c = matches[idx];
                                          return SpringPressable(
                                            onTap: () => _openConversation(c),
                                            expandWidth: true,
                                            child: Container(
                                              padding: const EdgeInsets.symmetric(
                                                horizontal: 14,
                                                vertical: 13,
                                              ),
                                              decoration: BoxDecoration(
                                                color: ChatbotColors.surfaceElevated,
                                                borderRadius: BorderRadius.circular(16),
                                                border: Border.all(
                                                  color: ChatbotColors.hairline,
                                                  width: 0.5,
                                                ),
                                              ),
                                              child: Row(
                                                children: <Widget>[
                                                  const Icon(
                                                    Icons.chat_bubble_outline_rounded,
                                                    size: 18,
                                                    color: ChatbotColors.secondary,
                                                  ),
                                                  const SizedBox(width: 12),
                                                  Expanded(
                                                    child: Text(
                                                      c.title,
                                                      maxLines: 1,
                                                      overflow: TextOverflow.ellipsis,
                                                      style: ChatbotType.subhead,
                                                    ),
                                                  ),
                                                  const Icon(
                                                    Icons.chevron_right_rounded,
                                                    size: 18,
                                                    color: ChatbotColors.tertiary,
                                                  ),
                                                ],
                                              ),
                                            ),
                                          );
                                        },
                                      ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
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
        semanticLabel: tooltip,
        child: Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: ChatbotColors.surfaceElevated,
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

class _TwoBarMenuGlyph extends StatelessWidget {
  const _TwoBarMenuGlyph();

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Container(
          width: 16,
          height: 1.8,
          decoration: BoxDecoration(
            color: ChatbotColors.label,
            borderRadius: BorderRadius.circular(1),
          ),
        ),
        const SizedBox(height: 4.5),
        Container(
          width: 11,
          height: 1.8,
          decoration: BoxDecoration(
            color: ChatbotColors.label,
            borderRadius: BorderRadius.circular(1),
          ),
        ),
      ],
    );
  }
}

class _TitlePill extends StatelessWidget {
  const _TitlePill({
    required this.label,
    required this.online,
    required this.onTap,
  });

  final String label;
  final bool online;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return SpringPressable(
      onTap: onTap,
      hapticStyle: HigHaptic.selection,
      child: Container(
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
          color: ChatbotColors.surfaceElevated,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: ChatbotColors.hairline, width: 0.5),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                color: online ? ChatbotColors.activeGreen : ChatbotColors.secondary,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: ChatbotType.subhead.copyWith(fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StarterCard extends StatelessWidget {
  const _StarterCard({
    required this.icon,
    required this.label,
    required this.subtitle,
    required this.stacked,
    required this.onTap,
    this.accent,
  });

  final IconData icon;
  final String label;
  final String subtitle;
  final bool stacked;
  final VoidCallback onTap;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    final Color iconColor = accent ?? ChatbotColors.label;
    return SpringPressable(
      onTap: onTap,
      expandWidth: true,
      pressedScale: 0.97,
      hapticStyle: HigHaptic.light,
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: ChatbotColors.surfaceElevated,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: ChatbotColors.hairline, width: 0.5),
        ),
        child: stacked
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(icon, size: 20, color: iconColor),
                  const SizedBox(height: 10),
                  Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: ChatbotType.subhead),
                  const SizedBox(height: 2),
                  Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis, style: ChatbotType.caption),
                ],
              )
            : Row(
                children: <Widget>[
                  Icon(icon, size: 20, color: iconColor),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: ChatbotType.subhead),
                        Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis, style: ChatbotType.caption),
                      ],
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

class _SpeechQueueItem {
  const _SpeechQueueItem({required this.text, this.prefetched});

  final String text;
  final Future<List<Uint8List>>? prefetched;
}
