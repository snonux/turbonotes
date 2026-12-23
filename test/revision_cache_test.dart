import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:turbonotes/services/note_sync.dart';
import 'package:turbonotes/services/revision_cache.dart';

import 'support/memory_note_store.dart';
import 'support/memory_sync.dart';

class _CountingObjects extends MemorySyncObjects {
  final reads = <String>[];

  @override
  Future<List<int>> read(String key) {
    reads.add(key);
    return super.read(key);
  }
}

String _key(List<int> bytes) =>
    '$kSyncPrefix${'a' * 64}/${sha256.convert(bytes)}.json';

void main() {
  late Directory dir;
  late _CountingObjects remote;
  late CachedSyncObjects cached;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('revision-cache');
    remote = _CountingObjects();
    cached = CachedSyncObjects(remote, dir.path);
  });

  tearDown(() => dir.delete(recursive: true));

  test('a revision is downloaded once, then read locally', () async {
    final bytes = utf8.encode('{"v":1}');
    remote.data[_key(bytes)] = bytes;
    expect(await cached.read(_key(bytes)), bytes);
    expect(await cached.read(_key(bytes)), bytes);
    expect(remote.reads, [_key(bytes)]);
  });

  test('a written revision is kept without a download', () async {
    final bytes = utf8.encode('{"v":2}');
    await cached.write(_key(bytes), bytes);
    expect(remote.data[_key(bytes)], bytes);
    expect(await cached.read(_key(bytes)), bytes);
    expect(remote.reads, isEmpty);
  });

  test('a damaged local copy is replaced from the bucket', () async {
    final bytes = utf8.encode('{"v":3}');
    remote.data[_key(bytes)] = bytes;
    await cached.read(_key(bytes));
    final kept = dir.listSync(recursive: true).whereType<File>().single;
    kept.writeAsStringSync('tampered');
    expect(await cached.read(_key(bytes)), bytes);
    expect(remote.reads, hasLength(2));
    expect(kept.readAsBytesSync(), bytes);
  });

  test('bytes that do not match their key are never kept', () async {
    final bytes = utf8.encode('{"v":4}');
    remote.data[_key(bytes)] = utf8.encode('something else');
    await cached.read(_key(bytes));
    expect(dir.listSync(recursive: true).whereType<File>(), isEmpty);
  });

  test('other keys pass straight through', () async {
    remote.data['other/key'] = [1, 2];
    expect(await cached.read('other/key'), [1, 2]);
    expect(await cached.read('other/key'), [1, 2]);
    expect(remote.reads, hasLength(2));
  });

  test('a second sync downloads only new revisions', () async {
    final a = MemoryNoteStore({'one.md': '1\n', 'two.md': '2\n'});
    final b = MemoryNoteStore({});
    final syncA = NoteSync(store: a, objects: remote, state: MemorySyncState());
    final syncB = NoteSync(store: b, objects: cached, state: MemorySyncState());
    await syncA.run();
    await syncB.run();
    expect(b.notes, a.notes);
    final first = remote.reads.length;
    expect(first, greaterThan(0));
    await syncB.run();
    expect(remote.reads.length, first);
    a.notes['one.md'] = '1\nmore\n';
    remote.reads.clear();
    await syncA.run();
    final before = remote.reads.length;
    await syncB.run();
    expect(b.notes, a.notes);
    expect(remote.reads.length - before, 1);
  });
}
