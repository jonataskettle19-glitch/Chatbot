import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class ChatStreamEvent {
  const ChatStreamEvent({required this.type, this.delta = ''});

  final String type; // 'thinking' | 'content' | 'done' | 'status'
  final String delta;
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

  static Future<bool> wakeServer(
    String serverUrl, {
    required bool Function() shouldContinue,
    void Function(String status)? onStatus,
  }) async {
    final Uri healthUri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/health');
    final Stopwatch watch = Stopwatch()..start();
    final HttpClient client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      while (shouldContinue() && watch.elapsed < const Duration(seconds: 210)) {
        try {
          final HttpClientRequest req = await client.getUrl(healthUri);
          final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 45));
          await res.drain<void>();
          if (res.statusCode == 200 || res.statusCode == 404) return true;
        } catch (_) {
          // GPU Modal pode estar iniciando.
        }
        if (!shouldContinue()) return false;
        onStatus?.call('Acordando GPU Gemma 4 31B (${watch.elapsed.inSeconds}s)...');
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      return false;
    } finally {
      client.close(force: true);
    }
  }

  static Stream<ChatStreamEvent> streamChat({
    required String serverUrl,
    required List<Map<String, String>> messages,
    required bool thinking,
    Uint8List? imageBytes,
    String imageMime = 'image/jpeg',
    String? fileName,
    String? fileText,
  }) async* {
    final Uri uri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/chat/stream');
    final HttpClient client = HttpClient()..connectionTimeout = const Duration(seconds: 25);
    try {
      final HttpClientRequest req = await client.postUrl(uri);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(<String, Object?>{
        'messages': messages,
        'thinking': thinking,
        if (imageBytes != null) 'image_b64': base64Encode(imageBytes),
        if (imageBytes != null) 'image_mime': imageMime,
        if (fileName != null) 'file_name': fileName,
        if (fileText != null) 'file_text': fileText,
      }));
      final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 120));
      if (res.statusCode != 200) {
        throw HttpException('HTTP ${res.statusCode}');
      }
      await for (final String line in res.transform(utf8.decoder).transform(const LineSplitter())) {
        if (!line.startsWith('data: ')) continue;
        final String payload = line.substring(6).trim();
        if (payload.isEmpty) continue;
        try {
          final Map<String, Object?> ev = (jsonDecode(payload) as Map).cast<String, Object?>();
          yield ChatStreamEvent(type: '${ev['type'] ?? ''}', delta: '${ev['delta'] ?? ''}');
        } catch (_) {}
      }
    } finally {
      client.close(force: true);
    }
  }

  static Future<String> transcribePcm16({
    required String serverUrl,
    required Uint8List pcmBytes,
    bool streaming = false,
  }) async {
    if (pcmBytes.length < 1600) return '';
    final Uri uri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/transcribe');
    final HttpClient client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final HttpClientRequest req = await client.postUrl(uri);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(<String, Object?>{
        'audio_b64': base64Encode(pcmBytes),
        'sample_rate': 16000,
        'streaming': streaming,
      }));
      final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 35));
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
    final Uri uri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/synthesize');
    final HttpClient client = HttpClient()..connectionTimeout = const Duration(seconds: 25);
    try {
      final HttpClientRequest req = await client.postUrl(uri);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(<String, Object?>{'text': text, 'voice': voice}));
      final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 60));
      if (res.statusCode != 200) return;
      await for (final List<int> chunk in res) {
        if (chunk.isNotEmpty) yield Uint8List.fromList(chunk);
      }
    } finally {
      client.close(force: true);
    }
  }
}
