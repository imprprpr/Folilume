import 'dart:convert';
import 'dart:io';

/// A failed operation must not poison later operations.
class SerialQueue {
  Future<void> _tail = Future.value();
  Future<T> run<T>(Future<T> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }
}

/// Keep v1 list encoding readable by previous releases. Only rotate a
/// validated primary. Never silently replace a damaged index with [].
class SafeIndex<T> {
  SafeIndex(this.resolve, this.decode);
  final Future<File> Function() resolve;
  final List<T> Function(String) decode;
  final _queue = SerialQueue();
  bool recovered = false;

  Future<List<T>> read({bool repair = true}) => _queue.run(() async {
    final file = await resolve();
    final backup = File('${file.path}.bak');
    final exists = await file.exists();
    if (!exists && !await backup.exists()) return <T>[];
    if (exists) {
      try {
        return decode(utf8.decode(await file.readAsBytes()));
      } on FileSystemException {
        rethrow;
      } catch (_) {
        if (!await backup.exists()) rethrow;
      }
    }
    final raw = await backup.readAsString();
    final items = decode(raw);
    if (!repair) return items;
    if (exists) {
      await file.copy(
        '${file.path}.damaged-${DateTime.now().microsecondsSinceEpoch}',
      );
    }
    await _replace(file, raw);
    recovered = true;
    return items;
  });

  Future<void> write(String next) => _queue.run(() async {
    final file = await resolve();
    final backup = File('${file.path}.bak');
    decode(next);
    if (await file.exists()) {
      final previous = await file.readAsString();
      decode(previous);
      if (previous == next) return;
      await _replace(backup, previous);
    } else if (await backup.exists()) {
      throw StateError('索引缺失，请先恢复备份');
    }
    await _replace(file, next);
  });

  Future<void> _replace(File file, String raw) async {
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(raw, flush: true);
    await tmp.rename(file.path);
  }
}
