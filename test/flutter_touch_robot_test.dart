import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:chatbot/models/chat_models.dart';
import 'package:chatbot/screens/chatbot_home_screen.dart';
import 'package:chatbot/services/chatbot_api.dart';
import 'package:chatbot/theme/chatbot_tokens.dart';

void _mockNativeAudioChannels() {
  final TestDefaultBinaryMessenger messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  messenger.setMockMethodCallHandler(
    const MethodChannel('com.llfbandit.record/messages'),
    (MethodCall call) async {
      if (call.method == 'hasPermission') return true;
      if (call.method == 'isRecording') return false;
      return null;
    },
  );
  messenger.setMockMethodCallHandler(
    const MethodChannel('flutter_pcm_sound/methods'),
    (MethodCall call) async => true,
  );
  messenger.setMockMethodCallHandler(
    const MethodChannel('com.chatbot/hifi_audio'),
    (MethodCall call) async => null,
  );
  messenger.setMockMethodCallHandler(
    const MethodChannel('com.chatbot/speech_asr'),
    (MethodCall call) async {
      if (call.method == 'startListening') {
        Future<void>.microtask(() async {
          await messenger.handlePlatformMessage(
            'com.chatbot/speech_asr',
            const StandardMethodCodec().encodeMethodCall(
              const MethodCall('onPartial', 'Qual a capital da França'),
            ),
            (_) {},
          );
          await messenger.handlePlatformMessage(
            'com.chatbot/speech_asr',
            const StandardMethodCodec().encodeMethodCall(
              const MethodCall('onRms', 0.8),
            ),
            (_) {},
          );
        });
        return true;
      }
      return true;
    },
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    _mockNativeAudioChannels();
  });

  group('Zero Localhost + Nuvem em Primeiro Lugar', () {
    test('ChatbotSettings descarta localhost/127.0.0.1 e usa URL Render padrão + mensagens PT-BR', () async {
      expect(kDefaultChatbotUrl, 'https://chatbot-008g.onrender.com');
      SharedPreferences.setMockInitialValues(<String, Object>{
        'chatbot_server_url': 'http://localhost:8080',
        'chatbot_voice': 'male',
        'chatbot_mode': 'thinking',
      });
      final ChatbotSettings loaded = await ChatbotSettings.load();
      expect(loaded.serverUrl, kDefaultChatbotUrl);
      expect(loaded.serverUrl.contains('localhost'), isFalse);
      expect(loaded.voice, 'male');
      expect(loaded.mode, ChatMode.thinking);

      expect(
        ChatbotApiClient.explainHttpStatus(503, '{"detail":"GPU Kaggle na fila (QUEUED)."}'),
        contains('QUEUED'),
      );
      expect(
        ChatbotApiClient.explainError(
          const SocketException('Failed host lookup'),
          serverUrl: 'https://chatbot-008g.onrender.com',
        ),
        contains('Motivo:'),
      );

      SharedPreferences.setMockInitialValues(<String, Object>{
        'chatbot_server_url': 'https://meu-vps-custom.com',
      });
      final ChatbotSettings cloud = await ChatbotSettings.load();
      expect(cloud.serverUrl, 'https://meu-vps-custom.com');
    });

    testWidgets('Sem URL na nuvem, tocar Ligar GPU ou enviar prompt abre diálogo sem tentar localhost',
        (WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
          home: const ChatbotHomeScreen(
            initialSettings: ChatbotSettings(serverUrl: '', voice: 'fem', mode: ChatMode.fast),
            initialHistory: <ChatConversation>[],
            autoWarmOnStart: false,
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Configurar Nuvem'), findsOneWidget);
      await tester.tap(find.text('Ligar GPU'));
      await tester.pumpAndSettle();

      expect(find.text('Motor da IA (Pool <1s ou Modal)'), findsOneWidget);
      expect(find.text('Chutes Heretic'), findsOneWidget);
      expect(find.text('NVIDIA \$0'), findsOneWidget);
      expect(find.textContaining('localhost'), findsNothing);
      await tester.tap(find.text('Cancelar'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'oi nuvem');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pumpAndSettle();

      expect(find.textContaining('Nenhum servidor na nuvem configurado'), findsOneWidget);
      expect(find.textContaining('localhost:8080'), findsNothing);
      if (find.text('Cancelar').evaluate().isNotEmpty) {
        await tester.tap(find.text('Cancelar'));
        await tester.pumpAndSettle();
      }
    });
  });

  group('Robô de Toque Completo (Fluxo E2E Flutter + SSE + TTS + WS Live)', () {
    testWidgets('Percorre Drawer, Voz Fixa, Pensar, Prompt Real, Ouvir, Histórico, Voz Live e Desligar',
        (WidgetTester tester) async {
      final HttpOverrides? prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      String synthVoiceSeen = '';
      String shutdownTokenSeen = '';
      bool liveWsConnected = false;
      final Uint8List fakePcm24k = Uint8List.fromList(List<int>.filled(64, 1));

      late HttpServer server;
      await tester.runAsync(() async {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((HttpRequest req) async {
          if (req.uri.path == '/health') {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode(<String, Object?>{
              'status': 'ok',
              'provider': 'kaggle-2x-t4',
              'brain': 'gemma-4-31B-it-uncensored-heretic-v2',
              'ear': 'Qwen/Qwen3-ASR-1.7B',
              'mouth': 'Qwen/Qwen3-TTS-12Hz-1.7B-Base',
              'uptime_seconds': 24,
            }));
            await req.response.close();
            return;
          }
          if (req.uri.path == '/chat/stream') {
            final Map<String, Object?> body =
                (jsonDecode(await utf8.decoder.bind(req).join()) as Map).cast<String, Object?>();
            expect(body['thinking'], isTrue);
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.set(HttpHeaders.contentTypeHeader, 'text/event-stream; charset=utf-8');
            req.response.write('data: {"type":"thinking","delta":"Passo 1: entropia mede desordem."}\n\n');
            req.response.write('data: {"type":"content","delta":"Entropia mede o grau de desordem de um sistema."}\n\n');
            req.response.write('data: {"type":"done"}\n\n');
            await req.response.close();
            return;
          }
          if (req.uri.path == '/synthesize') {
            final Map<String, Object?> body =
                (jsonDecode(await utf8.decoder.bind(req).join()) as Map).cast<String, Object?>();
            synthVoiceSeen = '${body['voice'] ?? ''}';
            req.response.statusCode = HttpStatus.ok;
            req.response.add(fakePcm24k);
            await req.response.close();
            return;
          }
          if (req.uri.path == '/ws/live' && WebSocketTransformer.isUpgradeRequest(req)) {
            liveWsConnected = true;
            final WebSocket ws = await WebSocketTransformer.upgrade(req);
            ws.listen((dynamic raw) async {
              final Map<String, dynamic> msg = jsonDecode(raw as String) as Map<String, dynamic>;
              final String t = '${msg['type'] ?? ''}';
              if (t == 'auth') {
                ws.add(jsonEncode(<String, Object?>{'type': 'ready'}));
              } else if (t == 'start_live') {
                ws.add(jsonEncode(<String, Object?>{'type': 'live_started'}));
              } else if (t == 'stop') {
                ws.add(jsonEncode(<String, Object?>{'type': 'live_stopped'}));
                await ws.close();
              }
            });
            return;
          }
          if (req.uri.path == '/shutdown') {
            shutdownTokenSeen = req.headers.value('x-gpu-control-token') ?? '';
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write('{"status":"stopping"}');
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });
      });
      addTearDown(() => server.close(force: true));

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
          home: const ChatbotHomeScreen(
            initialSettings: ChatbotSettings(serverUrl: '', voice: 'fem', mode: ChatMode.fast),
            initialHistory: <ChatConversation>[],
            autoWarmOnStart: false,
          ),
        ),
      );
      await tester.pump();

      // 1. Toca em Configurar Nuvem, expande ajustes avançados, preenche URL + token e conecta
      await tester.tap(find.text('Configurar Nuvem'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Modal L40S'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Mostrar ajustes avançados (URL / Modelo / Kaggle)'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'URL do Servidor Proxy (Render / VPS)'),
        'http://127.0.0.1:${server.port}',
      );
      await tester.enterText(
        find.widgetWithText(TextField, 'GPU_CONTROL_TOKEN (opcional)'),
        'token-robo-99',
      );
      await tester.tap(find.text('Conectar'));
      await tester.pump();

      await tester.runAsync(() async {
        final DateTime deadline = DateTime.now().add(const Duration(seconds: 4));
        while (DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await tester.pump();
          if (find.textContaining('GPU KAGGLE: ATIVA').evaluate().isNotEmpty) break;
        }
      });
      expect(find.textContaining('GPU KAGGLE: ATIVA'), findsOneWidget);

      // 2. Abre Drawer e fixa a voz Lucas (Masc)
      await tester.tap(find.byTooltip('Menu e histórico'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Lucas (Masc)'));
      await tester.pump();
      Navigator.of(tester.element(find.byType(Drawer))).pop();
      await tester.pumpAndSettle();

      // 3. Alterna Rápido -> Pensar, digita prompt real e envia
      await tester.tap(find.text('Rápido'));
      await tester.pump();
      expect(find.text('Pensar'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'Explique entropia');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pump();

      await tester.runAsync(() async {
        final DateTime deadline = DateTime.now().add(const Duration(seconds: 5));
        while (DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await tester.pump();
          if (find.text('Entropia mede o grau de desordem de um sistema.').evaluate().isNotEmpty) break;
        }
      });
      await tester.pump();

      // Abre cadeia de pensamento colapsada
      await tester.tap(find.textContaining('Cadeia de pensamento'));
      await tester.pump();
      expect(find.text('Passo 1: entropia mede desordem.'), findsOneWidget);

      // 4. Toca em Ouvir e verifica que pediu voz masculina selecionada no Drawer
      await tester.ensureVisible(find.text('Ouvir'));
      await tester.pump();
      await tester.tap(find.text('Ouvir'));
      await tester.pump();
      await tester.runAsync(() async {
        final DateTime deadline = DateTime.now().add(const Duration(seconds: 4));
        while (DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await tester.pump();
          if (synthVoiceSeen.isNotEmpty) break;
        }
      });
      expect(synthVoiceSeen, 'male');

      // 5. Abre Nova conversa e verifica histórico salvo no Drawer
      await tester.tap(find.byTooltip('Nova conversa'));
      await tester.pump();
      expect(find.text('Fazer uma pergunta'), findsOneWidget);
      await tester.tap(find.byTooltip('Menu e histórico'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Explique entropia'), findsOneWidget);
      await tester.tap(find.textContaining('Explique entropia'));
      await tester.pumpAndSettle();

      // 6. Entra na tela Voz em Tempo Real (/ws/live), valida conexão e sai
      await tester.tap(find.byTooltip('Conversar em tempo real'));
      await tester.pump();
      await tester.runAsync(() async {
        final DateTime deadline = DateTime.now().add(const Duration(seconds: 4));
        while (DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await tester.pump();
          if (liveWsConnected) break;
        }
      });
      expect(liveWsConnected, isTrue);
      Navigator.of(tester.element(find.byType(Scaffold).last)).pop();
      await tester.pumpAndSettle();

      // 7. Desliga a GPU remotamente com o token configurado e aguarda conclusão limpa
      await tester.tap(find.textContaining('Desligar GPU'));
      await tester.pump();
      await tester.runAsync(() async {
        final DateTime deadline = DateTime.now().add(const Duration(seconds: 4));
        while (DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await tester.pump();
          if (shutdownTokenSeen.isNotEmpty && find.text('Ligar GPU').evaluate().isNotEmpty) break;
        }
      });
      await tester.pump(const Duration(seconds: 12));
      expect(shutdownTokenSeen, 'token-robo-99');
      expect(find.text('Ligar GPU'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Ditado por microfone transcreve ao vivo via fallback PT-BR mesmo com GPU desligada e expõe erro 503',
        (WidgetTester tester) async {
      final HttpOverrides? prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      late HttpServer srv503;
      await tester.runAsync(() async {
        srv503 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        srv503.listen((HttpRequest req) async {
          req.response.statusCode = HttpStatus.serviceUnavailable;
          req.response.headers.contentType = ContentType.json;
          req.response.write('{"detail":"GPU Kaggle na fila aguardando 2x T4 disponíveis (status: QUEUED)."}');
          await req.response.close();
        });
      });
      addTearDown(() => srv503.close(force: true));

      final ({String text, String errorReason}) asrRes = await tester.runAsync(
        () => ChatbotApiClient.transcribePcm16WithReason(
          serverUrl: 'http://127.0.0.1:${srv503.port}',
          pcmBytes: Uint8List(3200),
        ),
      ) as ({String text, String errorReason});
      expect(asrRes.text, isEmpty);
      expect(asrRes.errorReason, contains('QUEUED'));

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
          home: const ChatbotHomeScreen(
            initialSettings: ChatbotSettings.defaults,
            initialHistory: <ChatConversation>[],
            autoWarmOnStart: false,
          ),
        ),
      );
      await tester.pump();

      // Toca no microfone, fala e confirma com ✓
      await tester.tap(find.byTooltip('Ditar pergunta ao vivo'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('Qual a capital da França'), findsOneWidget);

      await tester.tap(find.byTooltip('Confirmar texto ditado'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();

      final TextField input = tester.widget<TextField>(find.byType(TextField));
      expect(input.controller?.text, 'Qual a capital da França');
      expect(tester.takeException(), isNull);
    });

    testWidgets('Render Proxy /health 200 com GPU QUEUED nunca finge GPU ativa e mostra estado QUEUED real',
        (WidgetTester tester) async {
      final HttpOverrides? prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      late HttpServer proxySrv;
      await tester.runAsync(() async {
        proxySrv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        proxySrv.listen((HttpRequest req) async {
          req.response.headers.contentType = ContentType.json;
          if (req.uri.path == '/health') {
            req.response.statusCode = HttpStatus.ok;
            req.response.write(
              jsonEncode(<String, Object?>{
                'status': 'ok',
                'role': 'render-lightweight-proxy',
                'cloud_only': true,
                'gpu_active': false,
                'kaggle_session_state': 'QUEUED',
              }),
            );
          } else if (req.uri.path == '/gpu/status') {
            req.response.statusCode = HttpStatus.ok;
            req.response.write(
              jsonEncode(<String, Object?>{
                'active': false,
                'state': 'off',
                'kaggle_session_state': 'QUEUED',
                'reason': 'GPU Kaggle na fila aguardando 2x T4 disponíveis (status: QUEUED).',
              }),
            );
          } else {
            req.response.statusCode = HttpStatus.notFound;
          }
          await req.response.close();
        });
      });
      addTearDown(() => proxySrv.close(force: true));

      final String baseUrl = 'http://127.0.0.1:${proxySrv.port}';
      final ChatbotHealthInfo? health = await tester.runAsync<ChatbotHealthInfo?>(
        () => ChatbotApiClient.checkHealth(baseUrl, passive: false),
      );
      expect(health, isNull);

      final ChatbotGpuStatus? gpuStatus = await tester.runAsync<ChatbotGpuStatus?>(
        () => ChatbotApiClient.checkGpuStatus(baseUrl, passive: false),
      );
      expect(gpuStatus, isNotNull);
      expect(gpuStatus!.active, isFalse);
      expect(gpuStatus.isCloudProxy, isTrue);
      expect(gpuStatus.sessionState, 'QUEUED');

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
          home: ChatbotHomeScreen(
            initialSettings: ChatbotSettings(serverUrl: baseUrl, voice: 'fem', mode: ChatMode.fast),
            initialHistory: const <ChatConversation>[],
            autoWarmOnStart: false,
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.text('Ligar GPU'));
      await tester.pump();
      await tester.runAsync(() async {
        final DateTime deadline = DateTime.now().add(const Duration(seconds: 4));
        while (DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await tester.pump();
          if (find.text('Na fila Kaggle (QUEUED)').evaluate().isNotEmpty) break;
        }
      });

      expect(find.text('Na fila Kaggle (QUEUED)'), findsOneWidget);
      expect(find.text('GPU KAGGLE: NA FILA (QUEUED)'), findsOneWidget);
      expect(find.textContaining('Desligar GPU'), findsNothing);
      expect(find.textContaining('já está ativa'), findsNothing);
      await tester.pump(const Duration(seconds: 5));
      expect(tester.takeException(), isNull);
    });
  });

  group('Input Modality Matching (Gemini-style Voz vs Texto Silencioso)', () {
    testWidgets(
      'Digitar no teclado mantém resposta 100% silenciosa; ditar pelo microfone ativa voz automática + botão flutuante ||; apagar texto reseta para silencioso',
      (WidgetTester tester) async {
        final HttpOverrides? prevOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = prevOverrides);

        int synthesizeCalls = 0;
        final HttpServer srv = await tester.runAsync<HttpServer>(
          () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
        ) as HttpServer;
        addTearDown(() => srv.close(force: true));

        srv.listen((HttpRequest req) async {
          if (req.uri.path == '/health' || req.uri.path == '/gpu/status') {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode(<String, Object?>{
                'status': 'ok',
                'role': 'render-lightweight-proxy',
                'active': true,
                'warm': true,
                'provider': 'instant-pool-nanogpt',
                'instant_pool': <String, Object?>{
                  'provider': 'nanogpt',
                  'short_label': 'Gemma 4 Heretic',
                  'model': 'Gemma-4-31B-Gembrain-uncensored-heretic',
                  'live_model': 'gemma-4-26b-a4b-it-chimeraxheretic',
                  'api_key_configured': true,
                },
                'economy': <String, Object?>{'savings_pct': 100.0},
              }),
            );
          } else if (req.uri.path == '/chat/stream') {
            await req.drain<void>();
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.set('content-type', 'text/event-stream; charset=utf-8');
            req.response.write(
              'data: ${jsonEncode(<String, Object?>{'type': 'content', 'delta': 'Paris é a capital oficial da França com certeza absoluta. '})}\n\n',
            );
            req.response.write('data: ${jsonEncode(<String, Object?>{'type': 'done'})}\n\n');
          } else if (req.uri.path == '/synthesize') {
            await req.drain<void>();
            synthesizeCalls++;
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.binary;
            final List<int> pcm = List<int>.filled(24000 * 3, 0);
            req.response.contentLength = pcm.length;
            req.response.add(pcm);
          } else {
            req.response.statusCode = HttpStatus.notFound;
          }
          await req.response.close();
        });

        final String baseUrl = 'http://127.0.0.1:${srv.port}';
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
            home: ChatbotHomeScreen(
              initialSettings: ChatbotSettings(serverUrl: baseUrl, voice: 'fem', mode: ChatMode.fast),
              initialHistory: const <ChatConversation>[],
              autoWarmOnStart: false,
            ),
          ),
        );
        await tester.pump();

        // 1) CASO ÔNIBUS (DIGITADO): digita texto no teclado e envia -> 100% silencioso!
        await tester.enterText(find.byType(TextField), 'Qual a capital da França?');
        await tester.pump();
        expect(find.byKey(const ValueKey<String>('voice-modality-pill')), findsNothing);

        await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
        await tester.pump();
        await tester.runAsync(() async {
          final DateTime deadline = DateTime.now().add(const Duration(seconds: 4));
          while (DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 40));
            await tester.pump();
            if (find.textContaining('Paris é a capital oficial').evaluate().isNotEmpty) break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 120));
        });
        await tester.pump();

        expect(synthesizeCalls, 0);
        expect(find.byKey(const ValueKey<String>('floating-voice-pause-btn')), findsNothing);

        // 2) CASO GEMINI (DITADO PELO MICROFONE): fala -> confirma -> envia -> fala automaticamente + botão flutuante ||
        await tester.tap(find.byTooltip('Ditar pergunta ao vivo'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Qual a capital da França'), findsOneWidget);

        await tester.tap(find.byTooltip('Confirmar texto ditado'));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();

        expect(find.byKey(const ValueKey<String>('voice-modality-pill')), findsOneWidget);

        await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
        await tester.pump();
        await tester.runAsync(() async {
          final DateTime deadline = DateTime.now().add(const Duration(seconds: 4));
          while (DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 40));
            await tester.pump();
            if (synthesizeCalls > 0) break;
          }
          // Aguarda o corpo PCM terminar de baixar: botão flutuante || deve CONTINUAR visível até acabar de tocar!
          await Future<void>.delayed(const Duration(milliseconds: 120));
        });
        await tester.pump();

        expect(synthesizeCalls, greaterThanOrEqualTo(1));
        expect(find.byKey(const ValueKey<String>('floating-voice-pause-btn')), findsOneWidget);

        // 1 toque no botão flutuante || pausa em 0ms e some imediatamente!
        await tester.tap(find.byKey(const ValueKey<String>('floating-voice-pause-btn')));
        await tester.pump();
        expect(find.byKey(const ValueKey<String>('floating-voice-pause-btn')), findsNothing);

        // 3) PRIVACIDADE GARANTIDA: dita -> apaga tudo -> digita no teclado -> volta a ser 100% silencioso!
        final int synthBeforeClear = synthesizeCalls;
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tap(find.byTooltip('Ditar pergunta ao vivo'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tap(find.byTooltip('Confirmar texto ditado').last);
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
        expect(find.byKey(const ValueKey<String>('voice-modality-pill')), findsOneWidget);

        await tester.enterText(find.byType(TextField), '');
        await tester.pump();
        expect(find.byKey(const ValueKey<String>('voice-modality-pill')), findsNothing);

        await tester.enterText(find.byType(TextField), 'Agora estou digitando no ônibus');
        await tester.pump();
        await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 250)));
        await tester.pump();

        expect(synthesizeCalls, synthBeforeClear);
        expect(find.byKey(const ValueKey<String>('floating-voice-pause-btn')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
