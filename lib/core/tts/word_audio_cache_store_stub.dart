import 'dart:typed_data';

/// Disk veya RAM önbelleğinden dönen ses kaydı.
class CachedWordAudio {
  const CachedWordAudio({
    this.bytes,
    this.filePath,
  });

  final Uint8List? bytes;
  final String? filePath;

  bool get hasPlayableData =>
      (filePath != null && filePath!.isNotEmpty) ||
      (bytes != null && bytes!.isNotEmpty);
}

/// Platforma özgü kalıcı disk önbelleği arayüzü (Web için no-op stub).
abstract class WordAudioDiskStore {
  Future<CachedWordAudio?> read(String cacheKey);

  Future<String?> write(String cacheKey, Uint8List bytes);

  Future<void> clear();
}

WordAudioDiskStore createWordAudioDiskStore({required int maxBytes}) {
  return const _NoopWordAudioDiskStore();
}

class _NoopWordAudioDiskStore implements WordAudioDiskStore {
  const _NoopWordAudioDiskStore();

  @override
  Future<CachedWordAudio?> read(String cacheKey) async => null;

  @override
  Future<String?> write(String cacheKey, Uint8List bytes) async => null;

  @override
  Future<void> clear() async {}
}
