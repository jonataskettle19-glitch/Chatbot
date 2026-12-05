import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/chatbot_tokens.dart';

/// Nova marca vetorial do Chatbot: estrela prismática de 4 pontas (superelipse contínua)
/// inscrita em um anel de abertura concêntrico com brilho especular sutil.
/// Substitui o antigo símbolo cortado ("Ø") que remetia a erro/desativado.
class ChatbotEmblem extends StatelessWidget {
  const ChatbotEmblem({
    super.key,
    this.size = 68,
    this.color = ChatbotColors.label,
    this.luminous = false,
  });

  final double size;
  final Color color;

  /// Quando `true` (ex.: hero da tela inicial e orbe de voz), aplica brilho radial contido
  /// e gradiente metálico estilo Apple OLED.
  final bool luminous;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _PrismStarEmblemPainter(color: color, luminous: luminous),
      ),
    );
  }
}

class _PrismStarEmblemPainter extends CustomPainter {
  const _PrismStarEmblemPainter({required this.color, required this.luminous});

  final Color color;
  final bool luminous;

  @override
  void paint(Canvas canvas, Size size) {
    final Offset c = Offset(size.width / 2, size.height / 2);
    final double s = math.min(size.width, size.height);
    final double outerR = s * 0.44;
    final Rect bounds = Rect.fromCircle(center: c, radius: outerR);

    if (luminous) {
      // Halo suave e discreto (profundidade sem neon exagerado)
      final Paint glow = Paint()
        ..shader = RadialGradient(
          colors: <Color>[
            ChatbotColors.thinkingAccent.withAlpha(42),
            ChatbotColors.systemBlue.withAlpha(18),
            Colors.transparent,
          ],
          stops: const <double>[0.0, 0.52, 1.0],
        ).createShader(Rect.fromCircle(center: c, radius: s * 0.56));
      canvas.drawCircle(c, s * 0.56, glow);

      // Disco escuro elevado concêntrico (sensação tátil de vidro polido)
      final Paint disc = Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[Color(0xFF28282D), Color(0xFF121215)],
        ).createShader(bounds);
      canvas.drawCircle(c, outerR, disc);
    }

    // Anel externo de precisão com reflexo superior (estilo bezel Apple)
    final Paint ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = (s * 0.028).clamp(1.0, 2.4)
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: luminous
            ? <Color>[
                Colors.white.withAlpha(115),
                ChatbotColors.thinkingAccent.withAlpha(58),
                Colors.white.withAlpha(24),
              ]
            : <Color>[
                color.withAlpha(140),
                color.withAlpha(55),
              ],
      ).createShader(bounds);
    canvas.drawCircle(c, outerR, ring);

    // Arco orbital secundário ultrafino (sugere inteligência contínua em movimento)
    final Paint orbit = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = (s * 0.016).clamp(0.7, 1.4)
      ..strokeCap = StrokeCap.round
      ..color = luminous
          ? ChatbotColors.thinkingAccent.withAlpha(120)
          : color.withAlpha(75);
    final Rect orbitRect = Rect.fromCircle(center: c, radius: outerR * 0.78);
    canvas.drawArc(orbitRect, -math.pi * 0.72, math.pi * 0.48, false, orbit);
    canvas.drawArc(orbitRect, math.pi * 0.28, math.pi * 0.48, false, orbit);

    // Estrela asteroide / superelipse de 4 pontas (curvas cúbicas suaves e simétricas)
    final double arm = s * (luminous ? 0.285 : 0.305);
    final double waist = arm * 0.16;
    final Path star = Path()
      ..moveTo(c.dx, c.dy - arm)
      ..cubicTo(c.dx + waist * 0.45, c.dy - waist, c.dx + waist, c.dy - waist * 0.45, c.dx + arm, c.dy)
      ..cubicTo(c.dx + waist, c.dy + waist * 0.45, c.dx + waist * 0.45, c.dy + waist, c.dx, c.dy + arm)
      ..cubicTo(c.dx - waist * 0.45, c.dy + waist, c.dx - waist, c.dy + waist * 0.45, c.dx - arm, c.dy)
      ..cubicTo(c.dx - waist, c.dy - waist * 0.45, c.dx - waist * 0.45, c.dy - waist, c.dx, c.dy - arm)
      ..close();

    final Paint starPaint = Paint()..style = PaintingStyle.fill;
    if (luminous) {
      starPaint.shader = const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: <Color>[
          Color(0xFFFFFFFF),
          Color(0xFFE6F4FF),
          Color(0xFF9ADFFF),
        ],
      ).createShader(Rect.fromCircle(center: c, radius: arm));
    } else {
      starPaint.color = color;
    }
    canvas.drawPath(star, starPaint);

    // Núcleo especular mínimo no centro
    final Paint core = Paint()
      ..color = luminous ? Colors.white.withAlpha(235) : color.withAlpha(240);
    canvas.drawCircle(c, s * 0.026, core);
  }

  @override
  bool shouldRepaint(covariant _PrismStarEmblemPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.luminous != luminous;
}
