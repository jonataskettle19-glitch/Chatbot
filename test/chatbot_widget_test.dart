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

    test('ChatbotApiClient constrói URIs HTTP e WebSocket corretamente', () {
      const String base = 'https://jonataskettle19--chatbot-heretic-chatbotservice-web.us-east.modal.run';
      expect(
        ChatbotApiClient.buildEndpointUri(base, websocket: false, httpPath: '/chat/stream').toString(),
        '$base/chat/stream',
      );
      expect(
        ChatbotApiClient.buildEndpointUri(base, websocket: true).toString(),
        'wss://jonataskettle19--chatbot-heretic-chatbotservice-web.us-east.modal.run/ws/live',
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
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Fazer uma pergunta'), findsOneWidget);
      expect(find.text('Rápido'), findsOneWidget);
      expect(find.text('Falar'), findsOneWidget);
      expect(find.text('Gemma 4 31B Heretic • Livre de censura'), findsOneWidget);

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
}
