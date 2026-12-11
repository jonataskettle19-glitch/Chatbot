import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:record/record.dart';

import '../audio/hifi_pcm_player.dart';
import '../models/chat_models.dart';
import '../services/chatbot_api.dart';
import '../theme/chatbot_tokens.dart';
import '../widgets/spring_pressable.dart';

/// Modo Ao Vivo puro (estilo Gemini Live / Grok Live):
/// - Conversa em tempo real por voz + câmera ao vivo sobre `wss://.../ws/live`.
/// - Cérebro rápido 26B-A4B sem censura + Visão + Voz expressiva `gpt-4o-mini-tts`.
/// - Barge-in instantâneo (0 ms): fale a qualquer momento para interromper a IA.
class ChatbotLiveScreen extends StatefulWidget {
  const ChatbotLiveScreen({
    super.key,
    required this.settings,
    required this.onSettingsChanged,
    this.startWithCamera = false,
  });

  final ChatbotSettings settings;
  final ValueChanged<ChatbotSettings> onSettingsChanged;
  final bool startWithCamera;

  @override
  State<ChatbotLiveScreen> createState() => _ChatbotLiveScreenState();
}

class _ChatbotLiveScreenState extends State<ChatbotLiveScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final AudioRecorder _recorder = AudioRecorder();
  final HiFiStreamPlayer _player = HiFiStreamPlayer(sampleRate: 24000);
  final List<ChatMessage> _sessionMessages = <ChatMessage>[];

  late ChatbotSettings _settings;
  late AnimationController _orbCtrl;

  WebSocket? _ws;
  StreamSubscription<dynamic>? _wsSub;
  StreamSubscription<Uint8List>? _micSub;
  CameraController? _cameraCtrl;
  List<CameraDescription> _cameras = <CameraDescription>[];
  Timer? _cameraFrameTimer;

  bool _connected = false;
  bool _micMuted = false;
  bool _cameraOn = false;
  bool _capturingFrame = false;
  int _cameraIndex = 0;
  double _micLevel = 0.08;
  String _statusText = 'Conectando modo ao vivo...';
  String _userSubtitle = '';
  String _modelSubtitle = '';
  int _activeTurnId = 0;
  int _minAcceptedTurnId = 0;
  DateTime _lastBargeIn = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastSpeechTx = DateTime.fromMillisecondsSinceEpoch(0);
  final List<Uint8List> _preRollChunks = <Uint8List>[];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _settings = widget.settings;
    _orbCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2400),
    )..repeat(reverse: true);
    unawaited(_startLiveSession());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.detached) {
      unawaited(_closeLiveSession(popScreen: false));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _orbCtrl.dispose();
    _cameraFrameTimer?.cancel();
    _micSub?.cancel();
    _wsSub?.cancel();
    unawaited(_stopCamera());
    unawaited(_recorder.dispose());
    unawaited(_player.dispose());
    unawaited(_ws?.close());
    super.dispose();
  }

  void _sendWs(Map<String, Object?> payload) {
    final WebSocket? ws = _ws;
    if (ws == null || ws.readyState != WebSocket.open) return;
    try {
      ws.add(jsonEncode(payload));
    } catch (_) {}
  }

  Future<void> _startLiveSession() async {
    _player.warmUp();
    try {
      final Uri uri = ChatbotApiClient.buildEndpointUri(
        _settings.serverUrl,
        websocket: true,
        httpPath: '/ws/live',
      );
      final WebSocket ws = await WebSocket.connect(uri.toString()).timeout(const Duration(seconds: 20));
      if (!mounted) {
        await ws.close();
        return;
      }
      _ws = ws;
      _wsSub = ws.listen(
        _onWsEvent,
        onError: (_) {
          if (mounted) setState(() => _statusText = 'Conexão perdida — toque para reconectar');
        },
        onDone: () {
          if (mounted) {
            setState(() {
              _connected = false;
              _statusText = 'Sessão encerrada';
            });
          }
        },
      );
      _sendWs(<String, Object?>{'type': 'auth'});
      _sendWs(<String, Object?>{
        'type': 'start_live',
        'voice': _settings.voice,
        'thinking': false,
        if (_settings.customSystemPrompt.isNotEmpty) 'system_prompt': _settings.customSystemPrompt,
      });
      await _startMicStream();
      if (widget.startWithCamera) {
        unawaited(_toggleCamera());
      }
    } catch (err) {
      if (mounted) {
        setState(() => _statusText = ChatbotApiClient.explainError(err));
      }
    }
  }

  void _onWsEvent(dynamic raw) {
    if (!mounted || raw is! String) return;
    Map<String, dynamic> ev;
    try {
      ev = (jsonDecode(raw) as Map).cast<String, dynamic>();
    } catch (_) {
      return;
    }
    final String type = '${ev['type'] ?? ''}';
    final int tid = (ev['turn_id'] as num?)?.toInt() ?? 0;
    if (tid > 0 && tid < _minAcceptedTurnId) return;

    switch (type) {
      case 'ready':
      case 'live_started':
        setState(() {
          _connected = true;
          _statusText = 'Ouvindo você';
        });
        break;
      case 'status':
        setState(() => _statusText = '${ev['text'] ?? 'Ouvindo você'}');
        break;
      case 'turn_started':
        _activeTurnId = tid;
        setState(() {
          _modelSubtitle = '';
          _statusText = 'Respondendo...';
        });
        break;
      case 'user_subtitle':
        setState(() => _userSubtitle = '${ev['text'] ?? ''}');
        break;
      case 'model_subtitle':
        setState(() => _modelSubtitle = '${ev['text'] ?? ''}');
        break;
      case 'audio_chunk':
        final String b64 = '${ev['data'] ?? ''}';
        if (b64.isNotEmpty) {
          setState(() => _statusText = 'Falando...');
          _player.add(base64Decode(b64));
        }
        break;
      case 'interrupted':
        _player.flushImmediate();
        setState(() => _statusText = 'Ouvindo você');
        break;
      case 'turn_complete':
        _player.endTurn();
        final String u = '${ev['user_text'] ?? ''}'.trim();
        final String r = '${ev['reply'] ?? ''}'.trim();
        if (u.isNotEmpty) {
          _sessionMessages.add(ChatMessage(
            id: 'live-u-${DateTime.now().microsecondsSinceEpoch}',
            isUser: true,
            text: u,
          ));
        }
        if (r.isNotEmpty) {
          _sessionMessages.add(ChatMessage(
            id: 'live-a-${DateTime.now().microsecondsSinceEpoch}',
            isUser: false,
            text: r,
          ));
        }
        setState(() => _statusText = 'Ouvindo você');
        break;
      case 'live_stopped':
        setState(() {
          _connected = false;
          _statusText = '${ev['message'] ?? 'Modo ao vivo pausado'}';
        });
        break;
      case 'error':
        setState(() => _statusText = '${ev['message'] ?? 'Erro no modo ao vivo'}');
        break;
    }
  }

  Future<void> _startMicStream() async {
    final bool ok = await _recorder.hasPermission();
    if (!ok || !mounted) {
      if (mounted) setState(() => _statusText = 'Permita o microfone para conversar ao vivo.');
      return;
    }
    final Stream<Uint8List> stream = await _recorder.startStream(
      const RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: 16000,
        numChannels: 1,
        autoGain: true,
        echoCancel: true,
        noiseSuppress: true,
        androidConfig: AndroidRecordConfig(
          audioSource: AndroidAudioSource.voiceCommunication,
          audioManagerMode: AudioManagerMode.modeInCommunication,
        ),
      ),
    );
    _micSub = stream.listen((Uint8List pcm) {
      if (!mounted || _micMuted || pcm.isEmpty) return;
      final PcmChunkStats stats = measurePcmChunk(pcm);
      final double level = (stats.rms * 14.0).clamp(0.08, 1.0);
      if ((level - _micLevel).abs() > 0.04) {
        setState(() => _micLevel = level);
      }
      // Barge-in 0ms: interrompe fala da IA instantaneamente quando o usuário começa a falar.
      if (_player.isSpeaking &&
          isVoiceBargeInChunk(stats) &&
          DateTime.now().difference(_lastBargeIn) > const Duration(milliseconds: 450)) {
        _lastBargeIn = DateTime.now();
        _minAcceptedTurnId = _activeTurnId + 1;
        _player.flushImmediate();
        _sendWs(<String, Object?>{'type': 'barge_in'});
        setState(() => _statusText = 'Ouvindo você');
      }
      // Energy gate com pre-roll (~240 ms) e hangover (520 ms): evita saturar WS com silêncio puro
      final DateTime now = DateTime.now();
      final bool hasVoice = stats.rms >= 0.018;
      if (hasVoice) {
        if (now.difference(_lastSpeechTx) > const Duration(milliseconds: 520)) {
          for (final Uint8List pre in _preRollChunks) {
            _sendWs(<String, Object?>{'type': 'audio_chunk', 'data': base64Encode(pre)});
          }
          _preRollChunks.clear();
        }
        _lastSpeechTx = now;
        _sendWs(<String, Object?>{'type': 'audio_chunk', 'data': base64Encode(pcm)});
      } else if (now.difference(_lastSpeechTx) <= const Duration(milliseconds: 520)) {
        _sendWs(<String, Object?>{'type': 'audio_chunk', 'data': base64Encode(pcm)});
      } else {
        _preRollChunks.add(pcm);
        if (_preRollChunks.length > 6) _preRollChunks.removeAt(0);
      }
    });
  }

  Future<void> _toggleCamera() async {
    if (_cameraOn) {
      await _stopCamera();
      return;
    }
    try {
      if (_cameras.isEmpty) _cameras = await availableCameras();
      if (_cameras.isEmpty) return;
      final CameraController ctrl = CameraController(
        _cameras[_cameraIndex % _cameras.length],
        ResolutionPreset.medium,
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.jpeg,
      );
      await ctrl.initialize();
      if (!mounted) {
        await ctrl.dispose();
        return;
      }
      setState(() {
        _cameraCtrl = ctrl;
        _cameraOn = true;
      });
      _cameraFrameTimer?.cancel();
      _cameraFrameTimer = Timer.periodic(
        const Duration(milliseconds: 1800),
        (_) => unawaited(_captureAndSendFrame()),
      );
    } catch (_) {
      if (mounted) setState(() => _statusText = 'Câmera indisponível neste aparelho');
    }
  }

  Future<void> _flipCamera() async {
    if (_cameras.length < 2) return;
    _cameraIndex = (_cameraIndex + 1) % _cameras.length;
    await _stopCamera();
    await _toggleCamera();
  }

  Future<void> _captureAndSendFrame() async {
    final CameraController? ctrl = _cameraCtrl;
    if (!_cameraOn || !_connected || _capturingFrame || ctrl == null || !ctrl.value.isInitialized) {
      return;
    }
    _capturingFrame = true;
    try {
      final XFile shot = await ctrl.takePicture();
      final Uint8List bytes = await shot.readAsBytes();
      if (bytes.isNotEmpty) {
        _sendWs(<String, Object?>{
          'type': 'image_frame',
          'data': base64Encode(bytes),
        });
      }
    } catch (_) {
    } finally {
      _capturingFrame = false;
    }
  }

  Future<void> _stopCamera() async {
    _cameraFrameTimer?.cancel();
    _cameraFrameTimer = null;
    final CameraController? prev = _cameraCtrl;
    _cameraCtrl = null;
    if (mounted) setState(() => _cameraOn = false);
    await prev?.dispose();
  }

  Future<void> _closeLiveSession({bool popScreen = true}) async {
    _sendWs(<String, Object?>{'type': 'stop'});
    _player.flushImmediate();
    await _stopCamera();
    await _micSub?.cancel();
    _micSub = null;
    try {
      await _recorder.stop();
    } catch (_) {}
    await _ws?.close();
    _ws = null;
    if (popScreen && mounted) {
      Navigator.of(context).pop<List<ChatMessage>>(_sessionMessages);
    }
  }

  void _toggleVoice() {
    final String nextVoice = _settings.voice == 'male' ? 'fem' : 'male';
    final ChatbotSettings updated = _settings.copyWith(voice: nextVoice);
    setState(() => _settings = updated);
    widget.onSettingsChanged(updated);
    _sendWs(<String, Object?>{'type': 'config_update', 'voice': nextVoice});
  }

  @override
  Widget build(BuildContext context) {
    final bool isClara = _settings.voice != 'male';
    return Scaffold(
      backgroundColor: ChatbotColors.background,
      body: SafeArea(
        child: Column(
          children: <Widget>[
            // Top bar limpa estilo Gemini Live
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
              child: Row(
                children: <Widget>[
                  Container(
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
                            color: _connected ? ChatbotColors.activeGreen : ChatbotColors.warningAmber,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text('Ao Vivo', style: ChatbotType.subhead.copyWith(fontWeight: FontWeight.w600)),
                      ],
                    ),
                  ),
                  const Spacer(),
                  SpringPressable(
                    onTap: _toggleVoice,
                    hapticStyle: HigHaptic.selection,
                    child: Container(
                      height: 36,
                      padding: const EdgeInsets.symmetric(horizontal: 13),
                      decoration: BoxDecoration(
                        color: ChatbotColors.surfaceElevated,
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          const Icon(
                            Icons.record_voice_over_rounded,
                            size: 14,
                            color: ChatbotColors.thinkingAccent,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            isClara ? 'Clara' : 'Lucas',
                            style: ChatbotType.caption.copyWith(
                              color: ChatbotColors.label,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(width: 4),
                          const Icon(
                            Icons.unfold_more_rounded,
                            size: 14,
                            color: ChatbotColors.secondary,
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (_cameraOn && _cameras.length > 1) ...<Widget>[
                    const SizedBox(width: 8),
                    SpringPressable(
                      onTap: () => unawaited(_flipCamera()),
                      semanticLabel: 'Alternar câmera',
                      child: Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          color: ChatbotColors.surfaceElevated,
                          shape: BoxShape.circle,
                          border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                        ),
                        child: const Icon(Icons.cameraswitch_outlined, size: 18, color: ChatbotColors.label),
                      ),
                    ),
                  ],
                ],
              ),
            ),

            // Área central: Câmera ao vivo OU Orbe vocal Apple HIG
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Stack(
                  alignment: Alignment.center,
                  children: <Widget>[
                    if (_cameraOn && _cameraCtrl != null && _cameraCtrl!.value.isInitialized)
                      Positioned.fill(
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(28),
                          child: CameraPreview(_cameraCtrl!),
                        ),
                      )
                    else
                      AnimatedBuilder(
                        animation: _orbCtrl,
                        builder: (BuildContext ctx, _) {
                          final double phase = _orbCtrl.value * math.pi * 2;
                          final double breathe = 1.0 + 0.055 * math.sin(phase) + (_micLevel * 0.22);
                          final double haloScale = 1.08 + 0.14 * math.sin(phase + 0.8) + (_micLevel * 0.34);
                          final Alignment specAlign = Alignment(
                            -0.38 + 0.22 * math.cos(phase),
                            -0.42 + 0.18 * math.sin(phase),
                          );
                          return SizedBox(
                            width: 260,
                            height: 260,
                            child: Stack(
                              alignment: Alignment.center,
                              children: <Widget>[
                                // Anel acústico externo reativo à amplitude da voz
                                Transform.scale(
                                  scale: haloScale,
                                  child: Container(
                                    width: 210,
                                    height: 210,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color: ChatbotColors.thinkingAccent.withAlpha(
                                          (32 + _micLevel * 75).clamp(24, 110).round(),
                                        ),
                                        width: 1.0,
                                      ),
                                      gradient: RadialGradient(
                                        colors: <Color>[
                                          ChatbotColors.systemBlue.withAlpha(55),
                                          ChatbotColors.thinkingAccent.withAlpha(18),
                                          Colors.transparent,
                                        ],
                                        stops: const <double>[0.35, 0.72, 1.0],
                                      ),
                                    ),
                                  ),
                                ),
                                // Orbe Liquid Glass multicamada Apple OLED
                                Transform.scale(
                                  scale: breathe,
                                  child: Container(
                                    width: 176,
                                    height: 176,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      gradient: RadialGradient(
                                        center: specAlign,
                                        radius: 0.92,
                                        colors: <Color>[
                                          Colors.white.withAlpha(235),
                                          ChatbotColors.thinkingAccent.withAlpha(220),
                                          ChatbotColors.systemBlue.withAlpha(205),
                                          const Color(0xFF0A2A66).withAlpha(225),
                                        ],
                                        stops: const <double>[0.0, 0.28, 0.66, 1.0],
                                      ),
                                      border: Border.all(
                                        color: Colors.white.withAlpha(90),
                                        width: 0.8,
                                      ),
                                      boxShadow: <BoxShadow>[
                                        BoxShadow(
                                          color: ChatbotColors.systemBlue.withAlpha(115),
                                          blurRadius: 52,
                                          spreadRadius: 6,
                                        ),
                                        BoxShadow(
                                          color: ChatbotColors.thinkingAccent.withAlpha(52),
                                          blurRadius: 24,
                                          spreadRadius: -2,
                                        ),
                                      ],
                                    ),
                                    child: Container(
                                      margin: const EdgeInsets.all(14),
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        gradient: LinearGradient(
                                          begin: Alignment.topLeft,
                                          end: Alignment.bottomRight,
                                          colors: <Color>[
                                            Colors.white.withAlpha(72),
                                            Colors.transparent,
                                            ChatbotColors.thinkingAccent.withAlpha(36),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),

                    // Legendas translúcidas limpas na base da viewport
                    Positioned(
                      left: 12,
                      right: 12,
                      bottom: 12,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          if (_userSubtitle.isNotEmpty)
                            Container(
                              margin: const EdgeInsets.only(bottom: 8),
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                              decoration: BoxDecoration(
                                color: Colors.black.withAlpha(165),
                                borderRadius: BorderRadius.circular(16),
                              ),
                              child: Text(
                                _userSubtitle,
                                textAlign: TextAlign.center,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: ChatbotType.footnote.copyWith(color: ChatbotColors.secondary),
                              ),
                            ),
                          if (_modelSubtitle.isNotEmpty)
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                              decoration: BoxDecoration(
                                color: Colors.black.withAlpha(185),
                                borderRadius: BorderRadius.circular(18),
                                border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                              ),
                              child: Text(
                                _modelSubtitle,
                                textAlign: TextAlign.center,
                                maxLines: 4,
                                overflow: TextOverflow.ellipsis,
                                style: ChatbotType.subhead.copyWith(color: ChatbotColors.label),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),

            Padding(
              padding: const EdgeInsets.only(top: 6, bottom: 14),
              child: Text(
                _statusText,
                style: ChatbotType.footnote.copyWith(color: ChatbotColors.secondary),
              ),
            ),

            // 3 controles inferiores simétricos com rótulos limpos (58×58 pt Apple HIG)
            Padding(
              padding: const EdgeInsets.fromLTRB(28, 0, 28, 22),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: <Widget>[
                  _LiveCircleAction(
                    icon: _cameraOn ? Icons.videocam_rounded : Icons.videocam_off_outlined,
                    label: 'Câmera',
                    tooltip: _cameraOn ? 'Desligar câmera' : 'Ligar câmera',
                    active: _cameraOn,
                    onTap: () => unawaited(_toggleCamera()),
                  ),
                  _LiveCircleAction(
                    icon: _micMuted ? Icons.mic_off_rounded : Icons.mic_rounded,
                    label: _micMuted ? 'Mudo' : 'Microfone',
                    tooltip: _micMuted ? 'Ativar microfone' : 'Silenciar microfone',
                    active: !_micMuted,
                    onTap: () {
                      HapticFeedback.selectionClick();
                      setState(() => _micMuted = !_micMuted);
                    },
                  ),
                  _LiveCircleAction(
                    icon: Icons.close_rounded,
                    label: 'Encerrar',
                    tooltip: 'Encerrar modo ao vivo',
                    danger: true,
                    onTap: () => unawaited(_closeLiveSession(popScreen: true)),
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

class _LiveCircleAction extends StatelessWidget {
  const _LiveCircleAction({
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.onTap,
    this.active = false,
    this.danger = false,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final VoidCallback onTap;
  final bool active;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final Color bg = danger
        ? ChatbotColors.danger
        : (active ? ChatbotColors.pillWhite : ChatbotColors.surfaceElevated);
    final Color fg = danger
        ? Colors.white
        : (active ? ChatbotColors.pillInk : ChatbotColors.label);
    return Tooltip(
      message: tooltip,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          SpringPressable(
            onTap: onTap,
            semanticLabel: tooltip,
            hapticStyle: danger ? HigHaptic.medium : HigHaptic.light,
            child: Container(
              width: 58,
              height: 58,
              decoration: BoxDecoration(
                color: bg,
                shape: BoxShape.circle,
                border: danger || active
                    ? null
                    : Border.all(color: ChatbotColors.hairline, width: 0.6),
              ),
              child: Icon(icon, size: 25, color: fg),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            label,
            style: ChatbotType.caption.copyWith(
              color: danger ? ChatbotColors.danger : ChatbotColors.secondary,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}
