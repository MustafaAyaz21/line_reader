import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/localization/app_strings.dart';
import '../controllers/personal_articles_controller.dart';
import '../models/article.dart';

/// Kullanıcının kendi İngilizce metnini yapıştırarak veya bir web makalesi
/// linkini (URL) vererek anında kişisel okuma ekranında açmasını sağlayan pencere.
class AddPersonalArticleDialog extends StatefulWidget {
  const AddPersonalArticleDialog({super.key});

  static Future<Article?> show(BuildContext context) {
    return showDialog<Article>(
      context: context,
      barrierDismissible: true,
      builder: (_) => const AddPersonalArticleDialog(),
    );
  }

  @override
  State<AddPersonalArticleDialog> createState() =>
      _AddPersonalArticleDialogState();
}

class _AddPersonalArticleDialogState extends State<AddPersonalArticleDialog>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  final TextEditingController _titleController = TextEditingController();
  final TextEditingController _contentController = TextEditingController();
  final TextEditingController _urlController = TextEditingController();

  String _selectedLevel = 'B1';
  String? _extractedSourceUrl;
  bool _isExtracting = false;
  bool _isSaving = false;
  String? _errorText;

  static const List<String> _levels = <String>[
    'A1',
    'A2',
    'B1',
    'B2',
    'C1',
    'C2',
  ];

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
  }

  @override
  void dispose() {
    _tabController.dispose();
    _titleController.dispose();
    _contentController.dispose();
    _urlController.dispose();
    super.dispose();
  }

  int get _wordCount {
    final text = _contentController.text.trim();
    if (text.isEmpty) return 0;
    return text.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).length;
  }

  Future<void> _pasteFromClipboard(TextEditingController target) async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text?.trim() ?? '';
      if (text.isEmpty) return;
      setState(() {
        target.text = text;
        _errorText = null;
      });
    } catch (_) {}
  }

  Future<void> _handleExtractUrl() async {
    final rawUrl = _urlController.text.trim();
    if (rawUrl.isEmpty) {
      setState(() => _errorText = 'Lütfen bir makale linki yapıştırın.');
      return;
    }

    setState(() {
      _isExtracting = true;
      _errorText = null;
    });

    final res = await PersonalArticlesController.shared.extractFromUrl(rawUrl);
    if (!mounted) return;

    if (!res.ok || res.content.isEmpty) {
      setState(() {
        _isExtracting = false;
        _errorText = res.error ?? 'Linkten metin çıkarılamadı.';
      });
      return;
    }

    setState(() {
      _isExtracting = false;
      _titleController.text = res.title;
      _contentController.text = res.content;
      _extractedSourceUrl = res.sourceUrl ?? rawUrl;
      _errorText = null;
    });
    _tabController.animateTo(0);
  }

  Future<void> _handleSave() async {
    final content = _contentController.text.trim();
    if (content.length < 20) {
      setState(() {
        _errorText = 'Lütfen en az birkaç cümlelik bir İngilizce metin girin.';
      });
      return;
    }

    setState(() {
      _isSaving = true;
      _errorText = null;
    });

    try {
      final article = await PersonalArticlesController.shared.addArticle(
        title: _titleController.text.trim(),
        content: content,
        level: _selectedLevel,
        sourceUrl: _extractedSourceUrl,
      );
      if (!mounted) return;
      Navigator.of(context).pop(article);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isSaving = false;
        _errorText = 'Kaydedilemedi: $e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 650),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: colorScheme.primaryContainer,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      Icons.note_add_rounded,
                      color: colorScheme.onPrimaryContainer,
                      size: 20,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          s.t('Metin veya Link Ekle', 'Add Text or Link'),
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        Text(
                          s.t(
                            'Telefon ve PC arasında otomatik senkronlanır',
                            'Syncs automatically across phone and PC',
                          ),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Container(
                decoration: BoxDecoration(
                  color: colorScheme.surfaceContainerHighest.withAlpha(140),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: TabBar(
                  controller: _tabController,
                  indicatorSize: TabBarIndicatorSize.tab,
                  dividerColor: Colors.transparent,
                  indicator: BoxDecoration(
                    color: colorScheme.primary,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  labelColor: colorScheme.onPrimary,
                  unselectedLabelColor: colorScheme.onSurfaceVariant,
                  labelStyle: theme.textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                  tabs: <Widget>[
                    Tab(
                      height: 38,
                      text: s.t('Metin Yapıştır', 'Paste Text'),
                    ),
                    Tab(
                      height: 38,
                      text: s.t('Linkten Çek (URL)', 'Import URL'),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              if (_errorText != null) ...<Widget>[
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: colorScheme.errorContainer,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    _errorText!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colorScheme.onErrorContainer,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
              ],
              Flexible(
                child: TabBarView(
                  controller: _tabController,
                  children: <Widget>[
                    // Tab 1: Paste Text
                    SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: <Widget>[
                          TextField(
                            controller: _titleController,
                            textInputAction: TextInputAction.next,
                            decoration: InputDecoration(
                              labelText: s.t(
                                'Başlık (isteğe bağlı)',
                                'Title (optional)',
                              ),
                              hintText: s.t(
                                'Örn: Ders Notu, Makale Başlığı...',
                                'e.g. Lecture Notes, Article Title...',
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                              isDense: true,
                            ),
                          ),
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: <Widget>[
                              Text(
                                s.t('Seviye:', 'Level:'),
                                style: theme.textTheme.labelMedium?.copyWith(
                                  color: colorScheme.onSurfaceVariant,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              ..._levels.map(
                                (lvl) => ChoiceChip(
                                  label: Text(lvl),
                                  selected: _selectedLevel == lvl,
                                  visualDensity: VisualDensity.compact,
                                  onSelected: (_) =>
                                      setState(() => _selectedLevel = lvl),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          TextField(
                            controller: _contentController,
                            onChanged: (_) => setState(() {}),
                            minLines: 7,
                            maxLines: 12,
                            decoration: InputDecoration(
                              labelText: s.t(
                                'İngilizce Metin',
                                'English Text',
                              ),
                              hintText: s.t(
                                'Okumak istediğin İngilizce metni buraya yapıştır...',
                                'Paste the English text you want to read here...',
                              ),
                              alignLabelWithHint: true,
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                          ),
                          const SizedBox(height: 8),
                          Row(
                            children: <Widget>[
                              TextButton.icon(
                                onPressed: () =>
                                    _pasteFromClipboard(_contentController),
                                icon: const Icon(
                                  Icons.content_paste_rounded,
                                  size: 16,
                                ),
                                label: Text(
                                  s.t('Panodan Yapıştır', 'Paste'),
                                ),
                              ),
                              const Spacer(),
                              Text(
                                s.t(
                                  '$_wordCount kelime',
                                  '$_wordCount words',
                                ),
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: colorScheme.onSurfaceVariant,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),

                    // Tab 2: Import from URL
                    SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: <Widget>[
                          Text(
                            s.t(
                              'İngilizce bir haber, blog veya makale linkini yapıştır; metni otomatik ayıklayıp okuma ekranına hazırlayalım.',
                              'Paste any English news, blog, or article URL to extract clean readable paragraphs.',
                            ),
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                              height: 1.45,
                            ),
                          ),
                          const SizedBox(height: 14),
                          TextField(
                            controller: _urlController,
                            keyboardType: TextInputType.url,
                            textInputAction: TextInputAction.go,
                            onSubmitted: (_) =>
                                _isExtracting ? null : _handleExtractUrl(),
                            decoration: InputDecoration(
                              labelText: s.t('Makale Linki (URL)', 'Article URL'),
                              hintText: 'https://www.bbc.com/news/...',
                              prefixIcon: const Icon(Icons.link_rounded),
                              suffixIcon: IconButton(
                                tooltip: s.t('Yapıştır', 'Paste'),
                                onPressed: () =>
                                    _pasteFromClipboard(_urlController),
                                icon: const Icon(
                                  Icons.content_paste_rounded,
                                  size: 18,
                                ),
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                          ),
                          const SizedBox(height: 14),
                          FilledButton.icon(
                            onPressed: _isExtracting ? null : _handleExtractUrl,
                            icon: _isExtracting
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.download_rounded, size: 18),
                            label: Text(
                              _isExtracting
                                  ? s.t(
                                      'Metin Çekiliyor...',
                                      'Extracting Text...',
                                    )
                                  : s.t(
                                      'Sayfadan Metni Çek',
                                      'Extract Article Text',
                                    ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: <Widget>[
                  TextButton(
                    onPressed:
                        _isSaving ? null : () => Navigator.of(context).pop(),
                    child: Text(s.t('İptal', 'Cancel')),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.icon(
                    onPressed: _isSaving ? null : _handleSave,
                    icon: _isSaving
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.menu_book_rounded, size: 18),
                    label: Text(s.t('Kaydet ve Oku', 'Save & Read')),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
