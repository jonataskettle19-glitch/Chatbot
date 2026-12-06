import 'package:flutter/cupertino.dart' show CupertinoActivityIndicator;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/chat_models.dart';
import '../theme/chatbot_motion.dart';
import '../theme/chatbot_tokens.dart';
import 'fsrs_study_sheet.dart';
import 'spring_pressable.dart';
import 'visual_highlight_overlay.dart';

/// Bolha de mensagem refinada segundo a Apple HIG:
/// - bolha do usuário com curvatura contínua (squircle) e largura confortável;
/// - resposta do assistente limpa, sem caixas desnecessárias (Deference: conteúdo é o herói);
/// - formatação leve de Markdown (negrito, itálico, código inline e blocos de código copiáveis);
/// - cadeia de pensamento expansível com mola criticamente amortecida e chevron rotativo;
/// - ações silenciosas (`Copiar`, `Ouvir`, `Regenerar`) com alvo mínimo de 44×44 pt.
class ChatMessageBubble extends StatefulWidget {
  const ChatMessageBubble({
    super.key,
    required this.message,
    this.isSpeakingThis = false,
    this.onSpeakTap,
    this.onRegenerateTap,
    this.onRateFsrs,
  });

  final ChatMessage message;
  final bool isSpeakingThis;
  final VoidCallback? onSpeakTap;
  final VoidCallback? onRegenerateTap;
  final ValueChanged<int>? onRateFsrs;

  @override
  State<ChatMessageBubble> createState() => _ChatMessageBubbleState();
}

class _ChatMessageBubbleState extends State<ChatMessageBubble> {
  bool _thoughtExpanded = false;
  bool _ocrExpanded = false;
  bool _copied = false;

  Widget _wrapAnimatedSize({required bool reduceMotion, required Widget child}) {
    if (reduceMotion) return child;
    return AnimatedSize(
      duration: ChatbotMotion.layoutDuration,
      curve: ChatbotMotion.smooth,
      alignment: Alignment.topCenter,
      child: child,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.message.isUser) {
      return _buildUserBubble();
    }
    return _buildAssistantBlock();
  }

  Widget _buildUserBubble() {
    final ChatMessage m = widget.message;
    return Align(
      alignment: Alignment.centerRight,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.80),
        child: Container(
          margin: const EdgeInsets.only(bottom: 18),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
          decoration: ShapeDecoration(
            color: ChatbotColors.userBubble,
            shape: higSquircle(
              20,
              side: const BorderSide(color: ChatbotColors.hairline, width: 0.5),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (m.imageBytes != null) ...<Widget>[
                ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: Stack(
                    children: <Widget>[
                      Image.memory(m.imageBytes!, height: 176, fit: BoxFit.cover),
                      if (m.highlights.isNotEmpty)
                        Positioned.fill(
                          child: VisualHighlightOverlay(
                            highlights: m.highlights,
                            dimOutside: false,
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
              ],
              if (m.fileName != null && m.fileName!.isNotEmpty) ...<Widget>[
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: ShapeDecoration(
                    color: ChatbotColors.surfaceElevated,
                    shape: higSquircle(10),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      const Icon(Icons.description_outlined, size: 15, color: ChatbotColors.secondary),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          m.fileName!,
                          overflow: TextOverflow.ellipsis,
                          style: ChatbotType.caption.copyWith(color: ChatbotColors.label),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
              ],
              if (m.text.isNotEmpty)
                Text(
                  m.text,
                  style: ChatbotType.body.copyWith(color: ChatbotColors.label),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildAssistantBlock() {
    final ChatMessage m = widget.message;
    final bool hasThinking = m.thinking.trim().isNotEmpty;
    final bool stillThinking = m.isStreaming && hasThinking && m.text.isEmpty;
    final bool expanded = _thoughtExpanded || stillThinking;
    final bool reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;

    return Padding(
      padding: const EdgeInsets.only(bottom: 24, left: 2, right: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (hasThinking) ...<Widget>[
            SpringPressable(
              onTap: () => setState(() => _thoughtExpanded = !_thoughtExpanded),
              pressedScale: 0.985,
              hapticStyle: HigHaptic.selection,
              child: _wrapAnimatedSize(
                reduceMotion: reduceMotion,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
                  decoration: ShapeDecoration(
                    color: ChatbotColors.surfaceElevated,
                    shape: higSquircle(
                      14,
                      side: BorderSide(
                        color: stillThinking
                            ? ChatbotColors.thinkingAccent.withAlpha(110)
                            : ChatbotColors.hairline,
                        width: 0.6,
                      ),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          if (stillThinking)
                            CupertinoActivityIndicator(
                              radius: 6.5,
                              color: ChatbotColors.thinkingAccent,
                              animating: !reduceMotion,
                            )
                          else
                            const Icon(
                              Icons.psychology_alt_outlined,
                              size: 16,
                              color: ChatbotColors.secondary,
                            ),
                          const SizedBox(width: 7),
                          Flexible(
                            child: Text(
                              stillThinking
                                  ? 'Pensando...'
                                  : 'Cadeia de pensamento${m.thinkingMs > 0 ? ' • ${(m.thinkingMs / 1000).toStringAsFixed(1)}s' : ''}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: ChatbotType.caption.copyWith(
                                color: stillThinking
                                    ? ChatbotColors.thinkingAccent
                                    : ChatbotColors.secondary,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          AnimatedRotation(
                            turns: expanded ? 0.5 : 0.0,
                            duration: reduceMotion ? Duration.zero : ChatbotMotion.microDuration,
                            curve: ChatbotMotion.smooth,
                            child: const Icon(
                              Icons.keyboard_arrow_down_rounded,
                              size: 16,
                              color: ChatbotColors.secondary,
                            ),
                          ),
                        ],
                      ),
                      if (expanded) ...<Widget>[
                        const SizedBox(height: 8),
                        Text(
                          m.thinking.trim(),
                          style: ChatbotType.footnote.copyWith(
                            color: ChatbotColors.secondary,
                            height: 1.48,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 10),
          ],
          if (m.ocrText.trim().isNotEmpty) ...<Widget>[
            SpringPressable(
              onTap: () => setState(() => _ocrExpanded = !_ocrExpanded),
              pressedScale: 0.985,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: ShapeDecoration(
                  color: ChatbotColors.surfaceElevated,
                  shape: higSquircle(
                    13,
                    side: BorderSide(color: ChatbotColors.systemBlue.withAlpha(85), width: 0.5),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        const Icon(
                          Icons.document_scanner_outlined,
                          size: 15,
                          color: ChatbotColors.systemBlue,
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            'Transcrição literal (${m.ocrEngine.contains('chandra') ? 'Chandra OCR 2' : 'OCR'})',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: ChatbotType.caption.copyWith(
                              color: ChatbotColors.systemBlue,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        Icon(
                          _ocrExpanded ? Icons.keyboard_arrow_up_rounded : Icons.keyboard_arrow_down_rounded,
                          size: 16,
                          color: ChatbotColors.secondary,
                        ),
                      ],
                    ),
                    if (_ocrExpanded) ...<Widget>[
                      const SizedBox(height: 6),
                      SelectableText(
                        m.ocrText.trim(),
                        style: ChatbotType.footnote.copyWith(color: ChatbotColors.body),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
          ],
          if (m.text.isNotEmpty)
            _FormattedAssistantText(text: m.text)
          else if (m.isStreaming && !stillThinking)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const CupertinoActivityIndicator(radius: 7, color: ChatbotColors.secondary),
                  const SizedBox(width: 9),
                  Flexible(
                    child: Text(
                      m.statusText.isNotEmpty ? m.statusText : 'Respondendo...',
                      style: ChatbotType.footnote,
                    ),
                  ),
                ],
              ),
            ),
          if (!m.isStreaming && m.text.isNotEmpty) ...<Widget>[
            const SizedBox(height: 4),
            Wrap(
              spacing: 4,
              runSpacing: 0,
              children: <Widget>[
                _QuietActionPill(
                  icon: _copied ? Icons.check_rounded : Icons.copy_rounded,
                  label: _copied ? 'Copiado' : 'Copiar',
                  active: _copied,
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: m.text));
                    HapticFeedback.lightImpact();
                    setState(() => _copied = true);
                    Future<void>.delayed(const Duration(seconds: 2), () {
                      if (mounted) setState(() => _copied = false);
                    });
                  },
                ),
                if (widget.onSpeakTap != null)
                  _QuietActionPill(
                    icon: widget.isSpeakingThis
                        ? Icons.stop_circle_outlined
                        : Icons.volume_up_rounded,
                    label: widget.isSpeakingThis ? 'Parar' : 'Ouvir',
                    active: widget.isSpeakingThis,
                    onTap: widget.onSpeakTap!,
                  ),
                if (widget.onRegenerateTap != null)
                  _QuietActionPill(
                    icon: Icons.refresh_rounded,
                    label: 'Regenerar',
                    onTap: widget.onRegenerateTap!,
                  ),
              ],
            ),
            if (widget.onRateFsrs != null && m.kcId != null && m.kcId!.isNotEmpty) ...<Widget>[
              const SizedBox(height: 6),
              FsrsRatingBar(
                selectedRating: m.ratedValue,
                onRate: widget.onRateFsrs!,
              ),
            ],
          ],
        ],
      ),
    );
  }
}

/// Renderiza texto simples direto com `SelectableText` (rápido e fiel) e ativa formatação
/// rica para blocos de código (```` ``` ````), `**negrito**`, `` `código` `` e títulos/listas.
class _FormattedAssistantText extends StatelessWidget {
  const _FormattedAssistantText({required this.text});

  final String text;

  static final RegExp _mdHint = RegExp(r'(```|\*\*[^*\n]+\*\*|`[^`\n]+`|^#{1,3}\s)', multiLine: true);
  static final RegExp _fenceRe = RegExp(r'```([a-zA-Z0-9_+-]*)\n?([\s\S]*?)```');
  static final RegExp _inlineRe = RegExp(r'(\*\*[^*\n]+\*\*|`[^`\n]+`)');

  @override
  Widget build(BuildContext context) {
    if (!_mdHint.hasMatch(text)) {
      return SelectableText(text, style: ChatbotType.body);
    }

    final List<Widget> blocks = <Widget>[];
    int cursor = 0;
    for (final RegExpMatch m in _fenceRe.allMatches(text)) {
      if (m.start > cursor) {
        final String before = text.substring(cursor, m.start).trim();
        if (before.isNotEmpty) blocks.add(_buildProse(before));
      }
      final String lang = (m.group(1) ?? '').trim();
      final String code = (m.group(2) ?? '').replaceFirst(RegExp(r'\n$'), '');
      blocks.add(_CodeBlockCard(language: lang, code: code));
      cursor = m.end;
    }
    if (cursor < text.length) {
      final String tail = text.substring(cursor).trim();
      if (tail.isNotEmpty) blocks.add(_buildProse(tail));
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        for (int i = 0; i < blocks.length; i++) ...<Widget>[
          if (i > 0) const SizedBox(height: 10),
          blocks[i],
        ],
      ],
    );
  }

  Widget _buildProse(String prose) {
    final List<TextSpan> spans = <TextSpan>[];
    final List<String> lines = prose.split('\n');
    for (int i = 0; i < lines.length; i++) {
      String line = lines[i];
      TextStyle lineStyle = ChatbotType.body;
      final RegExpMatch? heading = RegExp(r'^(#{1,3})\s+(.*)$').firstMatch(line);
      if (heading != null) {
        final int level = heading.group(1)!.length;
        line = heading.group(2)!;
        lineStyle = level == 1
            ? ChatbotType.display
            : ChatbotType.title.copyWith(height: 1.38);
      }
      int pos = 0;
      for (final RegExpMatch tok in _inlineRe.allMatches(line)) {
        if (tok.start > pos) {
          spans.add(TextSpan(text: line.substring(pos, tok.start), style: lineStyle));
        }
        final String raw = tok.group(0)!;
        if (raw.startsWith('**') && raw.endsWith('**')) {
          spans.add(
            TextSpan(
              text: raw.substring(2, raw.length - 2),
              style: lineStyle.copyWith(fontWeight: FontWeight.w600, color: ChatbotColors.label),
            ),
          );
        } else if (raw.startsWith('`') && raw.endsWith('`')) {
          spans.add(
            TextSpan(
              text: ' ${raw.substring(1, raw.length - 1)} ',
              style: ChatbotType.mono.copyWith(
                fontSize: (lineStyle.fontSize ?? 16.0) * 0.86,
                backgroundColor: ChatbotColors.surfaceTertiary,
                color: ChatbotColors.label,
              ),
            ),
          );
        }
        pos = tok.end;
      }
      if (pos < line.length) {
        spans.add(TextSpan(text: line.substring(pos), style: lineStyle));
      }
      if (i < lines.length - 1) {
        spans.add(const TextSpan(text: '\n'));
      }
    }
    return SelectableText.rich(TextSpan(children: spans));
  }
}

class _CodeBlockCard extends StatefulWidget {
  const _CodeBlockCard({required this.language, required this.code});

  final String language;
  final String code;

  @override
  State<_CodeBlockCard> createState() => _CodeBlockCardState();
}

class _CodeBlockCardState extends State<_CodeBlockCard> {
  bool _copied = false;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: ShapeDecoration(
        color: ChatbotColors.codeSurface,
        shape: higSquircle(
          14,
          side: const BorderSide(color: ChatbotColors.hairline, width: 0.6),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 2, 6, 2),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    widget.language.isEmpty ? 'código' : widget.language,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ChatbotType.caption.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                SpringPressable(
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: widget.code));
                    HapticFeedback.lightImpact();
                    setState(() => _copied = true);
                    Future<void>.delayed(const Duration(seconds: 2), () {
                      if (mounted) setState(() => _copied = false);
                    });
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(
                          _copied ? Icons.check_rounded : Icons.copy_rounded,
                          size: 14,
                          color: _copied ? ChatbotColors.activeGreen : ChatbotColors.secondary,
                        ),
                        const SizedBox(width: 5),
                        Text(
                          _copied ? 'Copiado' : 'Copiar código',
                          style: ChatbotType.caption.copyWith(
                            color: _copied ? ChatbotColors.activeGreen : ChatbotColors.secondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 1, color: ChatbotColors.hairline),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            physics: ChatbotMotion.scrollPhysics,
            padding: const EdgeInsets.all(14),
            child: SelectableText(widget.code, style: ChatbotType.mono),
          ),
        ],
      ),
    );
  }
}

class _QuietActionPill extends StatelessWidget {
  const _QuietActionPill({
    required this.icon,
    required this.label,
    required this.onTap,
    this.active = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final Color ink = active ? ChatbotColors.label : ChatbotColors.secondary;
    return SpringPressable(
      onTap: onTap,
      hapticStyle: HigHaptic.selection,
      child: Container(
        constraints: const BoxConstraints(minHeight: 32),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: active ? ChatbotColors.surfaceTertiary : ChatbotColors.surface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: active ? ChatbotColors.specular : ChatbotColors.hairline,
            width: 0.55,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, size: 14, color: ink),
            const SizedBox(width: 5),
            Text(
              label,
              style: ChatbotType.caption.copyWith(
                color: ink,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
