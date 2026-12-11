import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart' show CupertinoActivityIndicator;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/chat_models.dart';
import '../theme/chatbot_motion.dart';
import '../theme/chatbot_tokens.dart';
import 'spring_pressable.dart';

/// Bolha de mensagem pura Apple HIG (zero FSRS, zero OCR, zero ruído):
/// - bolha do usuário em cinza elevado `#2C2C2E` com cantos suaves (22 pt);
/// - resposta do assistente sem caixa sobre OLED `#000000` (conteúdo é o herói);
/// - Markdown limpo (negrito, itálico, código inline e blocos copiáveis);
/// - cadeia de pensamento expansível e barra discreta de ações (`Copiar`, `Ouvir`, `Regenerar`).
class ChatMessageBubble extends StatefulWidget {
  const ChatMessageBubble({
    super.key,
    required this.message,
    this.isSpeakingThis = false,
    this.animateEntrance = true,
    this.onSpeakTap,
    this.onRegenerateTap,
    this.onOpenSourceUrl,
  });

  final ChatMessage message;
  final bool isSpeakingThis;
  final bool animateEntrance;
  final VoidCallback? onSpeakTap;
  final VoidCallback? onRegenerateTap;
  final ValueChanged<String>? onOpenSourceUrl;

  @override
  State<ChatMessageBubble> createState() => _ChatMessageBubbleState();
}

class _ChatMessageBubbleState extends State<ChatMessageBubble> {
  bool _thoughtExpanded = false;
  bool _webExpanded = false;
  bool _copied = false;
  Timer? _copiedResetTimer;

  @override
  void dispose() {
    _copiedResetTimer?.cancel();
    super.dispose();
  }

  void _copyText(String text) {
    if (text.trim().isEmpty) return;
    HapticFeedback.selectionClick();
    Clipboard.setData(ClipboardData(text: text));
    setState(() => _copied = true);
    _copiedResetTimer?.cancel();
    _copiedResetTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final Widget content = widget.message.isUser ? _buildUserBubble() : _buildAssistantBlock();
    if (!widget.animateEntrance) {
      return RepaintBoundary(child: content);
    }
    return RepaintBoundary(
      child: AppleSpringEntrance(
        offsetY: 12.0,
        beginScale: 0.975,
        motion: ChatbotMotion.appleTvTransition,
        child: content,
      ),
    );
  }

  Widget _buildUserBubble() {
    final ChatMessage m = widget.message;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.80),
            child: GestureDetector(
              onLongPress: m.text.trim().isNotEmpty ? () => _copyText(m.text) : null,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
                decoration: BoxDecoration(
                  color: ChatbotColors.userBubble,
                  borderRadius: BorderRadius.circular(22),
                  border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    if (m.imageBytes != null) ...<Widget>[
                      ClipRRect(
                        borderRadius: BorderRadius.circular(14),
                        child: Image.memory(m.imageBytes!, height: 180, fit: BoxFit.cover),
                      ),
                      const SizedBox(height: 8),
                    ],
                    if (m.fileName != null && m.fileName!.isNotEmpty) ...<Widget>[
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        decoration: BoxDecoration(
                          color: ChatbotColors.surfaceElevated,
                          borderRadius: BorderRadius.circular(10),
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
          ),
          if (m.text.trim().isNotEmpty) ...<Widget>[
            const SizedBox(height: 5),
            _QuietActionPill(
              key: ValueKey<String>('copy-user-${m.id}'),
              icon: _copied ? Icons.check_rounded : Icons.copy_rounded,
              label: _copied ? 'Copiado' : 'Copiar',
              active: _copied,
              compact: true,
              onTap: () => _copyText(m.text),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildAssistantBlock() {
    final ChatMessage m = widget.message;
    final bool hasThinking = m.thinking.trim().isNotEmpty;
    final bool statusIsThinking =
        m.isStreaming && m.text.isEmpty && m.statusText.toLowerCase().startsWith('pensando');
    final bool stillThinking = m.isStreaming && m.text.isEmpty && (hasThinking || statusIsThinking);
    final String lowStatus = m.statusText.toLowerCase();
    final bool statusIsWeb = m.isStreaming &&
        m.text.isEmpty &&
        (lowStatus.contains('web') ||
            lowStatus.contains('lendo') ||
            lowStatus.contains('entendendo') ||
            lowStatus.contains('sintetizando'));
    final bool showWebDisclosure = m.sources.isNotEmpty || statusIsWeb;
    final bool webSearchingNow = m.isStreaming && m.text.isEmpty && statusIsWeb;
    // Cadeia de pensamento e fontes web SEMPRE ocultas por padrão (seta ▾ fechada -> ▴ aberta).
    final bool expanded = _thoughtExpanded && hasThinking;
    final bool webExpanded = _webExpanded && m.sources.isNotEmpty;
    final bool reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    final String secLabel = m.thinkingMs >= 100
        ? '${(m.thinkingMs / 1000).toStringAsFixed(1).replaceAll('.', ',')}s'
        : '';

    return Padding(
      padding: const EdgeInsets.only(bottom: 24, left: 2, right: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (hasThinking || stillThinking) ...<Widget>[
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                SpringPressable(
                  key: ValueKey<String>('thought-toggle-${m.id}'),
                  onTap: hasThinking
                      ? () => setState(() => _thoughtExpanded = !_thoughtExpanded)
                      : null,
                  pressedScale: 0.985,
                  hapticStyle: HigHaptic.selection,
                  semanticLabel: expanded ? 'Ocultar pensamento' : 'Ver pensamento',
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        if (stillThinking)
                          _GrokThinkingDots(animate: !reduceMotion)
                        else
                          const Icon(
                            Icons.auto_awesome_outlined,
                            size: 15,
                            color: ChatbotColors.secondary,
                          ),
                        const SizedBox(width: 9),
                        Flexible(
                          child: Text(
                            stillThinking
                                ? (secLabel.isNotEmpty ? 'Pensando · $secLabel' : 'Pensando')
                                : (secLabel.isNotEmpty ? 'Pensou por $secLabel' : 'Pensamento'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: ChatbotType.subhead.copyWith(
                              color: ChatbotColors.secondary,
                              fontWeight: FontWeight.w500,
                              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                        if (hasThinking) ...<Widget>[
                          const SizedBox(width: 4),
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
                      ],
                    ),
                  ),
                ),
                Builder(
                  builder: (BuildContext ctx) {
                    final Widget body = expanded
                        ? Container(
                            key: ValueKey<String>('thought-body-${m.id}'),
                            margin: const EdgeInsets.only(top: 6, left: 7),
                            padding: const EdgeInsets.fromLTRB(13, 6, 8, 6),
                            decoration: const BoxDecoration(
                              border: Border(
                                left: BorderSide(color: ChatbotColors.hairline, width: 1.5),
                              ),
                            ),
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxHeight: 280),
                              child: SingleChildScrollView(
                                physics: ChatbotMotion.scrollPhysics,
                                child: Text(
                                  m.thinking.trim(),
                                  style: ChatbotType.footnote.copyWith(
                                    color: ChatbotColors.secondary,
                                    height: 1.5,
                                  ),
                                ),
                              ),
                            ),
                          )
                        : const SizedBox(width: double.infinity, height: 0);
                    if (reduceMotion) return body;
                    return AnimatedSize(
                      duration: ChatbotMotion.layoutDuration,
                      curve: ChatbotMotion.smooth,
                      alignment: Alignment.topCenter,
                      child: body,
                    );
                  },
                ),
              ],
            ),
            const SizedBox(height: 10),
          ],
          if (showWebDisclosure) ...<Widget>[
            _CollapsibleWebSourcesDisclosure(
              messageId: m.id,
              sources: m.sources,
              isSearching: webSearchingNow,
              statusText: m.statusText,
              expanded: webExpanded,
              reduceMotion: reduceMotion,
              onToggle: m.sources.isNotEmpty
                  ? () => setState(() => _webExpanded = !_webExpanded)
                  : null,
              onOpenUrl: widget.onOpenSourceUrl,
            ),
            const SizedBox(height: 10),
          ],
          if (m.text.isNotEmpty)
            m.isStreaming
                ? _FormattedAssistantText(text: m.text, isStreaming: true)
                : SelectionArea(
                    child: _FormattedAssistantText(text: m.text, isStreaming: false),
                  )
          else if (m.isStreaming && !stillThinking && !showWebDisclosure)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const CupertinoActivityIndicator(
                    radius: 7,
                    color: ChatbotColors.secondary,
                  ),
                  const SizedBox(width: 9),
                  Flexible(
                    child: Text(
                      m.statusText.isNotEmpty ? m.statusText : 'Respondendo...',
                      style: ChatbotType.footnote.copyWith(
                        color: ChatbotColors.secondary,
                        fontWeight: FontWeight.w400,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (!m.isStreaming && m.text.isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: <Widget>[
                _QuietActionPill(
                  icon: _copied ? Icons.check_rounded : Icons.copy_rounded,
                  label: _copied ? 'Copiado' : 'Copiar',
                  active: _copied,
                  onTap: () => _copyText(m.text),
                ),
                if (widget.onSpeakTap != null)
                  _QuietActionPill(
                    icon: widget.isSpeakingThis
                        ? Icons.stop_rounded
                        : Icons.volume_up_outlined,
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
          ],
        ],
      ),
    );
  }
}

/// Constelação de pontos orbitais minimalista estilo Grok ("Pensando") sobre OLED puro.
class _GrokThinkingDots extends StatefulWidget {
  const _GrokThinkingDots({required this.animate});

  final bool animate;

  @override
  State<_GrokThinkingDots> createState() => _GrokThinkingDotsState();
}

class _GrokThinkingDotsState extends State<_GrokThinkingDots>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    );
    if (widget.animate) _ctrl.repeat();
  }

  @override
  void didUpdateWidget(covariant _GrokThinkingDots oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.animate && !_ctrl.isAnimating) {
      _ctrl.repeat();
    } else if (!widget.animate && _ctrl.isAnimating) {
      _ctrl.stop();
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 18,
      height: 18,
      child: AnimatedBuilder(
        animation: _ctrl,
        builder: (BuildContext ctx, Widget? _) => CustomPaint(
          painter: _GrokDotsPainter(progress: _ctrl.value),
        ),
      ),
    );
  }
}

class _GrokDotsPainter extends CustomPainter {
  const _GrokDotsPainter({required this.progress});

  final double progress;

  @override
  void paint(Canvas canvas, Size size) {
    final Offset center = Offset(size.width / 2, size.height / 2);
    final double baseAngle = progress * math.pi * 2;
    final Paint paint = Paint()..style = PaintingStyle.fill;

    // Anel externo (8 pontos) + anel interno (4 pontos) com brilho suave em onda
    for (int i = 0; i < 8; i++) {
      final double a = baseAngle + (i * math.pi / 4);
      final double wave = 0.45 + 0.55 * math.sin(baseAngle * 2 - i * 0.75);
      final double r = size.width * 0.40;
      paint.color = Colors.white.withValues(alpha: (0.28 + 0.68 * wave).clamp(0.2, 0.96));
      canvas.drawCircle(
        Offset(center.dx + math.cos(a) * r, center.dy + math.sin(a) * r),
        1.15 + 0.35 * wave,
        paint,
      );
    }
    for (int i = 0; i < 4; i++) {
      final double a = -baseAngle * 1.2 + (i * math.pi / 2) + 0.4;
      final double wave = 0.5 + 0.5 * math.cos(baseAngle * 2 + i * 1.2);
      final double r = size.width * 0.19;
      paint.color = Colors.white.withValues(alpha: (0.25 + 0.55 * wave).clamp(0.2, 0.85));
      canvas.drawCircle(
        Offset(center.dx + math.cos(a) * r, center.dy + math.sin(a) * r),
        1.0,
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _GrokDotsPainter oldDelegate) =>
      oldDelegate.progress != progress;
}

/// Linha discreta estilo Apple HIG de pesquisa web em tempo real:
/// - fechada por padrão com seta pequena para baixo (▾);
/// - ao tocar, seta gira para cima (▴) e revela todos os sites consultados e lidos ao vivo.
class _CollapsibleWebSourcesDisclosure extends StatelessWidget {
  const _CollapsibleWebSourcesDisclosure({
    required this.messageId,
    required this.sources,
    required this.isSearching,
    required this.statusText,
    required this.expanded,
    required this.reduceMotion,
    this.onToggle,
    this.onOpenUrl,
  });

  final String messageId;
  final List<WebSource> sources;
  final bool isSearching;
  final String statusText;
  final bool expanded;
  final bool reduceMotion;
  final VoidCallback? onToggle;
  final ValueChanged<String>? onOpenUrl;

  @override
  Widget build(BuildContext context) {
    final int total = sources.length;
    final int readCount = sources.where((WebSource s) => s.status == 'read').length;
    final String label = isSearching
        ? (total > 0
            ? (readCount > 0
                ? 'Pesquisando na web · $readCount/$total lidos'
                : 'Pesquisando na web · $total sites')
            : (statusText.isNotEmpty ? statusText : 'Pesquisando na web...'))
        : (total == 1 ? 'Pesquisou 1 site na web' : 'Pesquisou $total sites na web');

    final Widget body = expanded
        ? Container(
            key: ValueKey<String>('web-sources-body-$messageId'),
            margin: const EdgeInsets.only(top: 6),
            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 10),
            decoration: BoxDecoration(
              color: ChatbotColors.surfaceElevated,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: ChatbotColors.hairline, width: 0.5),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                for (int idx = 0; idx < sources.length; idx++) ...<Widget>[
                  if (idx > 0)
                    const Divider(height: 1, thickness: 0.5, color: ChatbotColors.hairline),
                  _WebSourceListRow(
                    key: ValueKey<String>('web-source-chip-$idx'),
                    index: idx + 1,
                    source: sources[idx],
                    onTap: () => onOpenUrl?.call(sources[idx].url),
                  ),
                ],
              ],
            ),
          )
        : const SizedBox(width: double.infinity, height: 0);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        SpringPressable(
          key: ValueKey<String>('web-sources-toggle-$messageId'),
          onTap: onToggle,
          pressedScale: 0.985,
          hapticStyle: HigHaptic.selection,
          semanticLabel: expanded ? 'Ocultar sites consultados' : 'Ver sites consultados na web',
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (isSearching)
                  const CupertinoActivityIndicator(
                    radius: 6.5,
                    color: ChatbotColors.systemBlue,
                  )
                else
                  const Icon(
                    Icons.public_rounded,
                    size: 14,
                    color: ChatbotColors.systemBlue,
                  ),
                const SizedBox(width: 7),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ChatbotType.footnote.copyWith(
                      color: isSearching ? ChatbotColors.systemBlue : ChatbotColors.secondary,
                      fontWeight: FontWeight.w500,
                      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                if (total > 0) ...<Widget>[
                  const SizedBox(width: 3),
                  AnimatedRotation(
                    turns: expanded ? 0.5 : 0.0,
                    duration: reduceMotion ? Duration.zero : ChatbotMotion.microDuration,
                    curve: ChatbotMotion.smooth,
                    child: const Icon(
                      Icons.keyboard_arrow_down_rounded,
                      size: 15,
                      color: ChatbotColors.secondary,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        if (reduceMotion)
          body
        else
          AnimatedSize(
            duration: ChatbotMotion.layoutDuration,
            curve: ChatbotMotion.smooth,
            alignment: Alignment.topCenter,
            child: body,
          ),
      ],
    );
  }
}

class _WebSourceListRow extends StatelessWidget {
  const _WebSourceListRow({
    super.key,
    required this.index,
    required this.source,
    required this.onTap,
  });

  final int index;
  final WebSource source;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bool isReading = source.status == 'reading';
    final bool isRead = source.status == 'read';
    return SpringPressable(
      onTap: onTap,
      expandWidth: true,
      pressedScale: 0.985,
      hapticStyle: HigHaptic.selection,
      semanticLabel: 'Abrir fonte ${source.domain}',
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            SizedBox(
              width: 20,
              height: 20,
              child: Center(
                child: isReading
                    ? const CupertinoActivityIndicator(
                        radius: 5.5,
                        color: ChatbotColors.systemBlue,
                      )
                    : isRead
                        ? const Icon(
                            Icons.check_circle_rounded,
                            size: 14,
                            color: ChatbotColors.activeGreen,
                          )
                        : Container(
                            width: 17,
                            height: 17,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: ChatbotColors.systemBlue.withAlpha(32),
                              shape: BoxShape.circle,
                            ),
                            child: Text(
                              '$index',
                              style: const TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w700,
                                color: ChatbotColors.systemBlue,
                              ),
                            ),
                          ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Flexible(
                        child: Text(
                          source.domain,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ChatbotType.caption.copyWith(
                            color: ChatbotColors.secondary,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                      if (source.official) ...<Widget>[
                        const SizedBox(width: 5),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                          decoration: BoxDecoration(
                            color: ChatbotColors.systemBlue.withAlpha(28),
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Text(
                            'Oficial',
                            style: ChatbotType.caption.copyWith(
                              fontSize: 10,
                              color: ChatbotColors.systemBlue,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                      if (isReading) ...<Widget>[
                        const SizedBox(width: 5),
                        Text(
                          'Lendo...',
                          style: ChatbotType.caption.copyWith(
                            fontSize: 10,
                            color: ChatbotColors.systemBlue,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 1),
                  Text(
                    source.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: ChatbotType.footnote.copyWith(
                      color: ChatbotColors.label,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            const Icon(
              Icons.north_east_rounded,
              size: 13,
              color: ChatbotColors.tertiary,
            ),
          ],
        ),
      ),
    );
  }
}

class _QuietActionPill extends StatelessWidget {
  const _QuietActionPill({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.active = false,
    this.compact = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool active;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final Color tint = active ? ChatbotColors.systemBlue : ChatbotColors.secondary;
    return SpringPressable(
      onTap: onTap,
      hapticStyle: HigHaptic.selection,
      child: Container(
        height: compact ? 28 : 32,
        padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 11),
        decoration: BoxDecoration(
          color: active ? ChatbotColors.systemBlue.withAlpha(24) : ChatbotColors.surfaceElevated,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: active ? ChatbotColors.systemBlue.withAlpha(110) : ChatbotColors.hairline,
            width: 0.5,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, size: compact ? 13 : 14, color: tint),
            const SizedBox(width: 5),
            Text(
              label,
              style: ChatbotType.caption.copyWith(
                color: active ? ChatbotColors.systemBlue : ChatbotColors.body,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FormattedAssistantText extends StatelessWidget {
  const _FormattedAssistantText({
    required this.text,
    this.isStreaming = false,
  });

  final String text;
  final bool isStreaming;

  /// Evita que delimitadores Markdown incompletos (`**`, `*`, `` ` ``, `~~`, `###`)
  /// pisquem crus na tela enquanto o modelo ainda está gerando a frase.
  static String sanitizeStreamingProse(String raw) {
    if (raw.isEmpty) return raw;
    String s = raw.replaceAll('\r\n', '\n');
    // Remove linhas finais contendo apenas marcadores vazios de Markdown (ex: "\n\n**" ou "\n### ")
    while (true) {
      final String next = s.replaceFirst(
        RegExp(r'(\n|\A)[ \t]*(?:\*{1,3}|_{1,3}|~{1,2}|`{1,2}|#{1,3})[ \t]*$'),
        '',
      );
      if (next == s) break;
      s = next;
    }
    // Remove marcadores soltos pendentes na ponta da linha atual (ex: "texto **")
    s = s.replaceFirst(RegExp(r'(?:^|\s)(?:\*\*|\*|~~|`)$'), '');

    final List<String> lines = s.split('\n');
    final List<String> out = <String>[];
    for (String line in lines) {
      if (RegExp(r'\*\*').allMatches(line).length.isOdd) {
        line = '$line**';
      }
      if (RegExp(r'~~').allMatches(line).length.isOdd) {
        line = '$line~~';
      }
      if (RegExp(r'`').allMatches(line).length.isOdd) {
        line = '$line`';
      }
      out.add(line);
    }
    return out.join('\n');
  }

  @override
  Widget build(BuildContext context) {
    final List<_MdSegment> segments = _splitCodeFences(text);
    final List<Widget> blocks = <Widget>[];
    for (int i = 0; i < segments.length; i++) {
      final _MdSegment seg = segments[i];
      if (seg.isCode) {
        blocks.add(_CodeBlockCard(language: seg.language, code: seg.content));
      } else {
        final bool isTailProse = isStreaming && i == segments.length - 1;
        final String prose = isTailProse ? sanitizeStreamingProse(seg.content) : seg.content;
        blocks.addAll(_buildProseBlocks(prose));
      }
    }
    if (blocks.isEmpty) {
      return Text.rich(TextSpan(style: ChatbotType.body, text: text));
    }
    if (blocks.length == 1) return blocks.first;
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

  List<_MdSegment> _splitCodeFences(String raw) {
    final List<_MdSegment> out = <_MdSegment>[];
    final RegExp fence = RegExp(r'```([a-zA-Z0-9_+#.-]*)\n?([\s\S]*?)```');
    int last = 0;
    for (final RegExpMatch m in fence.allMatches(raw)) {
      if (m.start > last) {
        out.add(_MdSegment(isCode: false, content: raw.substring(last, m.start)));
      }
      out.add(_MdSegment(
        isCode: true,
        language: (m.group(1) ?? '').trim(),
        content: (m.group(2) ?? '').trimRight(),
      ));
      last = m.end;
    }
    if (last < raw.length) {
      final String tail = raw.substring(last);
      // Suporta bloco de código ainda em streaming antes do fechamento ```
      final RegExp openFence = RegExp(r'```([a-zA-Z0-9_+#.-]*)\n([\s\S]*)$');
      final RegExpMatch? openMatch = openFence.firstMatch(tail);
      if (openMatch != null) {
        if (openMatch.start > 0) {
          out.add(_MdSegment(isCode: false, content: tail.substring(0, openMatch.start)));
        }
        out.add(_MdSegment(
          isCode: true,
          language: (openMatch.group(1) ?? '').trim(),
          content: (openMatch.group(2) ?? '').trimRight(),
        ));
      } else {
        out.add(_MdSegment(isCode: false, content: tail));
      }
    }
    return out.isEmpty ? <_MdSegment>[_MdSegment(isCode: false, content: raw)] : out;
  }

  List<Widget> _buildProseBlocks(String raw) {
    final List<Widget> widgets = <Widget>[];
    final List<String> lines = raw.replaceAll('\r\n', '\n').split('\n');
    final List<String> paraBuf = <String>[];

    void flushParagraph() {
      if (paraBuf.isEmpty) return;
      final String joined = paraBuf.join('\n').trim();
      paraBuf.clear();
      if (joined.isEmpty) return;
      widgets.add(
        Text.rich(
          TextSpan(style: ChatbotType.body, children: _parseInline(joined)),
        ),
      );
    }

    final RegExp headingRe = RegExp(r'^(#{1,3})\s+(.+)$');
    final RegExp bulletRe = RegExp(r'^\s*[-*•]\s+(.+)$');
    final RegExp numberedRe = RegExp(r'^\s*(\d+)\.\s+(.+)$');
    final RegExp quoteRe = RegExp(r'^\s*>\s?(.*)$');
    final RegExp hrRe = RegExp(r'^\s*([-*_])\1{2,}\s*$');

    for (final String line in lines) {
      final String trimmed = line.trim();
      if (trimmed.isEmpty) {
        flushParagraph();
        continue;
      }
      if (hrRe.hasMatch(trimmed)) {
        flushParagraph();
        widgets.add(
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 4),
            child: Divider(height: 1, thickness: 0.5, color: ChatbotColors.hairline),
          ),
        );
        continue;
      }
      final RegExpMatch? hm = headingRe.firstMatch(trimmed);
      if (hm != null) {
        flushParagraph();
        final int level = hm.group(1)!.length;
        final String headingText = hm.group(2)!.trim();
        final TextStyle style = level == 1
            ? ChatbotType.display
            : (level == 2
                ? ChatbotType.title.copyWith(fontSize: 18)
                : ChatbotType.title.copyWith(fontSize: 16.5));
        widgets.add(
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text.rich(
              TextSpan(style: style, children: _parseInline(headingText, baseStyle: style)),
            ),
          ),
        );
        continue;
      }
      final RegExpMatch? qm = quoteRe.firstMatch(line);
      if (qm != null) {
        flushParagraph();
        final String qt = qm.group(1)!.trim();
        widgets.add(
          Container(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            decoration: BoxDecoration(
              color: ChatbotColors.surfaceElevated,
              borderRadius: BorderRadius.circular(10),
              border: const Border(
                left: BorderSide(color: ChatbotColors.systemBlue, width: 2.5),
              ),
            ),
            child: Text.rich(
              TextSpan(
                style: ChatbotType.body.copyWith(color: ChatbotColors.secondary, fontStyle: FontStyle.italic),
                children: _parseInline(qt),
              ),
            ),
          ),
        );
        continue;
      }
      final RegExpMatch? bm = bulletRe.firstMatch(line);
      if (bm != null) {
        flushParagraph();
        widgets.add(
          Padding(
            padding: const EdgeInsets.only(left: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(top: 9, right: 10),
                  child: Container(
                    width: 5,
                    height: 5,
                    decoration: const BoxDecoration(
                      color: ChatbotColors.secondary,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
                Expanded(
                  child: Text.rich(
                    TextSpan(style: ChatbotType.body, children: _parseInline(bm.group(1)!.trim())),
                  ),
                ),
              ],
            ),
          ),
        );
        continue;
      }
      final RegExpMatch? nm = numberedRe.firstMatch(line);
      if (nm != null) {
        flushParagraph();
        widgets.add(
          Padding(
            padding: const EdgeInsets.only(left: 2),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                SizedBox(
                  width: 24,
                  child: Text(
                    '${nm.group(1)}.',
                    style: ChatbotType.body.copyWith(
                      color: ChatbotColors.secondary,
                      fontWeight: FontWeight.w600,
                      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                Expanded(
                  child: Text.rich(
                    TextSpan(style: ChatbotType.body, children: _parseInline(nm.group(2)!.trim())),
                  ),
                ),
              ],
            ),
          ),
        );
        continue;
      }
      paraBuf.add(line);
    }
    flushParagraph();
    return widgets;
  }

  List<InlineSpan> _parseInline(String raw, {TextStyle? baseStyle}) {
    final List<InlineSpan> spans = <InlineSpan>[];
    final RegExp tok = RegExp(r'(\*\*[^*]+\*\*|~~[^~]+~~|`[^`]+`|\*[^*\n]+\*)');
    int last = 0;
    for (final RegExpMatch m in tok.allMatches(raw)) {
      if (m.start > last) {
        spans.add(TextSpan(text: raw.substring(last, m.start)));
      }
      final String g = m.group(0)!;
      if (g.startsWith('**') && g.endsWith('**')) {
        spans.add(TextSpan(
          text: g.substring(2, g.length - 2),
          style: (baseStyle ?? const TextStyle()).copyWith(
            fontWeight: FontWeight.w600,
            color: ChatbotColors.label,
          ),
        ));
      } else if (g.startsWith('~~') && g.endsWith('~~')) {
        spans.add(TextSpan(
          text: g.substring(2, g.length - 2),
          style: const TextStyle(
            decoration: TextDecoration.lineThrough,
            color: ChatbotColors.secondary,
          ),
        ));
      } else if (g.startsWith('`') && g.endsWith('`')) {
        spans.add(TextSpan(
          text: ' ${g.substring(1, g.length - 1)} ',
          style: ChatbotType.mono.copyWith(
            fontSize: 14,
            backgroundColor: ChatbotColors.surfaceElevated,
            color: ChatbotColors.thinkingAccent,
          ),
        ));
      } else if (g.startsWith('*') && g.endsWith('*')) {
        spans.add(TextSpan(
          text: g.substring(1, g.length - 1),
          style: const TextStyle(fontStyle: FontStyle.italic),
        ));
      }
      last = m.end;
    }
    if (last < raw.length) spans.add(TextSpan(text: raw.substring(last)));
    return spans;
  }
}

class _MdSegment {
  const _MdSegment({required this.isCode, required this.content, this.language = ''});
  final bool isCode;
  final String content;
  final String language;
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
  Timer? _copiedTimer;

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: ChatbotColors.codeSurface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: ChatbotColors.hairline, width: 0.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 8, 6),
            child: Row(
              children: <Widget>[
                Text(
                  widget.language.isEmpty ? 'código' : widget.language,
                  style: ChatbotType.caption.copyWith(color: ChatbotColors.secondary),
                ),
                const Spacer(),
                SpringPressable(
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: widget.code));
                    setState(() => _copied = true);
                    _copiedTimer?.cancel();
                    _copiedTimer = Timer(const Duration(seconds: 2), () {
                      if (mounted) setState(() => _copied = false);
                    });
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    child: Text(
                      _copied ? 'Copiado' : 'Copiar',
                      style: ChatbotType.caption.copyWith(
                        color: _copied ? ChatbotColors.activeGreen : ChatbotColors.secondary,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 1, color: ChatbotColors.hairline),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.all(12),
            child: Text(widget.code, style: ChatbotType.mono),
          ),
        ],
      ),
    );
  }
}
