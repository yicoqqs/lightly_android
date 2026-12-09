import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'bookmark_store.dart' show withProfileFileWriteLock;

typedef DownloadLinkEntry = ({String address, String name, int completedAt});

class DownloadLinkHistory extends ChangeNotifier {
  DownloadLinkHistory(this.file);

  final File? file;
  _LinkHistorySnapshot? _memory;

  List<DownloadLinkEntry> load() => _newestFirst(_read()?.entries ?? []);

  void importConfirmed(File legacyFile, Map<String, String> taskSources) {
    final changed = withProfileFileWriteLock(file, () {
      if (_read() != null) return false;
      final legacy = DownloadLinkHistory(legacyFile)._read();
      if (legacy == null) return false;
      final confirmed = legacy.recorded.map((id) => taskSources[id]).toSet();
      _write((
        entries: legacy.entries
            .where((entry) => confirmed.contains(entry.address))
            .toList(),
        recorded: legacy.recorded,
      ));
      return true;
    });
    if (changed) notifyListeners();
  }

  void remember(Iterable<MapEntry<String, DownloadLinkEntry>> successful) {
    _update((entries, recorded) {
      var changed = false;
      for (final MapEntry(key: id, value: entry) in successful) {
        if (!recorded.add(id)) continue;
        changed = true;
        final previous = entries[entry.address];
        if (previous == null || previous.completedAt <= entry.completedAt) {
          entries[entry.address] = entry;
        }
      }
      return changed;
    });
  }

  void remove(String address) =>
      _update((entries, _) => entries.remove(address) != null);

  void clear() => _update((entries, _) {
    if (entries.isEmpty) return false;
    entries.clear();
    return true;
  });

  void _update(
    bool Function(Map<String, DownloadLinkEntry>, Set<String>) change,
  ) {
    final changed = withProfileFileWriteLock(file, () {
      final snapshot = _read();
      final entries = {
        for (final entry in snapshot?.entries ?? <DownloadLinkEntry>[])
          entry.address: entry,
      };
      // Keep submission IDs after deletion so a task restored after a crash
      // cannot repopulate a history entry the user has already removed.
      final recorded = {...?snapshot?.recorded};
      if (!change(entries, recorded)) return false;
      _write((entries: entries.values.toList(), recorded: recorded));
      return true;
    });
    if (changed) notifyListeners();
  }

  _LinkHistorySnapshot? _read() {
    final target = file;
    if (target == null) return _memory;
    if (!target.existsSync()) return null;
    final data = jsonDecode(target.readAsStringSync());
    if (data is! Map || data['entries'] is! List || data['recorded'] is! List) {
      throw const FormatException('Invalid download link history');
    }
    return (
      entries: [
        for (final item in data['entries'] as List)
          if (item case {
            'address': final String address,
            'name': final String name,
            'completedAt': final int completedAt,
          } when address.isNotEmpty)
            (address: address, name: name, completedAt: completedAt),
      ],
      recorded: (data['recorded'] as List).whereType<String>().toSet(),
    );
  }

  void _write(_LinkHistorySnapshot snapshot) {
    final target = file;
    if (target == null) {
      _memory = snapshot;
      return;
    }
    final temporary = File('${target.path}.tmp');
    temporary.writeAsStringSync(
      jsonEncode({
        'entries': [
          for (final entry in snapshot.entries)
            {
              'address': entry.address,
              'name': entry.name,
              'completedAt': entry.completedAt,
            },
        ],
        'recorded': snapshot.recorded.toList(),
      }),
      flush: true,
    );
    temporary.renameSync(target.path);
  }
}

typedef _LinkHistorySnapshot = ({
  List<DownloadLinkEntry> entries,
  Set<String> recorded,
});

List<DownloadLinkEntry> _newestFirst(Iterable<DownloadLinkEntry> entries) =>
    entries.toList()..sort((a, b) => b.completedAt.compareTo(a.completedAt));
