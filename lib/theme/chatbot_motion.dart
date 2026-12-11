import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:motor/motor.dart';

import 'chatbot_tokens.dart';
import '../widgets/spring_pressable.dart';

/// Motor oficial de molas físicas Apple TV / SwiftUI (WWDC23 + WWDC18),
/// alimentado pelo pacote oficial `motor 1.1.0` (`CupertinoMotion`) sobre Flutter 3.50.2:
/// - Presets idênticos ao `SwiftUI.Spring` (`CupertinoMotion.smooth`, `.snappy`, `.bouncy`, `.interactive`);
/// - Preservação contínua de velocidade ao interromper ou inverter qualquer gesto (`SingleMotionController`);
/// - Projeção de momento WWDC18 (`projectVelocity`) + rubber-banding logarítmico autêntico do iOS;
/// - Rotas (`AppleSpringPageRoute`) e folhas (`showAppleSpringSheet`) 100% dirigidas por física real.
@immutable
class ChatbotMotion {
  /// Mola padrão oficial do iOS/SwiftUI (`duration: 550 ms, bounce: 0.0`).
  static const CupertinoMotion appleDefault = CupertinoMotion();

  /// Mola exata da transição espacial do Apple TV (Buscar / telas / overlays):
  /// decolagem imediata com assentamento sedoso e micro-presença orgânica.
  static const CupertinoMotion appleTvTransition = CupertinoMotion(
    duration: Duration(milliseconds: 420),
    bounce: 0.08,
  );

  /// Mola SwiftUI `.snappy` ajustada para controles táteis, pills deslizantes e soltura de botões.
  static const CupertinoMotion appleSnappy = CupertinoMotion.snappy(
    duration: Duration(milliseconds: 340),
  );

  /// Mola SwiftUI `.bouncy` para feedback vivo e expressivo.
  static const CupertinoMotion appleBouncy = CupertinoMotion.bouncy();

  /// Mola SwiftUI `.interactiveSpring` (`duration: 150 ms, bounce: 0.14`)
  /// para rastreamento instantâneo 1:1 do toque/arraste.
  static const CupertinoMotion appleInteractive = CupertinoMotion.interactive();

  /// Mola Apple iOS/tvOS para folhas modais com transferência de velocidade do dedo.
  static const CupertinoMotion appleSheet = CupertinoMotion(
    duration: Duration(milliseconds: 460),
    bounce: 0.05,
  );

  /// Mola criticamente amortecida para o menu lateral deslizante (zero overshoot).
  static const CupertinoMotion appleDrawer = CupertinoMotion.smooth(
    duration: Duration(milliseconds: 440),
  );

  /// Mola rápida sem rebote para mudanças discretas de layout/opacidade.
  static const CupertinoMotion appleSmoothQuick = CupertinoMotion.smooth(
    duration: Duration(milliseconds: 280),
  );

  /// Aliases compatíveis com toda a base do app.
  static const CupertinoMotion press = appleSnappy;
  static const CupertinoMotion settle = appleSmoothQuick;

  /// Escala contida durante o toque (Apple HIG).
  static const double pressedScale = 0.96;

  /// Opacidade sutil durante o toque (Apple HIG).
  static const double pressedOpacity = 0.88;

  /// Durações de referência para widgets que exigem `Duration` (ex: `AnimatedSize`, `AnimatedOpacity`).
  static const Duration layoutDuration = Duration(milliseconds: 380);
  static const Duration microDuration = Duration(milliseconds: 240);

  /// Curva baseada na mola `CupertinoMotion` (`motor`) para widgets implícitos do Flutter.
  static final Curve smooth = appleTvTransition.toCurve;

  /// Curva suave para barras de waveform contínuas.
  static const Curve gesture = Curves.easeOutCubic;

  /// Física de rolagem elástica estilo iOS/Apple TV (120 Hz butter-smooth).
  static const ScrollPhysics scrollPhysics =
      BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics());

  /// Fórmula oficial Apple WWDC18 ("Designing Fluid Interfaces", Session 803):
  /// projeta onde o elemento pousaria com desaceleração natural (`0.998` = UIScrollView.normal).
  static double projectVelocity(double velocityPixelsPerSec, {double decelerationRate = 0.998}) {
    return (velocityPixelsPerSec / 1000.0) * decelerationRate / (1.0 - decelerationRate);
  }

  /// Rubber-banding logarítmico autêntico do iOS quando o usuário puxa além do limite.
  static double rubberBand(double offset, double dimension, {double coefficient = 0.55}) {
    if (dimension <= 0) return 0;
    final double absOffset = offset.abs();
    final double damped = (1.0 - (1.0 / ((absOffset * coefficient / dimension) + 1.0))) * dimension;
    return offset.isNegative ? -damped : damped;
  }
}

/// Comportamento de rolagem elástica estilo Apple TV / iOS em toda a aplicação.
class ChatbotScrollBehavior extends MaterialScrollBehavior {
  const ChatbotScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => <PointerDeviceKind>{
        PointerDeviceKind.touch,
        PointerDeviceKind.mouse,
        PointerDeviceKind.stylus,
        PointerDeviceKind.trackpad,
      };

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) => ChatbotMotion.scrollPhysics;

  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) =>
      child;
}

/// Controller de rota que substitui curvas cúbicas do Flutter por `SpringSimulation` real
/// (`CupertinoMotion`) preservando velocidade tanto em `forward()` quanto em `reverse()`.
class _SpringRouteController extends AnimationController {
  _SpringRouteController({
    required super.vsync,
    required this.forwardMotion,
    required this.reverseMotion,
    super.debugLabel,
  }) : super.unbounded(value: 0.0);

  final CupertinoMotion forwardMotion;
  final CupertinoMotion reverseMotion;

  static const Tolerance _routeTolerance = Tolerance(distance: 0.002, velocity: 0.002);

  @override
  TickerFuture forward({double? from}) {
    final double start = from ?? value;
    return animateWith(
      SpringSimulation(
        forwardMotion.description,
        start,
        1.0,
        velocity,
        tolerance: _routeTolerance,
      ),
    );
  }

  @override
  TickerFuture reverse({double? from}) {
    final double start = from ?? value;
    return animateBackWith(
      SpringSimulation(
        reverseMotion.description,
        start,
        0.0,
        velocity,
        tolerance: _routeTolerance,
      ),
    );
  }
}

/// Entrada física com mola Apple TV (scale `0.965 -> 1.0` + lift `14 -> 0` + fade)
/// alimentada por `SingleMotionBuilder` real do pacote `motor`.
class AppleSpringEntrance extends StatelessWidget {
  const AppleSpringEntrance({
    super.key,
    required this.child,
    this.motion = ChatbotMotion.appleTvTransition,
    this.offsetY = 14.0,
    this.beginScale = 0.965,
  });

  final Widget child;
  final Motion motion;
  final double offsetY;
  final double beginScale;

  @override
  Widget build(BuildContext context) {
    final bool reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    if (reduceMotion) return child;
    return SingleMotionBuilder(
      from: 0.0,
      value: 1.0,
      motion: motion,
      child: child,
      builder: (BuildContext ctx, double v, Widget? c) {
        if ((v - 1.0).abs() < 0.001) return c!;
        final double opacity = v.clamp(0.0, 1.0);
        final double dy = offsetY * (1.0 - v);
        final double scale = beginScale + (1.0 - beginScale) * v;
        return Opacity(
          opacity: opacity,
          child: Transform.translate(
            offset: Offset(0, dy),
            child: Transform.scale(scale: scale, child: c),
          ),
        );
      },
    );
  }
}

/// Controle segmentado estilo Apple TV / iOS com pílula deslizante movida por
/// `SingleMotionBuilder` (`CupertinoMotion.snappy`, velocidade contínua em toques rápidos).
class AppleSlidingPillToggle extends StatelessWidget {
  const AppleSlidingPillToggle({
    super.key,
    required this.leftLabel,
    required this.rightLabel,
    required this.isLeftSelected,
    required this.onChanged,
  });

  final String leftLabel;
  final String rightLabel;
  final bool isLeftSelected;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final bool reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    return Container(
      height: 42,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: ChatbotColors.surfaceElevated,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: ChatbotColors.hairline, width: 0.5),
      ),
      child: LayoutBuilder(
        builder: (BuildContext ctx, BoxConstraints constraints) {
          final double halfWidth = constraints.maxWidth / 2;
          return Stack(
            children: <Widget>[
              SingleMotionBuilder(
                value: isLeftSelected ? 0.0 : 1.0,
                motion: ChatbotMotion.appleSnappy,
                active: !reduceMotion,
                builder: (BuildContext c, double t, Widget? _) {
                  return Transform.translate(
                    offset: Offset(t * halfWidth, 0),
                    child: Container(
                      width: halfWidth,
                      height: 36,
                      decoration: BoxDecoration(
                        color: ChatbotColors.surfaceHighlight,
                        borderRadius: BorderRadius.circular(11),
                        border: Border.all(color: Colors.white.withAlpha(32), width: 0.5),
                        boxShadow: <BoxShadow>[
                          BoxShadow(
                            color: Colors.black.withAlpha(70),
                            blurRadius: 8,
                            offset: const Offset(0, 2),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
              Row(
                children: <Widget>[
                  Expanded(
                    child: SpringPressable(
                      onTap: () => onChanged(true),
                      expandWidth: true,
                      minHitSize: 36,
                      pressedScale: 0.97,
                      hapticStyle: HigHaptic.selection,
                      child: SizedBox(
                        height: 36,
                        child: Center(
                          child: Text(
                            leftLabel,
                            style: ChatbotType.subhead.copyWith(
                              color: isLeftSelected ? ChatbotColors.label : ChatbotColors.secondary,
                              fontWeight: isLeftSelected ? FontWeight.w600 : FontWeight.w400,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  Expanded(
                    child: SpringPressable(
                      onTap: () => onChanged(false),
                      expandWidth: true,
                      minHitSize: 36,
                      pressedScale: 0.97,
                      hapticStyle: HigHaptic.selection,
                      child: SizedBox(
                        height: 36,
                        child: Center(
                          child: Text(
                            rightLabel,
                            style: ChatbotType.subhead.copyWith(
                              color: !isLeftSelected ? ChatbotColors.label : ChatbotColors.secondary,
                              fontWeight: !isLeftSelected ? FontWeight.w600 : FontWeight.w400,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Transição global de página com a curva física do Apple TV (`motor` `CupertinoMotion`)
/// compatível com Flutter 3.50+.
class AppleTvPageTransitionsBuilder extends PageTransitionsBuilder {
  const AppleTvPageTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final bool reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    if (reduceMotion) return child;
    final CurvedAnimation curved = CurvedAnimation(
      parent: animation,
      curve: ChatbotMotion.smooth,
      reverseCurve: ChatbotMotion.appleSmoothQuick.toCurve,
    );
    return AnimatedBuilder(
      animation: curved,
      child: child,
      builder: (BuildContext ctx, Widget? c) {
        final double v = curved.value;
        final double opacity = v.clamp(0.0, 1.0);
        final double scale = 0.96 + 0.04 * v;
        final double dy = 20.0 * (1.0 - v);
        return Opacity(
          opacity: opacity,
          child: Transform.translate(
            offset: Offset(0, dy),
            child: Transform.scale(scale: scale, child: c),
          ),
        );
      },
    );
  }
}

/// Transição de tela estilo Apple TV (profundidade espacial + mola física real `CupertinoMotion`):
/// a tela entrante emerge com escala `0.955 -> 1.0` + elevação `24 -> 0` + fade,
/// preservando velocidade se interrompida no meio.
class AppleSpringPageRoute<T> extends PageRoute<T> {
  AppleSpringPageRoute({
    required this.builder,
    super.settings,
    this.motion = ChatbotMotion.appleTvTransition,
  });

  final WidgetBuilder builder;
  final CupertinoMotion motion;

  @override
  bool get opaque => false;

  @override
  bool get barrierDismissible => false;

  @override
  Color? get barrierColor => Colors.black.withAlpha(115);

  @override
  String? get barrierLabel => null;

  @override
  bool get maintainState => true;

  @override
  Duration get transitionDuration => const Duration(milliseconds: 480);

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 340);

  @override
  AnimationController createAnimationController() {
    return _SpringRouteController(
      vsync: navigator!,
      forwardMotion: motion,
      reverseMotion: ChatbotMotion.appleSmoothQuick,
      debugLabel: 'AppleSpringPageRoute',
    );
  }

  @override
  Widget buildModalBarrier() {
    final Color? baseColor = barrierColor;
    if (baseColor == null || baseColor.a == 0) {
      return const SizedBox.shrink();
    }
    return AnimatedBuilder(
      animation: animation!,
      builder: (BuildContext context, Widget? _) {
        final double t = animation!.value.clamp(0.0, 1.0);
        return ModalBarrier(
          color: baseColor.withValues(alpha: baseColor.a * t),
          dismissible: barrierDismissible,
          semanticsLabel: barrierLabel,
          barrierSemanticsDismissible: semanticsDismissible,
        );
      },
    );
  }

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    return builder(context);
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final bool reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    if (reduceMotion) return child;
    return AnimatedBuilder(
      animation: animation,
      child: child,
      builder: (BuildContext ctx, Widget? c) {
        final double v = animation.value;
        final double opacity = v.clamp(0.0, 1.0);
        final double scale = 0.955 + 0.045 * v;
        final double dy = 24.0 * (1.0 - v);
        return Opacity(
          opacity: opacity,
          child: Transform.translate(
            offset: Offset(0, dy),
            child: Transform.scale(scale: scale, child: c),
          ),
        );
      },
    );
  }
}

/// Folha modal Apple TV / iOS 100% movida por física real `CupertinoMotion` (`motor 1.1.0`):
/// - abre com mola orgânica real (`ChatbotMotion.appleSheet`), nunca o slide rígido de 250ms do Android;
/// - suporta arrastar com o dedo 1:1 para baixo (com projeção de momento WWDC18 + transferência de velocidade);
/// - puxar para cima aplica rubber-banding autêntico do iOS sem quebrar o layout.
Future<T?> showAppleSpringSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool isScrollControlled = false,
}) {
  return Navigator.of(context, rootNavigator: false).push<T>(
    _AppleSpringSheetRoute<T>(
      builder: builder,
      isScrollControlled: isScrollControlled,
    ),
  );
}

class _AppleSpringSheetRoute<T> extends PopupRoute<T> {
  _AppleSpringSheetRoute({
    required this.builder,
    required this.isScrollControlled,
  });

  final WidgetBuilder builder;
  final bool isScrollControlled;

  @override
  Color? get barrierColor => Colors.black.withAlpha(155);

  @override
  bool get barrierDismissible => true;

  @override
  String? get barrierLabel => 'Fechar folha';

  @override
  Duration get transitionDuration => const Duration(milliseconds: 480);

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 320);

  @override
  AnimationController createAnimationController() {
    return _SpringRouteController(
      vsync: navigator!,
      forwardMotion: ChatbotMotion.appleSheet,
      reverseMotion: ChatbotMotion.appleSmoothQuick,
      debugLabel: 'AppleSpringSheetRoute',
    );
  }

  @override
  Widget buildModalBarrier() {
    final Color? baseColor = barrierColor;
    if (baseColor == null || baseColor.a == 0) {
      return const SizedBox.shrink();
    }
    return AnimatedBuilder(
      animation: animation!,
      builder: (BuildContext context, Widget? _) {
        final double t = animation!.value.clamp(0.0, 1.0);
        return ModalBarrier(
          color: baseColor.withValues(alpha: baseColor.a * t),
          dismissible: barrierDismissible,
          semanticsLabel: barrierLabel,
          barrierSemanticsDismissible: semanticsDismissible,
        );
      },
    );
  }

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    return _AppleSpringSheetBody(
      animation: animation,
      isScrollControlled: isScrollControlled,
      onDismiss: () => Navigator.of(context).maybePop(),
      child: builder(context),
    );
  }
}

class _AppleSpringSheetBody extends StatefulWidget {
  const _AppleSpringSheetBody({
    required this.animation,
    required this.isScrollControlled,
    required this.onDismiss,
    required this.child,
  });

  final Animation<double> animation;
  final bool isScrollControlled;
  final VoidCallback onDismiss;
  final Widget child;

  @override
  State<_AppleSpringSheetBody> createState() => _AppleSpringSheetBodyState();
}

class _AppleSpringSheetBodyState extends State<_AppleSpringSheetBody>
    with SingleTickerProviderStateMixin {
  late final SingleMotionController _dragCtrl = SingleMotionController(
    motion: ChatbotMotion.appleSheet,
    vsync: this,
    initialValue: 0.0,
  );
  double _rawDragY = 0.0;

  @override
  void dispose() {
    _dragCtrl.dispose();
    super.dispose();
  }

  void _onDragStart(DragStartDetails details) {
    _dragCtrl.stop(canceled: true);
    _rawDragY = _dragCtrl.value;
  }

  void _onDragUpdate(DragUpdateDetails details) {
    _rawDragY += details.delta.dy;
    final double visualY = _rawDragY < 0
        ? ChatbotMotion.rubberBand(_rawDragY, 44.0)
        : _rawDragY;
    _dragCtrl.value = visualY;
  }

  void _onDragEnd(DragEndDetails details) {
    final double vy = details.velocity.pixelsPerSecond.dy;
    final double projected = _dragCtrl.value + ChatbotMotion.projectVelocity(vy, decelerationRate: 0.992);
    if (projected > 110.0 || vy > 700.0) {
      widget.onDismiss();
    } else {
      _rawDragY = 0.0;
      _dragCtrl.animateTo(0.0, withVelocity: vy);
    }
  }

  @override
  Widget build(BuildContext context) {
    final double maxHeight =
        MediaQuery.sizeOf(context).height * (widget.isScrollControlled ? 0.92 : 0.72);
    return Align(
      alignment: Alignment.bottomCenter,
      child: AnimatedBuilder(
        animation: Listenable.merge(<Listenable>[widget.animation, _dragCtrl]),
        builder: (BuildContext ctx, Widget? child) {
          final double progress = widget.animation.value;
          final double entryOffset = (1.0 - progress) * 320.0;
          final double totalY = entryOffset + _dragCtrl.value;
          final double scale = 0.97 + 0.03 * progress.clamp(0.0, 1.05);
          return Transform.translate(
            offset: Offset(0, totalY),
            child: Transform.scale(
              scale: scale,
              alignment: Alignment.bottomCenter,
              child: Opacity(
                opacity: progress.clamp(0.0, 1.0),
                child: child,
              ),
            ),
          );
        },
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onVerticalDragStart: _onDragStart,
          onVerticalDragUpdate: _onDragUpdate,
          onVerticalDragEnd: _onDragEnd,
          child: ClipRRect(
            borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
            child: Container(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: <Color>[Color(0xFF202024), ChatbotColors.surfaceElevated],
                ),
                borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
                border: Border(
                  top: BorderSide(color: ChatbotColors.specular, width: 0.65),
                ),
              ),
              child: Material(
                type: MaterialType.transparency,
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: maxHeight),
                  child: widget.child,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
