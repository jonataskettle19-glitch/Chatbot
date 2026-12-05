import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:record/record.dart';

import '../audio/hifi_pcm_player.dart';
import '../models/chat_models.dart';
import '../services/chatbot_api.dart';
import '../theme/chatbot_tokens.dart';
import '../widgets/chat_message_bubble.dart';
import '../widgets/chatbot_emblem.dart';
import '../widgets/grok_composer.dart';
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

class _ChatbotHomeScreenState extends State<ChatbotHomeScreen> {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  final TextEditingController _controller = TextEditingController();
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
  bool _asrInFlight = false;
  bool _gpuOnline = false;
  bool _wakingGpu = false;
  String _gpuStatusLabel = 'Gemma 4 31B • v1.0.2';
  ChatbotHealthInfo? _healthInfo;
  Future<bool>? _activeWakeFuture;
  String _dictationPreview = '';
  double _dictationLevel = 0.0;
  String? _speakingMessageId;

  StreamSubscription<ChatStreamEvent>? _chatSub;
  StreamSubscription<Uint8List>? _ttsSub;
  StreamSubscription<Uint8List>? _dictationMicSub;
  Timer? _dictationTimer;
  final BytesBuilder _dictationPcm = BytesBuilder(copy: false);

  @override
  void initState() {
    super.initState();
    _settings = widget.initialSettings ?? ChatbotSettings.defaults;
    _history = List<ChatConversation>.from(widget.initialHistory ?? const <ChatConversation>[]);
    _activeChat = _createFreshConversation();
    _controller.addListener(() {
      if (mounted) setState(() {});
    });
    unawaited(_initAppStartup());
  }

  Future<void> _initAppStartup() async {
    if (widget.initialSettings == null || widget.initialHistory == null) {
      await _loadPersistedState();
    }
    if (widget.autoWarmOnStart && mounted) {
      unawaited(_ensureServerAwake());
    }
  }

  Future<bool> _ensureServerAwake({
    bool force = false,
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
          _gpuStatusLabel = 'Acordando Gemma 4...';
        });
      }
      final bool ok = await ChatbotApiClient.wakeServer(
        _settings.serverUrl,
        shouldContinue: () => mounted,
        onStatus: (String s) {
          if (mounted) {
            setState(() {
              _gpuStatusLabel = 'Acordando Gemma 4...';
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
          if (mounted) {
            setState(() {
              _gpuOnline = true;
              _wakingGpu = false;
              _gpuStatusLabel = 'Gemma 4 31B Heretic • Online';
            });
          }
        },
      );
      if (!ok && mounted) {
        setState(() {
          _gpuOnline = false;
          _wakingGpu = false;
          _gpuStatusLabel = 'GPU em espera';
        });
      }
      return ok;
    }();
    _activeWakeFuture = fut.whenComplete(() => _activeWakeFuture = null);
    return _activeWakeFuture!;
  }

  @override
  void dispose() {
    _chatSub?.cancel();
    _ttsSub?.cancel();
    _dictationTimer?.cancel();
    _dictationMicSub?.cancel();
    unawaited(_disposeAudio());
    _controller.dispose();
    _chatScroll.dispose();
    super.dispose();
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
      _showNotice('Conceda permissão de microfone para usar o ditado ao vivo.');
      return;
    }

    _dictationPcm.clear();
    setState(() {
      _isDictating = true;
      _dictationPreview = '';
      _dictationLevel = 0.0;
    });

    unawaited(
      ChatbotApiClient.wakeServer(
        _settings.serverUrl,
        shouldContinue: () => mounted && _isDictating,
      ),
    );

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
            audioSource: AndroidAudioSource.voiceRecognition,
            audioManagerMode: AudioManagerMode.modeNormal,
          ),
        ),
      );
      _dictationMicSub = stream.listen((Uint8List chunk) {
        if (!_isDictating || chunk.isEmpty) return;
        _dictationPcm.add(chunk);
        final double level = (measurePcmChunk(chunk).rms * 4.6).clamp(0.0, 1.0);
        if (mounted) {
          setState(() => _dictationLevel = level);
        }
      });

      _dictationTimer?.cancel();
      _dictationTimer = Timer.periodic(
        const Duration(milliseconds: 520),
        (_) => unawaited(_pollStreamingTranscript()),
      );
    } catch (_) {
      await _cancelDictation();
      _showNotice('Não foi possível abrir o microfone.');
    }
  }

  Future<void> _pollStreamingTranscript() async {
    if (!_isDictating || _asrInFlight || _dictationPcm.length < 6400) return;
    _asrInFlight = true;
    try {
      final Uint8List all = _dictationPcm.toBytes();
      const int maxWindowBytes = 12 * 32000;
      final Uint8List slice =
          all.length > maxWindowBytes ? all.sublist(all.length - maxWindowBytes) : all;
      final String partial = await ChatbotApiClient.transcribePcm16(
        serverUrl: _settings.serverUrl,
        pcmBytes: slice,
        streaming: true,
      );
      if (mounted && _isDictating && partial.isNotEmpty) {
        setState(() => _dictationPreview = partial);
      }
    } catch (_) {
      // Ignora erro transitório enquanto a GPU acorda.
    } finally {
      _asrInFlight = false;
    }
  }

  Future<void> _cancelDictation() async {
    _dictationTimer?.cancel();
    await _dictationMicSub?.cancel();
    _dictationMicSub = null;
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
    _dictationTimer?.cancel();
    await _dictationMicSub?.cancel();
    _dictationMicSub = null;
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

    if (captured.length >= 6400) {
      final String refined = await ChatbotApiClient.transcribePcm16(
        serverUrl: _settings.serverUrl,
        pcmBytes: captured,
        streaming: false,
      );
      if (mounted && refined.trim().isNotEmpty && refined.trim() != fallbackPreview) {
        // Substitui o preview parcial pela transcrição final refinada se já estiver no campo.
        if (fallbackPreview.isNotEmpty && _controller.text.endsWith(fallbackPreview)) {
          final String prefix = _controller.text
              .substring(0, _controller.text.length - fallbackPreview.length);
          _controller.text = '$prefix${refined.trim()}';
          _controller.selection = TextSelection.collapsed(offset: _controller.text.length);
        } else if (fallbackPreview.isEmpty) {
          _insertDictatedText(refined.trim());
        }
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
  }

  Future<void> _sendMessage([String? presetPrompt]) async {
    if (_isSending) return;
    final String rawText = (presetPrompt ?? _controller.text).trim();
    final ChatAttachment? currentAtt = _attachment;
    if (rawText.isEmpty && (currentAtt == null || currentAtt.isEmpty)) return;

    final String effectivePrompt =
        rawText.isNotEmpty ? rawText : 'Analise este conteúdo e explique de forma direta.';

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
      statusText: _gpuOnline
          ? 'Conectando ao Gemma 4 31B Heretic...'
          : 'Acordando Gemma 4 31B Heretic na GPU...',
      isStreaming: true,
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

    // Acorda o container Modal via /health antes de abrir o POST SSE (evita timeout de cold boot ~85s).
    final bool serverReady = await _ensureServerAwake(
      onStatus: (String s) {
        if (mounted) {
          setState(() => assistantMsg.statusText = s);
        }
      },
    );
    if (!mounted) return;
    if (!serverReady) {
      setState(() {
        assistantMsg.isStreaming = false;
        assistantMsg.statusText = '';
        assistantMsg.text =
            'O servidor Gemma 4 31B Heretic não respondeu a tempo (${_settings.serverUrl}). '
            'Verifique a internet ou os créditos na Modal e tente novamente.';
        _isSending = false;
      });
      _saveActiveChatToHistory();
      return;
    }

    final bool thinkingEnabled =
        _settings.mode == ChatMode.thinking || currentAtt?.imageBytes != null;
    final Stopwatch watch = Stopwatch()..start();
    bool lockedThinkingTime = false;

    final Stream<ChatStreamEvent> stream = ChatbotApiClient.streamChat(
      serverUrl: _settings.serverUrl,
      messages: historyPayload,
      thinking: thinkingEnabled,
      imageBytes: currentAtt?.imageBytes,
      imageMime: currentAtt?.imageMime ?? 'image/jpeg',
      fileName: currentAtt?.fileName,
      fileText: currentAtt?.fileText,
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
          }
        });
        _scrollToBottom();
      },
      onError: (Object err) {
        if (!mounted) return;
        setState(() {
          _gpuOnline = false;
          assistantMsg.isStreaming = false;
          assistantMsg.statusText = '';
          if (assistantMsg.text.trim().isEmpty) {
            assistantMsg.text =
                'Falha na resposta ($err). Verifique a conexão ou toque no selo Gemma 4 acima e tente novamente.';
          }
          _isSending = false;
        });
        _saveActiveChatToHistory();
      },
      onDone: () {
        if (!mounted) return;
        setState(() {
          assistantMsg.isStreaming = false;
          assistantMsg.statusText = '';
          _isSending = false;
        });
        _saveActiveChatToHistory();
      },
    );
  }

  void _stopSpeaking() {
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
      onError: (_) {
        if (mounted) {
          setState(() => _speakingMessageId = null);
          _showNotice('Erro ao reproduzir áudio Hi-Fi.');
        }
      },
      onDone: () {
        _ttsPlayer.endTurn();
        if (mounted) {
          setState(() => _speakingMessageId = null);
        }
      },
    );
  }

  Future<void> _openLiveVoice() async {
    _stopSpeaking();
    await Navigator.of(context).push<List<ChatMessage>>(
      MaterialPageRoute<List<ChatMessage>>(
        builder: (BuildContext ctx) => ChatbotLiveScreen(
          settings: _settings,
          onSettingsChanged: _updateSettings,
          initialMessages: _activeChat.messages,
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

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_chatScroll.hasClients) {
        _chatScroll.animateTo(
          _chatScroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOut,
        );
      }
    });
  }

  void _showNotice(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(text, style: ChatbotType.subhead),
        backgroundColor: ChatbotColors.surfaceHighlight,
      ),
    );
  }

  void _showServerSettingsDialog() {
    final TextEditingController urlCtrl = TextEditingController(text: _settings.serverUrl);
    showDialog<void>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        backgroundColor: ChatbotColors.surfaceElevated,
        title: const Text('Motor Gemma 4 & Voz Fixa', style: ChatbotType.title),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                _gpuOnline
                    ? 'Status GPU: Online (${_healthInfo?.brain ?? "gemma-4-31B-it-uncensored-heretic-v2"})'
                    : (_wakingGpu ? 'Status GPU: Acordando...' : 'Status GPU: Em espera'),
                style: ChatbotType.caption.copyWith(
                  color: _gpuOnline ? ChatbotColors.activeGreen : ChatbotColors.thinkingAccent,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'Cérebro: llmfan46/gemma-4-31B-it-uncensored-heretic-v2-GGUF',
                style: ChatbotType.caption,
              ),
              const SizedBox(height: 4),
              const Text(
                'Ouvido: Qwen/Qwen3-ASR-1.7B',
                style: ChatbotType.caption,
              ),
              const SizedBox(height: 4),
              const Text(
                'Boca: Qwen/Qwen3-TTS-12Hz-1.7B-Base (PT-BR fixo)',
                style: ChatbotType.caption,
              ),
              const SizedBox(height: 14),
              TextField(
                controller: urlCtrl,
                style: ChatbotType.caption.copyWith(color: ChatbotColors.label),
                decoration: const InputDecoration(
                  labelText: 'Endpoint do servidor Modal',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () {
              Navigator.pop(ctx);
              unawaited(_ensureServerAwake(force: true));
            },
            child: const Text('Acordar GPU'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () {
              final String nextUrl = urlCtrl.text.trim();
              if (nextUrl.isNotEmpty && nextUrl != _settings.serverUrl) {
                _gpuOnline = false;
                _healthInfo = null;
                _updateSettings(_settings.copyWith(serverUrl: nextUrl));
                unawaited(_ensureServerAwake(force: true));
              }
              Navigator.pop(ctx);
            },
            child: const Text('Salvar'),
          ),
        ],
      ),
    ).then((_) => urlCtrl.dispose());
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
            // Barra superior estilo Grok: botão circular [=] à esquerda e Voz ao Vivo à direita
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
              child: Row(
                children: <Widget>[
                  _TopCircleButton(
                    tooltip: 'Menu e histórico',
                    onTap: () => _scaffoldKey.currentState?.openDrawer(),
                    child: const _TwoBarMenuGlyph(),
                  ),
                  Expanded(
                    child: Center(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: _ModelStatusPill(
                          label: hasMessages ? _activeChat.title : _gpuStatusLabel,
                          online: _gpuOnline,
                          waking: _wakingGpu,
                          onTap: _showServerSettingsDialog,
                        ),
                      ),
                    ),
                  ),
                  if (hasMessages)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: _TopCircleButton(
                        tooltip: 'Nova conversa',
                        onTap: _startNewConversation,
                        child: const Icon(Icons.edit_square, size: 19, color: ChatbotColors.label),
                      ),
                    ),
                  _TopCircleButton(
                    tooltip: 'Conversar em tempo real',
                    onTap: _openLiveVoice,
                    child: const Icon(Icons.graphic_eq_rounded, size: 22, color: ChatbotColors.label),
                  ),
                ],
              ),
            ),

            // Área principal: estado vazio estilo Grok OU conversa ativa
            Expanded(
              child: hasMessages ? _buildMessageList() : _buildGrokEmptyState(),
            ),

            // Compositor Grok inferior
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
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGrokEmptyState() {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        return SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                SizedBox(
                  height: (constraints.maxHeight * 0.42).clamp(110.0, 260.0),
                  child: const Center(
                    child: ChatbotEmblem(size: 76, color: ChatbotColors.tertiary),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      _ActionChipPill(
                        icon: Icons.bolt_rounded,
                        label: 'Gemma 4 31B Heretic • Livre de censura',
                        highlighted: true,
                        onTap: () => unawaited(
                          _sendMessage('Apresente suas capacidades com objetividade total.'),
                        ),
                      ),
                      const SizedBox(height: 8),
                      _ActionChipPill(
                        icon: Icons.psychology_outlined,
                        label: 'Analisar ideia com Cadeia de Pensamento',
                        onTap: () {
                          _updateSettings(_settings.copyWith(mode: ChatMode.thinking));
                          _controller.text = 'Pense passo a passo e me explique: ';
                          _controller.selection =
                              TextSelection.collapsed(offset: _controller.text.length);
                        },
                      ),
                      const SizedBox(height: 8),
                      _ActionChipPill(
                        icon: Icons.image_outlined,
                        label: 'Analisar uma foto ou arquivo',
                        onTap: () => unawaited(_pickImage(ImageSource.gallery)),
                      ),
                      const SizedBox(height: 8),
                      _ActionChipPill(
                        icon: Icons.graphic_eq_rounded,
                        label: 'Bate-papo por voz em tempo real',
                        onTap: _openLiveVoice,
                      ),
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
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      itemCount: _activeChat.messages.length,
      itemBuilder: (BuildContext context, int index) {
        final ChatMessage msg = _activeChat.messages[index];
        return ChatMessageBubble(
          message: msg,
          isSpeakingThis: _speakingMessageId == msg.id,
          onSpeakTap: msg.isUser ? null : () => _toggleSpeakMessage(msg),
        );
      },
    );
  }

  Widget _buildDrawer() {
    final bool isClara = _settings.voice != 'male';

    return Drawer(
      backgroundColor: ChatbotColors.surface,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  const ChatbotEmblem(size: 32, color: ChatbotColors.label),
                  const SizedBox(width: 10),
                  const Expanded(child: Text('Chatbot', style: ChatbotType.display)),
                  IconButton(
                    tooltip: 'Configurações do servidor',
                    onPressed: _showServerSettingsDialog,
                    icon: const Icon(Icons.tune_rounded, color: ChatbotColors.secondary),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              SizedBox(
                height: 46,
                child: FilledButton.icon(
                  onPressed: _startNewConversation,
                  style: FilledButton.styleFrom(
                    backgroundColor: ChatbotColors.pillWhite,
                    foregroundColor: ChatbotColors.pillInk,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(23),
                    ),
                  ),
                  icon: const Icon(Icons.add_rounded),
                  label: const Text('Nova conversa'),
                ),
              ),
              const SizedBox(height: 16),
              const Text('VOZ FIXA NA SESSÃO', style: ChatbotType.caption),
              const SizedBox(height: 8),
              Row(
                children: <Widget>[
                  Expanded(
                    child: _VoiceToggleCard(
                      label: 'Clara (Fem)',
                      selected: isClara,
                      onTap: () => _updateSettings(_settings.copyWith(voice: 'fem')),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _VoiceToggleCard(
                      label: 'Lucas (Masc)',
                      selected: !isClara,
                      onTap: () => _updateSettings(_settings.copyWith(voice: 'male')),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              const Text('HISTÓRICO', style: ChatbotType.caption),
              const SizedBox(height: 8),
              Expanded(
                child: _history.isEmpty
                    ? const Align(
                        alignment: Alignment.topLeft,
                        child: Text(
                          'Suas conversas aparecerão aqui.',
                          style: ChatbotType.caption,
                        ),
                      )
                    : ListView.builder(
                        itemCount: _history.length,
                        itemBuilder: (BuildContext ctx, int idx) {
                          final ChatConversation conv = _history[idx];
                          final bool current = conv.id == _activeChat.id;
                          return ListTile(
                            contentPadding: const EdgeInsets.symmetric(horizontal: 10),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                            tileColor: current ? ChatbotColors.surfaceHighlight : null,
                            title: Text(
                              conv.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: ChatbotType.subhead,
                            ),
                            trailing: IconButton(
                              onPressed: () => _deleteConversation(conv.id),
                              icon: const Icon(
                                Icons.delete_outline_rounded,
                                size: 18,
                                color: ChatbotColors.tertiary,
                              ),
                            ),
                            onTap: () => _openConversation(conv),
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
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(24),
        child: Container(
          width: kMinTouchTarget,
          height: kMinTouchTarget,
          decoration: BoxDecoration(
            color: ChatbotColors.surfaceElevated,
            shape: BoxShape.circle,
            border: Border.all(color: ChatbotColors.hairline),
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
  });

  final String label;
  final bool online;
  final bool waking;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final Color dotColor = online
        ? ChatbotColors.activeGreen
        : (waking ? ChatbotColors.thinkingAccent : ChatbotColors.secondary);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(18),
      child: Container(
        constraints: const BoxConstraints(maxWidth: 230, minHeight: 34),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: ChatbotColors.surfaceElevated,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: ChatbotColors.hairline),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
            ),
            const SizedBox(width: 7),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ChatbotType.caption.copyWith(
                  color: ChatbotColors.label,
                  fontWeight: FontWeight.w500,
                ),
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
          height: 2.0,
          decoration: BoxDecoration(
            color: ChatbotColors.label,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(height: 5),
        Container(
          width: 17,
          height: 2.0,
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
    this.highlighted = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: highlighted ? const Color(0xFF0A274A) : ChatbotColors.surfaceElevated,
      borderRadius: BorderRadius.circular(22),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(22),
        child: Container(
          constraints: const BoxConstraints(minHeight: kMinTouchTarget),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(22),
            border: Border.all(
              color: highlighted ? const Color(0xFF1F6FEB) : ChatbotColors.hairline,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                icon,
                size: 18,
                color: highlighted ? ChatbotColors.thinkingAccent : ChatbotColors.secondary,
              ),
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  label,
                  style: ChatbotType.subhead.copyWith(
                    color: highlighted ? ChatbotColors.thinkingAccent : ChatbotColors.body,
                  ),
                ),
              ),
            ],
          ),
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
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        constraints: const BoxConstraints(minHeight: kMinTouchTarget),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        decoration: BoxDecoration(
          color: selected ? ChatbotColors.pillWhite : ChatbotColors.surfaceElevated,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected ? ChatbotColors.pillWhite : ChatbotColors.hairline,
          ),
        ),
        alignment: Alignment.center,
        child: Text(
          label,
          style: ChatbotType.caption.copyWith(
            color: selected ? ChatbotColors.pillInk : ChatbotColors.label,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}
