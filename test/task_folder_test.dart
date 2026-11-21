import 'dart:io';

import 'package:lightly_android/task_folder.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('creates nested download folders within the destination', () async {
    final root = Directory.systemTemp.createTempSync('clear_download_tree_');
    addTearDown(() => root.deleteSync(recursive: true));
    final folder = await createDownloadSubdirectory(root, [
      '资料',
      '../外部',
      'NUL',
    ]);
    expect(folder.existsSync(), isTrue);
    expect(
      folder.path,
      [
        await root.resolveSymbolicLinks(),
        '资料',
        '.._外部',
        '_NUL',
      ].join(Platform.pathSeparator),
    );
  });
}
