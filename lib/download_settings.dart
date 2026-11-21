import 'dart:convert';
import 'dart:io';

import 'android_storage.dart';
import 'bookmark_store.dart';

bool isValidDownloadDirectory(String path) {
  if (path.trim().isEmpty) return false;
  if (!Platform.isWindows) return path.startsWith('/');
  return _windowsDirectory(path);
}

bool _windowsDirectory(String path) =>
    RegExp(r'^(?:[A-Za-z]:[\\/]|\\\\[^\\/]+[\\/][^\\/]+)').hasMatch(path);

class DownloadSettings {
  const DownloadSettings({
    required this.directory,
    required this.connections,
    this.httpLimitKiB = 0,
    this.taskLimit = 3,
  });

  final String directory;
  final int connections;
  final int httpLimitKiB;
  final int taskLimit;

  factory DownloadSettings.defaults() {
    if (Platform.isAndroid) {
      return DownloadSettings(
        directory: AndroidStorage.downloads,
        connections: 8,
      );
    }
    final home = Platform.environment['USERPROFILE'];
    final directory = home == null
        ? Directory.current.path
        : '$home${Platform.pathSeparator}Downloads'
              '${Platform.pathSeparator}ClearDownload';
    return DownloadSettings(directory: directory, connections: 8);
  }

  factory DownloadSettings.fromJson(Map<String, dynamic> data) {
    final defaults = DownloadSettings.defaults();
    final directory = data['directory'];
    final connections = data['connections'];
    final limit = data['httpLimitKiB'];
    final taskLimit = data['taskLimit'] ?? data['httpTaskLimit'];
    return DownloadSettings(
      directory:
          !Platform.isAndroid && directory is String && directory.isNotEmpty
          ? directory
          : defaults.directory,
      connections: connections is int && connections >= 1 && connections <= 32
          ? connections
          : defaults.connections,
      httpLimitKiB: limit is int && limit >= 0 && limit <= 1048576 ? limit : 0,
      taskLimit: taskLimit is int && taskLimit >= 1 && taskLimit <= 16
          ? taskLimit
          : defaults.taskLimit,
    );
  }

  Map<String, dynamic> toJson() => {
    'directory': directory,
    'connections': connections,
    'httpLimitKiB': httpLimitKiB,
    'taskLimit': taskLimit,
  };
}

class DownloadSettingsStore {
  DownloadSettingsStore(this.file);
  DownloadSettingsStore.memory() : file = null;

  final File? file;
  DownloadSettings? _memory;

  factory DownloadSettingsStore.forCurrentUser() {
    if (Platform.isAndroid) {
      return DownloadSettingsStore(
        File('${AndroidStorage.files}/settings.json'),
      );
    }
    final local = Platform.environment['LOCALAPPDATA'];
    if (local == null) return DownloadSettingsStore.memory();
    return DownloadSettingsStore(
      File(
        '$local${Platform.pathSeparator}ClearDownload'
        '${Platform.pathSeparator}settings.json',
      ),
    );
  }

  DownloadSettings load() {
    if (file == null) return _memory ?? DownloadSettings.defaults();
    if (!file!.existsSync()) return DownloadSettings.defaults();
    final decoded = jsonDecode(file!.readAsStringSync());
    if (decoded is! Map) throw const FormatException('Invalid settings');
    return DownloadSettings.fromJson(Map<String, dynamic>.from(decoded));
  }

  void save(DownloadSettings settings) {
    final target = file;
    if (target == null) {
      _memory = settings;
      return;
    }
    withProfileFileWriteLock(target, () {
      final data = settings.toJson();
      if (!Platform.isAndroid) {
        _write(target, data);
        return;
      }
      // Preserve the other platform's path and any settings this version does
      // not edit. Android always saves downloads in its own application folder.
      final saved = _readForSync(target);
      data.remove('directory');
      _removeAndroidPath(saved);
      _write(target, {...saved, ...data});
    });
  }

  /// Older Android builds stored their app-specific path in settings.json.
  void migrateAndroidDirectory() {
    final target = file;
    if (target == null || !target.existsSync()) return;
    withProfileFileWriteLock(target, () {
      if (!target.existsSync()) return;
      final data = _readForSync(target);
      if (_removeAndroidPath(data)) {
        _write(target, data);
      }
    });
  }

  Map<String, dynamic> _readForSync(File target) {
    if (!target.existsSync()) return {};
    try {
      final data = jsonDecode(target.readAsStringSync());
      return data is Map<String, dynamic> ? data : {};
    } on FormatException {
      return {};
    }
  }

  bool _removeAndroidPath(Map<String, dynamic> data) {
    final directory = data['directory'];
    if (directory is! String || _windowsDirectory(directory)) return false;
    data.remove('directory');
    return true;
  }

  void _write(File target, Map<String, dynamic> data) {
    final temporary = File('${target.path}.tmp');
    temporary.writeAsStringSync(jsonEncode(data), flush: true);
    temporary.renameSync(target.path);
  }
}
