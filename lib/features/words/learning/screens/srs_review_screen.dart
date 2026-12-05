import 'package:flutter/material.dart';

import '../../../../core/localization/app_strings.dart';
import '../../../../core/settings/ipa_accent_controller.dart';
import '../../../../core/theme/app_theme_backdrop.dart';
import '../../../../core/tts/tts_service.dart';
import '../../models/saved_word.dart';
import '../controllers/srs_review_controller.dart';

/// Anki / SM-2 mantığıyla bilimsel Aralıklı Tekrar (SRS) kart ekranı.
class SrsReviewScreen extends StatefulWidget {
  const SrsReviewScreen({
    super.key,
    required this.dueWords,
    required this.ttsService,
  });

  final List<SavedWord> dueWords;
  final TtsService ttsService;

  @override
  State<SrsReviewScreen> createState() => _SrsReviewScreenState();
}

class _SrsReviewScreenState extends State<SrsReviewScreen> {
  late final List<SavedWord> _queue;
  int _index = 0;
  bool _revealed = false;
  int _completedCount = 0;
  int _againCount = 0;

  @override
  void initState() {
    super.initState();
    _queue = List<SavedWord>.from(widget.dueWords);
  }

  Future<void> _rate(SrsRating rating) async {
    if (_index >= _queue.length) return;
    final current = _queue[_index];
    await SrsReviewController.shared.recordAnswer(current.word, rating);

    if (!mounted) return;
    setState(() {
      if (rating == SrsRating.again) {
        _againCount++;
        // "Tekrar" denilen kelimeyi oturumun sonuna tekrar ekle
        if (_queue.length - _index > 1) {
          _queue.add(current);
        }
      } else {
        _completedCount++;
      }
      _index++;
      _revealed = false;
    });
  }

  String _intervalLabel(AppStrings s, String word, SrsRating rating) {
    final days = SrsReviewController.shared.previewNextIntervalDays(word, rating);
    if (days <= 0) return s.t('10 dk', '10 min');
    return s.t('$days gün', '${days}d');
  }

  @override
  Widget build(BuildContext context) {
    final s = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isDone = _index >= _queue.length;
    final totalInitial = widget.dueWords.length;
    final progress = totalInitial == 0
        ? 1.0
        : (_completedCount / totalInitial).clamp(0.0, 1.0);

    return AppThemeBackdrop(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          title: Text(s.t('Akıllı Tekrar (SRS)', 'Smart Review (SRS)')),
          actions: <Widget>[
            if (!isDone)
              Padding(
                padding: const EdgeInsets.only(right: 16),
                child: Center(
                  child: Text(
                    '${(_index + 1).clamp(1, _queue.length)} / ${_queue.length}',
                    style: theme.textTheme.labelLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: colorScheme.primary,
                    ),
                  ),
                ),
              ),
          ],
        ),
        body: Column(
          children: <Widget>[
            LinearProgressIndicator(
              value: progress,
              minHeight: 4,
              backgroundColor: colorScheme.surfaceContainerHighest,
            ),
            Expanded(
              child: isDone
                  ? _buildCompletedView(context, theme, colorScheme, s)
                  : _buildCardView(context, theme, colorScheme, s),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCardView(
    BuildContext context,
    ThemeData theme,
    ColorScheme colorScheme,
    AppStrings s,
  ) {
    final word = _queue[_index];
    final ipa = word.resolveIpa(IpaAccentController.shared.accent);

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 28),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Expanded(
                child: Card(
                  margin: EdgeInsets.zero,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(24),
                    side: BorderSide(
                      color: colorScheme.outlineVariant.withAlpha(90),
                    ),
                  ),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(24),
                    onTap: _revealed
                        ? null
                        : () => setState(() => _revealed = true),
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: <Widget>[
                          Text(
                            word.word,
                            textAlign: TextAlign.center,
                            style: theme.textTheme.headlineMedium?.copyWith(
                              fontWeight: FontWeight.w800,
                              letterSpacing: -0.3,
                            ),
                          ),
                          if (ipa != null) ...<Widget>[
                            const SizedBox(height: 6),
                            Text(
                              '${ipa.ipa} · ${ipa.accent.shortLabel}',
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                          const SizedBox(height: 14),
                          FilledButton.tonalIcon(
                            onPressed: () => widget.ttsService.toggleSpeak(
                              text: word.word,
                              target: TtsSpeakingTarget.word,
                            ),
                            icon: const Icon(Icons.volume_up_rounded, size: 19),
                            label: Text(s.t('Dinle', 'Listen')),
                          ),
                          if (_revealed) ...<Widget>[
                            const Padding(
                              padding: EdgeInsets.symmetric(vertical: 20),
                              child: Divider(height: 1),
                            ),
                            Text(
                              word.inlineMeaningsText,
                              textAlign: TextAlign.center,
                              style: theme.textTheme.titleLarge?.copyWith(
                                color: colorScheme.primary,
                                fontWeight: FontWeight.w700,
                                height: 1.35,
                              ),
                            ),
                            if (word.synonyms.isNotEmpty) ...<Widget>[
                              const SizedBox(height: 14),
                              Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                alignment: WrapAlignment.center,
                                children: word.synonyms
                                    .take(4)
                                    .map(
                                      (syn) => Chip(
                                        label: Text(syn),
                                        visualDensity: VisualDensity.compact,
                                      ),
                                    )
                                    .toList(growable: false),
                              ),
                            ],
                          ] else ...<Widget>[
                            const SizedBox(height: 28),
                            Text(
                              s.t(
                                'Anlamını hatırlamaya çalış, sonra karta dokun',
                                'Try to recall the meaning, then tap the card',
                              ),
                              textAlign: TextAlign.center,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 18),
              if (!_revealed)
                FilledButton(
                  onPressed: () => setState(() => _revealed = true),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 15),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  child: Text(
                    s.t('Anlamı Göster', 'Show Meaning'),
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                )
              else
                Row(
                  children: <Widget>[
                    _buildRatingButton(
                      label: s.t('Tekrar', 'Again'),
                      sub: _intervalLabel(s, word.word, SrsRating.again),
                      color: colorScheme.error,
                      onTap: () => _rate(SrsRating.again),
                    ),
                    const SizedBox(width: 8),
                    _buildRatingButton(
                      label: s.t('Zor', 'Hard'),
                      sub: _intervalLabel(s, word.word, SrsRating.hard),
                      color: Colors.orange.shade700,
                      onTap: () => _rate(SrsRating.hard),
                    ),
                    const SizedBox(width: 8),
                    _buildRatingButton(
                      label: s.t('İyi', 'Good'),
                      sub: _intervalLabel(s, word.word, SrsRating.good),
                      color: colorScheme.primary,
                      onTap: () => _rate(SrsRating.good),
                    ),
                    const SizedBox(width: 8),
                    _buildRatingButton(
                      label: s.t('Kolay', 'Easy'),
                      sub: _intervalLabel(s, word.word, SrsRating.easy),
                      color: Colors.green.shade700,
                      onTap: () => _rate(SrsRating.easy),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildRatingButton({
    required String label,
    required String sub,
    required Color color,
    required VoidCallback onTap,
  }) {
    return Expanded(
      child: FilledButton(
        onPressed: onTap,
        style: FilledButton.styleFrom(
          backgroundColor: color,
          foregroundColor: Colors.white,
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              label,
              style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13),
            ),
            const SizedBox(height: 2),
            Text(
              sub,
              style: const TextStyle(fontSize: 11, color: Colors.white70),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCompletedView(
    BuildContext context,
    ThemeData theme,
    ColorScheme colorScheme,
    AppStrings s,
  ) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                color: colorScheme.primaryContainer,
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.celebration_rounded,
                size: 36,
                color: colorScheme.onPrimaryContainer,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              s.t('Bugünkü Tekrar Tamamlandı!', 'Today\'s Review Complete!'),
              textAlign: TextAlign.center,
              style: theme.textTheme.headlineSmall?.copyWith(
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              s.t(
                '$_completedCount kelime pekiştirildi${_againCount > 0 ? ' • $_againCount zor kelime tekrarlandı' : ''}.',
                '$_completedCount words reinforced${_againCount > 0 ? ' • $_againCount repeated' : ''}.',
              ),
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 22),
            FilledButton.icon(
              onPressed: () => Navigator.of(context).pop(),
              icon: const Icon(Icons.check_rounded),
              label: Text(s.t('Kelimelerime Dön', 'Back to My Words')),
            ),
          ],
        ),
      ),
    );
  }
}
