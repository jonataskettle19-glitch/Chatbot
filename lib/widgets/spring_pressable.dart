import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';

import '../theme/chatbot_motion.dart';
import '../theme/chatbot_tokens.dart';

/// Níveis de feedback tátil (Apple HIG • Playing Haptics).
enum HigHaptic { none, selection, light, medium }

/// Controle tátil estritamente compatível com a Apple HIG:
/// - área mínima de toque de 44×44 pt mesmo quando o elemento visual é mais compacto;
/// - resposta física imediata no `onPointerDown` (sem atraso de arena), retargeting contínuo
///   preservando a velocidade atual da mola caso o usuário solte ou interrompa no meio;
/// - cancelamento natural quando o dedo arrasta além de `kTouchSlop` (rolagem ou desistência);
/// - feedback sutil de opacidade combinado à escala;
/// - respeita "Reduzir movimento" (`MediaQuery.disableAnimations`).
class SpringPressable extends StatefulWidget {
  const SpringPressable({
    super.key,
    required this.onTap,
    required this.child,
    this.enabled = true,
    this.pressedScale = ChatbotMotion.pressedScale,
    this.pressedOpacity = ChatbotMotion.pressedOpacity,
    this.minHitSize = kMinTouchTarget,
    this.haptic = true,
    this.hapticStyle = HigHaptic.selection,
    this.semanticLabel,
    this.expandWidth = false,
  });

  final VoidCallback? onTap;
  final Widget child;
  final bool enabled;
  final double pressedScale;
  final double pressedOpacity;
  final double minHitSize;
  final bool haptic;
  final HigHaptic hapticStyle;
  final String? semanticLabel;
  final bool expandWidth;

  @override
  State<SpringPressable> createState() => _SpringPressableState();
}

class _SpringPressableState extends State<SpringPressable> with SingleTickerProviderStateMixin {
  late final AnimationController _scale = AnimationController.unbounded(vsync: this, value: 1.0);
  Offset? _downPosition;
  bool _reduceMotion = false;
  bool _isPressed = false;

  bool get _active => widget.enabled && widget.onTap != null;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
  }

  void _springTo(double target, {required bool pressing}) {
    if (!mounted) return;
    if (_isPressed != pressing) {
      setState(() => _isPressed = pressing);
    }
    if (_reduceMotion) {
      _scale.value = 1.0;
      return;
    }
    final SpringDescription desc = pressing ? ChatbotMotion.settle : ChatbotMotion.press;
    _scale.animateWith(
      SpringSimulation(desc, _scale.value, target, _scale.velocity),
    );
  }

  void _release() {
    if (_downPosition == null && !_isPressed) return;
    _downPosition = null;
    _springTo(1.0, pressing: false);
  }

  void _triggerHaptic() {
    if (!widget.haptic) return;
    switch (widget.hapticStyle) {
      case HigHaptic.none:
        return;
      case HigHaptic.selection:
        HapticFeedback.selectionClick();
      case HigHaptic.light:
        HapticFeedback.lightImpact();
      case HigHaptic.medium:
        HapticFeedback.mediumImpact();
    }
  }

  @override
  void dispose() {
    _scale.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final double targetOpacity = !_active
        ? 0.45
        : (_isPressed && !_reduceMotion ? widget.pressedOpacity : 1.0);

    final Widget visual = AnimatedOpacity(
      opacity: targetOpacity,
      duration: _reduceMotion ? Duration.zero : const Duration(milliseconds: 90),
      child: AnimatedBuilder(
        animation: _scale,
        builder: (BuildContext context, Widget? child) =>
            Transform.scale(scale: _scale.value, child: child),
        child: widget.child,
      ),
    );

    final Widget inner = widget.expandWidth
        ? ConstrainedBox(
            constraints: BoxConstraints(minWidth: double.infinity, minHeight: widget.minHitSize),
            child: Align(alignment: Alignment.center, heightFactor: 1.0, child: visual),
          )
        : ConstrainedBox(
            constraints: BoxConstraints(minWidth: widget.minHitSize, minHeight: widget.minHitSize),
            child: Center(widthFactor: 1.0, heightFactor: 1.0, child: visual),
          );

    final Widget hit = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _active
          ? () {
              _triggerHaptic();
              widget.onTap!();
            }
          : null,
      child: inner,
    );

    return Semantics(
      button: true,
      enabled: _active,
      label: widget.semanticLabel,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: _active
            ? (PointerDownEvent e) {
                _downPosition = e.position;
                _springTo(widget.pressedScale, pressing: true);
              }
            : null,
        onPointerMove: (PointerMoveEvent e) {
          final Offset? origin = _downPosition;
          if (origin != null && (e.position - origin).distance > kTouchSlop) {
            _release();
          }
        },
        onPointerUp: (_) => _release(),
        onPointerCancel: (_) => _release(),
        child: hit,
      ),
    );
  }
}
