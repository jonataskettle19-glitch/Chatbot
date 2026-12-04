import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../models/chat_models.dart';
import '../theme/chatbot_tokens.dart';

/// Barra inferior estilo Grok:
/// - Modo normal: `+` (Câmera / Galeria / Arquivos), seletor `Rápido / Pensar`, microfone `🎤` e `|ı|ı| Falar` / `↑`.
/// - Modo ditado ao vivo (Screenshot 4): texto em itálico antecipando em tempo real + barras de onda + `✕` / `✓`.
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

  @override
  State<GrokComposer> createState() => _GrokComposerState();
}

class _GrokComposerState extends State<GrokComposer> {
  final GlobalKey _plusKey = GlobalKey();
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

  Future<void> _showAttachmentPopover() async {
    final RenderBox? box = _plusKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) {
      _showFallbackSheet();
      return;
    }
    final Offset pos = box.localToGlobal(Offset.zero);
    final Size size = MediaQuery.sizeOf(context);
    final String? action = await showMenu<String>(
      context: context,
      color: ChatbotColors.surfaceElevated,
      elevation: 10,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: const BorderSide(color: ChatbotColors.hairline, width: 0.8),
      ),
      position: RelativeRect.fromLTRB(
        pos.dx,
        (pos.dy - 196).clamp(16.0, size.height - 210),
        size.width - pos.dx - 220,
        size.height - pos.dy + 8,
      ),
      items: <PopupMenuEntry<String>>[
        const PopupMenuItem<String>(
          value: 'camera',
          height: 48,
          child: Row(
            children: <Widget>[
              Icon(Icons.photo_camera_outlined, color: ChatbotColors.label, size: 20),
              SizedBox(width: 14),
              Text('Câmera', style: ChatbotType.subhead),
            ],
          ),
        ),
        const PopupMenuItem<String>(
          value: 'gallery',
          height: 48,
          child: Row(
            children: <Widget>[
              Icon(Icons.photo_outlined, color: ChatbotColors.label, size: 20),
              SizedBox(width: 14),
              Text('Galeria', style: ChatbotType.subhead),
            ],
          ),
        ),
        const PopupMenuItem<String>(
          value: 'file',
          height: 48,
          child: Row(
            children: <Widget>[
              Icon(Icons.insert_drive_file_outlined, color: ChatbotColors.label, size: 20),
              SizedBox(width: 14),
              Text('Arquivos', style: ChatbotType.subhead),
            ],
          ),
        ),
      ],
    );
    if (action == 'camera') widget.onPickCamera();
    if (action == 'gallery') widget.onPickGallery();
    if (action == 'file') widget.onPickFile();
  }

  void _showFallbackSheet() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: ChatbotColors.surfaceElevated,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (BuildContext ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              ListTile(
                leading: const Icon(Icons.photo_camera_outlined, color: ChatbotColors.label),
                title: const Text('Câmera', style: ChatbotType.subhead),
                onTap: () {
                  Navigator.pop(ctx);
                  widget.onPickCamera();
                },
              ),
              ListTile(
                leading: const Icon(Icons.photo_outlined, color: ChatbotColors.label),
                title: const Text('Galeria', style: ChatbotType.subhead),
                onTap: () {
                  Navigator.pop(ctx);
                  widget.onPickGallery();
                },
              ),
              ListTile(
                leading: const Icon(Icons.insert_drive_file_outlined, color: ChatbotColors.label),
                title: const Text('Arquivos', style: ChatbotType.subhead),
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
    if (widget.isDictating) {
      return _buildDictationCard();
    }

    final bool canSend = _hasInput || !widget.attachment.isEmpty;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 10),
      padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
      decoration: BoxDecoration(
        color: ChatbotColors.surface,
        borderRadius: BorderRadius.circular(28),
        border: Border.all(color: ChatbotColors.hairline, width: 0.8),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (!widget.attachment.isEmpty) _buildAttachmentPreview(),
          TextField(
            controller: widget.controller,
            minLines: 1,
            maxLines: 5,
            style: ChatbotType.body.copyWith(color: ChatbotColors.label),
            textInputAction: TextInputAction.send,
            onSubmitted: (_) {
              if (canSend && !widget.isBusy) widget.onSend();
            },
            decoration: InputDecoration(
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(vertical: 6),
              border: InputBorder.none,
              hintText: 'Fazer uma pergunta',
              hintStyle: ChatbotType.body.copyWith(color: ChatbotColors.secondary),
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: <Widget>[
              _CircleIconButton(
                key: _plusKey,
                icon: Icons.add_rounded,
                tooltip: 'Anexar foto ou arquivo',
                onTap: _showAttachmentPopover,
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
              if (canSend)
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
              borderRadius: BorderRadius.circular(10),
              child: Image.memory(img, width: 48, height: 48, fit: BoxFit.cover),
            ),
          if (fname != null && fname.isNotEmpty)
            Flexible(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: ChatbotColors.surfaceElevated,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(fname, overflow: TextOverflow.ellipsis, style: ChatbotType.caption),
              ),
            ),
          const SizedBox(width: 6),
          GestureDetector(
            onTap: widget.onClearAttachment,
            child: const Icon(Icons.close_rounded, size: 18, color: ChatbotColors.secondary),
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
          padding: const EdgeInsets.only(bottom: 8, left: 12, right: 12),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              const Icon(Icons.keyboard_arrow_up_rounded, size: 16, color: ChatbotColors.secondary),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  'Toque no ✓ para confirmar ou envie direto',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ChatbotType.caption,
                ),
              ),
            ],
          ),
        ),
        Container(
          margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
          padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
          decoration: BoxDecoration(
            color: ChatbotColors.surface,
            borderRadius: BorderRadius.circular(28),
            border: Border.all(color: ChatbotColors.hairline, width: 0.9),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                liveText.isEmpty ? 'Ouvindo você em tempo real...' : liveText,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: ChatbotType.body.copyWith(
                  fontStyle: FontStyle.italic,
                  color: liveText.isEmpty ? ChatbotColors.tertiary : ChatbotColors.label,
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: <Widget>[
                  Tooltip(
                    message: 'Cancelar ditado',
                    child: Semantics(
                      button: true,
                      label: 'Cancelar ditado',
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: widget.onCancelDictation,
                        child: Container(
                          width: 44,
                          height: 44,
                          decoration: const BoxDecoration(color: ChatbotColors.surfaceHighlight, shape: BoxShape.circle),
                          child: const Icon(Icons.close_rounded, color: ChatbotColors.label, size: 22),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(child: _LiveWaveformStrip(level: widget.dictationLevel)),
                  const SizedBox(width: 12),
                  Tooltip(
                    message: 'Confirmar texto ditado',
                    child: Semantics(
                      button: true,
                      label: 'Confirmar texto ditado',
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: widget.onConfirmDictation,
                        child: Container(
                          width: 44,
                          height: 44,
                          decoration: const BoxDecoration(color: ChatbotColors.pillWhite, shape: BoxShape.circle),
                          child: const Icon(Icons.check_rounded, color: ChatbotColors.pillInk, size: 24),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _LiveWaveformStrip extends StatelessWidget {
  const _LiveWaveformStrip({required this.level});

  final double level;

  @override
  Widget build(BuildContext context) {
    const List<double> weights = <double>[0.25, 0.45, 0.72, 0.95, 0.65, 1.0, 0.85, 0.55, 0.9, 0.6, 0.4, 0.75, 0.35];
    final double clamped = level.clamp(0.08, 1.0);
    return SizedBox(
      height: 30,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: weights.map((double w) {
          final double h = (6 + 22 * w * clamped).clamp(4.0, 28.0);
          return AnimatedContainer(
            duration: const Duration(milliseconds: 90),
            width: 3,
            height: h,
            decoration: BoxDecoration(
              color: w > 0.5 ? ChatbotColors.label : ChatbotColors.secondary,
              borderRadius: BorderRadius.circular(2),
            ),
          );
        }).toList(),
      ),
    );
  }
}

class _CircleIconButton extends StatelessWidget {
  const _CircleIconButton({super.key, required this.icon, required this.tooltip, required this.onTap});

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        label: tooltip,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            width: 44,
            height: 44,
            decoration: const BoxDecoration(color: ChatbotColors.surfaceHighlight, shape: BoxShape.circle),
            child: Icon(icon, color: ChatbotColors.label, size: 21),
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
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        constraints: const BoxConstraints(minHeight: 44),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: ChatbotColors.surfaceHighlight,
          borderRadius: BorderRadius.circular(22),
          border: isThinking ? Border.all(color: ChatbotColors.thinkingAccent, width: 0.8) : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              isThinking ? Icons.psychology_alt_outlined : Icons.bolt_rounded,
              size: 18,
              color: isThinking ? ChatbotColors.thinkingAccent : ChatbotColors.label,
            ),
            const SizedBox(width: 6),
            Text(isThinking ? 'Pensar' : 'Rápido', style: ChatbotType.subhead),
            const SizedBox(width: 3),
            const Icon(Icons.keyboard_arrow_down_rounded, size: 17, color: ChatbotColors.secondary),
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
    return Semantics(
      button: true,
      label: 'Falar em tempo real',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 44),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          decoration: BoxDecoration(
            color: ChatbotColors.pillWhite,
            borderRadius: BorderRadius.circular(22),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              const Icon(Icons.graphic_eq_rounded, color: ChatbotColors.pillInk, size: 19),
              const SizedBox(width: 6),
              Text('Falar', style: ChatbotType.subhead.copyWith(color: ChatbotColors.pillInk, fontWeight: FontWeight.w700)),
            ],
          ),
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
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: busy ? null : onTap,
      child: Container(
        width: 44,
        height: 44,
        decoration: const BoxDecoration(color: ChatbotColors.pillWhite, shape: BoxShape.circle),
        child: Center(
          child: busy
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2, color: ChatbotColors.pillInk),
                )
              : const Icon(Icons.arrow_upward_rounded, color: ChatbotColors.pillInk, size: 22),
        ),
      ),
    );
  }
}
