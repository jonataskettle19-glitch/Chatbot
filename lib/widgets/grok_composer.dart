import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/chat_models.dart';
import '../theme/chatbot_motion.dart';
import '../theme/chatbot_tokens.dart';
import 'spring_pressable.dart';

/// Compositor inferior fluido — estética OLED limpa + rigor estrito Apple HIG:
/// - superfícies com curvatura contínua (squircle) e borda especular sutil de 0.5 pt;
/// - todos os alvos tocáveis garantem região mínima de 44×44 pt com mola WWDC23;
/// - troca entre texto e ditado ao vivo com mola criticamente amortecida (zero overshoot);
/// - botão de interromper geração (`■`) durante streaming para controle total do usuário.
class GrokComposer extends StatefulWidget {
  const GrokComposer({
    super.key,
    required this.controller,
    required this.mode,
    required this.attachment,
    required this.isBusy,
    required this.isDictating,
    required this.dictationPreview,
    required this.dictationLevel,
    required this.onModeChanged,
    required this.onClearAttachment,
    required this.onPickCamera,
    required this.onPickGallery,
    required this.onPickFile,
    required this.onStartDictation,
    required this.onCancelDictation,
    required this.onConfirmDictation,
    required this.onSend,
    required this.onOpenLiveVoice,
    this.onStopGeneration,
  });

  final TextEditingController controller;
  final ChatMode mode;
  final ChatAttachment attachment;
  final bool isBusy;
  final bool isDictating;
  final String dictationPreview;
  final double dictationLevel;
  final ValueChanged<ChatMode> onModeChanged;
  final VoidCallback onClearAttachment;
  final VoidCallback onPickCamera;
  final VoidCallback onPickGallery;
  final VoidCallback onPickFile;
  final VoidCallback onStartDictation;
  final VoidCallback onCancelDictation;
  final VoidCallback onConfirmDictation;
  final VoidCallback onSend;
  final VoidCallback onOpenLiveVoice;
  final VoidCallback? onStopGeneration;

  @override
  State<GrokComposer> createState() => _GrokComposerState();
}

class _GrokComposerState extends State<GrokComposer> {
  bool _hasInput = false;

  @override
  void initState() {
    super.initState();
    _hasInput = widget.controller.text.trim().isNotEmpty;
    widget.controller.addListener(_onTextChanged);
  }

  @override
  void didUpdateWidget(covariant GrokComposer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onTextChanged);
      widget.controller.addListener(_onTextChanged);
      _hasInput = widget.controller.text.trim().isNotEmpty;
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onTextChanged);
    super.dispose();
  }

  void _onTextChanged() {
    final bool now = widget.controller.text.trim().isNotEmpty;
    if (now != _hasInput) {
      setState(() => _hasInput = now);
    }
  }

  Future<void> _showAttachmentPopover(BuildContext anchorContext) async {
    final RenderBox? box = anchorContext.findRenderObject() as RenderBox?;
    if (box == null) {
      _showFallbackSheet();
      return;
    }
    final Offset pos = box.localToGlobal(Offset.zero);
    final Size size = MediaQuery.sizeOf(context);
    final String? action = await showMenu<String>(
      context: context,
      color: ChatbotColors.surfaceElevated,
      elevation: 16,
      shadowColor: Colors.black.withAlpha(160),
      shape: higSquircle(
        18,
        side: const BorderSide(color: ChatbotColors.specular, width: 0.6),
      ),
      position: RelativeRect.fromLTRB(
        pos.dx,
        (pos.dy - 176).clamp(16.0, size.height - 190),
        size.width - pos.dx - 220,
        size.height - pos.dy + 10,
      ),
      items: <PopupMenuEntry<String>>[
        const PopupMenuItem<String>(
          value: 'camera',
          height: 48,
          child: _AttachmentMenuRow(
            icon: Icons.photo_camera_outlined,
            label: 'Câmera',
          ),
        ),
        const PopupMenuDivider(height: 1),
        const PopupMenuItem<String>(
          value: 'gallery',
          height: 48,
          child: _AttachmentMenuRow(
            icon: Icons.photo_outlined,
            label: 'Galeria',
          ),
        ),
        const PopupMenuDivider(height: 1),
        const PopupMenuItem<String>(
          value: 'file',
          height: 48,
          child: _AttachmentMenuRow(
            icon: Icons.insert_drive_file_outlined,
            label: 'Arquivos',
          ),
        ),
      ],
    );
    if (action != null) HapticFeedback.selectionClick();
    if (action == 'camera') widget.onPickCamera();
    if (action == 'gallery') widget.onPickGallery();
    if (action == 'file') widget.onPickFile();
  }

  void _showFallbackSheet() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: ChatbotColors.surfaceElevated,
      shape: const ContinuousRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(56)),
        side: BorderSide(color: ChatbotColors.hairline, width: 0.6),
      ),
      builder: (BuildContext ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 2, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              const HigSheetGrabber(),
              _SheetActionTile(
                icon: Icons.photo_camera_outlined,
                label: 'Câmera',
                onTap: () {
                  Navigator.pop(ctx);
                  widget.onPickCamera();
                },
              ),
              const Divider(height: 1, color: ChatbotColors.hairline),
              _SheetActionTile(
                icon: Icons.photo_outlined,
                label: 'Galeria',
                onTap: () {
                  Navigator.pop(ctx);
                  widget.onPickGallery();
                },
              ),
              const Divider(height: 1, color: ChatbotColors.hairline),
              _SheetActionTile(
                icon: Icons.insert_drive_file_outlined,
                label: 'Arquivos',
                onTap: () {
                  Navigator.pop(ctx);
                  widget.onPickFile();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    final Duration dur = reduceMotion ? Duration.zero : ChatbotMotion.layoutDuration;

    final Widget switcher = AnimatedSwitcher(
      duration: dur,
      switchInCurve: ChatbotMotion.smooth,
      switchOutCurve: ChatbotMotion.smooth,
      layoutBuilder: (Widget? current, List<Widget> previous) => Stack(
        alignment: Alignment.bottomCenter,
        children: <Widget>[
          // Camada que está saindo nunca intercepta toques durante o cross-fade.
          for (final Widget w in previous) IgnorePointer(key: w.key, child: w),
          if (current != null) IgnorePointer(key: current.key, ignoring: false, child: current),
        ],
      ),
      transitionBuilder: (Widget child, Animation<double> animation) {
        if (reduceMotion) return child;
        return FadeTransition(
          opacity: animation,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.97, end: 1.0).animate(animation),
            alignment: Alignment.bottomCenter,
            child: child,
          ),
        );
      },
      child: widget.isDictating
          ? KeyedSubtree(
              key: const ValueKey<String>('composer-dictation'),
              child: _buildDictationCard(),
            )
          : KeyedSubtree(
              key: const ValueKey<String>('composer-text'),
              child: _buildTextComposer(),
            ),
    );

    if (reduceMotion) return switcher;
    return AnimatedSize(
      duration: ChatbotMotion.layoutDuration,
      curve: ChatbotMotion.smooth,
      alignment: Alignment.bottomCenter,
      child: switcher,
    );
  }

  Widget _buildTextComposer() {
    final bool canSend = _hasInput || !widget.attachment.isEmpty;
    final bool showStop = widget.isBusy && widget.onStopGeneration != null;

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: ChatbotColors.glassComposer,
          shape: higSquircle(
            26,
            side: const BorderSide(color: ChatbotColors.specular, width: 0.65),
          ),
          shadows: <BoxShadow>[
            BoxShadow(
              color: Colors.black.withAlpha(110),
              blurRadius: 24,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 10, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              if (!widget.attachment.isEmpty) _buildAttachmentPreview(),
              TextField(
                controller: widget.controller,
                minLines: 1,
                maxLines: 5,
                cursorColor: ChatbotColors.label,
                style: ChatbotType.body.copyWith(color: ChatbotColors.label),
                textInputAction: TextInputAction.send,
                onSubmitted: (_) {
                  if (canSend && !widget.isBusy) {
                    HapticFeedback.lightImpact();
                    widget.onSend();
                  }
                },
                decoration: InputDecoration(
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(vertical: 5),
                  border: InputBorder.none,
                  hintText: 'Fazer uma pergunta',
                  hintStyle: ChatbotType.body.copyWith(color: ChatbotColors.secondary),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: <Widget>[
                  Builder(
                    builder: (BuildContext anchorContext) => _CircleIconButton(
                      icon: Icons.add_rounded,
                      tooltip: 'Anexar foto ou arquivo',
                      onTap: () => _showAttachmentPopover(anchorContext),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: _ModeSelectorPill(
                          mode: widget.mode,
                          onTap: () => widget.onModeChanged(
                            widget.mode == ChatMode.fast ? ChatMode.thinking : ChatMode.fast,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  _CircleIconButton(
                    icon: Icons.mic_none_rounded,
                    tooltip: 'Ditar pergunta ao vivo',
                    onTap: widget.onStartDictation,
                  ),
                  const SizedBox(width: 6),
                  if (showStop)
                    _StopStreamButton(onTap: widget.onStopGeneration!)
                  else if (canSend)
                    _SendArrowButton(busy: widget.isBusy, onTap: widget.onSend)
                  else
                    Flexible(
                      flex: 2,
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: _SpeakLivePillButton(onTap: widget.onOpenLiveVoice),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildAttachmentPreview() {
    final Uint8List? img = widget.attachment.imageBytes;
    final String? fname = widget.attachment.fileName;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (img != null)
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Image.memory(img, width: 48, height: 48, fit: BoxFit.cover),
            ),
          if (fname != null && fname.isNotEmpty)
            Flexible(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: ShapeDecoration(
                  color: ChatbotColors.surfaceTertiary,
                  shape: higSquircle(12, side: const BorderSide(color: ChatbotColors.hairline, width: 0.5)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    const Icon(Icons.description_outlined, size: 15, color: ChatbotColors.secondary),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        fname,
                        overflow: TextOverflow.ellipsis,
                        style: ChatbotType.caption.copyWith(color: ChatbotColors.label),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          const SizedBox(width: 4),
          SpringPressable(
            onTap: widget.onClearAttachment,
            semanticLabel: 'Remover anexo',
            hapticStyle: HigHaptic.light,
            child: Container(
              width: 28,
              height: 28,
              decoration: const BoxDecoration(
                color: ChatbotColors.surfaceTertiary,
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.close_rounded, size: 16, color: ChatbotColors.secondary),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDictationCard() {
    final String liveText = widget.dictationPreview.trim();
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Container(
                width: 6,
                height: 6,
                decoration: const BoxDecoration(
                  color: ChatbotColors.activeGreen,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 7),
              Flexible(
                child: Text(
                  'Toque em ✓ para confirmar',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ChatbotType.caption.copyWith(color: ChatbotColors.secondary),
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
          child: DecoratedBox(
            decoration: ShapeDecoration(
              color: ChatbotColors.glassComposer,
              shape: higSquircle(
                26,
                side: const BorderSide(color: ChatbotColors.specular, width: 0.7),
              ),
              shadows: <BoxShadow>[
                BoxShadow(
                  color: Colors.black.withAlpha(115),
                  blurRadius: 24,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 10, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    liveText.isEmpty ? 'Ouvindo você...' : liveText,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: ChatbotType.body.copyWith(
                      fontStyle: liveText.isEmpty ? FontStyle.normal : FontStyle.italic,
                      color: liveText.isEmpty ? ChatbotColors.tertiary : ChatbotColors.label,
                    ),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: <Widget>[
                      Tooltip(
                        message: 'Cancelar ditado',
                        child: SpringPressable(
                          onTap: widget.onCancelDictation,
                          semanticLabel: 'Cancelar ditado',
                          hapticStyle: HigHaptic.light,
                          child: Container(
                            width: kMinTouchTarget,
                            height: kMinTouchTarget,
                            decoration: const BoxDecoration(
                              color: ChatbotColors.surfaceTertiary,
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(Icons.close_rounded, color: ChatbotColors.label, size: 21),
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(child: _LiveWaveformStrip(level: widget.dictationLevel)),
                      const SizedBox(width: 12),
                      Tooltip(
                        message: 'Confirmar texto ditado',
                        child: SpringPressable(
                          onTap: widget.onConfirmDictation,
                          semanticLabel: 'Confirmar texto ditado',
                          hapticStyle: HigHaptic.medium,
                          child: Container(
                            width: kMinTouchTarget,
                            height: kMinTouchTarget,
                            decoration: const BoxDecoration(
                              color: ChatbotColors.pillWhite,
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(Icons.check_rounded, color: ChatbotColors.pillInk, size: 23),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _AttachmentMenuRow extends StatelessWidget {
  const _AttachmentMenuRow({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: <Widget>[
        Icon(icon, color: ChatbotColors.label, size: 20),
        const SizedBox(width: 14),
        Text(label, style: ChatbotType.subhead),
      ],
    );
  }
}

class _SheetActionTile extends StatelessWidget {
  const _SheetActionTile({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return SpringPressable(
      onTap: onTap,
      expandWidth: true,
      pressedScale: 0.985,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 13),
        child: Row(
          children: <Widget>[
            Icon(icon, color: ChatbotColors.label, size: 21),
            const SizedBox(width: 14),
            Text(label, style: ChatbotType.body.copyWith(color: ChatbotColors.label)),
          ],
        ),
      ),
    );
  }
}

class _LiveWaveformStrip extends StatelessWidget {
  const _LiveWaveformStrip({required this.level});

  final double level;

  @override
  Widget build(BuildContext context) {
    final bool reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    const List<double> weights = <double>[
      0.22,
      0.38,
      0.62,
      0.86,
      0.56,
      0.98,
      0.78,
      1.0,
      0.72,
      0.88,
      0.54,
      0.76,
      0.46,
      0.60,
      0.28,
    ];
    final double clamped = level.clamp(0.10, 1.0);
    return SizedBox(
      height: 30,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: List<Widget>.generate(weights.length, (int i) {
          final double w = weights[i];
          final double envelope = 0.28 + 0.72 * clamped;
          final double h = (5.0 + 23.0 * w * envelope).clamp(4.0, 28.0);
          return AnimatedContainer(
            duration: reduceMotion ? Duration.zero : Duration(milliseconds: 110 + (i % 3) * 28),
            curve: ChatbotMotion.gesture,
            width: 3.0,
            height: h,
            decoration: BoxDecoration(
              color: w > 0.65
                  ? ChatbotColors.label
                  : (w > 0.42 ? ChatbotColors.body : ChatbotColors.secondary),
              borderRadius: BorderRadius.circular(1.5),
            ),
          );
        }),
      ),
    );
  }
}

class _CircleIconButton extends StatelessWidget {
  const _CircleIconButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: SpringPressable(
        onTap: onTap,
        semanticLabel: tooltip,
        child: Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: ChatbotColors.surfaceTertiary,
            shape: BoxShape.circle,
            border: Border.all(color: ChatbotColors.hairline, width: 0.5),
          ),
          child: Icon(icon, color: ChatbotColors.label, size: 20),
        ),
      ),
    );
  }
}

class _ModeSelectorPill extends StatelessWidget {
  const _ModeSelectorPill({required this.mode, required this.onTap});

  final ChatMode mode;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bool isThinking = mode == ChatMode.thinking;
    final bool reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    return SpringPressable(
      onTap: onTap,
      hapticStyle: HigHaptic.selection,
      child: AnimatedContainer(
        duration: reduceMotion ? Duration.zero : ChatbotMotion.layoutDuration,
        curve: ChatbotMotion.smooth,
        constraints: const BoxConstraints(minHeight: 40),
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
        decoration: BoxDecoration(
          color: isThinking
              ? ChatbotColors.thinkingAccent.withAlpha(26)
              : ChatbotColors.surfaceTertiary,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: isThinking
                ? ChatbotColors.thinkingAccent.withAlpha(140)
                : ChatbotColors.hairline,
            width: 0.6,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              isThinking ? Icons.psychology_alt_outlined : Icons.bolt_rounded,
              size: 17,
              color: isThinking ? ChatbotColors.thinkingAccent : ChatbotColors.label,
            ),
            const SizedBox(width: 5),
            Text(
              isThinking ? 'Pensar' : 'Rápido',
              style: ChatbotType.subhead.copyWith(
                color: isThinking ? ChatbotColors.thinkingAccent : ChatbotColors.label,
              ),
            ),
            const SizedBox(width: 2),
            Icon(
              Icons.unfold_more_rounded,
              size: 15,
              color: isThinking
                  ? ChatbotColors.thinkingAccent.withAlpha(190)
                  : ChatbotColors.secondary,
            ),
          ],
        ),
      ),
    );
  }
}

class _SpeakLivePillButton extends StatelessWidget {
  const _SpeakLivePillButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return SpringPressable(
      onTap: onTap,
      semanticLabel: 'Falar em tempo real',
      hapticStyle: HigHaptic.light,
      child: Container(
        constraints: const BoxConstraints(minHeight: 40),
        padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 8),
        decoration: BoxDecoration(
          color: ChatbotColors.pillWhite,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Icon(Icons.graphic_eq_rounded, color: ChatbotColors.pillInk, size: 18),
            const SizedBox(width: 6),
            Text(
              'Falar',
              style: ChatbotType.subhead.copyWith(
                color: ChatbotColors.pillInk,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SendArrowButton extends StatelessWidget {
  const _SendArrowButton({required this.busy, required this.onTap});

  final bool busy;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return SpringPressable(
      onTap: busy ? null : onTap,
      enabled: !busy,
      semanticLabel: 'Enviar mensagem',
      hapticStyle: HigHaptic.light,
      child: Container(
        width: 40,
        height: 40,
        decoration: const BoxDecoration(color: ChatbotColors.pillWhite, shape: BoxShape.circle),
        child: Center(
          child: busy
              ? const SizedBox(
                  width: 17,
                  height: 17,
                  child: CircularProgressIndicator(strokeWidth: 2, color: ChatbotColors.pillInk),
                )
              : const Icon(Icons.arrow_upward_rounded, color: ChatbotColors.pillInk, size: 21),
        ),
      ),
    );
  }
}

class _StopStreamButton extends StatelessWidget {
  const _StopStreamButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: 'Parar geração',
      child: SpringPressable(
        onTap: onTap,
        semanticLabel: 'Parar geração',
        hapticStyle: HigHaptic.medium,
        child: Container(
          width: 40,
          height: 40,
          decoration: const BoxDecoration(color: ChatbotColors.pillWhite, shape: BoxShape.circle),
          child: const Center(
            child: Icon(Icons.stop_rounded, color: ChatbotColors.pillInk, size: 20),
          ),
        ),
      ),
    );
  }
}
