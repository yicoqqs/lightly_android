import 'dart:io';

import 'package:lightly_android/download_settings.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('download settings survive disk reload', () {
    final directory = Directory.systemTemp.createTempSync(
      'clear_download_settings_',
    );
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File(
      '${directory.path}${Platform.pathSeparator}settings.json',
    );
    final store = DownloadSettingsStore(file);
    store.save(DownloadSettings(directory: directory.path, connections: 4));
    store.save(
      DownloadSettings(
        directory: directory.path,
        connections: 256,
        taskLimit: 50,
      ),
    );
    final reopened = DownloadSettingsStore(file).load();
    expect(reopened.directory, directory.path);
    expect(reopened.connections, 256);
    expect(reopened.taskLimit, 50);
    final invalid = DownloadSettings.fromJson({
      ...reopened.toJson(),
      'connections': 257,
      'taskLimit': 51,
    });
    expect(invalid.connections, DownloadSettings.defaults().connections);
    expect(invalid.taskLimit, DownloadSettings.defaults().taskLimit);
  });

  test('download directory must be absolute', () {
    expect(isValidDownloadDirectory('relative/folder'), isFalse);
    expect(isValidDownloadDirectory(Directory.systemTemp.path), isTrue);
  });
}
