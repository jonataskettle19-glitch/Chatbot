import 'dart:async';

import 'package:flutter/services.dart';

class NativeSpeechEvent {
  const NativeSpeechEvent({
    required this.type,
    this.text = '',
    this.level = 0.0,
    this.fatal = false,
  });

  final String type; // 'partial' | 'rms' | 'error'
  final String text;
  final double level;
  final bool fatal;
}

/// Cliente para reconhecimento de voz nativo 0 ms do Android (`SpeechRecognizer`),
/// sem latência de upload em nuvem e com ditado contínuo até o usuário tocar em ✓.
class NativeSpeechClient {
  static const MethodChannel _channel = MethodChannel('com.chatbot/speech');
  static const EventChannel _events = EventChannel('com.chatbot/speech_events');

  static Future<bool> isAvailable() async {
    try {
      final bool? ok = await _channel.invokeMethod<bool>('isAvailable');
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> start({String language = 'pt-BR'}) async {
    try {
      final bool? ok = await _channel.invokeMethod<bool>(
        'start',
        <String, Object?>{'language': language},
      );
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<String> stop() async {
    try {
      final String? txt = await _channel.invokeMethod<String>('stop');
      return (txt ?? '').trim();
    } catch (_) {
      return '';
    }
  }

  static Future<void> cancel() async {
    try {
      await _channel.invokeMethod<void>('cancel');
    } catch (_) {}
  }

  static Stream<NativeSpeechEvent> events() {
    return _events.receiveBroadcastStream().map((dynamic raw) {
      if (raw is Map) {
        final String t = '${raw['type'] ?? ''}';
        return NativeSpeechEvent(
          type: t,
          text: '${raw['text'] ?? ''}',
          level: (raw['level'] as num?)?.toDouble() ?? 0.0,
          fatal: raw['fatal'] == true,
        );
      }
      return const NativeSpeechEvent(type: 'unknown');
    });
  }
}
