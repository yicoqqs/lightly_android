import 'dart:convert';
import 'dart:io';

import 'bookmark_store.dart' show withProfileFileWriteLock;
import 'storage_file_operations.dart';

class VideoPositions {
  VideoPositions(this.file);

  final File? file;
  Map<String, int>? _positions;

  Map<String, int> _read() {
    final file = this.file;
    if (file == null) return {...?_positions};
    if (!file.existsSync()) return {};
    final entries = jsonDecode(file.readAsStringSync());
    if (entries is! Map)
      throw const FormatException('Invalid playback positions');
    return {
      for (final MapEntry(:key, :value) in entries.entries)
        if (key is String && value is int && value > 0) key: value,
    };
  }

  int read(String source) {
    try {
      return (_positions ??= _read())[source] ?? 0;
    } on FormatException {
      return 0;
    } on FileSystemException {
      return 0;
    }
  }

  void save(String source, int position) {
    if (read(source) == position) return;
    _update((positions) {
      positions.remove(source);
      if (position > 0) positions[source] = position;
      if (positions.length > 1000) positions.remove(positions.keys.first);
    });
  }

  void relocate(StorageEntryChange change) {
    _update((positions) {
      for (final source in positions.keys.toList()) {
        final updated = change.apply(source);
        if (updated == source) continue;
        final progress = positions.remove(source)!;
        if (updated != null) positions[updated] = progress;
      }
    });
  }

  void _update(void Function(Map<String, int>) update) {
    withProfileFileWriteLock(file, () {
      final positions = _read();
      final before = jsonEncode(positions);
      update(positions);
      final after = jsonEncode(positions);
      if (file case final file? when before != after) {
        final temporary = File('${file.path}.tmp');
        temporary.writeAsStringSync(after, flush: true);
        temporary.renameSync(file.path);
      }
      _positions = positions;
    });
  }
}
