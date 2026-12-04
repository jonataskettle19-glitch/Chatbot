import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/chatbot_tokens.dart';

/// Emblema vetorial minimalista do Chatbot inspirado no traço limpo do Grok.
class ChatbotEmblem extends StatelessWidget {
  const ChatbotEmblem({super.key, this.size = 68, this.color = ChatbotColors.tertiary});

  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: _EmblemPainter(color)),
    );
  }
}

class _EmblemPainter extends CustomPainter {
  _EmblemPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final Offset c = Offset(size.width / 2, size.height / 2);
    final double r = size.width * 0.31;
    final Paint stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = size.width * 0.085
      ..strokeCap = StrokeCap.round;

    canvas.drawArc(Rect.fromCircle(center: c, radius: r), -0.45, math.pi * 1.48, false, stroke);
    canvas.drawLine(
      Offset(c.dx - size.width * 0.30, c.dy + size.width * 0.32),
      Offset(c.dx + size.width * 0.33, c.dy - size.width * 0.33),
      stroke,
    );
  }

  @override
  bool shouldRepaint(covariant _EmblemPainter oldDelegate) => oldDelegate.color != color;
}
