import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../../../core/config/api_config.dart';
import '../../../core/database/app_database.dart';
import '../../../core/settings/settings_repository.dart';
import '../../../core/sync/cloud_sync_service.dart';
import '../models/article.dart';

/// Kullanıcının kendi eklediği (yapıştırılan veya URL'den çekilen) kişisel
/// okuma metinlerini yerel SQLite/IndexedDB üzerinde saklar ve `CloudSyncService`
/// aracılığıyla telefon ↔ PC arasında otomatik eşitler.
class PersonalArticlesController extends ChangeNotifier {
  PersonalArticlesController({
    SettingsRepository? settingsRepository,
    http.Client? httpClient,
  })  : _settingsRepository =
            settingsRepository ?? SettingsRepository(AppDatabase.instance),
        _httpClient = httpClient ?? http.Client();

  static final PersonalArticlesController shared = PersonalArticlesController();

  static const String _storageKey = 'personal_articles_v1';
  static const String _deletedKey = 'personal_articles_deleted_v1';

  final SettingsRepository _settingsRepository;
  final http.Client _httpClient;

  List<Article> _articles = const <Article>[];
  Map<String, String> _deletedTombstones = <String, String>{};
  bool _hasLoaded = false;

  List<Article> get articles => _articles;
  bool get hasLoaded => _hasLoaded;
  Map<String, String> get deletedTombstones =>
      Map<String, String>.unmodifiable(_deletedTombstones);

  Future<void> load({bool force = false}) async {
    if (_hasLoaded && !force) return;
    _hasLoaded = true;
    try {
      final raw = await _settingsRepository.getString(_storageKey);
      if (raw != null && raw.trim().isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          final parsed = <Article>[];
          for (final item in decoded) {
            if (item is Map) {
              final article = _articleFromMap(Map<String, dynamic>.from(item));
              if (article != null) parsed.add(article);
            }
          }
          parsed.sort((a, b) {
            final da = a.publishedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
            final db = b.publishedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
            return db.compareTo(da);
          });
          _articles = List<Article>.unmodifiable(parsed);
        }
      }

      final rawDel = await _settingsRepository.getString(_deletedKey);
      if (rawDel != null && rawDel.trim().isNotEmpty) {
        final decodedDel = jsonDecode(rawDel);
        if (decodedDel is Map) {
          _deletedTombstones = decodedDel.map(
            (k, v) => MapEntry(k.toString(), v?.toString() ?? ''),
          );
        }
      }
      notifyListeners();
    } catch (e) {
      debugPrint('[PersonalArticlesController] Yukleme hatasi: $e');
    }
  }

  Future<Article> addArticle({
    required String title,
    required String content,
    String level = 'B1',
    String? sourceUrl,
  }) async {
    await load();
    final cleanContent = content.replaceAll('\r\n', '\n').trim();
    var cleanTitle = title.trim();
    if (cleanTitle.isEmpty) {
      final firstLine = cleanContent.split('\n').first.trim();
      cleanTitle = firstLine.length > 64
          ? '${firstLine.substring(0, 61).trim()}...'
          : (firstLine.isEmpty ? 'Kişisel Metin' : firstLine);
    }

    final wordCount =
        cleanContent.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).length;
    final readingMin = (wordCount / 145).round().clamp(1, 90);
    final readingLabel =
        readingMin <= 1 ? '1 - 2 dk' : '$readingMin - ${readingMin + 1} dk';

    final now = DateTime.now().toUtc();
    final id = 'personal-${now.millisecondsSinceEpoch}';
    final summary = _buildSummary(cleanContent);

    final article = Article(
      id: id,
      title: cleanTitle,
      summary: summary,
      content: cleanContent,
      category: 'Personal',
      level: level.trim().toUpperCase(),
      language: 'en',
      author: 'Personal',
      sourceUrl: sourceUrl?.trim().isNotEmpty == true ? sourceUrl!.trim() : null,
      readingTimeMinutes: readingMin,
      readingTimeLabel: readingLabel,
      publishedAt: now,
      updatedAt: now,
    );

    _articles = List<Article>.unmodifiable(<Article>[article, ..._articles]);
    _deletedTombstones.remove(id);
    await _persist();
    notifyListeners();
    CloudSyncService.shared.scheduleSync(delay: const Duration(milliseconds: 500));
    return article;
  }

  Future<void> deleteArticle(String id) async {
    await load();
    final next = _articles.where((a) => a.id != id).toList(growable: false);
    if (next.length == _articles.length) return;
    _articles = List<Article>.unmodifiable(next);
    _deletedTombstones[id] = DateTime.now().toUtc().toIso8601String();
    await _persist();
    notifyListeners();
    CloudSyncService.shared.scheduleSync(delay: const Duration(milliseconds: 500));
  }

  Article? findById(String id) {
    for (final a in _articles) {
      if (a.id == id) return a;
    }
    return null;
  }

  /// Web makalesi / blog URL'sinden temiz başlık ve paragraf metni çeker.
  Future<({bool ok, String title, String content, String? sourceUrl, String? error})>
      extractFromUrl(String rawUrl) async {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) {
      return (
        ok: false,
        title: '',
        content: '',
        sourceUrl: null,
        error: 'Lütfen bir web adresi girin.',
      );
    }

    final endpoints = <String>[
      '${ApiConfig.browserAiTranslateEndpoint}/extract-url',
      '${ApiConfig.browserAiFallbackEndpoint}/extract-url',
    ];

    String lastError = 'Sayfadan metin çekilemedi.';
    for (final ep in endpoints) {
      try {
        final res = await _httpClient
            .post(
              Uri.parse(ep),
              headers: const <String, String>{
                'Content-Type': 'application/json',
                'Accept': 'application/json',
              },
              body: jsonEncode(<String, dynamic>{'url': trimmed}),
            )
            .timeout(const Duration(seconds: 15));

        final decoded = jsonDecode(res.body);
        if (decoded is Map) {
          if (res.statusCode == 200 && decoded['ok'] == true) {
            return (
              ok: true,
              title: (decoded['title'] as String? ?? '').trim(),
              content: (decoded['content'] as String? ?? '').trim(),
              sourceUrl: decoded['source_url'] as String?,
              error: null,
            );
          }
          final msg = decoded['message']?.toString();
          if (msg != null && msg.trim().isNotEmpty) {
            lastError = msg.trim();
          }
        }
      } catch (e) {
        lastError = 'Bağlantı hatası: $e';
      }
    }

    return (
      ok: false,
      title: '',
      content: '',
      sourceUrl: null,
      error: lastError,
    );
  }

  List<Map<String, dynamic>> toSyncJson() {
    return _articles.map(_articleToMap).toList(growable: false);
  }

  Future<void> mergeFromRemote({
    required dynamic remoteArticlesRaw,
    required dynamic remoteDeletedRaw,
  }) async {
    await load();
    var changed = false;

    if (remoteDeletedRaw is Map) {
      for (final entry in remoteDeletedRaw.entries) {
        final id = entry.key.toString();
        final iso = entry.value?.toString() ?? '';
        if (id.isEmpty || iso.isEmpty) continue;
        final existing = _deletedTombstones[id];
        if (existing == null || iso.compareTo(existing) > 0) {
          _deletedTombstones[id] = iso;
          changed = true;
        }
      }
    }

    final byId = <String, Article>{
      for (final a in _articles) a.id: a,
    };

    // Silinmiş kişisel metinleri temizle
    for (final delEntry in _deletedTombstones.entries) {
      final existing = byId[delEntry.key];
      if (existing != null) {
        final delAt = DateTime.tryParse(delEntry.value);
        final updatedAt = existing.updatedAt ?? existing.publishedAt;
        if (delAt != null && (updatedAt == null || !updatedAt.toUtc().isAfter(delAt))) {
          byId.remove(delEntry.key);
          changed = true;
        }
      }
    }

    if (remoteArticlesRaw is List) {
      for (final item in remoteArticlesRaw) {
        if (item is! Map) continue;
        final parsed = _articleFromMap(Map<String, dynamic>.from(item));
        if (parsed == null) continue;
        final delIso = _deletedTombstones[parsed.id];
        if (delIso != null) {
          final delAt = DateTime.tryParse(delIso);
          final updatedAt = parsed.updatedAt ?? parsed.publishedAt;
          if (delAt != null && (updatedAt == null || !updatedAt.toUtc().isAfter(delAt))) {
            continue;
          }
        }
        final existing = byId[parsed.id];
        if (existing == null) {
          byId[parsed.id] = parsed;
          changed = true;
        }
      }
    }

    if (changed) {
      final merged = byId.values.toList(growable: false)
        ..sort((a, b) {
          final da = a.publishedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          final db = b.publishedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          return db.compareTo(da);
        });
      _articles = List<Article>.unmodifiable(merged);
      await _persist();
      notifyListeners();
    }
  }

  Future<void> _persist() async {
    try {
      await _settingsRepository.saveString(
        _storageKey,
        jsonEncode(_articles.map(_articleToMap).toList(growable: false)),
      );
      await _settingsRepository.saveString(
        _deletedKey,
        jsonEncode(_deletedTombstones),
      );
    } catch (e) {
      debugPrint('[PersonalArticlesController] Kayit hatasi: $e');
    }
  }

  static String _buildSummary(String content) {
    final flat = content.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (flat.length <= 165) return flat;
    return '${flat.substring(0, 162).trim()}...';
  }

  static Map<String, dynamic> _articleToMap(Article a) => <String, dynamic>{
        'id': a.id,
        'title': a.title,
        'summary': a.summary,
        'content': a.content,
        'level': a.level,
        'source_url': a.sourceUrl,
        'reading_time_minutes': a.readingTimeMinutes,
        'reading_time_label': a.readingTimeLabel,
        'published_at': (a.publishedAt ?? DateTime.now().toUtc()).toUtc().toIso8601String(),
      };

  static Article? _articleFromMap(Map<String, dynamic> map) {
    final id = (map['id'] as String? ?? '').trim();
    final title = (map['title'] as String? ?? '').trim();
    final content = (map['content'] as String? ?? '').trim();
    if (id.isEmpty || content.isEmpty) return null;
    final publishedAt = DateTime.tryParse(map['published_at'] as String? ?? '') ??
        DateTime.now().toUtc();
    final readingMin = (map['reading_time_minutes'] as num?)?.round() ?? 2;
    final readingLabel = (map['reading_time_label'] as String? ?? '').trim();
    return Article(
      id: id,
      title: title.isEmpty ? 'Kişisel Metin' : title,
      summary: (map['summary'] as String? ?? '').trim().isNotEmpty
          ? (map['summary'] as String).trim()
          : _buildSummary(content),
      content: content,
      category: 'Personal',
      level: (map['level'] as String? ?? 'B1').trim().toUpperCase(),
      language: 'en',
      author: 'Personal',
      sourceUrl: map['source_url'] as String?,
      readingTimeMinutes: readingMin,
      readingTimeLabel:
          readingLabel.isNotEmpty ? readingLabel : '$readingMin - ${readingMin + 1} dk',
      publishedAt: publishedAt,
      updatedAt: publishedAt,
    );
  }
}
