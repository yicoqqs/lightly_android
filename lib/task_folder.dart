import 'dart:io';
import 'app_language.dart';

Future<Directory> createDownloadSubdirectory(
  Directory root,
  List<String> folders,
) async {
  final resolvedRoot = await root.resolveSymbolicLinks();
  final separator = Platform.pathSeparator;
  String normalize(String path) =>
      Platform.isWindows ? path.toLowerCase() : path;
  final rootPrefix = normalize(
    resolvedRoot.endsWith(separator) ? resolvedRoot : '$resolvedRoot$separator',
  );
  var current = resolvedRoot;
  for (final folder in folders) {
    var name = folder
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_')
        .replaceFirst(RegExp(r'[ .]+$'), '');
    if (name.isEmpty) name = '_';
    if (RegExp(
      r'^(?:CON|PRN|AUX|NUL|COM[0-9¹²³]|LPT[0-9¹²³]) *(?:\.|$)',
      caseSensitive: false,
    ).hasMatch(name)) {
      name = '_$name';
    }
    final child = Directory(
      '${current.endsWith(separator) ? current : '$current$separator'}$name',
    );
    await child.create();
    current = await child.resolveSymbolicLinks();
    if (!normalize(current).startsWith(rootPrefix)) {
      throw FileSystemException(appText('目录指向下载位置之外'), child.path);
    }
  }
  return Directory(current);
}
