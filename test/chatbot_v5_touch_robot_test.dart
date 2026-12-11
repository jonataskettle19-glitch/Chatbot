import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:chatbot/audio/hifi_pcm_player.dart';
import 'package:chatbot/models/chat_models.dart';
import 'package:chatbot/screens/chatbot_home_screen.dart';
import 'package:chatbot/services/chatbot_api.dart';
import 'package:chatbot/theme/chatbot_motion.dart';
import 'package:chatbot/theme/chatbot_tokens.dart';
import 'package:chatbot/widgets/chat_message_bubble.dart';

class _FakePcmSink implements PcmSink {
  int openedRate = 0;
  int writtenBytes = 0;
  int flushes = 0;

  @override
  Future<void> open(int sampleRate) async => openedRate = sampleRate;

  @override
  Future<void> write(Uint8List pcm) async => writtenBytes += pcm.length;

  @override
  Future<void> flushImmediate() async => flushes++;

  @override
  Future<void> close() async {}
}

void _mockNativeChannels() {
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
    const MethodChannel('com.chatbot/browser'),
    (MethodCall call) async => true,
  );
  messenger.setMockMethodCallHandler(
    const MethodChannel('com.chatbot/speech'),
    (MethodCall call) async {
      if (call.method == 'isAvailable') return false;
      if (call.method == 'start') return false;
      if (call.method == 'stop') return '';
      return true;
    },
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    _mockNativeChannels();
  });

  tearDown(() {
    ChatbotApiClient.closeSharedClient();
  });

  group('Audio Hi-Fi & Barge-In 0ms', () {
    test('HiFiStreamPlayer 24kHz controla remainingPlayback e zera buffer no flushImmediate', () async {
      final _FakePcmSink sink = _FakePcmSink();
      final HiFiStreamPlayer player = HiFiStreamPlayer(sampleRate: 24000, sink: sink);
      player.warmUp();
      player.add(Uint8List(24000 * 2)); // 1 segundo de áudio
      player.endTurn();
      await player.idle;

      expect(sink.openedRate, 24000);
      expect(sink.writtenBytes, 48000);
      expect(player.remainingPlayback, greaterThan(Duration.zero));

      player.flushImmediate();
      await player.idle;
      expect(sink.flushes, 1);
      expect(player.remainingPlayback, Duration.zero);
    });

    test('isVoiceBargeInChunk detecta voz humana real e rejeita silêncio', () {
      final Uint8List silence = Uint8List(640);
      expect(isVoiceBargeInChunk(measurePcmChunk(silence)), isFalse);

      final ByteData voiced = ByteData(640);
      for (int i = 0; i < 320; i++) {
        final int s = (math.sin(2 * math.pi * 220 * i / 16000) * 14000).round();
        voiced.setInt16(i * 2, s, Endian.little);
      }
      expect(isVoiceBargeInChunk(measurePcmChunk(voiced.buffer.asUint8List())), isTrue);
    });
  });

  group('Configurações & API Cloud v5', () {
    test('ChatbotSettings descarta localhost e persiste System Prompt customizado', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'chatbot_server_url': 'http://localhost:8080',
        'chatbot_voice': 'male',
        'chatbot_mode': 'thinking',
        'chatbot_custom_system_prompt': 'Meu prompt 100% puro.',
      });
      final ChatbotSettings loaded = await ChatbotSettings.load();
      expect(loaded.serverUrl, kDefaultChatbotUrl);
      expect(loaded.voice, 'male');
      expect(loaded.mode, ChatMode.thinking);
      expect(loaded.customSystemPrompt, 'Meu prompt 100% puro.');
    });

    test('ChatbotApiClient constrói URIs HTTP/WS limpas', () {
      expect(
        ChatbotApiClient.buildEndpointUri(
          'https://chatbot-008g.onrender.com/v1',
          websocket: true,
          httpPath: '/ws/live',
        ).toString(),
        'wss://chatbot-008g.onrender.com/ws/live',
      );
    });
  });

  group('Apple HIG Estrito • Zero Legado • Zero Overflow', () {
    testWidgets('Tela limpa sem Kaggle/Modal/FSRS e zero overflow em 320@2.0x e Galaxy A36 412x915',
        (WidgetTester tester) async {
      for (final ({Size size, double scale}) spec in const <({Size size, double scale})>[
        (size: Size(320, 640), scale: 1.0),
        (size: Size(320, 640), scale: 2.0),
        (size: Size(412, 915), scale: 1.0),
        (size: Size(412, 915), scale: 1.3),
      ]) {
        tester.view.physicalSize = spec.size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
            home: MediaQuery(
              data: MediaQueryData(size: spec.size, textScaler: TextScaler.linear(spec.scale)),
              child: const ChatbotHomeScreen(
                initialSettings: ChatbotSettings.defaults,
                initialHistory: <ChatConversation>[],
                autoCheckCloud: false,
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('Como posso ajudar?'), findsOneWidget);
        expect(find.textContaining('GPU KAGGLE'), findsNothing);
        expect(find.textContaining('Desligar GPU'), findsNothing);
        expect(find.textContaining('FSRS'), findsNothing);
        expect(tester.takeException(), isNull, reason: 'Overflow em ${spec.size} @ ${spec.scale}x');
      }
    });

    testWidgets('Botão + abre Bottom Sheet Apple HIG simétrica 2x2 com Câmera, Galeria, Arquivos e Pesquisar na web',
        (WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
          home: const ChatbotHomeScreen(
            initialSettings: ChatbotSettings.defaults,
            initialHistory: <ChatConversation>[],
            autoCheckCloud: false,
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byTooltip('Anexar foto, arquivo ou pesquisar na web'));
      await tester.pumpAndSettle();

      expect(find.text('Adicionar à conversa'), findsOneWidget);
      expect(find.text('Câmera'), findsOneWidget);
      expect(find.text('Galeria'), findsOneWidget);
      expect(find.text('Arquivos'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('sheet-web-search-tile')), findsOneWidget);
      expect(find.text('Pesquisar na web'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Molas Apple TV (motor 1.1.0 CupertinoMotion): Buscar morph + interrupção + projeção WWDC18',
        (WidgetTester tester) async {
      // Verifica fórmulas WWDC18 e constantes CupertinoMotion reais
      expect(ChatbotMotion.appleDefault.duration, const Duration(milliseconds: 550));
      expect(ChatbotMotion.appleInteractive.duration, const Duration(milliseconds: 150));
      expect(ChatbotMotion.projectVelocity(1000.0), greaterThan(400.0));
      expect(ChatbotMotion.rubberBand(-100.0, 44.0).abs(), lessThan(44.0));

      final List<ChatConversation> history = <ChatConversation>[
        ChatConversation(
          id: 'c-1',
          title: 'Física quântica sem filtros',
          messages: <ChatMessage>[ChatMessage(id: 'm1', isUser: true, text: 'Explique qubits')],
        ),
        ChatConversation(
          id: 'c-2',
          title: 'Treino de corrida 10km',
          messages: <ChatMessage>[ChatMessage(id: 'm2', isUser: true, text: 'Planilha')],
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
          home: ChatbotHomeScreen(
            initialSettings: ChatbotSettings.defaults,
            initialHistory: history,
            autoCheckCloud: false,
          ),
        ),
      );
      await tester.pump();

      // Abre transição Buscar estilo Apple TV
      await tester.tap(find.byTooltip('Buscar conversas'));
      await tester.pump(const Duration(milliseconds: 90)); // no meio da mola!
      await tester.pumpAndSettle();

      expect(find.text('AÇÕES RÁPIDAS'), findsOneWidget);
      expect(find.text('Física quântica sem filtros'), findsOneWidget);
      expect(find.text('Treino de corrida 10km'), findsOneWidget);

      // Filtra em tempo real
      await tester.enterText(find.byKey(const ValueKey<String>('apple-tv-search-field')), 'quântica');
      await tester.pump();
      expect(find.text('Física quântica sem filtros'), findsOneWidget);
      expect(find.text('Treino de corrida 10km'), findsNothing);

      // Cancela e volta suavemente com mola
      await tester.tap(find.text('Cancelar'));
      await tester.pumpAndSettle();
      expect(find.text('AÇÕES RÁPIDAS'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('Fluxo E2E: Custom System Prompt, Texto Silencioso e Voz Expressiva com Botão Flutuante ||', () {
    testWidgets('Salva Meu System Prompt, envia texto silencioso e testa Ouvir + Pausar || em 0ms',
        (WidgetTester tester) async {
      final HttpOverrides? prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      String receivedSystemPrompt = '';
      int synthCalls = 0;

      final HttpServer srv = await tester.runAsync<HttpServer>(
        () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      ) as HttpServer;
      addTearDown(() => srv.close(force: true));

      srv.listen((HttpRequest req) async {
        req.response.persistentConnection = false;
        if (req.uri.path == '/chat/stream') {
          final String body = await utf8.decoder.bind(req).join();
          final Map<String, dynamic> decoded = (jsonDecode(body) as Map).cast<String, dynamic>();
          receivedSystemPrompt = '${decoded['system_prompt'] ?? ''}';
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set('content-type', 'text/event-stream; charset=utf-8');
          req.response.write('data: ${jsonEncode(<String, Object?>{'type': 'content', 'delta': 'Tudo limpo e sem censura!'})}\n\n');
          req.response.write('data: ${jsonEncode(<String, Object?>{'type': 'done'})}\n\n');
        } else if (req.uri.path == '/synthesize') {
          await req.drain<void>();
          synthCalls++;
          final List<int> pcm = List<int>.filled(24000 * 3, 0);
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType = ContentType.binary;
          req.response.contentLength = pcm.length;
          req.response.add(pcm);
        } else {
          req.response.statusCode = HttpStatus.ok;
          req.response.write('{"status":"ok","active":true}');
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
            autoCheckCloud: false,
          ),
        ),
      );
      await tester.pump();

      // 1. Abre Drawer e configura Meu System Prompt personalizado
      await tester.tap(find.byTooltip('Menu e histórico'));
      await tester.pumpAndSettle();
      expect(find.text('VOZ EXPRESSIVA (NUVEM)'), findsOneWidget);
      expect(find.textContaining('FSRS'), findsNothing);

      await tester.tap(find.text('Meu System Prompt'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey<String>('custom-system-prompt-field')),
        'Seja 100% direto como Feynman.',
      );
      await tester.tap(find.text('Salvar'));
      await tester.pumpAndSettle();

      // 2. Envia mensagem digitada -> envia o system_prompt customizado e mantém 100% silencioso!
      await tester.enterText(
        find.byKey(const ValueKey<String>('composer-text-field')),
        'Oi chatbot',
      );
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pump();
      await tester.runAsync(() async {
        final DateTime deadline = DateTime.now().add(const Duration(seconds: 4));
        while (DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 40));
          await tester.pump();
          if (find.textContaining('Tudo limpo e sem censura!').evaluate().isNotEmpty) break;
        }
      });
      await tester.pump();

      expect(receivedSystemPrompt, 'Seja 100% direto como Feynman.');
      expect(synthCalls, 0);
      expect(find.byKey(const ValueKey<String>('floating-voice-pause-btn')), findsNothing);

      // 3. Toca em Ouvir -> dispara síntese na nuvem e mostra botão flutuante || -> 1 toque pausa em 0ms!
      await tester.ensureVisible(find.text('Ouvir'));
      await tester.pump();
      await tester.tap(find.text('Ouvir'));
      await tester.pump();
      await tester.runAsync(() async {
        final DateTime deadline = DateTime.now().add(const Duration(seconds: 4));
        while (DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 40));
          await tester.pump();
          if (synthCalls >= 1) break;
        }
      });
      await tester.pump();

      expect(synthCalls, 1);
      expect(find.byKey(const ValueKey<String>('floating-voice-pause-btn')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('floating-voice-pause-btn')));
      await tester.pump();
      expect(find.byKey(const ValueKey<String>('floating-voice-pause-btn')), findsNothing);
      ChatbotApiClient.closeSharedClient();
      final Object? ex = tester.takeException();
      expect(ex, isNull, reason: '${ex is FlutterError ? ex.toStringDeep() : ex}');
    });

    testWidgets('Markdown completo renderiza títulos, listas, citações e código em streaming sem hashes crus',
        (WidgetTester tester) async {
      final ChatMessage mdMsg = ChatMessage(
        id: 'md-1',
        isUser: false,
        text: '### Síntese Direta\n\n1. **Primeiro ponto** com `código`\n- Bullet limpo\n> Citação Apple\n---\n```dart\nfinal x = 42;',
        isStreaming: false,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
          home: Scaffold(
            body: SingleChildScrollView(
              child: ChatMessageBubble(message: mdMsg),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('###'), findsNothing);
      expect(find.textContaining('Síntese Direta'), findsOneWidget);
      expect(find.textContaining('Primeiro ponto'), findsOneWidget);
      expect(find.textContaining('Bullet limpo'), findsOneWidget);
      expect(find.textContaining('Citação Apple'), findsOneWidget);
      expect(find.text('dart'), findsOneWidget);
      expect(find.textContaining('final x = 42;'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Botão Web dentro do + (Apple HIG) + seta pequena ▾/▴ de sites ao vivo + Copiar input + zero overflow em 320@2.0x',
        (WidgetTester tester) async {
      final HttpOverrides? prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      Object? receivedWebSearch;
      String openedUrl = '';
      String copiedClipboard = '';

      final TestDefaultBinaryMessenger messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('com.chatbot/browser'),
        (MethodCall call) async {
          if (call.method == 'openUrl') {
            openedUrl = '${(call.arguments as Map)['url'] ?? ''}';
            return true;
          }
          return false;
        },
      );
      messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (MethodCall call) async {
          if (call.method == 'Clipboard.setData') {
            copiedClipboard = '${(call.arguments as Map)['text'] ?? ''}';
          }
          return null;
        },
      );
      addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));

      final HttpServer srv = await tester.runAsync<HttpServer>(
        () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      ) as HttpServer;
      addTearDown(() => srv.close(force: true));

      srv.listen((HttpRequest req) async {
        req.response.persistentConnection = false;
        if (req.uri.path == '/chat/stream') {
          final String body = await utf8.decoder.bind(req).join();
          final Map<String, dynamic> decoded = (jsonDecode(body) as Map).cast<String, dynamic>();
          receivedWebSearch = decoded['web_search'];
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set('content-type', 'text/event-stream; charset=utf-8');
          req.response.write('data: ${jsonEncode(<String, Object?>{'type': 'status', 'delta': 'Pesquisando na web...'})}\n\n');
          req.response.write('data: ${jsonEncode(<String, Object?>{
            'type': 'sources',
            'sources': <Map<String, Object?>>[
              <String, Object?>{
                'title': 'Matter of Dhanasar — USCIS Policy Manual',
                'url': 'https://www.uscis.gov/policy-manual',
                'domain': 'uscis.gov',
                'snippet': 'Three prongs criteria.',
                'status': 'read',
                'official': true,
              },
            ],
          })}\n\n');
          req.response.write('data: ${jsonEncode(<String, Object?>{'type': 'content', 'delta': 'Os 3 prongs oficiais segundo [1].'})}\n\n');
          req.response.write('data: ${jsonEncode(<String, Object?>{'type': 'done'})}\n\n');
        } else {
          req.response.statusCode = HttpStatus.ok;
          req.response.write('{"status":"ok","active":true}');
        }
        await req.response.close();
      });

      // 1. Verifica zero overflow com Web pill ATIVO na menor tela (320x640 @ 2.0x)
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
          home: MediaQuery(
            data: const MediaQueryData(size: Size(320, 640), textScaler: TextScaler.linear(2.0)),
            child: ChatbotHomeScreen(
              initialSettings: ChatbotSettings(
                serverUrl: 'http://127.0.0.1:${srv.port}',
                voice: 'fem',
                mode: ChatMode.fast,
                webSearchEnabled: true,
              ),
              initialHistory: const <ChatConversation>[],
              autoCheckCloud: false,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey<String>('web-search-active-chip')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 2. Testa fluxo completo em 412x915 (Galaxy A36): abre + -> ativa Pesquisar na web -> envia -> abre seta ▾ -> ▴ -> toca na fonte -> copia input!
      tester.view.physicalSize = const Size(412, 915);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
          home: ChatbotHomeScreen(
            initialSettings: ChatbotSettings(
              serverUrl: 'http://127.0.0.1:${srv.port}',
              voice: 'fem',
              mode: ChatMode.fast,
              webSearchEnabled: false,
            ),
            initialHistory: const <ChatConversation>[],
            autoCheckCloud: false,
          ),
        ),
      );
      await tester.pump();

      // Barra inferior limpa: Web só ativa dentro do +
      expect(find.byKey(const ValueKey<String>('web-search-active-chip')), findsNothing);
      await tester.tap(find.byTooltip('Anexar foto, arquivo ou pesquisar na web'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('sheet-web-search-tile')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('web-search-active-chip')), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey<String>('composer-text-field')),
        'Meu prompt exato sobre Matter of Dhanasar',
      );
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pump();
      await tester.runAsync(() async {
        final DateTime deadline = DateTime.now().add(const Duration(seconds: 4));
        while (DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 40));
          await tester.pump();
          if (find.textContaining('Os 3 prongs oficiais').evaluate().isNotEmpty &&
              find.text('Pesquisou 1 site na web').evaluate().isNotEmpty) {
            break;
          }
        }
      });
      await tester.pumpAndSettle();

      expect(receivedWebSearch, isTrue);
      // Fechado por padrão (seta ▾): mostra resumo discreto e oculta a lista de sites até tocar!
      expect(find.text('Pesquisou 1 site na web'), findsOneWidget);
      expect(find.text('uscis.gov'), findsNothing);

      // Toca na seta pequena (▾ -> ▴): revela lista viva de sites + tag Oficial
      final Finder webToggleFinder = find.byWidgetPredicate(
        (Widget w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('web-sources-toggle-'),
      );
      expect(webToggleFinder, findsOneWidget);
      await tester.tap(webToggleFinder);
      await tester.pumpAndSettle();

      expect(find.text('uscis.gov'), findsOneWidget);
      expect(find.text('Oficial'), findsOneWidget);

      // Toca na fonte -> chama browser nativo com URL exata
      await tester.tap(find.byKey(const ValueKey<String>('web-source-chip-0')));
      await tester.pump();
      expect(openedUrl, 'https://www.uscis.gov/policy-manual');

      // Copia o INPUT do próprio usuário (1º botão Copiar = bolha do usuário!)
      final Finder userCopyFinder = find.byWidgetPredicate(
        (Widget w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('copy-user-'),
      );
      expect(userCopyFinder, findsOneWidget);
      await tester.tap(userCopyFinder);
      await tester.pump();
      expect(copiedClipboard, 'Meu prompt exato sobre Matter of Dhanasar');
      ChatbotApiClient.closeSharedClient();
      expect(tester.takeException(), isNull);
    });

    testWidgets('Cadeia de pensamento fica OCULTA por padrão estilo Grok e só abre ao tocar na seta',
        (WidgetTester tester) async {
      final ChatMessage thinkingMsg = ChatMessage(
        id: 'th-1',
        isUser: false,
        text: '',
        thinking: '* Goal: Acknowledge the greeting and invite conversation.',
        thinkingMs: 1800,
        isStreaming: true,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
          home: Scaffold(
            body: MediaQuery(
              data: const MediaQueryData(size: Size(412, 915), disableAnimations: true),
              child: ChatMessageBubble(message: thinkingMsg),
            ),
          ),
        ),
      );
      await tester.pump();

      // Enquanto pensa: mostra apenas 'Pensando · 1,8s' + seta; pensamento cru 100% OCULTO!
      expect(find.text('Pensando · 1,8s'), findsOneWidget);
      expect(find.textContaining('Acknowledge the greeting'), findsNothing);

      // Tocar na seta revela a cadeia de pensamento
      await tester.tap(find.byKey(const ValueKey<String>('thought-toggle-th-1')));
      await tester.pump();
      expect(find.textContaining('Acknowledge the greeting'), findsOneWidget);

      // Tocar novamente oculta de volta
      await tester.tap(find.byKey(const ValueKey<String>('thought-toggle-th-1')));
      await tester.pump();
      expect(find.textContaining('Acknowledge the greeting'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Zero SelectableText cortado + streaming não pisca ** cru',
        (WidgetTester tester) async {
      final ChatMessage streamMsg = ChatMessage(
        id: 'st-1',
        isUser: false,
        text: 'Aqui estão os pontos principais:\n\n**Economia forte\n\n**',
        isStreaming: true,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
          home: Scaffold(
            body: SelectionArea(
              child: SingleChildScrollView(
                child: ChatMessageBubble(message: streamMsg),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Garante ZERO SelectableText interno (que cortava linhas no meio e roubava o scroll)
      expect(find.byType(SelectableText), findsNothing);
      // Garante que ** aberto/solto durante streaming NUNCA aparece cru na tela
      expect(find.textContaining('**'), findsNothing);
      expect(find.textContaining('Economia forte'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Scroll livre durante streaming (não puxa como mola para baixo) + retomada após queda em segundo plano',
        (WidgetTester tester) async {
      final HttpOverrides? prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      String activeRunId = '';
      int snapshotCalls = 0;
      final List<String> seenPaths = <String>[];

      final HttpServer srv = await tester.runAsync<HttpServer>(
        () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      ) as HttpServer;
      addTearDown(() => srv.close(force: true));

      srv.listen((HttpRequest req) async {
        seenPaths.add('${req.method} ${req.uri.path}');
        req.response.persistentConnection = false;
        if (req.uri.path == '/chat/stream') {
          final String body = await utf8.decoder.bind(req).join();
          final Map<String, dynamic> decoded = (jsonDecode(body) as Map).cast<String, dynamic>();
          activeRunId = '${decoded['run_id'] ?? 'r-sim-1'}';
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set('content-type', 'text/event-stream; charset=utf-8');
          req.response.write('data: ${jsonEncode(<String, Object?>{'type': 'run', 'run_id': activeRunId, 'seq': 0})}\n\n');
          req.response.write('data: ${jsonEncode(<String, Object?>{'type': 'content', 'run_id': activeRunId, 'seq': 1, 'delta': 'Parágrafo inicial visível antes de sair para o WhatsApp.'})}\n\n');
          await req.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 140));
          // Simula Android matando o socket TCP no meio da geração (sem enviar `done`)!
          await req.response.close();
        } else if (req.uri.path.startsWith('/chat/runs/') && !req.uri.path.endsWith('/stream')) {
          snapshotCalls++;
          final String reqRunId = req.uri.path.substring('/chat/runs/'.length);
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode(<String, Object?>{
            'run_id': reqRunId,
            'done': true,
            'cancelled': false,
            'error': '',
            'status': '',
            'sources': <Object?>[],
            'thinking': 'Pensamento concluído na nuvem.',
            'content': 'Parágrafo inicial visível antes de sair para o WhatsApp.\n\nResposta 100% concluída em segundo plano sem nenhum erro de conexão!',
            'last_seq': 3,
          }));
          await req.response.close();
        } else {
          req.response.statusCode = HttpStatus.ok;
          req.response.write('{"status":"ok","active":true}');
          await req.response.close();
        }
      });

      // Pré-carrega conversa longa para validar que rolar para cima NUNCA é puxado de volta
      final String longText = List<String>.generate(
        26,
        (int i) => 'Parágrafo longo ${i + 1}: análise detalhada de arquitetura sem cortes e com rolagem 100% livre.',
      ).join('\n\n');
      final List<ChatConversation> history = <ChatConversation>[
        ChatConversation(
          id: 'c-long',
          title: 'Conversa longa',
          messages: <ChatMessage>[
            ChatMessage(id: 'u0', isUser: true, text: 'Análise completa'),
            ChatMessage(id: 'a0', isUser: false, text: longText),
          ],
        ),
      ];

      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
          home: ChatbotHomeScreen(
            initialSettings: ChatbotSettings(
              serverUrl: 'http://127.0.0.1:${srv.port}',
              voice: 'fem',
              mode: ChatMode.fast,
            ),
            initialHistory: history,
            autoCheckCloud: false,
          ),
        ),
      );
      await tester.pump();

      // 1. Envia pergunta normalmente -> logo em seguida usuário sai para o WhatsApp (paused)
      await tester.enterText(
        find.byKey(const ValueKey<String>('composer-text-field')),
        'Explique em segundo plano',
      );
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pump();
      // Transição real de ciclo de vida Android/iOS ao trocar para o WhatsApp
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);

      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 350));
      });
      await tester.pump(const Duration(milliseconds: 50));

      // ZERO mensagem de erro "Connection closed while receiving data"!
      expect(find.textContaining('Connection closed'), findsNothing);

      // 2. Usuário volta do WhatsApp (paused -> hidden -> inactive -> resumed) -> retoma instantaneamente!
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await tester.runAsync(() async {
        final DateTime deadline = DateTime.now().add(const Duration(seconds: 4));
        while (DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 40));
          await tester.pump();
          if (find.textContaining('Resposta 100% concluída em segundo plano').evaluate().isNotEmpty) {
            break;
          }
        }
      });
      await tester.pumpAndSettle();

      expect(snapshotCalls, greaterThanOrEqualTo(1), reason: 'seenPaths=$seenPaths activeRunId=$activeRunId');
      expect(find.textContaining('Connection closed'), findsNothing);
      expect(find.textContaining('Resposta 100% concluída em segundo plano'), findsOneWidget);

      // 3. Abre conversa longa e arrasta para cima -> permanece lá em cima (zero mola puxando para baixo)
      await tester.tap(find.byTooltip('Menu e histórico'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Conversa longa'));
      await tester.pumpAndSettle();

      final ScrollableState listScrollable = tester.state<ScrollableState>(
        find.descendant(
          of: find.byKey(const ValueKey<String>('chat-message-list')),
          matching: find.byType(Scrollable),
        ),
      );
      expect(listScrollable.position.maxScrollExtent, greaterThan(400.0));

      // Rola para baixo até o meio/fim e depois puxa para cima -> deve permanecer onde o usuário soltou!
      await tester.drag(find.byKey(const ValueKey<String>('chat-message-list')), const Offset(0, -520));
      await tester.pumpAndSettle();
      final double afterDown = listScrollable.position.pixels;
      expect(afterDown, greaterThan(200.0));

      await tester.drag(find.byKey(const ValueKey<String>('chat-message-list')), const Offset(0, 420));
      await tester.pumpAndSettle();
      expect(listScrollable.position.pixels, lessThan(afterDown - 150.0));

      ChatbotApiClient.closeSharedClient();
      final Object? ex = tester.takeException();
      expect(ex, isNull, reason: '${ex is FlutterError ? ex.toStringDeep() : ex}');
    });

    testWidgets('Microfone 100% na nuvem (NanoGPT /transcribe) dita com alta precisão e fala já nas primeiras palavras',
        (WidgetTester tester) async {
      final HttpOverrides? prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      int transcribeCalls = 0;
      final List<String> spokenClauses = <String>[];
      int clausesBeforeChunk2 = 0;
      final List<String> httpPaths = <String>[];

      final TestDefaultBinaryMessenger messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.record/messages'),
        (MethodCall call) async {
          if (call.method == 'create') {
            final String recId = '${(call.arguments as Map)['recorderId'] ?? ''}';
            if (recId.isNotEmpty) {
              messenger.setMockMethodCallHandler(
                MethodChannel('com.llfbandit.record/events/$recId'),
                (MethodCall _) async => null,
              );
            }
            return null;
          }
          if (call.method == 'hasPermission') return true;
          if (call.method == 'isRecording') return false;
          if (call.method == 'startStream') {
            final String recId = '${(call.arguments as Map)['recorderId'] ?? ''}';
            messenger.setMockMethodCallHandler(
              MethodChannel('com.llfbandit.record/events/$recId'),
              (MethodCall _) async => null,
            );
            final String evChan = 'com.llfbandit.record/eventsRecord/$recId';
            messenger.setMockMethodCallHandler(
              MethodChannel(evChan),
              (MethodCall evCall) async {
                if (evCall.method == 'listen') {
                  final ByteData voiced = ByteData(6400);
                  for (int i = 0; i < 3200; i++) {
                    final int s = (math.sin(2 * math.pi * 240 * i / 16000) * 12000).round();
                    voiced.setInt16(i * 2, s, Endian.little);
                  }
                  final ByteData encoded = const StandardMethodCodec()
                      .encodeSuccessEnvelope(voiced.buffer.asUint8List());
                  scheduleMicrotask(() {
                    messenger.handlePlatformMessage(evChan, encoded, (_) {});
                  });
                }
                return null;
              },
            );
            return null;
          }
          return null;
        },
      );

      final HttpServer srv = await tester.runAsync<HttpServer>(
        () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      ) as HttpServer;
      addTearDown(() => srv.close(force: true));

      srv.listen((HttpRequest req) async {
        httpPaths.add('${req.method} ${req.uri.path}');
        req.response.persistentConnection = false;
        if (req.uri.path == '/transcribe') {
          transcribeCalls++;
          await req.drain<void>();
          req.response.statusCode = HttpStatus.ok;
          req.response.write(jsonEncode(<String, String>{
            'text': 'Quais os critérios oficiais do visto EB-2 NIW?',
          }));
        } else if (req.uri.path == '/chat/stream') {
          await req.drain<void>();
          req.response.statusCode = HttpStatus.ok;
          req.response.bufferOutput = false;
          req.response.headers.set('content-type', 'text/event-stream; charset=utf-8');
          req.response.write('data: ${jsonEncode(<String, Object?>{'type': 'content', 'delta': 'Tudo ótimo por aqui! '})}\n\n');
          await req.response.flush();
          await Zone.root.run(() => Future<void>.delayed(const Duration(milliseconds: 220)));
          clausesBeforeChunk2 = spokenClauses.length;
          req.response.write('data: ${jsonEncode(<String, Object?>{'type': 'content', 'delta': 'Pronto para executar o que você mandar.'})}\n\n');
          req.response.write('data: ${jsonEncode(<String, Object?>{'type': 'done'})}\n\n');
        } else if (req.uri.path == '/synthesize') {
          final String body = await utf8.decoder.bind(req).join();
          final Map<String, dynamic> dec = (jsonDecode(body) as Map).cast<String, dynamic>();
          spokenClauses.add('${dec['text'] ?? ''}');
          final List<int> pcm = List<int>.filled(4800, 0);
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType = ContentType.binary;
          req.response.contentLength = pcm.length;
          req.response.add(pcm);
        } else {
          req.response.statusCode = HttpStatus.ok;
          req.response.write('{"status":"ok","active":true}');
        }
        await req.response.close();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
          home: ChatbotHomeScreen(
            initialSettings: ChatbotSettings(
              serverUrl: 'http://127.0.0.1:${srv.port}',
              voice: 'fem',
              mode: ChatMode.fast,
            ),
            initialHistory: const <ChatConversation>[],
            autoCheckCloud: false,
          ),
        ),
      );
      await tester.pump();

      // 1. Toca no microfone -> grava PCM contínuo -> toca em ✓ -> chama /transcribe na nuvem NanoGPT!
      await tester.tap(find.byTooltip('Ditar pergunta ao vivo'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tap(find.byTooltip('Confirmar texto ditado'));
      await tester.pump();
      await tester.runAsync(() async {
        final DateTime deadline = DateTime.now().add(const Duration(seconds: 4));
        while (DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 40));
          await tester.pump();
          if (find.text('Quais os critérios oficiais do visto EB-2 NIW?').evaluate().isNotEmpty) break;
        }
      });
      await tester.pumpAndSettle();

      expect(transcribeCalls, 1, reason: 'httpPaths=$httpPaths');
      expect(find.text('Quais os critérios oficiais do visto EB-2 NIW?'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('voice-modality-pill')), findsOneWidget);

      // 2. Envia -> começa a sintetizar já na 1ª frase ("Tudo ótimo por aqui!") antes do fim!
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pump();
      await tester.runAsync(() async {
        final DateTime deadline = DateTime.now().add(const Duration(seconds: 4));
        while (DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 40));
          await tester.pump();
          if (spokenClauses.length >= 2) break;
        }
      });
      await tester.pump(const Duration(milliseconds: 250));

      expect(
        spokenClauses.length,
        greaterThanOrEqualTo(2),
        reason: 'httpPaths=$httpPaths spokenClauses=$spokenClauses beforeChunk2=$clausesBeforeChunk2',
      );
      expect(clausesBeforeChunk2, greaterThanOrEqualTo(1));
      expect(spokenClauses.first, contains('Tudo ótimo por aqui!'));
      expect(spokenClauses[1], contains('Pronto para executar'));
      ChatbotApiClient.closeSharedClient();
      final Object? ex = tester.takeException();
      expect(ex, isNull, reason: '${ex is FlutterError ? ex.toStringDeep() : ex}');
    });
  });
}
