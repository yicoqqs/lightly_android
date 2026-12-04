import 'dart:collection';

import 'cloud_share.dart';
import 'quark_share.dart';

const quarkMissingSource = '原文件已失效，请更换下载源';

bool shouldRefreshQuarkShare(String? error) {
  final message = error?.toLowerCase() ?? '';
  return message == quarkMissingSource ||
      message.contains('file not found') ||
      (message.contains('stoken') &&
          (message.contains('过期') || message.contains('expired')));
}

bool requiresQuarkSharePasscode(QuarkShareException error) => RegExp(
  r'提取码|访问码|访问密码|口令|pass.?code|password',
  caseSensitive: false,
).hasMatch(error.message);

/// A batch shares one preview session and lists each directory at most once.
class QuarkRecoveryBatch {
  QuarkRecoveryBatch(this._open);

  final Future<QuarkRecoveryIndex?> Function(CloudShare share) _open;
  final _shares = <String, Future<QuarkRecoveryIndex?>>{};
  int resumed = 0;
  int missing = 0;
  int failed = 0;
  String? lastError;

  Future<QuarkRecoveryIndex?> open(CloudShare share) =>
      _shares.putIfAbsent(share.id, () => _open(share));

  Future<void> close() async {
    for (final pending in _shares.values) {
      final share = await pending.then(
        (value) => value,
        onError: (Object _) => null,
      );
      share?.close();
    }
  }
}

class QuarkRecoveryIndex {
  QuarkRecoveryIndex(this._client, this.session);

  final SharePreviewClient _client;
  final QuarkShareSession session;
  final _directories = Queue<String>.of(['0']);
  final _seenDirectories = <String>{'0'};
  final _files = <String, QuarkShareEntry>{};
  final _lists = <String, Future<List<QuarkShareEntry>>>{};

  Future<QuarkShareEntry?> find(String id, {String? directory}) async {
    while (!_files.containsKey(id) && _directories.isNotEmpty) {
      final next = directory != null && _directories.contains(directory)
          ? directory
          : _directories.first;
      await _readDirectory(next);
    }
    return _files[id];
  }

  Future<List<QuarkShareEntry>> allFiles() async {
    while (_directories.isNotEmpty) {
      await _readDirectory(_directories.first);
    }
    return _files.values.toList(growable: false);
  }

  Future<void> _readDirectory(String directory) async {
    final entries = await _lists.putIfAbsent(
      directory,
      () => _client.list(session, directory: directory),
    );
    _directories.remove(directory);
    for (final entry in entries) {
      if (entry.isDirectory) {
        if (_seenDirectories.add(entry.id)) _directories.add(entry.id);
      } else {
        _files[entry.id] = entry;
      }
    }
  }

  void close() => _client.close();
}

typedef QuarkReplacementTask = ({String gid, String id, String name, int size});

enum QuarkReplacementKind {
  fileId,
  nameAndSize,
  ambiguous,
  missing,
  sizeChanged,
  noCredential,
}

class QuarkReplacementMatch {
  const QuarkReplacementMatch(this.kind, [this.file]);

  final QuarkReplacementKind kind;
  final QuarkShareEntry? file;
}

Map<String, QuarkReplacementMatch> matchQuarkReplacementFiles(
  List<QuarkReplacementTask> tasks,
  List<QuarkShareEntry> files,
) {
  final byId = {
    for (final file in files.where((item) => !item.isDirectory)) file.id: file,
  };
  final byNameAndSize = <(String, int), List<QuarkShareEntry>>{};
  for (final file in byId.values) {
    byNameAndSize.putIfAbsent((file.name, file.size), () => []).add(file);
  }

  final result = <String, QuarkReplacementMatch>{};
  final reserved = <String>{};
  for (final task in tasks) {
    final file = byId[task.id];
    if (file == null) continue;
    reserved.add(file.id);
    result[task.gid] = switch (file) {
      _ when task.size > 0 && file.size != task.size =>
        const QuarkReplacementMatch(QuarkReplacementKind.sizeChanged),
      _ when file.token.isEmpty => const QuarkReplacementMatch(
        QuarkReplacementKind.noCredential,
      ),
      _ => QuarkReplacementMatch(QuarkReplacementKind.fileId, file),
    };
  }

  final potential = <String, QuarkShareEntry>{};
  final claims = <String, int>{};
  for (final task in tasks) {
    if (result.containsKey(task.gid)) continue;
    final options = task.size > 0
        ? byNameAndSize[(task.name, task.size)]
        : null;
    if (options == null) {
      result[task.gid] = const QuarkReplacementMatch(
        QuarkReplacementKind.missing,
      );
    } else {
      final available = options.where((file) => !reserved.contains(file.id));
      if (available.length != 1) {
        result[task.gid] = const QuarkReplacementMatch(
          QuarkReplacementKind.ambiguous,
        );
      } else if (available.single.token.isEmpty) {
        result[task.gid] = const QuarkReplacementMatch(
          QuarkReplacementKind.noCredential,
        );
      } else {
        final file = available.single;
        potential[task.gid] = file;
        claims.update(file.id, (count) => count + 1, ifAbsent: () => 1);
      }
    }
  }
  for (final proposal in potential.entries) {
    result[proposal.key] = claims[proposal.value.id] == 1
        ? QuarkReplacementMatch(
            QuarkReplacementKind.nameAndSize,
            proposal.value,
          )
        : const QuarkReplacementMatch(QuarkReplacementKind.ambiguous);
  }
  return result;
}
