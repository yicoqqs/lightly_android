import 'dart:io';
import 'app_language.dart';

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

  Future<void> transfer(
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
      await source.rename(target);
      return;
    }

    final staging = await parent.createTemp('.lightly-copy-');
    try {
      final stagedPath = '${staging.path}${Platform.pathSeparator}item';
      final staged = await _copy(source, stagedPath);
      await staged.rename(_unusedPath(parent, name));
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
