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

bool isDownloadFolderName(String name) =>
    name.trim().isNotEmpty &&
    !name.startsWith('.') &&
    !name.endsWith('.') &&
    !RegExp(r'[<>:"/\\|?*\x00-\x1f]').hasMatch(name);

class DownloadFolder {
  const DownloadFolder({this.relative = '', this.treeUri, this.label});

  final String relative;
  final String? treeUri;
  final String? label;

  factory DownloadFolder.fromJson(Object? data) {
    if (data is! Map) return const DownloadFolder();
    final relative = data['relative'];
    final tree = data['treeUri'];
    final label = data['label'];
    if (tree is String &&
        Uri.tryParse(tree)?.scheme == 'content' &&
        label is String &&
        label.isNotEmpty) {
      return DownloadFolder(treeUri: tree, label: label);
    }
    return DownloadFolder(
      relative:
          relative is String && relative.split('/').every(isDownloadFolderName)
          ? relative
          : '',
    );
  }

  Map<String, Object?> toJson() => {
    if (relative.isNotEmpty) 'relative': relative,
    if (treeUri != null) 'treeUri': treeUri,
    if (label != null) 'label': label,
  };
}

typedef DownloadDirectorySelection = ({
  DownloadFolder folder,
  bool publicStorage,
});

class DownloadSettings {
  static const maxConnections = 2048;
  static const maxDefaultConnections = 256;
  static const connectionPresets = [
    1,
    4,
    8,
    16,
    32,
    64,
    128,
    maxDefaultConnections,
    512,
    1024,
    maxConnections,
  ];
  static const maxTaskLimit = 50;
  static const androidOptionsFile = 'android-download-options.json';
  static const androidOptionKeys = {
    'wifiOnly',
    'convertHlsToMp4',
    'notifyOnCompletion',
    'saveToPublicDownloads',
    'androidDownloadFolder',
    'localVideoFolder',
  };

  static List<int> connectionChoices(int current) => <int>{
    for (var count = 1; count <= 32; count++) count,
    ...connectionPresets.where((count) => count <= maxDefaultConnections),
    current,
  }.toList()..sort();

  const DownloadSettings({
    required this.directory,
    required this.connections,
    this.httpLimitKiB = 0,
    this.taskLimit = 3,
    this.wifiOnly = false,
    this.notifyOnCompletion = true,
    this.saveToPublicDownloads = false,
    this.folder = const DownloadFolder(),
    this.localVideoFolder,
  });

  final String directory;
  final int connections;
  final int httpLimitKiB;
  final int taskLimit;
  final bool wifiOnly;
  final bool notifyOnCompletion;
  final bool saveToPublicDownloads;
  final DownloadFolder folder;
  final DownloadDirectorySelection? localVideoFolder;

  DownloadSettings copyWith({
    int? connections,
    int? httpLimitKiB,
    int? taskLimit,
    bool? wifiOnly,
    bool? notifyOnCompletion,
    bool? saveToPublicDownloads,
    DownloadFolder? folder,
    DownloadDirectorySelection? localVideoFolder,
  }) => DownloadSettings(
    directory: directory,
    connections: connections ?? this.connections,
    httpLimitKiB: httpLimitKiB ?? this.httpLimitKiB,
    taskLimit: taskLimit ?? this.taskLimit,
    wifiOnly: wifiOnly ?? this.wifiOnly,
    notifyOnCompletion: notifyOnCompletion ?? this.notifyOnCompletion,
    saveToPublicDownloads: saveToPublicDownloads ?? this.saveToPublicDownloads,
    folder: folder ?? this.folder,
    localVideoFolder: localVideoFolder ?? this.localVideoFolder,
  );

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
    final localVideo = data['localVideoFolder'];
    return DownloadSettings(
      directory:
          !Platform.isAndroid && directory is String && directory.isNotEmpty
          ? directory
          : defaults.directory,
      connections: connections is int &&
              connections >= 1 &&
              connections <= maxDefaultConnections
          ? connections
          : defaults.connections,
      httpLimitKiB: limit is int && limit >= 0 && limit <= 1048576 ? limit : 0,
      taskLimit: taskLimit is int &&
              taskLimit >= 1 &&
              taskLimit <= maxTaskLimit
          ? taskLimit
          : defaults.taskLimit,
      wifiOnly: data['wifiOnly'] == true,
      notifyOnCompletion: data['notifyOnCompletion'] != false,
      saveToPublicDownloads: data['saveToPublicDownloads'] == true,
      folder: DownloadFolder.fromJson(data['androidDownloadFolder']),
      localVideoFolder: localVideo is Map && localVideo['folder'] is Map
          ? (
              folder: DownloadFolder.fromJson(localVideo['folder']),
              publicStorage: localVideo['publicStorage'] == true,
            )
          : null,
    );
  }

  Map<String, dynamic> toJson() => {
    'directory': directory,
    'connections': connections,
    'httpLimitKiB': httpLimitKiB,
    'taskLimit': taskLimit,
    'wifiOnly': wifiOnly,
    'notifyOnCompletion': notifyOnCompletion,
    'saveToPublicDownloads': saveToPublicDownloads,
    'androidDownloadFolder': folder.toJson(),
    if (localVideoFolder case final localVideo?)
      'localVideoFolder': {
        'folder': localVideo.folder.toJson(),
        'publicStorage': localVideo.publicStorage,
      },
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
    final target = file;
    if (target == null) return _memory ?? DownloadSettings.defaults();
    final decoded = target.existsSync()
        ? jsonDecode(target.readAsStringSync())
        : <String, dynamic>{};
    if (decoded is! Map) throw const FormatException('Invalid settings');
    final data = Map<String, dynamic>.from(decoded);
    if (Platform.isAndroid) {
      final options = _readForSync(_androidOptions(target));
      for (final key in DownloadSettings.androidOptionKeys) {
        data.remove(key);
        if (options.containsKey(key)) data[key] = options[key];
      }
    }
    return DownloadSettings.fromJson(data);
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
      // not edit. Android keeps its download destination in local options.
      final saved = _readForSync(target);
      final optionsFile = _androidOptions(target);
      final options = {
        for (final key in DownloadSettings.androidOptionKeys)
          key: data.remove(key),
      };
      data.remove('directory');
      final updated = {...saved, ...data};
      _removeAndroidPath(updated);
      if (jsonEncode(updated) != jsonEncode(saved)) _write(target, updated);
      if (jsonEncode(options) != jsonEncode(_readForSync(optionsFile))) {
        _write(optionsFile, options);
      }
    });
  }

  File _androidOptions(File target) =>
      File('${target.parent.path}/${DownloadSettings.androidOptionsFile}');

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
