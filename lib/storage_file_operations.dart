import 'dart:io';
import 'app_language.dart';

/// Resolves the primary-storage document URIs also exposed as local files.
String? primaryDocumentPath(String source, String? publicDownloads) {
  final uri = Uri.tryParse(source);
  if (publicDownloads == null ||
      uri?.scheme != 'content' ||
      uri?.authority != 'com.android.externalstorage.documents') {
    return null;
  }
  final segments = uri!.pathSegments;
  if (segments.length < 2 || segments[segments.length - 2] != 'document') {
    return null;
  }
  final id = segments.last;
  if (!id.startsWith('primary:')) return null;
  final parts = id.substring('primary:'.length).split('/');
  if (parts.any(
    (part) =>
        part.isEmpty ||
        part == '.' ||
        part == '..' ||
        part.contains('\\') ||
        part.contains('\x00'),
  )) {
    return null;
  }
  return File.fromUri(
    Directory(
      publicDownloads,
    ).parent.uri.resolve(parts.map(Uri.encodeComponent).join('/')),
  ).path;
}

class StorageEntryChange {
  const StorageEntryChange(
    this.source,
    this.destination, {
    required this.folder,
  });

  final String source;
  final String? destination;
  final bool folder;

  /// Returns the original value for unaffected paths and null for deletions.
  String? apply(String path) {
    if (path == source) return destination;
    if (folder &&
        Uri.tryParse(source)?.authority ==
            'com.android.externalstorage.documents') {
      final from = Uri.parse(source);
      final candidate = Uri.tryParse(path);
      if (candidate?.authority == from.authority &&
          candidate!.pathSegments.isNotEmpty &&
          from.pathSegments.isNotEmpty) {
        final prefix = '${from.pathSegments.last}/';
        final id = candidate.pathSegments.last;
        if (id.startsWith(prefix)) {
          if (destination == null) return null;
          final target = Uri.parse(destination!);
          return target
              .replace(
                pathSegments: [
                  ...target.pathSegments.take(target.pathSegments.length - 1),
                  '${target.pathSegments.last}/${id.substring(prefix.length)}',
                ],
              )
              .toString();
        }
      }
    }
    if (!File(path).isAbsolute || !File(source).isAbsolute) return path;
    final from = File(source).absolute.uri.normalizePath();
    final candidate = File(path).absolute.uri.normalizePath();
    String key(String value) =>
        Platform.isWindows ? value.toLowerCase() : value;
    if (key(from.path) == key(candidate.path)) return destination;
    final prefix = '${from.path}/';
    if (!folder || !key(candidate.path).startsWith(key(prefix))) return path;
    if (destination == null) return null;
    return File.fromUri(
      Directory(
        destination!,
      ).absolute.uri.resolve(candidate.path.substring(prefix.length)),
    ).path;
  }
}

class StorageFileOperations {
  const StorageFileOperations(this.root);

  final Directory root;

  bool _inside(String path, String rootPath) => path.startsWith(
    rootPath.endsWith(Platform.pathSeparator)
        ? rootPath
        : '$rootPath${Platform.pathSeparator}',
  );

  Future<FileSystemEntity> _verifiedEntry(FileSystemEntity entry) async {
    final rootPath = await root.resolveSymbolicLinks();
    final actual = await FileSystemEntity.type(entry.path, followLinks: false);
    final resolved = await entry.resolveSymbolicLinks();
    if (!_inside(resolved, rootPath)) {
      throw FileSystemException(appText('文件超出存储位置'), entry.path);
    }
    if (entry is Directory && actual == FileSystemEntityType.directory) {
      return Directory(resolved);
    }
    if (entry is File && actual == FileSystemEntityType.file) {
      return File(resolved);
    }
    throw FileSystemException(appText('文件已移动或不可访问'), entry.path);
  }

  String _unusedPath(Directory parent, String name) {
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name.contains(RegExp(r'[/\\\x00]'))) {
      throw FileSystemException(appText('无效文件名'), name);
    }
    final path = '${parent.path}${Platform.pathSeparator}$name';
    if (FileSystemEntity.typeSync(path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw FileSystemException(appText('目标位置已有同名项目'), path);
    }
    return path;
  }

  Future<FileSystemEntity> rename(FileSystemEntity entry, String name) async {
    final source = await _verifiedEntry(entry);
    return source.renameSync(_unusedPath(source.parent, name));
  }

  Future<void> delete(FileSystemEntity entry) async {
    final source = await _verifiedEntry(entry);
    await source.delete(recursive: source is Directory);
  }

  Future<FileSystemEntity> transfer(
    FileSystemEntity entry,
    Directory destination,
    String name, {
    required bool move,
  }) async {
    final source = await _verifiedEntry(entry);
    final parent = Directory(await destination.resolveSymbolicLinks());
    final rootPath = await root.resolveSymbolicLinks();
    if (parent.path != rootPath && !_inside(parent.path, rootPath)) {
      throw FileSystemException(appText('目标超出存储位置'), parent.path);
    }
    final target = _unusedPath(parent, name);
    if (source is Directory && _inside(target, source.path)) {
      throw FileSystemException(appText('不能放入文件夹自身的子目录'), target);
    }
    if (move) {
      return source.rename(target);
    }

    final staging = await parent.createTemp('.lightly-copy-');
    try {
      final stagedPath = '${staging.path}${Platform.pathSeparator}item';
      final staged = await _copy(source, stagedPath);
      return await staged.rename(_unusedPath(parent, name));
    } finally {
      await staging.delete(recursive: true);
    }
  }

  Future<FileSystemEntity> _copy(FileSystemEntity source, String target) async {
    if (source is File) return source.copy(target);
    final folder = await Directory(target).create();
    await for (final child in (source as Directory).list(followLinks: false)) {
      if (child is Link) {
        throw FileSystemException(appText('文件夹内含符号链接'), child.path);
      }
      final name = child.uri.pathSegments.lastWhere((part) => part.isNotEmpty);
      await _copy(child, '${folder.path}${Platform.pathSeparator}$name');
    }
    return folder;
  }
}
