import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'android_storage.dart';
import 'download_settings.dart';
import 'file_action_menu.dart';
import 'file_icon.dart';
import 'hls_download.dart' show OfflineHlsVideo;
import 'storage_file_operations.dart';
import 'task_folder.dart';
import 'transfer_format.dart';
import 'app_language.dart';
import 'video_playlist.dart' show VideoPlaylistItem, isPlaylistVideo;

enum _FolderOrder {
  name('名称升序', Icons.arrow_upward_rounded),
  reverseName('名称降序', Icons.arrow_downward_rounded),
  recent('最近修改', Icons.history_rounded),
  size('大小降序', Icons.data_usage_rounded);

  const _FolderOrder(this._label, this.icon);
  final String _label;
  final IconData icon;
  String get label => appText(_label);
}

enum _StorageLocation {
  app('应用下载', Icons.download_outlined),
  phone('手机 Download', Icons.phone_android_rounded),
  authorized('已授权文件夹', Icons.folder_shared_outlined);

  const _StorageLocation(this._label, this.icon);
  final String _label;
  final IconData icon;
  String get label => appText(_label);
}

enum _FileAction {
  cast,
  quickTransfer,
  copy,
  move,
  rename,
  delete,
  details,
  share,
}

typedef DirectoryVideoAction =
    Future<void> Function(
      String source,
      String name,
      List<VideoPlaylistItem>? documents,
    );

class DownloadDirectoryPage extends StatefulWidget {
  const DownloadDirectoryPage({
    super.key,
    required this.directory,
    this.onOpenFile,
    this.onPlayVideo,
    this.onCastVideo,
    this.onAddToQuickTransfer,
    this.onBrowseOtherVideos,
    this.onVideoFolderChanged,
    this.onStorageChanged,
    this.isInUse,
    this.folder = const DownloadFolder(),
    this.publicStorage = false,
    this.publicDirectory,
    this.publicOnly = false,
    this.selectFolder = true,
    this.videoOnly = false,
  });

  final Directory directory;
  final Future<void> Function(String path)? onOpenFile;
  final DirectoryVideoAction? onPlayVideo;
  final DirectoryVideoAction? onCastVideo;
  final void Function(BuildContext context, List<String> files)?
  onAddToQuickTransfer;
  final Future<void> Function()? onBrowseOtherVideos;
  final ValueChanged<DownloadDirectorySelection>? onVideoFolderChanged;
  final Future<void> Function(List<StorageEntryChange>)? onStorageChanged;
  final bool Function(FileSystemEntity entry)? isInUse;
  final DownloadFolder folder;
  final bool publicStorage;
  final Directory? publicDirectory;
  final bool publicOnly;
  final bool selectFolder;
  final bool videoOnly;

  @override
  State<DownloadDirectoryPage> createState() => _DownloadDirectoryPageState();
}

class _DirectoryEntry {
  _DirectoryEntry.local(this.entity, this.name, FileStat stat)
    : modified = stat.modified,
      size = stat.size,
      folder = stat.type == FileSystemEntityType.directory,
      treeUri = null,
      readOnly = false;

  _DirectoryEntry.shared(
    this.name,
    this.modified,
    this.treeUri, {
    required this.folder,
    required this.size,
    this.readOnly = false,
  }) : entity = null;

  final FileSystemEntity? entity;
  final String name;
  final DateTime? modified;
  final int size;
  final bool folder;
  final String? treeUri;
  final bool readOnly;
  String? get source => entity?.path ?? treeUri;
  String get key => entity?.path ?? treeUri ?? name;
  bool get canManage => !readOnly && source != null;
  Future<int?>? _childCount;

  Future<int?> get childCount => _childCount ??= _count();

  Future<int?> _count() async {
    try {
      return await (entity as Directory)
          .list(followLinks: false)
          .where(_visibleEntry)
          .length;
    } on FileSystemException {
      return null;
    }
  }
}

String _entryName(FileSystemEntity entity) => entity.uri.pathSegments.lastWhere(
  (part) => part.isNotEmpty,
  orElse: () => entity.path,
);

bool _visibleName(String name) =>
    !name.startsWith('.') &&
    !name.endsWith('.aria2') &&
    !name.endsWith('.clear-part');

bool _visibleEntry(FileSystemEntity entity) =>
    entity is! Link && _visibleName(_entryName(entity));

class _DownloadDirectoryPageState extends State<DownloadDirectoryPage> {
  late List<String> _parts;
  late List<String> _treeTrail;
  late _StorageLocation _location;
  late DownloadFolder _authorizedFolder;
  final _draftPublicFolders = <String, Set<String>>{};
  _FolderOrder _order = _FolderOrder.name;
  late Future<List<_DirectoryEntry>> _entries;
  late final AppLifecycleListener _lifecycle;
  StreamSubscription<FileSystemEvent>? _directoryWatch;
  Timer? _refreshTimer;
  bool _creating = false;
  bool _managing = false;
  bool _searching = false;
  String _query = '';
  final _selection = <String, _DirectoryEntry>{};
  ({
    List<_DirectoryEntry> entries,
    _StorageLocation location,
    Directory root,
    String? tree,
    bool move,
  })?
  _transfer;

  String? get _tree => _treeTrail.lastOrNull;
  bool get _busy => _creating || _managing;
  bool get _pickingVideo => widget.videoOnly;
  Future<void>? _videoAccess;
  bool get _isPublic => _location == _StorageLocation.phone;
  bool get _readsPublicFiles =>
      _isPublic && AndroidStorage.directPublicDownloads == _root.path;
  Directory get _root => _isPublic ? widget.publicDirectory! : widget.directory;
  String get _rootLabel => _location == _StorageLocation.authorized
      ? _authorizedFolder.label ?? _location.label
      : _location.label;

  @override
  void initState() {
    super.initState();
    _authorizedFolder = widget.folder;
    _location = widget.folder.treeUri != null && widget.publicStorage
        ? _StorageLocation.authorized
        : widget.publicStorage && widget.publicDirectory != null
        ? _StorageLocation.phone
        : _StorageLocation.app;
    _parts = widget.folder.relative.isEmpty
        ? []
        : widget.folder.relative.split('/');
    _treeTrail = [
      if (_location == _StorageLocation.authorized) widget.folder.treeUri!,
    ];
    _loadLocation();
    _lifecycle = AppLifecycleListener(onResume: _refresh);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _stopWatching();
    super.dispose();
  }

  void _stopWatching() {
    _refreshTimer?.cancel();
    _directoryWatch?.cancel();
    _directoryWatch = null;
  }

  void _loadLocation() {
    _stopWatching();
    _entries = _read(_parts);
    if (_tree != null || (_isPublic && !_readsPublicFiles)) return;
    if (!FileSystemEntity.isWatchSupported) return;
    _directoryWatch = _currentDirectory(_parts).watch().listen(
      (event) {
        final destination = event is FileSystemMoveEvent
            ? event.destination
            : null;
        if (!_visibleName(_entryName(File(event.path))) &&
            (destination == null ||
                !_visibleName(_entryName(File(destination))))) {
          return;
        }
        _refreshTimer?.cancel();
        _refreshTimer = Timer(const Duration(milliseconds: 250), _refresh);
      },
      onError: (Object _) {
        // Some storage providers cannot be watched. Resume and pull to refresh still work.
      },
      cancelOnError: true,
    );
  }

  Future<void> _refresh() async {
    if (!mounted || _busy) return;
    final entries = _read(_parts);
    setState(() {
      _entries = entries;
    });
    try {
      await entries;
    } on Object {
      // The list displays read errors and allows retrying.
    }
  }

  Directory _currentDirectory(List<String> parts) =>
      Directory([_root.absolute.path, ...parts].join(Platform.pathSeparator));

  Future<Directory> _validatedDirectory(List<String> parts) async {
    final rootPath = await _root.resolveSymbolicLinks();
    final directory = _currentDirectory(parts);
    final resolved = await directory.resolveSymbolicLinks();
    final prefix = rootPath.endsWith(Platform.pathSeparator)
        ? rootPath
        : '$rootPath${Platform.pathSeparator}';
    if (resolved != rootPath && !resolved.startsWith(prefix)) {
      throw FileSystemException(appText('目录超出下载位置'), directory.path);
    }
    return directory;
  }

  Future<List<_DirectoryEntry>> _read(
    List<String> parts, {
    String? treeUri,
  }) async {
    final tree = treeUri ?? _tree;
    if (tree != null || (_isPublic && (!_readsPublicFiles || _pickingVideo))) {
      if (tree == null && _pickingVideo) {
        await (_videoAccess ??= _requestVideoAccess());
      }
      final List<Map<Object?, Object?>>? rows;
      try {
        rows = await androidDownloads
            .invokeListMethod<Map<Object?, Object?>>('listDownloadFolders', {
              'relative': parts.join('/'),
              'treeUri': tree,
              if (tree == null && _pickingVideo) 'includeVideos': true,
            });
      } on PlatformException {
        if (tree == null && _readsPublicFiles) return _readFiles(parts);
        rethrow;
      }
      DateTime? modified(Object? value) => value is int && value > 0
          ? DateTime.fromMillisecondsSinceEpoch(value)
          : null;
      final entries = [
        for (final row in rows ?? <Map<Object?, Object?>>[])
          if (row['name'] case final String name
              when tree != null ||
                  row['folder'] == false ||
                  isDownloadFolderName(name))
            _DirectoryEntry.shared(
              name,
              modified(row['modified']),
              row['uri'] as String?,
              folder: row['folder'] != false,
              size: row['size'] as int? ?? 0,
              readOnly: row['readOnly'] == true,
            ),
      ];
      if (tree == null) {
        if (_readsPublicFiles) {
          try {
            final local = await _readFiles(parts);
            final names = local.map((entry) => entry.name).toSet();
            entries.removeWhere((entry) => names.contains(entry.name));
            entries.addAll(local);
          } on FileSystemException {
            // The MediaStore entries remain available if direct access fails.
          }
        }
        final existing = entries.map((entry) => entry.name).toSet();
        for (final name in _draftPublicFolders[parts.join('/')] ?? <String>{}) {
          if (!existing.contains(name)) {
            entries.add(
              _DirectoryEntry.shared(name, null, null, folder: true, size: 0),
            );
          }
        }
      }
      return entries;
    }
    return _readFiles(parts);
  }

  Future<void> _requestVideoAccess() async {
    try {
      await androidDownloads.invokeMethod<void>('requestLocalVideoAccess');
    } on PlatformException {
      // Keep the app's own downloads available.
    } on MissingPluginException {
      // The platform may not provide a media permission picker.
    }
  }

  Future<List<_DirectoryEntry>> _readFiles(List<String> parts) async {
    if (parts.isEmpty && !await _root.exists()) return [];
    final directory = await _validatedDirectory(parts);
    final entries = <_DirectoryEntry>[];
    await for (final entity in directory.list(followLinks: false)) {
      if (!_visibleEntry(entity)) continue;
      final stat = await entity.stat();
      if ((stat.type == FileSystemEntityType.directory &&
              isDownloadFolderName(_entryName(entity))) ||
          stat.type == FileSystemEntityType.file) {
        entries.add(_DirectoryEntry.local(entity, _entryName(entity), stat));
      }
    }
    return entries;
  }

  void _changeLocation(VoidCallback update) {
    setState(() {
      update();
      _loadLocation();
    });
    widget.onVideoFolderChanged?.call(_selectionResult);
  }

  void _navigate(List<String> parts, {String? treeUri}) => _changeLocation(() {
    _selection.clear();
    _parts = parts;
    _treeTrail = [
      ..._treeTrail.take(parts.length + 1),
      if (treeUri != null) treeUri,
    ];
  });

  void _back() {
    if (_busy) return;
    if (_selection.isNotEmpty) {
      setState(_selection.clear);
      return;
    }
    if (_searching) {
      setState(() {
        _searching = false;
        _query = '';
      });
      return;
    }
    Navigator.pop(context);
  }

  Future<void> _copyPath() async {
    await Clipboard.setData(
      ClipboardData(
        text: _chosenFolder.label ?? _currentDirectory(_parts).path,
      ),
    );
    if (mounted) _message(appText('目录路径已复制'));
  }

  void _message(String message) => ScaffoldMessenger.of(
    context,
  ).showSnackBar(SnackBar(content: Text(message)));

  DownloadFolder get _chosenFolder => _tree == null
      ? DownloadFolder(relative: _parts.join('/'))
      : DownloadFolder(
          treeUri: _tree,
          label: [
            _authorizedFolder.label ?? appText('已授权文件夹'),
            ..._parts,
          ].join('/'),
        );

  DownloadDirectorySelection get _selectionResult =>
      (folder: _chosenFolder, publicStorage: _location != _StorageLocation.app);

  Future<void> _newFolder() async {
    if (_busy) return;
    final currentParts = _parts;
    var name = '';
    String? error;
    final confirmed = await showDialog<String>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (_, refresh) {
          void submit() {
            final value = name.trim();
            if (!isDownloadFolderName(value)) {
              refresh(() => error = appText('请输入有效的文件夹名称'));
              return;
            }
            Navigator.pop(dialogContext, value);
          }

          return AlertDialog(
            title: Text(appText('新建文件夹')),
            content: TextField(
              autofocus: true,
              textInputAction: TextInputAction.done,
              onChanged: (value) => name = value,
              onSubmitted: (_) => submit(),
              decoration: InputDecoration(
                labelText: appText('文件夹名称'),
                errorText: error,
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: Text(appText('取消')),
              ),
              FilledButton(onPressed: submit, child: Text(appText('创建'))),
            ],
          );
        },
      ),
    );
    if (!mounted || confirmed == null) return;
    setState(() => _creating = true);
    try {
      if (_isPublic && !_readsPublicFiles) {
        final entries = await _entries;
        if (!mounted || _parts != currentParts) return;
        if (entries.any((entry) => entry.name == confirmed)) {
          _message(appText('已经存在同名文件或文件夹'));
          return;
        }
        (_draftPublicFolders[currentParts.join('/')] ??= {}).add(confirmed);
        _navigate([...currentParts, confirmed]);
        _message(appText('首次保存下载文件时将创建此目录'));
        return;
      }
      if (_tree case final tree?) {
        await androidDownloads.invokeMethod<void>('createDownloadFolder', {
          'treeUri': tree,
          'name': confirmed,
        });
        if (mounted) _navigate(_parts);
        return;
      }
      if (!await _root.exists()) {
        await _root.create(recursive: true);
      }
      final parent = await _validatedDirectory(currentParts);
      final path = '${parent.path}${Platform.pathSeparator}$confirmed';
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        if (mounted) _message(appText('已经存在同名文件或文件夹'));
        return;
      }
      await createDownloadSubdirectory(parent, [confirmed]);
      if (mounted) _navigate(_isPublic ? [...currentParts, confirmed] : _parts);
    } on FileSystemException {
      if (mounted) _message(appText('无法创建文件夹'));
    } on PlatformException {
      if (mounted) _message(appText('无法创建文件夹'));
    } finally {
      if (mounted) setState(() => _creating = false);
    }
  }

  Future<void> _jumpToFolder() async {
    if (_busy) return;
    final root = _root.absolute.path;
    var target = _parts.join('/');
    final path = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(appText('跳转到文件夹')),
        content: TextFormField(
          initialValue: target,
          autofocus: true,
          onChanged: (value) => target = value,
          onFieldSubmitted: (value) => Navigator.pop(dialogContext, value),
          decoration: InputDecoration(
            labelText: appText('相对路径'),
            helperText: appText('留空返回当前存储位置的根目录'),
            prefixIcon: Icon(Icons.folder_outlined),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(appText('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, target),
            child: Text(appText('前往')),
          ),
        ],
      ),
    );
    if (!mounted || path == null) return;
    var relative = path.trim().replaceAll('\\', '/');
    final normalizedRoot = root.replaceAll('\\', '/');
    if (_tree == null && relative == normalizedRoot) relative = '';
    if (_tree == null && relative.startsWith('$normalizedRoot/')) {
      relative = relative.substring(normalizedRoot.length + 1);
    }
    final parts = relative.split('/');
    if (relative.isEmpty) parts.clear();
    if (!parts.every(isDownloadFolderName)) {
      _message(appText('请输入当前存储位置下的有效文件夹路径'));
      return;
    }
    try {
      final trail = [if (_treeTrail.firstOrNull case final tree?) tree];
      for (var i = 0; i < parts.length; i++) {
        final entries = await _read(
          parts.take(i).toList(),
          treeUri: trail.lastOrNull,
        );
        final entry = entries
            .where((entry) => entry.folder && entry.name == parts[i])
            .firstOrNull;
        if (entry == null) throw FileSystemException(appText('找不到文件夹'));
        if (entry.treeUri case final tree?) trail.add(tree);
      }
      if (!mounted) return;
      _changeLocation(() {
        _selection.clear();
        _parts = parts;
        _treeTrail = trail;
      });
    } on FileSystemException {
      if (mounted) _message(appText('找不到文件夹或无权访问'));
    } on PlatformException {
      if (mounted) _message(appText('找不到文件夹或无权访问'));
    }
  }

  Widget _breadcrumbs(ColorScheme colors) => Container(
    width: double.infinity,
    margin: const EdgeInsets.fromLTRB(16, 8, 16, 10),
    decoration: BoxDecoration(
      color: colors.surfaceContainerLow,
      borderRadius: BorderRadius.circular(12),
    ),
    child: SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Row(
        children: [
          TextButton(
            onPressed: _parts.isEmpty ? _jumpToFolder : () => _navigate([]),
            child: Text(_rootLabel),
          ),
          for (var index = 0; index < _parts.length; index++) ...[
            Icon(
              Icons.chevron_right_rounded,
              size: 16,
              color: colors.onSurfaceVariant,
            ),
            TextButton(
              onPressed: index == _parts.length - 1
                  ? _jumpToFolder
                  : () => _navigate(_parts.sublist(0, index + 1)),
              child: Text(_parts[index]),
            ),
          ],
        ],
      ),
    ),
  );

  void _switchLocation(_StorageLocation location) {
    if (_busy || _location == location) return;
    _changeLocation(() {
      _location = location;
      _parts = [];
      _selection.clear();
      _query = '';
      _searching = false;
      _treeTrail = [
        if (location == _StorageLocation.authorized) _authorizedFolder.treeUri!,
      ];
    });
  }

  Future<void> _browseVideoFolder() async {
    try {
      final folder = await androidDownloads.invokeMapMethod<String, String>(
        'pickLocalVideoFolder',
      );
      if (!mounted || folder == null) return;
      final uri = folder['uri'];
      if (uri == null) return;
      _changeLocation(() {
        _authorizedFolder = DownloadFolder(
          treeUri: uri,
          label: folder['label'],
        );
        _location = _StorageLocation.authorized;
        _parts = [];
        _treeTrail = [uri];
        _query = '';
        _searching = false;
      });
    } on PlatformException {
      if (mounted) _message(appText('无法打开文件夹'));
    }
  }

  Future<void> _openEntry(_DirectoryEntry entry, {bool share = false}) async {
    if (widget.onPlayVideo case final play?
        when !share && isPlaylistVideo(entry.name)) {
      await _runVideoAction(entry, play);
      return;
    }
    try {
      if (entry.entity case final File file) {
        if (!share && widget.onOpenFile != null) {
          await widget.onOpenFile!(file.path);
        } else {
          await androidDownloads.invokeMethod<void>(
            share ? 'shareDownload' : 'openDownload',
            {'path': file.path},
          );
        }
      } else if (entry.treeUri case final uri?) {
        await androidDownloads.invokeMethod<void>('openStorageDocument', {
          'uri': uri,
          'name': entry.name,
          'share': share,
        });
      }
    } on PlatformException {
      if (mounted) _message(share ? appText('无法分享文件') : appText('无法打开文件'));
    }
  }

  Future<void> _runVideoAction(
    _DirectoryEntry entry,
    DirectoryVideoAction action,
  ) async {
    final source = entry.source;
    if (source == null || _busy) return;
    setState(() => _managing = true);
    try {
      final documents = entry.treeUri == null
          ? null
          : [
              for (final sibling in await _entries)
                if (sibling.treeUri case final uri?
                    when !sibling.folder && isPlaylistVideo(sibling.name))
                  (path: uri, name: sibling.name),
            ];
      if (mounted) await action(source, entry.name, documents);
    } on PlatformException {
      if (mounted) _message(appText('无法打开此视频'));
    } finally {
      if (mounted) {
        setState(() => _managing = false);
        await _refresh();
      }
    }
  }

  Future<void> _details(_DirectoryEntry entry) => showStorageDetails(
    context,
    title: appText('详细信息'),
    name: entry.name,
    location: _chosenFolder.label ?? _currentDirectory(_parts).path,
    size: entry.folder ? null : entry.size,
    modified: entry.modified,
  );

  Future<void> _manageEntries(
    List<_DirectoryEntry> entries,
    String operation, {
    String? name,
    String? sourceParent,
    Directory? sourceRoot,
  }) async {
    if (_busy) return;
    final failed = <_DirectoryEntry>[];
    final changes = <StorageEntryChange>[];
    var needsVideoFolder = false;
    final isTransfer = operation == 'move' || operation == 'copy';
    setState(() => _managing = true);
    try {
      final destination = isTransfer && entries.first.entity != null
          ? await _validatedDirectory(_parts)
          : null;
      for (final entry in entries) {
        try {
          String? updatedSource;
          StorageEntryChange? resolvedChange;
          final source = entry.source!;
          final localPath =
              entry.entity?.path ??
              primaryDocumentPath(source, widget.publicDirectory?.path);
          final localEntry = localPath == null
              ? null
              : (entry.folder ? Directory(localPath) : File(localPath));
          if (localEntry != null && widget.isInUse?.call(localEntry) == true) {
            throw FileSystemException(appText('文件正在下载'), localPath);
          }
          if (operation == 'move' &&
              localEntry is File &&
              await OfflineHlsVideo.open(localEntry) != null) {
            needsVideoFolder = true;
            failed.add(entry);
            continue;
          }
          if (entry.entity case final entity?) {
            final resolvedSource = await entity.resolveSymbolicLinks();
            final files = StorageFileOperations(sourceRoot ?? _root);
            FileSystemEntity? updated;
            switch (operation) {
              case 'rename':
                updated = await files.rename(entity, name!);
                updatedSource = File.fromUri(
                  entity.parent.uri.resolve(Uri.encodeComponent(name)),
                ).path;
              case 'delete':
                await files.delete(entity);
              case 'copy':
              case 'move':
                updated = await files.transfer(
                  entity,
                  destination!,
                  entry.name,
                  move: operation == 'move',
                );
                updatedSource = File.fromUri(
                  destination.uri.resolve(Uri.encodeComponent(entry.name)),
                ).path;
            }
            if (resolvedSource != source) {
              resolvedChange = StorageEntryChange(
                resolvedSource,
                updated?.path,
                folder: entry.folder,
              );
            }
          } else {
            updatedSource = await androidDownloads
                .invokeMethod<String>('manageStorageDocument', {
                  'uri': entry.treeUri,
                  'operation': operation,
                  'name': name ?? entry.name,
                  'sourceParent': sourceParent,
                  'destination': isTransfer ? _tree : null,
                  'relative': isTransfer && _isPublic ? _parts.join('/') : null,
                });
          }
          if (operation != 'copy') {
            changes.add(
              StorageEntryChange(source, updatedSource, folder: entry.folder),
            );
            if (resolvedChange != null) changes.add(resolvedChange);
            if (localPath != null && localPath != source) {
              final updatedPath = updatedSource == null
                  ? null
                  : primaryDocumentPath(
                      updatedSource,
                      widget.publicDirectory?.path,
                    );
              if (operation == 'delete' || updatedPath != null) {
                changes.add(
                  StorageEntryChange(
                    localPath,
                    updatedPath,
                    folder: entry.folder,
                  ),
                );
              }
            }
          }
        } on FileSystemException {
          failed.add(entry);
        } on PlatformException {
          failed.add(entry);
        }
      }
    } on FileSystemException {
      failed.addAll(entries);
    } finally {
      if (changes.isNotEmpty) await widget.onStorageChanged?.call(changes);
      if (mounted) {
        final transfer = _transfer;
        setState(() {
          _managing = false;
          _selection.clear();
          _entries = _read(_parts);
          if (isTransfer && transfer != null) {
            _transfer = failed.isEmpty
                ? null
                : (
                    entries: failed,
                    location: transfer.location,
                    root: transfer.root,
                    tree: transfer.tree,
                    move: transfer.move,
                  );
          }
        });
        final completed = entries.length - failed.length;
        _message(
          needsVideoFolder
              ? appText('已完成 {0} 项。请移动整个视频文件夹，以保留播放所需的分片。', [completed])
              : failed.isEmpty
              ? appText('已完成 {0} 项', [entries.length])
              : appText('已完成 {0} 项，{1} 项失败。请检查文件是否正在使用或目标是否有同名项目。', [
                  completed,
                  failed.length,
                ]),
        );
      }
    }
  }

  Future<void> _runAction(
    _FileAction action,
    List<_DirectoryEntry> entries,
  ) async {
    if (_busy) return;
    final entry = entries.first;
    switch (action) {
      case _FileAction.cast:
        if (widget.onCastVideo case final cast?) {
          await _runVideoAction(entry, cast);
        }
      case _FileAction.quickTransfer:
        widget.onAddToQuickTransfer?.call(
          context,
          entries.map((entry) => entry.source!).toList(),
        );
      case _FileAction.details:
        await _details(entry);
      case _FileAction.share:
        await _openEntry(entry, share: true);
      case _FileAction.copy:
      case _FileAction.move:
        setState(() {
          _transfer = (
            entries: entries,
            location: _location,
            root: _root,
            tree: _tree,
            move: action == _FileAction.move,
          );
          _selection.clear();
        });
        _message(appText('进入目标文件夹后点「粘贴」'));
      case _FileAction.rename:
        final name = await showStorageRenameDialog(context, entry.name);
        if (mounted && name != null && name != entry.name) {
          await _manageEntries(
            entries,
            'rename',
            name: name,
            sourceParent: _tree,
          );
        }
      case _FileAction.delete:
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text(appText('永久删除')),
            content: Text(
              entries.length == 1
                  ? appText('删除「{0}」？文件夹内的内容也会被删除。', [entry.name])
                  : appText('删除所选的 {0} 项及其子文件？', [entries.length]),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: Text(appText('取消')),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: Text(appText('删除')),
              ),
            ],
          ),
        );
        if (mounted && confirmed == true) {
          await _manageEntries(entries, 'delete');
        }
    }
  }

  void _paste() {
    final transfer = _transfer;
    if (transfer == null || _busy) return;
    if (transfer.location != _location) {
      _message(appText('请选择同一存储位置下的目标文件夹'));
      return;
    }
    _manageEntries(
      transfer.entries,
      transfer.move ? 'move' : 'copy',
      sourceParent: transfer.tree,
      sourceRoot: transfer.root,
    );
  }

  void _toggleSelection(_DirectoryEntry entry) {
    if (_busy || !entry.canManage) return;
    setState(() {
      if (_selection.remove(entry.key) == null) _selection[entry.key] = entry;
    });
  }

  Future<void> _selectAll() async {
    final listing = _entries;
    try {
      final entries = await listing;
      if (!mounted || _busy || !identical(listing, _entries)) return;
      setState(() {
        for (final entry in entries.where(_matchesQuery)) {
          if (entry.canManage) _selection[entry.key] = entry;
        }
      });
    } on FileSystemException {
      if (mounted) _message(appText('无法读取目录'));
    } on PlatformException {
      if (mounted) _message(appText('无法读取目录'));
    }
  }

  bool _matchesQuery(_DirectoryEntry entry) =>
      entry.name.toLowerCase().contains(_query.trim().toLowerCase());

  List<PopupMenuEntry<_FileAction>> _actions(List<_DirectoryEntry> entries) {
    final single = entries.length == 1 ? entries.single : null;
    final canManage = entries.every((entry) => entry.canManage);
    final canCast =
        widget.onCastVideo != null &&
        single != null &&
        !single.folder &&
        single.source != null &&
        isPlaylistVideo(single.name);
    final canQuickTransfer =
        widget.onAddToQuickTransfer != null &&
        entries.every((entry) => !entry.folder && entry.canManage);
    PopupMenuItem<_FileAction> item(
      _FileAction action,
      String label,
      IconData icon,
    ) => fileActionMenuItem(action, appText(label), icon);
    return [
      if (canCast) item(_FileAction.cast, '投屏到电视', Icons.cast),
      if (canQuickTransfer)
        item(_FileAction.quickTransfer, '添加到快传', Icons.bolt_rounded),
      if (canCast || canQuickTransfer) const PopupMenuDivider(height: 6),
      if (canManage) ...[
        item(_FileAction.copy, '复制', Icons.copy_outlined),
        item(_FileAction.move, '移动', Icons.drive_file_move_outlined),
        if (single != null)
          item(_FileAction.rename, '重命名', Icons.edit_outlined),
        if (single?.folder == false)
          item(_FileAction.share, '分享', Icons.share_outlined),
      ],
      if (single != null) item(_FileAction.details, '详细信息', Icons.info_outline),
      if (canManage) ...[
        const PopupMenuDivider(height: 6),
        item(_FileAction.delete, '删除', Icons.delete_outline),
      ],
    ];
  }

  Widget _actionMenu(String tooltip, List<_DirectoryEntry> entries) =>
      PopupMenuButton<_FileAction>(
        tooltip: tooltip,
        enabled: !_busy,
        color: Theme.of(context).colorScheme.surface,
        surfaceTintColor: Colors.transparent,
        shape: fileActionMenuShape,
        itemBuilder: (_) => _actions(entries),
        onSelected: (action) => _runAction(action, entries),
      );

  Widget _entryTile(_DirectoryEntry entry, ColorScheme colors) {
    final time = entry.modified;
    final date = time == null
        ? (entry.folder ? appText('文件夹') : appText('文件'))
        : '${time.year}-${time.month.toString().padLeft(2, '0')}-${time.day.toString().padLeft(2, '0')}';
    return ListTile(
      selected: _selection.containsKey(entry.key),
      leading: _selection.isNotEmpty
          ? Checkbox(
              value: _selection.containsKey(entry.key),
              onChanged: _busy || !entry.canManage
                  ? null
                  : (_) => _toggleSelection(entry),
            )
          : fileIconTile(
              colors,
              entry.folder ? 'folder' : fileIconForName(entry.name),
              warm: entry.folder,
            ),
      title: Text(entry.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: entry.folder && entry.entity != null
          ? FutureBuilder<int?>(
              future: entry.childCount,
              builder: (_, snapshot) => Text(
                snapshot.data == null
                    ? date
                    : appText('{0} · {1} 项', [date, snapshot.data]),
              ),
            )
          : Text(
              entry.folder
                  ? date
                  : '$date · ${formatTransferBytes(entry.size)}',
            ),
      trailing: _selection.isNotEmpty
          ? null
          : _actionMenu(appText('操作 {0}', [entry.name]), [entry]),
      onLongPress: _pickingVideo ? null : () => _toggleSelection(entry),
      onTap: _busy
          ? null
          : _selection.isNotEmpty
          ? () => _toggleSelection(entry)
          : entry.folder
          ? () => _navigate([..._parts, entry.name], treeUri: entry.treeUri)
          : entry.source != null
          ? () => _openEntry(entry)
          : null,
    );
  }

  Widget _listing(ColorScheme colors) => FutureBuilder<List<_DirectoryEntry>>(
    key: ValueKey((_location, _parts.join('/'), _tree)),
    future: _entries,
    builder: (_, snapshot) {
      if (snapshot.connectionState != ConnectionState.done &&
          !snapshot.hasData) {
        return const Center(child: CircularProgressIndicator());
      }
      if (snapshot.hasError) {
        return Center(
          child: TextButton.icon(
            onPressed: _refresh,
            icon: const Icon(Icons.refresh_rounded),
            label: Text(appText('无法读取目录，点击重试')),
          ),
        );
      }
      final entries = (snapshot.data ?? const <_DirectoryEntry>[])
          .where(
            (entry) =>
                !_pickingVideo || entry.folder || isPlaylistVideo(entry.name),
          )
          .where(_matchesQuery)
          .toList();
      entries.sort((a, b) {
        if (a.folder != b.folder) return a.folder ? -1 : 1;
        if (_order == _FolderOrder.recent) {
          final byDate = (b.modified?.millisecondsSinceEpoch ?? 0).compareTo(
            a.modified?.millisecondsSinceEpoch ?? 0,
          );
          if (byDate != 0) return byDate;
        }
        if (_order == _FolderOrder.size && !a.folder) {
          final bySize = b.size.compareTo(a.size);
          if (bySize != 0) return bySize;
        }
        final byName = a.name.toLowerCase().compareTo(b.name.toLowerCase());
        return _order == _FolderOrder.reverseName ? -byName : byName;
      });
      return RefreshIndicator(
        onRefresh: _refresh,
        child: CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            if (entries.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: Text(
                      _query.trim().isNotEmpty
                          ? appText('当前目录没有匹配的文件或文件夹')
                          : _pickingVideo
                          ? appText('此目录没有可播放的视频')
                          : _isPublic
                          ? appText('暂无应用可见的文件。其他应用保存的文件可能不会显示。')
                          : appText('此目录为空'),
                      textAlign: TextAlign.center,
                    ),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                sliver: SliverList.separated(
                  itemCount: entries.length,
                  separatorBuilder: (_, _) =>
                      const Divider(height: 1, indent: 68, endIndent: 8),
                  itemBuilder: (_, index) => _entryTile(entries[index], colors),
                ),
              ),
          ],
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    final colors = Theme.of(context).colorScheme;
    final selecting = _selection.isNotEmpty;
    final transfer = _transfer;
    final locations = [
      if (!widget.publicOnly) _StorageLocation.app,
      if (widget.publicDirectory != null) _StorageLocation.phone,
      if (_authorizedFolder.treeUri != null) _StorageLocation.authorized,
    ];
    return PopScope<DownloadDirectorySelection>(
      canPop: !_busy && !selecting && !_searching,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: Scaffold(
        backgroundColor: colors.surface,
        appBar: AppBar(
          title: Text(
            _pickingVideo
                ? appText('本地播放')
                : selecting
                ? appText('已选 {0} 项', [_selection.length])
                : appText('手机存储'),
          ),
          centerTitle: true,
          leading: BackButton(onPressed: _back),
          actions: [
            if (selecting) ...[
              IconButton(
                tooltip: appText('全选当前列表'),
                onPressed: _busy ? null : _selectAll,
                icon: const Icon(Icons.select_all_rounded),
              ),
              _actionMenu(appText('所选项目操作'), _selection.values.toList()),
            ] else ...[
              if (locations.length > 1)
                PopupMenuButton<_StorageLocation>(
                  tooltip: appText('存储位置'),
                  enabled: !_busy,
                  position: PopupMenuPosition.under,
                  icon: const Icon(Icons.storage_outlined),
                  color: colors.surface,
                  surfaceTintColor: Colors.transparent,
                  shape: fileActionMenuShape,
                  itemBuilder: (_) => [
                    for (final location in locations)
                      fileActionMenuItem(
                        location,
                        location.label,
                        location.icon,
                        selected: location == _location,
                      ),
                  ],
                  onSelected: _switchLocation,
                ),
              IconButton(
                tooltip: appText('搜索当前目录'),
                onPressed: _busy
                    ? null
                    : () => setState(() {
                        _searching = !_searching;
                        _query = '';
                      }),
                icon: Icon(_searching ? Icons.search_off : Icons.search),
              ),
              IconButton(
                tooltip: appText('复制目录路径'),
                onPressed: _busy ? null : _copyPath,
                icon: const Icon(Icons.content_copy_outlined),
              ),
            ],
          ],
        ),
        body: SafeArea(
          top: false,
          bottom: false,
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(
                    child: IgnorePointer(
                      ignoring: _busy,
                      child: _breadcrumbs(colors),
                    ),
                  ),
                  IconButton(
                    tooltip: appText('跳转到文件夹'),
                    onPressed: _busy ? null : _jumpToFolder,
                    icon: const Icon(Icons.edit_location_alt_outlined),
                  ),
                  const SizedBox(width: 8),
                ],
              ),
              if (_searching)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: TextField(
                    autofocus: true,
                    onChanged: (value) => setState(() => _query = value),
                    decoration: InputDecoration(
                      labelText: appText('搜索当前目录'),
                      prefixIcon: Icon(Icons.search),
                    ),
                  ),
                ),
              if (_busy) const LinearProgressIndicator(),
              Expanded(child: _listing(colors)),
            ],
          ),
        ),
        bottomNavigationBar: ColoredBox(
          color: colors.surfaceContainerLow,
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  if (!_pickingVideo)
                    IconButton(
                      tooltip: appText('新建文件夹'),
                      onPressed: _busy ? null : _newFolder,
                      icon: const Icon(Icons.create_new_folder_outlined),
                    ),
                  PopupMenuButton<_FolderOrder>(
                    tooltip: appText('排序'),
                    enabled: !_busy,
                    icon: const Icon(Icons.sort_rounded),
                    color: colors.surface,
                    surfaceTintColor: Colors.transparent,
                    shape: fileActionMenuShape,
                    onSelected: (order) => setState(() => _order = order),
                    itemBuilder: (_) => [
                      for (final order in _FolderOrder.values)
                        fileActionMenuItem(
                          order,
                          order.label,
                          order.icon,
                          selected: order == _order,
                        ),
                    ],
                  ),
                  if (transfer != null) ...[
                    IconButton(
                      tooltip: appText('取消粘贴'),
                      onPressed: _busy
                          ? null
                          : () => setState(() => _transfer = null),
                      icon: const Icon(Icons.close),
                    ),
                    FilledButton(
                      onPressed: _busy ? null : _paste,
                      child: Text(
                        appText('粘贴 {0} 项', [transfer.entries.length]),
                      ),
                    ),
                  ] else if (_pickingVideo) ...[
                    TextButton.icon(
                      onPressed: _busy ? null : _browseVideoFolder,
                      icon: const Icon(Icons.drive_folder_upload_outlined),
                      label: Text(appText('打开文件夹')),
                    ),
                    TextButton.icon(
                      onPressed: _busy ? null : widget.onBrowseOtherVideos,
                      icon: const Icon(Icons.folder_open_outlined),
                      label: Text(appText('其他位置')),
                    ),
                  ] else if (widget.selectFolder)
                    FilledButton(
                      onPressed: _busy
                          ? null
                          : () => Navigator.pop(context, _selectionResult),
                      child: Text(appText('使用此文件夹')),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Future<String?> showStorageRenameDialog(
  BuildContext context,
  String initialName, {
  String extension = '',
  String? description,
}) {
  var name = initialName;
  String? error;
  return showDialog<String>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (_, refresh) {
        void submit() {
          final value = name.trim();
          if (!isDownloadFolderName(value)) {
            refresh(() => error = appText('请输入有效名称'));
            return;
          }
          Navigator.pop(
            dialogContext,
            value.toLowerCase().endsWith(extension.toLowerCase())
                ? value
                : '$value$extension',
          );
        }

        return AlertDialog(
          title: Text(appText('重命名')),
          content: TextFormField(
            initialValue: initialName,
            autofocus: true,
            onChanged: (value) => name = value,
            onFieldSubmitted: (_) => submit(),
            decoration: InputDecoration(
              labelText: appText('名称'),
              suffixText: extension.isEmpty ? null : extension,
              helperText: description,
              errorText: error,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(appText('取消')),
            ),
            FilledButton(onPressed: submit, child: Text(appText('保存'))),
          ],
        );
      },
    ),
  );
}

Future<void> showStorageDetails(
  BuildContext context, {
  required String title,
  required String name,
  required String location,
  required int? size,
  DateTime? modified,
}) => showDialog<void>(
  context: context,
  builder: (dialogContext) => AlertDialog(
    title: Text(title),
    scrollable: true,
    content: SelectableText(
      [
        name,
        size == null
            ? appText('文件夹')
            : appText('大小 {0}', [formatTransferBytes(size)]),
        if (modified != null)
          appText('修改时间 {0}', [modified.toLocal().toString().split('.').first]),
        appText('位置 {0}', [location]),
      ].join('\n'),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(dialogContext),
        child: Text(appText('关闭')),
      ),
    ],
  ),
);
