import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class ChatStreamEvent {
  const ChatStreamEvent({required this.type, this.delta = ''});

  final String type; // 'thinking' | 'content' | 'done' | 'status' | 'error'
  final String delta;
}

class ChatbotHealthInfo {
  const ChatbotHealthInfo({
    required this.brain,
    required this.ear,
    required this.mouth,
    this.brainRepo = '',
  });

  final String brain;
  final String ear;
  final String mouth;
  final String brainRepo;
}

class ChatbotApiClient {
  static Uri buildEndpointUri(String rawUrl, {required bool websocket, String httpPath = '/health'}) {
    final String normalized = rawUrl.contains('://') ? rawUrl : 'https://$rawUrl';
    final Uri base = Uri.parse(normalized);
    final String rawPath = base.path;
    final String suffix = websocket ? '/ws/live' : httpPath;
    String cleanPath;
    if (rawPath.isEmpty || rawPath == '/' || rawPath == '/health' || rawPath == '/ws/live') {
      cleanPath = suffix;
    } else if (rawPath.endsWith('/ws/live')) {
      cleanPath = '${rawPath.substring(0, rawPath.length - 8)}$suffix';
    } else if (rawPath.endsWith('/health')) {
      cleanPath = '${rawPath.substring(0, rawPath.length - 7)}$suffix';
    } else {
      cleanPath = '${rawPath.replaceFirst(RegExp(r'/$'), '')}$suffix';
    }
    final String scheme = websocket
        ? (base.scheme == 'https' ? 'wss' : (base.scheme == 'http' ? 'ws' : base.scheme))
        : (base.scheme == 'wss' ? 'https' : (base.scheme == 'ws' ? 'http' : base.scheme));
    return base.replace(scheme: scheme, path: cleanPath);
  }

  static Future<ChatbotHealthInfo?> checkHealth(
    String serverUrl, {
    Duration timeout = const Duration(seconds: 22),
  }) async {
    final Uri healthUri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/health');
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12)
      ..idleTimeout = const Duration(seconds: 4);
    try {
      final HttpClientRequest req = await client.getUrl(healthUri);
      req.headers.set(HttpHeaders.connectionHeader, 'close');
      final HttpClientResponse res = await req.close().timeout(timeout);
      final String body = await utf8.decodeStream(res).timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) return null;
      final Object? parsed = jsonDecode(body);
      if (parsed is! Map) return null;
      final Map<String, Object?> map = parsed.cast<String, Object?>();
      if (map['status'] != 'ok') return null;
      final Map<String, Object?> repos = (map['repos'] is Map)
          ? (map['repos'] as Map).cast<String, Object?>()
          : const <String, Object?>{};
      return ChatbotHealthInfo(
        brain: '${map['brain'] ?? 'gemma-4-31B-it-uncensored-heretic-v2'}',
        ear: '${map['ear'] ?? 'Qwen/Qwen3-ASR-1.7B'}',
        mouth: '${map['mouth'] ?? 'Qwen/Qwen3-TTS-12Hz-1.7B-Base'}',
        brainRepo: '${repos['brain'] ?? ''}',
      );
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<bool> wakeServer(
    String serverUrl, {
    required bool Function() shouldContinue,
    void Function(String status)? onStatus,
    void Function(ChatbotHealthInfo info)? onHealthy,
  }) async {
    final Stopwatch watch = Stopwatch()..start();
    while (shouldContinue() && watch.elapsed < const Duration(seconds: 240)) {
      final ChatbotHealthInfo? info = await checkHealth(serverUrl);
      if (info != null) {
        onHealthy?.call(info);
        return true;
      }
      if (!shouldContinue()) return false;
      onStatus?.call('Acordando Gemma 4 31B Heretic na GPU (${watch.elapsed.inSeconds}s)...');
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    return false;
  }

  static void _writeJson(HttpClientRequest req, Map<String, Object?> payload) {
    final Uint8List bytes = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
    req.headers.contentType = ContentType('application', 'json', charset: 'utf-8');
    req.contentLength = bytes.length;
    req.add(bytes);
  }

  static Stream<ChatStreamEvent> streamChat({
    required String serverUrl,
    required List<Map<String, String>> messages,
    required bool thinking,
    Uint8List? imageBytes,
    String imageMime = 'image/jpeg',
    String? fileName,
    String? fileText,
    void Function(String status)? onStatus,
    bool ensureWarm = true,
  }) async* {
    if (ensureWarm) {
      final ChatbotHealthInfo? fastCheck =
          await checkHealth(serverUrl, timeout: const Duration(seconds: 6));
      if (fastCheck == null) {
        onStatus?.call('Acordando Gemma 4 31B Heretic na GPU...');
        final bool woke = await wakeServer(
          serverUrl,
          shouldContinue: () => true,
          onStatus: onStatus,
        );
        if (!woke) {
          throw const HttpException('Servidor GPU demorou para responder ao boot.');
        }
      }
    }

    bool emittedAnyToken = false;
    for (int attempt = 0; attempt < 2; attempt++) {
      final Uri uri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/chat/stream');
      final HttpClient client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 25)
        ..idleTimeout = const Duration(seconds: 5);
      try {
        onStatus?.call(
          thinking
              ? 'Gemma 4 31B Heretic pensando...'
              : 'Conectando ao Gemma 4 31B Heretic...',
        );
        final HttpClientRequest req = await client.postUrl(uri);
        req.headers.set(HttpHeaders.connectionHeader, 'close');
        _writeJson(req, <String, Object?>{
          'messages': messages,
          'thinking': thinking,
          if (imageBytes != null) 'image_b64': base64Encode(imageBytes),
          if (imageBytes != null) 'image_mime': imageMime,
          if (fileName != null) 'file_name': fileName,
          if (fileText != null) 'file_text': fileText,
        });
        await req.flush();
        final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 150));
        if (res.statusCode >= 500 && attempt == 0 && !emittedAnyToken) {
          await res.drain<void>();
          onStatus?.call('Reconectando ao container Modal (HTTP ${res.statusCode})...');
          await wakeServer(serverUrl, shouldContinue: () => true, onStatus: onStatus);
          continue;
        }
        if (res.statusCode != 200) {
          final String errBody = await utf8.decodeStream(res).catchError((_) => '');
          throw HttpException('HTTP ${res.statusCode} $errBody'.trim());
        }
        await for (final String line
            in res.transform(utf8.decoder).transform(const LineSplitter()).timeout(const Duration(seconds: 120))) {
          if (!line.startsWith('data: ')) continue;
          final String payload = line.substring(6).trim();
          if (payload.isEmpty) continue;
          Map<String, Object?>? ev;
          try {
            final Object? parsed = jsonDecode(payload);
            if (parsed is Map) {
              ev = parsed.cast<String, Object?>();
            }
          } catch (_) {}
          if (ev == null) continue;
          final String evType = '${ev['type'] ?? ''}';
          final String delta = '${ev['delta'] ?? ''}';
          if (evType == 'error') {
            throw HttpException(delta.isNotEmpty ? delta : 'Erro interno do servidor');
          }
          if (evType == 'thinking' || evType == 'content') {
            emittedAnyToken = true;
          }
          yield ChatStreamEvent(type: evType, delta: delta);
        }
        return;
      } catch (e) {
        if (attempt == 0 && !emittedAnyToken) {
          onStatus?.call('Acordando GPU e tentando novamente...');
          final bool woke = await wakeServer(
            serverUrl,
            shouldContinue: () => true,
            onStatus: onStatus,
          );
          if (woke) continue;
        }
        rethrow;
      } finally {
        client.close(force: true);
      }
    }
  }

  static Future<String> transcribePcm16({
    required String serverUrl,
    required Uint8List pcmBytes,
    bool streaming = false,
  }) async {
    if (pcmBytes.length < 1600) return '';
    final Uri uri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/transcribe');
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..idleTimeout = const Duration(seconds: 5);
    try {
      final HttpClientRequest req = await client.postUrl(uri);
      req.headers.set(HttpHeaders.connectionHeader, 'close');
      _writeJson(req, <String, Object?>{
        'audio_b64': base64Encode(pcmBytes),
        'sample_rate': 16000,
        'streaming': streaming,
      });
      await req.flush();
      final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 40));
      if (res.statusCode != 200) return '';
      final String body = await utf8.decodeStream(res);
      final Map<String, Object?> decoded = (jsonDecode(body) as Map).cast<String, Object?>();
      return '${decoded['text'] ?? ''}'.trim();
    } finally {
      client.close(force: true);
    }
  }

  static Stream<Uint8List> streamSpeech({
    required String serverUrl,
    required String text,
    String voice = 'fem',
  }) async* {
    final ChatbotHealthInfo? fastCheck =
        await checkHealth(serverUrl, timeout: const Duration(seconds: 6));
    if (fastCheck == null) {
      await wakeServer(serverUrl, shouldContinue: () => true);
    }
    final Uri uri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/synthesize');
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 25)
      ..idleTimeout = const Duration(seconds: 5);
    try {
      final HttpClientRequest req = await client.postUrl(uri);
      req.headers.set(HttpHeaders.connectionHeader, 'close');
      _writeJson(req, <String, Object?>{'text': text, 'voice': voice});
      await req.flush();
      final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 90));
      if (res.statusCode != 200) {
        throw HttpException('Erro no áudio HTTP ${res.statusCode}');
      }
      await for (final List<int> chunk in res) {
        if (chunk.isNotEmpty) yield Uint8List.fromList(chunk);
      }
    } finally {
      client.close(force: true);
    }
  }
}
