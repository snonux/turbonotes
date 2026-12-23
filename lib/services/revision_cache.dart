import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'note_sync.dart' show kSyncPrefix;
import 'sync_objects.dart';

final _revisionKey = RegExp(
  '^${RegExp.escape(kSyncPrefix)}([0-9a-f]{64})/([0-9a-f]{64})\\.json\$',
);

/// [SyncObjects] that keeps every sync revision it has read or written in
/// a local folder, so a sync downloads only the revisions that are new
/// since the last one instead of the whole history every time.
///
/// Safe because revisions are immutable and content-addressed: a key names
/// the SHA-256 of its bytes. A local copy is used only when its bytes still
/// hash to that name, and only such bytes are kept; anything else is
/// fetched from [remote] again. Listing always asks [remote], so the sync
/// protocol sees exactly what is in the bucket. As keys name their content,
/// one folder can serve every bucket and notes folder.
class CachedSyncObjects implements SyncObjects {
  CachedSyncObjects(this.remote, this.directory);

  final SyncObjects remote;
  final String directory;

  /// Where [key] is kept, or null for a key that is not a revision.
  File? _file(String key) {
    final m = _revisionKey.firstMatch(key);
    if (m == null) return null;
    return File(p.join(directory, m[1]!, '${m[2]!}.json'));
  }

  static bool _matches(String key, List<int> bytes) =>
      sha256.convert(bytes).toString() == _revisionKey.firstMatch(key)![2];

  @override
  Future<List<String>> list(String prefix) => remote.list(prefix);

  @override
  Future<List<int>> read(String key) async {
    final file = _file(key);
    if (file == null) return remote.read(key);
    try {
      final bytes = await file.readAsBytes();
      if (_matches(key, bytes)) return bytes;
      await file.delete();
    } on FileSystemException {
      // Not kept yet, or unreadable: fetch it.
    }
    final bytes = await remote.read(key);
    await _keep(file, key, bytes);
    return bytes;
  }

  @override
  Future<void> write(String key, List<int> bytes) async {
    await remote.write(key, bytes);
    final file = _file(key);
    if (file != null) await _keep(file, key, bytes);
  }

  /// Stores [bytes] when they are what [key] names. Failing to keep a copy
  /// only costs a download next time.
  Future<void> _keep(File file, String key, List<int> bytes) async {
    if (!_matches(key, bytes)) return;
    try {
      await file.parent.create(recursive: true);
      final temp = File(
        '${file.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
      );
      await temp.writeAsBytes(
        bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
        flush: true,
      );
      await temp.rename(file.path);
    } on FileSystemException {
      // Only a quicker next sync is lost.
    }
  }

  @override
  void close() => remote.close();
}
