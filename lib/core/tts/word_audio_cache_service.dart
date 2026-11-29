import 'dart:collection';

import 'package:flutter/foundation.dart';

import 'word_audio_cache_store_stub.dart'
    show CachedWordAudio, WordAudioDiskStore;
import 'word_audio_cache_store_stub.dart'
    if (dart.library.io) 'word_audio_cache_store_io.dart' as store_factory;

export 'word_audio_cache_store_stub.dart' show CachedWordAudio;

/// Kelime telaffuz MP3 dosyalarını cihazda en fazla [maxDiskBytes] (varsayılan
/// 12 MB) yer kaplayacak şekilde saklayan iki katmanlı (RAM + Disk) LRU
/// önbellek servisi.
///
/// Uygulama genelinde [shared] örneği üzerinden tüm ekranlar (Kelime Defteri,
/// Kelime Kartları, Quiz, Eşleştirme, Makale, Tarayıcı) aynı önbelleği paylaşır.
class WordAudioCacheService {
  WordAudioCacheService({
    this.maxDiskBytes = defaultMaxDiskBytes,
    this.maxMemoryBytes = defaultMaxMemoryBytes,
    WordAudioDiskStore? diskStore,
  }) : _diskStore = diskStore ??
            store_factory.createWordAudioDiskStore(maxBytes: maxDiskBytes);

  /// Tüm ekranlar arasında paylaşılan tek ortak ses önbelleği.
  static final WordAudioCacheService shared = WordAudioCacheService();

  /// Cihaz diskindeki üst sınır: 12 MB (~2.000–3.000 kelime telaffuzu).
  static const int defaultMaxDiskBytes = 12 * 1024 * 1024;

  /// Aktif oturum RAM sınırı: Web'de 12 MB, mobilde 2 MB.
  static const int defaultMaxMemoryBytes =
      kIsWeb ? 12 * 1024 * 1024 : 2 * 1024 * 1024;

  final int maxDiskBytes;
  final int maxMemoryBytes;
  final WordAudioDiskStore _diskStore;

  final LinkedHashMap<String, CachedWordAudio> _memoryCache =
      LinkedHashMap<String, CachedWordAudio>();
  int _memoryBytes = 0;

  static String buildKey({
    required String word,
    required String accentCode,
  }) {
    final normalizedWord = word.trim().toLowerCase();
    final normalizedAccent = accentCode.trim().toLowerCase();
    return '$normalizedAccent|$normalizedWord';
  }

  /// Yalnızca RAM'de varsa anında (senkron) döner.
  CachedWordAudio? getFromMemorySync({
    required String word,
    required String accentCode,
  }) {
    final key = buildKey(word: word, accentCode: accentCode);
    final hit = _memoryCache.remove(key);
    if (hit == null || !hit.hasPlayableData) return null;
    _memoryCache[key] = hit;
    return hit;
  }

  /// Önce RAM'e, yoksa 12 MB limitli cihaz disk önbelleğine bakar.
  Future<CachedWordAudio?> get({
    required String word,
    required String accentCode,
  }) async {
    final key = buildKey(word: word, accentCode: accentCode);
    final memHit = _memoryCache.remove(key);
    if (memHit != null && memHit.hasPlayableData) {
      _memoryCache[key] = memHit;
      return memHit;
    }

    final diskHit = await _diskStore.read(key);
    if (diskHit != null && diskHit.hasPlayableData) {
      _putMemory(key, diskHit);
      return diskHit;
    }
    return null;
  }

  /// Ses baytlarını 12 MB limitli disk önbelleğine ve RAM'e yazar, kayıtlı
  /// dosya yolunu içeren [CachedWordAudio] nesnesini döner.
  Future<CachedWordAudio> put({
    required String word,
    required String accentCode,
    required Uint8List bytes,
  }) async {
    final key = buildKey(word: word, accentCode: accentCode);
    if (bytes.isEmpty) {
      return const CachedWordAudio();
    }

    final filePath = await _diskStore.write(key, bytes);
    final entry = CachedWordAudio(
      bytes: kIsWeb || filePath == null ? bytes : null,
      filePath: filePath,
    );
    _putMemory(key, entry);
    return CachedWordAudio(bytes: bytes, filePath: filePath);
  }

  Future<void> clear() async {
    _memoryCache.clear();
    _memoryBytes = 0;
    await _diskStore.clear();
  }

  int _entrySize(CachedWordAudio entry) {
    return entry.bytes?.lengthInBytes ?? 128;
  }

  void _putMemory(String key, CachedWordAudio entry) {
    final size = _entrySize(entry);
    if (size > maxMemoryBytes) return;

    final previous = _memoryCache.remove(key);
    if (previous != null) {
      _memoryBytes -= _entrySize(previous);
    }

    _memoryCache[key] = entry;
    _memoryBytes += size;

    while (_memoryBytes > maxMemoryBytes && _memoryCache.isNotEmpty) {
      final oldestKey = _memoryCache.keys.first;
      final removed = _memoryCache.remove(oldestKey);
      if (removed != null) {
        _memoryBytes -= _entrySize(removed);
      }
    }
  }
}
