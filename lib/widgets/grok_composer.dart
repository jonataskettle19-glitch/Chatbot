import 'package:flutter/cupertino.dart' show CupertinoActivityIndicator;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/chat_models.dart';
import '../theme/chatbot_motion.dart';
import '../theme/chatbot_tokens.dart';
import 'spring_pressable.dart';

/// Compositor inferior estrito ao padrão Apple HIG (iOS Dark Mode):
/// - geometria simétrica em grade de 8 pt com borda hairline sutil (0.5 pt);
/// - folha de anexos nativa iOS Bottom Sheet em grade 3 colunas (nunca PopupMenu torto);
/// - gravação de voz 100% na nuvem (Whisper-Large-V3) sob controle total do usuário até tocar em ✓;
/// - transição com mola criticamente amortecida (zero overshoot).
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
    this.isTranscribing = false,
    this.dictationSeconds = 0,
    this.voiceReplyArmed = false,
    this.onToggleVoiceReplyArmed,
    this.webSearchEnabled = false,
    this.onToggleWebSearch,
  });

  final TextEditingController controller;
  final ChatMode mode;
  final ChatAttachment attachment;
  final bool isBusy;
  final bool isDictating;
  final bool isTranscribing;
  final int dictationSeconds;
  final bool voiceReplyArmed;
  final VoidCallback? onToggleVoiceReplyArmed;
  final bool webSearchEnabled;
  final VoidCallback? onToggleWebSearch;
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

  String _formatClock(int sec) {
    final int m = sec ~/ 60;
    final int s = sec % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  /// Apple TV / iOS Modal Sheet com física real `springster` + arraste elástico (zero PopupMenu torto).
  void _showAttachmentSheet() {
    HapticFeedback.selectionClick();
    showAppleSpringSheet<void>(
      context: context,
      builder: (BuildContext ctx) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              const HigSheetGrabber(),
              const SizedBox(height: 4),
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      'Adicionar à conversa',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ChatbotType.title,
                    ),
                  ),
                  const SizedBox(width: 8),
                  SpringPressable(
                    onTap: () => Navigator.pop(ctx),
                    semanticLabel: 'Fechar anexos',
                    child: Container(
                      width: 32,
                      height: 32,
                      decoration: const BoxDecoration(
                        color: ChatbotColors.surfaceTertiary,
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(Icons.close_rounded, size: 17, color: ChatbotColors.secondary),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              Row(
                children: <Widget>[
                  Expanded(
                    child: _HigAttachmentTile(
                      icon: Icons.photo_camera_outlined,
                      label: 'Câmera',
                      accent: ChatbotColors.systemBlue,
                      onTap: () {
                        Navigator.pop(ctx);
                        widget.onPickCamera();
                      },
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _HigAttachmentTile(
                      icon: Icons.photo_library_outlined,
                      label: 'Galeria',
                      accent: ChatbotColors.thinkingAccent,
                      onTap: () {
                        Navigator.pop(ctx);
                        widget.onPickGallery();
                      },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: <Widget>[
                  Expanded(
                    child: _HigAttachmentTile(
                      icon: Icons.description_outlined,
                      label: 'Arquivos',
                      accent: ChatbotColors.label,
                      onTap: () {
                        Navigator.pop(ctx);
                        widget.onPickFile();
                      },
                    ),
                  ),
                  if (widget.onToggleWebSearch != null) ...<Widget>[
                    const SizedBox(width: 12),
                    Expanded(
                      child: _HigAttachmentTile(
                        key: const ValueKey<String>('sheet-web-search-tile'),
                        icon: Icons.public_rounded,
                        label: 'Pesquisar na web',
                        subtitle: widget.webSearchEnabled ? 'Ativada' : 'Fontes ao vivo',
                        accent: ChatbotColors.systemBlue,
                        active: widget.webSearchEnabled,
                        onTap: () {
                          Navigator.pop(ctx);
                          widget.onToggleWebSearch!();
                        },
                      ),
                    ),
                  ],
                ],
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

    final Widget activeChild = widget.isDictating
        ? KeyedSubtree(
            key: const ValueKey<String>('composer-dictation'),
            child: _buildDictationCard(),
          )
        : widget.isTranscribing
            ? KeyedSubtree(
                key: const ValueKey<String>('composer-transcribing'),
                child: _buildTranscribingCard(),
              )
            : KeyedSubtree(
                key: const ValueKey<String>('composer-text'),
                child: _buildTextComposer(),
              );

    final Widget switcher = AnimatedSwitcher(
      duration: dur,
      switchInCurve: ChatbotMotion.smooth,
      switchOutCurve: ChatbotMotion.smooth,
      layoutBuilder: (Widget? current, List<Widget> previous) => Stack(
        alignment: Alignment.bottomCenter,
        children: <Widget>[
          for (final Widget w in previous) IgnorePointer(key: w.key, child: w),
          if (current != null) IgnorePointer(key: current.key, ignoring: false, child: current),
        ],
      ),
      transitionBuilder: (Widget child, Animation<double> animation) {
        if (reduceMotion) return child;
        return FadeTransition(
          opacity: animation,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.98, end: 1.0).animate(animation),
            alignment: Alignment.bottomCenter,
            child: child,
          ),
        );
      },
      child: activeChild,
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
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 10),
      child: Container(
        decoration: BoxDecoration(
          color: ChatbotColors.glassComposer,
          borderRadius: BorderRadius.circular(28),
          border: Border.all(color: ChatbotColors.hairline, width: 0.6),
          boxShadow: <BoxShadow>[
            BoxShadow(
              color: Colors.black.withAlpha(90),
              blurRadius: 20,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (!widget.attachment.isEmpty) _buildAttachmentPreview(),
            if (widget.webSearchEnabled || (widget.voiceReplyArmed && _hasInput))
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: <Widget>[
                    if (widget.webSearchEnabled && widget.onToggleWebSearch != null)
                      Tooltip(
                        message: 'Pesquisa na web ativa — toque para desativar',
                        child: SpringPressable(
                          key: const ValueKey<String>('web-search-active-chip'),
                          onTap: widget.onToggleWebSearch,
                          semanticLabel: 'Desativar pesquisa na web',
                          hapticStyle: HigHaptic.selection,
                          child: Container(
                            height: 30,
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            decoration: BoxDecoration(
                              color: ChatbotColors.systemBlue.withAlpha(32),
                              borderRadius: BorderRadius.circular(15),
                              border: Border.all(
                                color: ChatbotColors.systemBlue.withAlpha(130),
                                width: 0.6,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                const Icon(Icons.public_rounded, size: 14, color: ChatbotColors.systemBlue),
                                const SizedBox(width: 5),
                                Text(
                                  'Web',
                                  style: ChatbotType.caption.copyWith(
                                    color: ChatbotColors.systemBlue,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(width: 4),
                                const Icon(Icons.close_rounded, size: 13, color: ChatbotColors.systemBlue),
                              ],
                            ),
                          ),
                        ),
                      ),
                    if (widget.voiceReplyArmed && _hasInput)
                      Tooltip(
                        message: 'Resposta falada ativa — toque para silenciar',
                        child: SpringPressable(
                          key: const ValueKey<String>('voice-modality-pill'),
                          onTap: widget.onToggleVoiceReplyArmed,
                          semanticLabel: 'Desativar resposta falada neste envio',
                          hapticStyle: HigHaptic.selection,
                          child: Container(
                            height: 30,
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            decoration: BoxDecoration(
                              color: ChatbotColors.systemBlue.withAlpha(32),
                              borderRadius: BorderRadius.circular(15),
                              border: Border.all(
                                color: ChatbotColors.systemBlue.withAlpha(115),
                                width: 0.6,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                const Icon(Icons.volume_up_rounded, size: 14, color: ChatbotColors.systemBlue),
                                const SizedBox(width: 4),
                                Text(
                                  'Voz',
                                  style: ChatbotType.caption.copyWith(
                                    color: ChatbotColors.systemBlue,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(width: 3),
                                const Icon(Icons.close_rounded, size: 13, color: ChatbotColors.systemBlue),
                              ],
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            TextField(
              key: const ValueKey<String>('composer-text-field'),
              controller: widget.controller,
              minLines: 1,
              maxLines: 5,
              keyboardAppearance: Brightness.dark,
              cursorColor: ChatbotColors.systemBlue,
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
                contentPadding: const EdgeInsets.symmetric(vertical: 4, horizontal: 6),
                border: InputBorder.none,
                hintText: 'Fazer uma pergunta',
                hintStyle: ChatbotType.body.copyWith(color: ChatbotColors.secondary),
              ),
            ),
            const SizedBox(height: 10),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: <Widget>[
                _CircleIconButton(
                  icon: Icons.add_rounded,
                  tooltip: 'Anexar foto, arquivo ou pesquisar na web',
                  highlighted: widget.webSearchEnabled,
                  onTap: _showAttachmentSheet,
                ),
                const SizedBox(width: 8),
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
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 164),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerRight,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        _CircleIconButton(
                          icon: Icons.mic_none_rounded,
                          tooltip: 'Ditar pergunta ao vivo',
                          highlighted: widget.voiceReplyArmed,
                          onTap: widget.onStartDictation,
                        ),
                        const SizedBox(width: 6),
                        if (showStop)
                          _StopStreamButton(onTap: widget.onStopGeneration!)
                        else if (canSend)
                          _SendArrowButton(busy: widget.isBusy, onTap: widget.onSend)
                        else
                          _SpeakLivePillButton(onTap: widget.onOpenLiveVoice),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAttachmentPreview() {
    final Uint8List? img = widget.attachment.imageBytes;
    final String? fname = widget.attachment.fileName;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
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
                decoration: BoxDecoration(
                  color: ChatbotColors.surfaceTertiary,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: ChatbotColors.hairline, width: 0.5),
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
          const SizedBox(width: 6),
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

  Widget _buildTranscribingCard() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 10),
      child: Container(
        height: 68,
        decoration: BoxDecoration(
          color: ChatbotColors.glassComposer,
          borderRadius: BorderRadius.circular(28),
          border: Border.all(color: ChatbotColors.hairline, width: 0.6),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            const CupertinoActivityIndicator(radius: 9, color: ChatbotColors.systemBlue),
            const SizedBox(width: 12),
            Text(
              'Transcrevendo na nuvem...',
              style: ChatbotType.subhead.copyWith(color: ChatbotColors.label),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDictationCard() {
    final String liveText = widget.dictationPreview.trim();
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 10),
      child: Container(
        decoration: BoxDecoration(
          color: ChatbotColors.glassComposer,
          borderRadius: BorderRadius.circular(28),
          border: Border.all(color: ChatbotColors.specular, width: 0.65),
          boxShadow: <BoxShadow>[
            BoxShadow(
              color: Colors.black.withAlpha(110),
              blurRadius: 22,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: <Widget>[
                Container(
                  width: 7,
                  height: 7,
                  decoration: const BoxDecoration(
                    color: ChatbotColors.danger,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 7),
                Text(
                  liveText.isNotEmpty
                      ? liveText
                      : 'Gravando • ${_formatClock(widget.dictationSeconds)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ChatbotType.caption.copyWith(
                    color: ChatbotColors.label,
                    fontWeight: FontWeight.w500,
                    fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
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
                const SizedBox(width: 14),
                Expanded(child: _LiveWaveformStrip(level: widget.dictationLevel)),
                const SizedBox(width: 14),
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
    );
  }
}

class _HigAttachmentTile extends StatelessWidget {
  const _HigAttachmentTile({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.accent = ChatbotColors.label,
    this.subtitle,
    this.active = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final Color accent;
  final String? subtitle;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return SpringPressable(
      onTap: onTap,
      expandWidth: true,
      pressedScale: 0.96,
      hapticStyle: HigHaptic.light,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 15, horizontal: 10),
        decoration: BoxDecoration(
          color: active ? accent.withAlpha(28) : ChatbotColors.surfaceTertiary,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: active ? accent.withAlpha(165) : ChatbotColors.hairline,
            width: active ? 0.9 : 0.5,
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: accent.withAlpha(active ? 44 : 28),
                shape: BoxShape.circle,
                border: Border.all(color: accent.withAlpha(active ? 130 : 65), width: 0.5),
              ),
              child: Icon(icon, color: accent, size: 22),
            ),
            const SizedBox(height: 9),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: ChatbotType.footnote.copyWith(
                color: active ? accent : ChatbotColors.label,
                fontWeight: active ? FontWeight.w600 : FontWeight.w500,
              ),
            ),
            if (subtitle != null && subtitle!.isNotEmpty) ...<Widget>[
              const SizedBox(height: 2),
              Text(
                subtitle!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: ChatbotType.caption.copyWith(
                  color: active ? accent : ChatbotColors.secondary,
                  fontSize: 11,
                ),
              ),
            ],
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
      0.20,
      0.34,
      0.56,
      0.78,
      0.52,
      0.92,
      0.74,
      1.00,
      0.82,
      0.66,
      0.94,
      0.70,
      0.48,
      0.76,
      0.54,
      0.36,
      0.22,
    ];
    final double clamped = level.clamp(0.10, 1.0);
    return SizedBox(
      height: 30,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: List<Widget>.generate(weights.length, (int i) {
          final double w = weights[i];
          final double envelope = 0.24 + 0.76 * clamped;
          final double h = (4.0 + 24.0 * w * envelope).clamp(4.0, 28.0);
          return AnimatedContainer(
            duration: reduceMotion ? Duration.zero : Duration(milliseconds: 95 + (i % 3) * 25),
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
    this.highlighted = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool highlighted;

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
            color: highlighted
                ? ChatbotColors.systemBlue.withAlpha(32)
                : ChatbotColors.surfaceTertiary,
            shape: BoxShape.circle,
            border: Border.all(
              color: highlighted
                  ? ChatbotColors.systemBlue.withAlpha(140)
                  : ChatbotColors.hairline,
              width: 0.5,
            ),
          ),
          child: Icon(
            icon,
            color: highlighted ? ChatbotColors.systemBlue : ChatbotColors.label,
            size: 20,
          ),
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
        height: 40,
        padding: const EdgeInsets.symmetric(horizontal: 13),
        decoration: BoxDecoration(
          color: isThinking
              ? ChatbotColors.thinkingAccent.withAlpha(26)
              : ChatbotColors.surfaceTertiary,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: isThinking
                ? ChatbotColors.thinkingAccent.withAlpha(140)
                : ChatbotColors.hairline,
            width: 0.5,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              isThinking ? Icons.psychology_alt_outlined : Icons.bolt_rounded,
              size: 16,
              color: isThinking ? ChatbotColors.thinkingAccent : ChatbotColors.label,
            ),
            const SizedBox(width: 5),
            Text(
              isThinking ? 'Pensar' : 'Rápido',
              style: ChatbotType.subhead.copyWith(
                color: isThinking ? ChatbotColors.thinkingAccent : ChatbotColors.label,
              ),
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
        height: 40,
        padding: const EdgeInsets.symmetric(horizontal: 15),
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
          decoration: BoxDecoration(
            color: ChatbotColors.danger.withAlpha(32),
            shape: BoxShape.circle,
            border: Border.all(color: ChatbotColors.danger.withAlpha(140), width: 0.6),
          ),
          child: const Icon(Icons.stop_rounded, color: ChatbotColors.danger, size: 21),
        ),
      ),
    );
  }
}
