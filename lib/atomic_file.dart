import 'dart:io';

/// Replaces a file after flushing its new contents to a sibling file.
/// Callers coordinate concurrent writes to the same target.
void replaceFileContentsSync(File target, String contents) {
  final temporary = File('${target.path}.tmp');
  temporary.writeAsStringSync(contents, flush: true);
  temporary.renameSync(target.path);
}
