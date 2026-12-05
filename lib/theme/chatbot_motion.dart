import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';

/// Motor de molas físicas alinhado à Apple WWDC23 ("Animate with springs")
/// e WWDC18 ("Designing Fluid Interfaces"):
/// - parametrização intuitiva via `duration` (período perceptual) e `bounce` ([0.0, 1.0]);
/// - `bounce = 0.0` (criticamente amortecida) para transições de layout, cores e modais;
/// - rebote contido apenas em manipulação direta (toque/arraste), preservando velocidade ao interromper.
@immutable
class ChatbotMotion {
  /// Converte `(duration, bounce)` do SwiftUI diretamente para `SpringDescription`.
  /// Fórmulas da WWDC23: stiffness = (2π / duration)², dampingRatio = 1 - bounce.
  static SpringDescription appleSpring({
    required double duration,
    double bounce = 0.0,
  }) {
    final double clampedDuration = duration.clamp(0.08, 2.0);
    final double ratio = (1.0 - bounce.clamp(-0.9, 0.9)).clamp(0.1, 2.0);
    final double omega = (2.0 * math.pi) / clampedDuration;
    final double stiffness = omega * omega;
    return SpringDescription.withDampingRatio(
      mass: 1.0,
      stiffness: stiffness,
      ratio: ratio,
    );
  }

  /// Mola de toque interativo (WWDC23 snappy/interactive): resposta imediata com leveza tátil.
  static final SpringDescription press = appleSpring(duration: 0.28, bounce: 0.16);

  /// Mola criticamente amortecida para retornos de estado sem overshoot.
  static final SpringDescription settle = appleSpring(duration: 0.30, bounce: 0.0);

  /// Escala sutil enquanto o dedo pressiona (padrão contido HIG: nunca exagerado).
  static const double pressedScale = 0.96;

  /// Opacidade sutil ao pressionar controles (feedback duplo: escala + luminância).
  static const double pressedOpacity = 0.88;

  /// Duração perceptual para transições de layout/estado (mola criticamente amortecida).
  static const Duration layoutDuration = Duration(milliseconds: 300);

  /// Duração curta para micro-mudanças (ícone, badge, chevron).
  static const Duration microDuration = Duration(milliseconds: 220);

  /// Curva de mola criticamente amortecida (`bounce: 0.0`, zero overshoot) para layout e cores.
  static final Curve smooth = SpringCurve(durationSeconds: 0.30, bounce: 0.0);

  /// Curva ágil para barras de onda ao vivo e micro-respostas contínuas.
  static const Curve gesture = Curves.easeOutCubic;

  /// Física de rolagem elástica estilo iOS (sem brilho duro de overscroll do Android).
  static const ScrollPhysics scrollPhysics =
      BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics());
}

/// Curva baseada em `SpringSimulation` normalizada para terminar exatamente em `1.0`.
class SpringCurve extends Curve {
  const SpringCurve._(this._sim, this._seconds, this._end);

  factory SpringCurve({
    double durationSeconds = 0.30,
    double bounce = 0.0,
  }) {
    final SpringSimulation sim = SpringSimulation(
      ChatbotMotion.appleSpring(duration: durationSeconds, bounce: bounce),
      0.0,
      1.0,
      0.0,
    );
    final double end = sim.x(durationSeconds);
    return SpringCurve._(sim, durationSeconds, end == 0 ? 1.0 : end);
  }

  final SpringSimulation _sim;
  final double _seconds;
  final double _end;

  @override
  double transformInternal(double t) {
    if (t <= 0.0) return 0.0;
    if (t >= 1.0) return 1.0;
    return _sim.x(t * _seconds) / _end;
  }
}

/// Comportamento de rolagem elástica estilo iOS em toda a aplicação.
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
