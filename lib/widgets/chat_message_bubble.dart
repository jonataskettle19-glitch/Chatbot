import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/chat_models.dart';
import '../theme/chatbot_tokens.dart';

class ChatMessageBubble extends StatefulWidget {
  const ChatMessageBubble({
    super.key,
    required this.message,
    this.isSpeakingThis = false,
    this.onSpeakTap,
  });

  final ChatMessage message;
  final bool isSpeakingThis;
  final VoidCallback? onSpeakTap;

  @override
  State<ChatMessageBubble> createState() => _ChatMessageBubbleState();
}

class _ChatMessageBubbleState extends State<ChatMessageBubble> {
  bool _thoughtExpanded = false;
  bool _copied = false;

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
          margin: const EdgeInsets.only(bottom: 16),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            color: ChatbotColors.userBubble,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: ChatbotColors.hairline, width: 0.7),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (m.imageBytes != null) ...<Widget>[
                ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: Image.memory(m.imageBytes!, height: 150, fit: BoxFit.cover),
                ),
                const SizedBox(height: 8),
              ],
              if (m.fileName != null && m.fileName!.isNotEmpty) ...<Widget>[
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: ChatbotColors.surface,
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
              if (m.text.isNotEmpty) Text(m.text, style: ChatbotType.body.copyWith(color: ChatbotColors.label)),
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

    return Padding(
      padding: const EdgeInsets.only(bottom: 22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (hasThinking) ...<Widget>[
            GestureDetector(
              onTap: () => setState(() => _thoughtExpanded = !_thoughtExpanded),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: ChatbotColors.surfaceElevated,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: ChatbotColors.hairline, width: 0.7),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(
                          Icons.psychology_alt_outlined,
                          size: 16,
                          color: stillThinking ? ChatbotColors.thinkingAccent : ChatbotColors.secondary,
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            stillThinking
                                ? 'Pensando em tempo real...'
                                : 'Cadeia de pensamento${m.thinkingMs > 0 ? ' • ${(m.thinkingMs / 1000).toStringAsFixed(1)}s' : ''}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: ChatbotType.caption.copyWith(
                              color: stillThinking ? ChatbotColors.thinkingAccent : ChatbotColors.secondary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Icon(
                          _thoughtExpanded ? Icons.keyboard_arrow_up_rounded : Icons.keyboard_arrow_down_rounded,
                          size: 16,
                          color: ChatbotColors.secondary,
                        ),
                      ],
                    ),
                    if (_thoughtExpanded || stillThinking) ...<Widget>[
                      const SizedBox(height: 8),
                      Text(
                        m.thinking.trim(),
                        style: ChatbotType.caption.copyWith(color: ChatbotColors.secondary, height: 1.45),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 10),
          ],
          if (m.text.isNotEmpty)
            SelectableText(m.text, style: ChatbotType.body)
          else if (m.isStreaming && !stillThinking)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Container(
                  width: 8,
                  height: 8,
                  decoration: const BoxDecoration(color: ChatbotColors.pillWhite, shape: BoxShape.circle),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    m.statusText.isNotEmpty
                        ? m.statusText
                        : 'Gerando com Gemma 4 31B Heretic...',
                    style: ChatbotType.caption,
                  ),
                ),
              ],
            ),
          if (!m.isStreaming && m.text.isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                _SmallActionChip(
                  icon: _copied ? Icons.check_rounded : Icons.copy_rounded,
                  label: _copied ? 'Copiado' : 'Copiar',
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: m.text));
                    setState(() => _copied = true);
                    Future<void>.delayed(const Duration(seconds: 2), () {
                      if (mounted) setState(() => _copied = false);
                    });
                  },
                ),
                if (widget.onSpeakTap != null)
                  _SmallActionChip(
                    icon: widget.isSpeakingThis ? Icons.stop_circle_outlined : Icons.volume_up_rounded,
                    label: widget.isSpeakingThis ? 'Parar' : 'Ouvir',
                    onTap: widget.onSpeakTap!,
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _SmallActionChip extends StatelessWidget {
  const _SmallActionChip({required this.icon, required this.label, required this.onTap});

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        constraints: const BoxConstraints(minHeight: 34),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: ChatbotColors.surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: ChatbotColors.hairline, width: 0.6),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, size: 14, color: ChatbotColors.secondary),
            const SizedBox(width: 5),
            Text(label, style: ChatbotType.caption),
          ],
        ),
      ),
    );
  }
}
