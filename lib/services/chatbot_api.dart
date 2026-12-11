import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../models/chat_models.dart';

class ChatStreamEvent {
  const ChatStreamEvent({
    required this.type,
    this.delta = '',
    this.sources = const <WebSource>[],
  });

  final String type; // 'status' | 'sources' | 'thinking' | 'content' | 'done' | 'error'
  final String delta;
  final List<WebSource> sources;
}

class ChatbotCloudStatus {
  const ChatbotCloudStatus({
    required this.online,
    this.model = '',
    this.liveModel = '',
    this.mouth = '',
  });

  final bool online;
  final String model;
  final String liveModel;
  final String mouth;
}

class ChatbotApiClient {
  static const MethodChannel _browserChannel = MethodChannel('com.chatbot/browser');

  /// Pool HTTP persistente (keep-alive): elimina ~850 ms de handshake TCP+TLS a cada turno.
  static HttpClient? _sharedHttpClient;

  static HttpClient _http() {
    final HttpClient? existing = _sharedHttpClient;
    if (existing != null) return existing;
    final HttpClient c = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..idleTimeout = const Duration(seconds: 65)
      ..maxConnectionsPerHost = 6
      ..autoUncompress = true;
    _sharedHttpClient = c;
    return c;
  }

  /// Fecha o pool HTTP persistente (usado em teardown de testes automatizados).
  static void closeSharedClient({bool force = false}) {
    _sharedHttpClient?.close(force: force);
    _sharedHttpClient = null;
  }

  /// Mantém o socket TLS 1.3 com o servidor na nuvem sempre aquecido (zero handshake frio).
  static Future<void> prewarmConnection(String serverUrl) async {
    if (!isConfiguredUrl(serverUrl)) return;
    try {
      final Uri uri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/health');
      final HttpClientRequest req = await _http().getUrl(uri);
      req.headers.set(HttpHeaders.connectionHeader, 'keep-alive');
      final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 6));
      await res.drain<void>();
    } catch (_) {}
  }

  static bool isConfiguredUrl(String rawUrl) => rawUrl.trim().isNotEmpty;

  static Future<bool> openExternalUrl(String rawUrl) async {
    final String clean = rawUrl.trim();
    if (!clean.startsWith('https://') && !clean.startsWith('http://')) {
      return false;
    }
    try {
      final bool? ok = await _browserChannel.invokeMethod<bool>(
        'openUrl',
        <String, Object?>{'url': clean},
      );
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Uri buildEndpointUri(
    String rawServerUrl, {
    required bool websocket,
    required String httpPath,
  }) {
    String clean = rawServerUrl.trim();
    if (clean.isEmpty) {
      throw const FormatException('URL do servidor não configurada.');
    }
    if (!clean.startsWith('http://') &&
        !clean.startsWith('https://') &&
        !clean.startsWith('ws://') &&
        !clean.startsWith('wss://')) {
      clean = 'https://$clean';
    }
    final Uri parsed = Uri.parse(clean);
    final bool isSecure = parsed.scheme == 'https' || parsed.scheme == 'wss';
    final String scheme = websocket ? (isSecure ? 'wss' : 'ws') : (isSecure ? 'https' : 'http');
    String basePath = parsed.path;
    if (basePath.endsWith('/')) {
      basePath = basePath.substring(0, basePath.length - 1);
    }
    if (basePath.endsWith('/v1')) {
      basePath = basePath.substring(0, basePath.length - 3);
    }
    final String normalizedPath = httpPath.startsWith('/') ? httpPath : '/$httpPath';
    return Uri(
      scheme: scheme,
      host: parsed.host,
      port: parsed.hasPort ? parsed.port : null,
      path: '$basePath$normalizedPath',
    );
  }

  static void _writeJson(HttpClientRequest req, Object payload) {
    final List<int> bytes = utf8.encode(jsonEncode(payload));
    req.headers.set(HttpHeaders.contentTypeHeader, 'application/json; charset=utf-8');
    req.contentLength = bytes.length;
    req.add(bytes);
  }

  static String _extractDetail(String rawBody) {
    final String trimmed = rawBody.trim();
    if (trimmed.isEmpty) return '';
    try {
      final Object? parsed = jsonDecode(trimmed);
      if (parsed is Map) {
        final Object? cand = parsed['detail'] ?? parsed['message'] ?? parsed['error'];
        if (cand != null && '$cand'.trim().isNotEmpty) return '$cand'.trim();
      }
    } catch (_) {}
    return trimmed.length > 220 ? '${trimmed.substring(0, 220)}...' : trimmed;
  }

  static String explainHttpStatus(int statusCode, String rawBody) {
    final String detail = _extractDetail(rawBody);
    if (detail.isNotEmpty) return '$detail (HTTP $statusCode)';
    switch (statusCode) {
      case 401:
      case 403:
        return 'Autenticação recusada pelo servidor (HTTP $statusCode).';
      case 402:
        return 'Saldo insuficiente no NanoGPT (HTTP 402).';
      case 429:
        return 'Limite temporário atingido — aguarde alguns segundos (HTTP 429).';
      case 502:
      case 503:
      case 504:
        return 'Servidor iniciando na nuvem (HTTP $statusCode). Tente novamente em instantes.';
      default:
        return 'Erro no servidor na nuvem (HTTP $statusCode).';
    }
  }

  static String explainError(Object err) {
    if (err is HttpException) return err.message;
    if (err is TimeoutException) {
      return 'Tempo esgotado aguardando o servidor na nuvem. Tente novamente.';
    }
    if (err is SocketException) {
      return 'Sem conexão com o servidor na nuvem. Verifique sua internet.';
    }
    return '$err';
  }

  static Future<ChatbotCloudStatus> checkStatus(
    String serverUrl, {
    Duration timeout = const Duration(seconds: 12),
  }) async {
    if (!isConfiguredUrl(serverUrl)) {
      return const ChatbotCloudStatus(online: false);
    }
    final Uri uri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/health');
    try {
      final HttpClientRequest req = await _http().getUrl(uri);
      req.headers.set(HttpHeaders.connectionHeader, 'keep-alive');
      final HttpClientResponse res = await req.close().timeout(timeout);
      final String body = await utf8.decodeStream(res).timeout(const Duration(seconds: 6));
      if (res.statusCode == 200) {
        final Object? parsed = jsonDecode(body);
        if (parsed is Map) {
          final Map<String, Object?> map = parsed.cast<String, Object?>();
          final Map<String, Object?> pool = (map['instant_pool'] is Map)
              ? (map['instant_pool'] as Map).cast<String, Object?>()
              : const <String, Object?>{};
          return ChatbotCloudStatus(
            online: map['active'] != false,
            model: '${pool['model'] ?? ''}'.trim(),
            liveModel: '${pool['live_model'] ?? ''}'.trim(),
            mouth: 'gpt-4o-mini-tts-expressive',
          );
        }
      }
      return const ChatbotCloudStatus(online: false);
    } catch (_) {
      return const ChatbotCloudStatus(online: false);
    }
  }

  static Stream<ChatStreamEvent> streamChat({
    required String serverUrl,
    required List<Map<String, String>> messages,
    required bool thinking,
    Object webSearch = 'auto',
    Uint8List? imageBytes,
    String imageMime = 'image/jpeg',
    String? fileName,
    String? fileText,
    String systemPrompt = '',
  }) async* {
    if (!isConfiguredUrl(serverUrl)) {
      throw const HttpException('URL do servidor não configurada.');
    }
    final Uri uri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/chat/stream');
    final HttpClientRequest req = await _http().postUrl(uri);
    req.headers.set(HttpHeaders.connectionHeader, 'keep-alive');
    req.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
    _writeJson(req, <String, Object?>{
      'messages': messages,
      'thinking': thinking,
      'web_search': webSearch,
      if (systemPrompt.trim().isNotEmpty) 'system_prompt': systemPrompt.trim(),
      if (imageBytes != null && imageBytes.isNotEmpty) 'image_b64': base64Encode(imageBytes),
      if (imageBytes != null && imageBytes.isNotEmpty) 'image_mime': imageMime,
      if (fileName != null && fileName.isNotEmpty) 'file_name': fileName,
      if (fileText != null && fileText.isNotEmpty) 'file_text': fileText,
    });
    await req.flush();
    final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 120));
    if (res.statusCode != 200) {
      final String errBody = await utf8.decodeStream(res).catchError((_) => '');
      throw HttpException(explainHttpStatus(res.statusCode, errBody));
    }

    final Stream<String> lines = res.transform(utf8.decoder).transform(const LineSplitter());
    await for (final String line in lines) {
      if (!line.startsWith('data:')) continue;
      final String raw = line.substring(5).trim();
      if (raw.isEmpty || raw == '[DONE]') continue;
      try {
        final Object? parsed = jsonDecode(raw);
        if (parsed is! Map) continue;
        final String type = '${parsed['type'] ?? ''}';
        final String delta = '${parsed['delta'] ?? ''}';
        if (type == 'error') {
          throw HttpException(delta.isNotEmpty ? delta : 'Erro retornado pelo servidor.');
        }
        if (type == 'sources') {
          final List<dynamic> rawSources = (parsed['sources'] as List<dynamic>?) ?? <dynamic>[];
          final List<WebSource> sources = rawSources
              .whereType<Map>()
              .map((Map m) => WebSource.fromJson(m.cast<String, dynamic>()))
              .where((WebSource s) => s.url.isNotEmpty)
              .toList();
          if (sources.isNotEmpty) {
            yield ChatStreamEvent(type: 'sources', sources: sources);
          }
        } else if (type == 'status' || type == 'thinking' || type == 'content' || type == 'done') {
          yield ChatStreamEvent(type: type, delta: delta);
        }
      } catch (err) {
        if (err is HttpException) rethrow;
      }
    }
  }

  static Future<({String text, String errorReason})> transcribePcm16({
    required String serverUrl,
    required Uint8List pcmBytes,
    int sampleRate = 16000,
  }) async {
    if (!isConfiguredUrl(serverUrl)) {
      return (text: '', errorReason: 'Servidor na nuvem não configurado.');
    }
    if (pcmBytes.length < 1600) {
      return (text: '', errorReason: '');
    }
    final Uri uri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/transcribe');
    try {
      final HttpClientRequest req = await _http().postUrl(uri);
      req.headers.set(HttpHeaders.connectionHeader, 'keep-alive');
      _writeJson(req, <String, Object?>{
        'audio_b64': base64Encode(pcmBytes),
        'sample_rate': sampleRate,
      });
      await req.flush();
      final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 35));
      final String body = await utf8.decodeStream(res).catchError((_) => '');
      if (res.statusCode != 200) {
        return (text: '', errorReason: explainHttpStatus(res.statusCode, body));
      }
      final Map<String, Object?> decoded = (jsonDecode(body) as Map).cast<String, Object?>();
      return (text: '${decoded['text'] ?? ''}'.trim(), errorReason: '');
    } catch (err) {
      return (text: '', errorReason: explainError(err));
    }
  }

  static Stream<Uint8List> streamSpeech({
    required String serverUrl,
    required String text,
    required String voice,
  }) async* {
    if (!isConfiguredUrl(serverUrl) || text.trim().isEmpty) return;
    final Uri uri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/synthesize');
    final HttpClientRequest req = await _http().postUrl(uri);
    req.headers.set(HttpHeaders.connectionHeader, 'keep-alive');
    _writeJson(req, <String, Object?>{
      'text': text,
      'voice': voice,
    });
    await req.flush();
    final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 45));
    if (res.statusCode != 200) {
      final String errBody = await utf8.decodeStream(res).catchError((_) => '');
      throw HttpException(explainHttpStatus(res.statusCode, errBody));
    }
    await for (final List<int> chunk in res) {
      if (chunk.isNotEmpty) yield Uint8List.fromList(chunk);
    }
  }
}
