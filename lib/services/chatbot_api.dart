import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../models/chat_models.dart';

class ChatStreamEvent {
  const ChatStreamEvent({
    required this.type,
    this.delta = '',
    this.ocrEngine = '',
    this.highlights = const <VisualHighlightBox>[],
  });

  final String type; // 'thinking' | 'content' | 'ocr' | 'highlights' | 'done' | 'status' | 'error'
  final String delta;
  final String ocrEngine;
  final List<VisualHighlightBox> highlights;
}

class ChatbotHealthInfo {
  const ChatbotHealthInfo({
    required this.brain,
    required this.ear,
    required this.mouth,
    this.provider = 'kaggle-2x-t4',
    this.brainRepo = '',
    this.uptimeSeconds = 0,
    this.idleSeconds = 0,
    this.idleTimeoutSeconds = 600,
  });

  final String brain;
  final String ear;
  final String mouth;
  final String provider;
  final String brainRepo;
  final int uptimeSeconds;
  final int idleSeconds;
  final int idleTimeoutSeconds;
}

class GpuControlResult {
  const GpuControlResult({
    required this.ok,
    required this.message,
    this.needsManualTunnel = false,
    this.discoveredUrl = '',
    this.discoveredToken = '',
    this.sessionState = '',
  });

  final bool ok;
  final String message;
  final bool needsManualTunnel;
  final String discoveredUrl;
  final String discoveredToken;
  final String sessionState;
}

class ChatbotGpuStatus {
  const ChatbotGpuStatus({
    required this.active,
    this.sessionState = '',
    this.reason = '',
    this.kaggleLlmUrl = '',
    this.uptimeSeconds = 0,
    this.isCloudProxy = false,
    this.health,
    this.provider = 'kaggle-2x-t4',
    this.warm = false,
    this.savingsPct = 0.0,
    this.ocrConfigured = false,
    this.r2Configured = false,
    this.poolShortLabel = '',
  });

  final bool active;
  final String sessionState;
  final String reason;
  final String kaggleLlmUrl;
  final int uptimeSeconds;
  final bool isCloudProxy;
  final ChatbotHealthInfo? health;
  final String provider;
  final bool warm;
  final double savingsPct;
  final bool ocrConfigured;
  final bool r2Configured;
  final String poolShortLabel;

  bool get isModal => provider.toLowerCase().contains('modal');
  bool get isInstantPool => provider.toLowerCase().contains('instant-pool');
}

class ChatbotApiClient {
  static Map<String, String> buildPoolHeaders({
    String apiProvider = '',
    String apiKey = '',
    String apiBase = '',
    String apiModel = '',
  }) {
    final Map<String, String> out = <String, String>{};
    if (apiProvider.trim().isNotEmpty) out['X-LLM-Provider'] = apiProvider.trim();
    if (apiKey.trim().isNotEmpty) out['X-LLM-Api-Key'] = apiKey.trim();
    if (apiBase.trim().isNotEmpty) out['X-LLM-Api-Base'] = apiBase.trim();
    if (apiModel.trim().isNotEmpty) out['X-LLM-Model'] = apiModel.trim();
    return out;
  }

  static void _applyPoolHeaders(
    HttpClientRequest req, {
    String apiProvider = '',
    String apiKey = '',
    String apiBase = '',
    String apiModel = '',
  }) {
    buildPoolHeaders(
      apiProvider: apiProvider,
      apiKey: apiKey,
      apiBase: apiBase,
      apiModel: apiModel,
    ).forEach((String k, String v) => req.headers.set(k, v));
  }

  static Future<bool> syncPoolConfig({
    required String serverUrl,
    required String llmProvider,
    required String llmApiKey,
    String llmApiBase = '',
    String llmModel = '',
  }) async {
    if (!isConfiguredUrl(serverUrl)) return false;
    final Uri uri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/gpu/config');
    final HttpClient client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final HttpClientRequest req = await client.postUrl(uri);
      req.headers.set(HttpHeaders.connectionHeader, 'close');
      _writeJson(req, <String, Object?>{
        'llm_provider': llmProvider.trim(),
        'llm_api_key': llmApiKey.trim(),
        'llm_api_base': llmApiBase.trim(),
        'llm_model': llmModel.trim(),
      });
      await req.flush();
      final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 12));
      await res.drain<void>();
      return res.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }
  static bool isConfiguredUrl(String rawUrl) {
    return rawUrl.trim().isNotEmpty;
  }

  static String _extractServerDetail(String rawBody) {
    final String trimmed = rawBody.trim();
    if (trimmed.isEmpty) return '';
    try {
      final Object? parsed = jsonDecode(trimmed);
      if (parsed is Map) {
        final Object? candidate = parsed['detail'] ?? parsed['message'] ?? parsed['reason'] ?? parsed['error'];
        if (candidate != null && '$candidate'.trim().isNotEmpty) {
          return '$candidate'.trim();
        }
      }
    } catch (_) {}
    return trimmed.length > 220 ? '${trimmed.substring(0, 220)}...' : trimmed;
  }

  static String explainHttpStatus(int statusCode, String rawBody, {String serverUrl = ''}) {
    final String detail = _extractServerDetail(rawBody);
    final String hostLabel = serverUrl.trim().isEmpty ? 'servidor na nuvem' : serverUrl.trim();
    if (detail.isNotEmpty &&
        (detail.contains('Motivo:') || detail.contains('GPU') || detail.contains('Kaggle') || detail.contains('Render'))) {
      return '$detail (HTTP $statusCode)';
    }
    switch (statusCode) {
      case 401:
      case 403:
        return 'Acesso negado pelo servidor (HTTP $statusCode). Motivo: GPU_CONTROL_TOKEN ou credenciais do Kaggle inválidos.';
      case 404:
        return 'Endpoint não encontrado em $hostLabel (HTTP 404). Motivo: o serviço na nuvem não tem esta rota ou o túnel trycloudflare expirou.';
      case 429:
        return 'Limite temporário atingido (HTTP 429). Motivo: excesso de chamadas no proxy ou na fila do Kaggle; aguarde alguns segundos.';
      case 502:
      case 503:
        return 'Proxy na nuvem ativo, mas a GPU Kaggle T4 x2 não respondeu (HTTP $statusCode). '
            'Motivo: a GPU está desligada, na fila do Kaggle (QUEUED) ou carregando os modelos.${detail.isNotEmpty ? ' Detalhe: $detail' : ''}';
      case 504:
        return 'Tempo esgotado no servidor proxy (HTTP 504). Motivo: a GPU Kaggle demorou mais que o limite do Render para responder.';
      default:
        return 'Erro no servidor ($hostLabel • HTTP $statusCode). Motivo: ${detail.isNotEmpty ? detail : 'resposta inesperada do servidor.'}';
    }
  }

  static String explainError(Object err, {String serverUrl = ''}) {
    if (err is HttpException) {
      return err.message;
    }
    final String raw = '$err';
    final String lower = raw.toLowerCase();
    final String target = serverUrl.trim().isEmpty ? 'servidor não configurado' : serverUrl.trim();
    if (lower.contains('failed host lookup') || lower.contains('socketexception') || lower.contains('network is unreachable')) {
      return 'Sem conexão com "$target". Motivo: celular sem internet, falha de DNS ou URL na nuvem incorreta.';
    }
    if (lower.contains('connection refused')) {
      return 'Conexão recusada por "$target". Motivo: o servidor não está respondendo nesse endereço ou porta.';
    }
    if (lower.contains('handshakeexception') || lower.contains('certificate')) {
      return 'Falha de certificado HTTPS ao conectar em "$target". Motivo: erro TLS/SSL na conexão segura.';
    }
    if (err is TimeoutException || lower.contains('timeout')) {
      return 'Tempo esgotado aguardando "$target". Motivo: o Render gratuito pode estar acordando do modo sleep (~50s) ou a GPU Kaggle ainda está na fila/carregando.';
    }
    return 'Falha de comunicação com "$target". Motivo técnico: $raw';
  }

  static Uri buildEndpointUri(String rawUrl, {required bool websocket, String httpPath = '/health'}) {
    final String trimmed = rawUrl.trim();
    if (trimmed.isEmpty) {
      throw const HttpException('URL na nuvem ainda não configurada.');
    }
    final String withScheme = trimmed.contains('://')
        ? trimmed
        : (trimmed.startsWith('localhost') || trimmed.startsWith('127.0.0.1')
            ? 'http://$trimmed'
            : 'https://$trimmed');
    final Uri base = Uri.parse(withScheme);
    String cleanPath = base.path.replaceFirst(RegExp(r'/+$'), '');
    for (final String known in const <String>[
      '/v1/chat/completions',
      '/chat/stream',
      '/v1/models',
      '/ws/live',
      '/health',
      '/shutdown',
      '/v1',
    ]) {
      if (cleanPath == known) {
        cleanPath = '';
        break;
      }
      if (cleanPath.endsWith(known)) {
        cleanPath = cleanPath.substring(0, cleanPath.length - known.length);
        break;
      }
    }
    final String suffix = websocket ? '/ws/live' : httpPath;
    final String finalPath = '$cleanPath$suffix';
    final String scheme = websocket
        ? (base.scheme == 'https' ? 'wss' : (base.scheme == 'http' ? 'ws' : base.scheme))
        : (base.scheme == 'wss' ? 'https' : (base.scheme == 'ws' ? 'http' : base.scheme));
    return base.replace(scheme: scheme, path: finalPath.isEmpty ? '/' : finalPath, query: null);
  }

  static Future<ChatbotGpuStatus?> checkGpuStatus(
    String serverUrl, {
    Duration timeout = const Duration(seconds: 8),
    bool passive = true,
    String apiProvider = '',
    String apiKey = '',
    String apiBase = '',
    String apiModel = '',
  }) async {
    if (!isConfiguredUrl(serverUrl)) return null;
    final Uri baseHealth = buildEndpointUri(serverUrl, websocket: false, httpPath: '/health');
    final Uri healthUri = passive
        ? baseHealth.replace(queryParameters: const <String, String>{'passive': '1'})
        : baseHealth;
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6)
      ..idleTimeout = const Duration(seconds: 4);
    try {
      final HttpClientRequest req = await client.getUrl(healthUri);
      req.headers.set(HttpHeaders.connectionHeader, 'close');
      _applyPoolHeaders(
        req,
        apiProvider: apiProvider,
        apiKey: apiKey,
        apiBase: apiBase,
        apiModel: apiModel,
      );
      final HttpClientResponse res = await req.close().timeout(timeout);
      final String body = await utf8.decodeStream(res).timeout(const Duration(seconds: 6));
      if (res.statusCode == 200) {
        final Object? parsed = jsonDecode(body);
        if (parsed is Map) {
          final Map<String, Object?> map = parsed.cast<String, Object?>();
          final bool isRenderProxy = '${map['role'] ?? ''}' == 'render-lightweight-proxy';
          if (isRenderProxy) {
            final Uri statusUri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/gpu/status');
            final HttpClientRequest sReq = await client.getUrl(statusUri);
            sReq.headers.set(HttpHeaders.connectionHeader, 'close');
            _applyPoolHeaders(
              sReq,
              apiProvider: apiProvider,
              apiKey: apiKey,
              apiBase: apiBase,
              apiModel: apiModel,
            );
            final HttpClientResponse sRes = await sReq.close().timeout(timeout);
            final String sBody = await utf8.decodeStream(sRes).timeout(const Duration(seconds: 6));
            if (sRes.statusCode == 200) {
              final Object? sParsed = jsonDecode(sBody);
              if (sParsed is Map) {
                final Map<String, Object?> sm = sParsed.cast<String, Object?>();
                final bool active = sm['active'] == true;
                final String provider = '${sm['provider'] ?? 'kaggle-2x-t4'}'.trim();
                final bool isModal = provider.toLowerCase().contains('modal');
                final bool isPool = provider.toLowerCase().contains('instant-pool');
                final bool warm = sm['warm'] == true || isPool || (!isModal && active);
                final Map<String, Object?> ecoMap = (sm['economy'] is Map)
                    ? (sm['economy'] as Map).cast<String, Object?>()
                    : const <String, Object?>{};
                final Map<String, Object?> poolMap = (sm['instant_pool'] is Map)
                    ? (sm['instant_pool'] as Map).cast<String, Object?>()
                    : const <String, Object?>{};
                final double savingsPct = (ecoMap['savings_pct'] as num?)?.toDouble() ?? (isPool ? 100.0 : 0.0);
                final String sess = '${sm['kaggle_session_state'] ?? ''}'.trim().toUpperCase();
                final String reason = '${sm['reason'] ?? ''}'.trim();
                final String kUrl = '${sm['kaggle_llm_url'] ?? ''}'.trim();
                final int upSec = (sm['uptime_seconds'] as num?)?.toInt() ?? 0;
                final ChatbotHealthInfo? info = active
                    ? ChatbotHealthInfo(
                        brain: '${sm['brain'] ?? 'gemma-4-31B-it-uncensored-heretic-v2'}',
                        ear: '${sm['ear'] ?? 'Qwen/Qwen3-ASR-1.7B'}',
                        mouth: '${sm['mouth'] ?? 'Qwen/Qwen3-TTS-12Hz-1.7B-Base'}',
                        provider: provider,
                        uptimeSeconds: upSec,
                        idleSeconds: (sm['idle_seconds'] as num?)?.toInt() ?? 0,
                        idleTimeoutSeconds: (sm['idle_timeout_seconds'] as num?)?.toInt() ?? (isModal ? 20 : 600),
                      )
                    : null;
                return ChatbotGpuStatus(
                  active: active,
                  sessionState: isPool
                      ? 'ACTIVE'
                      : (isModal ? (warm ? 'ACTIVE' : 'STANDBY') : (active ? 'ACTIVE' : sess)),
                  reason: reason,
                  kaggleLlmUrl: kUrl,
                  uptimeSeconds: upSec,
                  isCloudProxy: true,
                  health: info,
                  provider: provider,
                  warm: warm,
                  savingsPct: savingsPct,
                  ocrConfigured: '${sm['modal_ocr_url'] ?? ''}'.trim().isNotEmpty,
                  r2Configured: sm['r2_configured'] == true,
                  poolShortLabel: '${poolMap['short_label'] ?? ''}'.trim(),
                );
              }
            }
            return ChatbotGpuStatus(
              active: map['gpu_active'] == true,
              sessionState: '${map['kaggle_session_state'] ?? ''}'.trim().toUpperCase(),
              reason: 'Proxy Render ativo, consultando status da GPU Kaggle...',
              isCloudProxy: true,
            );
          }

          if (map['status'] == 'ok') {
            final Map<String, Object?> repos = (map['repos'] is Map)
                ? (map['repos'] as Map).cast<String, Object?>()
                : const <String, Object?>{};
            final ChatbotHealthInfo info = ChatbotHealthInfo(
              brain: '${map['brain'] ?? 'gemma-4-31B-it-uncensored-heretic-v2'}',
              ear: '${map['ear'] ?? 'kaggle-asr'}',
              mouth: '${map['mouth'] ?? 'pt-br-neural-voice'}',
              provider: '${map['provider'] ?? 'kaggle-2x-t4'}',
              brainRepo: '${repos['brain'] ?? ''}',
              uptimeSeconds: (map['uptime_seconds'] as num?)?.toInt() ?? 0,
              idleSeconds: (map['idle_seconds'] as num?)?.toInt() ?? 0,
              idleTimeoutSeconds: (map['idle_timeout_seconds'] as num?)?.toInt() ?? 600,
            );
            return ChatbotGpuStatus(
              active: true,
              sessionState: 'ACTIVE',
              uptimeSeconds: info.uptimeSeconds,
              health: info,
            );
          }
        }
      }

      // Fallback para servidor OpenAI /v1 puro (`llama-server` direto sem wrapper FastAPI).
      final Uri modelsUri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/v1/models');
      final HttpClientRequest mReq = await client.getUrl(modelsUri);
      mReq.headers.set(HttpHeaders.connectionHeader, 'close');
      final HttpClientResponse mRes = await mReq.close().timeout(timeout);
      await mRes.drain<void>();
      if (mRes.statusCode == 200) {
        const ChatbotHealthInfo v1Info = ChatbotHealthInfo(
          brain: 'gemma-4-31B-it-uncensored-heretic-v2',
          ear: 'separado',
          mouth: 'separado',
          provider: 'kaggle-v1',
        );
        return const ChatbotGpuStatus(active: true, sessionState: 'ACTIVE', health: v1Info);
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<ChatbotHealthInfo?> checkHealth(
    String serverUrl, {
    Duration timeout = const Duration(seconds: 8),
    bool passive = true,
  }) async {
    final ChatbotGpuStatus? st = await checkGpuStatus(serverUrl, timeout: timeout, passive: passive);
    return (st != null && st.active) ? st.health : null;
  }

  static Future<({String tunnelUrl, String controlToken})?> discoverKaggleTunnel({
    required String kaggleUsername,
    required String kaggleKey,
    String kernelSlug = '',
  }) async {
    final String user = kaggleUsername.trim();
    final String key = kaggleKey.trim();
    if (user.isEmpty || key.isEmpty) return null;
    final String slug = kernelSlug.trim().isNotEmpty ? kernelSlug.trim() : '$user/chatbot-heretic-kaggle';
    final List<String> parts = slug.split('/');
    final String owner = parts.length == 2 ? parts[0].trim() : user;
    final String kslug = parts.length == 2 ? parts[1].trim() : slug;
    final String basic = base64Encode(utf8.encode('$user:$key'));

    final HttpClient client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final HttpClientRequest req = await client.postUrl(
        Uri.parse('https://api.kaggle.com/v1/kernels.KernelsApiService/ListKernelSessionOutput'),
      );
      req.headers.set(HttpHeaders.authorizationHeader, 'Basic $basic');
      req.headers.set(HttpHeaders.connectionHeader, 'close');
      _writeJson(req, <String, Object?>{'userName': owner, 'kernelSlug': kslug, 'pageSize': 20});
      await req.flush();
      final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 12));
      if (res.statusCode != 200) {
        await res.drain<void>();
        return null;
      }
      final Map<String, dynamic> decoded = jsonDecode(await utf8.decodeStream(res)) as Map<String, dynamic>;
      final List<dynamic> files = (decoded['files'] as List<dynamic>?) ?? const <dynamic>[];
      for (final dynamic item in files) {
        if (item is Map && item['fileName'] == 'tunnel_info.json' && item['url'] != null) {
          final HttpClientRequest fReq = await client.getUrl(Uri.parse('${item['url']}'));
          fReq.headers.set(HttpHeaders.connectionHeader, 'close');
          final HttpClientResponse fRes = await fReq.close().timeout(const Duration(seconds: 10));
          if (fRes.statusCode == 200) {
            final Map<String, dynamic> info =
                jsonDecode(await utf8.decodeStream(fRes)) as Map<String, dynamic>;
            final String tUrl = '${info['tunnel_url'] ?? ''}'.trim();
            final String tTok = '${info['control_token'] ?? ''}'.trim();
            if (tUrl.startsWith('https://')) {
              return (tunnelUrl: tUrl, controlToken: tTok);
            }
          }
        }
      }
      final String logText = '${decoded['log'] ?? ''}';
      final List<RegExpMatch> urls = RegExp(
        r'https://[a-z0-9-]+\.trycloudflare\.com',
        caseSensitive: false,
      ).allMatches(logText).toList();
      if (urls.isNotEmpty) {
        final RegExpMatch? tokMatch = RegExp(r'TUNNEL_READY_TOKEN=([A-Za-z0-9_-]+)').firstMatch(logText);
        return (
          tunnelUrl: urls.last.group(0)!,
          controlToken: tokMatch?.group(1) ?? '',
        );
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<String> fetchProxyReason(String serverUrl) async {
    if (!isConfiguredUrl(serverUrl)) {
      return 'Nenhuma URL na nuvem configurada. Motivo: informe o link do Render/VPS ou KAGGLE_KEY em "Configurar Nuvem".';
    }
    final HttpClient client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
    try {
      final Uri statusUri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/gpu/status');
      final HttpClientRequest req = await client.getUrl(statusUri);
      req.headers.set(HttpHeaders.connectionHeader, 'close');
      final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 8));
      final String body = await utf8.decodeStream(res).catchError((_) => '');
      if (res.statusCode == 200) {
        final Object? parsed = jsonDecode(body);
        if (parsed is Map && parsed['reason'] != null && '${parsed['reason']}'.trim().isNotEmpty) {
          return '${parsed['reason']}'.trim();
        }
      }
      return '';
    } catch (_) {
      return '';
    } finally {
      client.close(force: true);
    }
  }

  static Future<bool> wakeServer(
    String serverUrl, {
    required bool Function() shouldContinue,
    void Function(String status)? onStatus,
    void Function(ChatbotHealthInfo info)? onHealthy,
    bool failFastOnQueue = false,
  }) async {
    if (!isConfiguredUrl(serverUrl)) return false;
    final Stopwatch watch = Stopwatch()..start();
    while (shouldContinue() && watch.elapsed < const Duration(seconds: 90)) {
      final ChatbotGpuStatus? st = await checkGpuStatus(serverUrl, passive: false);
      if (st != null && st.active && st.health != null) {
        onHealthy?.call(st.health!);
        return true;
      }
      if (!shouldContinue()) return false;
      if (st != null && st.isCloudProxy && !st.active) {
        if (st.reason.isNotEmpty) {
          onStatus?.call(st.reason);
        }
        if (failFastOnQueue && (st.sessionState == 'QUEUED' || st.sessionState.isEmpty || st.sessionState == 'ERROR')) {
          return false;
        }
      } else {
        onStatus?.call('Conectando ao Gemma 4 31B no Kaggle (${watch.elapsed.inSeconds}s)...');
      }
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
    String track = 'general',
    String? kcId,
    bool useChandraOcr = false,
    bool saveToR2 = false,
    String apiProvider = '',
    String apiKey = '',
    String apiBase = '',
    String apiModel = '',
    void Function(String status)? onStatus,
    bool ensureWarm = true,
  }) async* {
    if (!isConfiguredUrl(serverUrl)) {
      throw const HttpException('URL na nuvem ainda não configurada.');
    }
    if (ensureWarm) {
      final ChatbotHealthInfo? fastCheck =
          await checkHealth(serverUrl, timeout: const Duration(seconds: 5), passive: false);
      if (fastCheck == null) {
        onStatus?.call('Acordando GPU na nuvem...');
        final bool woke = await wakeServer(
          serverUrl,
          shouldContinue: () => true,
          onStatus: onStatus,
        );
        if (!woke) {
          throw const HttpException('GPU desligada ou indisponível na nuvem.');
        }
      }
    }

    final Uri chatUri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/chat/stream');
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 25)
      ..idleTimeout = const Duration(seconds: 5);
    try {
      onStatus?.call(
        imageBytes != null && useChandraOcr
            ? 'Lendo letra cursiva (Chandra OCR 2)...'
            : (thinking ? 'Gemma 4 31B pensando...' : 'Gerando resposta...'),
      );
      final HttpClientRequest req = await client.postUrl(chatUri);
      req.headers.set(HttpHeaders.connectionHeader, 'close');
      _applyPoolHeaders(
        req,
        apiProvider: apiProvider,
        apiKey: apiKey,
        apiBase: apiBase,
        apiModel: apiModel,
      );
      _writeJson(req, <String, Object?>{
        'messages': messages,
        'thinking': thinking,
        if (track != 'general') 'track': track,
        if (kcId != null && kcId.isNotEmpty) 'kc_id': kcId,
        if (imageBytes != null) 'image_b64': base64Encode(imageBytes),
        if (imageBytes != null) 'image_mime': imageMime,
        if (imageBytes != null && useChandraOcr) 'use_chandra_ocr': true,
        if (imageBytes != null && saveToR2) 'save_to_r2': true,
        if (fileName != null) 'file_name': fileName,
        if (fileText != null) 'file_text': fileText,
      });
      await req.flush();
      final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 240));
      if (res.statusCode == 404) {
        await res.drain<void>();
        // Se apontar direto para /v1 OpenAI-compatible puro (ex.: llama-server sem wrapper).
        yield* _streamOpenAiChatCompletions(
          serverUrl: serverUrl,
          messages: messages,
          thinking: thinking,
          imageBytes: imageBytes,
          imageMime: imageMime,
          fileName: fileName,
          fileText: fileText,
        );
        return;
      }
      if (res.statusCode != 200) {
        final String errBody = await utf8.decodeStream(res).catchError((_) => '');
        throw HttpException(explainHttpStatus(res.statusCode, errBody, serverUrl: serverUrl));
      }
      await for (final String line
          in res.transform(utf8.decoder).transform(const LineSplitter()).timeout(const Duration(seconds: 240))) {
        if (!line.startsWith('data: ')) continue;
        final String payload = line.substring(6).trim();
        if (payload.isEmpty) continue;
        Map<String, Object?>? ev;
        try {
          final Object? parsed = jsonDecode(payload);
          if (parsed is Map) ev = parsed.cast<String, Object?>();
        } catch (_) {}
        if (ev == null) continue;
        final String evType = '${ev['type'] ?? ''}';
        final String delta = '${ev['delta'] ?? ev['text'] ?? ''}';
        if (evType == 'error') {
          throw HttpException(delta.isNotEmpty ? delta : 'Erro no servidor na nuvem');
        }
        if (evType == 'ocr') {
          yield ChatStreamEvent(
            type: 'ocr',
            delta: '${ev['text'] ?? ''}',
            ocrEngine: '${ev['engine'] ?? 'datalab-to/chandra-ocr-2'}',
          );
          continue;
        }
        if (evType == 'highlights') {
          final List<VisualHighlightBox> boxes = ((ev['items'] as List?) ?? const <dynamic>[])
              .map(VisualHighlightBox.fromJson)
              .whereType<VisualHighlightBox>()
              .toList();
          yield ChatStreamEvent(type: 'highlights', highlights: boxes);
          continue;
        }
        yield ChatStreamEvent(type: evType, delta: delta);
      }
    } finally {
      client.close(force: true);
    }
  }

  static Stream<ChatStreamEvent> _streamOpenAiChatCompletions({
    required String serverUrl,
    required List<Map<String, String>> messages,
    required bool thinking,
    Uint8List? imageBytes,
    String imageMime = 'image/jpeg',
    String? fileName,
    String? fileText,
  }) async* {
    final Uri uri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/v1/chat/completions');
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..idleTimeout = const Duration(seconds: 5);
    try {
      final List<Map<String, Object?>> oaiMsgs = messages
          .map((Map<String, String> m) => <String, Object?>{'role': m['role'], 'content': m['content']})
          .toList();
      if (oaiMsgs.isNotEmpty) {
        String lastText = '${oaiMsgs.last['content'] ?? ''}';
        if (fileText != null && fileText.isNotEmpty) {
          lastText = '[Arquivo: ${fileName ?? 'documento'}]\n$fileText\n\n$lastText';
        }
        if (imageBytes != null) {
          oaiMsgs.last['content'] = <Map<String, Object?>>[
            <String, Object?>{'type': 'text', 'text': lastText},
            <String, Object?>{
              'type': 'image_url',
              'image_url': <String, Object?>{'url': 'data:$imageMime;base64,${base64Encode(imageBytes)}'},
            },
          ];
        } else {
          oaiMsgs.last['content'] = lastText;
        }
      }

      final HttpClientRequest req = await client.postUrl(uri);
      req.headers.set(HttpHeaders.connectionHeader, 'close');
      _writeJson(req, <String, Object?>{
        'model': 'gemma-4-31B-it-uncensored-heretic-v2',
        'messages': oaiMsgs,
        'stream': true,
        'cache_prompt': true,
        'chat_template_kwargs': <String, Object?>{'enable_thinking': thinking},
      });
      await req.flush();
      final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 180));
      if (res.statusCode != 200) {
        final String errBody = await utf8.decodeStream(res).catchError((_) => '');
        throw HttpException(explainHttpStatus(res.statusCode, errBody, serverUrl: serverUrl));
      }
      await for (final String line
          in res.transform(utf8.decoder).transform(const LineSplitter()).timeout(const Duration(seconds: 180))) {
        if (!line.startsWith('data: ')) continue;
        final String dataStr = line.substring(6).trim();
        if (dataStr == '[DONE]') {
          yield const ChatStreamEvent(type: 'done');
          break;
        }
        try {
          final Map<String, dynamic> chunk = jsonDecode(dataStr) as Map<String, dynamic>;
          final List<dynamic>? choices = chunk['choices'] as List<dynamic>?;
          if (choices == null || choices.isEmpty) continue;
          final Map<String, dynamic> delta =
              ((choices.first as Map)['delta'] as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{};
          final String? thought = delta['reasoning_content'] as String?;
          if (thought != null && thought.isNotEmpty) {
            yield ChatStreamEvent(type: 'thinking', delta: thought);
          }
          final String? content = delta['content'] as String?;
          if (content != null && content.isNotEmpty) {
            yield ChatStreamEvent(type: 'content', delta: content);
          }
        } catch (_) {}
      }
    } finally {
      client.close(force: true);
    }
  }

  static Future<GpuControlResult> stopRemoteGpu(
    String serverUrl, {
    String controlToken = '',
  }) async {
    if (!isConfiguredUrl(serverUrl)) {
      return const GpuControlResult(ok: true, message: 'Servidor já estava desligado.');
    }
    final HttpClient client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      for (final String path in const <String>['/gpu/stop', '/shutdown']) {
        final Uri uri = buildEndpointUri(serverUrl, websocket: false, httpPath: path);
        final HttpClientRequest req = await client.postUrl(uri);
        req.headers.set(HttpHeaders.connectionHeader, 'close');
        if (controlToken.trim().isNotEmpty) {
          req.headers.set('X-GPU-Control-Token', controlToken.trim());
        }
        _writeJson(req, <String, Object?>{'token': controlToken.trim()});
        await req.flush();
        final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 10));
        final String body = await utf8.decodeStream(res).catchError((_) => '');
        if (res.statusCode == 200 || res.statusCode == 202) {
          return const GpuControlResult(
            ok: true,
            message: 'GPU Kaggle desligada com segurança (relógio da cota parado).',
          );
        }
        if (res.statusCode == 403) {
          return const GpuControlResult(
            ok: false,
            message: 'Acesso negado (HTTP 403). Motivo: GPU_CONTROL_TOKEN não confere com o token configurado no Kaggle/Render.',
          );
        }
        if (res.statusCode != 404) {
          return GpuControlResult(ok: false, message: explainHttpStatus(res.statusCode, body, serverUrl: serverUrl));
        }
      }
      return const GpuControlResult(ok: true, message: 'Servidor já estava desligado.');
    } catch (e) {
      return GpuControlResult(ok: false, message: explainError(e, serverUrl: serverUrl));
    } finally {
      client.close(force: true);
    }
  }

  static Future<GpuControlResult> startRemoteGpu(
    String serverUrl, {
    String kaggleUsername = '',
    String kaggleKey = '',
    String kernelSlug = '',
    String controlToken = '',
  }) async {
    final HttpClient client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      // 1. Se houver servidor na nuvem (Render/VPS) configurado, aciona `/gpu/start` por ele.
      if (isConfiguredUrl(serverUrl)) {
        try {
          final Uri startUri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/gpu/start');
          final HttpClientRequest req = await client.postUrl(startUri);
          req.headers.set(HttpHeaders.connectionHeader, 'close');
          _writeJson(req, const <String, Object?>{});
          await req.flush();
          final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 25));
          final String body = await utf8.decodeStream(res).catchError((_) => '');
          if (res.statusCode == 200) {
            final Map<String, dynamic> decoded = jsonDecode(body) as Map<String, dynamic>;
            final String stLower = '${decoded['state'] ?? ''}'.trim().toLowerCase();
            if (decoded['ok'] == true) {
              return GpuControlResult(
                ok: true,
                sessionState: stLower == 'active' ? 'ACTIVE' : 'QUEUED',
                message: '${decoded['detail'] ?? 'Sessão Kaggle iniciada!'}',
              );
            }
            if (stLower == 'queued' || stLower == 'running') {
              return GpuControlResult(
                ok: false,
                sessionState: stLower.toUpperCase(),
                message: '${decoded['detail'] ?? 'Sessão Kaggle já está na fila ($stLower).'}',
              );
            }
            if ('${decoded['detail'] ?? ''}'.trim().isNotEmpty &&
                (kaggleUsername.trim().isEmpty || kaggleKey.trim().isEmpty)) {
              return GpuControlResult(
                ok: false,
                needsManualTunnel: decoded['needs_manual_start'] == true,
                message: 'Falha ao ligar GPU pelo proxy na nuvem. Motivo: ${decoded['detail']}',
              );
            }
          } else if (kaggleUsername.trim().isEmpty || kaggleKey.trim().isEmpty) {
            return GpuControlResult(
              ok: false,
              needsManualTunnel: true,
              message: explainHttpStatus(res.statusCode, body, serverUrl: serverUrl),
            );
          }
        } catch (err) {
          if (kaggleUsername.trim().isEmpty || kaggleKey.trim().isEmpty) {
            return GpuControlResult(
              ok: false,
              needsManualTunnel: true,
              message: explainError(err, serverUrl: serverUrl),
            );
          }
        }
      }

      // 2. Se possuir credenciais Kaggle configuradas no app, dispara `kernels/push` direto na API oficial.
      if (kaggleUsername.trim().isNotEmpty && kaggleKey.trim().isNotEmpty) {
        final String slug = kernelSlug.trim().isNotEmpty
            ? kernelSlug.trim()
            : '${kaggleUsername.trim()}/chatbot-heretic-kaggle';
        final String basic = base64Encode(utf8.encode('${kaggleUsername.trim()}:${kaggleKey.trim()}'));
        final String trimmedSrv = serverUrl.trim().replaceFirst(RegExp(r'/+$'), '');
        final bool hasProxyRender = trimmedSrv.startsWith('https://') && !trimmedSrv.contains('trycloudflare.com');
        final String scriptText =
            "import os, time, urllib.request\n"
            "${controlToken.trim().isNotEmpty ? "os.environ['GPU_CONTROL_TOKEN'] = '${controlToken.trim()}'\n" : ''}"
            "${hasProxyRender ? "os.environ['RENDER_URL'] = '$trimmedSrv'\n" : ''}"
            "os.environ['KAGGLE_IDLE_MINUTES'] = '10'\n"
            "urllib.request.urlretrieve(f'https://raw.githubusercontent.com/jonataskettle19-glitch/Chatbot/main/kaggle_heretic_server.py?t={int(time.time())}', 'kaggle_heretic_server.py')\n"
            "exec(open('kaggle_heretic_server.py').read(), {'__name__': '__main__'})\n";
        final Uri pushUri = Uri.parse('https://www.kaggle.com/api/v1/kernels/push');
        final HttpClientRequest kReq = await client.postUrl(pushUri);
        kReq.headers.set(HttpHeaders.authorizationHeader, 'Basic $basic');
        kReq.headers.set(HttpHeaders.connectionHeader, 'close');
        _writeJson(kReq, <String, Object?>{
          'slug': slug,
          'newTitle': 'chatbot-heretic-kaggle',
          'text': scriptText,
          'language': 'python',
          'kernelType': 'script',
          'isPrivate': true,
          'enableGpu': true,
          'enableInternet': true,
          'machineShape': 'NvidiaTeslaT4',
        });
        await kReq.flush();
        final HttpClientResponse kRes = await kResTimeout(kReq);
        final String kBody = await utf8.decodeStream(kRes).catchError((_) => '');
        String kApiErr = '';
        bool hasKApiErr = false;
        try {
          final Object? parsed = jsonDecode(kBody);
          if (parsed is Map) {
            hasKApiErr = parsed['hasError'] == true;
            kApiErr = '${parsed['error'] ?? parsed['errorNullable'] ?? ''}'.trim();
          }
        } catch (_) {}
        if (kRes.statusCode >= 200 && kRes.statusCode < 300 && !hasKApiErr && kApiErr.isEmpty) {
          return GpuControlResult(
            ok: true,
            message: 'Notebook "$slug" iniciado na nuvem Kaggle (2x T4). Buscando túnel automaticamente...',
            needsManualTunnel: false,
          );
        }
        if (kApiErr.contains('Maximum batch GPU session count')) {
          return GpuControlResult(
            ok: false,
            message: 'Kaggle bloqueou novo boot: limite de 2 sessões GPU na fila/ativas atingido. '
                'Motivo: cancele as sessões antigas em kaggle.com -> Active Events.',
            needsManualTunnel: false,
          );
        }
        return GpuControlResult(
          ok: false,
          message: kApiErr.isNotEmpty
              ? 'Kaggle recusou o início da GPU: $kApiErr'
              : explainHttpStatus(kRes.statusCode, kBody, serverUrl: 'https://www.kaggle.com'),
          needsManualTunnel: true,
        );
      }

      return const GpuControlResult(
        ok: false,
        needsManualTunnel: true,
        message: 'Configure a URL do Render/VPS ou credenciais Kaggle na nuvem (nunca localhost).',
      );
    } finally {
      client.close(force: true);
    }
  }

  static Future<HttpClientResponse> kResTimeout(HttpClientRequest req) =>
      req.close().timeout(const Duration(seconds: 25));

  static Future<({String text, String errorReason})> transcribePcm16WithReason({
    required String serverUrl,
    required Uint8List pcmBytes,
    bool streaming = false,
    String apiProvider = '',
    String apiKey = '',
    String apiBase = '',
    String apiModel = '',
  }) async {
    if (!isConfiguredUrl(serverUrl)) {
      return (text: '', errorReason: 'URL na nuvem não configurada para transcrição.');
    }
    if (pcmBytes.length < 1600) {
      return (text: '', errorReason: '');
    }
    final Uri uri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/transcribe');
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..idleTimeout = const Duration(seconds: 5);
    try {
      final HttpClientRequest req = await client.postUrl(uri);
      req.headers.set(HttpHeaders.connectionHeader, 'close');
      _applyPoolHeaders(
        req,
        apiProvider: apiProvider,
        apiKey: apiKey,
        apiBase: apiBase,
        apiModel: apiModel,
      );
      _writeJson(req, <String, Object?>{
        'audio_b64': base64Encode(pcmBytes),
        'sample_rate': 16000,
        'streaming': streaming,
      });
      await req.flush();
      final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 40));
      final String body = await utf8.decodeStream(res).catchError((_) => '');
      if (res.statusCode != 200) {
        return (
          text: '',
          errorReason: explainHttpStatus(res.statusCode, body, serverUrl: serverUrl),
        );
      }
      final Map<String, Object?> decoded = (jsonDecode(body) as Map).cast<String, Object?>();
      return (text: '${decoded['text'] ?? ''}'.trim(), errorReason: '');
    } catch (err) {
      return (text: '', errorReason: explainError(err, serverUrl: serverUrl));
    } finally {
      client.close(force: true);
    }
  }

  static Future<String> transcribePcm16({
    required String serverUrl,
    required Uint8List pcmBytes,
    bool streaming = false,
  }) async {
    final ({String text, String errorReason}) res = await transcribePcm16WithReason(
      serverUrl: serverUrl,
      pcmBytes: pcmBytes,
      streaming: streaming,
    );
    return res.text;
  }

  static Stream<Uint8List> streamSpeech({
    required String serverUrl,
    required String text,
    String voice = 'fem',
    String apiProvider = '',
    String apiKey = '',
    String apiBase = '',
    String apiModel = '',
    bool preferCpuTts = false,
  }) async* {
    if (!isConfiguredUrl(serverUrl)) {
      throw const HttpException('URL na nuvem ainda não configurada.');
    }
    final Uri uri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/synthesize');
    final HttpClient client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 25)
      ..idleTimeout = const Duration(seconds: 5);
    try {
      final HttpClientRequest req = await client.postUrl(uri);
      req.headers.set(HttpHeaders.connectionHeader, 'close');
      _applyPoolHeaders(
        req,
        apiProvider: apiProvider,
        apiKey: apiKey,
        apiBase: apiBase,
        apiModel: apiModel,
      );
      if (preferCpuTts) {
        req.headers.set('X-TTS-Mode', 'cpu');
      }
      _writeJson(req, <String, Object?>{
        'text': text,
        'voice': voice,
        if (preferCpuTts) 'tts_mode': 'cpu',
      });
      await req.flush();
      final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 90));
      if (res.statusCode != 200) {
        final String errBody = await utf8.decodeStream(res).catchError((_) => '');
        throw HttpException(explainHttpStatus(res.statusCode, errBody, serverUrl: serverUrl));
      }
      await for (final List<int> chunk in res) {
        if (chunk.isNotEmpty) yield Uint8List.fromList(chunk);
      }
    } finally {
      client.close(force: true);
    }
  }

  // ---------------- FSRS-7 + BKT/Graph-KT (100% CPU · $0 GPU) ----------------

  static Future<FsrsDashboardData?> fetchFsrsDashboard(
    String serverUrl, {
    String track = 'enem',
    String userId = 'default',
    String? lastKcId,
  }) async {
    if (!isConfiguredUrl(serverUrl)) return null;
    final Uri base = buildEndpointUri(serverUrl, websocket: false, httpPath: '/fsrs/dashboard');
    final Uri uri = base.replace(queryParameters: <String, String>{
      'track': track == 'concurso' ? 'concurso' : 'enem',
      'user_id': userId,
      if (lastKcId != null && lastKcId.isNotEmpty) 'last_kc_id': lastKcId,
    });
    final HttpClient client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final HttpClientRequest req = await client.getUrl(uri);
      req.headers.set(HttpHeaders.connectionHeader, 'close');
      final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 15));
      final String body = await utf8.decodeStream(res);
      if (res.statusCode != 200) {
        throw HttpException(explainHttpStatus(res.statusCode, body, serverUrl: serverUrl));
      }
      final Object? parsed = jsonDecode(body);
      if (parsed is Map) {
        return FsrsDashboardData.fromJson(parsed.cast<String, dynamic>());
      }
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<({bool ok, String intervalDisplay, String? weakPrereqTitle, String message})>
      submitFsrsReview(
    String serverUrl, {
    required String kcId,
    required int rating,
    String userId = 'default',
    String source = 'chat',
    String note = '',
  }) async {
    if (!isConfiguredUrl(serverUrl)) {
      return (
        ok: false,
        intervalDisplay: '',
        weakPrereqTitle: null,
        message: 'Servidor na nuvem não configurado.',
      );
    }
    final Uri uri = buildEndpointUri(serverUrl, websocket: false, httpPath: '/fsrs/review');
    final HttpClient client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final HttpClientRequest req = await client.postUrl(uri);
      req.headers.set(HttpHeaders.connectionHeader, 'close');
      _writeJson(req, <String, Object?>{
        'kc_id': kcId,
        'rating': rating.clamp(1, 4),
        'user_id': userId,
        'source': source,
        'note': note,
      });
      await req.flush();
      final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 15));
      final String body = await utf8.decodeStream(res);
      if (res.statusCode == 200) {
        final Map<String, dynamic> d = (jsonDecode(body) as Map).cast<String, dynamic>();
        final Map<String, dynamic> log =
            (d['log'] is Map) ? (d['log'] as Map).cast<String, dynamic>() : const <String, dynamic>{};
        final Map<String, dynamic>? weak =
            (d['weak_prerequisite'] is Map) ? (d['weak_prerequisite'] as Map).cast<String, dynamic>() : null;
        final String iv = '${log['interval_display'] ?? ''}';
        return (
          ok: true,
          intervalDisplay: iv.isNotEmpty ? iv : 'em breve',
          weakPrereqTitle: weak != null ? '${weak['title'] ?? ''}' : null,
          message: 'Revisão registrada no FSRS-7.',
        );
      }
      return (
        ok: false,
        intervalDisplay: '',
        weakPrereqTitle: null,
        message: explainHttpStatus(res.statusCode, body, serverUrl: serverUrl),
      );
    } catch (e) {
      return (
        ok: false,
        intervalDisplay: '',
        weakPrereqTitle: null,
        message: explainError(e, serverUrl: serverUrl),
      );
    } finally {
      client.close(force: true);
    }
  }
}
