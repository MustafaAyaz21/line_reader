import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../../../../core/config/api_config.dart';
import '../../../../core/database/app_database.dart';
import '../../../../core/settings/settings_repository.dart';
import '../../../../core/sync/cloud_sync_service.dart';
import '../../models/saved_word.dart';

enum SrsRating {
  again, // Bugün / 1 gün
  hard,  // 2 gün
  good,  // 4-7-14-30 gün
  easy,  // Hızlı ilerleme
}

class SrsWordState {
  const SrsWordState({
    required this.box,
    required this.nextReviewAt,
    required this.reviews,
    required this.lapses,
    required this.updatedAt,
  });

  final int box;
  final DateTime nextReviewAt;
  final int reviews;
  final int lapses;
  final DateTime updatedAt;

  bool isDue(DateTime now) => !nextReviewAt.isAfter(now);

  Map<String, dynamic> toJson() => <String, dynamic>{
        'b': box,
        'n': nextReviewAt.toUtc().toIso8601String(),
        'r': reviews,
        'l': lapses,
        'u': updatedAt.toUtc().toIso8601String(),
      };

  static SrsWordState? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final box = (raw['b'] as num?)?.round() ?? 0;
    final nextAt = DateTime.tryParse(raw['n']?.toString() ?? '');
    final updatedAt = DateTime.tryParse(raw['u']?.toString() ?? '') ??
        DateTime.now().toUtc();
    if (nextAt == null) return null;
    return SrsWordState(
      box: box.clamp(0, 6),
      nextReviewAt: nextAt.toUtc(),
      reviews: (raw['r'] as num?)?.round() ?? 0,
      lapses: (raw['l'] as num?)?.round() ?? 0,
      updatedAt: updatedAt.toUtc(),
    );
  }
}

/// Anki / SM-2 mantığıyla bilimsel Aralıklı Tekrar (Spaced Repetition) denetleyicisi.
/// Yerel veritabanında saklanır ve telefon ↔ PC arasında `CloudSyncService` ile eşitlenir.
class SrsReviewController extends ChangeNotifier {
  SrsReviewController({
    SettingsRepository? settingsRepository,
    http.Client? httpClient,
  })  : _settingsRepository =
            settingsRepository ?? SettingsRepository(AppDatabase.instance),
        _httpClient = httpClient ?? http.Client();

  static final SrsReviewController shared = SrsReviewController();

  static const String _storageKey = 'srs_word_states_v1';
  static const List<int> _boxIntervalDays = <int>[1, 2, 4, 7, 14, 30, 60];

  final SettingsRepository _settingsRepository;
  final http.Client _httpClient;

  Map<String, SrsWordState> _states = <String, SrsWordState>{};
  bool _hasLoaded = false;

  bool get hasLoaded => _hasLoaded;

  static String _norm(String word) => word.trim().toLowerCase();

  Future<void> load({bool force = false}) async {
    if (_hasLoaded && !force) return;
    _hasLoaded = true;
    try {
      final raw = await _settingsRepository.getString(_storageKey);
      if (raw != null && raw.trim().isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final parsed = <String, SrsWordState>{};
          for (final entry in decoded.entries) {
            final st = SrsWordState.fromJson(entry.value);
            if (st != null) {
              parsed[_norm(entry.key.toString())] = st;
            }
          }
          _states = parsed;
        }
      }
      notifyListeners();
    } catch (e) {
      debugPrint('[SrsReviewController] Yukleme hatasi: $e');
    }
  }

  SrsWordState? stateFor(String word) => _states[_norm(word)];

  /// Bugün tekrar zamanı gelmiş (veya hiç tekrar edilmemiş) kelimeleri öncelik sırasıyla döner.
  List<SavedWord> dueWords(List<SavedWord> allWords) {
    final now = DateTime.now().toUtc();
    final seen = <String>{};
    final due = <SavedWord>[];

    for (final w in allWords) {
      final key = _norm(w.word);
      if (key.isEmpty || !seen.add(key)) continue;
      final st = _states[key];
      if (st == null || st.isDue(now)) {
        due.add(w);
      }
    }

    due.sort((a, b) {
      final sa = _states[_norm(a.word)];
      final sb = _states[_norm(b.word)];
      // En çok hata yapılan / en düşük kutu önce gelsin
      final la = sa?.lapses ?? 0;
      final lb = sb?.lapses ?? 0;
      if (la != lb) return lb.compareTo(la);
      final ba = sa?.box ?? 0;
      final bb = sb?.box ?? 0;
      if (ba != bb) return ba.compareTo(bb);
      return b.createdAt.compareTo(a.createdAt);
    });

    return due;
  }

  /// "Kelimelerimle Hikâye Yaz" için en zayıf / en yeni 10-12 kelimeyi seçer.
  List<SavedWord> pickWordsForStory(List<SavedWord> allWords, {int limit = 12}) {
    final seen = <String>{};
    final unique = <SavedWord>[];
    for (final w in allWords) {
      final key = _norm(w.word);
      if (key.isEmpty || !seen.add(key)) continue;
      unique.add(w);
    }

    unique.sort((a, b) {
      final sa = _states[_norm(a.word)];
      final sb = _states[_norm(b.word)];
      final scoreA = (sa?.lapses ?? 0) * 10 - (sa?.box ?? 0) * 3;
      final scoreB = (sb?.lapses ?? 0) * 10 - (sb?.box ?? 0) * 3;
      if (scoreA != scoreB) return scoreB.compareTo(scoreA);
      return b.createdAt.compareTo(a.createdAt);
    });

    return unique.take(limit).toList(growable: false);
  }

  int previewNextIntervalDays(String word, SrsRating rating) {
    final curBox = _states[_norm(word)]?.box ?? 0;
    final nextBox = _computeNextBox(curBox, rating);
    if (rating == SrsRating.again) return 0;
    return _boxIntervalDays[nextBox.clamp(0, _boxIntervalDays.length - 1)];
  }

  int _computeNextBox(int curBox, SrsRating rating) {
    switch (rating) {
      case SrsRating.again:
        return 0;
      case SrsRating.hard:
        return curBox <= 0 ? 0 : curBox;
      case SrsRating.good:
        return (curBox + 1).clamp(0, _boxIntervalDays.length - 1);
      case SrsRating.easy:
        return (curBox + 2).clamp(0, _boxIntervalDays.length - 1);
    }
  }

  Future<void> recordAnswer(String word, SrsRating rating) async {
    await load();
    final key = _norm(word);
    if (key.isEmpty) return;

    final now = DateTime.now().toUtc();
    final prev = _states[key];
    final nextBox = _computeNextBox(prev?.box ?? 0, rating);
    final days = rating == SrsRating.again
        ? 0
        : _boxIntervalDays[nextBox.clamp(0, _boxIntervalDays.length - 1)];
    final nextAt = rating == SrsRating.again
        ? now.add(const Duration(minutes: 10))
        : now.add(Duration(days: days));

    _states[key] = SrsWordState(
      box: nextBox,
      nextReviewAt: nextAt,
      reviews: (prev?.reviews ?? 0) + 1,
      lapses: (prev?.lapses ?? 0) + (rating == SrsRating.again ? 1 : 0),
      updatedAt: now,
    );

    await _persist();
    notifyListeners();
    CloudSyncService.shared.scheduleSync(delay: const Duration(milliseconds: 600));
  }

  /// Seçilen kelimeleri kullanarak Cloudflare Workers AI ile kişisel mini hikâye üretir.
  Future<({bool ok, String title, String content, String level, String? error})>
      generatePersonalStory({
    required List<String> words,
    String level = 'B1',
  }) async {
    final endpoints = <String>[
      '${ApiConfig.browserAiTranslateEndpoint}/generate-story',
      '${ApiConfig.browserAiFallbackEndpoint}/generate-story',
    ];

    String lastError = 'Hikâye üretilemedi.';
    for (final ep in endpoints) {
      try {
        final res = await _httpClient
            .post(
              Uri.parse(ep),
              headers: const <String, String>{
                'Content-Type': 'application/json',
                'Accept': 'application/json',
              },
              body: jsonEncode(<String, dynamic>{
                'words': words,
                'level': level,
              }),
            )
            .timeout(const Duration(seconds: 25));

        final decoded = jsonDecode(res.body);
        if (decoded is Map) {
          if (res.statusCode == 200 && decoded['ok'] == true) {
            return (
              ok: true,
              title: (decoded['title'] as String? ?? 'My Vocabulary Story').trim(),
              content: (decoded['content'] as String? ?? '').trim(),
              level: (decoded['level'] as String? ?? level).trim(),
              error: null,
            );
          }
          final msg = decoded['message']?.toString();
          if (msg != null && msg.trim().isNotEmpty) lastError = msg.trim();
        }
      } catch (e) {
        lastError = 'Bağlantı hatası: $e';
      }
    }

    return (
      ok: false,
      title: '',
      content: '',
      level: level,
      error: lastError,
    );
  }

  Map<String, dynamic> toSyncJson() {
    return <String, dynamic>{
      for (final entry in _states.entries) entry.key: entry.value.toJson(),
    };
  }

  Future<void> mergeFromRemote(dynamic remoteRaw) async {
    await load();
    if (remoteRaw is! Map) return;
    var changed = false;
    for (final entry in remoteRaw.entries) {
      final key = _norm(entry.key.toString());
      final remoteState = SrsWordState.fromJson(entry.value);
      if (key.isEmpty || remoteState == null) continue;
      final localState = _states[key];
      if (localState == null ||
          remoteState.updatedAt.isAfter(localState.updatedAt)) {
        _states[key] = remoteState;
        changed = true;
      }
    }
    if (changed) {
      await _persist();
      notifyListeners();
    }
  }

  Future<void> _persist() async {
    try {
      await _settingsRepository.saveString(
        _storageKey,
        jsonEncode(toSyncJson()),
      );
    } catch (e) {
      debugPrint('[SrsReviewController] Kayit hatasi: $e');
    }
  }
}
