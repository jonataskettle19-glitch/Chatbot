import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/cupertino.dart' show CupertinoActivityIndicator;
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:record/record.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../audio/hifi_pcm_player.dart';
import '../models/chat_models.dart';
import '../services/chatbot_api.dart';
import '../theme/chatbot_motion.dart';
import '../theme/chatbot_tokens.dart';
import '../widgets/chatbot_emblem.dart';
import '../widgets/spring_pressable.dart';

/// Tela de conversa por voz em tempo real (Full-Duplex Hi-Fi Media Audio, sem chiado de ligação).
class ChatbotLiveScreen extends StatefulWidget {
  const ChatbotLiveScreen({
    super.key,
    required this.settings,
    required this.onSettingsChanged,
    this.initialMessages = const <ChatMessage>[],
    this.onMessagesSynced,
  });

  final ChatbotSettings settings;
  final ValueChanged<ChatbotSettings> onSettingsChanged;
  final List<ChatMessage> initialMessages;
  final ValueChanged<List<ChatMessage>>? onMessagesSynced;

  @override
  State<ChatbotLiveScreen> createState() => _ChatbotLiveScreenState();
}

class _ChatbotLiveScreenState extends State<ChatbotLiveScreen>
    with SingleTickerProviderStateMixin {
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

  bool _disposed = false;
  bool _connected = false;
  bool _connecting = true;
  bool _paused = false;
  bool _aiTurnActive = false;
  bool _thinkingExpanded = false;
  bool _hasError = false;

  int _elapsedSeconds = 0;
  int _activeTurnId = -1;
  int _lastTurnId = 0;
  double _voiceLevel = 0.0;
  String _statusText = 'Acordando Gemma 4 31B...';
  String _liveThinking = '';

  Uint8List? _pendingImageBytes;
  String _pendingImageMime = 'image/jpeg';

  // Anel circular de ~180 ms para pré-rolagem de barge-in instantâneo sem captar eco do alto-falante.
  final List<Uint8List> _bargePreRoll = <Uint8List>[];
  int _bargePreRollBytes = 0;
  int _consecutiveBargeSamples = 0;
  DateTime _lastBargeAt = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    _settings = widget.settings;
    _messages = List<ChatMessage>.from(widget.initialMessages);
    _pulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    )..repeat(reverse: true);
    _textController.addListener(() {
      if (mounted) setState(() {});
    });
    unawaited(_bootSession());
  }

  @override
  void dispose() {
    _disposed = true;
    _clockTimer?.cancel();
    _pingTimer?.cancel();
    _wsSub?.cancel();
    _micSub?.cancel();
    unawaited(_shutdownAudioAndSocket());
    _pulseCtrl.dispose();
    _textController.dispose();
    _transcriptScroll.dispose();
    super.dispose();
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
        _statusText = 'Permita o acesso ao microfone nas configurações do Android.';
      });
      return;
    }

    if (!ChatbotApiClient.isConfiguredUrl(_settings.serverUrl)) {
      setState(() {
        _connecting = false;
        _hasError = true;
        _statusText = 'Configure a URL na nuvem (Render, VPS ou Kaggle) antes da voz ao vivo.';
      });
      return;
    }

    setState(() {
      _connecting = true;
      _hasError = false;
      _statusText = 'Conectando ao servidor na nuvem...';
    });

    final bool awake = await ChatbotApiClient.wakeServer(
      _settings.serverUrl,
      shouldContinue: () => !_disposed && mounted,
      onStatus: (String s) {
        if (mounted) {
          setState(() => _statusText = s);
        }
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
            ? 'Voz indisponível agora. Motivo: $reason'
            : 'GPU indisponível no momento em ${_settings.serverUrl}. Motivo: GPU Kaggle desligada ou na fila. Toque em Reconectar.';
      });
      return;
    }

    final Uri wsUri = ChatbotApiClient.buildEndpointUri(_settings.serverUrl, websocket: true);
    try {
      final WebSocketChannel ch = WebSocketChannel.connect(wsUri);
      _channel = ch;
      _wsSub = ch.stream.listen(
        _onServerMessage,
        onError: (Object err) => _handleDisconnect(
          ChatbotApiClient.explainError(err, serverUrl: _settings.serverUrl),
        ),
        onDone: () => _handleDisconnect('Sessão de voz encerrada pelo servidor.'),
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
    if (mounted && (uiLevel - _voiceLevel).abs() > 0.06) {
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

    // Durante fala da IA: guarda pré-rolagem e interrompe em <60ms quando detectar voz humana real.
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
        unawaited(_startMicCapture());
        break;

      case 'status':
        final String s = '${msg['text'] ?? ''}';
        if (s.isNotEmpty) {
          setState(() => _statusText = s);
        }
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
            _liveThinking += tDelta;
            final ChatMessage? target = _findAssistantTurn(turnId);
            if (target != null) {
              target.thinking = _liveThinking;
            }
          });
        }
        break;

      case 'model_subtitle':
        if (turnId != _activeTurnId) return;
        final String sub = '${msg['text'] ?? ''}';
        setState(() {
          final ChatMessage? target = _findAssistantTurn(turnId);
          if (target != null) {
            target.text = sub;
          }
          _statusText = 'Respondendo...';
        });
        _scrollToBottom();
        break;

      case 'audio_chunk':
        if (turnId != _activeTurnId) return;
        final String b64 = '${msg['data'] ?? ''}';
        if (b64.isEmpty) return;
        final Uint8List pcm = base64Decode(b64);
        _player.add(pcm);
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
          if (target != null) {
            target.isStreaming = false;
          }
          _statusText = 'Ouvindo você';
        });
        widget.onMessagesSynced?.call(List<ChatMessage>.from(_messages));
        break;

      case 'turn_complete':
        if (turnId == _activeTurnId) {
          _player.endTurn();
        }
        setState(() {
          _aiTurnActive = false;
          final ChatMessage? target = _findAssistantTurn(turnId);
          if (target != null) {
            target.isStreaming = false;
          }
          _statusText = _paused ? 'Microfone pausado' : 'Ouvindo você';
        });
        widget.onMessagesSynced?.call(List<ChatMessage>.from(_messages));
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
          curve: Curves.easeOut,
        );
      }
    });
  }

  void _selectFixedVoice(String newVoice) {
    if (_settings.voice == newVoice) return;
    final ChatbotSettings updated = _settings.copyWith(voice: newVoice);
    setState(() => _settings = updated);
    widget.onSettingsChanged(updated);
    unawaited(updated.save());
    if (_connected) {
      _sendJson(<String, Object?>{'type': 'config_update', 'voice': newVoice});
    }
  }

  void _toggleThinkingMode() {
    final ChatMode nextMode =
        _settings.mode == ChatMode.thinking ? ChatMode.fast : ChatMode.thinking;
    final ChatbotSettings updated = _settings.copyWith(mode: nextMode);
    setState(() => _settings = updated);
    widget.onSettingsChanged(updated);
    unawaited(updated.save());
    if (_connected) {
      _sendJson(<String, Object?>{
        'type': 'config_update',
        'thinking': nextMode == ChatMode.thinking,
      });
    }
  }

  Future<void> _pickImage(ImageSource source) async {
    try {
      final XFile? file = await _picker.pickImage(
        source: source,
        maxWidth: 1600,
        imageQuality: 84,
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

  void _sendInlineMessage() {
    final String text = _textController.text.trim();
    if (!_connected || (text.isEmpty && _pendingImageBytes == null)) return;
    _activeTurnId = -1;
    _player.flushImmediate();
    _sendJson(<String, Object?>{'type': 'barge_in', 'turn_id': _lastTurnId});
    _sendJson(<String, Object?>{
      'type': 'user_transcript',
      'text': text.isNotEmpty ? text : 'O que você vê nesta imagem?',
      if (_pendingImageBytes != null) 'image_b64': base64Encode(_pendingImageBytes!),
      if (_pendingImageBytes != null) 'image_mime': _pendingImageMime,
      'speak': true,
      'voice': _settings.voice,
      'thinking': _settings.mode == ChatMode.thinking,
    });
    setState(() {
      _textController.clear();
      _pendingImageBytes = null;
    });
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
          padding: const EdgeInsets.only(bottom: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              const HigSheetGrabber(),
              ListTile(
                minTileHeight: 50,
                leading: const Icon(Icons.photo_camera_outlined, color: ChatbotColors.label),
                title: const Text('Câmera', style: ChatbotType.subhead),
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
            ],
          ),
        ),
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
    final bool isThinking = _settings.mode == ChatMode.thinking;
    final bool isClara = _settings.voice != 'male';
    final bool reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    final bool hasDraft = _textController.text.trim().isNotEmpty || _pendingImageBytes != null;

    return Scaffold(
      backgroundColor: ChatbotColors.background,
      body: SafeArea(
        child: Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 4),
              child: Row(
                children: <Widget>[
                  Tooltip(
                    message: 'Voltar ao chat',
                    child: SpringPressable(
                      onTap: () => Navigator.of(context).pop(_messages),
                      hapticStyle: HigHaptic.light,
                      semanticLabel: 'Voltar ao chat',
                      child: Container(
                        width: kMinTouchTarget,
                        height: kMinTouchTarget,
                        decoration: BoxDecoration(
                          color: ChatbotColors.glassFill,
                          shape: BoxShape.circle,
                          border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                        ),
                        alignment: Alignment.center,
                        child: const Icon(
                          Icons.arrow_back_ios_new_rounded,
                          size: 17,
                          color: ChatbotColors.label,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      children: <Widget>[
                        const Text('Modo Voz ao Vivo', style: ChatbotType.title),
                        const SizedBox(height: 2),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: <Widget>[
                            if (_connecting) ...<Widget>[
                              CupertinoActivityIndicator(
                                radius: 5.5,
                                color: ChatbotColors.thinkingAccent,
                                animating: !reduceMotion,
                              ),
                              const SizedBox(width: 6),
                            ],
                            Flexible(
                              child: Text(
                                _statusText,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: ChatbotType.caption.copyWith(
                                  color: _hasError
                                      ? ChatbotColors.danger
                                      : (_connected
                                          ? ChatbotColors.activeGreen
                                          : ChatbotColors.secondary),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  Container(
                    constraints: const BoxConstraints(minHeight: 32),
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                    decoration: BoxDecoration(
                      color: ChatbotColors.glassFill,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                    ),
                    alignment: Alignment.center,
                    child: Text(
                      _formatClock(_elapsedSeconds),
                      style: ChatbotType.caption.copyWith(
                        color: ChatbotColors.label,
                        fontWeight: FontWeight.w500,
                        fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ],
              ),
            ),

            // Controles explícitos: Voz fixa travada (nunca alterna sozinha) + Modo Pensar
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
              child: Center(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  physics: ChatbotMotion.scrollPhysics,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      _VoiceChip(
                        label: 'Voz Clara (Fixa)',
                        selected: isClara,
                        onTap: () => _selectFixedVoice('fem'),
                      ),
                      const SizedBox(width: 8),
                      _VoiceChip(
                        label: 'Voz Lucas (Fixa)',
                        selected: !isClara,
                        onTap: () => _selectFixedVoice('male'),
                      ),
                      const SizedBox(width: 8),
                      _VoiceChip(
                        label: isThinking ? 'Pensar Ativo' : 'Rápido',
                        icon: isThinking ? Icons.psychology_outlined : Icons.bolt_rounded,
                        selected: isThinking,
                        accentColor: ChatbotColors.thinkingAccent,
                        onTap: _toggleThinkingMode,
                      ),
                    ],
                  ),
                ),
              ),
            ),

            // Orbe Reativo OLED com anéis translúcidos concêntricos (respeita Reduzir Movimento)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: AnimatedBuilder(
                animation: _pulseCtrl,
                builder: (BuildContext context, _) {
                  final double pulse = reduceMotion ? 0.0 : _pulseCtrl.value;
                  final double level = reduceMotion ? 0.0 : _voiceLevel;
                  final double scale = 1.0 +
                      (pulse * 0.035) +
                      (level * 0.13) +
                      (_aiTurnActive && !reduceMotion ? 0.04 : 0.0);
                  final Color auraColor = _hasError
                      ? ChatbotColors.danger
                      : (_aiTurnActive
                          ? ChatbotColors.label
                          : (_connected
                              ? ChatbotColors.thinkingAccent
                              : ChatbotColors.systemBlue));
                  return SizedBox(
                    width: 142,
                    height: 142,
                    child: Stack(
                      alignment: Alignment.center,
                      children: <Widget>[
                        Transform.scale(
                          scale: 1.0 + (pulse * 0.08) + (level * 0.18),
                          child: Container(
                            width: 132,
                            height: 132,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              gradient: RadialGradient(
                                colors: <Color>[
                                  auraColor.withAlpha(_connected || _aiTurnActive ? 44 : 22),
                                  auraColor.withAlpha(10),
                                  Colors.transparent,
                                ],
                                stops: const <double>[0.2, 0.65, 1.0],
                              ),
                            ),
                          ),
                        ),
                        Transform.scale(
                          scale: scale,
                          child: Container(
                            width: 112,
                            height: 112,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: ChatbotColors.surface,
                              border: Border.all(
                                color: auraColor.withAlpha(_connected ? 95 : 48),
                                width: 0.75,
                              ),
                              boxShadow: <BoxShadow>[
                                BoxShadow(
                                  color: auraColor.withAlpha(_connected ? 38 : 16),
                                  blurRadius: 28,
                                  spreadRadius: 2,
                                ),
                              ],
                            ),
                            alignment: Alignment.center,
                            child: ChatbotEmblem(
                              size: 74,
                              color: auraColor,
                              luminous: true,
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),

            // Transcrição ao vivo + Cadeia de pensamento
            Expanded(
              child: Container(
                margin: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                padding: const EdgeInsets.all(14),
                decoration: ShapeDecoration(
                  color: ChatbotColors.surface,
                  shape: higSquircle(
                    22,
                    side: const BorderSide(color: ChatbotColors.hairline, width: 0.5),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    if (_liveThinking.isNotEmpty) ...<Widget>[
                      SpringPressable(
                        onTap: () => setState(() => _thinkingExpanded = !_thinkingExpanded),
                        pressedScale: 0.98,
                        expandWidth: true,
                        hapticStyle: HigHaptic.selection,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Row(
                            children: <Widget>[
                              const Icon(
                                Icons.psychology_outlined,
                                size: 16,
                                color: ChatbotColors.thinkingAccent,
                              ),
                              const SizedBox(width: 6),
                              const Expanded(
                                child: Text(
                                  'Cadeia de pensamento',
                                  style: ChatbotType.caption,
                                ),
                              ),
                              AnimatedRotation(
                                turns: _thinkingExpanded ? 0.5 : 0.0,
                                duration: ChatbotMotion.microDuration,
                                curve: ChatbotMotion.smooth,
                                child: const Icon(
                                  Icons.expand_more_rounded,
                                  size: 18,
                                  color: ChatbotColors.secondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      AnimatedSize(
                        duration: ChatbotMotion.layoutDuration,
                        curve: ChatbotMotion.smooth,
                        alignment: Alignment.topCenter,
                        child: _thinkingExpanded
                            ? ConstrainedBox(
                                constraints: const BoxConstraints(maxHeight: 110),
                                child: SingleChildScrollView(
                                  physics: ChatbotMotion.scrollPhysics,
                                  padding: const EdgeInsets.only(bottom: 8),
                                  child: Text(
                                    _liveThinking,
                                    style: ChatbotType.caption.copyWith(fontStyle: FontStyle.italic),
                                  ),
                                ),
                              )
                            : const SizedBox.shrink(),
                      ),
                      const Divider(color: ChatbotColors.hairline, height: 12, thickness: 0.5),
                    ],
                    Expanded(
                      child: _messages.isEmpty
                          ? Center(
                              child: Text(
                                _connecting
                                    ? 'Preparando áudio de alta definição...'
                                    : 'Fale naturalmente. Se interromper no meio, eu paro na hora.',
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
                                        m.isUser ? 'Você' : 'Chatbot',
                                        style: ChatbotType.caption.copyWith(
                                          color: m.isUser
                                              ? ChatbotColors.thinkingAccent
                                              : ChatbotColors.label,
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
                    ),
                  ],
                ),
              ),
            ),

            if (_pendingImageBytes != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                child: Container(
                  padding: const EdgeInsets.fromLTRB(8, 6, 4, 6),
                  decoration: ShapeDecoration(
                    color: ChatbotColors.surfaceElevated,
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
                          width: 44,
                          height: 44,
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
                        child: const Icon(
                          Icons.close_rounded,
                          size: 18,
                          color: ChatbotColors.secondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),

            // Barra inferior: Enviar foto/texto + Pausar/Reconectar + Encerrar
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
              child: Column(
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Tooltip(
                        message: 'Anexar foto',
                        child: SpringPressable(
                          onTap: _openAttachmentSheet,
                          hapticStyle: HigHaptic.light,
                          semanticLabel: 'Anexar foto',
                          child: Container(
                            width: kMinTouchTarget,
                            height: kMinTouchTarget,
                            decoration: BoxDecoration(
                              color: ChatbotColors.surfaceElevated,
                              shape: BoxShape.circle,
                              border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                            ),
                            alignment: Alignment.center,
                            child: const Icon(
                              Icons.add_photo_alternate_outlined,
                              size: 20,
                              color: ChatbotColors.label,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          controller: _textController,
                          style: ChatbotType.subhead.copyWith(fontWeight: FontWeight.w400),
                          textInputAction: TextInputAction.send,
                          onSubmitted: (_) => _sendInlineMessage(),
                          decoration: InputDecoration(
                            hintText: 'Enviar mensagem na voz ao vivo...',
                            hintStyle: ChatbotType.footnote,
                            filled: true,
                            fillColor: ChatbotColors.surfaceElevated,
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 15,
                              vertical: 12,
                            ),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(22),
                              borderSide: const BorderSide(
                                color: ChatbotColors.hairline,
                                width: 0.5,
                              ),
                            ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(22),
                              borderSide: const BorderSide(
                                color: ChatbotColors.hairline,
                                width: 0.5,
                              ),
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(22),
                              borderSide: const BorderSide(
                                color: ChatbotColors.specular,
                                width: 0.8,
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Tooltip(
                        message: 'Enviar mensagem',
                        child: SpringPressable(
                          onTap: _connected && hasDraft ? _sendInlineMessage : null,
                          enabled: _connected && hasDraft,
                          hapticStyle: HigHaptic.medium,
                          semanticLabel: 'Enviar mensagem',
                          child: Container(
                            width: kMinTouchTarget,
                            height: kMinTouchTarget,
                            decoration: const BoxDecoration(
                              color: ChatbotColors.pillWhite,
                              shape: BoxShape.circle,
                            ),
                            alignment: Alignment.center,
                            child: const Icon(
                              Icons.arrow_upward_rounded,
                              color: ChatbotColors.pillInk,
                              size: 20,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: SpringPressable(
                          expandWidth: true,
                          hapticStyle: HigHaptic.light,
                          onTap: _hasError
                              ? () => unawaited(_bootSession())
                              : () {
                                  setState(() {
                                    _paused = !_paused;
                                    _statusText =
                                        _paused ? 'Microfone pausado' : 'Ouvindo você';
                                  });
                                },
                          child: Container(
                            width: double.infinity,
                            height: 48,
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            decoration: BoxDecoration(
                              color: ChatbotColors.surfaceElevated,
                              borderRadius: BorderRadius.circular(24),
                              border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: <Widget>[
                                Icon(
                                  _hasError
                                      ? Icons.refresh_rounded
                                      : (_paused ? Icons.mic_rounded : Icons.pause_rounded),
                                  color: ChatbotColors.label,
                                  size: 18,
                                ),
                                const SizedBox(width: 8),
                                Flexible(
                                  child: Text(
                                    _hasError
                                        ? 'Reconectar'
                                        : (_paused ? 'Retomar microfone' : 'Pausar microfone'),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: ChatbotType.subhead,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      SpringPressable(
                        hapticStyle: HigHaptic.medium,
                        onTap: () => Navigator.of(context).pop(_messages),
                        semanticLabel: 'Encerrar',
                        child: Container(
                          height: 48,
                          padding: const EdgeInsets.symmetric(horizontal: 18),
                          decoration: BoxDecoration(
                            color: ChatbotColors.danger.withAlpha(38),
                            borderRadius: BorderRadius.circular(24),
                            border: Border.all(
                              color: ChatbotColors.danger.withAlpha(110),
                              width: 0.6,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              const Icon(
                                Icons.call_end_rounded,
                                size: 18,
                                color: ChatbotColors.danger,
                              ),
                              const SizedBox(width: 7),
                              Text(
                                'Encerrar',
                                style: ChatbotType.subhead.copyWith(
                                  color: ChatbotColors.danger,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _VoiceChip extends StatelessWidget {
  const _VoiceChip({
    required this.label,
    required this.selected,
    required this.onTap,
    this.icon,
    this.accentColor = ChatbotColors.label,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final IconData? icon;
  final Color accentColor;

  @override
  Widget build(BuildContext context) {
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
          color: selected ? accentColor.withAlpha(28) : ChatbotColors.glassFill,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: selected ? accentColor.withAlpha(130) : ChatbotColors.hairline,
            width: 0.6,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (icon != null) ...<Widget>[
              Icon(icon, size: 15, color: selected ? accentColor : ChatbotColors.secondary),
              const SizedBox(width: 5),
            ],
            Text(
              label,
              style: ChatbotType.caption.copyWith(
                color: selected ? ChatbotColors.label : ChatbotColors.secondary,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
