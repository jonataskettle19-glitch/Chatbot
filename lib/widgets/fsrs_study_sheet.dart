import 'dart:async';

import 'package:flutter/cupertino.dart' show CupertinoActivityIndicator;
import 'package:flutter/material.dart';

import '../models/chat_models.dart';
import '../services/chatbot_api.dart';
import '../theme/chatbot_motion.dart';
import '../theme/chatbot_tokens.dart';
import 'spring_pressable.dart';

/// Painel Apple HIG do motor científico **FSRS-7 (34 params) + BKT/Graph-KT + DAG de Pré-Requisitos**.
/// Executa 100% em CPU no servidor (custo zero de GPU) com intercalação estrita `KC_i ≠ KC_anterior`.
class FsrsStudySheet extends StatefulWidget {
  const FsrsStudySheet({
    super.key,
    required this.serverUrl,
    required this.initialTrack,
    required this.onTrackChanged,
    required this.onStudyKc,
    required this.onOpenLiveCamera,
  });

  final String serverUrl;
  final StudyTrack initialTrack;
  final ValueChanged<StudyTrack> onTrackChanged;
  final ValueChanged<FsrsKcItem> onStudyKc;
  final ValueChanged<FsrsKcItem?> onOpenLiveCamera;

  @override
  State<FsrsStudySheet> createState() => _FsrsStudySheetState();
}

class _FsrsStudySheetState extends State<FsrsStudySheet> {
  late StudyTrack _track;
  FsrsDashboardData? _data;
  bool _loading = true;
  String? _error;
  String? _lastKcId;
  String? _submittingKcId;
  String? _toastText;

  @override
  void initState() {
    super.initState();
    _track = widget.initialTrack == StudyTrack.general ? StudyTrack.enem : widget.initialTrack;
    unawaited(_load());
  }

  Future<void> _load() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final FsrsDashboardData? dash = await ChatbotApiClient.fetchFsrsDashboard(
        widget.serverUrl,
        track: _track == StudyTrack.concurso ? 'concurso' : 'enem',
        lastKcId: _lastKcId,
      );
      if (!mounted) return;
      if (dash == null) {
        setState(() {
          _loading = false;
          _error = 'Configure o servidor na nuvem para sincronizar seu grafo FSRS-7.';
        });
        return;
      }
      setState(() {
        _data = dash;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = ChatbotApiClient.explainError(e, serverUrl: widget.serverUrl);
      });
    }
  }

  Future<void> _submitRating(FsrsKcItem item, int rating) async {
    if (_submittingKcId != null) return;
    setState(() {
      _submittingKcId = item.kcId;
      _toastText = null;
    });
    final ({bool ok, String intervalDisplay, String? weakPrereqTitle, String message}) res =
        await ChatbotApiClient.submitFsrsReview(
      widget.serverUrl,
      kcId: item.kcId,
      rating: rating,
      source: 'sheet',
    );
    if (!mounted) return;
    _lastKcId = item.kcId;
    setState(() {
      _submittingKcId = null;
      _toastText = res.ok
          ? (res.weakPrereqTitle != null
              ? 'Próxima: ${res.intervalDisplay} · Base fraca: ${res.weakPrereqTitle}'
              : 'Agendado pelo FSRS-7 para ${res.intervalDisplay}')
          : res.message;
    });
    if (res.ok) {
      await _load();
    }
  }

  void _selectTrack(StudyTrack next) {
    widget.onTrackChanged(next);
    if (next == StudyTrack.general) {
      Navigator.of(context).pop();
      return;
    }
    if (_track == next) return;
    setState(() {
      _track = next;
      _lastKcId = null;
      _toastText = null;
    });
    unawaited(_load());
  }

  @override
  Widget build(BuildContext context) {
    final bool reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    final double sheetHeight = MediaQuery.sizeOf(context).height * 0.86;

    return Container(
      height: sheetHeight,
      decoration: const ShapeDecoration(
        color: ChatbotColors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
          side: BorderSide(color: ChatbotColors.specular, width: 0.6),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          children: <Widget>[
            const HigSheetGrabber(),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 2, 12, 10),
              child: Row(
                children: <Widget>[
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text('Tutor FSRS-7', style: ChatbotType.display),
                        SizedBox(height: 2),
                        Text(
                          'Memória espaçada (34 params) · BKT / Graph-KT · Intercalação',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: ChatbotType.caption,
                        ),
                      ],
                    ),
                  ),
                  SpringPressable(
                    onTap: () => Navigator.of(context).pop(),
                    semanticLabel: 'Fechar painel FSRS-7',
                    child: Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        color: ChatbotColors.surfaceElevated,
                        shape: BoxShape.circle,
                        border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                      ),
                      child: const Icon(Icons.close_rounded, size: 18, color: ChatbotColors.label),
                    ),
                  ),
                ],
              ),
            ),

            // Seletor segmentado iOS: ENEM | Concurso | Livre
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 18),
              child: Container(
                padding: const EdgeInsets.all(3),
                decoration: BoxDecoration(
                  color: ChatbotColors.surfaceElevated,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                ),
                child: Row(
                  children: <Widget>[
                    _TrackTab(
                      label: 'ENEM',
                      selected: _track == StudyTrack.enem,
                      onTap: () => _selectTrack(StudyTrack.enem),
                    ),
                    const SizedBox(width: 4),
                    _TrackTab(
                      label: 'Concurso',
                      selected: _track == StudyTrack.concurso,
                      onTap: () => _selectTrack(StudyTrack.concurso),
                    ),
                    const SizedBox(width: 4),
                    _TrackTab(
                      label: 'Livre',
                      selected: widget.initialTrack == StudyTrack.general && _data == null && false,
                      onTap: () => _selectTrack(StudyTrack.general),
                    ),
                  ],
                ),
              ),
            ),

            if (_toastText != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 10, 18, 0),
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: ShapeDecoration(
                    color: ChatbotColors.activeGreen.withAlpha(24),
                    shape: higSquircle(
                      12,
                      side: BorderSide(color: ChatbotColors.activeGreen.withAlpha(90), width: 0.5),
                    ),
                  ),
                  child: Text(
                    _toastText!,
                    style: ChatbotType.caption.copyWith(
                      color: ChatbotColors.activeGreen,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),

            const SizedBox(height: 12),
            Expanded(
              child: _loading
                  ? Center(
                      child: CupertinoActivityIndicator(
                        radius: 12,
                        color: ChatbotColors.secondary,
                        animating: !reduceMotion,
                      ),
                    )
                  : _error != null
                      ? _buildErrorState()
                      : _buildContent(_data!),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildErrorState() {
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: <Widget>[
          const Icon(Icons.hub_outlined, size: 42, color: ChatbotColors.tertiary),
          const SizedBox(height: 12),
          Text(
            _error ?? 'Não foi possível carregar o FSRS-7.',
            textAlign: TextAlign.center,
            style: ChatbotType.footnote,
          ),
          const SizedBox(height: 16),
          SpringPressable(
            onTap: _load,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
              decoration: BoxDecoration(
                color: ChatbotColors.pillWhite,
                borderRadius: BorderRadius.circular(20),
              ),
              child: Text(
                'Tentar novamente',
                style: ChatbotType.subhead.copyWith(
                  color: ChatbotColors.pillInk,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildContent(FsrsDashboardData dash) {
    final Map<String, List<FsrsKcItem>> byArea = <String, List<FsrsKcItem>>{};
    for (final FsrsKcItem it in dash.items) {
      byArea.putIfAbsent(it.area, () => <FsrsKcItem>[]).add(it);
    }

    return ListView(
      physics: ChatbotMotion.scrollPhysics,
      padding: const EdgeInsets.fromLTRB(18, 0, 18, 22),
      children: <Widget>[
        // Métricas compactas
        Row(
          children: <Widget>[
            Expanded(
              child: _KpiTile(
                label: 'Domínio P(L)',
                value: '${(dash.avgMastery * 100).round()}%',
                accent: ChatbotColors.thinkingAccent,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _KpiTile(
                label: 'Dominados',
                value: '${dash.masteredKcs}/${dash.totalKcs}',
                accent: ChatbotColors.activeGreen,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _KpiTile(
                label: 'Vencidos',
                value: '${dash.dueReviews}',
                accent: dash.dueReviews > 0 ? ChatbotColors.warningAmber : ChatbotColors.secondary,
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),

        if (dash.nextKc != null) ...<Widget>[
          _NextKcHeroCard(
            kc: dash.nextKc!,
            busy: _submittingKcId == dash.nextKc!.kcId,
            onStudy: () {
              widget.onTrackChanged(_track);
              Navigator.of(context).pop();
              widget.onStudyKc(dash.nextKc!);
            },
            onCamera: () {
              widget.onTrackChanged(_track);
              Navigator.of(context).pop();
              widget.onOpenLiveCamera(dash.nextKc);
            },
            onRate: (int r) => unawaited(_submitRating(dash.nextKc!, r)),
          ),
          const SizedBox(height: 18),
        ],

        const Text('GRAFO DE PRÉ-REQUISITOS (DAG)', style: ChatbotType.sectionHeader),
        const SizedBox(height: 8),
        for (final MapEntry<String, List<FsrsKcItem>> group in byArea.entries) ...<Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 6),
            child: Text(
              group.key,
              style: ChatbotType.subhead.copyWith(
                color: ChatbotColors.secondary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          for (final FsrsKcItem kc in group.value)
            _KcDagTile(
              kc: kc,
              busy: _submittingKcId == kc.kcId,
              onStudy: kc.unlocked
                  ? () {
                      widget.onTrackChanged(_track);
                      Navigator.of(context).pop();
                      widget.onStudyKc(kc);
                    }
                  : null,
              onRate: kc.unlocked ? (int r) => unawaited(_submitRating(kc, r)) : null,
            ),
        ],
      ],
    );
  }
}

class _TrackTab extends StatelessWidget {
  const _TrackTab({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: SpringPressable(
        onTap: onTap,
        expandWidth: true,
        pressedScale: 0.97,
        child: AnimatedContainer(
          width: double.infinity,
          duration: ChatbotMotion.layoutDuration,
          curve: ChatbotMotion.smooth,
          constraints: const BoxConstraints(minHeight: 38),
          decoration: BoxDecoration(
            color: selected ? ChatbotColors.pillWhite : Colors.transparent,
            borderRadius: BorderRadius.circular(11),
          ),
          alignment: Alignment.center,
          child: Text(
            label,
            style: ChatbotType.caption.copyWith(
              color: selected ? ChatbotColors.pillInk : ChatbotColors.secondary,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }
}

class _KpiTile extends StatelessWidget {
  const _KpiTile({required this.label, required this.value, required this.accent});

  final String label;
  final String value;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: ShapeDecoration(
        color: ChatbotColors.surfaceElevated,
        shape: higSquircle(16, side: const BorderSide(color: ChatbotColors.hairline, width: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            value,
            style: ChatbotType.title.copyWith(
              color: accent,
              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
            ),
          ),
          const SizedBox(height: 2),
          Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: ChatbotType.caption),
        ],
      ),
    );
  }
}

class _NextKcHeroCard extends StatelessWidget {
  const _NextKcHeroCard({
    required this.kc,
    required this.busy,
    required this.onStudy,
    required this.onCamera,
    required this.onRate,
  });

  final FsrsKcItem kc;
  final bool busy;
  final VoidCallback onStudy;
  final VoidCallback onCamera;
  final ValueChanged<int> onRate;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(15),
      decoration: ShapeDecoration(
        color: ChatbotColors.surfaceElevated,
        shape: higSquircle(
          20,
          side: BorderSide(color: ChatbotColors.systemBlue.withAlpha(110), width: 0.7),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              const Icon(Icons.auto_awesome_rounded, size: 15, color: ChatbotColors.thinkingAccent),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  kc.recommendationReason.isNotEmpty
                      ? kc.recommendationReason.toUpperCase()
                      : 'PRÓXIMO TÓPICO (INTERCALAÇÃO ESTRITA)',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ChatbotType.sectionHeader.copyWith(color: ChatbotColors.thinkingAccent),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(kc.title, style: ChatbotType.title),
          if (kc.description.isNotEmpty) ...<Widget>[
            const SizedBox(height: 3),
            Text(kc.description, style: ChatbotType.footnote),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 10,
            runSpacing: 4,
            children: <Widget>[
              Text(
                'P(L): ${(kc.masteryProb * 100).round()}%',
                style: ChatbotType.caption.copyWith(color: ChatbotColors.label),
              ),
              Text(
                'R(t): ${kc.reps > 0 ? '${(kc.retrievability * 100).round()}%' : 'novo'}',
                style: ChatbotType.caption,
              ),
              if (kc.reps > 0)
                Text(
                  'Sₗ=${kc.stability.toStringAsFixed(1)}d · Sₛ=${kc.stabilityFast.toStringAsFixed(1)}d',
                  style: ChatbotType.caption,
                ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              Expanded(
                child: SpringPressable(
                  onTap: onStudy,
                  expandWidth: true,
                  hapticStyle: HigHaptic.light,
                  child: Container(
                    width: double.infinity,
                    height: 44,
                    decoration: BoxDecoration(
                      color: ChatbotColors.pillWhite,
                      borderRadius: BorderRadius.circular(22),
                    ),
                    alignment: Alignment.center,
                    child: Text(
                      'Tutor Feynman',
                      style: ChatbotType.subhead.copyWith(
                        color: ChatbotColors.pillInk,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SpringPressable(
                onTap: onCamera,
                hapticStyle: HigHaptic.light,
                semanticLabel: 'Abrir câmera ao vivo',
                child: Container(
                  height: 44,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  decoration: BoxDecoration(
                    color: ChatbotColors.surfaceTertiary,
                    borderRadius: BorderRadius.circular(22),
                    border: Border.all(color: ChatbotColors.hairline, width: 0.5),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Icon(Icons.videocam_outlined, size: 18, color: ChatbotColors.label),
                      SizedBox(width: 6),
                      Text('Caderno', style: ChatbotType.subhead),
                    ],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          FsrsRatingBar(previews: kc.previews, busy: busy, onRate: onRate),
        ],
      ),
    );
  }
}

class _KcDagTile extends StatelessWidget {
  const _KcDagTile({
    required this.kc,
    required this.busy,
    this.onStudy,
    this.onRate,
  });

  final FsrsKcItem kc;
  final bool busy;
  final VoidCallback? onStudy;
  final ValueChanged<int>? onRate;

  @override
  Widget build(BuildContext context) {
    final bool mastered = kc.masteryProb >= 0.80;
    final Color barColor = !kc.unlocked
        ? ChatbotColors.tertiary
        : (mastered ? ChatbotColors.activeGreen : ChatbotColors.systemBlue);

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(13, 11, 10, 11),
      decoration: ShapeDecoration(
        color: kc.unlocked ? ChatbotColors.surfaceElevated : ChatbotColors.surfaceElevated.withAlpha(130),
        shape: higSquircle(15, side: const BorderSide(color: ChatbotColors.hairline, width: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                !kc.unlocked
                    ? Icons.lock_outline_rounded
                    : (mastered ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded),
                size: 17,
                color: barColor,
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  kc.title,
                  style: ChatbotType.subhead.copyWith(
                    color: kc.unlocked ? ChatbotColors.label : ChatbotColors.secondary,
                  ),
                ),
              ),
              Text(
                '${(kc.masteryProb * 100).round()}%',
                style: ChatbotType.caption.copyWith(
                  color: barColor,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                ),
              ),
              if (onStudy != null) ...<Widget>[
                const SizedBox(width: 4),
                SpringPressable(
                  onTap: onStudy,
                  semanticLabel: 'Estudar ${kc.title}',
                  child: const Icon(Icons.chevron_right_rounded, size: 20, color: ChatbotColors.secondary),
                ),
              ],
            ],
          ),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: kc.masteryProb.clamp(0.0, 1.0),
              minHeight: 3.5,
              backgroundColor: ChatbotColors.surfaceTertiary,
              valueColor: AlwaysStoppedAnimation<Color>(barColor),
            ),
          ),
          if (!kc.unlocked && kc.blockingPrerequisites.isNotEmpty) ...<Widget>[
            const SizedBox(height: 5),
            Text(
              'Bloqueado · domine antes: ${kc.blockingPrerequisites.length} pré-requisito(s) (<80%)',
              style: ChatbotType.caption.copyWith(color: ChatbotColors.tertiary, fontSize: 11),
            ),
          ],
        ],
      ),
    );
  }
}

/// Barra reutilizável de 4 botões FSRS-7 (`1=Errei`, `2=Difícil`, `3=Bom`, `4=Fácil`) com >= 44pt.
class FsrsRatingBar extends StatelessWidget {
  const FsrsRatingBar({
    super.key,
    required this.onRate,
    this.previews = const <int, FsrsIntervalPreview>{},
    this.busy = false,
    this.selectedRating,
  });

  final ValueChanged<int> onRate;
  final Map<int, FsrsIntervalPreview> previews;
  final bool busy;
  final int? selectedRating;

  @override
  Widget build(BuildContext context) {
    const List<(int, String, Color)> specs = <(int, String, Color)>[
      (1, 'Errei', ChatbotColors.danger),
      (2, 'Difícil', ChatbotColors.warningAmber),
      (3, 'Bom', ChatbotColors.systemBlue),
      (4, 'Fácil', ChatbotColors.activeGreen),
    ];

    return Row(
      children: <Widget>[
        for (int i = 0; i < specs.length; i++) ...<Widget>[
          if (i > 0) const SizedBox(width: 6),
          Expanded(
            child: SpringPressable(
              onTap: busy ? null : () => onRate(specs[i].$1),
              enabled: !busy,
              expandWidth: true,
              pressedScale: 0.96,
              hapticStyle: HigHaptic.selection,
              child: Container(
                width: double.infinity,
                constraints: const BoxConstraints(minHeight: 40),
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                decoration: BoxDecoration(
                  color: selectedRating == specs[i].$1
                      ? specs[i].$3.withAlpha(54)
                      : specs[i].$3.withAlpha(20),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: specs[i].$3.withAlpha(selectedRating == specs[i].$1 ? 210 : 80),
                    width: 0.6,
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      specs[i].$2,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: ChatbotType.caption.copyWith(
                        color: specs[i].$3,
                        fontWeight: FontWeight.w600,
                        fontSize: 11.5,
                      ),
                    ),
                    if (previews[specs[i].$1]?.display.isNotEmpty == true)
                      Text(
                        previews[specs[i].$1]!.display,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ChatbotType.caption.copyWith(
                          color: ChatbotColors.secondary,
                          fontSize: 10.5,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}
