import 'dart:io';

import 'package:lightly_android/main.dart' show DownloadTask;
import 'package:lightly_android/task_history.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('playback position survives completion and history reload', () async {
    final store = TaskHistoryStore.memory();
    final original = DownloadTask.fromRecord({
      'source': 'https://example.com/video.mp4',
      'state': 'active',
    });
    expect(original.playbackPositionMs, 0);
    original.playbackPositionMs = 43210;
    await store.save([original.toRecord()]);
    final completed = DownloadTask.fromRecord(store.load().single)
      ..state = 'complete'
      ..outputPath = 'video.mp4';
    expect(completed.playbackPositionMs, 43210);

    await store.save([completed.toRecord()]);
    final reopened = DownloadTask.fromRecord(store.load().single);
    expect(reopened.playbackPositionMs, 43210);
    reopened.playbackPositionMs = 0;
    expect(reopened.toRecord(), isNot(contains('playbackPositionMs')));
  });

  test('task history survives disk reload and can be updated', () async {
    final directory = Directory.systemTemp.createTempSync(
      'clear_download_history_',
    );
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}${Platform.pathSeparator}tasks.json');
    final store = TaskHistoryStore(file);
    final first = store.save([
      {'source': 'https://example.com/one.zip', 'state': 'waiting'},
    ]);
    final latest = store.save([
      {'source': 'https://example.com/one.zip', 'state': 'complete'},
    ]);
    await Future.wait([first, latest]);
    final reopened = TaskHistoryStore(file);
    expect(reopened.load().single['state'], 'complete');
  });
}
