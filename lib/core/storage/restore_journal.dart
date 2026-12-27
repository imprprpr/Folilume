part of 'library_store.dart';

/// Durable undo log. Media is append-only during restore. The marker exists
/// exactly while the previous generation must be restored on next open.
class RestoreJournal {
  RestoreJournal._(this.root, this.dir);
  final Directory root, dir;
  static const _indexes = [
    'library_index.json',
    'reading_progress.json',
    'book_sources.json',
    'source_identity.json',
    'manga_follows.json',
    'offline_manifests.json',
    'offline_queue.json',
  ];
  static const _keys = [
    LibraryStore._settingsKey,
    LibraryStore._sourcesKey,
    LibraryStore._parentGroupsKey,
    LibraryStore._collectionsKey,
    LibraryStore._globalSearchSourcesKey,
    LibraryStore._globalSearchPresetConfiguredKey,
    LibraryStore._offlineModeOnlyKey,
  ];
  static bool get active => Zone.current[RestoreJournal] == true;
  static Iterable<String> get names sync* {
    for (final name in _indexes) {
      yield name;
      yield '$name.bak';
    }
  }

  static Future<void> recover(Directory root) async {
    final dir = Directory(p.join(root.path, '.restore-undo'));
    if (!await dir.exists()) return;
    final journal = RestoreJournal._(root, dir);
    if (await journal.marker.exists()) {
      await journal.rollback();
    } else {
      await dir.delete(recursive: true);
    }
  }

  File get marker => File(p.join(dir.path, 'pending'));
  static Future<RestoreJournal> begin(Directory root) async {
    await recover(root);
    final dir = await Directory(p.join(root.path, '.restore-undo')).create();
    final journal = RestoreJournal._(root, dir);
    final prefs = await SharedPreferences.getInstance();
    for (final name in names) {
      final src = File(p.join(root.path, name));
      if (await src.exists()) {
        await File(p.join(dir.path, name))
            .writeAsBytes(await src.readAsBytes(), flush: true);
      }
    }
    final tmp = File(p.join(dir.path, 'prepared'));
    await tmp.writeAsString(
      jsonEncode({for (final key in _keys) key: prefs.get(key)}),
      flush: true,
    );
    await tmp.rename(journal.marker.path);
    return journal;
  }

  int _next = 0;
  Future<String> install(
    File staged,
    Directory folder, {
    String? expected,
  }) async {
    final hash = await LibraryStore.computeFileSha256(staged);
    if (expected != null && expected.isNotEmpty && expected != hash) {
      throw const FormatException('书目与备份原件摘要不符');
    }
    await folder.create(recursive: true);
    var target = File(p.join(folder.path, p.basename(staged.path)));
    var suffix = 0;
    while (await target.exists()) {
      if (await LibraryStore.computeFileSha256(target) == hash) {
        return target.path;
      }
      target = File(
        p.join(folder.path, '${hash}_${suffix++}${p.extension(staged.path)}'),
      );
    }
    final intent = File(p.join(dir.path, 'new-${_next++}'));
    await File('${intent.path}.tmp')
        .writeAsString(p.relative(target.path, from: root.path), flush: true);
    await File('${intent.path}.tmp').rename(intent.path);
    await staged.copy(target.path);
    if (await LibraryStore.computeFileSha256(target) != hash) {
      throw const FormatException('恢复原件校验失败');
    }
    return target.path;
  }

  Future<void> rollback() async {
    final prefs = await SharedPreferences.getInstance();
    final previous = jsonDecode(await marker.readAsString()) as Map;
    await for (final entry in dir.list(followLinks: false)) {
      if (entry is! File ||
          !p.basename(entry.path).startsWith('new-') ||
          entry.path.endsWith('.tmp')) {
        continue;
      }
      final path = p.normalize(p.join(root.path, await entry.readAsString()));
      if (![
        'books',
        'covers',
        'wallpapers',
      ].any((name) => p.equals(p.dirname(path), p.join(root.path, name)))) {
        throw const FormatException('恢复日志路径错误');
      }
      final file = File(path);
      if (await file.exists()) await file.delete();
    }
    for (final name in names) {
      final saved = File(p.join(dir.path, name)),
          target = File(p.join(root.path, name));
      if (await saved.exists()) {
        final tmp = File('${target.path}.undo');
        await tmp.writeAsBytes(await saved.readAsBytes(), flush: true);
        await tmp.rename(target.path);
      } else if (await target.exists()) {
        await target.delete();
      }
    }
    for (final key in _keys) {
      final value = previous[key];
      final ok = value == null
          ? (!prefs.containsKey(key) || await prefs.remove(key))
          : value is bool
          ? await prefs.setBool(key, value)
          : value is List
          ? await prefs.setStringList(key, value.cast<String>())
          : await prefs.setString(key, value as String);
      if (!ok) throw StateError('恢复偏好失败，请重启重试');
    }
    await commit();
  }

  Future<void> commit() async {
    await marker.delete();
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      /* Safe to sweep at next open. */
    }
  }
}
