import 'dart:convert';
import 'dart:io';

import 'android_storage.dart';
import 'bookmark_store.dart' show withProfileFileWriteLock;
import 'download_link_history.dart';

/// Stores task metadata separately from the Rust engine's resume state.
class TaskHistoryStore {
  TaskHistoryStore(this.file, {this.recoverLegacyFiles = false});
  TaskHistoryStore.memory() : file = null, recoverLegacyFiles = false;

  final File? file;
  late final downloadLinks = DownloadLinkHistory(
    file == null ? null : File('${file!.path}.submitted-links.json'),
  );
  final bool recoverLegacyFiles;
  List<Map<String, dynamic>> _memory = [];
  List<Map<String, dynamic>>? _baseline;

  factory TaskHistoryStore.forCurrentUser() {
    if (Platform.isAndroid) {
      return TaskHistoryStore(File('${AndroidStorage.files}/tasks.json'));
    }
    final local = Platform.environment['LOCALAPPDATA'];
    if (local == null) return TaskHistoryStore.memory();
    return TaskHistoryStore(
      File(
        '$local${Platform.pathSeparator}ClearDownload'
        '${Platform.pathSeparator}tasks.json',
      ),
      recoverLegacyFiles: true,
    );
  }

  List<Map<String, dynamic>> load() {
    final records = _read();
    _baseline = records.map(Map<String, dynamic>.of).toList();
    return records;
  }

  void migrateDownloadLinks(Map<String, String> taskSources) {
    if (file case final taskFile?) {
      downloadLinks.importConfirmed(
        File('${taskFile.path}.links.json'),
        taskSources,
      );
    }
  }

  List<Map<String, dynamic>> _read() {
    if (file == null) return _memory.map(Map<String, dynamic>.of).toList();
    if (!file!.existsSync()) return [];
    final decoded = jsonDecode(file!.readAsStringSync());
    if (decoded is! List) throw const FormatException('Invalid task history');
    return _withIds(
      decoded
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList(),
    );
  }

  static List<Map<String, dynamic>> _withIds(
    List<Map<String, dynamic>> records,
  ) {
    return [
      for (final (index, record) in records.indexed)
        {
          ...record,
          'recordId':
              record['recordId'] ??
              'legacy:$index:${jsonEncode([record['gid'], record['source'], record['createdAt']])}',
        },
    ];
  }

  Future<void> save(List<Map<String, dynamic>> tasks) async {
    final snapshot = _withIds(tasks);
    withProfileFileWriteLock(file, () {
      final latest = _read();
      final previous = {
        for (final record in _baseline ?? latest) record['recordId']: record,
      };
      final current = {
        for (final record in snapshot) record['recordId']: record,
      };
      final merged = {for (final record in latest) record['recordId']: record};
      for (final id in previous.keys) {
        if (!current.containsKey(id)) merged.remove(id);
      }
      for (final MapEntry(key: id, value: record) in current.entries) {
        final before = previous[id];
        if (before == null) {
          merged.putIfAbsent(id, () => record);
          continue;
        }
        final saved = merged[id];
        if (saved == null) continue; // Another window removed the task.
        for (final field in {...before.keys, ...record.keys}) {
          if (jsonEncode(before[field]) == jsonEncode(record[field]) &&
              before.containsKey(field) == record.containsKey(field)) {
            continue;
          }
          if (record.containsKey(field)) {
            saved[field] = record[field];
          } else {
            saved.remove(field);
          }
        }
      }
      final records = merged.values.toList();
      if (file == null) {
        _memory = records;
      } else {
        final encoded = jsonEncode(records);
        if (!file!.existsSync() || file!.readAsStringSync() != encoded) {
          final temporary = File('${file!.path}.tmp');
          temporary.writeAsStringSync(encoded, flush: true);
          temporary.renameSync(file!.path);
        }
      }
      _baseline = snapshot;
    });
  }
}
