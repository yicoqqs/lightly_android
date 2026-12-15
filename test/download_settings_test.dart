import 'dart:convert';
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

  test('a conditional save writes only fields changed by the user', () {
    final directory = Directory.systemTemp.createTempSync('download-settings-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File.fromUri(directory.uri.resolve('settings.json'))
      ..writeAsStringSync(
        '{"connections":777,"taskLimit":3,"futureSetting":true}',
      );
    final store = DownloadSettingsStore(file);
    final snapshot = store.readForUpdate(DownloadSettings.defaults());
    expect(
      store.saveIfUnchanged(snapshot, snapshot.settings.copyWith(taskLimit: 5)),
      isTrue,
    );
    expect(jsonDecode(file.readAsStringSync()), {
      'connections': 777,
      'taskLimit': 5,
      'futureSetting': true,
    });
  });

  test(
    'a repair cannot overwrite settings saved after a malformed snapshot',
    () {
      final directory = Directory.systemTemp.createTempSync(
        'download-settings-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File.fromUri(directory.uri.resolve('settings.json'))
        ..writeAsStringSync('{broken');
      final store = DownloadSettingsStore(file);
      final fallback = DownloadSettings(
        directory: directory.path,
        connections: 8,
      );
      final snapshot = store.readForUpdate(fallback);
      expect(snapshot.settings, same(fallback));
      store.save(fallback.copyWith(connections: 16));
      expect(store.saveIfUnchanged(snapshot, fallback), isFalse);
      expect(store.load().connections, 16);

      file.writeAsStringSync('{broken');
      final repair = store.readForUpdate(fallback);
      expect(store.saveIfUnchanged(repair, fallback), isTrue);
      expect(store.load().connections, 8);
    },
  );
}
