import 'package:flutter/material.dart';

import '../models/chat_models.dart';
import '../theme/chatbot_motion.dart';
import '../theme/chatbot_tokens.dart';

/// Sobreposição limpa (Apple HIG) de destaques visuais normalizados na grade 0..1000:
/// - **verde** (`ok`): acerto / passagem sólida
/// - **âmbar** (`warn`): quase lá / revisar
/// - **vermelho** (`error`): erro de conta, sinal ou coesão/norma
class VisualHighlightOverlay extends StatelessWidget {
  const VisualHighlightOverlay({
    super.key,
    required this.highlights,
    this.dimOutside = true,
  });

  final List<VisualHighlightBox> highlights;
  final bool dimOutside;

  static Color colorForStatus(String status) {
    switch (status) {
      case 'ok':
        return ChatbotColors.activeGreen;
      case 'error':
        return ChatbotColors.danger;
      default:
        return ChatbotColors.warningAmber;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (highlights.isEmpty) return const SizedBox.shrink();
    final bool reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;

    return IgnorePointer(
      child: AnimatedOpacity(
        opacity: 1.0,
        duration: reduceMotion ? Duration.zero : ChatbotMotion.layoutDuration,
        curve: ChatbotMotion.smooth,
        child: CustomPaint(
          painter: _HighlightBoxesPainter(
            highlights: highlights,
            dimOutside: dimOutside,
          ),
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints box) {
              return Stack(
                children: highlights.where((h) => h.label.isNotEmpty).map((VisualHighlightBox h) {
                  final double left = (h.xmin / 1000.0) * box.maxWidth;
                  final double top = (h.ymin / 1000.0) * box.maxHeight;
                  final Color c = colorForStatus(h.status);
                  final double pillTop = (top - 24).clamp(6.0, (box.maxHeight - 28).clamp(6.0, box.maxHeight));
                  final double pillLeft = left.clamp(6.0, (box.maxWidth - 130).clamp(6.0, box.maxWidth));
                  return Positioned(
                    left: pillLeft,
                    top: pillTop,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: Colors.black.withAlpha(195),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: c.withAlpha(200), width: 0.9),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Container(
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(color: c, shape: BoxShape.circle),
                          ),
                          const SizedBox(width: 5),
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 160),
                            child: Text(
                              h.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: ChatbotType.caption.copyWith(
                                color: ChatbotColors.label,
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                }).toList(),
              );
            },
          ),
        ),
      ),
    );
  }
}

class _HighlightBoxesPainter extends CustomPainter {
  const _HighlightBoxesPainter({
    required this.highlights,
    required this.dimOutside,
  });

  final List<VisualHighlightBox> highlights;
  final bool dimOutside;

  @override
  void paint(Canvas canvas, Size size) {
    if (highlights.isEmpty || size.isEmpty) return;

    final List<RRect> rects = highlights.map((VisualHighlightBox h) {
      final Rect r = Rect.fromLTRB(
        (h.xmin / 1000.0) * size.width,
        (h.ymin / 1000.0) * size.height,
        (h.xmax / 1000.0) * size.width,
        (h.ymax / 1000.0) * size.height,
      );
      return RRect.fromRectAndRadius(r, const Radius.circular(12));
    }).toList();

    if (dimOutside) {
      // Escurece suavemente fora das regiões apontadas (padrão visual guidance)
      final Path mask = Path()..addRect(Offset.zero & size);
      for (final RRect rr in rects) {
        mask.addRRect(rr);
      }
      mask.fillType = PathFillType.evenOdd;
      canvas.drawPath(mask, Paint()..color = Colors.black.withAlpha(78));
    }

    for (int i = 0; i < highlights.length; i++) {
      final VisualHighlightBox h = highlights[i];
      final RRect rr = rects[i];
      final Color c = VisualHighlightOverlay.colorForStatus(h.status);

      canvas.drawRRect(
        rr,
        Paint()
          ..color = c.withAlpha(32)
          ..style = PaintingStyle.fill,
      );
      canvas.drawRRect(
        rr,
        Paint()
          ..color = c.withAlpha(235)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.0,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _HighlightBoxesPainter oldDelegate) =>
      oldDelegate.highlights != highlights || oldDelegate.dimOutside != dimOutside;
}
