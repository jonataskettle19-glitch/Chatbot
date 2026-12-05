import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:chatbot/audio/hifi_pcm_player.dart';
import 'package:chatbot/models/chat_models.dart';
import 'package:chatbot/screens/chatbot_home_screen.dart';
import 'package:chatbot/services/chatbot_api.dart';
import 'package:chatbot/theme/chatbot_tokens.dart';
import 'package:chatbot/widgets/chat_message_bubble.dart';
import 'package:chatbot/widgets/grok_composer.dart';

class _FakePcmSink implements PcmSink {
  int openedRate = 0;
  int writes = 0;
  int writtenBytes = 0;
  int flushes = 0;
  int closes = 0;

  @override
  Future<void> open(int sampleRate) async {
    openedRate = sampleRate;
  }

  @override
  Future<void> write(Uint8List pcm) async {
    writes++;
    writtenBytes += pcm.length;
  }

  @override
  Future<void> flushImmediate() async {
    flushes++;
  }

  @override
  Future<void> close() async {
    closes++;
  }
}

Uint8List _makeSinePcm16(double freqHz, double amplitude, {int sampleRate = 16000, int samples = 1600}) {
  final Uint8List out = Uint8List(samples * 2);
  final ByteData bd = ByteData.sublistView(out);
  for (int i = 0; i < samples; i++) {
    final double s = math.sin(2 * math.pi * freqHz * i / sampleRate) * amplitude;
    final int q = (s * 32767.0).round().clamp(-32768, 32767);
    bd.setInt16(i * 2, q, Endian.little);
  }
  return out;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('Audio Hi-Fi & Barge-In Duplex', () {
    test('HiFiStreamPlayer abre em 24kHz e zera buffer imediatamente no barge-in', () async {
      final _FakePcmSink sink = _FakePcmSink();
      DateTime fakeClock = DateTime(2026, 12, 4, 12, 0, 0);
      final HiFiStreamPlayer player = HiFiStreamPlayer(
        sampleRate: 24000,
        sink: sink,
        now: () => fakeClock,
      );

      player.warmUp();
      await Future<void>.delayed(Duration.zero);
      expect(sink.openedRate, 24000);

      // Adiciona >360ms (9600 amostras a 24kHz) para liberar o buffer jitter imediatamente
      player.add(_makeSinePcm16(240, 0.25, sampleRate: 24000, samples: 9600));
      await Future<void>.delayed(Duration.zero);
      expect(player.isSpeaking, isTrue);
      expect(sink.writtenBytes, greaterThan(0));

      player.flushImmediate();
      await Future<void>.delayed(Duration.zero);
      expect(player.isSpeaking, isFalse);
      expect(sink.flushes, 1);

      await player.dispose();
    });

    test('isVoiceBargeInChunk detecta voz real e rejeita silêncio ou chiado agudo', () {
      final Uint8List silence = Uint8List(3200);
      expect(isVoiceBargeInChunk(measurePcmChunk(silence)), isFalse);

      final Uint8List speechBand = _makeSinePcm16(220, 0.16);
      expect(isVoiceBargeInChunk(measurePcmChunk(speechBand)), isTrue);

      final Uint8List highHiss = _makeSinePcm16(4600, 0.25);
      expect(isVoiceBargeInChunk(measurePcmChunk(highHiss)), isFalse);
    });

    test('ChatbotApiClient constrói URIs HTTP e WebSocket corretamente para túneis Cloudflare /v1', () {
      const String tunnelWithV1 = 'https://demo-abc.trycloudflare.com/v1';
      expect(
        ChatbotApiClient.buildEndpointUri(tunnelWithV1, websocket: false, httpPath: '/chat/stream').toString(),
        'https://demo-abc.trycloudflare.com/chat/stream',
      );
      expect(
        ChatbotApiClient.buildEndpointUri(tunnelWithV1, websocket: false, httpPath: '/v1/chat/completions').toString(),
        'https://demo-abc.trycloudflare.com/v1/chat/completions',
      );
      expect(
        ChatbotApiClient.buildEndpointUri(tunnelWithV1, websocket: false, httpPath: '/shutdown').toString(),
        'https://demo-abc.trycloudflare.com/shutdown',
      );
      expect(
        ChatbotApiClient.buildEndpointUri(tunnelWithV1, websocket: true).toString(),
        'wss://demo-abc.trycloudflare.com/ws/live',
      );
    });
  });

  group('Interface Grok e Cadeia de Pensamento', () {
    testWidgets('Tela inicial copia layout Grok: menu, chips, compositor e morph Falar -> Enviar',
        (WidgetTester tester) async {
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

      expect(find.text('Fazer uma pergunta'), findsOneWidget);
      expect(find.text('Rápido'), findsOneWidget);
      expect(find.text('Falar'), findsOneWidget);
      expect(find.text('Como posso ajudar?'), findsOneWidget);
      expect(find.text('Explorar uma ideia'), findsOneWidget);

      // Alternar Rápido -> Pensar
      await tester.tap(find.text('Rápido'));
      await tester.pump();
      expect(find.text('Pensar'), findsOneWidget);

      // Digitar transforma "Falar" na seta branca de envio (↑)
      await tester.enterText(find.byType(TextField), 'Explique relatividade sem filtros');
      await tester.pump();
      expect(find.text('Falar'), findsNothing);
      expect(find.byIcon(Icons.arrow_upward_rounded), findsOneWidget);

      // Menu "+" abre Câmera, Galeria e Arquivos idêntico ao print Grok
      await tester.tap(find.byTooltip('Anexar foto ou arquivo'));
      await tester.pumpAndSettle();
      expect(find.text('Câmera'), findsOneWidget);
      expect(find.text('Galeria'), findsOneWidget);
      expect(find.text('Arquivos'), findsOneWidget);
    });

    testWidgets('GrokComposer exibe card de ditado ao vivo em itálico com ondas, X e checkmark',
        (WidgetTester tester) async {
      final TextEditingController ctrl = TextEditingController();
      addTearDown(ctrl.dispose);

      bool cancelled = false;
      bool confirmed = false;

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: GrokComposer(
                controller: ctrl,
                mode: ChatMode.fast,
                attachment: const ChatAttachment(),
                isBusy: false,
                isDictating: true,
                dictationPreview: 'mano, o mínimo de latência possível',
                dictationLevel: 0.7,
                onModeChanged: (_) {},
                onClearAttachment: () {},
                onPickCamera: () {},
                onPickGallery: () {},
                onPickFile: () {},
                onStartDictation: () {},
                onCancelDictation: () => cancelled = true,
                onConfirmDictation: () => confirmed = true,
                onSend: () {},
                onOpenLiveVoice: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('mano, o mínimo de latência possível'), findsOneWidget);
      await tester.tap(find.byTooltip('Cancelar ditado'));
      expect(cancelled, isTrue);
      await tester.tap(find.byTooltip('Confirmar texto ditado'));
      expect(confirmed, isTrue);
    });

    testWidgets('ChatMessageBubble mostra Cadeia de pensamento expansível e botão Ouvir',
        (WidgetTester tester) async {
      final ChatMessage msg = ChatMessage(
        id: 'm1',
        isUser: false,
        text: 'Resposta direta do Gemma 4 Heretic.',
        thinking: 'Passo 1: comparar definições. Passo 2: responder sem rodeios.',
        thinkingMs: 1850,
      );

      bool spoke = false;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(16),
              child: ChatMessageBubble(
                message: msg,
                onSpeakTap: () => spoke = true,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Cadeia de pensamento • 1.9s'), findsOneWidget);
      expect(find.text('Passo 1: comparar definições. Passo 2: responder sem rodeios.'), findsNothing);

      // Expande Cadeia de pensamento
      await tester.tap(find.text('Cadeia de pensamento • 1.9s'));
      await tester.pump();
      expect(find.text('Passo 1: comparar definições. Passo 2: responder sem rodeios.'), findsOneWidget);

      await tester.tap(find.text('Ouvir'));
      expect(spoke, isTrue);
    });
  });

  group('Geometria Responsiva (Zero Overflow em Telas Android)', () {
    for (final ({String name, Size size, double scale}) vp in <({String name, Size size, double scale})>[
      (name: 'compact-320dp@1.3x', size: const Size(320, 533), scale: 1.3),
      (name: 'compact-320dp@2.0x', size: const Size(320, 533), scale: 2.0),
      (name: 'android-412dp@1.3x', size: const Size(412, 915), scale: 1.3),
    ]) {
      testWidgets('Sem overflow em ${vp.name}', (WidgetTester tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = vp.size;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
            builder: (BuildContext ctx, Widget? child) => MediaQuery(
              data: MediaQuery.of(ctx).copyWith(textScaler: TextScaler.linear(vp.scale)),
              child: child!,
            ),
            home: const ChatbotHomeScreen(
              initialSettings: ChatbotSettings.defaults,
              initialHistory: <ChatConversation>[],
              autoWarmOnStart: false,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('Fazer uma pergunta'), findsOneWidget);
      });
    }

    testWidgets('Chat ativo + Cadeia de pensamento + Voz ao Vivo sem overflow em 320dp@2.0x',
        (WidgetTester tester) async {
      const Size compact = Size(320, 533);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = compact;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ChatConversation seeded = ChatConversation(
        id: 'c1',
        title: 'Teste',
        updatedAt: DateTime(2026, 12, 4),
        messages: <ChatMessage>[
          ChatMessage(id: 'u1', isUser: true, text: 'Pergunta de teste'),
          ChatMessage(
            id: 'a1',
            isUser: false,
            text: 'Resposta objetiva e clara.',
            thinking: 'Raciocínio completo do Gemma 4 31B Heretic.',
            thinkingMs: 1420,
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
          builder: (BuildContext ctx, Widget? child) => MediaQuery(
            data: MediaQuery.of(ctx).copyWith(textScaler: const TextScaler.linear(2.0)),
            child: child!,
          ),
          home: Scaffold(
            backgroundColor: ChatbotColors.background,
            body: ListView(
              padding: const EdgeInsets.all(14),
              children: seeded.messages
                  .map(
                    (ChatMessage m) => ChatMessageBubble(
                      message: m,
                      onSpeakTap: m.isUser ? null : () {},
                    ),
                  )
                  .toList(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('Cadeia de pensamento • 1.4s'), findsOneWidget);
    });
  });

  group('Fluxo Completo Cold-Start GPU + Toque Real (HTTP Local)', () {
    testWidgets('Enviar "oi" com Modal dormindo (502 -> 200) aguarda GPU e entrega Gemma 4 + Pensar',
        (WidgetTester tester) async {
      final HttpOverrides? prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      int healthCalls = 0;
      late HttpServer server;
      await tester.runAsync(() async {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((HttpRequest req) async {
          if (req.uri.path == '/health') {
            healthCalls++;
            if (healthCalls < 2) {
              req.response.statusCode = HttpStatus.badGateway;
              await req.response.close();
              return;
            }
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode(<String, Object?>{
                'status': 'ok',
                'brain': 'gemma-4-31B-it-uncensored-heretic-v2',
                'ear': 'Qwen/Qwen3-ASR-1.7B',
                'mouth': 'Qwen/Qwen3-TTS-12Hz-1.7B-Base',
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/chat/stream') {
            final String rawBody = await utf8.decoder.bind(req).join();
            final Map<String, Object?> body = (jsonDecode(rawBody) as Map).cast<String, Object?>();
            expect(body['thinking'], isTrue);
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.set(HttpHeaders.contentTypeHeader, 'text/event-stream; charset=utf-8');
            req.response.write(
              'data: ${jsonEncode(<String, Object?>{'type': 'thinking', 'delta': 'Analisando saudação.'})}\n\n',
            );
            req.response.write(
              'data: ${jsonEncode(<String, Object?>{'type': 'content', 'delta': 'E aí! Gemma 4 31B Heretic pronto.'})}\n\n',
            );
            req.response.write('data: {"type":"done"}\n\n');
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });
      });
      addTearDown(() => server.close(force: true));

      final ChatbotSettings localSettings = ChatbotSettings(
        serverUrl: 'http://127.0.0.1:${server.port}',
        voice: 'fem',
        mode: ChatMode.fast,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
          home: ChatbotHomeScreen(
            initialSettings: localSettings,
            initialHistory: const <ChatConversation>[],
            autoWarmOnStart: false,
          ),
        ),
      );
      await tester.pump();

      // Robô de toque: alterna para Pensar, digita "oi" e envia
      await tester.tap(find.text('Rápido'));
      await tester.pump();
      expect(find.text('Pensar'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'oi');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pump();

      await tester.runAsync(() async {
        final DateTime deadline = DateTime.now().add(const Duration(seconds: 6));
        while (DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await tester.pump(const Duration(milliseconds: 500));
          if (find.text('E aí! Gemma 4 31B Heretic pronto.').evaluate().isNotEmpty) {
            break;
          }
        }
      });
      await tester.pump();

      expect(healthCalls, greaterThanOrEqualTo(2));
      expect(find.text('oi'), findsNWidgets(2)); // barra superior + bolha do usuário
      expect(find.text('E aí! Gemma 4 31B Heretic pronto.'), findsOneWidget);
      expect(find.textContaining('Cadeia de pensamento'), findsOneWidget);
    });

    testWidgets('Botão Mestre Ligar / Desligar GPU Kaggle envia /shutdown com token e alterna status',
        (WidgetTester tester) async {
      final HttpOverrides? prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      String receivedShutdownToken = '';
      bool shutdownCalled = false;
      late HttpServer server;
      await tester.runAsync(() async {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((HttpRequest req) async {
          if (req.uri.path == '/health') {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode(<String, Object?>{
                'status': 'ok',
                'provider': 'kaggle-2x-t4',
                'brain': 'gemma-4-31B-it-uncensored-heretic-v2',
                'uptime_seconds': 65,
              }),
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/shutdown') {
            shutdownCalled = true;
            receivedShutdownToken = req.headers.value('x-gpu-control-token') ?? '';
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

      final ChatbotSettings settings = ChatbotSettings(
        serverUrl: 'http://127.0.0.1:${server.port}/v1',
        voice: 'fem',
        mode: ChatMode.fast,
        controlToken: 'segredo-kaggle-123',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
          home: ChatbotHomeScreen(
            initialSettings: settings,
            initialHistory: const <ChatConversation>[],
            autoWarmOnStart: false,
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Ligar GPU'), findsOneWidget);

      await tester.tap(find.text('Ligar GPU'));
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
      expect(find.textContaining('Desligar GPU'), findsOneWidget);

      await tester.tap(find.textContaining('Desligar GPU'));
      await tester.pump();
      await tester.runAsync(() async {
        final DateTime deadline = DateTime.now().add(const Duration(seconds: 4));
        while (DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await tester.pump();
          if (shutdownCalled && find.text('Ligar GPU').evaluate().isNotEmpty) break;
        }
      });

      expect(shutdownCalled, isTrue);
      expect(receivedShutdownToken, 'segredo-kaggle-123');
      expect(find.text('GPU KAGGLE: DESLIGADA'), findsOneWidget);
      expect(find.text('Ligar GPU'), findsOneWidget);
    });
  });
}
