import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/cupertino.dart' show CupertinoPageRoute;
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

class _ChatbotHomeScreenState extends State<ChatbotHomeScreen> with WidgetsBindingObserver {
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
  bool _cloudOnline = true;
  bool _isSending = false;
  bool _isDictating = false;
  bool _isTranscribing = false;
  int _dictationSeconds = 0;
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
  Timer? _dictationClockTimer;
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
      if (q != _drawerQuery && mounted) setState(() => _drawerQuery = q);
    });
    _chatScroll.addListener(_onChatScrollChanged);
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
    }
    if (widget.autoCheckCloud && mounted) {
      final ChatbotCloudStatus st = await ChatbotApiClient.checkStatus(_settings.serverUrl);
      if (mounted) setState(() => _cloudOnline = st.online);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.detached) {
      if (_isDictating) unawaited(_cancelDictation());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _chatSub?.cancel();
    _ttsSub?.cancel();
    _dictationMicSub?.cancel();
    _dictationClockTimer?.cancel();
    _speakCompleteTimer?.cancel();
    unawaited(_dictationRecorder.dispose());
    unawaited(_ttsPlayer.dispose());
    _controller.dispose();
    _drawerSearchCtrl.dispose();
    _chatScroll.removeListener(_onChatScrollChanged);
    _chatScroll.dispose();
    super.dispose();
  }

  void _onChatScrollChanged() {
    if (!_chatScroll.hasClients) return;
    final double dist = _chatScroll.position.maxScrollExtent - _chatScroll.position.pixels;
    final bool shouldShow = dist > 140 && _activeChat.messages.isNotEmpty;
    if (shouldShow != _showScrollToBottom && mounted) {
      setState(() => _showScrollToBottom = shouldShow);
    }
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
    if (_scaffoldKey.currentState?.isDrawerOpen ?? false) {
      Navigator.of(context).pop();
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
    if (_scaffoldKey.currentState?.isDrawerOpen ?? false) {
      Navigator.of(context).pop();
    }
    _scrollToBottom();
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

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_chatScroll.hasClients) return;
      _chatScroll.animateTo(
        _chatScroll.position.maxScrollExtent,
        duration: ChatbotMotion.microDuration,
        curve: ChatbotMotion.smooth,
      );
    });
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

  // ---------------- Microfone 100% na Nuvem (Whisper-Large-V3) ----------------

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
    setState(() {
      _isDictating = true;
      _dictationSeconds = 0;
      _dictationLevel = 0.12;
    });

    _dictationClockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _isDictating) setState(() => _dictationSeconds++);
    });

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
        _dictationSeconds = 0;
        _dictationLevel = 0.0;
      });
    }
  }

  Future<void> _confirmDictation() async {
    if (!_isDictating) return;
    _dictationClockTimer?.cancel();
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

  void _stopGeneration() {
    _chatSub?.cancel();
    _chatSub = null;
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
      statusText: 'Respondendo...',
      isStreaming: true,
    );

    setState(() {
      _isSending = true;
      if (presetPrompt == null) _controller.clear();
      _attachment = null;
      _activeChat.messages.add(userMsg);
      _activeChat.messages.add(assistantMsg);
    });
    _scrollToBottom();

    final bool thinkingEnabled = _settings.mode == ChatMode.thinking;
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
      systemPrompt: _settings.customSystemPrompt,
    );

    _chatSub = stream.listen(
      (ChatStreamEvent evt) {
        if (!mounted) return;
        setState(() {
          _cloudOnline = true;
          if (evt.type == 'thinking') {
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
          assistantMsg.isStreaming = false;
          assistantMsg.statusText = '';
          if (assistantMsg.text.trim().isEmpty) {
            assistantMsg.text = ChatbotApiClient.explainError(err);
          }
          _isSending = false;
        });
        _saveActiveChatToHistory();
      },
      onDone: () {
        if (!mounted) return;
        if (autoSpeakTurn && _autoSpeakActive) _finishAutoSpeakStream();
        setState(() {
          assistantMsg.isStreaming = false;
          assistantMsg.statusText = '';
          if (assistantMsg.text.trim().isEmpty) {
            assistantMsg.text = 'Sem resposta do servidor. Toque em Regenerar para tentar novamente.';
          }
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

  void _enqueueAutoSpeakDelta(String delta) {
    if (!_autoSpeakActive || delta.isEmpty) return;
    _autoSpeakBuf += delta;
    final RegExp splitter = RegExp(r'([.!?;:\n]+)\s*');
    while (true) {
      int chosenCut = -1;
      for (final RegExpMatch m in splitter.allMatches(_autoSpeakBuf)) {
        final String cand = _autoSpeakBuf.substring(0, m.end).trim();
        if (cand.length >= 24 || m.group(1)!.contains('\n')) {
          chosenCut = m.end;
          break;
        }
      }
      if (chosenCut < 0) break;
      final String seg = _autoSpeakBuf.substring(0, chosenCut).trim();
      if (seg.isNotEmpty) _autoSpeakQueue.add(seg);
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
    if (tail.isNotEmpty) _autoSpeakQueue.add(tail);
    if (!_autoSpeakDraining) unawaited(_drainAutoSpeakQueue());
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
        if (activeId != null) _scheduleSpeakCompletionCleanup(activeId);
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
  }

  Future<void> _openLiveVoice({bool startWithCamera = false}) async {
    _stopSpeaking();
    final List<ChatMessage>? liveTurns = await Navigator.of(context).push<List<ChatMessage>>(
      CupertinoPageRoute<List<ChatMessage>>(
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
      _scrollToBottom();
    }
  }

  // ---------------- Folha iOS: Meu System Prompt + Servidor ----------------

  void _showSystemPromptSheet() {
    final TextEditingController promptCtrl =
        TextEditingController(text: _settings.customSystemPrompt);
    final TextEditingController urlCtrl = TextEditingController(text: _settings.serverUrl);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: ChatbotColors.surfaceElevated,
      barrierColor: Colors.black.withAlpha(160),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
        side: BorderSide(color: ChatbotColors.hairline, width: 0.5),
      ),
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

  // ---------------- Build (100% Apple HIG puro) ----------------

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
            // ÚNICA barra superior limpa (Apple HIG — 52 pt, zero botões de GPU ou debug)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 6),
              child: Row(
                children: <Widget>[
                  _TopCircleButton(
                    tooltip: 'Menu e histórico',
                    onTap: () => _scaffoldKey.currentState?.openDrawer(),
                    child: const _TwoBarMenuGlyph(),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Center(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: _TitlePill(
                          label: hasMessages ? _activeChat.title : 'Chatbot',
                          online: _cloudOnline,
                          onTap: _showSystemPromptSheet,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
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
                            child: SpringPressable(
                              onTap: _scrollToBottom,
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
              dictationPreview: '',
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
            icon: Icons.auto_awesome_rounded,
            label: 'Explorar uma ideia',
            subtitle: 'Sem filtros ou sermões',
            accent: ChatbotColors.systemBlue,
            stacked: useGrid,
            onTap: () => unawaited(_sendMessage('Me ajude a explorar uma ideia profunda de forma direta.')),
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
                  _TopCircleButton(
                    tooltip: 'System Prompt e servidor',
                    onTap: () {
                      Navigator.of(context).pop();
                      _showSystemPromptSheet();
                    },
                    child: const Icon(Icons.tune_rounded, size: 18, color: ChatbotColors.secondary),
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
                  style: ChatbotType.subhead.copyWith(fontWeight: FontWeight.w400),
                  decoration: InputDecoration(
                    isDense: true,
                    border: InputBorder.none,
                    hintText: 'Buscar conversas',
                    hintStyle: ChatbotType.footnote,
                    prefixIcon: const Icon(Icons.search_rounded, size: 18, color: ChatbotColors.secondary),
                    prefixIconConstraints: const BoxConstraints(minWidth: 38, minHeight: 38),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              const Text('VOZ EXPRESSIVA (NUVEM)', style: ChatbotType.sectionHeader),
              const SizedBox(height: 8),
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
                      child: _SegmentedVoiceButton(
                        label: 'Clara',
                        selected: isClara,
                        onTap: () => _updateSettings(_settings.copyWith(voice: 'fem')),
                      ),
                    ),
                    Expanded(
                      child: _SegmentedVoiceButton(
                        label: 'Lucas',
                        selected: !isClara,
                        onTap: () => _updateSettings(_settings.copyWith(voice: 'male')),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              SpringPressable(
                onTap: () {
                  Navigator.of(context).pop();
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
                      const Icon(Icons.terminal_rounded, size: 18, color: ChatbotColors.systemBlue),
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
                      const Icon(Icons.chevron_right_rounded, size: 18, color: ChatbotColors.secondary),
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
                        child: Text(
                          'Suas conversas aparecerão aqui',
                          style: ChatbotType.footnote,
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
            Text(
              label,
              maxLines: 1,
              softWrap: false,
              style: ChatbotType.subhead.copyWith(fontWeight: FontWeight.w600),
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

class _SegmentedVoiceButton extends StatelessWidget {
  const _SegmentedVoiceButton({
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
      hapticStyle: HigHaptic.selection,
      child: AnimatedContainer(
        duration: ChatbotMotion.microDuration,
        curve: ChatbotMotion.smooth,
        height: 36,
        decoration: BoxDecoration(
          color: selected ? ChatbotColors.surfaceHighlight : Colors.transparent,
          borderRadius: BorderRadius.circular(11),
        ),
        alignment: Alignment.center,
        child: Text(
          label,
          style: ChatbotType.subhead.copyWith(
            color: selected ? ChatbotColors.label : ChatbotColors.secondary,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    );
  }
}
