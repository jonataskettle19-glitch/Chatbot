import 'package:flutter/cupertino.dart' show CupertinoActivityIndicator;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:chatbot/models/chat_models.dart';
import 'package:chatbot/screens/chatbot_home_screen.dart';
import 'package:chatbot/screens/chatbot_live_screen.dart';
import 'package:chatbot/theme/chatbot_motion.dart';
import 'package:chatbot/theme/chatbot_tokens.dart';
import 'package:chatbot/widgets/chat_message_bubble.dart';
import 'package:chatbot/widgets/grok_composer.dart';
import 'package:chatbot/widgets/spring_pressable.dart';

void _mockChannels() {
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
            const StandardMethodCodec()
                .encodeMethodCall(const MethodCall('onPartial', 'Qual a capital da França')),
            (_) {},
          );
        });
      }
      return true;
    },
  );
}

Widget _app({
  bool reduceMotion = false,
  List<ChatConversation> history = const <ChatConversation>[],
  double textScale = 1.0,
}) {
  return MaterialApp(
    scrollBehavior: const ChatbotScrollBehavior(),
    theme: ThemeData(brightness: Brightness.dark, scaffoldBackgroundColor: ChatbotColors.background),
    builder: (BuildContext context, Widget? child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        disableAnimations: reduceMotion,
        textScaler: TextScaler.linear(textScale),
      ),
      child: child!,
    ),
    home: ChatbotHomeScreen(
      initialSettings: const ChatbotSettings(serverUrl: '', voice: 'fem', mode: ChatMode.fast),
      initialHistory: history,
      autoWarmOnStart: false,
    ),
  );
}

/// Encontra o SpringPressable que envolve (ancestral) ou está dentro (descendente) do alvo.
Finder _pressableOf(Finder target) {
  final Finder ancestor = find.ancestor(of: target, matching: find.byType(SpringPressable));
  if (ancestor.evaluate().isNotEmpty) return ancestor.first;
  return find.descendant(of: target, matching: find.byType(SpringPressable)).first;
}

double _scaleOf(WidgetTester tester, Finder pressable) {
  final Transform t = tester.widget<Transform>(
    find.descendant(of: pressable, matching: find.byType(Transform)).first,
  );
  // Transform.scale usa diagonal (s, s, 1): lê o eixo X, não getMaxScaleOnAxis (que inclui Z = 1.0).
  return t.transform.entry(0, 0);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    _mockChannels();
  });

  group('Apple HIG • molas, área de toque 44pt e toques humanos', () {
    testWidgets('Todo alvo tocável da tela inicial tem área de toque >= 44x44 pt',
        (WidgetTester tester) async {
      await tester.pumpWidget(_app());
      await tester.pump();

      expect(find.text('Como posso ajudar?'), findsOneWidget);

      final Map<String, Finder> targets = <String, Finder>{
        'Menu': find.byTooltip('Menu e histórico'),
        'Voz ao vivo (topo)': find.byTooltip('Conversar em tempo real'),
        'Pill de status': find.textContaining('GPU KAGGLE'),
        'Ligar GPU': find.text('Ligar GPU'),
        'Configurar Nuvem': find.text('Configurar Nuvem'),
        'Anexar': find.byTooltip('Anexar foto ou arquivo'),
        'Rápido/Pensar': find.text('Rápido'),
        'Microfone': find.byTooltip('Ditar pergunta ao vivo'),
        'Falar': find.text('Falar'),
        'Chip Explorar': find.text('Explorar uma ideia'),
        'Chip Pensar': find.text('Pensar passo a passo'),
        'Chip Foto': find.text('Analisar uma foto'),
        'Chip Câmera': find.text('Câmera no caderno'),
        'Pill FSRS-7': find.text('FSRS-7'),
      };
      for (final MapEntry<String, Finder> e in targets.entries) {
        expect(e.value, findsWidgets, reason: 'alvo ausente: ${e.key}');
        final Size hit = tester.getSize(_pressableOf(e.value));
        expect(hit.width, greaterThanOrEqualTo(kMinTouchTarget),
            reason: '${e.key} largura ${hit.width}');
        expect(hit.height, greaterThanOrEqualTo(kMinTouchTarget),
            reason: '${e.key} altura ${hit.height}');
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'Mola: dedo encosta -> encolhe imediatamente; solta -> volta a 1.0 e dispara o toque',
        (WidgetTester tester) async {
      await tester.pumpWidget(_app());
      await tester.pump();

      final Finder modeLabel = find.byWidgetPredicate(
        (Widget w) => w is Text && (w.data == 'Rápido' || w.data == 'Pensar'),
      );
      final Finder pill = _pressableOf(modeLabel);
      expect(_scaleOf(tester, pill), 1.0);

      final TestGesture finger = await tester.startGesture(tester.getCenter(modeLabel));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 70));
      final double pressed = _scaleOf(tester, pill);
      expect(pressed, lessThan(0.99),
          reason: 'deveria encolher com o dedo em cima (escala $pressed)');
      expect(pressed, greaterThan(0.90));

      await tester.pump(const Duration(milliseconds: 120));
      await finger.up();
      await tester.pump(const Duration(milliseconds: 60));
      await tester.pumpAndSettle();
      expect(_scaleOf(tester, pill), closeTo(1.0, 0.002));
      expect(find.text('Pensar'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'Cancelamento humano: arrastar o dedo para fora NÃO dispara o toque e a mola volta a 1.0',
        (WidgetTester tester) async {
      await tester.pumpWidget(_app());
      await tester.pump();

      final Finder pill = _pressableOf(find.text('Rápido'));
      final TestGesture finger = await tester.startGesture(tester.getCenter(find.text('Rápido')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      expect(_scaleOf(tester, pill), lessThan(0.99));

      await finger.moveBy(const Offset(0, -260));
      await tester.pump(const Duration(milliseconds: 40));
      await finger.up();
      await tester.pumpAndSettle();

      expect(find.text('Rápido'), findsOneWidget,
          reason: 'o toque cancelado não pode alternar o modo');
      expect(find.text('Pensar'), findsNothing);
      expect(_scaleOf(tester, pill), closeTo(1.0, 0.002));
    });

    testWidgets(
        'Toques rápidos repetidos (dedo nervoso) alternam o modo sem travar nem lançar exceção',
        (WidgetTester tester) async {
      await tester.pumpWidget(_app());
      await tester.pump();

      for (int i = 0; i < 9; i++) {
        await tester.tap(
          find.byWidgetPredicate(
            (Widget w) => w is Text && (w.data == 'Rápido' || w.data == 'Pensar'),
          ),
        );
        await tester.pump(const Duration(milliseconds: 35));
      }
      await tester.pumpAndSettle();
      expect(find.text('Pensar'), findsOneWidget, reason: '9 toques (ímpar) terminam em Pensar');
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'Ditado: troca composer <-> ditado com mola, sem seta ^ confusa e sem chave duplicada',
        (WidgetTester tester) async {
      await tester.pumpWidget(_app());
      await tester.pump();

      for (int i = 0; i < 3; i++) {
        await tester.tap(find.byTooltip('Ditar pergunta ao vivo').last);
        await tester.pump(const Duration(milliseconds: 40));
        expect(find.byTooltip('Cancelar ditado'), findsWidgets);
        expect(find.byIcon(Icons.keyboard_arrow_up_rounded), findsNothing);
        expect(
          tester.getSize(_pressableOf(find.byTooltip('Cancelar ditado').last)).shortestSide,
          greaterThanOrEqualTo(kMinTouchTarget),
        );
        expect(
          tester.getSize(_pressableOf(find.byTooltip('Confirmar texto ditado').last)).shortestSide,
          greaterThanOrEqualTo(kMinTouchTarget),
        );

        await tester.tap(find.byTooltip('Cancelar ditado').last);
        await tester.pump(const Duration(milliseconds: 40));
      }
      await tester.pumpAndSettle();
      expect(find.byTooltip('Ditar pergunta ao vivo'), findsOneWidget);
      expect(find.byType(TextField), findsOneWidget);

      await tester.tap(find.byTooltip('Ditar pergunta ao vivo'));
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.text('Qual a capital da França'), findsOneWidget);
      await tester.tap(find.byTooltip('Confirmar texto ditado'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller?.text,
        'Qual a capital da França',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'Pill de status nunca é cortado com reticências e rolagens usam física elástica iOS',
        (WidgetTester tester) async {
      await tester.pumpWidget(_app());
      await tester.pump();

      final Text pillText = tester.widget<Text>(find.textContaining('GPU KAGGLE'));
      expect(pillText.overflow, isNot(TextOverflow.ellipsis));
      expect(pillText.softWrap, isFalse);

      for (final SingleChildScrollView s
          in tester.widgetList<SingleChildScrollView>(find.byType(SingleChildScrollView))) {
        expect(s.physics, isA<BouncingScrollPhysics>());
      }

      await tester.fling(find.byType(SingleChildScrollView).last, const Offset(0, -300), 1800);
      await tester.pumpAndSettle();
      await tester.fling(find.byType(SingleChildScrollView).last, const Offset(0, 400), 2200);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('Reduzir movimento do sistema: sem escala ao tocar',
        (WidgetTester tester) async {
      await tester.pumpWidget(_app(reduceMotion: true));
      await tester.pump();

      final Finder pill = _pressableOf(find.text('Rápido'));
      final TestGesture finger = await tester.startGesture(tester.getCenter(find.text('Rápido')));
      await tester.pump(const Duration(milliseconds: 80));
      expect(_scaleOf(tester, pill), 1.0);
      await finger.up();
      await tester.pumpAndSettle();
      expect(find.text('Pensar'), findsOneWidget);
    });

    testWidgets('Drawer: busca de conversas filtra histórico e controle segmentado tem >= 44pt',
        (WidgetTester tester) async {
      final List<ChatConversation> history = <ChatConversation>[
        ChatConversation(
          id: 'c1',
          title: 'Receita de café gelado',
          updatedAt: DateTime(2026, 12, 5, 10),
          messages: <ChatMessage>[ChatMessage(id: 'u1', isUser: true, text: 'café')],
        ),
        ChatConversation(
          id: 'c2',
          title: 'Revisão de física quântica',
          updatedAt: DateTime(2026, 12, 5, 11),
          messages: <ChatMessage>[ChatMessage(id: 'u2', isUser: true, text: 'física')],
        ),
      ];
      await tester.pumpWidget(_app(history: history));
      await tester.pump();

      await tester.tap(find.byTooltip('Menu e histórico'));
      await tester.pumpAndSettle();

      expect(find.text('Receita de café gelado'), findsOneWidget);
      expect(find.text('Revisão de física quântica'), findsOneWidget);
      expect(
        tester.getSize(_pressableOf(find.text('Clara (Fem)'))).height,
        greaterThanOrEqualTo(kMinTouchTarget),
      );
      expect(
        tester.getSize(_pressableOf(find.text('Lucas (Masc)'))).height,
        greaterThanOrEqualTo(kMinTouchTarget),
      );

      final Finder searchField = find.widgetWithText(TextField, 'Buscar conversas');
      await tester.enterText(searchField, 'física');
      await tester.pump();
      expect(find.text('Revisão de física quântica'), findsOneWidget);
      expect(find.text('Receita de café gelado'), findsNothing);

      await tester.enterText(searchField, 'inexistente');
      await tester.pump();
      expect(find.text('Nenhuma conversa encontrada.'), findsOneWidget);

      await tester.tap(find.byTooltip('Limpar busca'));
      await tester.pump();
      expect(find.text('Receita de café gelado'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'Bolha de resposta: Markdown-lite, Copiar código, Copiar/Ouvir/Regenerar 44pt e mola no pensamento',
        (WidgetTester tester) async {
      bool regenerated = false;
      final ChatMessage msg = ChatMessage(
        id: 'm1',
        isUser: false,
        text: '# Resumo\nUse **molas** com `SpringSimulation`:\n```dart\nfinal x = 42;\n```',
        thinking: 'Passo 1: pensar.',
        thinkingMs: 1200,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            brightness: Brightness.dark,
            scaffoldBackgroundColor: ChatbotColors.background,
          ),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topCenter,
              child: SingleChildScrollView(
                child: ChatMessageBubble(
                  message: msg,
                  onSpeakTap: () {},
                  onRegenerateTap: () => regenerated = true,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('dart'), findsOneWidget);
      expect(find.text('Copiar código'), findsOneWidget);
      expect(tester.getSize(_pressableOf(find.text('Copiar código'))).height,
          greaterThanOrEqualTo(kMinTouchTarget));
      expect(tester.getSize(_pressableOf(find.text('Copiar'))).height,
          greaterThanOrEqualTo(kMinTouchTarget));
      expect(tester.getSize(_pressableOf(find.text('Ouvir'))).height,
          greaterThanOrEqualTo(kMinTouchTarget));
      expect(tester.getSize(_pressableOf(find.text('Regenerar'))).height,
          greaterThanOrEqualTo(kMinTouchTarget));
      expect(tester.getSize(_pressableOf(find.textContaining('Cadeia de pensamento'))).height,
          greaterThanOrEqualTo(kMinTouchTarget));

      expect(find.text('Passo 1: pensar.'), findsNothing);
      final double h0 = tester.getSize(find.byType(ChatMessageBubble)).height;
      await tester.tap(find.textContaining('Cadeia de pensamento'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      final double hMid = tester.getSize(find.byType(ChatMessageBubble)).height;
      await tester.pumpAndSettle();
      final double hEnd = tester.getSize(find.byType(ChatMessageBubble)).height;
      expect(find.text('Passo 1: pensar.'), findsOneWidget);
      expect(hMid, greaterThan(h0));
      expect(hEnd, greaterThanOrEqualTo(hMid),
          reason: 'altura cresce de forma contínua (mola sem overshoot)');

      await tester.tap(find.text('Copiar código'));
      await tester.pump();
      expect(find.text('Copiado'), findsOneWidget);

      await tester.tap(find.text('Regenerar'));
      await tester.pump();
      expect(regenerated, isTrue);

      await tester.pump(const Duration(seconds: 3));
      expect(tester.takeException(), isNull);
    });

    testWidgets('GrokComposer exibe botão Parar geração (■) >= 44pt durante streaming',
        (WidgetTester tester) async {
      final TextEditingController ctrl = TextEditingController();
      addTearDown(ctrl.dispose);
      bool stopped = false;

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            brightness: Brightness.dark,
            scaffoldBackgroundColor: ChatbotColors.background,
          ),
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: GrokComposer(
                controller: ctrl,
                mode: ChatMode.fast,
                attachment: const ChatAttachment(),
                isBusy: true,
                isDictating: false,
                dictationPreview: '',
                dictationLevel: 0.0,
                onModeChanged: (_) {},
                onClearAttachment: () {},
                onPickCamera: () {},
                onPickGallery: () {},
                onPickFile: () {},
                onStartDictation: () {},
                onCancelDictation: () {},
                onConfirmDictation: () {},
                onSend: () {},
                onOpenLiveVoice: () {},
                onStopGeneration: () => stopped = true,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final Finder stopBtn = find.byTooltip('Parar geração');
      expect(stopBtn, findsOneWidget);
      expect(
        tester.getSize(_pressableOf(stopBtn)).shortestSide,
        greaterThanOrEqualTo(kMinTouchTarget),
      );
      await tester.tap(stopBtn);
      await tester.pump();
      expect(stopped, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Modo Voz e Câmera estilo Grok Live: 4 cápsulas + Encerrar >= 44pt, spinner e ajustes',
        (WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            brightness: Brightness.dark,
            scaffoldBackgroundColor: ChatbotColors.background,
          ),
          home: ChatbotLiveScreen(
            settings: const ChatbotSettings(serverUrl: '', voice: 'fem', mode: ChatMode.fast),
            onSettingsChanged: (_) {},
          ),
        ),
      );
      // Frame inicial (antes das microtasks de boot): exibe CupertinoActivityIndicator nativo.
      expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
      for (final String tip in const <String>[
        'Voltar ao chat',
        'Ligar câmera no caderno',
        'Silenciar som do tutor',
        'Pausar microfone',
        'Ajustes de voz, OCR e FSRS-7',
        'Encerrar',
      ]) {
        expect(find.byTooltip(tip), findsOneWidget, reason: 'faltou $tip');
        final Size sz = tester.getSize(_pressableOf(find.byTooltip(tip)));
        expect(sz.height, greaterThanOrEqualTo(kMinTouchTarget), reason: '$tip altura ${sz.height}');
      }
      // Após o boot detectar URL vazia, exibe botão Reconectar >= 44pt.
      await tester.pump();
      expect(find.text('Reconectar'), findsOneWidget);
      expect(
        tester.getSize(_pressableOf(find.text('Reconectar'))).height,
        greaterThanOrEqualTo(kMinTouchTarget),
      );
      // Abre sheet de ajustes (Voz fixa, Trilha FSRS-7, Chandra OCR 2, Tripé, R2)
      await tester.tap(find.byTooltip('Ajustes de voz, OCR e FSRS-7'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Ajustes do Modo Ao Vivo'), findsOneWidget);
      expect(find.text('Chandra OCR 2 (cursiva)'), findsOneWidget);
      expect(find.text('Modo Tripé econômico'), findsOneWidget);
      expect(find.text('Voz Clara (Fixa)'), findsOneWidget);
      expect(find.text('Voz Lucas (Fixa)'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Responsividade Dynamic Type: zero overflow em 320@1.3x, 320@2.0x e 412@1.3x',
        (WidgetTester tester) async {
      const List<(Size, double)> matrix = <(Size, double)>[
        (Size(320, 640), 1.3),
        (Size(320, 640), 2.0),
        (Size(412, 915), 1.3),
      ];
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      for (final (Size size, double scale) in matrix) {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = size;
        await tester.pumpWidget(_app(textScale: scale));
        await tester.pump();
        expect(
          tester.takeException(),
          isNull,
          reason: 'Overflow em ${size.width}x${size.height} @ ${scale}x',
        );
      }
    });

    test(
        'SpringCurve é monotônica sem overshoot e termina exatamente em 1.0 (mola criticamente amortecida)',
        () {
      final Curve c = ChatbotMotion.smooth;
      double prev = 0.0;
      for (int i = 0; i <= 100; i++) {
        final double v = c.transform(i / 100.0);
        expect(v, greaterThanOrEqualTo(prev - 1e-9));
        expect(v, lessThanOrEqualTo(1.0 + 1e-9));
        prev = v;
      }
      expect(c.transform(1.0), 1.0);
    });
  });
}
